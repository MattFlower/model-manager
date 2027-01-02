import Foundation
import Testing
@testable import ModelVaultCore

/// Two Ollama models folders with their own manifests, where `blobs` in one is a link to `blobs` in the other (MM-47).
@Suite("Ollama Folders With the Same Blobs")
struct OllamaSharedBlobsFolderTests {
    /// `removed` is in `~/.ollama/models` and `other` in the folder in `OLLAMA_MODELS`. They share `sharedBlob`.
    private struct Fixture {
        let sandbox: SyntheticSandbox
        let root: URL
        let otherRoot: URL
        let database: CatalogDatabase
        let engine: TransferEngine
        let sharedBlob: String
        /// The file that only `removed` uses.
        let unsharedBlob: String
        let otherUnsharedBlob: String

        static let manifests = "manifests/registry.ollama.ai/library"
        private let fm = FileManager.default

        /// `linkIsInOther` says which of the folders has the link.
        init(linkIsInOther: Bool = true) throws {
            sandbox = try SyntheticSandbox()
            root = sandbox.homeURL.appendingPathComponent(".ollama/models")
            otherRoot = sandbox.homeURL.appendingPathComponent("other-ollama")
            (sharedBlob, unsharedBlob, otherUnsharedBlob) = try sandbox.createOllamaSharedBlobFixtures()
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            let trash = FakeTrash(folder: sandbox.baseURL.appendingPathComponent("trash"))
            engine = TransferEngine(
                vault: VaultStore(rootURL: sandbox.vaultURL), database: database, moveToTrash: { try trash.moveIn($0) }
            )

            try fm.createDirectory(at: otherRoot.appendingPathComponent(Self.manifests), withIntermediateDirectories: true)
            try fm.moveItem(
                at: root.appendingPathComponent(Self.manifests + "/llama3-coder"),
                to: otherRoot.appendingPathComponent(Self.manifests + "/llama3-coder")
            )
            let (blobs, otherBlobs) = (root.appendingPathComponent("blobs"), otherRoot.appendingPathComponent("blobs"))
            if !linkIsInOther { try fm.moveItem(at: blobs, to: otherBlobs) }
            try fm.createSymbolicLink(
                at: linkIsInOther ? otherBlobs : blobs, withDestinationURL: linkIsInOther ? blobs : otherBlobs
            )
        }

        /// Replaces the link in the other folder with a folder that has copies of the files.
        func giveOtherItsOwnBlobs() throws {
            let otherBlobs = otherRoot.appendingPathComponent("blobs")
            try fm.removeItem(at: otherBlobs)
            try fm.copyItem(at: root.appendingPathComponent("blobs"), to: otherBlobs)
        }

        func linkOtherBlobs() throws {
            let otherBlobs = otherRoot.appendingPathComponent("blobs")
            try fm.removeItem(at: otherBlobs)
            try fm.createSymbolicLink(at: otherBlobs, withDestinationURL: root.appendingPathComponent("blobs"))
        }

        var otherManifest: URL { otherRoot.appendingPathComponent(Self.manifests + "/llama3-coder/8b") }

        func scan() async -> ScanResult {
            await ProviderRegistry().scanAll(env: sandbox.environment(extraEnv: ["OLLAMA_MODELS": otherRoot.path]))
        }

        func options(cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify) -> TransferOptions {
            TransferOptions(cleanupMode: cleanupMode, nasSafetyBufferBytes: 1024 * 1024)
        }

        func preview(_ models: [LocalModel]) async -> PreFlightReport {
            await engine.preflightArchive(models: models, options: options(), checkProcesses: false)
        }

        /// The disk space of files in `blobs`.
        func bytes(_ names: String...) -> Int64 {
            names.reduce(0) { $0 + PathHelpers.fileAttributes(at: root.appendingPathComponent("blobs/\($1)")).allocated }
        }

        var blobs: Set<String> {
            // One of the folders may be missing.
            let names = [root, otherRoot].lazy.compactMap { try? fm.contentsOfDirectory(atPath: $0.path + "/blobs/") }.first
            return Set(names ?? [])
        }
    }

