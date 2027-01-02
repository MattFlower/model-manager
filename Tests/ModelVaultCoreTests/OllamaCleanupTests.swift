import Foundation
import Testing
@testable import ModelVaultCore

/// Removing an Ollama model when it can't be told which files the other models use (MM-41), and the sizes that scans show then
/// (MM-45).
@Suite("Ollama Cleanup With Unreadable Manifests")
struct OllamaCleanupTests {
    /// Two models that share a file. `other` is the one whose manifest gets damaged.
    private struct Fixture {
        let sandbox: SyntheticSandbox
        let root: URL
        let database: CatalogDatabase
        let engine: TransferEngine
        let trash: FakeTrash
        let removed: LocalModel
        let other: LocalModel
        let sharedBlob: URL
        /// The file that only `removed` uses.
        let unsharedBlob: URL

        /// `onTrash` is called after an item was moved to the Trash, with where it was.
        init(onTrash: @escaping @Sendable (URL) throws -> Void = { _ in }) async throws {
            sandbox = try SyntheticSandbox()
            root = sandbox.homeURL.appendingPathComponent(".ollama/models")
            let blobs = try sandbox.createOllamaSharedBlobFixtures()
            sharedBlob = root.appendingPathComponent("blobs/\(blobs.sharedBlobName)")
            unsharedBlob = root.appendingPathComponent("blobs/\(blobs.uniqueBlob1)")
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            let trash = FakeTrash(folder: sandbox.baseURL.appendingPathComponent("trash"))
            self.trash = trash
            engine = TransferEngine(
                vault: VaultStore(rootURL: sandbox.vaultURL), database: database, moveToTrash: { url in
                    let itemURL = try trash.moveIn(url)
                    try onTrash(url)
                    return itemURL
                }
            )
            let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
            removed = try #require(models.first { $0.displayName == "llama3:8b" })
            other = try #require(models.first { $0.displayName == "llama3-coder:8b" })
        }

        var otherManifest: URL { URL(fileURLWithPath: other.fullPath) }
        var blobBytes: Int64 { [sharedBlob, unsharedBlob].reduce(0) { $0 + PathHelpers.fileAttributes(at: $1).allocated } }

        func options(cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify) -> TransferOptions {
            TransferOptions(cleanupMode: cleanupMode, nasSafetyBufferBytes: 1024 * 1024)
        }

        func scan() async -> ScanResult { await ProviderRegistry().scanAll(env: sandbox.environment()) }

        func preview(_ models: [LocalModel]) async -> PreFlightReport {
            await engine.preflightArchive(models: models, options: options(), checkProcesses: false)
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        func setPermissions(_ permissions: Int, of url: URL) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }

    enum Damage: CaseIterable {
        case noPermission, folderHasNoPermission, isCutOff, isEmpty, isLinkToNothing, isInUnknownFormat
        case hasNoFields, hasNoConfig, hasNoLayersField, hasEmptyDigest, hasCutOffDigest

