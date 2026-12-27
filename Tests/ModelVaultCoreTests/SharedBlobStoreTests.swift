import Darwin
import Foundation
import Testing
@testable import ModelVaultCore

/// Hugging Face caches whose weights live in the cache-wide `<hub>/blobs` store, outside the repo folder (MM-1).
@Suite("Hugging Face Shared Blob Store")
struct SharedBlobStoreTests {
    private static let weights = Data((0..<(96 * 1024)).map { UInt8($0 % 249) })
    private static let xetHash = String(repeating: "c3", count: 32)

    /// Builds the layout `huggingface_hub` 1.32+ writes: one stored file, linked from each repo's `blobs/<etag>`.
    private struct Fixture {
        let sandbox: SyntheticSandbox
        let hub: URL
        let storeBlob: URL
        let refs: URL
        let registry = ProviderRegistry()
        let engine: TransferEngine
        let vault: VaultStore

        init(repos: [String]) throws {
            sandbox = try SyntheticSandbox()
            hub = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
            let prefix = String(xetHash.prefix(2))
            storeBlob = hub.appendingPathComponent("blobs/\(prefix)/\(xetHash)")
            refs = hub.appendingPathComponent("blobs/\(prefix)/\(xetHash).refs")
            vault = VaultStore(rootURL: sandbox.vaultURL)
            engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))

            let etag = SyntheticSandbox.sha256Hex(weights)
            let fm = FileManager.default
            try fm.createDirectory(at: storeBlob.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("1\n".utf8).write(to: hub.appendingPathComponent("blobs/.huggingface-shared-blobs"))
            try weights.write(to: storeBlob)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: storeBlob.path)
            try Data(repos.map { "models--org--\($0)/blobs/\(etag)\n" }.joined().utf8).write(to: refs)