    private func find(_ name: String, in scan: ScanResult) throws -> LocalModel {
        try #require(scan.models.first { $0.displayName == name })
    }

    @Test(
        "Removing an Ollama model keeps the files that a model in another folder with the same blobs uses",
        arguments: [false, true], [LocalCleanupMode.deleteImmediatelyAfterVerify, .moveToTrash]
    )
    func removingKeepsFilesOfOtherFolder(linkIsInOther: Bool, mode: LocalCleanupMode) async throws {
        let fixture = try Fixture(linkIsInOther: linkIsInOther)
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        let removed = try find("llama3:8b", in: scan)
        let other = try find("llama3-coder:8b", in: scan)

        let report = await fixture.preview([removed])
        #expect(report.sharedLocalBytesRetained == fixture.bytes(fixture.sharedBlob))
        #expect(report.reclaimableLocalBytes == removed.allocatedBytes - fixture.bytes(fixture.sharedBlob))
        _ = try await fixture.engine.archive(model: removed, options: fixture.options(cleanupMode: mode))
        #expect(fixture.blobs == [fixture.sharedBlob, fixture.otherUnsharedBlob])

        // The other model is still complete, and removing it too deletes the rest.
        let left = await fixture.scan()
        #expect(left.models.map(\.id) == [other.id])
        #expect(left.models.first?.hasIncompleteFiles == false)
        _ = try await fixture.engine.archive(model: other, options: fixture.options(cleanupMode: mode))
        #expect(fixture.blobs == [])
    }

    @Test("Sizes in a scan count a file as shared if a model in another folder with the same blobs uses it", arguments: [false, true])
    func scanSizes(linkIsInOther: Bool) async throws {
        let fixture = try Fixture(linkIsInOther: linkIsInOther)
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        try #require(scan.models.count == 2)
        let shared = fixture.bytes(fixture.sharedBlob)
        func batch(_ models: [LocalModel]) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
            ProviderRegistry.computeBatchReclaimableBytes(selected: models, sharedBlobRefCounts: scan.sharedBlobRefCounts)
        }