        /// Makes the manifest unreadable, and returns what makes it readable again.
        func apply(to manifest: URL) throws -> () throws -> Void {
            let fm = FileManager.default
            func setPermissions(_ permissions: Int, of url: URL) throws {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            }
            let folder = manifest.deletingLastPathComponent()
            let contents = try Data(contentsOf: manifest)
            let digest = "sha256:" + String(repeating: "a", count: 64)
            switch self {
            case .noPermission:
                try setPermissions(0o000, of: manifest)
                return { try setPermissions(0o644, of: manifest) }
            case .folderHasNoPermission:
                try setPermissions(0o000, of: folder)
                return { try setPermissions(0o755, of: folder) }
            case .isCutOff: try contents.prefix(contents.count / 2).write(to: manifest)
            case .isEmpty: try Data().write(to: manifest)
            case .isInUnknownFormat: try Data(#"{"schemaVersion": 2, "manifests": [{"digest": "\#(digest)"}]}"#.utf8).write(to: manifest)
            case .hasNoFields: try Data("{}".utf8).write(to: manifest)
            case .hasNoConfig: try Data(#"{"layers": []}"#.utf8).write(to: manifest)
            case .hasNoLayersField: try Data(#"{"config": {"digest": "\#(digest)"}}"#.utf8).write(to: manifest)
            case .hasEmptyDigest:
                try Data(#"{"config": {"digest": "\#(digest)"}, "layers": [{"digest": ""}]}"#.utf8).write(to: manifest)
            case .hasCutOffDigest:
                try Data(#"{"config": {"digest": "\#(digest)"}, "layers": [{"digest": "sha256:0123"}]}"#.utf8).write(to: manifest)
            case .isLinkToNothing:
                try fm.removeItem(at: manifest)
                try fm.createSymbolicLink(atPath: manifest.path, withDestinationPath: "/nonexistent/\(UUID().uuidString)")
            }
            return {
                try fm.removeItem(at: manifest)
                try contents.write(to: manifest)
            }
        }
    }

    @Test("Removing an Ollama model keeps its files if another model's manifest can't be read", arguments: Damage.allCases)
    func unreadableManifestKeepsBlobs(damage: Damage) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifestBytes = fixture.removed.allocatedBytes - fixture.blobBytes
        let blobBytes = fixture.blobBytes
        let repair = try damage.apply(to: fixture.otherManifest)

        // The check before archiving says so, and names what can't be read.
        let report = await fixture.preview([fixture.removed])
        #expect(report.reclaimableLocalBytes == manifestBytes)
        #expect(report.sharedLocalBytesRetained == blobBytes)
        #expect(!report.hasBlockingIssues)
        let warning = try #require(report.warnings.first { $0.title == "Ollama files will stay on Mac" })
        #expect(warning.detail.contains("manifests/registry.ollama.ai/library/llama3-coder"))

        // If the other model is selected too, the check says that only that one can't be archived (MM-50).
        let both = await fixture.preview([fixture.other, fixture.removed])
        #expect(!both.hasBlockingIssues && both.archiveOrder == [1])
        #expect(both.blockingWarnings.map(\.title) == ["llama3-coder:8b can't be archived"])
        #expect(both.warnings.count == report.warnings.count + 1)
        #expect(both.totalTransferBytes == report.totalTransferBytes)
        #expect(both.reclaimableLocalBytes == manifestBytes && both.sharedLocalBytesRetained == blobBytes)
        #expect(await fixture.preview([fixture.other]).hasBlockingIssues)

        _ = try await fixture.engine.archive(model: fixture.removed, options: fixture.options())
        try repair()
        #expect(!fixture.exists(URL(fileURLWithPath: fixture.removed.fullPath)))
        #expect(fixture.exists(fixture.sharedBlob))
        #expect(fixture.exists(fixture.unsharedBlob))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "archive" })
        #expect(audit.status == "completed")
        #expect(audit.bytesReclaimed == manifestBytes)
        #expect(audit.detail.contains("manifests/registry.ollama.ai/library/llama3-coder"))

        // The other model is still complete.
        let left = await ProviderRegistry().scanAll(env: fixture.sandbox.environment()).models
        #expect(left.map(\.id) == [fixture.other.id])
        #expect(left.first?.hasIncompleteFiles == false)
        #expect(left.first?.totalBytes == fixture.other.totalBytes)
    }

    @Test("Freeing space for an archived Ollama model keeps its files if another manifest can't be read", arguments: [
        LocalCleanupMode.deleteImmediatelyAfterVerify, .moveToTrash,
    ])
    func freeingSpaceKeepsBlobs(mode: LocalCleanupMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifestBytes = fixture.removed.allocatedBytes - fixture.blobBytes
        var options = fixture.options()
        options.keepLocalCopyOnArchive = true
        let archive = try await fixture.engine.archive(model: fixture.removed, options: options)
        try fixture.setPermissions(0o000, of: fixture.otherManifest)

        let freed = try await fixture.engine.freeLocalSpaceIfArchived(model: fixture.removed, manifest: archive, cleanupMode: mode)
        #expect(freed == (mode == .moveToTrash ? 0 : manifestBytes))
        #expect(fixture.trash.items == (mode == .moveToTrash ? ["8b"] : []))
        #expect(fixture.exists(fixture.sharedBlob))
        #expect(fixture.exists(fixture.unsharedBlob))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "delete_local" })
        #expect(audit.detail.contains("manifests/registry.ollama.ai/library/llama3-coder/8b"))
    }

    @Test("Removing an Ollama model deletes the files that only it uses if every manifest can be read")
    func readableManifests() async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        // None of these is a manifest, so they don't matter.
        let folder = fixture.otherManifest.deletingLastPathComponent()
        for name in [".DS_Store", "._8b", ".manifest-123"] {
            try Data("junk".utf8).write(to: folder.appendingPathComponent(name))
        }

        let report = await fixture.preview([fixture.removed])
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.sharedBlob).allocated)
        #expect(!report.warnings.contains { $0.title == "Ollama files will stay on Mac" })
        _ = try await fixture.engine.archive(model: fixture.removed, options: fixture.options())
        #expect(fixture.exists(fixture.sharedBlob))
        #expect(!fixture.exists(fixture.unsharedBlob))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "archive" })
        #expect(!audit.detail.contains("manifests"))

        _ = try await fixture.engine.archive(model: fixture.other, options: fixture.options())
        #expect(!fixture.exists(fixture.sharedBlob))
    }