            for repo in repos {
                let repoURL = hub.appendingPathComponent("models--org--\(repo)", isDirectory: true)
                let snapshot = repoURL.appendingPathComponent("snapshots/rev1", isDirectory: true)
                for dir in ["blobs", "refs"] {
                    try fm.createDirectory(at: repoURL.appendingPathComponent(dir), withIntermediateDirectories: true)
                }
                try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
                try Data("rev1".utf8).write(to: repoURL.appendingPathComponent("refs/main"))
                try fm.createSymbolicLink(
                    atPath: repoURL.appendingPathComponent("blobs/\(etag)").path,
                    withDestinationPath: "../../blobs/\(prefix)/\(xetHash)"
                )
                try fm.createSymbolicLink(
                    atPath: snapshot.appendingPathComponent("model-Q8_0.gguf").path,
                    withDestinationPath: "../../blobs/\(etag)"
                )
            }
        }

        var options: TransferOptions {
            TransferOptions(
                nasSafetyBufferBytes: 1024 * 1024,
                localRestoreSafetyBufferBytes: 1024 * 1024,
                restoreHomeDirectory: sandbox.homeURL.path
            )
        }

        var storeBlobExists: Bool { FileManager.default.fileExists(atPath: storeBlob.path) }

        func scan() async -> ScanResult { await registry.scanAll(env: sandbox.environment()) }

        /// Adds a repo blob link and lists it in the stored file's `.refs`, as `huggingface_hub` does.
        func addLink(_ path: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: hub.appendingPathComponent(path).path, withDestinationPath: target)
            let entries = try String(contentsOf: refs, encoding: .utf8)
            try Data((entries + path + "\n").utf8).write(to: refs)
        }

        /// Rewrites the stored file's `.refs` so that it lists only `repo`, whatever else links to the file.
        func listOnly(_ repo: String) throws {
            try Data("models--org--\(repo)/blobs/\(SyntheticSandbox.sha256Hex(weights))\n".utf8).write(to: refs)
        }

        /// Archives `model`, then removes the local copy. Returns the bytes reported as freed.
        func freeLocalCopy(of model: LocalModel) async throws -> Int64 {
            var copyOnly = options
            copyOnly.keepLocalCopyOnArchive = true
            let manifest = try await engine.archive(model: model, options: copyOnly)
            return try await engine.freeLocalSpaceIfArchived(model: model, manifest: manifest)
        }

        func snapshotContents(_ repo: String) throws -> Data {
            try Data(contentsOf: hub.appendingPathComponent("models--org--\(repo)/snapshots/rev1/model-Q8_0.gguf"))
        }
    }

    @Test("Weights in the shared store count towards the model's size")
    func scanCountsSharedStoreWeights() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }

        let model = try #require(await fixture.scan().models.first)
        #expect(model.totalBytes == Int64(Self.weights.count) + 4) // weights + refs/main
        #expect(model.reclaimableBytes == model.allocatedBytes)
        #expect(model.sharedBytes == 0)
        #expect(model.symlinks.map(\.linkPath) == ["snapshots/rev1/model-Q8_0.gguf"])
        #expect(model.isMetadataStub == false)
        #expect(model.hasIncompleteFiles == false)
    }

    @Test("A blob shared by two repos is counted once and is reclaimable only with both")
    func sharedBlobAccounting() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }

        let scan = await fixture.scan()
        try #require(scan.models.count == 2)
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(scan.models.allSatisfy { $0.sharedBytes == blobBytes && $0.reclaimableBytes < blobBytes })
        #expect(scan.totalLocalAllocatedBytes == scan.models.reduce(0) { $0 + $1.allocatedBytes } - blobBytes)

        func batch(_ models: [LocalModel], _ scan: ScanResult) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
            ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        }
        #expect(batch([scan.models[0]], scan).remainingSharedBytes == blobBytes)
        #expect(batch(scan.models, scan).remainingSharedBytes == 0)
        #expect(batch(scan.models, scan).reclaimableBytes == scan.totalLocalAllocatedBytes)

        // Another project hard-links the same file, so deleting it from the cache frees nothing.
        try FileManager.default.linkItem(at: fixture.storeBlob, to: fixture.sandbox.homeURL.appendingPathComponent("elsewhere.gguf"))
        let linked = await fixture.scan()
        #expect(batch(linked.models, linked).remainingSharedBytes == blobBytes)
    }

    @Test("Archive copies the real weights, frees the stored file, and restores without the store")
    func archiveAndRestoreRoundtrip() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }

        let model = try #require(await fixture.scan().models.first)
        let manifest = try await fixture.engine.archive(model: model, options: fixture.options)

        let archived = try PathHelpers.walkDirectory(rootURL: fixture.vault.payloadDirectoryURL(for: manifest))
        #expect(archived.totalBytes == model.totalBytes)
        #expect(archived.symlinks.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(!fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: fixture.refs.path))

        _ = try await fixture.engine.restore(manifest: manifest, options: fixture.options)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        let restored = try #require(await fixture.scan().models.first)
        #expect(restored.id == model.id)
        #expect(restored.totalBytes == model.totalBytes)
    }

    @Test("Archiving one repo keeps a stored file another repo still uses")
    func cleanupKeepsBlobUsedByAnotherRepo() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }

        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        _ = try await fixture.engine.archive(model: models[0], options: fixture.options)
        #expect(!FileManager.default.fileExists(atPath: models[0].fullPath))
        #expect(try fixture.snapshotContents("B") == Self.weights)

        _ = try await fixture.engine.archive(model: models[1], options: fixture.options)
        #expect(!fixture.storeBlobExists)
    }

    enum Doubt: CaseIterable {
        case unknownStoreVersion, missingManifest, emptyManifest, lockHeld
    }

    @Test("Cleanup keeps the stored file whenever its users can't be established", arguments: Doubt.allCases)
    func cleanupKeepsBlobWhenInDoubt(doubt: Doubt) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }

        var lock: Int32 = -1
        defer { if lock >= 0 { close(lock) } }
        switch doubt {
        case .unknownStoreVersion:
            try Data("2\n".utf8).write(to: fixture.hub.appendingPathComponent("blobs/.huggingface-shared-blobs"))
        case .missingManifest:
            try FileManager.default.removeItem(at: fixture.refs)
        case .emptyManifest:
            try Data().write(to: fixture.refs)
        case .lockHeld:
            lock = open(fixture.storeBlob.path + ".lock", O_WRONLY | O_CREAT, 0o666)
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        }

        let model = try #require(await fixture.scan().models.first)
        if doubt != .lockHeld { #expect(model.reclaimableBytes < Int64(Self.weights.count)) }
        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("Restoring over a repo that uses the store removes the stored file it leaves unused")
    func restoreOverExistingRepoFreesDisplacedBlob() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }

        var options = fixture.options
        options.keepLocalCopyOnArchive = true
        let model = try #require(await fixture.scan().models.first)
        let manifest = try await fixture.engine.archive(model: model, options: options)
        #expect(fixture.storeBlobExists)

        _ = try await fixture.engine.restore(manifest: manifest, options: options)
        #expect(!fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
    }

    @Test("Two links in one repo to the same stored file count its disk space once")
    func duplicateLinksInOneRepo() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let before = try #require(await fixture.scan().models.first)

        try fixture.addLink("models--org--Solo/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        #expect(model.allocatedBytes == before.allocatedBytes)
        #expect(model.reclaimableBytes == model.allocatedBytes)
        #expect(model.reclaimableBytes >= blobBytes)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Links are followed however they are spelled", arguments: ["./../../blobs/c3/", "../../models--org--Solo/../blobs/c3/"])
    func unusualLinkSpelling(prefix: String) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let link = "models--org--Solo/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))"
        try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent(link))
        try fixture.addLink(link, to: prefix + Self.xetHash)

        let model = try #require(await fixture.scan().models.first)
        #expect(model.totalBytes == Int64(Self.weights.count) + 4)
        #expect(model.symlinks.count == 1)
    }

    @Test("A listed repo that now links to a different file no longer holds the stored one")
    func repointedLinkIsStale() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let backup = try fixture.sandbox.writeFile("backup/\(Self.xetHash)", data: Self.weights)
        let link = "models--org--B/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))"
        try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent(link))
        try fixture.addLink(link, to: backup.path)

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == 0)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(!fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("B") == Self.weights)
    }

    @Test("A repo-local file whose path looks like a store path is reported as freed")
    func storeShapedPathInsideRepo() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try fixture.sandbox.writeFile(
            ".cache/huggingface/hub/models--org--Solo/snapshots/rev1/blobs/c3/\(Self.xetHash)",
            data: Self.weights
        )

        let model = try #require(await fixture.scan().models.first)
        #expect(model.reclaimableBytes == model.allocatedBytes)
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
    }

    @Test("A listed link that went through the removed repo keeps the stored file")
    func linkThroughRemovedRepoKeepsBlob() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let etag = SyntheticSandbox.sha256Hex(Self.weights)
        let link = "models--org--B/blobs/\(etag)"
        try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent(link))
        try fixture.addLink(link, to: "../../models--org--A/blobs/\(etag)")

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("A repo missing from .refs still keeps the stored file", arguments: ["models--org--B", "datasets--org--B"])
    func unlistedRepoKeepsBlob(folder: String) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let other = fixture.hub.appendingPathComponent(folder)
        if folder != "models--org--B" {
            try FileManager.default.moveItem(at: fixture.hub.appendingPathComponent("models--org--B"), to: other)
        }
        try fixture.listOnly("A")

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes - blobBytes)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(try Data(contentsOf: other.appendingPathComponent("snapshots/rev1/model-Q8_0.gguf")) == Self.weights)
    }

    @Test("A link anywhere in an unlisted repo keeps the stored file", arguments: [
        (link: "snapshots/rev1/direct.gguf", target: "../../../blobs/c3/\(xetHash)", file: "snapshots/rev1/direct.gguf"),
        (link: "blobs/nested/etag", target: "../../../blobs/c3/\(xetHash)", file: "blobs/nested/etag"),
        (link: "snapshots/shard", target: "../../blobs/c3", file: "snapshots/shard/\(xetHash)"),
        (link: "snapshots/cache", target: "../..", file: "snapshots/cache/blobs/c3/\(xetHash)"),
        (link: "snapshots/rev2", target: "../../models--org--A/snapshots/rev1", file: nil),
        (link: "snapshots/imported", target: "../../models--org--A", file: nil),
    ] as [(link: String, target: String, file: String?)])
    func unusuallyPlacedLinkKeepsBlob(link: String, target: String, file: String?) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let other = fixture.hub.appendingPathComponent("models--org--Other")
        let linkURL = other.appendingPathComponent(link)
        let fm = FileManager.default
        try fm.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: target)
        try #require(fm.fileExists(atPath: linkURL.path)) // The link works before cleanup.

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        _ = try await fixture.freeLocalCopy(of: model)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
        if let file { #expect(try Data(contentsOf: other.appendingPathComponent(file)) == Self.weights) }
    }

    @Test("A store moved within the cache keeps a stored file only if another repo links to it", arguments: [true, false])
    func movedStore(linkedByAnotherRepo: Bool) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        // The store folder has been moved within the cache, and a link left in its place.
        let store = fixture.hub.appendingPathComponent("blobs")
        try fm.moveItem(at: store, to: fixture.hub.appendingPathComponent("moved-store"))
        try fm.createSymbolicLink(atPath: store.path, withDestinationPath: "moved-store")
        let snapshots = fixture.hub.appendingPathComponent("models--org--Other/snapshots")
        try fm.createDirectory(at: snapshots, withIntermediateDirectories: true)
        if linkedByAnotherRepo {
            try fm.createSymbolicLink(atPath: snapshots.appendingPathComponent("weights").path, withDestinationPath: "../../moved-store")
        }

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.totalBytes > Int64(Self.weights.count)) // The moved store is still recognised.
        _ = try await fixture.freeLocalCopy(of: model)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists == linkedByAnotherRepo)
    }

    @Test("Restoring over a repo keeps a stored file that a repo missing from .refs uses")
    func restoreKeepsBlobOfUnlistedRepo() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try fixture.listOnly("A")

        var options = fixture.options
        options.keepLocalCopyOnArchive = true
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        let manifest = try await fixture.engine.archive(model: model, options: options)
        _ = try await fixture.engine.restore(manifest: manifest, options: options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
        #expect(try fixture.snapshotContents("B") == Self.weights)
    }

    @Test("Cleanup keeps the stored file when another repo can't be read")
    func unreadableRepoKeepsBlob() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        let fm = FileManager.default
        let blobs = fixture.hub.appendingPathComponent("models--org--B/blobs")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blobs.path)
            fixture.sandbox.cleanup()
        }
        try fixture.listOnly("A")
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blobs.path)

        _ = try await fixture.freeLocalCopy(of: model)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("Broken links and stray files elsewhere in the cache don't keep an unused stored file")
    func brokenLinksElsewhereDoNotKeepBlob() async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let blobs = fixture.hub.appendingPathComponent("models--org--Broken/blobs")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let links = [
            ("gone", "../../blobs/aa/gone"), ("loop", "loop"), ("through-file", "../../version.txt/x"),
            ("folder-loop", ".."),
        ]
        for (name, target) in links {
            try fm.createSymbolicLink(atPath: blobs.appendingPathComponent(name).path, withDestinationPath: target)
        }
        try Data("1".utf8).write(to: fixture.hub.appendingPathComponent("version.txt"))
        try fm.createSymbolicLink(atPath: fixture.hub.appendingPathComponent("models--org--Unplugged").path, withDestinationPath: "/nonexistent")

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Only hash-named files in their own shard folder are treated as stored files")
    func onlyHashPathsAreStoreBlobs() {
        let repo = URL(fileURLWithPath: "/hub/models--org--Solo")
        func isStoreBlob(_ path: String) -> Bool {
            let record = ModelFileRecord(relativePath: "blobs/x", absolutePath: path, sizeBytes: 1)
            return !HuggingFaceSharedBlobStore.storeBlobs(in: [record], ofRepoAt: repo).isEmpty
        }
        #expect(isStoreBlob("/hub/blobs/c3/\(Self.xetHash)"))
        #expect(!isStoreBlob("/hub/blobs/c3/notes"))
        #expect(!isStoreBlob("/hub/blobs/aa/\(Self.xetHash)"))
        #expect(!isStoreBlob("/hub/blobs/c3/\(Self.xetHash)/nested"))
        #expect(!isStoreBlob("/hub/models--org--Solo/blobs/c3/\(Self.xetHash)"))
    }

    @Test("A repo whose stored file is gone is reported as incomplete")
    func missingStoredFileIsIncomplete() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.storeBlob)

        let model = try #require(await fixture.scan().models.first)
        #expect(model.hasIncompleteFiles)
        #expect(model.isMetadataStub)
        #expect(model.symlinks.count == 2)
    }
}
