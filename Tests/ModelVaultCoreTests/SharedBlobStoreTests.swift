import Darwin
import Foundation
import SQLite3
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
        let database: CatalogDatabase
        let trash: FakeTrash

        init(repos: [String]) throws {
            sandbox = try SyntheticSandbox()
            hub = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
            let prefix = String(xetHash.prefix(2))
            storeBlob = hub.appendingPathComponent("blobs/\(prefix)/\(xetHash)")
            refs = hub.appendingPathComponent("blobs/\(prefix)/\(xetHash).refs")
            vault = VaultStore(rootURL: sandbox.vaultURL)
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            trash = FakeTrash(folder: sandbox.baseURL.appendingPathComponent("Trash", isDirectory: true))
            engine = TransferEngine(vault: vault, database: database, moveToTrash: trash.moveIn)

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

        func scan(customFolders: [String] = []) async -> ScanResult {
            await registry.scanAll(env: sandbox.environment(), customFolders: customFolders)
        }

        /// Adds a repo blob link and lists it in the stored file's `.refs`, as `huggingface_hub` does.
        func addLink(_ path: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: hub.appendingPathComponent(path).path, withDestinationPath: target)
            let entries = try String(contentsOf: refs, encoding: .utf8)
            try Data((entries + path + "\n").utf8).write(to: refs)
        }

        /// Adds the snapshot links of `repos` to the stored file's `.refs`, which usually lists only links in `blobs/`.
        func listSnapshotLinks(of repos: String...) throws {
            let entries = try String(contentsOf: refs, encoding: .utf8)
            try Data((entries + repos.map { "models--org--\($0)/snapshots/rev1/model-Q8_0.gguf\n" }.joined()).utf8).write(to: refs)
        }

        /// Rewrites the stored file's `.refs` so that it lists only `repos`, whatever else links to the file.
        func list(_ repos: String...) throws {
            let etag = SyntheticSandbox.sha256Hex(weights)
            try Data(repos.map { "models--org--\($0)/blobs/\(etag)\n" }.joined().utf8).write(to: refs)
        }

        /// Archives `model`, then removes the local copy. Returns the bytes reported as freed.
        @discardableResult
        func freeLocalCopy(
            of model: LocalModel, mode: LocalCleanupMode = .deleteImmediatelyAfterVerify
        ) async throws -> Int64 {
            var copyOnly = options
            copyOnly.keepLocalCopyOnArchive = true
            let manifest = try await engine.archive(model: model, options: copyOnly)
            return try await engine.freeLocalSpaceIfArchived(model: model, manifest: manifest, cleanupMode: mode)
        }

        /// Archives `model` and moves the local copy to the Trash, in one step or two.
        func moveToTrash(_ model: LocalModel, whileArchiving: Bool) async throws {
            if whileArchiving {
                var options = options
                options.cleanupMode = .moveToTrash
                _ = try await engine.archive(model: model, options: options)
            } else {
                try await freeLocalCopy(of: model, mode: .moveToTrash)
            }
        }

        /// Whether the stored file can be hard-linked into the repo "Solo". A folder that can't be written to stands in for
        /// a store on another volume: neither allows the link. Allow it again before cleaning up the sandbox.
        func setHardLinks(allowed: Bool) {
            for repo in [hub, sandbox.baseURL.appendingPathComponent("Trash")].map({ $0.appendingPathComponent("models--org--Solo") }) {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: repo.appendingPathComponent("blobs").path
                )
            }
        }

        /// Makes saving an audit record fail, as on a full disk. Other tables can still be written to.
        func refuseAuditRecords(withStatus status: String? = nil) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try #require(sqlite3_open(sandbox.dbURL.path, &db) == SQLITE_OK)
            let condition = status.map { "WHEN NEW.status = '\($0)'" } ?? ""
            try #require(sqlite3_exec(db, """
                CREATE TRIGGER refuse_audit BEFORE INSERT ON audit_log \(condition)
                BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END;
                """, nil, nil, nil) == SQLITE_OK)
        }

        /// Adds another file to the store and makes the blob link of `repo` lead to it. Returns the file and the link's target.
        func addStoredFile(usedOnlyBy repo: String, hash: String = String(xetHash.reversed())) throws -> (file: URL, target: String) {
            let file = hub.appendingPathComponent("blobs/\(hash.prefix(2))/\(hash)")
            let target = "../../blobs/\(hash.prefix(2))/\(hash)"
            let link = "models--org--\(repo)/blobs/\(SyntheticSandbox.sha256Hex(weights))"
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("other weights".utf8).write(to: file)
            try Data((link + "\n").utf8).write(to: HuggingFaceSharedBlobStore.manifestURL(for: file))
            try FileManager.default.removeItem(at: hub.appendingPathComponent(link))
            try FileManager.default.createSymbolicLink(atPath: hub.appendingPathComponent(link).path, withDestinationPath: target)
            return (file, target)
        }

        /// Saves an archive like versions before shared-store support did: with the repo's links, but not the stored files
        /// they lead to. `links` replaces the repo's own links, `folder` the archive's usual folder in the vault, and
        /// `displayName` the model's name.
        @discardableResult
        func archiveLinksOnly(
            _ model: LocalModel, links: [SymlinkRecord]? = nil, folder: String? = nil, displayName: String? = nil
        ) throws -> ArchiveManifest {
            try vault.ensureInitialized()
            let walk = try PathHelpers.walkDirectory(rootURL: URL(fileURLWithPath: model.fullPath))
            let manifest = ArchiveManifest(
                archiveId: UUID().uuidString.lowercased(),
                providerId: .huggingFace,
                displayName: displayName ?? model.displayName,
                metadata: model.metadata,
                originalRoot: PathHelpers.abbreviateHome(model.rootPath),
                originalRelativePath: model.relativePath,
                archiveFolderRelativePath: folder ?? "archives/huggingface/old-\(model.relativePath)",
                archivedAt: Date(timeIntervalSince1970: 1_700_000_000),
                totalBytes: walk.totalBytes,
                files: walk.files,
                symlinks: links ?? walk.symlinks
            )
            for file in walk.files {
                let copy = vault.payloadDirectoryURL(for: manifest).appendingPathComponent(file.relativePath)
                try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(atPath: try #require(file.absolutePath), toPath: copy.path)
            }
            try vault.writeManifestAtomically(manifest)
            return manifest
        }

        /// Whether restoring `archive` is blocked because its links wouldn't all work. An archive with other links than the repo's
        /// own is also blocked for another reason: the local copy has links that it lacks.
        func linksBlockRestore(of archive: ArchiveManifest) async -> Bool {
            await engine.preflightRestore(manifests: [archive], options: options).warnings.contains {
                $0.severity == .blocking && $0.title.hasSuffix("would replace the local copy with an incomplete one")
            }
        }

        func knownArchives() -> KnownArchives { KnownArchives(in: vault, index: vault.loadManifestIndex) }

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
        #expect(scan.localAllocatedBytes(for: .huggingFace) == scan.totalLocalAllocatedBytes)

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

    @Test("A stored file is reclaimable with a folder that holds the hub only if that folder has all its names (MM-38)",
          arguments: [false, true])
    func hubFolderSelectedWithRepos(isLinkedElsewhere: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        // With weights directly in it, the whole hub is one model of the custom folder.
        try Self.weights.write(to: fixture.hub.appendingPathComponent("extra.gguf"))
        let otherName = isLinkedElsewhere
            ? fixture.sandbox.homeURL.appendingPathComponent("elsewhere.gguf") : fixture.hub.appendingPathComponent("copy.gguf")
        try FileManager.default.linkItem(at: fixture.storeBlob, to: otherName)
        let bytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated

        let scan = await fixture.scan(customFolders: ["~/.cache/huggingface"])
        let folder = try #require(scan.models.first { $0.providerId == .custom })
        let repos = scan.models.filter { $0.providerId == .huggingFace }
        try #require(repos.count == 2)
        let storedPaths = Set(repos.flatMap { HuggingFaceSharedBlobStore.storeBlobs(of: $0).map(\.path) })
        try #require(storedPaths.count == 1 && folder.files.contains { storedPaths.contains($0.absolutePath ?? "") })

        let kept = isLinkedElsewhere ? bytes : 0
        for selection in [[folder], [folder, repos[0]], [repos[0], folder], [folder] + repos, repos + [folder]] {
            let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: selection, sharedBlobRefCounts: scan.sharedBlobRefCounts)
            #expect(batch == (scan.totalLocalAllocatedBytes - kept, kept))
            let report = await fixture.engine.preflightArchive(models: selection, options: fixture.options, checkProcesses: false)
            #expect((report.reclaimableLocalBytes, report.sharedLocalBytesRetained) == (scan.totalLocalAllocatedBytes - kept, kept))
            // The folder's archive has the repos too, and removing one or the other first would break the second (MM-68).
            #expect(report.archiveOrder.map { selection[$0].id } == [folder.id])
        }
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: repos, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch.remainingSharedBytes == bytes)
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

    @Test("In a hub that is a link, a stored file is counted, kept while a repo uses it, and freed with the last one")
    func linkedHub() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let before = await fixture.scan()
        try fixture.sandbox.moveAndLink(".cache/huggingface/hub")

        let scan = await fixture.scan()
        try #require(scan.models.count == 2 && Set(scan.models.map(\.id)) == Set(before.models.map(\.id)))
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
        for models in [scan.models, [scan.models[0]]] {
            let bytes = ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
            let expected = ProviderRegistry.computeBatchReclaimableBytes(
                selected: before.models.filter { model in models.contains { $0.id == model.id } },
                sharedBlobRefCounts: before.sharedBlobRefCounts
            )
            #expect(bytes == expected)
        }

        let first = try await fixture.engine.archive(model: scan.models[0], options: fixture.options)
        #expect(fixture.storeBlobExists)
        let second = try await fixture.engine.archive(model: scan.models[1], options: fixture.options)
        #expect(!fixture.storeBlobExists)
        for archive in [first, second] { _ = try await fixture.engine.restore(manifest: archive, options: fixture.options) }
        for repo in ["A", "B"] { #expect(try fixture.snapshotContents(repo) == Self.weights) }
        #expect(PathHelpers.isSymlink(at: fixture.hub))
    }

    @Test("A linked repo in the hub shares, keeps, frees, trashes, and restores shared-store blobs accurately (MM-58)")
    func linkedRepoInHubWithSharedStore() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let before = await fixture.scan()

        // Move repo A elsewhere and link it back into the hub, keeping its blob symlink pointing to the hub's shared store.
        let movedA = try fixture.sandbox.moveAndLink(".cache/huggingface/hub/models--org--A")
        let etag = SyntheticSandbox.sha256Hex(Self.weights)
        let blobLink = movedA.appendingPathComponent("blobs/\(etag)")
        try fm.removeItem(at: blobLink)
        try fm.createSymbolicLink(at: blobLink, withDestinationURL: fixture.storeBlob)

        let scan = await fixture.scan()
        try #require(scan.models.count == 2 && Set(scan.models.map(\.id)) == Set(before.models.map(\.id)))
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
        for models in [scan.models, scan.models.filter { $0.relativePath == "models--org--A" }] {
            let bytes = ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
            let expected = ProviderRegistry.computeBatchReclaimableBytes(
                selected: before.models.filter { model in models.contains { $0.id == model.id } },
                sharedBlobRefCounts: before.sharedBlobRefCounts
            )
            #expect(bytes == expected)
        }

        let modelA = try #require(scan.models.first { $0.relativePath == "models--org--A" })
        let modelB = try #require(scan.models.first { $0.relativePath == "models--org--B" })
        let archiveA = try await fixture.engine.archive(model: modelA, options: fixture.options)
        #expect(!fm.fileExists(atPath: movedA.path))
        #expect(PathHelpers.isSymlink(at: fixture.hub.appendingPathComponent("models--org--A")))
        #expect(fixture.storeBlobExists) // Repo B still needs the shared blob.

        let archiveB = try await fixture.engine.archive(model: modelB, options: fixture.options)
        #expect(!fixture.storeBlobExists) // Freed once the last repo is removed.

        // Restore both: A restores through its symlink into `movedA`.
        for archive in [archiveA, archiveB] {
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options)
        }
        #expect(PathHelpers.isSymlink(at: fixture.hub.appendingPathComponent("models--org--A")))
        #expect(fm.fileExists(atPath: movedA.path))
        for repo in ["A", "B"] { #expect(try fixture.snapshotContents(repo) == Self.weights) }

        // Also test Trash mode on a sole linked repo with a shared-store blob.
        let soloFixture = try Fixture(repos: ["Solo"])
        defer { soloFixture.sandbox.cleanup() }
        let movedSolo = try soloFixture.sandbox.moveAndLink(".cache/huggingface/hub/models--org--Solo")
        let soloBlobLink = movedSolo.appendingPathComponent("blobs/\(etag)")
        try fm.removeItem(at: soloBlobLink)
        try fm.createSymbolicLink(at: soloBlobLink, withDestinationURL: soloFixture.storeBlob)

        let soloModel = try #require(await soloFixture.scan().models.first)
        try await soloFixture.moveToTrash(soloModel, whileArchiving: true)
        #expect(!fm.fileExists(atPath: movedSolo.path))
        #expect(!soloFixture.storeBlobExists)
        #expect(soloFixture.trash.items == ["models--org--Solo"])
        try soloFixture.trash.putBack("models--org--Solo")
        #expect(try soloFixture.snapshotContents("Solo") == Self.weights)
    }

    @Test("Restoring over a renamed linked repo still checks external dependencies under the original name (MM-58)")
    func renamedLinkedRepoChecksExternalDependency() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let hubEntry = fixture.hub.appendingPathComponent("models--org--Solo")
        let renamedTarget = fixture.sandbox.homeURL.appendingPathComponent("elsewhere/moved-Solo")
        try fm.createDirectory(at: renamedTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: hubEntry, to: renamedTarget)
        try fm.createSymbolicLink(at: hubEntry, withDestinationURL: renamedTarget)

        let model = try #require(await fixture.scan().models.first)
        let externalMissing = renamedTarget.deletingLastPathComponent()
            .appendingPathComponent("models--org--Solo/shared.safetensors").path
        let archive = try fixture.archiveLinksOnly(
            model, links: [SymlinkRecord(linkPath: "weights.safetensors", target: externalMissing)]
        )
        #expect(await fixture.linksBlockRestore(of: archive))
    }

    @Test("Restoring over a linked repo allows an absolute link to an archived file via the hub alias, and blocks one to an unarchived local file (MM-58)")
    func linkedRepoAbsoluteLinkInArchive() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let hubEntry = fixture.hub.appendingPathComponent("models--org--Solo")
        let renamedTarget = fixture.hub.appendingPathComponent("renamed")
        try fm.moveItem(at: hubEntry, to: renamedTarget)
        try fm.createSymbolicLink(at: hubEntry, withDestinationURL: renamedTarget)

        let model = try #require(await fixture.scan().models.first)
        // Add a local-only file inside `renamed` AFTER scanning so it is NOT included in the archive.
        let localOnly = renamedTarget.appendingPathComponent("local.safetensors")
        try Self.weights.write(to: localOnly)

        // 1. Archive has `refs/main` as an archived file and an absolute snapshot link to `hubEntry/refs/main`: valid restore!
        let selfContained = try fixture.archiveLinksOnly(
            model,
            links: [SymlinkRecord(linkPath: "snapshots/rev1/ref", target: hubEntry.appendingPathComponent("refs/main").path)],
            folder: "archives/huggingface/self-contained"
        )
        #expect(await !fixture.linksBlockRestore(of: selfContained))

        // 2. Archive has only a symlink to `renamed/local.safetensors` without archiving that file: must block!
        let unarchivedLocal = try fixture.archiveLinksOnly(
            model,
            links: [SymlinkRecord(linkPath: "weights.safetensors", target: localOnly.path)],
            folder: "archives/huggingface/unarchived-local"
        )
        #expect(await fixture.linksBlockRestore(of: unarchivedLocal))
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine.restore(manifest: unarchivedLocal, options: fixture.options)
        }
        #expect(fm.fileExists(atPath: localOnly.path))
    }

    @Test("Hugging Face cleanup refuses to delete the original target if the hub link was repointed after scanning (MM-58)")
    func repointedHubLinkRefusesCleanup() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let hubEntry = fixture.hub.appendingPathComponent("models--org--Solo")
        let targetA = try fixture.sandbox.moveAndLink(".cache/huggingface/hub/models--org--Solo")
        let etag = SyntheticSandbox.sha256Hex(Self.weights)
        let blobLink = targetA.appendingPathComponent("blobs/\(etag)")
        try fm.removeItem(at: blobLink)
        try fm.createSymbolicLink(at: blobLink, withDestinationURL: fixture.storeBlob)

        let model = try #require(await fixture.scan().models.first)
        var copyOnly = fixture.options
        copyOnly.keepLocalCopyOnArchive = true
        let archive = try await fixture.engine.archive(model: model, options: copyOnly)

        // Clone targetA into targetB (matching the archive), add an unarchived file to targetA, and repoint the hub link to targetB.
        let targetB = fixture.sandbox.homeURL.appendingPathComponent("elsewhere/targetB")
        try fm.copyItem(at: targetA, to: targetB)
        let unarchived = targetA.appendingPathComponent("adapter.safetensors")
        try Data("new adapter".utf8).write(to: unarchived)
        try fm.removeItem(at: hubEntry)
        try fm.createSymbolicLink(at: hubEntry, withDestinationURL: targetB)

        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(
                model: model, manifest: archive, cleanupMode: .deleteImmediatelyAfterVerify
            )
        }
        #expect(fm.fileExists(atPath: unarchived.path))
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
        case unknownStoreVersion, missingManifest, emptyManifest, blankManifest, lockHeld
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
        case .blankManifest:
            try Data("\r\n".utf8).write(to: fixture.refs)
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

    @Test("A repo goes to the Trash with its weights as one item, and putting that back restores the model", arguments: [false, true])
    func trashKeepsRepoTogether(whileArchiving: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)

        if whileArchiving {
            var options = fixture.options
            options.cleanupMode = .moveToTrash
            _ = try await fixture.engine.archive(model: model, options: options)
        } else {
            #expect(try await fixture.freeLocalCopy(of: model, mode: .moveToTrash) == 0)
        }
        #expect(fixture.trash.items == ["models--org--Solo"])
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(!fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: fixture.refs.path))
        let audit = try #require(try await fixture.database.fetchAuditLog(limit: 1).first)
        #expect(audit.detail.contains("Trash") && !audit.detail.contains("separate items"))

        try fixture.trash.putBack("models--org--Solo")
        #expect(try fixture.snapshotContents("Solo") == Self.weights)

        // The copy that was put back still matches its archive, so it can be moved to the Trash again.
        let restored = try #require(await fixture.scan().models.first)
        #expect(restored.id == model.id)
        #expect(restored.totalBytes == model.totalBytes)
        #expect(!restored.hasIncompleteFiles)
        let manifest = try #require(try fixture.vault.loadAllManifests().first)
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: restored, manifest: manifest, cleanupMode: .moveToTrash)
        #expect(fixture.trash.items == ["models--org--Solo"])
    }

    @Test("Repos that share weights each keep them in the Trash, whichever is put back", arguments: ["A", "B"])
    func trashedReposDontNeedEachOther(putBack: String) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)

        try await fixture.freeLocalCopy(of: models[0], mode: .moveToTrash)
        #expect(fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("B") == Self.weights)

        try await fixture.freeLocalCopy(of: models[1], mode: .moveToTrash)
        #expect(!fixture.storeBlobExists)
        #expect(fixture.trash.items == ["models--org--A", "models--org--B"])

        try fixture.trash.putBack("models--org--\(putBack)")
        #expect(try fixture.snapshotContents(putBack) == Self.weights)
    }

    @Test("Every link in a trashed repo to the same stored file is replaced")
    func trashKeepsDuplicateLinks() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try fixture.addLink("models--org--Solo/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        let model = try #require(await fixture.scan().models.first)

        try await fixture.freeLocalCopy(of: model, mode: .moveToTrash)
        #expect(fixture.trash.items == ["models--org--Solo"])
        #expect(!fixture.storeBlobExists)

        try fixture.trash.putBack("models--org--Solo")
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        let second = fixture.hub.appendingPathComponent("models--org--Solo/blobs/second-etag")
        #expect(try Data(contentsOf: second) == Self.weights)
        #expect(try FileManager.default.contentsOfDirectory(atPath: second.deletingLastPathComponent().path).count == 2)

        // Both names are one file on disk.
        let restored = try #require(await fixture.scan().models.first)
        #expect(restored.allocatedBytes == model.allocatedBytes)
        #expect(restored.reclaimableBytes == model.allocatedBytes)
        #expect(try await fixture.freeLocalCopy(of: restored) == model.allocatedBytes)
    }

    @Test("A repo that kept its weights through the Trash doesn't claim space that another repo still uses", arguments: [false, true])
    func weightsHeldByAnotherRepoAreNotReclaimable(trashFails: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let before = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        if trashFails {
            fixture.trash.refuseItems()
            await #expect(throws: CocoaError.self) { try await fixture.freeLocalCopy(of: before, mode: .moveToTrash) }
        } else {
            try await fixture.freeLocalCopy(of: before, mode: .moveToTrash)
            try fixture.trash.putBack("models--org--A")
        }

        let scan = await fixture.scan()
        let model = try #require(scan.models.first { $0.displayName == "org/A" })
        #expect(model.allocatedBytes == before.allocatedBytes)
        #expect(model.sharedBytes == blobBytes)
        #expect(model.reclaimableBytes == before.reclaimableBytes)
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch.reclaimableBytes == model.reclaimableBytes)
        #expect(batch.remainingSharedBytes == blobBytes)

        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(try fixture.snapshotContents("B") == Self.weights)
        #expect(try #require(await fixture.scan().models.first).sharedBytes == 0)
    }

    @Test("A trashed repo doesn't need the stored file that cleanup keeps when in doubt")
    func trashKeepsBlobWhenInDoubt() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.refs)
        let model = try #require(await fixture.scan().models.first)

        try await fixture.freeLocalCopy(of: model, mode: .moveToTrash)
        #expect(fixture.trash.items == ["models--org--Solo"])
        #expect(fixture.storeBlobExists)

        try FileManager.default.removeItem(at: fixture.storeBlob)
        try fixture.trash.putBack("models--org--Solo")
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
    }

    @Test("Repos that were put back count their shared weights once, and all of it as reclaimable when both are selected", arguments: [
        ["A"], ["A", "B"],
    ], [["A", "B"], ["B", "A"]])
    func batchOfReposThatWerePutBack(trashed: [String], removalOrder: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let before = await fixture.scan()
        for name in trashed {
            try await fixture.freeLocalCopy(of: #require(before.models.first { $0.displayName == "org/\(name)" }), mode: .moveToTrash)
        }
        for name in trashed { try fixture.trash.putBack("models--org--\(name)") }

        let scan = await fixture.scan()
        try #require(scan.models.count == 2)
        #expect(scan.models.allSatisfy { $0.sharedBytes == blobBytes })
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
        let both = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(both.reclaimableBytes == scan.totalLocalAllocatedBytes)
        #expect(both.remainingSharedBytes == 0)
        for model in scan.models {
            let one = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
            #expect(one.remainingSharedBytes == blobBytes)
        }

        var freed: Int64 = 0
        for name in removalOrder {
            freed += try await fixture.freeLocalCopy(of: #require(scan.models.first { $0.displayName == "org/\(name)" }))
        }
        #expect(freed == both.reclaimableBytes)
        #expect(!fixture.storeBlobExists)
    }

    enum Removal: CaseIterable { case deletion, trash, restore }

    @Test(
        "A repo that was put back doesn't keep the stored file once the last repo that links to it is gone",
        arguments: Removal.allCases, [false, true]
    )
    func repoThatWasPutBackDoesNotKeepBlob(removal: Removal, refsListSnapshots: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        if refsListSnapshots { try fixture.listSnapshotLinks(of: "A", "B") }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        try await fixture.freeLocalCopy(of: models[0], mode: .moveToTrash)
        try fixture.trash.putBack("models--org--A")
        #expect(fixture.storeBlobExists)

        switch removal {
        case .deletion:
            // A still holds the data, so this doesn't free it.
            #expect(try await fixture.freeLocalCopy(of: models[1]) == models[1].reclaimableBytes)
        case .trash:
            try await fixture.freeLocalCopy(of: models[1], mode: .moveToTrash)
            #expect(fixture.trash.items == ["models--org--B"])
            try fixture.trash.putBack("models--org--B")
            #expect(try fixture.snapshotContents("B") == Self.weights)
        case .restore:
            var options = fixture.options
            options.keepLocalCopyOnArchive = true
            let manifest = try await fixture.engine.archive(model: models[1], options: options)
            _ = try await fixture.engine.restore(manifest: manifest, options: options)
            #expect(try fixture.snapshotContents("B") == Self.weights)
        }
        #expect(!fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: fixture.refs.path))
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    @Test("Listed snapshot links of repos that were put back don't change what is reclaimable", arguments: [["A", "B"], ["B", "A"]])
    func batchWithListedSnapshotLinks(removalOrder: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try fixture.listSnapshotLinks(of: "A", "B")
        let before = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        try await fixture.freeLocalCopy(of: before, mode: .moveToTrash)
        try fixture.trash.putBack("models--org--A")

        let scan = await fixture.scan()
        let both = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(both.reclaimableBytes == scan.totalLocalAllocatedBytes)
        var freed: Int64 = 0
        for name in removalOrder {
            freed += try await fixture.freeLocalCopy(of: #require(scan.models.first { $0.displayName == "org/\(name)" }))
        }
        #expect(freed == both.reclaimableBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Cleanup can tell where a link leads even if the cache is in very many nested folders")
    func hardLinkInDeepCache() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        // The path of every file fits in PATH_MAX, but not if it is followed by a ".." for each folder.
        var deep = PathHelpers.canonicalFolder(fixture.sandbox.baseURL).path
        while deep.utf8.count < Int(PATH_MAX) - 200 { deep += "/d" }
        try #require(deep.utf8.count + 3 * deep.split(separator: "/").count > Int(PATH_MAX))
        try fm.createDirectory(atPath: deep, withIntermediateDirectories: true)
        try fm.moveItem(atPath: fixture.hub.path, toPath: deep + "/hub")
        try fm.createSymbolicLink(atPath: fixture.hub.path, withDestinationPath: deep + "/hub")

        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let ofA = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try fm.removeItem(at: ofA)
        try fm.linkItem(at: fixture.storeBlob, to: ofA)
        try await fixture.freeLocalCopy(of: models[1])
        #expect(!fm.fileExists(atPath: models[1].fullPath))
        #expect(!fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    enum LinkPlace: CaseIterable { case repo, repoListedInRefs, archive }

    /// A has a hard link to the stored file, B has one and a link to the store, and B is removed.
    @Test("A link keeps the stored file unless it leads to a hard link that remains", arguments: [
        (link: "blobs/etag", target: "../../blobs/c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "../../BLOBS/C3/\(xetHash.uppercased())", keeps: true),
        (link: "blobs/etag", target: "<hub>/models--org--A/../blobs//c3/./\(xetHash)", keeps: true),
        (link: "snapshots/shard", target: "../../blobs/c3", keeps: true),
        (link: "blobs/etag", target: "../../models--org--B/blobs/\(etag)", keeps: true), // Leads on to the store.
        (link: "blobs/etag", target: "../../models--org--B/blobs/hard-link", keeps: true),
        (link: "snapshots/imported", target: "../../models--org--B", keeps: true),
        // By name, these lead to a hard link in the hub folder. But "alias" is a link to a folder in the store.
        (link: "blobs/etag", target: "<hub>/alias/../\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "./../../alias/../\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "../../models--org--A/blobs/\(etag)", keeps: false),
        (link: "blobs/etag", target: "<hub>/models--org--A/blobs/\(etag)", keeps: false),
        (link: "blobs/etag", target: "../../models--org--A/snapshots/rev1/model-Q8_0.gguf", keeps: false),
        (link: "snapshots/imported", target: "../../models--org--A", keeps: false),
    ], LinkPlace.allCases)
    func linkWithHardLinksInOtherRepos(_ link: (link: String, target: String, keeps: Bool), place: LinkPlace) async throws {
        let fixture = try Fixture(repos: ["A", "B", "Other"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let ignoresCase = fm.fileExists(atPath: fixture.hub.appendingPathComponent("BLOBS").path)
        if link.target.contains("BLOBS"), !ignoresCase { return } // Leads nowhere on this volume.
        try fm.removeItem(at: fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)"))
        for hardLink in ["models--org--A/blobs/\(Self.etag)", "models--org--B/blobs/hard-link", Self.xetHash] {
            try fm.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent(hardLink))
        }
        try fm.createDirectory(at: fixture.hub.appendingPathComponent("blobs/c3/folder"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: fixture.hub.appendingPathComponent("alias").path, withDestinationPath: "blobs/c3/folder")
        try fixture.list("A", "B")

        let models = await fixture.scan().models
        let model = try #require(models.first { $0.displayName == "org/B" })
        let other = try #require(models.first { $0.displayName == "org/Other" })
        let target = link.target.replacingOccurrences(of: "<hub>", with: fixture.hub.path)
        let linkURL = URL(fileURLWithPath: other.fullPath).appendingPathComponent(link.link)
        if place == .archive {
            try fixture.archiveLinksOnly(other, links: [SymlinkRecord(linkPath: link.link, target: target)])
        }
        try fm.removeItem(atPath: other.fullPath)
        if place != .archive {
            try fm.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if place == .repoListedInRefs {
                try fixture.addLink("models--org--Other/\(link.link)", to: target)
            } else {
                try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: target)
            }
            try #require(fm.fileExists(atPath: linkURL.path)) // The link works before cleanup.
        }

        try await fixture.freeLocalCopy(of: model)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists == link.keeps)
        #expect(try fixture.snapshotContents("A") == Self.weights)
        if place != .archive, !link.keeps { #expect(fm.fileExists(atPath: linkURL.path)) }
    }

    @Test("An archive's link keeps the stored file if only the restored repo can tell where it leads", arguments: [
        "../snapshots/../../models--org--A/blobs/\(etag)", // "snapshots" could be a link.
        "../../../hub/models--org--A/blobs/\(etag)", // The hub folder could be a link.
        "<hub>/models--org--Gone/../models--org--A/blobs/\(etag)",
        "<hub>/models--org--B/snapshots/../../models--org--A/blobs/\(etag)", // Goes through the copy that will be replaced.
    ])
    func archivedLinkThatCannotBeFollowedKeepsBlob(target: String) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let ofA = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try FileManager.default.removeItem(at: ofA)
        try FileManager.default.linkItem(at: fixture.storeBlob, to: ofA)
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/B" })
        try fixture.archiveLinksOnly(model, links: [
            SymlinkRecord(linkPath: "blobs/etag", target: target.replacingOccurrences(of: "<hub>", with: fixture.hub.path)),
        ], folder: "archives/huggingface/unlisted")
        try FileManager.default.removeItem(at: fixture.vault.indexRootURL)

        try await fixture.freeLocalCopy(of: model)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("The last check before a stored file is removed sees an archive that is saved while it scans the repos")
    func lastCheckReadsArchivesLast() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)"))
        let blobs: Set<URL> = [fixture.storeBlob]
        let repoURL = fixture.hub.appendingPathComponent("models--org--B")
        func unused(archives: () throws -> [ArchiveManifest]) -> Set<URL> {
            HuggingFaceSharedBlobStore.storeBlobsStillUnused(blobs, withoutRepoAt: repoURL, archives: archives)
        }
        #expect(unused { [] } == blobs)

        // The repos were scanned before the archives are read, so a repo that can't be read by then doesn't matter.
        let folder = fixture.hub.appendingPathComponent("models--org--A/blobs").path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        #expect(unused {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder)
            return []
        } == blobs)
        #expect(unused { [] }.isEmpty)
    }

    enum NewLink: CaseIterable { case archive, unreadableArchive, unlistedRepo }

    @Test("Cleanup looks for links again right before it removes a stored file", arguments: NewLink.allCases)
    func linkMadeDuringCleanupKeepsBlob(newLink: NewLink) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        var options = fixture.options
        options.keepLocalCopyOnArchive = true
        let manifest = try await fixture.engine.archive(model: model, options: options)
        fixture.setHardLinks(allowed: false) // So the stored file is removed after the repo.
        defer { fixture.setHardLinks(allowed: true) }

        // The link is made while the repo goes to the Trash.
        let vault = fixture.vault, trash = fixture.trash
        let blobURL = fixture.storeBlob
        let newRepo = fixture.hub.appendingPathComponent("models--org--New/blobs")
        let other = manifest.withArchiveFolder("archives/huggingface/other")
        let engine = TransferEngine(vault: vault, database: fixture.database) { url in
            if url.lastPathComponent == "models--org--Solo", newLink == .unlistedRepo {
                try FileManager.default.createDirectory(at: newRepo, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: newRepo.appendingPathComponent("etag"), withDestinationURL: blobURL)
            } else if url.lastPathComponent == "models--org--Solo" {
                let folder = vault.archiveDirectoryURL(for: other)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var json = Data("{".utf8)
                if newLink == .archive {
                    var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(other)) as? [String: Any] ?? [:]
                    fields["archiveId"] = "other"
                    fields["symlinks"] = [["linkPath": "blobs/etag", "target": blobURL.path]]
                    json = try JSONSerialization.data(withJSONObject: fields)
                }
                try json.write(to: folder.appendingPathComponent("archive-manifest.json"))
            }
            return try trash.moveIn(url)
        }
        _ = try await engine.freeLocalSpaceIfArchived(model: model, manifest: manifest, cleanupMode: .moveToTrash)
        #expect(fixture.trash.items == ["models--org--Solo"])
        #expect(fixture.storeBlobExists)
        let audit = try #require(try await fixture.database.fetchAuditLog(limit: 1).first)
        #expect(!audit.detail.contains("separate items"))
    }

    @Test("Weights hard-linked between two caches are reclaimable only with every repo of both")
    func batchAcrossTwoCaches() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let secondHub = fixture.sandbox.homeURL.appendingPathComponent("second-hub")
        try fm.copyItem(at: fixture.hub, to: secondHub)
        let store = secondHub.appendingPathComponent("blobs/c3/\(Self.xetHash)")
        try fm.removeItem(at: store)
        try fm.linkItem(at: fixture.storeBlob, to: store)
        for (old, new) in [("A", "C"), ("B", "D")] {
            try fm.moveItem(at: secondHub.appendingPathComponent("models--org--\(old)"), to: secondHub.appendingPathComponent("models--org--\(new)"))
        }
        let etag = SyntheticSandbox.sha256Hex(Self.weights)
        try Data(["C", "D"].map { "models--org--\($0)/blobs/\(etag)\n" }.joined().utf8).write(to: store.appendingPathExtension("refs"))

        let scan = await fixture.registry.scanAll(env: fixture.sandbox.environment(extraEnv: ["HUGGINGFACE_HUB_CACHE": secondHub.path]))
        try #require(scan.models.map(\.displayName).sorted() == ["org/A", "org/B", "org/C", "org/D"])
        func remaining(_ names: String...) -> Int64 {
            let selected = scan.models.filter { names.contains($0.displayName) }
            return ProviderRegistry.computeBatchReclaimableBytes(
                selected: selected, sharedBlobRefCounts: scan.sharedBlobRefCounts
            ).remainingSharedBytes
        }
        #expect(remaining("org/A", "org/B") == blobBytes)
        #expect(remaining("org/A", "org/B", "org/C") == blobBytes)
        #expect(remaining("org/A", "org/B", "org/C", "org/D") == 0)
    }

    @Test("Weights hard-linked into a custom folder are counted once, and reclaimable only with both models", arguments: [false, true])
    func batchWithHardLinkInCustomFolder(removeCustomFirst: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let before = await fixture.scan()
        let folder = fixture.sandbox.homeURL.appendingPathComponent("my-models")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: fixture.storeBlob, to: folder.appendingPathComponent("weights.gguf"))

        let scan = await fixture.scan(customFolders: [folder.path])
        try #require(scan.models.count == 2)
        #expect(scan.totalLocalAllocatedBytes == before.totalLocalAllocatedBytes)
        for model in scan.models {
            let one = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
            #expect(one.remainingSharedBytes == blobBytes)
            #expect(one.reclaimableBytes == model.reclaimableBytes)
            #expect(model.sharedBytes == blobBytes)
        }
        let both = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(both.remainingSharedBytes == 0)
        #expect(both.reclaimableBytes == scan.totalLocalAllocatedBytes)

        // Whichever goes last frees the weights, although the scan was made while both were there.
        let custom = try #require(scan.models.first { $0.providerId == .custom })
        let repo = try #require(scan.models.first { $0.providerId == .huggingFace })
        let inOrder = removeCustomFirst ? [custom, repo] : [repo, custom]
        #expect(try await fixture.freeLocalCopy(of: inOrder[0]) == inOrder[0].reclaimableBytes)
        #expect(try await fixture.freeLocalCopy(of: inOrder[1]) == inOrder[1].reclaimableBytes + blobBytes)
    }

    @Test("A second name that scans leave out doesn't make a repo's own file shared")
    func ignoredHardLinkInRepo() async throws {
        let fixture = try Fixture(repos: [])
        defer { fixture.sandbox.cleanup() }
        let file = try fixture.sandbox.writeFile(".cache/huggingface/hub/models--org--Solo/blobs/weight.gguf", data: Self.weights)
        try FileManager.default.linkItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("._weight.gguf"))

        let model = try #require(await fixture.scan().models.first)
        #expect(model.sharedBytes == 0)
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
    }

    @Test("Weights that can't go in with the repo are trashed separately, and the audit log names them", arguments: [false, true])
    func separatelyTrashedWeightsAreNamed(whileArchiving: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        // The Trash already has an item with the stored file's name, so the file gets another name there.
        _ = try fixture.trash.moveIn(fixture.sandbox.writeFile("other/\(Self.xetHash)", data: Data("other".utf8)))
        let nameInTrash = Self.xetHash + " 2"
        fixture.setHardLinks(allowed: false)
        defer { fixture.setHardLinks(allowed: true) }

        try await fixture.moveToTrash(model, whileArchiving: whileArchiving)
        #expect(fixture.trash.items == [Self.xetHash, nameInTrash, "models--org--Solo"])
        let audits = try await fixture.database.fetchAuditLog()
        let audit = try #require(audits.first)
        #expect(audit.action == (whileArchiving ? "archive" : "delete_local"))
        #expect(audit.detail.contains("separate items"))
        #expect(audit.detail.hasSuffix(": \(nameInTrash)"))
        #expect(audits.allSatisfy { $0.status == "completed" }) // It replaced the list from before the move.

        for item in [nameInTrash, "models--org--Solo"] { try fixture.trash.putBack(item) }
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        let link = fixture.hub.appendingPathComponent("models--org--Solo/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "../../blobs/c3/\(Self.xetHash)")
        #expect(try #require(await fixture.scan().models.first).sharedBytes == 0) // Its .refs file stayed, so it is still tracked.
    }

    @Test("The audit log shows different names for separate weights whose names in the Trash differ", arguments: [
        ("a\nb", #"a\nb"#), (#"a\nb"#, #"a\\nb"#),
    ])
    func separateNamesAreEscaped(nameInTrash: String, shown: String) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        var options = fixture.options
        options.keepLocalCopyOnArchive = true
        let manifest = try await fixture.engine.archive(model: model, options: options)
        fixture.setHardLinks(allowed: false)
        defer { fixture.setHardLinks(allowed: true) }

        // Stored files are named by their hash, so only the Trash can give one a name that needs escaping.
        let trash = fixture.trash
        let engine = TransferEngine(vault: fixture.vault, database: fixture.database) { url in
            let inTrash = try trash.moveIn(url)
            return url.lastPathComponent == Self.xetHash
                ? inTrash.deletingLastPathComponent().appendingPathComponent(nameInTrash) : inTrash
        }
        _ = try await engine.freeLocalSpaceIfArchived(model: model, manifest: manifest, cleanupMode: .moveToTrash)
        let audit = try #require(try await fixture.database.fetchAuditLog(limit: 1).first)
        #expect(audit.shownDetail.hasSuffix("put these back along with the model's folder: \(shown)"))
    }

    @Test("Nothing goes to the Trash if the list of separate weights can't be saved first", arguments: [false, true])
    func trashNeedsSavedList(whileArchiving: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        fixture.setHardLinks(allowed: false)
        defer { fixture.setHardLinks(allowed: true) }
        try fixture.refuseAuditRecords()

        let error = await #expect(throws: TransferError.self) {
            try await fixture.moveToTrash(model, whileArchiving: whileArchiving)
        }
        let message = try #require(error?.localizedDescription)
        #expect(message.contains("NOT moved to the Trash") && message.contains("disk is full"))
        #expect(fixture.trash.items.isEmpty)
        #expect(fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        #expect(try fixture.vault.loadAllManifests().count == 1)
    }

    @Test("A repo that is one item in the Trash doesn't need the audit log", arguments: [false, true])
    func trashOfOneItemNeedsNoList(whileArchiving: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        try fixture.refuseAuditRecords()

        try await fixture.moveToTrash(model, whileArchiving: whileArchiving)
        #expect(fixture.trash.items == ["models--org--Solo"])
    }

    /// The same is left in the audit log if the app quits after the move.
    @Test("The list of separate weights is still there if the audit log can't be written after the move", arguments: [false, true])
    func listSurvivesFailedFinalRecord(whileArchiving: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        fixture.setHardLinks(allowed: false)
        defer { fixture.setHardLinks(allowed: true) }
        try fixture.refuseAuditRecords(withStatus: "completed")

        try await fixture.moveToTrash(model, whileArchiving: whileArchiving)
        #expect(fixture.trash.items == [Self.xetHash, "models--org--Solo"])
        let audits = try await fixture.database.fetchAuditLog()
        #expect(audits.map(\.status) == ["started"])
        #expect(audits.first?.modelName == model.displayName)
        #expect(audits.first?.detail.hasSuffix(": \(Self.xetHash)") == true)
    }

    @Test("The audit log doesn't ask to put weights back if the repo couldn't be moved to the Trash")
    func failedTrashReplacesList() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        fixture.setHardLinks(allowed: false)
        defer { fixture.setHardLinks(allowed: true) }
        fixture.trash.refuseItems()

        await #expect(throws: CocoaError.self) { try await fixture.moveToTrash(model, whileArchiving: false) }
        #expect(fixture.storeBlobExists)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        let audits = try await fixture.database.fetchAuditLog().filter { $0.action == "delete_local" }
        #expect(audits.map(\.status) == ["failed"])
        #expect(audits.first?.detail.contains(Self.xetHash) == false)
    }

    @Test("A repo that can't be moved to the Trash still works, and leaves nothing unused in the store")
    func failedTrashKeepsRepoWorking() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        fixture.trash.refuseItems()

        await #expect(throws: CocoaError.self) {
            try await fixture.freeLocalCopy(of: model, mode: .moveToTrash)
        }
        #expect(fixture.trash.items.isEmpty)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        #expect(!fixture.storeBlobExists)
        let after = try #require(await fixture.scan().models.first)
        #expect(after.totalBytes == model.totalBytes)
        #expect(after.reclaimableBytes == after.allocatedBytes)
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

    @Test("A hard link and a store link in one repo to the same stored file count its disk space once", arguments: [
        SyntheticSandbox.sha256Hex(weights), "second-etag",
    ], [false, true])
    func hardLinkAndStoreLinkInOneRepo(hardLinked: String, usedByAnotherRepo: Bool) async throws {
        let fixture = try Fixture(repos: usedByAnotherRepo ? ["A", "B"] : ["A"])
        defer { fixture.sandbox.cleanup() }
        func scanRepo() async throws -> (model: LocalModel, scan: ScanResult) {
            let scan = await fixture.scan()
            return (try #require(scan.models.first { $0.displayName == "org/A" }), scan)
        }
        let before = try await scanRepo()

        // Moving the repo to the Trash replaced only one of its two links, and the move then failed.
        try fixture.addLink("models--org--A/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        let replaced = fixture.hub.appendingPathComponent("models--org--A/blobs/\(hardLinked)")
        try FileManager.default.removeItem(at: replaced)
        try FileManager.default.linkItem(at: fixture.storeBlob, to: replaced)

        let (model, scan) = try await scanRepo()
        #expect(model.totalBytes == before.model.totalBytes + Int64(Self.weights.count)) // An archive holds both.
        #expect(model.allocatedBytes == before.model.allocatedBytes)
        #expect(model.files.reduce(0) { $0 + $1.allocatedBytes } == model.allocatedBytes)
        #expect(model.sharedBytes == before.model.sharedBytes)
        #expect(model.reclaimableBytes == before.model.reclaimableBytes)
        #expect(scan.totalLocalAllocatedBytes == before.scan.totalLocalAllocatedBytes)
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch == (model.reclaimableBytes, model.sharedBytes))

        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(fixture.storeBlobExists == usedByAnotherRepo)
    }

    @Test("A stored file is shared if .refs lists only the other repo that uses it", arguments: [false, true])
    func refsLeaveOutOwnLink(hasHardLink: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        if hasHardLink {
            let hardLink = fixture.hub.appendingPathComponent("models--org--A/blobs/second-etag")
            try FileManager.default.linkItem(at: fixture.storeBlob, to: hardLink)
        }
        try fixture.list("B")

        let scan = await fixture.scan()
        let model = try #require(scan.models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch == (model.reclaimableBytes, model.sharedBytes))
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(fixture.storeBlobExists)
    }

    @Test("Whether a link in .refs is the repo's own doesn't depend on how it is spelled", arguments: [
        ("models--org--A/../models--org--B", true), ("./models--org--A", false),
    ])
    func unusualRefsSpelling(listedRepo: String, isShared: Bool) async throws {
        let fixture = try Fixture(repos: isShared ? ["A", "B"] : ["A"])
        defer { fixture.sandbox.cleanup() }
        let etag = SyntheticSandbox.sha256Hex(Self.weights)
        try Data("models--org--A/blobs/\(etag)\n\(listedRepo)/blobs/\(etag)\n".utf8).write(to: fixture.refs)

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == (isShared ? PathHelpers.fileAttributes(at: fixture.storeBlob).allocated : 0))
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(fixture.storeBlobExists == isShared)
    }

    @Test("A second name that scans leave out doesn't make a stored file shared", arguments: [false, true])
    func ignoredNameOfStoredFile(isSymlink: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let ignored = "models--org--Solo/blobs/._weights"
        if isSymlink {
            try fixture.addLink(ignored, to: "../../blobs/c3/\(Self.xetHash)")
        } else {
            try FileManager.default.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent(ignored))
        }

        let model = try #require(await fixture.scan().models.first)
        #expect(model.sharedBytes == 0)
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A stored file is shared even if two repos' links to it are hard links to one symlink")
    func hardLinkedSymlinks() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let links = ["A", "B"].map {
            fixture.hub.appendingPathComponent("models--org--\($0)/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))").path
        }
        try FileManager.default.removeItem(atPath: links[1])
        try #require(linkat(AT_FDCWD, links[0], AT_FDCWD, links[1], 0) == 0)

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(try fixture.snapshotContents("B") == Self.weights)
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

    @Test("A listed link that can't lead to any file doesn't keep the stored one", arguments: [
        (link: "etag", target: "etag", listed: "etag"), // Points to itself.
        (link: "etag", target: "../../version.txt/etag", listed: "etag"), // Goes through a regular file.
        (link: "folder", target: "folder", listed: "folder/etag"), // Is in a folder that points to itself.
    ])
    func unusableListedLinkIsStale(link: String, target: String, listed: String) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let blobs = "models--org--Broken/blobs"
        let blobsURL = fixture.hub.appendingPathComponent(blobs)
        try fm.createDirectory(at: blobsURL, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: fixture.hub.appendingPathComponent("version.txt"))
        try fm.createSymbolicLink(atPath: blobsURL.appendingPathComponent(link).path, withDestinationPath: target)
        let entries = try String(contentsOf: fixture.refs, encoding: .utf8)
        try Data((entries + "\(blobs)/\(listed)\n").utf8).write(to: fixture.refs)

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == 0)
        #expect(model.reclaimableBytes == model.allocatedBytes)
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A repo missing from .refs still keeps the stored file", arguments: ["models--org--B", "datasets--org--B"])
    func unlistedRepoKeepsBlob(folder: String) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let other = fixture.hub.appendingPathComponent(folder)
        if folder != "models--org--B" {
            try FileManager.default.moveItem(at: fixture.hub.appendingPathComponent("models--org--B"), to: other)
        }
        try fixture.list("A")

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(model.sharedBytes == blobBytes)
        #expect(model.reclaimableBytes == model.allocatedBytes - blobBytes)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(try Data(contentsOf: other.appendingPathComponent("snapshots/rev1/model-Q8_0.gguf")) == Self.weights)
    }

    @Test("A link that another repo gets while cleanup reads the archives keeps the stored file")
    func linkMadeWhileReadingArchivesKeepsBlob() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let link = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try FileManager.default.removeItem(at: link)
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/B" })
        func unused(whileReading change: () throws -> Void) -> Set<URL> {
            HuggingFaceSharedBlobStore.storeBlobsUsedOnly(byRepoAt: URL(fileURLWithPath: model.fullPath), files: model.files) {
                try change()
                return []
            }
        }

        #expect(unused {}.map(\.lastPathComponent) == [Self.xetHash])
        #expect(unused {
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../../blobs/c3/\(Self.xetHash)")
        }.isEmpty)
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
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
        if let file { #expect(try Data(contentsOf: other.appendingPathComponent(file)) == Self.weights) }
    }

    @Test("Shared weights are reclaimable only with every repo that links to them, even one that .refs leaves out", arguments: [
        "models--org--C", "datasets--org--C",
    ])
    func batchWithRepoMissingFromRefs(folder: String) async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        if folder != "models--org--C" {
            try FileManager.default.moveItem(
                at: fixture.hub.appendingPathComponent("models--org--C"), to: fixture.hub.appendingPathComponent(folder)
            )
        }
        try fixture.list("A", "B")
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated

        let scan = await fixture.scan()
        func batch(_ models: [LocalModel]) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
            ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        }
        let listed = scan.models.filter { $0.displayName != "org/C" }
        try #require(listed.count == 2)
        #expect(batch(listed).remainingSharedBytes == blobBytes)
        var freed: Int64 = 0
        for model in listed { freed += try await fixture.freeLocalCopy(of: model) }
        #expect(freed == batch(listed).reclaimableBytes)
        #expect(fixture.storeBlobExists)

        // A scan finds models but not datasets, so only a model can be selected too.
        if let unlisted = scan.models.first(where: { $0.displayName == "org/C" }) {
            #expect(batch(scan.models) == (scan.totalLocalAllocatedBytes, 0))
            freed += try await fixture.freeLocalCopy(of: unlisted)
            #expect(freed == scan.totalLocalAllocatedBytes)
            #expect(!fixture.storeBlobExists)
        }
    }

    @Test("A repo's second link that .refs leaves out doesn't stand in for another repo's link")
    func batchWithLinkMissingFromRefs() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try fixture.addLink("models--org--A/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        try fixture.list("A", "B")

        let scan = await fixture.scan()
        let model = try #require(scan.models.first { $0.displayName == "org/A" })
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch.remainingSharedBytes == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        #expect(batch.reclaimableBytes == model.reclaimableBytes)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
    }

    @Test("A repo's own link counts once, however .refs spells it", arguments: [
        "./models--org--Solo//blobs/etag", "models--org--Solo/../models--org--Solo/blobs/etag",
        "MODELS--ORG--SOLO/blobs/etag", // The same link if the volume ignores case, otherwise a stale entry.
        "models--org--Solo/snapshots/rev1/model-Q8_0.gguf", // Leads to the file through the link in `blobs/`.
    ])
    func ownLinkInRefs(listed: String) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try Data((listed.replacingOccurrences(of: "etag", with: Self.etag) + "\n").utf8).write(to: fixture.refs)

        let model = try #require(await fixture.scan().models.first)
        #expect(model.sharedBytes == 0)
        #expect(try await fixture.freeLocalCopy(of: model) == model.allocatedBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A repo's own link counts once, whatever else in the repo leads to the stored file", arguments: [
        (link: "blobs/shard", target: "../../blobs/c3"), ("aaa", "blobs"), ("snapshots/self", ".."),
        ("snapshots/rev1/direct.gguf", "../../../blobs/c3/\(xetHash)"),
        // Scans leave these out.
        ("blobs/.DS_Store", "../../blobs/c3/\(xetHash)"), ("blobs/Some.app/etag", "../../../blobs/c3/\(xetHash)"),
    ])
    func otherLinksInRepoAreNotHolders(link: String, target: String) async throws {
        let fixture = try Fixture(repos: ["Solo", "Other"])
        defer { fixture.sandbox.cleanup() }
        let linkURL = fixture.hub.appendingPathComponent("models--org--Solo").appendingPathComponent(link)
        try FileManager.default.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: target)
        try Data().write(to: fixture.hub.appendingPathComponent("blobs/zz")) // A stray file doesn't matter either.

        let scan = await fixture.scan()
        let both = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(both == (scan.totalLocalAllocatedBytes, 0))

        try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent("models--org--Other"))
        let model = try #require(await fixture.scan().models.first)
        #expect(model.sharedBytes == 0)
        #expect(model.reclaimableBytes == model.allocatedBytes)
    }

    @Test("A repo that lost some of its links since the scan still counts once", arguments: [false, true], [1, 2])
    func linksGoneSinceScan(usedByAnotherRepo: Bool, goneLinks: Int) async throws {
        let fixture = try Fixture(repos: usedByAnotherRepo ? ["A", "B"] : ["A"])
        defer { fixture.sandbox.cleanup() }
        try fixture.addLink("models--org--A/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        for name in ["second-etag", Self.etag].prefix(goneLinks) {
            try FileManager.default.removeItem(at: fixture.hub.appendingPathComponent("models--org--A/blobs/\(name)"))
        }

        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options, checkProcesses: false)
        // The same steps as cleanup, which can't run here because the repo no longer matches an archive.
        let repoURL = URL(fileURLWithPath: model.fullPath)
        let unused = HuggingFaceSharedBlobStore.storeBlobsUsedOnly(byRepoAt: repoURL, files: model.files) { [] }
        try FileManager.default.removeItem(at: repoURL)
        let freed = unused.reduce(0) {
            $0 + HuggingFaceSharedBlobStore.removeIfUnreferenced($1, remove: FileManager.default.removeItem(at:))
        }
        #expect(fixture.storeBlobExists == usedByAnotherRepo)
        #expect(freed + report.sharedLocalBytesRetained == blobBytes)
        #expect(freed == (usedByAnotherRepo ? 0 : blobBytes))
    }

    @Test("A stored file with two names in the store isn't reclaimable if each of two repos uses another name")
    func twoStoreNames() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let secondName = try fixture.addStoredFile(usedOnlyBy: "B").file
        try fm.removeItem(at: secondName)
        try fm.linkItem(at: fixture.storeBlob, to: secondName)
        try fixture.list("A")

        let scan = await fixture.scan()
        try #require(scan.models.count == 2)
        let both = ProviderRegistry.computeBatchReclaimableBytes(selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(both.remainingSharedBytes == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        // Cleanup of A keeps the first name, because B links to the same file. Nothing removes that name later.
        var freed: Int64 = 0
        for model in scan.models { freed += try await fixture.freeLocalCopy(of: model) }
        #expect(freed == both.reclaimableBytes)
        #expect(fixture.storeBlobExists != fm.fileExists(atPath: secondName.path))
    }

    enum OtherHolder: CaseIterable {
        case none, hardLinkInRepo, repoBySecondName, linkInRefsOfSecondName, oddLinkInRefsOfSecondName, oddLinkEndInRefsOfSecondName
        case linkInRefsWithCarriageReturns, oddLinkInRefsWithWindowsLineBreaks, unusedThirdName, hardLinkElsewhere

        var keepsFile: Bool { self != .none && self != .hardLinkInRepo }
    }

    @Test("A stored file that one repo uses by two names in the store counts its disk space once (MM-35)", arguments: OtherHolder.allCases)
    func twoStoreNamesInOneRepo(other: OtherHolder) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let bytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let before = try #require(await fixture.scan().models.first)

        func addName(_ hash: String) throws -> URL {
            let name = fixture.hub.appendingPathComponent("blobs/\(hash.prefix(2))/\(hash)")
            try fm.createDirectory(at: name.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.linkItem(at: fixture.storeBlob, to: name)
            return name
        }
        let hash = String(Self.xetHash.reversed())
        let secondName = try addName(hash)
        var links = ["models--org--A/blobs/second-etag"]
        switch other {
        case .none: break
        case .hardLinkInRepo:
            try fm.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent("models--org--A/blobs/third-etag"))
        case .repoBySecondName: links.append("models--org--B/blobs/etag")
        case .linkInRefsOfSecondName, .linkInRefsWithCarriageReturns: links.append("../outside/blobs/etag")
        // Characters that count as line breaks in text, but not in `.refs`.
        case .oddLinkInRefsOfSecondName, .oddLinkInRefsWithWindowsLineBreaks: links.append("../outside/a\u{2028}b\u{85}c/etag")
        case .oddLinkEndInRefsOfSecondName: links.append("../outside/etag\r")
        case .unusedThirdName: _ = try addName(String(repeating: "d4", count: 32))
        case .hardLinkElsewhere:
            try fm.linkItem(at: fixture.storeBlob, to: fixture.sandbox.homeURL.appendingPathComponent("elsewhere.gguf"))
        }
        for link in links {
            let url = fixture.hub.appendingPathComponent(link)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: secondName.path)
        }
        let lineBreak = switch other {
        case .linkInRefsWithCarriageReturns: "\r"
        case .oddLinkInRefsWithWindowsLineBreaks: "\r\n"
        default: "\n"
        }
        try Data(links.map { $0 + lineBreak }.joined().utf8).write(to: HuggingFaceSharedBlobStore.manifestURL(for: secondName))

        let scan = await fixture.scan()
        let model = try #require(scan.models.first { $0.displayName == "org/A" })
        #expect(model.allocatedBytes == before.allocatedBytes)
        #expect(model.files.reduce(0) { $0 + $1.allocatedBytes } == model.allocatedBytes)
        let copies: Int64 = other == .hardLinkInRepo ? 2 : 1
        #expect(model.totalBytes == before.totalBytes + copies * Int64(Self.weights.count)) // An archive holds each.
        #expect(HuggingFaceSharedBlobStore.storeBlobs(of: model).count == 2)
        #expect(model.sharedBytes == (other.keepsFile ? bytes : 0))
        #expect(model.reclaimableBytes == before.allocatedBytes - model.sharedBytes)
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch == (model.reclaimableBytes, model.sharedBytes))

        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        for link in links.dropFirst() where other != .repoBySecondName {
            #expect(try Data(contentsOf: fixture.hub.appendingPathComponent(link)) == Self.weights)
        }
        if !other.keepsFile {
            #expect(!fixture.storeBlobExists)
            #expect(!fm.fileExists(atPath: secondName.path))
        }
    }

    @Test("A stored file counts as held if one of its names in the store was replaced by another file during the scan (MM-35)")
    func storeNameReplacedDuringScan() throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let link = fixture.hub.appendingPathComponent("models--org--A/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))")
        // `addStoredFile` moves the repo's link, so make another one to the first file.
        let secondName = try fixture.addStoredFile(usedOnlyBy: "A").file
        try fixture.addLink("models--org--A/blobs/second-etag", to: "../../blobs/c3/\(Self.xetHash)")
        try #require(fm.fileExists(atPath: link.path))
        func isHeld() -> Bool {
            HuggingFaceSharedBlobStore.StoreHolders(hubURL: fixture.hub)
                .isHeld([fixture.storeBlob, secondName], outsideRepoAt: fixture.hub.appendingPathComponent("models--org--A"))
        }

        // The scan read both as names of one file. By now they are two, and the first has a hard link elsewhere.
        try fm.linkItem(at: fixture.storeBlob, to: fixture.sandbox.homeURL.appendingPathComponent("elsewhere.gguf"))
        #expect(isHeld())

        try fm.removeItem(at: secondName)
        try fm.removeItem(at: fixture.sandbox.homeURL.appendingPathComponent("elsewhere.gguf"))
        try fm.linkItem(at: fixture.storeBlob, to: secondName)
        #expect(!isHeld())
    }

    @Test("A link in .refs that isn't in a repo keeps the stored file, even if it is a hard link to a repo's own link")
    func linkInRefsOutsideRepos() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let direct = fixture.hub.appendingPathComponent("models--org--Solo/snapshots/rev1/direct.gguf")
        try FileManager.default.createSymbolicLink(at: direct, withDestinationURL: fixture.storeBlob)
        let kept = fixture.hub.appendingPathComponent("blobs/keep")
        try #require(linkat(AT_FDCWD, direct.path, AT_FDCWD, kept.path, 0) == 0)
        try Data("models--org--Solo/blobs/\(Self.etag)\nblobs/keep\n".utf8).write(to: fixture.refs)

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(model.sharedBytes == blobBytes)
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: scan.sharedBlobRefCounts)
        #expect(batch == (model.allocatedBytes - blobBytes, blobBytes))

        // The app doesn't free this repo, because its archive would have a link that leads out. Cleanup keeps the file too.
        try FileManager.default.removeItem(atPath: model.fullPath)
        #expect(HuggingFaceSharedBlobStore.removeIfUnreferenced(fixture.storeBlob, remove: FileManager.default.removeItem(at:)) == 0)
        #expect(fixture.storeBlobExists)
    }

    @Test("A repo that uses another repo's links holds the stored file too", arguments: [
        (link: "models--org--Other/blobs", target: "../models--org--A/blobs"),
        (link: "models--org--Other", target: "models--org--A"),
    ])
    func linkToAnotherReposBlobsKeepsBlob(link: String, target: String) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let linkURL = fixture.hub.appendingPathComponent(link)
        try FileManager.default.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: target)

        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        #expect(model.sharedBytes == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
        #expect(fixture.storeBlobExists)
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
        try fixture.list("A")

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
        try fixture.list("A")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blobs.path)
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })

        #expect(try await fixture.freeLocalCopy(of: model) == model.reclaimableBytes)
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

    @Test("The check before archiving sees which repos use a stored file now, not when it was scanned (MM-28)")
    func previewAfterLinksChange() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let bytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        try fixture.addLink("models--org--A/blobs/second", to: "../../blobs/c3/\(Self.xetHash)")
        let linkOfB = fixture.hub.appendingPathComponent("models--org--B/blobs/\(SyntheticSandbox.sha256Hex(Self.weights))")
        try fm.removeItem(at: linkOfB)
        let model = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        func preview() async -> [Int64] {
            let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options, checkProcesses: false)
            return [report.reclaimableLocalBytes, report.sharedLocalBytesRetained]
        }
        #expect(await preview() == [model.allocatedBytes, 0])

        try fm.createSymbolicLink(atPath: linkOfB.path, withDestinationPath: "../../blobs/c3/\(Self.xetHash)")
        #expect(await preview() == [model.allocatedBytes - bytes, bytes])

        for link in model.files.map(\.relativePath) where link.hasPrefix("blobs/") {
            let linkURL = URL(fileURLWithPath: model.fullPath).appendingPathComponent(link)
            try fm.removeItem(at: linkURL)
            try Self.weights.write(to: linkURL)
        }
        #expect(await preview() == [model.allocatedBytes - bytes, bytes])
    }

    // MARK: - Archives that hold only links to their weights (MM-2)

    private static let etag = SyntheticSandbox.sha256Hex(weights)

    @Test("Cleanup keeps a stored file that a links-only archive needs, so that archive can still be restored")
    func cleanupKeepsBlobNeededByArchive() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let oldArchive = try fixture.archiveLinksOnly(models[0])
        try FileManager.default.removeItem(atPath: models[0].fullPath)

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(report.warnings.contains { $0.severity == .warning && $0.title.contains("org/A") })
        #expect(report.sharedLocalBytesRetained == blobBytes)
        #expect(report.reclaimableLocalBytes == model.allocatedBytes - blobBytes)

        #expect(try await fixture.freeLocalCopy(of: model) == report.reclaimableLocalBytes)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)

        _ = try await fixture.engine.restore(manifest: oldArchive, options: fixture.options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    /// What the app shows for a selection, and the CLI for a provider: the vault was read for every scanned model.
    private func reclaimable(_ selected: [LocalModel], in scan: ScanResult, by archives: KnownArchives) -> Int64 {
        ProviderRegistry.computeBatchReclaimableBytes(
            selected: selected,
            sharedBlobRefCounts: scan.sharedBlobRefCounts,
            keptBlobPaths: SharedFilesNeededByArchives(of: scan.models, by: archives).paths(whenArchiving: selected)
        ).reclaimableBytes
    }

    @Test("A selection doesn't count a stored file that a links-only archive needs, unless the archive will be replaced")
    func selectionLeavesOutBlobNeededByArchive() async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let old = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        try fixture.archiveLinksOnly(old)

        // Archiving A again replaces its archive, so nothing needs the file once all three are gone.
        let all = await fixture.scan()
        #expect(reclaimable(all.models, in: all, by: fixture.knownArchives()) == all.totalLocalAllocatedBytes)

        try FileManager.default.removeItem(atPath: old.fullPath)
        let scan = await fixture.scan()
        try #require(scan.models.count == 2)
        let expected = scan.totalLocalAllocatedBytes - blobBytes
        #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives()) == expected)
        // The app starts with the manifests it saved from the index.
        #expect(reclaimable(scan.models, in: scan, by: KnownArchives(manifests: try fixture.vault.loadAllManifests())) == expected)

        // Archiving B again doesn't replace an archive that the index has lost.
        let ofB = try #require(scan.models.first { $0.displayName == "org/B" })
        try fixture.archiveLinksOnly(ofB)
        try FileManager.default.removeItem(at: fixture.vault.indexRootURL)
        #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives()) == expected)

        var freed: Int64 = 0
        for model in scan.models { freed += try await fixture.freeLocalCopy(of: model) }
        #expect(freed == expected)
        #expect(fixture.storeBlobExists)
    }

    @Test("A stored file that a links-only archive needs isn't reclaimable if the archive's ID only looks like the model's")
    func archiveOfSimilarPathStillNeedsBlob() async throws {
        let fixture = try Fixture(repos: ["caf\u{e9}", "B"])
        defer { fixture.sandbox.cleanup() }
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let scan = await fixture.scan()
        let model = try #require(scan.models.first { $0.displayName == "org/caf\u{e9}" })
        try fixture.archiveLinksOnly(model)
        let archive = try #require(try fixture.vault.loadAllManifests().first)
        #expect(reclaimable(scan.models, in: scan, by: KnownArchives(manifests: [archive])) == scan.totalLocalAllocatedBytes)

        let file = fixture.sandbox.baseURL.appendingPathComponent("similar.json")
        try JSONEncoder().encode(archive).write(to: file)
        // The form that isn't on disk.
        let path = archive.originalRelativePath
        let otherForm = [path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
            .first { !$0.utf8.elementsEqual(path.utf8) }
        try setJSONField("originalRelativePath", to: try #require(otherForm), in: file)
        let similar = try JSONDecoder().decode(ArchiveManifest.self, from: Data(contentsOf: file))
        try #require(similar.modelKey == model.id && !similar.isReplaced(byModelWithID: model.id))
        #expect(reclaimable(scan.models, in: scan, by: KnownArchives(manifests: [similar])) == scan.totalLocalAllocatedBytes - blobBytes)

        // If both models are archived, one of them still replaces the archive.
        let otherModel = LocalModel(
            providerId: model.providerId, displayName: model.displayName, rootPath: model.rootPath,
            relativePath: try #require(otherForm), fullPath: model.fullPath, totalBytes: model.totalBytes,
            allocatedBytes: model.allocatedBytes, fileCount: model.fileCount, files: model.files, symlinks: model.symlinks
        )
        try #require(similar.isReplaced(byModelWithID: otherModel.id))
        for manifest in [archive, similar] {
            let needed = SharedFilesNeededByArchives(of: scan.models + [otherModel], by: KnownArchives(manifests: [manifest]))
            #expect(needed.paths(whenArchiving: scan.models + [otherModel]).isEmpty)
            #expect(needed.paths(whenArchiving: [manifest.isReplaced(byModelWithID: model.id) ? otherModel : model]).count == 1)
        }
    }

    /// Archives `models` like the app, one at a time, and removes the local copies. Returns what the check before that said
    /// it would free, and what it freed.
    private func archiveAll(_ models: [LocalModel], in fixture: Fixture) async throws -> (promised: Int64, freed: Int64) {
        let report = await fixture.engine.preflightArchive(models: models, options: fixture.options, checkProcesses: false)
        try #require(report.archiveOrder.sorted() == Array(models.indices))
        let ordered = report.archiveOrder.map { models[$0] }
        #expect(report.dryRunOperations.filter { $0.verb == "COPY+VERIFY" }.map(\.source) == ordered.map(\.fullPath))
        for model in ordered { _ = try await fixture.engine.archive(model: model, options: fixture.options) }
        let audits = try await fixture.database.fetchAuditLog().filter { $0.action == "archive" }
        #expect(audits.count == models.count)
        return (report.reclaimableLocalBytes, audits.reduce(0) { $0 + $1.bytesReclaimed })
    }

    private func select(_ order: [String], from scan: ScanResult) throws -> [LocalModel] {
        try order.map { name in try #require(scan.models.first { $0.displayName == "org/\(name)" }) }
    }

    @Test("A stored file that only a replaced archive still needs is freed, whichever model is selected first", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func fileNeededByReplacedArchive(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let old = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        try fixture.archiveLinksOnly(old)
        // A was updated since, and doesn't use the stored file any more.
        let ownFile = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try FileManager.default.removeItem(at: ownFile)
        try Data("new weights".utf8).write(to: ownFile)

        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
    }

    @Test("The size leaves out a stored file if two archives each need the other repo's file, so that no order frees both")
    func archivesNeedEachOthersFiles() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let (secondBlob, secondTarget) = try fixture.addStoredFile(usedOnlyBy: "B")
        try fixture.list("A")
        let scan = await fixture.scan()
        let selected = try select(["A", "B"], from: scan)
        let link = "blobs/\(Self.etag)"
        try fixture.archiveLinksOnly(selected[0], links: [SymlinkRecord(linkPath: link, target: secondTarget)])
        try fixture.archiveLinksOnly(selected[1], links: [SymlinkRecord(linkPath: link, target: "../../blobs/c3/\(Self.xetHash)")])

        let expected = scan.totalLocalAllocatedBytes - PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        for order in [selected, selected.reversed()] {
            #expect(reclaimable(order, in: scan, by: fixture.knownArchives()) == expected)
        }
        let (promised, freed) = try await archiveAll(selected.reversed(), in: fixture)
        #expect(promised == expected)
        #expect(freed == expected)
        #expect(fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: secondBlob.path))
    }

    @Test("Reading only the index doesn't forget an archive that it leaves out")
    func indexKeepsUnlistedArchives() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let old = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        let manifest = try fixture.archiveLinksOnly(old)
        try FileManager.default.removeItem(at: fixture.vault.indexFileURL(for: manifest.archiveId))
        try FileManager.default.removeItem(atPath: old.fullPath)
        let scan = await fixture.scan()
        let withoutBlob = scan.totalLocalAllocatedBytes - PathHelpers.fileAttributes(at: fixture.storeBlob).allocated

        let known = fixture.knownArchives().updated(withIndex: try fixture.vault.loadAllManifests(), of: fixture.vault)
        #expect(reclaimable(scan.models, in: scan, by: known) == withoutBlob)
        // It isn't counted twice once the index lists it, and is forgotten if it's then removed from the index.
        let listed = known.updated(withIndex: [manifest], of: fixture.vault)
        #expect(try listed.archives.get().map(\.unlistedFolder) == [nil])
        _ = try fixture.vault.moveToStaging(fixture.vault.archiveDirectoryURL(for: manifest), deleting: "another")
        let staged = fixture.knownArchives()
        #expect(try staged.archives.get().map { $0.unlistedFolder?.hasPrefix(".staging/") } == [true])
        #expect(try staged.updated(withIndex: [manifest], of: fixture.vault).archives.get().map(\.unlistedFolder) == [nil])
        // The index can list another folder with the same archive ID, such as the original of a copy.
        let original = known.updated(withIndex: [manifest.withArchiveFolder("archives/huggingface/original")], of: fixture.vault)
        #expect(try original.archives.get().map(\.unlistedFolder) == [nil, manifest.archiveFolderRelativePath])
        #expect(reclaimable(scan.models, in: scan, by: listed.updated(withIndex: [], of: fixture.vault)) == scan.totalLocalAllocatedBytes)

        // If the index lists it with a manifest that leaves out its links, the one in its folder still counts.
        func withLinks(to targets: [String]) throws -> ArchiveManifest {
            var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: Any])
            fields["symlinks"] = targets.map { ["linkPath": "blobs/\(Self.etag)", "target": $0] }
            return try JSONDecoder().decode(ArchiveManifest.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let withoutLinks = try withLinks(to: [])
        #expect(!withoutLinks.isIncomplete)
        let damaged = known.updated(withIndex: [withoutLinks], of: fixture.vault)
        #expect(try damaged.archives.get().map(\.unlistedFolder) == [nil])
        #expect(reclaimable(scan.models, in: scan, by: damaged) == withoutBlob)
        #expect(reclaimable(scan.models, in: scan, by: damaged.updated(withIndex: [withoutLinks], of: fixture.vault)) == withoutBlob)

        // Two index files can list the same archive. Reading them again and again doesn't add anything.
        var listedTwice = damaged
        for _ in 1...3 { listedTwice = listedTwice.updated(withIndex: [withoutLinks, withoutLinks], of: fixture.vault) }
        let inFolder = try known.archives.get().map(\.manifest)
        #expect(try listedTwice.archives.get().map(\.differentManifests) == [inFolder, inFolder])

        // The manifest in one folder says nothing about another folder with the same archive ID.
        let copy = withoutLinks.withArchiveFolder("archives/huggingface/copy")
        let withCopy = known.updated(withIndex: [withoutLinks, copy], of: fixture.vault)
        #expect(try withCopy.archives.get().map(\.differentManifests.count) == [1, 0])
        #expect(try withCopy.updated(withIndex: [copy], of: fixture.vault).archives.get().map(\.differentManifests.count) == [0])

        // Swift sees these two targets as equal, but they can be different files.
        let spellings = try ["/caf\u{E9}", "/cafe\u{301}"].map { try withLinks(to: [$0]) }
        let bothSpellings = KnownArchives(archives: .success([
            VaultArchive(manifest: withoutLinks, differentManifests: spellings, unlistedFolder: nil),
        ])).updated(withIndex: [withoutLinks], of: fixture.vault)
        #expect(try bothSpellings.archives.get().map(\.differentManifests.count) == [2])

        // An archive that couldn't be read may still be there.
        try Data("{".utf8).write(to: fixture.vault.indexFileURL(for: "damaged"))
        #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives().updated(withIndex: [], of: fixture.vault)) == withoutBlob)
    }

    @Test("A stored file is freed with a repo that links to its own hard link to it, whichever is selected first", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func ownHardLinkAndAnotherRepo(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let link = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: fixture.storeBlob, to: link)

        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Stored files are freed if one old archive needs a file of a model whose old archive needs another's", arguments: [
        ["A", "B", "C"], ["C", "B", "A"], ["B", "C", "A"],
    ])
    func chainOfReplacedArchives(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        let (thirdBlob, thirdTarget) = try fixture.addStoredFile(usedOnlyBy: "C")
        let (secondBlob, _) = try fixture.addStoredFile(usedOnlyBy: "B", hash: String(repeating: "d4", count: 32))
        try fixture.list("A")
        let scan = await fixture.scan()
        let models = try select(["A", "B"], from: scan)
        let link = "blobs/\(Self.etag)"
        // Only B, A, C works.
        try fixture.archiveLinksOnly(models[0], links: [SymlinkRecord(linkPath: link, target: thirdTarget)])
        try fixture.archiveLinksOnly(models[1], links: [SymlinkRecord(linkPath: link, target: "../../blobs/c3/\(Self.xetHash)")])

        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        for blob in [fixture.storeBlob, secondBlob, thirdBlob] { #expect(!FileManager.default.fileExists(atPath: blob.path)) }
    }

    @Test("An index entry whose path changed only in case is for the same archive only if the share ignores case", arguments: [false, true], [false, true])
    func indexEntryInAnotherCase(isCaseSensitive: Bool, isStaged: Bool) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let volume = isCaseSensitive ? try CaseSensitiveVolume() : nil
        defer { volume?.cleanup() }
        let manifest = try fixture.archiveLinksOnly(try #require(await fixture.scan().models.first))
        // The manifest in the folder has links that the index leaves out.
        try setJSONField("symlinks", to: [Any](), in: fixture.vault.indexFileURL(for: manifest.archiveId))
        let folder = manifest.archiveFolderRelativePath, inCapitals = folder.uppercased()
        var vault = fixture.vault
        if let volume {
            vault = VaultStore(rootURL: volume.url.appendingPathComponent("ModelVault"))
            let fm = FileManager.default
            try fm.copyItem(at: fixture.vault.rootURL, to: vault.rootURL)
            let other = vault.rootURL.appendingPathComponent(inCapitals)
            try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: vault.rootURL.appendingPathComponent(folder), to: other)
            // Links don't make the share ignore case.
            try fm.createSymbolicLink(atPath: vault.rootURL.path + "/INDEX", withDestinationPath: "index")
        }
        if isStaged { _ = try vault.moveToStaging(vault.archiveDirectoryURL(for: manifest), deleting: "another") }
        let known = KnownArchives(in: vault, index: vault.loadManifestIndex)
        #expect(try known.archives.get().filter { $0.unlistedFolder == nil }.map(\.differentManifests.count) == [1])

        let entries = try vault.loadAllManifests().map { $0.withArchiveFolder(inCapitals) }
        let updated = known.updated(withIndex: entries, of: vault)
        #expect(try updated.archives.get().filter { $0.unlistedFolder == nil }.map(\.differentManifests.count) == [isCaseSensitive ? 0 : 1])

        if isCaseSensitive, !isStaged {
            let link = vault.rootURL.appendingPathComponent("ARCHIVES")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "archives")
            let throughLink = entries.map { $0.withArchiveFolder("ARCHIVES/" + folder.split(separator: "/").dropFirst().joined(separator: "/")) }
            let sameFolder = known.updated(withIndex: throughLink, of: vault)
            #expect(try sameFolder.archives.get().map(\.differentManifests.count) == [1])
        }
    }

    @Test("Pre-flight finds an archive in the index if its entry has the folder path in another case", arguments: [false, true])
    func listedArchiveInAnotherCase(isListedLater: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        let model = try #require(select(["A"], from: scan).first)
        let manifest = try fixture.archiveLinksOnly(model)
        let indexFile = fixture.vault.indexFileURL(for: manifest.archiveId)
        try setJSONField("archiveFolderRelativePath", to: manifest.archiveFolderRelativePath.uppercased(), in: indexFile)
        let entries = try fixture.vault.loadAllManifests()
        let ignoresCase = FileManager.default.fileExists(atPath: fixture.vault.rootURL.path + "/INDEX")
        if isListedLater { try FileManager.default.removeItem(at: indexFile) }

        var known = fixture.knownArchives()
        if isListedLater {
            #expect(try known.archives.get().map { $0.unlistedFolder != nil } == [true])
            known = known.updated(withIndex: entries, of: fixture.vault)
        }
        guard ignoresCase else { return }
        #expect(try known.archives.get().map(\.unlistedFolder) == [nil])
        #expect(try known.archives.get().map(\.differentManifests.count) == [0])
        // Archiving both models again replaces the archive, so nothing needs the stored file any more.
        #expect(reclaimable(scan.models, in: scan, by: known) == scan.totalLocalAllocatedBytes)
    }

    @Test("A link target whose accents are spelled differently in the archive's folder isn't overlooked", arguments: [false, true])
    func otherAccentsInLinkTarget(isInOtherCase: Bool) async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        let manifest = try fixture.archiveLinksOnly(model, links: [SymlinkRecord(linkPath: "blobs/\(Self.etag)", target: "/caf\u{E9}")])
        let indexFile = fixture.vault.indexFileURL(for: manifest.archiveId)
        try setJSONField("symlinks", to: [["linkPath": "blobs/\(Self.etag)", "target": "/cafe\u{301}"]], in: indexFile)
        if isInOtherCase, FileManager.default.fileExists(atPath: fixture.vault.rootURL.path + "/INDEX") {
            try setJSONField("archiveFolderRelativePath", to: manifest.archiveFolderRelativePath.uppercased(), in: indexFile)
        }
        #expect(try fixture.knownArchives().archives.get().map(\.differentManifests.count) == [1])
    }

    @Test("An index entry whose path doesn't lead into the vault any more isn't matched in another case")
    func unreachableIndexEntryInAnotherCase() async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let manifest = try fixture.archiveLinksOnly(try #require(await fixture.scan().models.first))
        let indexFile = fixture.vault.indexFileURL(for: manifest.archiveId)
        try setJSONField("symlinks", to: [Any](), in: indexFile)
        try setJSONField("archiveFolderRelativePath", to: "gone/../\(manifest.archiveFolderRelativePath)", in: indexFile)
        let folder = fixture.vault.rootURL.appendingPathComponent("gone")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let known = fixture.knownArchives()
        #expect(try known.archives.get().map(\.differentManifests.count) == [1])
        try FileManager.default.removeItem(at: folder)

        let entries = try fixture.vault.loadAllManifests()
        let inCapitals = entries.map { $0.withArchiveFolder($0.archiveFolderRelativePath.uppercased()) }
        #expect(try known.updated(withIndex: entries, of: fixture.vault).archives.get().map(\.differentManifests.count) == [1])
        #expect(try known.updated(withIndex: inCapitals, of: fixture.vault).archives.get().map(\.differentManifests.count) == [0])
    }

    /// The names of a stored file in the store that each repo uses.
    enum NameUse: CaseIterable {
        case oneUsesBoth, oneUsesBothAndTwoUseOneEach, bothUseBoth, eachUsesOne

        var namesByRepo: [(repo: String, names: [Int])] {
            switch self {
            case .oneUsesBoth: [("A", [0, 1]), ("B", [1])]
            case .oneUsesBothAndTwoUseOneEach: [("A", [0, 1]), ("B", [0]), ("C", [1])]
            case .bothUseBoth: [("A", [0, 1]), ("B", [0, 1])]
            case .eachUsesOne: [("A", [0]), ("B", [1])]
            }
        }
    }

    @Test("A stored file with two names in the store is freed if a selected repo uses both, whichever is selected first (MM-35)",
          arguments: NameUse.allCases, [false, true])
    func twoStoreNamesInSelection(use: NameUse, isReversed: Bool) async throws {
        let repos = use.namesByRepo.map(\.repo)
        let fixture = try Fixture(repos: repos)
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let hash = String(Self.xetHash.reversed())
        let secondName = fixture.hub.appendingPathComponent("blobs/\(hash.prefix(2))/\(hash)")
        try fm.createDirectory(at: secondName.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.linkItem(at: fixture.storeBlob, to: secondName)
        let names = [fixture.storeBlob, secondName]
        var entries = ["", ""]
        for (repo, used) in use.namesByRepo {
            try fm.removeItem(at: fixture.hub.appendingPathComponent("models--org--\(repo)/blobs/\(Self.etag)"))
            for (index, name) in used.enumerated() {
                let link = "models--org--\(repo)/blobs/\(index == 0 ? Self.etag : "second-etag")"
                try fm.createSymbolicLink(atPath: fixture.hub.appendingPathComponent(link).path, withDestinationPath: names[name].path)
                entries[name] += link + "\n"
            }
        }
        for (name, text) in zip(names, entries) { try Data(text.utf8).write(to: HuggingFaceSharedBlobStore.manifestURL(for: name)) }

        let scan = await fixture.scan()
        let bytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        let selected = try select(isReversed ? repos.reversed() : repos, from: scan)
        // Another repo still uses the file if any is left out.
        for left in selected {
            let rest = selected.filter { $0.id != left.id }
            #expect(reclaimable(rest, in: scan, by: .none) == rest.reduce(0) { $0 + $1.allocatedBytes - bytes })
        }
        let isFreed = use != .eachUsesOne
        let expected = scan.totalLocalAllocatedBytes - (isFreed ? 0 : bytes)
        #expect(reclaimable(selected, in: scan, by: .none) == expected)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == expected)
        #expect(freed == expected)
        #expect(names.contains { fm.fileExists(atPath: $0.path) } == !isFreed)
    }

    @Test("A selected folder with one of a stored file's two names doesn't change what the repos free by the other (MM-35)")
    func folderWithOneOfTwoStoreNames() {
        let paths = ["ab", "cd"].map { "/hub/blobs/\($0)/\(String(repeating: $0, count: 32))" }
        func model(_ provider: ProviderID, _ name: String, listing paths: [String]) -> LocalModel {
            LocalModel(
                providerId: provider, displayName: name, rootPath: "/hub", relativePath: name, fullPath: "/hub/\(name)",
                totalBytes: 4096 * Int64(paths.count), allocatedBytes: 4096, fileCount: paths.count,
                files: paths.enumerated().map { index, path in
                    ModelFileRecord(
                        relativePath: "blobs/\(index)", absolutePath: path, sizeBytes: 4096, allocatedBytes: index == 0 ? 4096 : 0,
                        isSharedBlob: true, hardLinkID: "1:2"
                    )
                }
            )
        }
        let both = model(.huggingFace, "models--org--A", listing: paths)
        let one = model(.huggingFace, "models--org--B", listing: [paths[0]])
        let folder = model(.custom, "folder", listing: [paths[0]])
        // Each repo counts for both names.
        var counts = ["1:2": 4]
        for path in paths { counts[ProviderRegistry.storeNameKey(Data(path.utf8), ofFile: "1:2")] = 2 }
        func batch(_ selected: [LocalModel]) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
            ProviderRegistry.computeBatchReclaimableBytes(selected: selected, sharedBlobRefCounts: counts)
        }
        #expect(batch([one, both, folder]) == (4096, 0))
        #expect(batch([one, both]) == (4096, 0))
        #expect(batch([both, folder]) == (0, 4096))
        #expect(batch([one, folder]) == (0, 4096))
    }

    @Test("What an old archive needs of a repo outside the selection doesn't change the size or the order")
    func archiveNeedsFileOutsideSelection() async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        let (secondBlob, secondTarget) = try fixture.addStoredFile(usedOnlyBy: "C")
        try fixture.list("A")
        let old = try select(["A", "B"], from: await fixture.scan())
        let link = "blobs/\(Self.etag)"
        try fixture.archiveLinksOnly(old[0], links: [SymlinkRecord(linkPath: link, target: secondTarget)])
        try fixture.archiveLinksOnly(old[1], links: [SymlinkRecord(linkPath: link, target: "../../blobs/c3/\(Self.xetHash)")])
        let ownFile = URL(fileURLWithPath: old[1].fullPath).appendingPathComponent(link)
        try FileManager.default.removeItem(at: ownFile)
        try Data("new weights".utf8).write(to: ownFile)

        let scan = await fixture.scan()
        let selected = try select(["A", "B"], from: scan)
        let expected = selected.reduce(0) { $0 + $1.allocatedBytes }
        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == expected)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == expected)
        #expect(freed == expected)
        #expect(!fixture.storeBlobExists)
        #expect(FileManager.default.fileExists(atPath: secondBlob.path))
    }

    @Test("A link to a repo's hard link doesn't keep a stored file if another model that uses it is archived later", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func linkToHardLinkWithTwoUsers(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent("models--org--A/blobs/alias"))
        let dataset = fixture.hub.appendingPathComponent("datasets--org--D/blobs")
        try fm.createDirectory(at: dataset, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: dataset.path + "/etag", withDestinationPath: "../../models--org--A/blobs/alias")

        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: .none) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A link to a repo's hard link doesn't keep a stored file if the link is in a model that is archived earlier", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func linkToHardLinkFromSelectedModel(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try fixture.list("A")
        let fm = FileManager.default
        try fm.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent("models--org--A/blobs/alias"))
        let repo = fixture.hub.appendingPathComponent("models--org--B")
        let weights = repo.appendingPathComponent("blobs/\(Self.etag)")
        try fm.removeItem(at: weights)
        try Data(repeating: 7, count: 8192).write(to: weights)
        // Archives leave this out, so it doesn't make B's archive incomplete.
        try fm.createSymbolicLink(atPath: repo.path + "/.Trashes", withDestinationPath: "../models--org--A/blobs/alias")

        let scan = await fixture.scan()
        let linked = try select(["A"], from: scan)
        let storedBytes = Int64(try fileStatus(fixture.storeBlob.path, followLinks: false).st_blocks) * 512
        #expect(reclaimable(linked, in: scan, by: .none) == linked[0].allocatedBytes - storedBytes)
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: .none) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A link in a selected model doesn't affect the order if that model uses the file itself", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func linksBetweenSelectedModels(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let (otherBlob, _) = try fixture.addStoredFile(usedOnlyBy: "A")
        let fm = FileManager.default
        let repos = ["A", "B"].map { fixture.hub.appendingPathComponent("models--org--\($0)") }
        let target = "../../blobs/c3/\(Self.xetHash)"
        try fm.createSymbolicLink(atPath: repos[0].path + "/blobs/second", withDestinationPath: target)
        try Data("models--org--A/blobs/second\nmodels--org--B/blobs/\(Self.etag)\n".utf8).write(to: fixture.refs)
        try fm.linkItem(at: otherBlob, to: repos[0].appendingPathComponent("blobs/alias"))
        try fm.linkItem(at: fixture.storeBlob, to: repos[1].appendingPathComponent("blobs/alias"))
        try fm.createSymbolicLink(atPath: repos[0].path + "/.Trashes", withDestinationPath: "../models--org--B/blobs/alias")
        try fm.createSymbolicLink(atPath: repos[1].path + "/.Trashes", withDestinationPath: "../models--org--A/blobs/alias")

        // Only B, A works: only A uses the other file, so B's link to it must be gone by then. A uses both.
        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: .none) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        for blob in [fixture.storeBlob, otherBlob] { #expect(!fm.fileExists(atPath: blob.path)) }
    }

    @Test("Every stored file is freed if selected models link to each other's hard links and one replaces an old archive", arguments: [
        ["A", "B", "C"], ["C", "B", "A"],
    ])
    func linksBetweenSelectedModelsAndOldArchive(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        let (otherBlob, target) = try fixture.addStoredFile(usedOnlyBy: "A")
        try fixture.list("B", "C")
        let fm = FileManager.default
        let repos = ["A", "C"].map { fixture.hub.appendingPathComponent("models--org--\($0)") }
        try fm.linkItem(at: otherBlob, to: repos[0].appendingPathComponent("blobs/alias"))
        try fm.linkItem(at: fixture.storeBlob, to: repos[1].appendingPathComponent("blobs/alias"))
        try fm.createSymbolicLink(atPath: repos[0].path + "/.Trashes", withDestinationPath: "../models--org--C/blobs/alias")
        try fm.createSymbolicLink(atPath: repos[1].path + "/.Trashes", withDestinationPath: "../models--org--A/blobs/alias")

        // Only C, B, A works: C's link and B's old archive need the file that only A uses.
        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        try fixture.archiveLinksOnly(
            try select(["B"], from: scan)[0], links: [SymlinkRecord(linkPath: "blobs/\(Self.etag)", target: target)]
        )
        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        for blob in [fixture.storeBlob, otherBlob] { #expect(!fm.fileExists(atPath: blob.path)) }
    }

    @Test("A link to another repo's hard link doesn't keep a stored file that the other repo doesn't use", arguments: [
        ["A", "B"], ["B", "A"],
    ])
    func linkToHardLinkOfRepoOutsideStore(order: [String]) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        // Like a repo that was put back from the Trash.
        let ownFile = fixture.hub.appendingPathComponent("models--org--A/blobs/\(Self.etag)")
        try fm.removeItem(at: ownFile)
        try fm.linkItem(at: fixture.storeBlob, to: ownFile)
        let dataset = fixture.hub.appendingPathComponent("datasets--org--D/blobs")
        try fm.createDirectory(at: dataset, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: dataset.path + "/etag", withDestinationPath: "../../models--org--A/blobs/\(Self.etag)")

        let scan = await fixture.scan()
        let selected = try select(order, from: scan)
        #expect(reclaimable(selected, in: scan, by: .none) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
    }

    @Test("A stored file counts as reclaimable with a repo that links to its own hard link to it under a name that scans skip")
    func skippedHardLinkAndAnotherRepo() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        try fixture.list("A")
        let repo = fixture.hub.appendingPathComponent("models--org--B")
        let ownFile = repo.appendingPathComponent("blobs/\(Self.etag)")
        try FileManager.default.removeItem(at: ownFile)
        try Data("other weights".utf8).write(to: ownFile)
        try FileManager.default.linkItem(at: fixture.storeBlob, to: repo.appendingPathComponent(".DS_Store"))
        try FileManager.default.createSymbolicLink(atPath: repo.path + "/.Trashes", withDestinationPath: ".DS_Store")

        let scan = await fixture.scan()
        let selected = try select(["A", "B"], from: scan)
        #expect(reclaimable(selected, in: scan, by: .none) == scan.totalLocalAllocatedBytes)
        // The audit log doesn't count names that scans skip, so check the disk.
        #expect(try await archiveAll(selected, in: fixture).promised == scan.totalLocalAllocatedBytes)
        #expect(!fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: repo.path))
    }

    @Test("A plain hard link that no link leads to doesn't keep a stored file until its repo is archived too")
    func plainHardLinkInAnotherRepo() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let (secondBlob, secondTarget) = try fixture.addStoredFile(usedOnlyBy: "B")
        try fixture.list("A")
        try FileManager.default.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent("models--org--B/blobs/plain"))
        let scan = await fixture.scan()
        let selected = try select(["A", "B"], from: scan)
        // Makes A go first, because its old archive needs B's file.
        try fixture.archiveLinksOnly(selected[0], links: [SymlinkRecord(linkPath: "blobs/\(Self.etag)", target: secondTarget)])

        #expect(reclaimable(selected, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        let (promised, freed) = try await archiveAll(selected, in: fixture)
        #expect(promised == scan.totalLocalAllocatedBytes)
        #expect(freed == promised)
        #expect(!fixture.storeBlobExists)
        #expect(!FileManager.default.fileExists(atPath: secondBlob.path))
    }

    @Test("A repo that links to another repo's hard link to a stored file keeps the stored file")
    func linkToAnotherReposHardLink() async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.linkItem(at: fixture.storeBlob, to: fixture.hub.appendingPathComponent("models--org--A/blobs/alias"))
        let dataset = fixture.hub.appendingPathComponent("datasets--org--D/blobs")
        try fm.createDirectory(at: dataset, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: dataset.path + "/etag", withDestinationPath: "../../models--org--A/blobs/alias")

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(model.sharedBytes == blobBytes)
        #expect(reclaimable([model], in: scan, by: .none) == model.allocatedBytes - blobBytes)
        let (promised, freed) = try await archiveAll([model], in: fixture)
        #expect(promised == model.allocatedBytes - blobBytes)
        #expect(freed == promised)
        #expect(fixture.storeBlobExists)
    }

    @Test("An archive that is left in .staging still counts if the vault lost everything else")
    func archiveLeftInStaging() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let old = try #require(await fixture.scan().models.first { $0.displayName == "org/A" })
        let manifest = try fixture.archiveLinksOnly(old)
        _ = try fixture.vault.moveToStaging(fixture.vault.archiveDirectoryURL(for: manifest), deleting: "another")
        for lost in [fixture.vault.metadataURL, fixture.vault.indexRootURL, fixture.vault.archivesRootURL] { try fm.removeItem(at: lost) }
        try fm.removeItem(atPath: old.fullPath)

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let expected = model.allocatedBytes - PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(reclaimable([model], in: scan, by: fixture.knownArchives()) == expected)
        let (promised, freed) = try await archiveAll([model], in: fixture)
        #expect(promised == expected)
        #expect(freed == expected)
        #expect(fixture.storeBlobExists)
    }

    @Test("A selection counts no stored file if an archive can't be read, and all of them if there is no archive")
    func selectionWithUnreadableVault() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        let fm = FileManager.default
        let vaultPath = fixture.vault.rootURL.path
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultPath)
            fixture.sandbox.cleanup()
        }
        let scan = await fixture.scan()
        let withoutBlob = scan.totalLocalAllocatedBytes - PathHelpers.fileAttributes(at: fixture.storeBlob).allocated

        let missing = fixture.knownArchives()
        guard case VaultStoreError.vaultNotMounted? = missing.error else {
            Issue.record("Expected vaultNotMounted, got \(String(describing: missing.error))")
            return
        }
        #expect(reclaimable(scan.models, in: scan, by: missing) == scan.totalLocalAllocatedBytes)
        #expect(reclaimable(scan.models, in: scan, by: .none) == scan.totalLocalAllocatedBytes)

        // The folder for the vault is there, but nothing has been archived yet.
        try fm.createDirectory(atPath: vaultPath, withIntermediateDirectories: true)
        #expect(fixture.knownArchives().error == nil)
        #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives()) == scan.totalLocalAllocatedBytes)
        for permissions in [0o000, 0o444] { // With the second, the names in the folder can be read, but nothing else.
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: vaultPath)
            #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives()) == withoutBlob)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultPath)

        try fixture.vault.ensureInitialized()
        try Data("{".utf8).write(to: fixture.vault.indexFileURL(for: "damaged"))
        #expect(fixture.knownArchives().error != nil)
        #expect(reclaimable(scan.models, in: scan, by: fixture.knownArchives()) == withoutBlob)
    }

    @Test("An archive keeps a stored file wherever its link is and however it leads there", arguments: [
        (link: "blobs/etag", target: "../../blobs/c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "./../../models--org--A/../blobs/c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "../../models--org--B/blobs/\(etag)", keeps: true),
        (link: "snapshots/rev1/direct.gguf", target: "../../../blobs/c3/\(xetHash)", keeps: true),
        (link: "snapshots/shard", target: "../../blobs/c3", keeps: true),
        (link: "blobs/etag", target: "../../blobs/c3/\(xetHash)/", keeps: true), // Can't be opened, but names the file.
        // Goes through a link to a folder outside the cache and then ".."; nothing exists at the path by name (MM-65).
        (link: "blobs/etag", target: "<elsewhere>/alias/../c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "<elsewhere>/alias/../c3/\(xetHash)/", keeps: true),
        (link: "blobs/etag", target: "<elsewhere>/alias/../c3/\(xetHash)/.", keeps: true),
        (link: "snapshots/shard", target: "<elsewhere>/alias/..", keeps: true),
        (link: "blobs/etag", target: "../../../../../elsewhere/alias/../c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "./../../../../../elsewhere/alias/../c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "../blobs/../../../../../elsewhere/alias/../c3/\(xetHash)", keeps: true),
        (link: "blobs/etag", target: "<elsewhere>/alias/../aa/\(String(repeating: "aa", count: 32))", keeps: false),
        (link: "blobs/etag", target: "../../blobs/aa/\(String(repeating: "aa", count: 32))", keeps: false),
        (link: "snapshots/rev1/model.gguf", target: "../../blobs/\(etag)", keeps: false),
    ])
    func archivedLinkKeepsBlob(link: String, target: String, keeps: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let elsewhere = fixture.sandbox.homeURL.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: elsewhere.appendingPathComponent("alias").path,
            withDestinationPath: fixture.storeBlob.deletingLastPathComponent().path
        )
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let resolvedTarget = target.replacingOccurrences(of: "<elsewhere>", with: elsewhere.path)
        try fixture.archiveLinksOnly(models[0], links: [SymlinkRecord(linkPath: link, target: resolvedTarget)])
        try fm.removeItem(atPath: models[0].fullPath)

        let report = await fixture.engine.preflightArchive(models: [models[1]], options: fixture.options, checkProcesses: false)
        let freed = try await fixture.freeLocalCopy(of: models[1])
        #expect(freed == report.reclaimableLocalBytes)
        #expect(!fm.fileExists(atPath: models[1].fullPath))
        #expect(fixture.storeBlobExists == keeps)
    }

    enum ArchivedFolderLinkCase: CaseIterable {
        case relative, caseVariant, duplicateOverride, absoluteIntoRepo, reenterRepo
    }

    @Test("An archive's link through another archived folder link and '..' keeps the stored file (MM-65)",
          arguments: ArchivedFolderLinkCase.allCases)
    func archivedLinkThroughArchivedFolderLinkKeepsBlob(scenario: ArchivedFolderLinkCase) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        // The folder link leads to an empty folder inside the shard, so only the second link's ".." reaches the stored file.
        try fm.createDirectory(at: fixture.hub.appendingPathComponent("blobs/c3/empty"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fixture.hub.appendingPathComponent("blobs/aa/empty"), withIntermediateDirectories: true)
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let links: [SymlinkRecord] = switch scenario {
        case .relative:
            [
                SymlinkRecord(linkPath: "snapshots/alias", target: "../../blobs/c3/empty"),
                SymlinkRecord(linkPath: "blobs/etag", target: "../snapshots/alias/../\(Self.xetHash)"),
            ]
        case .caseVariant:
            [
                SymlinkRecord(linkPath: "snapshots/Alias", target: "../../blobs/c3/empty"),
                SymlinkRecord(linkPath: "blobs/etag", target: "../snapshots/alias/../\(Self.xetHash)"),
            ]
        case .duplicateOverride:
            // Restore writes links in order, so the second alias wins.
            [
                SymlinkRecord(linkPath: "snapshots/alias", target: "../../blobs/aa/empty"),
                SymlinkRecord(linkPath: "snapshots/alias", target: "../../blobs/c3/empty"),
                SymlinkRecord(linkPath: "blobs/etag", target: "../snapshots/alias/../\(Self.xetHash)"),
            ]
        case .absoluteIntoRepo:
            [
                SymlinkRecord(linkPath: "snapshots/alias", target: "../../blobs/c3/empty"),
                SymlinkRecord(linkPath: "blobs/etag", target: "\(fixture.hub.path)/models--org--A/snapshots/alias/../\(Self.xetHash)"),
            ]
        case .reenterRepo:
            [
                SymlinkRecord(linkPath: "snapshots/alias", target: "../../blobs/c3/empty"),
                SymlinkRecord(linkPath: "blobs/etag", target: "../../models--org--A/snapshots/alias/../\(Self.xetHash)"),
            ]
        }
        try fixture.archiveLinksOnly(models[0], links: links)
        try fm.removeItem(atPath: models[0].fullPath)

        let report = await fixture.engine.preflightArchive(models: [models[1]], options: fixture.options, checkProcesses: false)
        let freed = try await fixture.freeLocalCopy(of: models[1])
        #expect(freed == report.reclaimableLocalBytes)
        #expect(!fm.fileExists(atPath: models[1].fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("Cleanup target resolution keeps exact-case paths distinct from case-folded and /private/opt aliases (MM-65)")
    func cleanupTargetPathsCaseSensitiveAndPrivateEdgeCases() {
        func manifest(originalRoot: String = "/hub", symlinks: [SymlinkRecord]) -> ArchiveManifest {
            ArchiveManifest(
                archiveId: "a", providerId: .huggingFace, displayName: "org/A", metadata: ModelMetadata(),
                originalRoot: originalRoot, originalRelativePath: "models--org--A",
                archiveFolderRelativePath: "archives/huggingface/a",
                archivedAt: Date(timeIntervalSince1970: 1_700_000_000), totalBytes: 0, files: [], symlinks: symlinks
            )
        }

        // Case-sensitive distinct sibling repo (models--org--a vs models--org--A) keeps its as-written path.
        let sibling = manifest(symlinks: [
            SymlinkRecord(linkPath: "weights", target: "/hub/models--org--a/alias/../\(Self.xetHash)"),
        ])
        let siblingPaths = sibling.cleanupTargetPaths(inRoot: "/hub").flatMap(\.paths)
        #expect(siblingPaths.contains("/hub/models--org--a/alias/../\(Self.xetHash)"))

        // Separate /opt/hub directory is not collapsed when hub root is /private/opt/hub.
        let privateOpt = manifest(originalRoot: "/private/opt/hub", symlinks: [
            SymlinkRecord(linkPath: "weights", target: "/opt/hub/models--org--A/alias/../\(Self.xetHash)"),
        ])
        let privateOptPaths = privateOpt.cleanupTargetPaths(inRoot: "/private/opt/hub").flatMap(\.paths)
        #expect(privateOptPaths.contains("/opt/hub/models--org--A/alias/../\(Self.xetHash)"))

        // Case-folded link D does not shadow real directory d containing exact link d/g.
        let foldedDir = manifest(symlinks: [
            SymlinkRecord(linkPath: "D", target: "/tmp/empty"),
            SymlinkRecord(linkPath: "d/g", target: "/hub/blobs/c3/empty"),
            SymlinkRecord(linkPath: "weights", target: "d/g/../\(Self.xetHash)"),
        ])
        let foldedDirPaths = foldedDir.cleanupTargetPaths(inRoot: "/hub").flatMap(\.paths)
        #expect(foldedDirPaths.contains("/hub/blobs/c3/empty/../\(Self.xetHash)"))

        // Exact-case chain is never dropped by speculative case-folded decoy branches.
        let decoyChain = manifest(symlinks: [
            SymlinkRecord(linkPath: "x", target: "real"),
            SymlinkRecord(linkPath: "X", target: "decoy"),
            SymlinkRecord(linkPath: "decoy/q", target: "."),
            SymlinkRecord(linkPath: "decoy/Q", target: "./."),
            SymlinkRecord(linkPath: "real/q", target: "."),
            SymlinkRecord(linkPath: "real/y", target: "/hub/blobs/c3/empty"),
            SymlinkRecord(linkPath: "real/Y", target: "/hub/blobs/aa/empty"),
            SymlinkRecord(linkPath: "weights", target: "x/q/q/q/q/q/q/q/y/../\(Self.xetHash)"),
        ])
        let decoyPaths = decoyChain.cleanupTargetPaths(inRoot: "/hub").flatMap(\.paths)
        #expect(decoyPaths.contains("/hub/blobs/c3/empty/../\(Self.xetHash)"))

        // leadsWhereItsNameSays stays exact-case so restore still requires a folder for data/weights when Data is a link.
        let trailingSlash = manifest(symlinks: [
            SymlinkRecord(linkPath: "Data", target: "alt"),
            SymlinkRecord(linkPath: "data/weights", target: "../../outside.bin/"),
        ])
        #expect(trailingSlash.leadsWhereItsNameSays(trailingSlash.symlinks[1]))
    }

    @Test("Cleanup keeps the stored file when an archive's index file can't be read")
    func unreadableArchiveKeepsBlob() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        try fixture.vault.ensureInitialized()
        try Data("{".utf8).write(to: fixture.vault.indexFileURL(for: "damaged\n[OK]\\\u{202E}"))

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        let warning = try #require(report.warnings.first { $0.title == "Shared Hugging Face files will stay on Mac" })
        #expect(warning.detail.contains(#": damaged\n[OK]\\\u{202E}.json: "#)) // Escaped only once.
        #expect(!warning.detail.contains("\n"))
        #expect(try await fixture.freeLocalCopy(of: model) == report.reclaimableLocalBytes)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("A links-only archive fails verification, can't free the local copy, and is fixed by archiving again")
    func linksOnlyArchiveIsNotHealthy() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        let oldArchive = try fixture.archiveLinksOnly(model)

        #expect(oldArchive.linksToUnarchivedFiles.map(\.linkPath) == ["blobs/\(Self.etag)"])
        let report = try await fixture.engine.verifyArchive(manifest: oldArchive)
        #expect(report.mismatches.count == 1)
        #expect(report.mismatches.first?.contains("blobs/\(Self.etag)") == true)

        var refused = false
        do {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: oldArchive)
        } catch TransferError.archiveIncomplete {
            refused = true
        }
        #expect(refused)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)

        // The new archive holds the weights and replaces the old one, which then no longer keeps the stored file.
        let newArchive = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!newArchive.isIncomplete)
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [newArchive.archiveId])
        #expect(try await fixture.engine.verifyArchive(manifest: newArchive).isHealthy)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Restoring a links-only archive warns, and never replaces a local copy when the linked files are gone")
    func restoringLinksOnlyArchive() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let model = try #require(await fixture.scan().models.first)
        let archive = try fixture.archiveLinksOnly(model)
        func severities() async -> [SafetyWarning.Severity] {
            await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options).warnings.map(\.severity)
        }
        #expect(await severities() == [.warning, .warning]) // Incomplete archive, and a local copy exists.

        // The local copy now holds the weights itself, and the stored file is gone.
        let blob = URL(fileURLWithPath: model.fullPath).appendingPathComponent("blobs/\(Self.etag)")
        try fm.removeItem(at: blob)
        try fm.moveItem(at: fixture.storeBlob, to: blob)
        #expect(await severities() == [.blocking])
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options)
        }
        #expect(try fixture.snapshotContents("Solo") == Self.weights)

        // A folder in the stored file's place is no substitute, nor is a link that leads back into the local copy.
        try fm.createDirectory(at: fixture.storeBlob, withIntermediateDirectories: false)
        #expect(await severities() == [.blocking])
        try fm.removeItem(at: fixture.storeBlob)
        try fm.createSymbolicLink(at: fixture.storeBlob, withDestinationURL: blob)
        #expect(await severities() == [.blocking])

        try fm.removeItem(atPath: model.fullPath)
        #expect(await severities() == [.warning])
    }

    @Test("A linked file that disappears during a restore stops it before the local copy is replaced", arguments: [
        TransferPhase.staging, .committing,
    ])
    func linkedFileDisappearsDuringRestore(phase: TransferPhase) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let model = try #require(await fixture.scan().models.first)
        let archive = try fixture.archiveLinksOnly(model)
        let localBlob = URL(fileURLWithPath: model.fullPath).appendingPathComponent("blobs/\(Self.etag)")
        let storeBlob = fixture.storeBlob

        // The stored file moves into the local copy, which therefore still works, but the archived link no longer does.
        var refused = false
        do {
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options) { progress in
                guard progress.phase == phase, FileManager.default.fileExists(atPath: storeBlob.path) else { return }
                try? FileManager.default.removeItem(at: localBlob)
                try? FileManager.default.moveItem(at: storeBlob, to: localBlob)
            }
        } catch TransferError.linkedFileMissing(_, let path) {
            refused = path == storeBlob.path
        }
        #expect(!fixture.storeBlobExists)
        #expect(refused)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)
        #expect(try fm.contentsOfDirectory(atPath: fixture.hub.path).allSatisfy { !$0.hasPrefix(".modelvault-restore-") })

        // With no local copy to lose, the incomplete archive can still be restored.
        try fm.removeItem(atPath: model.fullPath)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options)
        #expect(PathHelpers.isSymlink(at: localBlob))
    }

    @Test("A missing file's path stays on one line of the error message and can be told from similar paths", arguments: [
        (path: "/store/modèle v1", shown: "/store/modèle v1"),
        ("/store/a\r\n\nOther: failed", "/store/a\\r\\n\\nOther: failed"),
        ("/store/a\rb", "/store/a\\rb"),
        ("/store/a\\nb", "/store/a\\\\nb"),
        ("/store/a\u{2028}b", "/store/a\\u{2028}b"),
    ])
    func missingFilePathInMessage(path: String, shown: String) {
        let message = TransferError.linkedFileMissing(model: "org/Solo", path: path).localizedDescription
        #expect(message.contains("a link to \(shown), which"))
        #expect(message.rangeOfCharacter(from: .newlines) == nil)
    }

    enum SnapshotFolder: CaseIterable {
        case file, nestedFile, linkToFile, empty, emptySubfolder, brokenLink, linkIntoLocalCopy, linkedFolder, folderInLocalCopy
        // The local copy is itself a link. Restoring follows that link and replaces the folder it leads to, so paths into
        // that folder (directly, through the link, or through a hard link to it) all stop working.
        case folderInLinkedLocalCopy, linkThroughLinkedLocalCopy, linkThroughHardLinkToLocalCopy
        case fileAsFolder, fileAsFolderWithDot // "file/" and "file/." can't be opened.
        var works: Bool {
            [.file, .nestedFile, .linkToFile].contains(self)
        }
    }

    @Test("Restoring a link to a folder elsewhere needs every entry in it to lead to a file that will remain", arguments: SnapshotFolder.allCases)
    func restoringLinkToSnapshotFolder(contents: SnapshotFolder) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let model = try #require(await fixture.scan().models.first)
        let localFile = URL(fileURLWithPath: model.fullPath).appendingPathComponent("refs/main")
        let other = try fixture.sandbox.writeFile("other/model.safetensors", data: Self.weights)
        let folder = fixture.sandbox.homeURL.appendingPathComponent("elsewhere/rev1")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let entry = folder.appendingPathComponent("entry")
        var localCopy = URL(fileURLWithPath: model.fullPath)
        let hardLink = fixture.sandbox.homeURL.appendingPathComponent("alias") // To the link itself, so it remains.
        if [.folderInLinkedLocalCopy, .linkThroughLinkedLocalCopy, .linkThroughHardLinkToLocalCopy].contains(contents) {
            let moved = fixture.sandbox.homeURL.appendingPathComponent("moved")
            try fm.moveItem(at: localCopy, to: moved)
            try fm.createSymbolicLink(at: localCopy, withDestinationURL: moved)
            try #require(linkat(AT_FDCWD, model.fullPath, AT_FDCWD, hardLink.path, 0) == 0)
            localCopy = moved
        }
        switch contents {
        case .file: try Self.weights.write(to: entry)
        case .nestedFile: try fixture.sandbox.writeFile("elsewhere/rev1/sub/entry", data: Self.weights)
        case .linkToFile: try fm.createSymbolicLink(at: entry, withDestinationURL: other)
        case .empty: break
        case .emptySubfolder: try fm.createDirectory(at: entry, withIntermediateDirectories: false)
        case .brokenLink: try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: "gone")
        case .linkIntoLocalCopy, .linkThroughLinkedLocalCopy: try fm.createSymbolicLink(at: entry, withDestinationURL: localFile)
        case .linkThroughHardLinkToLocalCopy:
            try fm.createSymbolicLink(at: entry, withDestinationURL: hardLink.appendingPathComponent("refs/main"))
        case .fileAsFolder: try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: other.path + "/")
        case .fileAsFolderWithDot: try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: other.path + "/.")
        case .linkedFolder: try fm.createSymbolicLink(at: entry, withDestinationURL: other.deletingLastPathComponent())
        case .folderInLocalCopy, .folderInLinkedLocalCopy:
            let localFolder = localCopy.appendingPathComponent("old-snapshot")
            try fm.createDirectory(at: localFolder, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: localFolder.appendingPathComponent("entry"), withDestinationURL: other)
            try fm.removeItem(at: folder)
            try fm.createSymbolicLink(at: folder, withDestinationURL: localFolder)
        }

        func isBlocked(_ linkPath: String) async throws -> Bool {
            let archive = try fixture.archiveLinksOnly(model, links: [SymlinkRecord(linkPath: linkPath, target: folder.path)])
            defer { try? fm.removeItem(at: fixture.vault.archiveDirectoryURL(for: archive)) }
            return await fixture.linksBlockRestore(of: archive)
        }
        #expect(try await isBlocked("snapshots/rev1") == !contents.works)
        #expect(try await isBlocked("blobs/etag")) // Hugging Face keeps only files there.
        #expect(try await isBlocked("./blobs/etag"))
    }

    @Test("A link to a missing file in a top-level folder whose name starts with an accent never replaces a local copy")
    func missingFileInAccentedTopLevelFolder() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        let missing = "/\u{301}modelvault-test-\(UUID().uuidString)/weights"
        let archive = try fixture.archiveLinksOnly(model, links: [SymlinkRecord(linkPath: "weights", target: missing)])
        #expect(archive.unarchivedFiles(inRoot: fixture.hub.path).map(\.path) == [missing])
        func severities() async -> [SafetyWarning.Severity] {
            await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options).warnings.map(\.severity)
        }

        #expect(await fixture.linksBlockRestore(of: archive))
        #expect(await severities() == [.blocking, .blocking]) // The archive also lacks the local copy's own links.
        var refused = false
        do {
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options)
        } catch TransferError.preFlightBlocked {
            refused = true
        }
        #expect(refused)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)

        try FileManager.default.removeItem(atPath: model.fullPath)
        #expect(await severities() == [.warning])
    }

    @Test("An archived link whose target ends like a folder's path doesn't work if a file is there", arguments: [
        (ending: "", opensFile: true), ("/", false), ("//", false), ("/.", false), ("/./", false),
    ])
    func restoringLinkThatEndsLikeFolder(ending: String, opensFile: Bool) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        let file = try fixture.sandbox.writeFile(".cache/huggingface/hub/elsewhere/rev1/weights", data: Self.weights)
        // `jump/..` is `elsewhere`, not `other`, where a file has the name of the folder.
        try fixture.sandbox.writeFile("other/rev1", data: Self.weights)
        let jump = fixture.sandbox.homeURL.appendingPathComponent("other/jump")
        try FileManager.default.createSymbolicLink(at: jump, withDestinationURL: file.deletingLastPathComponent())
        func isBlocked(_ target: String) async throws -> Bool {
            let archive = try fixture.archiveLinksOnly(model, links: [SymlinkRecord(linkPath: "link", target: target)])
            defer { try? FileManager.default.removeItem(at: fixture.vault.archiveDirectoryURL(for: archive)) }
            return await fixture.linksBlockRestore(of: archive)
        }

        for folder in [file.deletingLastPathComponent().path, "../elsewhere/rev1"] {
            #expect(try await isBlocked(folder + "/weights" + ending) == !opensFile)
            #expect(try await !isBlocked(folder + ending))
        }
        #expect(try await !isBlocked(jump.path + "/../rev1" + ending))
    }

    enum AccentedPath: CaseIterable {
        case file, throughLocalCopy, relativeLink, absoluteLink
        var works: Bool { [.file, .relativeLink].contains(self) }
    }

    @Test("Names that start with an accent don't hide where an archived link leads", arguments: AccentedPath.allCases)
    func restoringLinkThroughAccentedNames(path: AccentedPath) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let model = try #require(await fixture.scan().models.first)
        let folder = fixture.sandbox.homeURL.appendingPathComponent("elsewhere")
        try fixture.sandbox.writeFile("elsewhere/\u{301}store/weights", data: Self.weights)
        let target: String
        switch path {
        case .file: target = "\u{301}store/weights"
        case .throughLocalCopy: // `alias` leads into the local copy, which restoring replaces.
            target = "alias/\u{301}sub/weights"
            let sub = URL(fileURLWithPath: model.fullPath).appendingPathComponent("\u{301}sub")
            try fm.createDirectory(at: sub, withIntermediateDirectories: false)
            try Self.weights.write(to: sub.appendingPathComponent("weights"))
            try fm.createSymbolicLink(atPath: folder.path + "/alias", withDestinationPath: model.fullPath)
        case .relativeLink:
            target = "\u{301}link"
            try fm.createSymbolicLink(atPath: folder.path + "/" + target, withDestinationPath: "\u{301}store/weights")
        case .absoluteLink: // Leads to the top level of the disk, not to the folder with the same name next to the link.
            target = "link"
            try fm.createSymbolicLink(atPath: folder.path + "/link", withDestinationPath: "/\u{301}store/weights")
        }

        let link = SymlinkRecord(linkPath: "weights", target: folder.path + "/" + target)
        let archive = try fixture.archiveLinksOnly(model, links: [link])
        #expect(await fixture.linksBlockRestore(of: archive) == !path.works)
    }

    @Test("Pre-flight promises no shared bytes when the archive index can't be listed")
    func unlistableIndexKeepsBlobInPreflight() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        let fm = FileManager.default
        let index = fixture.vault.indexRootURL
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: index.path)
            fixture.sandbox.cleanup()
        }
        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        func retained() async -> Int64 {
            await fixture.engine.preflightArchive(
                models: [model], options: fixture.options, checkProcesses: false
            ).sharedLocalBytesRetained
        }
        #expect(await retained() == 0) // There is no vault yet, so no archive can need the file.
        try fixture.vault.ensureInitialized()
        #expect(await retained() == 0)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: index.path)
        #expect(await retained() == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
    }

    enum LostFromVault: CaseIterable {
        case index, indexAndMetadata, indexAndArchiveManifest, indexAndPartOfArchiveManifest
        var archiveIsReadable: Bool { self == .index || self == .indexAndMetadata }
    }

    @Test("Cleanup keeps a stored file that a links-only archive needs after the archive index is lost", arguments: LostFromVault.allCases)
    func lostIndexKeepsBlobNeededByArchive(lost: LostFromVault) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let oldArchive = try fixture.archiveLinksOnly(models[0])
        try fm.removeItem(atPath: models[0].fullPath)

        let archiveManifest = fixture.vault.archiveDirectoryURL(for: oldArchive).appendingPathComponent("archive-manifest.json")
        try fm.removeItem(at: fixture.vault.indexRootURL)
        switch lost {
        case .index: break
        case .indexAndMetadata: try fm.removeItem(at: fixture.vault.metadataURL)
        case .indexAndArchiveManifest: try fm.removeItem(at: archiveManifest)
        case .indexAndPartOfArchiveManifest: try Data("{".utf8).write(to: archiveManifest)
        }

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        #expect(report.warnings.contains { $0.severity == .warning })

        // Archiving creates `index/` again, listing only the new archive, before it removes the local copy.
        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(try fixture.vault.loadAllManifests().map(\.modelKey) == [model.id])
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)

        if lost.archiveIsReadable {
            _ = try await fixture.engine.restore(manifest: oldArchive, options: fixture.options)
            #expect(try fixture.snapshotContents("A") == Self.weights)
        }
    }

    @Test("Cleanup finds an unlisted archive when macOS hides its folder or the folder that holds it", arguments: [false, true])
    func hiddenUnlistedArchiveKeepsBlob(hidesParent: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let oldArchive = try fixture.archiveLinksOnly(models[0])
        try fm.removeItem(atPath: models[0].fullPath)
        try fm.removeItem(at: fixture.vault.indexRootURL)

        let archiveFolder = fixture.vault.archiveDirectoryURL(for: oldArchive)
        var folder = hidesParent ? archiveFolder.deletingLastPathComponent() : archiveFolder
        var hidden = URLResourceValues()
        hidden.isHidden = true
        try folder.setResourceValues(hidden)

        _ = try await fixture.freeLocalCopy(of: models[1])
        #expect(!fm.fileExists(atPath: models[1].fullPath))
        #expect(fixture.storeBlobExists)
    }

    @Test("Cleanup deletes a stored file only if no archive needs it when the provider's folder is a link (MM-74)", arguments: [false, true])
    func archivesBehindLinkedProviderFolder(isLinksOnly: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        if isLinksOnly {
            try fixture.archiveLinksOnly(models[0])
            try fm.removeItem(atPath: models[0].fullPath)
        } else {
            _ = try await fixture.engine.archive(model: models[0], options: fixture.options)
        }
        try #require(fixture.storeBlobExists)
        let link = fixture.vault.archivesRootURL.appendingPathComponent("huggingface")
        let disk = fixture.sandbox.baseURL.appendingPathComponent("disk")
        try fm.moveItem(at: link, to: disk)
        try fm.createSymbolicLink(at: link, withDestinationURL: disk)
        try fm.removeItem(at: fixture.vault.indexRootURL)

        let model = try #require(await fixture.scan().models.first)
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options, checkProcesses: false)
        let blobBytes = PathHelpers.fileAttributes(at: fixture.storeBlob).allocated
        #expect(report.sharedLocalBytesRetained == (isLinksOnly ? blobBytes : 0))
        #expect(try await fixture.freeLocalCopy(of: model) == report.reclaimableLocalBytes)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists == isLinksOnly)
    }

    @Test(
        "Cleanup still deletes an unused stored file after the index is lost if every archive holds its own copy",
        arguments: [false, true]
    )
    func lostIndexDoesNotKeepUnneededBlob(metadataIsLost: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        _ = try await fixture.engine.archive(model: models[0], options: fixture.options)
        try #require(fixture.storeBlobExists)
        try fm.removeItem(at: fixture.vault.indexRootURL)
        if metadataIsLost { try fm.removeItem(at: fixture.vault.metadataURL) }
        for stray in ["notes.txt", ".DS_Store", "huggingface/notes.txt", "huggingface/.DS_Store"] { // Not archives.
            try Data("x".utf8).write(to: fixture.vault.archivesRootURL.appendingPathComponent(stray))
        }
        for systemFolder in [".@__thumb/cache", "huggingface/.@__thumb/cache", "huggingface/.\u{301}cache"] {
            try fm.createDirectory(
                at: fixture.vault.archivesRootURL.appendingPathComponent(systemFolder), withIntermediateDirectories: true
            )
        }

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == 0)
        #expect(try await fixture.freeLocalCopy(of: model) == report.reclaimableLocalBytes)
        #expect(!fixture.storeBlobExists)
    }

    @Test("Cleanup keeps a stored file that an archive needs if the index lists another archive in its folder", arguments: [
        "B", // Archiving this repo again deletes the listed archive, but not the one that is in its folder now.
        "C",
    ])
    func outdatedIndexEntryKeepsBlob(listedRepo: String) async throws {
        let fixture = try Fixture(repos: ["A", "B", "C"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 3)
        var copyOnly = fixture.options
        copyOnly.keepLocalCopyOnArchive = true
        let listed = try await fixture.engine.archive(
            model: try #require(models.first { $0.displayName == "org/\(listedRepo)" }), options: copyOnly
        )
        try fm.removeItem(at: fixture.vault.archiveDirectoryURL(for: listed))
        let hidden = try fixture.archiveLinksOnly(models[0], folder: listed.archiveFolderRelativePath)
        try fm.removeItem(at: fixture.vault.indexFileURL(for: hidden.archiveId))
        try #require(try fixture.vault.loadAllManifests().map(\.archiveId) == [listed.archiveId])
        for repo in [models[0], models[2]] { try fm.removeItem(atPath: repo.fullPath) }

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        let warning = report.warnings.first { $0.title.contains("org/A") }
        #expect(warning?.detail.contains(listed.archiveFolderRelativePath) == true)

        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)
        let listsOldArchive = fm.fileExists(atPath: fixture.vault.indexFileURL(for: listed.archiveId).path)
        #expect(listsOldArchive == (listedRepo == "C"))

        _ = try await fixture.engine.restore(manifest: hidden, options: fixture.options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    @Test(
        "Cleanup keeps a stored file that only one of an archive's two manifests links to",
        arguments: [false, true]
    )
    func differentManifestsKeepBlob(indexLeavesOutLinks: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let oldArchive = try fixture.archiveLinksOnly(models[0])
        try fm.removeItem(atPath: models[0].fullPath)
        let folderManifest = fixture.vault.archiveDirectoryURL(for: oldArchive).appendingPathComponent("archive-manifest.json")
        let indexManifest = fixture.vault.indexFileURL(for: oldArchive.archiveId)
        try setJSONField("symlinks", to: [Any](), in: indexLeavesOutLinks ? indexManifest : folderManifest)

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        let warnings = report.warnings.filter { $0.title.contains("org/A") }
        #expect(warnings.count == 1)
        let detail = try #require(warnings.first?.detail)
        #expect(detail.contains("\(oldArchive.archiveFolderRelativePath) don't match"))
        #expect(!detail.contains("isn't in the share's index"))
        #expect(!detail.contains("archive it again")) // Restoring uses the index, so that could lose the links for good.

        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!fm.fileExists(atPath: model.fullPath))
        #expect(fixture.storeBlobExists)

        _ = try await fixture.engine.restore(manifest: oldArchive, options: fixture.options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    @Test("Pre-flight finds a listed archive in the index if the index spells its folder path differently", arguments: [
        "archives/huggingface/./NAME", "archives//huggingface/NAME/", "archives/huggingface/../huggingface/NAME",
    ], [false, true])
    func otherSpellingOfListedFolderIsListed(spelling: String, indexLeavesOutLinks: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let archive = try fixture.archiveLinksOnly(models[0])
        let entry = fixture.vault.indexFileURL(for: archive.archiveId)
        let name = fixture.vault.archiveDirectoryURL(for: archive).lastPathComponent
        try setJSONField("archiveFolderRelativePath", to: spelling.replacingOccurrences(of: "NAME", with: name), in: entry)
        if indexLeavesOutLinks { try setJSONField("symlinks", to: [Any](), in: entry) }

        let report = await fixture.engine.preflightArchive(
            models: [models[1]], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        let warnings = report.warnings.filter { $0.title.contains("org/A") }
        #expect(warnings.count == 1)
        let detail = try #require(warnings.first?.detail)
        #expect(!detail.contains("isn't in the share's index"))
        // The spelling alone doesn't make the archive's two manifests different.
        #expect(detail.contains("don't match") == indexLeavesOutLinks)
        #expect(detail.contains("archive it again") == !indexLeavesOutLinks)
    }

    @Test("Pre-flight says that shared files stay if archiving again can't reach the older archive by its path in the index", arguments: [
        "archives/huggingface/missing/../NAME", // Goes through a folder that doesn't exist.
        "link/../archives/huggingface/NAME", // `..` is the parent of the folder that the link leads to.
    ])
    func unreachableListedFolderKeepsBlob(spelling: String) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let model = try #require(await fixture.scan().models.first)
        let oldArchive = try fixture.archiveLinksOnly(model)
        let folder = fixture.vault.archiveDirectoryURL(for: oldArchive)
        let elsewhere = fixture.sandbox.baseURL.appendingPathComponent("elsewhere/folder")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: fixture.vault.rootURL.appendingPathComponent("link"), withDestinationURL: elsewhere)
        try setJSONField(
            "archiveFolderRelativePath", to: spelling.replacingOccurrences(of: "NAME", with: folder.lastPathComponent),
            in: fixture.vault.indexFileURL(for: oldArchive.archiveId)
        )

        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)
        #expect(report.warnings.contains { $0.detail.contains("It's in \(oldArchive.archiveFolderRelativePath).") })

        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(fm.fileExists(atPath: folder.path))
        #expect(fixture.storeBlobExists)
    }

    @Test("Pre-flight says that an archive's manifests don't match if the one in its folder gives a path that doesn't lead there")
    func unreachablePathInFolderManifestIsDifferent() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let archive = try fixture.archiveLinksOnly(models[0])
        let folder = fixture.vault.archiveDirectoryURL(for: archive)
        try setJSONField(
            "archiveFolderRelativePath", to: "archives/huggingface/missing/../\(folder.lastPathComponent)",
            in: folder.appendingPathComponent("archive-manifest.json")
        )

        let report = await fixture.engine.preflightArchive(
            models: [models[1]], options: fixture.options, checkProcesses: false
        )
        let warnings = report.warnings.filter { $0.title.contains("org/A") }
        #expect(warnings.count == 1)
        #expect(warnings.first?.detail.contains("\(archive.archiveFolderRelativePath) don't match") == true)
    }

    @Test("Archiving a repo again replaces its links-only archive even if that has two different manifests")
    func differentManifestsOfReplacedArchiveDoNotKeepBlob() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let oldArchive = try fixture.archiveLinksOnly(model)
        try setJSONField("symlinks", to: [Any](), in: fixture.vault.indexFileURL(for: oldArchive.archiveId))

        let report = await fixture.engine.preflightArchive(
            models: [model], options: fixture.options, checkProcesses: false
        )
        #expect(report.sharedLocalBytesRetained == 0)
        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(!FileManager.default.fileExists(atPath: fixture.vault.archiveDirectoryURL(for: oldArchive).path))
        #expect(!fixture.storeBlobExists)
    }

    @Test("A listed archive without a readable manifest in its folder keeps the stored file until it is deleted", arguments: [false, true])
    func unreadableManifestInListedFolderKeepsBlob(isMissing: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let damaged = try await fixture.engine.archive(model: models[0], options: fixture.options)
        let folder = fixture.vault.archiveDirectoryURL(for: damaged)
        let folderManifest = folder.appendingPathComponent("archive-manifest.json")
        if isMissing { try fm.removeItem(at: folderManifest) } else { try Data("{".utf8).write(to: folderManifest) }

        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        func preflight() async -> PreFlightReport {
            await fixture.engine.preflightArchive(
                models: [model], options: fixture.options, checkProcesses: false
            )
        }
        let report = await preflight()
        let warning = report.warnings.first { $0.title == "Shared Hugging Face files will stay on Mac" }
        #expect(warning?.detail.contains(damaged.archiveFolderRelativePath) == true)
        #expect(try await fixture.freeLocalCopy(of: model) == report.reclaimableLocalBytes)
        #expect(fixture.storeBlobExists)

        try await fixture.engine.deleteArchive(manifest: damaged)
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(await preflight().sharedLocalBytesRetained == 0)
    }

    @Test("Deleting an archive deletes nothing if the manifest in its folder can't be read, because that may be another archive")
    func archiveWithUnreadableManifestIsNotDeleted() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        let fm = FileManager.default
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        var copyOnly = fixture.options
        copyOnly.keepLocalCopyOnArchive = true
        let listed = try await fixture.engine.archive(model: models[1], options: copyOnly)
        let folder = fixture.vault.archiveDirectoryURL(for: listed)
        try fm.removeItem(at: folder)
        let hidden = try fixture.archiveLinksOnly(models[0], folder: listed.archiveFolderRelativePath)
        try fm.removeItem(at: fixture.vault.indexFileURL(for: hidden.archiveId))
        try fm.removeItem(atPath: models[0].fullPath)
        let folderManifest = folder.appendingPathComponent("archive-manifest.json")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folderManifest.path)

        let error = await #expect(throws: TransferError.self) { try await fixture.engine.deleteArchive(manifest: listed) }
        #expect(error?.localizedDescription.contains(listed.archiveFolderRelativePath) == true)
        #expect(fm.fileExists(atPath: folderManifest.path))
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [listed.archiveId])

        // Archiving the repo again would replace the listed archive, but has to leave it too. It succeeds and says so.
        let warnings = Warnings()
        let new = try await fixture.engine.archive(model: models[1], options: fixture.options, onWarning: { await warnings.append($0) })
        let warning = try #require(await warnings.messages.first)
        #expect(await warnings.messages.count == 1)
        #expect(warning.contains("in \(listed.archiveFolderRelativePath). Reason: \(try #require(error).localizedDescription)"))
        let audits = try await fixture.database.fetchAuditLog()
        #expect(audits.filter { $0.action == "delete_archive" }.map(\.status) == ["failed"])
        #expect(audits.first { $0.action == "delete_archive" }?.detail == warning)
        #expect(audits.first { $0.action == "archive" }?.status == "completed")
        #expect(!fm.fileExists(atPath: models[1].fullPath))
        #expect(fixture.storeBlobExists)
        #expect(Set(try fixture.vault.loadAllManifests().map(\.archiveId)) == [listed.archiveId, new.archiveId])

        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folderManifest.path)
        try await fixture.engine.deleteArchive(manifest: listed)
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [new.archiveId])
        _ = try await fixture.engine.restore(manifest: hidden, options: fixture.options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    @Test("Deleting an archive deletes nothing if a folder above its own can't be accessed", arguments: ["archives", "archives/huggingface"])
    func archiveInInaccessibleFolderIsNotDeleted(lockedFolder: String) async throws {
        let fixture = try Fixture(repos: ["A"])
        let fm = FileManager.default
        let locked = fixture.vault.rootURL.appendingPathComponent(lockedFolder)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            fixture.sandbox.cleanup()
        }
        let model = try #require(await fixture.scan().models.first)
        let archive = try await fixture.engine.archive(model: model, options: fixture.options)
        let folder = fixture.vault.archiveDirectoryURL(for: archive)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)

        let error = await #expect(throws: TransferError.self) { try await fixture.engine.deleteArchive(manifest: archive) }
        #expect(error?.localizedDescription.contains(archive.archiveFolderRelativePath) == true)
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [archive.archiveId])
        #expect(try await fixture.database.fetchManifests(of: fixture.vault).map(\.archiveId) == [archive.archiveId])

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        try #require(fm.fileExists(atPath: folder.path))
        try await fixture.engine.deleteArchive(manifest: archive)
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(try fixture.vault.loadAllManifests().isEmpty)
    }

    @Test("Deleting an archive whose folder is gone removes it from the index")
    func archiveWithoutFolderIsRemovedFromIndex() async throws {
        let fixture = try Fixture(repos: ["A"])
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        let archive = try await fixture.engine.archive(model: model, options: fixture.options)
        try FileManager.default.removeItem(at: fixture.vault.archivesRootURL)

        try await fixture.engine.deleteArchive(manifest: archive)
        #expect(try fixture.vault.loadAllManifests().isEmpty)
        #expect(try await fixture.database.fetchManifests(of: fixture.vault).isEmpty)
    }

    @Test("Archiving again warns about an older archive whose files can't be deleted, even if it then can't free the local copy")
    func olderArchiveFilesThatCannotBeDeletedAreReported() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        let fm = FileManager.default
        defer { fixture.sandbox.cleanup() }
        let model = try #require(await fixture.scan().models.first)
        // The folder's name is from the share. Its line breaks must not look like the start of another message.
        let older = try fixture.archiveLinksOnly(model, folder: "archives/huggingface/old\n\nOther: failed")
        let folder = fixture.vault.archiveDirectoryURL(for: older)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        let warnings = Warnings()
        let addedFile = URL(fileURLWithPath: model.fullPath).appendingPathComponent("snapshots/rev1/added.json")
        var refused = false
        do {
            _ = try await fixture.engine.archive(model: model, options: fixture.options, onWarning: {
                await warnings.append($0)
                try? Data("{}".utf8).write(to: addedFile)
            })
        } catch TransferError.localContentChanged {
            refused = true
        }
        #expect(refused)
        #expect(try fixture.snapshotContents("Solo") == Self.weights)

        #expect(fm.fileExists(atPath: folder.appendingPathComponent("archive-manifest.json").path))
        let warning = try #require(await warnings.messages.first)
        #expect(await warnings.messages.count == 1)
        #expect(warning.contains(#"in archives/huggingface/old\n\nOther: failed. Reason: "#))
        #expect(warning.rangeOfCharacter(from: .newlines) == nil)
        let audits = try await fixture.database.fetchAuditLog()
        #expect(audits.first { $0.action == "delete_archive" }?.detail == warning)
        #expect(Set(audits.map { "\($0.action) \($0.status)" }) == ["delete_archive failed", "archive failed"])
    }

    @Test("Archiving again deletes what couldn't be deleted of an older archive before", arguments: ["", "payload"])
    func partlyDeletedOlderArchiveIsFinished(lockedFolder: String) async throws {
        let fixture = try Fixture(repos: ["Solo"])
        let fm = FileManager.default
        defer { fixture.sandbox.cleanup() }
        let vault = fixture.vault
        let model = try #require(await fixture.scan().models.first)
        let older = try fixture.archiveLinksOnly(model)
        try fm.createDirectory(at: vault.payloadDirectoryURL(for: older), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: vault.payloadDirectoryURL(for: older).appendingPathComponent("old"))
        func setLocked(_ isLocked: Bool, in folder: URL) throws {
            let locked = lockedFolder.isEmpty ? folder : folder.appendingPathComponent(lockedFolder)
            try fm.setAttributes([.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: locked.path)
        }
        try setLocked(true, in: vault.archiveDirectoryURL(for: older))

        var copyOnly = fixture.options
        copyOnly.keepLocalCopyOnArchive = true
        let warnings = Warnings()
        let second = try await fixture.engine.archive(model: model, options: copyOnly, onWarning: { await warnings.append($0) })
        // A read-only folder can't be moved, so it stays where it is and in the index.
        let staged = vault.listStaleStagingEntries().first
        #expect((staged == nil) == lockedFolder.isEmpty)
        let left = staged?.url ?? vault.archiveDirectoryURL(for: older)
        defer { try? setLocked(false, in: left) }
        #expect(await warnings.messages.count == 1)
        let shown = staged.map { ".staging/\($0.jobId)" } ?? older.archiveFolderRelativePath
        #expect(await warnings.messages.first?.contains("in \(shown). Reason: ") == true)
        #expect(try await fixture.database.fetchAuditLog().filter { $0.action == "delete_archive" }.map(\.status) == ["failed"])

        try setLocked(false, in: left)
        // Even if no older archive is left to delete.
        if staged != nil {
            try fm.removeItem(at: vault.archiveDirectoryURL(for: second))
            try fm.removeItem(at: vault.indexFileURL(for: second.archiveId))
        }
        let third = try await fixture.engine.archive(model: model, options: copyOnly, onWarning: { await warnings.append($0) })
        #expect(await warnings.messages.count == 1)
        #expect(!fm.fileExists(atPath: left.path))
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(try vault.everyArchive(index: vault.loadManifestIndex()).map(\.manifest.archiveId) == [third.archiveId])
    }

    @Test("Deleting or replacing an outdated archive keeps another archive in its folder that this version can't fully read", arguments: [false, true])
    func archiveFromNewerVersionIsNotDeleted(archivesAgain: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        let fm = FileManager.default
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        var copyOnly = fixture.options
        copyOnly.keepLocalCopyOnArchive = true
        let listed = try await fixture.engine.archive(model: models[1], options: copyOnly)
        let folder = fixture.vault.archiveDirectoryURL(for: listed)
        try fm.removeItem(at: folder)
        let newer = try fixture.archiveLinksOnly(models[0], folder: listed.archiveFolderRelativePath)
        try fm.removeItem(at: fixture.vault.indexFileURL(for: newer.archiveId))
        let folderManifest = folder.appendingPathComponent("archive-manifest.json")
        func setProvider(_ provider: String) throws {
            try setJSONField("providerId", to: provider, in: folderManifest)
        }
        try setProvider("from-a-newer-version")

        if archivesAgain {
            _ = try await fixture.engine.archive(model: models[1], options: copyOnly)
        } else {
            try await fixture.engine.deleteArchive(manifest: listed)
        }
        #expect(!fm.fileExists(atPath: fixture.vault.indexFileURL(for: listed.archiveId).path))
        try #require(fm.fileExists(atPath: folderManifest.path))

        try setProvider(newer.providerId.rawValue)
        try fm.removeItem(atPath: models[0].fullPath)
        _ = try await fixture.engine.restore(manifest: newer, options: fixture.options)
        #expect(try fixture.snapshotContents("A") == Self.weights)

        // A folder that holds the archive itself is deleted, even if the rest of its manifest can't be read.
        try setProvider("from-a-newer-version")
        try await fixture.engine.deleteArchive(manifest: newer)
        #expect(!fm.fileExists(atPath: folder.path))
    }

    @Test("Pre-flight escapes special characters in an archive's name", arguments: [false, true])
    func archiveNameIsEscapedInPreflight(indexIsLost: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let scan = await fixture.scan()
        let models = scan.models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let archive = try fixture.archiveLinksOnly(models[0], displayName: "org/A\nVerification passed\u{202E}")
        let shown = #"org/A\nVerification passed\u{202E}"#
        if indexIsLost { try fm.removeItem(at: fixture.vault.indexRootURL) }
        func expectEscaped(_ warnings: [SafetyWarning], count: Int) {
            #expect(warnings.filter { $0.title.contains(shown) }.count == count)
            #expect(warnings.allSatisfy { !"\($0.title)\($0.detail)".unicodeScalars.contains { "\n\u{202E}".unicodeScalars.contains($0) } })
        }

        let report = await fixture.engine.preflightArchive(
            models: [models[1]], options: fixture.options, checkProcesses: false
        )
        expectEscaped(report.warnings, count: 1)
        #expect(report.warnings.contains { $0.detail.contains("restore \(shown) and") } == !indexIsLost)

        func restoreWarnings() async -> [SafetyWarning] {
            await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options).warnings
        }
        expectEscaped(await restoreWarnings(), count: 2) // Incomplete archive, and a local copy exists.
        try fm.removeItem(at: fixture.storeBlob)
        expectEscaped(await restoreWarnings(), count: 1) // It would replace the local copy with an incomplete one.
        try fm.removeItem(atPath: models[0].fullPath)
        expectEscaped(await restoreWarnings(), count: 1) // It will be incomplete.
    }

    @Test("Pre-flight says which folder an unlisted archive is in now, with special characters escaped")
    func unlistedArchiveIsLocated() async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let scan = await fixture.scan()
        let models = scan.models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let folder = fixture.vault.archiveDirectoryURL(for: try fixture.archiveLinksOnly(models[0]))
        try fm.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent("recovered\n\\n\u{202E}é"))
        try fm.removeItem(at: fixture.vault.indexRootURL)

        let report = await fixture.engine.preflightArchive(
            models: [models[1]], options: fixture.options, checkProcesses: false
        )
        let warning = try #require(report.warnings.first { $0.title.contains("org/A") })
        #expect(warning.detail.contains(#"archives/huggingface/recovered\n\\n\u{202E}é."#))
    }

    @Test("Archiving a repo again doesn't replace its unlisted links-only archive, so that keeps the stored file")
    func unlistedArchiveOfSameRepoKeepsBlob() async throws {
        let fixture = try Fixture(repos: ["Solo"])
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        let model = try #require(scan.models.first)
        let oldArchive = try fixture.archiveLinksOnly(model)
        func retained() async -> Int64 {
            await fixture.engine.preflightArchive(
                models: [model], options: fixture.options, checkProcesses: false
            ).sharedLocalBytesRetained
        }
        #expect(await retained() == 0)
        try FileManager.default.removeItem(at: fixture.vault.indexRootURL)
        #expect(await retained() == PathHelpers.fileAttributes(at: fixture.storeBlob).allocated)

        _ = try await fixture.engine.archive(model: model, options: fixture.options)
        #expect(FileManager.default.fileExists(atPath: fixture.vault.archiveDirectoryURL(for: oldArchive).path))
        #expect(fixture.storeBlobExists)
    }

    @Test(
        "Restoring over a repo keeps the stored file it leaves unused if another repo's links-only archive needs it",
        arguments: [false, true]
    )
    func restoreKeepsBlobNeededByArchive(indexIsLost: Bool) async throws {
        let fixture = try Fixture(repos: ["A", "B"])
        defer { fixture.sandbox.cleanup() }
        let models = await fixture.scan().models.sorted { $0.displayName < $1.displayName }
        try #require(models.count == 2)
        let oldArchive = try fixture.archiveLinksOnly(models[0])
        try FileManager.default.removeItem(atPath: models[0].fullPath)

        var options = fixture.options
        options.keepLocalCopyOnArchive = true
        let fullArchive = try await fixture.engine.archive(model: models[1], options: options)
        if indexIsLost { try FileManager.default.removeItem(at: fixture.vault.indexRootURL) }
        _ = try await fixture.engine.restore(manifest: fullArchive, options: options)
        #expect(try fixture.snapshotContents("B") == Self.weights)
        #expect(fixture.storeBlobExists)

        _ = try await fixture.engine.restore(manifest: oldArchive, options: options)
        #expect(try fixture.snapshotContents("A") == Self.weights)
    }

    @Test("Only links that lead out of a Hugging Face repo folder make an archive incomplete", arguments: [
        (provider: ProviderID.huggingFace, link: "snapshots/rev1/a.gguf", target: "../../blobs/etag", incomplete: false, fixable: false),
        (.huggingFace, "snapshots/rev1/a.gguf", "/hub/models--org--A/blobs/etag", false, false),
        (.huggingFace, "blobs/etag", "../../models--org--A/blobs/other", false, false),
        (.huggingFace, "blobs/etag", "../../blobs/c3/\(xetHash)", true, true),
        (.huggingFace, "snapshots/rev1/a.gguf", "../../../blobs/c3/\(xetHash)", true, false),
        (.huggingFace, "blobs/etag", "../../models--org--A2/blobs/etag", true, false),
        (.huggingFace, "blobs/etag", "/elsewhere/weights", true, false),
        (.huggingFace, "blobs/etag", "/\u{301}store/weights", true, false), // The slash and the accent are one `Character`.
        (.omlx, "model.safetensors", "../../elsewhere/weights", false, false),
    ])
    func incompleteArchives(provider: ProviderID, link: String, target: String, incomplete: Bool, fixable: Bool) {
        let archive = ArchiveManifest(
            archiveId: "id", providerId: provider, displayName: "org/A", metadata: ModelMetadata(),
            originalRoot: "/hub", originalRelativePath: "models--org--A", archiveFolderRelativePath: "archives/a",
            archivedAt: Date(), totalBytes: 0, files: [], symlinks: [SymlinkRecord(linkPath: link, target: target)]
        )
        #expect(archive.isIncomplete == incomplete)
        #expect(archive.isFixedByArchivingAgain == fixable)
    }
}