    /// The test can add the model only once the first file is gone, so it names the one that is left (MM-48).
    @Test("Removing an Ollama model keeps a file that a model added during the removal uses", arguments: [true, false])
    func modelAddedDuringRemoval(isReadable: Bool) async throws {
        let fixture = try await Fixture { trashed in
            let blobs = trashed.deletingLastPathComponent()
            guard blobs.lastPathComponent == "blobs" else { return }
            let added = blobs.deletingLastPathComponent()
                .appendingPathComponent("manifests/registry.ollama.ai/library/added/latest")
            guard !FileManager.default.fileExists(atPath: added.path) else { return }
            let left = try FileManager.default.contentsOfDirectory(atPath: blobs.path)
                .map { #"{"digest": "\#($0.replacingOccurrences(of: "sha256-", with: "sha256:"))"}"# }
            let manifest = #"{"config": \#(left[0]), "layers": [\#(left.joined(separator: ", "))]}"#
            try FileManager.default.createDirectory(at: added.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((isReadable ? manifest : "").utf8).write(to: added)
        }
        defer { fixture.sandbox.cleanup() }
        // Then no other model uses any of the files.
        try FileManager.default.removeItem(at: fixture.otherManifest)
        let blobs = Set(fixture.removed.ollamaBlobDigests)
        try #require(blobs.count > 1)

        _ = try await fixture.engine.archive(model: fixture.removed, options: fixture.options(cleanupMode: .moveToTrash))
        #expect(blobs.filter { fixture.exists(fixture.root.appendingPathComponent("blobs/\($0)")) }.count == blobs.count - 1)
        #expect(blobs.intersection(fixture.trash.items).count == 1)
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "archive" })
        #expect(audit.status == "completed")
        #expect(audit.detail.contains("Some of its files in blobs/ stayed on the Mac") == !isReadable)
    }

    @Test("A cloud model, which has no layers, doesn't keep the files of other Ollama models", arguments: ["[]", "null"])
    func cloudModel(layers: String) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifest = #"{"config": {"digest": "sha256:\#(String(repeating: "a", count: 64))"}, "layers": \#(layers)}"#
        try fixture.sandbox.writeFile(
            ".ollama/models/manifests/registry.ollama.ai/library/gpt-oss/120b-cloud", data: Data(manifest.utf8)
        )

        #expect(try OllamaProvider.liveLocalBlobRefCounts(in: fixture.root.path)[fixture.unsharedBlob.lastPathComponent] == 1)
        _ = try await fixture.engine.archive(model: fixture.removed, options: fixture.options())
        #expect(fixture.exists(fixture.sharedBlob))
        #expect(!fixture.exists(fixture.unsharedBlob))
    }