        for model in scan.models {
            #expect(model.sharedBytes == shared)
            #expect(model.reclaimableBytes == model.allocatedBytes - shared)
            #expect(batch([model]) == (model.allocatedBytes - shared, shared))
        }
        #expect(batch(scan.models) == (scan.totalLocalAllocatedBytes, 0))
        let report = await fixture.preview(scan.models)
        #expect(report.reclaimableLocalBytes == scan.totalLocalAllocatedBytes)
        #expect(report.sharedLocalBytesRetained == 0)
    }

    @Test("A file still counts as shared with a model in another folder if the last model here is removed during a scan (MM-69)",
          arguments: [false, true])
    func lastModelRemovedDuringScan(linkIsInOther: Bool) async throws {
        let fixture = try Fixture(linkIsInOther: linkIsInOther)
        defer { fixture.sandbox.cleanup() }
        let root = DiscoveredRoot(providerId: .ollama, path: fixture.root.path, label: "Ollama", source: "test")
        let result = OllamaProvider().scanCountingBlobs(
            root: root, env: fixture.sandbox.environment(extraEnv: ["OLLAMA_MODELS": fixture.otherRoot.path]),
            installStatus: .installed
        ) { path, otherFolders in
            // Ollama deletes the folder too when it's empty.
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("manifests"))
            return try OllamaProvider.liveLocalBlobs(in: path, otherFolders: otherFolders)
        }

        let model = try #require(result.models.first)
        #expect(result.models.count == 1)
        let shared = model.files.filter(\.isSharedBlob).map(\.relativePath)
        #expect(shared == ["blobs/\(fixture.sharedBlob)"])
        let counts = ProviderRegistry.holderCounts(for: [model], ollamaRefCounts: [Data(root.path.utf8): try result.blobRefCounts.get()])
        let batch = ProviderRegistry.computeBatchReclaimableBytes(selected: [model], sharedBlobRefCounts: counts)
        #expect(batch == (model.reclaimableBytes, fixture.bytes(fixture.sharedBlob)))
    }

    @Test("A file counts as shared if a manifest in another Ollama folder writes its digest in capitals")
    func capitalDigestInOtherFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let digest = fixture.sharedBlob.dropFirst("sha256-".count)
        let manifest = try String(contentsOf: fixture.otherManifest, encoding: .utf8)
        try manifest.replacingOccurrences(of: digest, with: digest.uppercased())
            .write(to: fixture.otherManifest, atomically: true, encoding: .utf8)

        let scan = await fixture.scan()
        let removed = try find("llama3:8b", in: scan)
        let shared = fixture.bytes(fixture.sharedBlob)
        #expect(removed.sharedBytes == shared)
        let inScan = ProviderRegistry.computeBatchReclaimableBytes(
            selected: [removed], sharedBlobRefCounts: scan.sharedBlobRefCounts
        )
        #expect(inScan == (removed.allocatedBytes - shared, shared))
        #expect(await fixture.preview([removed]).sharedLocalBytesRetained == shared)
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.sharedBlob, fixture.otherUnsharedBlob])
    }

    @Test("Removing an Ollama model keeps its files if a manifest in another folder with the same blobs can't be read")
    func unreadableManifestInOtherFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        let removed = try find("llama3:8b", in: scan)
        try Data("{".utf8).write(to: fixture.otherManifest)

        let kept = fixture.bytes(fixture.sharedBlob, fixture.unsharedBlob)
        let now = await fixture.scan()
        #expect(try find("llama3:8b", in: now).sharedBytes == kept)
        #expect(ProviderRegistry.computeBatchReclaimableBytes(
            selected: now.models, sharedBlobRefCounts: now.sharedBlobRefCounts
        ) == (removed.allocatedBytes - kept, kept))
        #expect(now.warnings.count == 1)
        #expect(now.warnings.first?.detail.contains("other-ollama/" + Fixture.manifests + "/llama3-coder/8b") == true)
        let report = await fixture.preview([removed])
        #expect(report.sharedLocalBytesRetained == kept)
        #expect(report.reclaimableLocalBytes == removed.allocatedBytes - kept)
        // Both folders have the problem, but one warning is enough.
        let warnings = await fixture.preview(scan.models).warnings.filter { $0.title == "Ollama files will stay on Mac" }
        #expect(warnings.count == 1)
        #expect(warnings.first?.detail.contains("other-ollama/" + Fixture.manifests + "/llama3-coder/8b") == true)

        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.sharedBlob, fixture.unsharedBlob, fixture.otherUnsharedBlob])
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "archive" })
        #expect(audit.detail.contains("other-ollama/" + Fixture.manifests))
    }

    @Test("Removing an Ollama model after another folder disappeared keeps its files only if both had the same blobs", arguments: [
        false, true,
    ])
    func otherFolderIsGone(hadSameBlobs: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        if !hadSameBlobs { try fixture.giveOtherItsOwnBlobs() }
        let removed = try find("llama3:8b", in: await fixture.scan())
        // As if its disk was disconnected.
        try FileManager.default.moveItem(at: fixture.otherRoot, to: fixture.sandbox.homeURL.appendingPathComponent("disconnected"))

        let warnings = await fixture.preview([removed]).warnings.filter { $0.title == "Ollama files will stay on Mac" }
        #expect(warnings.count == (hadSameBlobs ? 1 : 0))
        #expect(warnings.allSatisfy { $0.detail.contains("other-ollama can't be read.") })
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        // Without the other folder, nothing else uses `sharedBlob`, and nothing at all uses `otherUnsharedBlob`.
        #expect(fixture.blobs == (hadSameBlobs
            ? [fixture.sharedBlob, fixture.unsharedBlob, fixture.otherUnsharedBlob] : [fixture.otherUnsharedBlob]))
    }

    @Test("Removing an Ollama model keeps its files if a folder that couldn't be read in the scan is gone")
    func otherFolderWasUnreadableInScan() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        func setPermissions(_ permissions: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: fixture.otherRoot.path)
        }
        try setPermissions(0o000)
        let scan = await fixture.scan()
        try setPermissions(0o755)
        let removed = try find("llama3:8b", in: scan)
        #expect(removed.sharedBytes == fixture.bytes(fixture.sharedBlob, fixture.unsharedBlob))
        try FileManager.default.moveItem(at: fixture.otherRoot, to: fixture.sandbox.homeURL.appendingPathComponent("disconnected"))

        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.sharedBlob, fixture.unsharedBlob, fixture.otherUnsharedBlob])
    }

    enum PlaceInScan: CaseIterable { case otherIsMissing, defaultIsMissing, defaultIsLinkToOther }

    @Test("Removing an Ollama model keeps the files that a folder which appeared after the scan uses", arguments: PlaceInScan.allCases)
    func otherFolderAppearsAfterScan(place: PlaceInScan) async throws {
        let isDefault = place != .otherIsMissing
        let fixture = try Fixture(linkIsInOther: !isDefault)
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let folder = isDefault ? fixture.root : fixture.otherRoot
        let elsewhere = fixture.sandbox.homeURL.appendingPathComponent("disconnected")
        try fm.moveItem(at: folder, to: elsewhere)
        if place == .defaultIsLinkToOther { try fm.createSymbolicLink(at: folder, withDestinationURL: fixture.otherRoot) }
        let scan = await fixture.scan()
        try #require(scan.models.count == 1)
        let removed = scan.models[0]
        // As if its disk was connected.
        if place == .defaultIsLinkToOther { try fm.removeItem(at: folder) }
        try fm.moveItem(at: elsewhere, to: folder)

        let shared = fixture.bytes(fixture.sharedBlob)
        let report = await fixture.preview([removed])
        #expect(report.sharedLocalBytesRetained == shared)
        #expect(report.reclaimableLocalBytes == removed.allocatedBytes - shared)
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.sharedBlob, isDefault ? fixture.unsharedBlob : fixture.otherUnsharedBlob])
        #expect(await fixture.scan().models.map(\.hasIncompleteFiles) == [false])
    }

    @Test("A place for an Ollama folder that has none after the scan doesn't keep files", arguments: PlaceInScan.allCases)
    func otherFolderStaysMissing(place: PlaceInScan) async throws {
        let isDefault = place != .otherIsMissing
        let fixture = try Fixture(linkIsInOther: !isDefault)
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let folder = isDefault ? fixture.root : fixture.otherRoot
        try fm.removeItem(at: folder)
        if place == .defaultIsLinkToOther { try fm.createSymbolicLink(at: folder, withDestinationURL: fixture.otherRoot) }
        let scan = await fixture.scan()
        try #require(scan.models.count == 1)
        let removed = scan.models[0]
        #expect(scan.warnings.isEmpty)
        #expect(removed.sharedBytes == 0)
        if place == .defaultIsLinkToOther {
            #expect(await fixture.preview([removed]).reclaimableLocalBytes == removed.allocatedBytes)
            try fm.removeItem(at: folder)
        }

        let report = await fixture.preview([removed])
        #expect(report.reclaimableLocalBytes == removed.allocatedBytes)
        #expect(!report.warnings.contains { $0.title == "Ollama files will stay on Mac" })
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [isDefault ? fixture.unsharedBlob : fixture.otherUnsharedBlob])
    }

    @Test("A scan records another place for an Ollama folder whose path differs only in how it writes an accent")
    func otherPlaceInAnotherUnicodeForm() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let base = fixture.sandbox.homeURL.path
        let home = base + "/Jos\u{e9}"
        try FileManager.default.createDirectory(atPath: home + "/.ollama", withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: fixture.root.path, toPath: home + "/.ollama/models")
        func paths(environmentPath: String) async -> [[Data]] {
            let environment = ProviderEnvironment(
                homeDirectory: home, envVars: ["OLLAMA_MODELS": environmentPath], searchPaths: [], applicationDirectories: []
            )
            return await ProviderRegistry().scanAll(env: environment).models.map { $0.otherOllamaFolders.map { Data($0.path.utf8) } }
        }

        #expect(await paths(environmentPath: home + "/.ollama/models") == [[]])
        let otherForm = base + "/Jose\u{301}/.ollama/models"
        #expect(await paths(environmentPath: otherForm).map(\.count) == [1])
    }

    @Test("Removing an Ollama model looks again whether another folder has the same blobs", arguments: [false, true])
    func blobsLinkedAfterScan(sameInScan: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        if !sameInScan { try fixture.giveOtherItsOwnBlobs() }
        let removed = try find("llama3:8b", in: await fixture.scan())
        #expect(removed.otherOllamaFolders.map(\.mayHaveSharedBlobsInScan) == [sameInScan])
        if sameInScan {
            try fixture.giveOtherItsOwnBlobs()
        } else {
            try fixture.linkOtherBlobs()
        }

        let retained = sameInScan ? 0 : fixture.bytes(fixture.sharedBlob)
        #expect(await fixture.preview([removed]).sharedLocalBytesRetained == retained)
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == (sameInScan
            ? [fixture.otherUnsharedBlob] : [fixture.sharedBlob, fixture.otherUnsharedBlob]))
    }

    @Test("Two Ollama folders with the same manifests and blobs count as one user of each file")
    func sameManifestsToo() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let otherManifests = fixture.otherRoot.appendingPathComponent("manifests")
        try fm.removeItem(at: otherManifests)
        try fm.createSymbolicLink(at: otherManifests, withDestinationURL: fixture.root.appendingPathComponent("manifests"))

        let scan = await fixture.scan()
        try #require(scan.models.count == 2) // The same model, once for each folder.
        for selected in [[scan.models[0]], [scan.models[1]], scan.models] {
            let inScan = ProviderRegistry.computeBatchReclaimableBytes(
                selected: selected, sharedBlobRefCounts: scan.sharedBlobRefCounts
            )
            #expect(inScan == (scan.totalLocalAllocatedBytes, 0))
            let report = await fixture.preview(selected)
            #expect(report.reclaimableLocalBytes == scan.totalLocalAllocatedBytes)
            #expect(report.sharedLocalBytesRetained == 0)
        }
        #expect(scan.models.allSatisfy { $0.sharedBytes == 0 })
        _ = try await fixture.engine.archive(model: scan.models[0], options: fixture.options())
        #expect(fixture.blobs == [fixture.otherUnsharedBlob])
    }

    @Test("An Ollama folder without models doesn't keep the files in blobs that it shares", arguments: [false, true])
    func otherFolderHasNoModels(hasManifestsFolder: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifests = fixture.otherRoot.appendingPathComponent("manifests")
        try FileManager.default.removeItem(at: manifests)
        if hasManifestsFolder { try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true) }
        let removed = try find("llama3:8b", in: await fixture.scan())

        #expect(await fixture.preview([removed]).reclaimableLocalBytes == removed.allocatedBytes)
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.otherUnsharedBlob])
    }

    @Test("Removing an Ollama model keeps the files of a model in manifests-v2 of another folder with the same blobs")
    func otherManifestIsInV2() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let manifest = try Data(contentsOf: fixture.otherManifest)
        let manifestBlob = "sha256-" + SyntheticSandbox.sha256Hex(manifest)
        try manifest.write(to: fixture.root.appendingPathComponent("blobs/" + manifestBlob))
        try fm.removeItem(at: fixture.otherRoot.appendingPathComponent("manifests"))
        let folder = fixture.otherRoot.appendingPathComponent("manifests-v2/ollama.com/library/llama3-coder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: folder.appendingPathComponent("8b").path, withDestinationPath: "../../../../blobs/" + manifestBlob
        )
        let removed = try find("llama3:8b", in: await fixture.scan())

        #expect(await fixture.preview([removed]).sharedLocalBytesRetained == fixture.bytes(fixture.sharedBlob))
        _ = try await fixture.engine.archive(model: removed, options: fixture.options())
        #expect(fixture.blobs == [fixture.sharedBlob, fixture.otherUnsharedBlob, manifestBlob])
    }
}