    @Test("An Ollama model whose manifest is behind a link still counts as a user of its files", arguments: [false, true])
    func manifestBehindLink(linksFolder: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let item = linksFolder ? fixture.otherManifest.deletingLastPathComponent() : fixture.otherManifest
        let moved = fixture.sandbox.homeURL.appendingPathComponent("elsewhere")
        try fm.moveItem(at: item, to: moved)
        try fm.createSymbolicLink(at: item, withDestinationURL: moved)
        // A link that leads back to a folder above it doesn't make the search go on forever, or count anything twice.
        let manifests = fixture.root.appendingPathComponent("manifests")
        try fm.createSymbolicLink(at: manifests.appendingPathComponent("loop"), withDestinationURL: manifests)

        let counts = try OllamaProvider.liveLocalBlobRefCounts(in: fixture.root.path)
        #expect(counts[fixture.sharedBlob.lastPathComponent] == 2)
        #expect(counts[fixture.unsharedBlob.lastPathComponent] == 1)
        // Scans count it too, even if they don't list the model.
        let scan = await fixture.scan()
        #expect(scan.warnings.isEmpty)
        let removed = try #require(scan.models.first { $0.id == fixture.removed.id })
        let sharedBytes = PathHelpers.fileAttributes(at: fixture.sharedBlob).allocated
        #expect(removed.sharedBytes == sharedBytes)
        #expect(batch([removed], in: scan) == (removed.allocatedBytes - sharedBytes, sharedBytes))
        _ = try await fixture.engine.archive(model: fixture.removed, options: fixture.options())
        #expect(fixture.exists(fixture.sharedBlob))
        #expect(!fixture.exists(fixture.unsharedBlob))
    }

    @Test("An unreadable manifest in one Ollama folder doesn't keep files in another")
    func otherModelsFolder() async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let second = fixture.sandbox.homeURL.appendingPathComponent("other-ollama")
        try FileManager.default.copyItem(at: fixture.root, to: second)
        let environment = fixture.sandbox.environment(extraEnv: ["OLLAMA_MODELS": second.path])
        let models = await ProviderRegistry().scanAll(env: environment).models
        try #require(models.count == 4)
        let all = models.reduce(0) { $0 + $1.allocatedBytes } - 2 * PathHelpers.fileAttributes(at: fixture.sharedBlob).allocated
        #expect(await fixture.preview(models).reclaimableLocalBytes == all)

        try fixture.setPermissions(0o000, of: fixture.otherManifest)
        let report = await fixture.preview(models)
        // The model whose manifest it is can't be archived, so its own files don't count (MM-50).
        let unsharedBytes = PathHelpers.fileAttributes(at: fixture.unsharedBlob).allocated
        #expect(report.sharedLocalBytesRetained == fixture.blobBytes)
        #expect(report.reclaimableLocalBytes == all - fixture.other.allocatedBytes - unsharedBytes)
        #expect(report.blockingWarnings.count == 1 && report.archiveOrder.count == 3)
        #expect(report.warnings.filter { $0.title == "Ollama files will stay on Mac" }.count == 1)

        let scan = await ProviderRegistry().scanAll(env: environment)
        try #require(scan.models.count == 3)
        #expect(scan.warnings.count == 1)
        for model in scan.models where model.rootPath == second.path {
            #expect(model.reclaimableBytes == models.first { $0.id == model.id }?.reclaimableBytes)
        }
        #expect(batch(scan.models, in: scan).remainingSharedBytes == fixture.blobBytes)
    }

    @Test("Counting the users of Ollama files fails if there is no manifests folder to read")
    func missingManifestsFolder() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        #expect(throws: (any Error).self) { try OllamaProvider.liveLocalBlobRefCounts(in: sandbox.homeURL.path) }
    }

    // MARK: - Sizes in scans (MM-45)

    private func batch(_ models: [LocalModel], in scan: ScanResult) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
        ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
    }

    @Test("If a manifest can't be read, a scan counts no file of the other Ollama models as reclaimable, and says why",
          arguments: Damage.allCases)
    func scanWithUnreadableManifest(damage: Damage) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let blobBytes = fixture.blobBytes
        let manifestBytes = fixture.removed.allocatedBytes - blobBytes
        let repair = try damage.apply(to: fixture.otherManifest)

        let scan = await fixture.scan()
        #expect(scan.models.map(\.id) == [fixture.removed.id])
        let model = try #require(scan.models.first)
        #expect(model.reclaimableBytes == manifestBytes)
        #expect(model.sharedBytes == blobBytes)
        #expect(batch([model], in: scan) == (manifestBytes, blobBytes))
        #expect(await fixture.preview([model]).reclaimableLocalBytes == manifestBytes)
        #expect(scan.totalLocalAllocatedBytes == model.allocatedBytes)
        #expect(scan.warnings.count == 1)
        #expect(scan.warnings.first?.detail.contains("manifests/registry.ollama.ai/library/llama3-coder") == true)

        try repair()
        let repaired = await fixture.scan()
        #expect(repaired.warnings.isEmpty)
        #expect(repaired.models.first { $0.id == model.id }?.reclaimableBytes == fixture.removed.reclaimableBytes)
        #expect(fixture.removed.reclaimableBytes > manifestBytes)
        #expect(batch(repaired.models, in: repaired) == (repaired.totalLocalAllocatedBytes, 0))
    }

    enum ChangeDuringScan: CaseIterable { case none, modelsSwapFiles, modelIsRenamed, modelGetsFilesOfOther }

    @Test("A scan counts a file as shared if an Ollama model starts to use it after the models were listed (MM-69)",
          arguments: ChangeDuringScan.allCases)
    func modelsChangeDuringScan(change: ChangeDuringScan) async throws {
        let fixture = try await Fixture()
        defer { fixture.sandbox.cleanup() }
        let root = DiscoveredRoot(providerId: .ollama, path: fixture.root.path, label: "Ollama", source: "test")
        let manifest = URL(fileURLWithPath: fixture.removed.fullPath)
        let contents = try Data(contentsOf: manifest)
        let otherContents = try Data(contentsOf: fixture.otherManifest)

        let result = OllamaProvider().scanCountingBlobs(
            root: root, env: fixture.sandbox.environment(), installStatus: .installed
        ) { path, otherFolders in
            switch change {
            case .none: break
            case .modelsSwapFiles:
                try otherContents.write(to: manifest)
                try contents.write(to: fixture.otherManifest)
            case .modelIsRenamed:
                try FileManager.default.moveItem(at: manifest, to: manifest.deletingLastPathComponent().appendingPathComponent("new"))
            case .modelGetsFilesOfOther: try otherContents.write(to: manifest)
            }
            return try OllamaProvider.liveLocalBlobs(in: path, otherFolders: otherFolders)
        }

        // They are listed as they were before the change.
        #expect(Set(result.models.map(\.id)) == [fixture.removed.id, fixture.other.id])
        let blob = "blobs/\(fixture.unsharedBlob.lastPathComponent)"
        let otherBlob = try #require(fixture.other.files.first { $0.relativePath.hasPrefix("blobs/") && !$0.isSharedBlob }).relativePath
        let unshared = result.models.flatMap(\.files).filter { $0.relativePath.hasPrefix("blobs/") && !$0.isSharedBlob }
        let expected: Set<String> = switch change {
        case .none: [blob, otherBlob]
        case .modelsSwapFiles: []
        case .modelIsRenamed: [otherBlob]
        case .modelGetsFilesOfOther: [blob] // No model needs it any more.
        }
        #expect(Set(unshared.map(\.relativePath)) == expected)

        // A selection of one model shows the same sizes as the model itself.
        let counts = ProviderRegistry.holderCounts(for: result.models, ollamaRefCounts: [Data(root.path.utf8): try result.blobRefCounts.get()])
        for model in result.models {
            let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: counts)
            #expect(batch == (model.reclaimableBytes, model.sharedBytes))
        }
    }

    @Test("A scan says so if the only Ollama manifest can't be read, although it lists no model")
    func onlyManifestIsUnreadable() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let manifest = try sandbox.writeFile(".ollama/models/manifests/registry.ollama.ai/library/llama3/8b", data: Data())
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment())
        #expect(scan.models.isEmpty)
        #expect(scan.warnings.count == 1)
        #expect(scan.warnings.first?.detail.contains(manifest.path) == true)
    }

    @Test("An Ollama folder without models isn't reported as unreadable", arguments: [nil, "manifests", "manifests-v2"])
    func noModels(folder: String?) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let root = sandbox.homeURL.appendingPathComponent(".ollama/models")
        try FileManager.default.createDirectory(
            at: folder.map(root.appendingPathComponent) ?? root, withIntermediateDirectories: true
        )
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment())
        #expect(scan.roots.contains { $0.providerId == .ollama })
        #expect(scan.models.isEmpty)
        #expect(scan.warnings.isEmpty)
    }
}
