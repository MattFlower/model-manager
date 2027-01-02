import Foundation
import Testing
@testable import ModelVaultCore

/// Writes to an Ollama models folder what Ollama 0.40.25 does: links in `manifests-v2` that lead to manifests in `blobs/`,
/// and for some models also a file in `manifests`, which older Ollama versions can read.
private struct OllamaStore {
    enum Folder: String { case legacy = "manifests/registry.ollama.ai", v2 = "manifests-v2/ollama.com" }

    static let manifestType = "application/vnd.docker.distribution.manifest.v2+json"
    static let listType = "application/vnd.ollama.manifest.list.v2+json"

    let root: URL
    private let fm = FileManager.default

    /// `name` is such as `library/llama3/8b`.
    func entry(_ name: String, in folder: Folder) -> URL { root.appendingPathComponent("\(folder.rawValue)/\(name)") }
    func blob(_ name: String) -> URL { root.appendingPathComponent("blobs/\(name)") }
    var blobs: Set<String> { Set((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path)) ?? []) }

    @discardableResult
    func addBlob(_ data: Data) throws -> String {
        let name = "sha256-" + SyntheticSandbox.sha256Hex(data)
        try fm.createDirectory(at: root.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try data.write(to: blob(name))
        return name
    }

    private func descriptor(
        _ blobName: String, type: String = "application/vnd.ollama.image.model", tensor: String? = nil
    ) -> [String: Any] {
        var object: [String: Any] = [
            "mediaType": type, "digest": blobName.replacingOccurrences(of: "sha256-", with: "sha256:"), "size": 1,
        ]
        object["name"] = tensor
        return object
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }

    private func manifest(config: String, layers: [[String: Any]], runner: String? = nil) throws -> Data {
        var object: [String: Any] = [
            "schemaVersion": 2, "mediaType": Self.manifestType,
            "config": descriptor(config, type: "application/vnd.docker.container.image.v1+json"), "layers": layers,
        ]
        object["runner"] = runner
        return try json(object)
    }

    func link(_ name: String, to blobName: String) throws {
        let link = entry(name, in: .v2)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../../../blobs/\(blobName)")
    }

    /// Like `link`, but in `manifests-v2/registry.ollama.ai`, which Ollama takes for the same registry. Returns where it is.
    @discardableResult
    func linkUnderOtherRegistryName(_ name: String, to blobName: String) throws -> URL {
        let link = root.appendingPathComponent("manifests-v2/registry.ollama.ai/\(name)")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../../../blobs/\(blobName)")
        return link
    }

    private func writeLegacy(_ name: String, _ data: Data) throws {
        let file = entry(name, in: .legacy)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    /// `ollama create` and `ollama cp`. Returns the name of the manifest's blob.
    @discardableResult
    func create(
        _ name: String, config: String, layers: [String], tensor: String? = nil, runner: String? = nil
    ) throws -> String {
        let descriptors = layers.map { descriptor($0, tensor: tensor) }
        let blobName = try addBlob(manifest(config: config, layers: descriptors, runner: runner))
        try link(name, to: blobName)
        try? fm.removeItem(at: entry(name, in: .legacy))
        return blobName
    }

    /// `ollama pull`.
    @discardableResult
    func pull(_ name: String, config: String, layers: [String]) throws -> String {
        let blobName = try create(name, config: config, layers: layers)
        try writeLegacy(name, config: config, layers: layers, manifest: blobName)
        return blobName
    }

    /// Writes the file in `manifests`, which also lists `manifestBlob`, so that older Ollama versions don't delete that.
    func writeLegacy(
        _ name: String, config: String, layers: [String], manifest manifestBlob: String, tensor: String? = nil, runner: String? = nil
    ) throws {
        let descriptors = layers.map { descriptor($0, tensor: tensor) } + [descriptor(manifestBlob, type: Self.manifestType)]
        try writeLegacy(name, manifest(config: config, layers: descriptors, runner: runner))
    }

    /// `ollama pull` of a name that has a manifest for each kind of runner. Downloads only the first, whose config and layers
    /// are given. `others` are the names of the blobs of the rest. With the usual `runners`, Ollama prefers
    /// those on every Mac. With `inCapitals`, the list has the digests in capitals.
    @discardableResult
    func pullList(
        _ name: String, config: String, layers: [String], others: [String],
        runners: (first: String, others: String) = ("ggml", "llamacpp"), inCapitals: Bool = false
    ) throws -> (list: String, child: String) {
        let child = try addBlob(manifest(config: config, layers: layers.map { descriptor($0) }))
        let manifests = ([child] + others).map { blobName in
            let digest = blobName.dropFirst("sha256-".count)
            var object = descriptor("sha256-" + (inCapitals ? digest.uppercased() : String(digest)), type: Self.manifestType)
            object["runner"] = blobName == child ? runners.first : runners.others
            return object
        }
        let list = try addBlob(json(["schemaVersion": 2, "mediaType": Self.listType, "manifests": manifests]))
        try link(name, to: list)
        let anchors = [descriptor(list, type: Self.listType), descriptor(child, type: Self.manifestType)]
        try writeLegacy(name, manifest(config: config, layers: layers.map { descriptor($0) } + anchors, runner: runners.first))
        return (list, child)
    }

    /// `MigrateManifestLinks`, which Ollama doesn't call yet. Returns the name of the manifest's blob.
    @discardableResult
    func migrate(_ name: String) throws -> String {
        let legacy = entry(name, in: .legacy)
        let blobName = try addBlob(Data(contentsOf: legacy))
        try link(name, to: blobName)
        try fm.removeItem(at: legacy)
        return blobName
    }
}

/// Current Ollama versions keep manifests in `manifests-v2` too, or only there (MM-44).
@Suite("Ollama Models in manifests-v2")
struct OllamaManifestsV2Tests {
    /// `pulled` is in both folders, and `derived` was created from it with other parameters, so it's only in `manifests-v2`.
    private struct Fixture {
        let sandbox: SyntheticSandbox
        let store: OllamaStore
        let vault: VaultStore
        let database: CatalogDatabase
        let engine: TransferEngine
        let trash: FakeTrash
        let weights: String
        let config: String
        let params: String
        let otherConfig: String
        let otherParams: String
        let pulledManifest: String
        let derivedManifest: String

        static let pulled = "library/all-minilm/latest"
        static let derived = "library/derived/latest"

        init() throws {
            sandbox = try SyntheticSandbox()
            store = OllamaStore(root: sandbox.homeURL.appendingPathComponent(".ollama/models"))
            weights = try store.addBlob(Data((0..<(96 * 1024)).map { UInt8($0 % 251) }))
            config = try store.addBlob(Data("config".utf8))
            params = try store.addBlob(Data("params".utf8))
            otherConfig = try store.addBlob(Data("other config".utf8))
            otherParams = try store.addBlob(Data("other params".utf8))
            pulledManifest = try store.pull(Self.pulled, config: config, layers: [weights, params])
            derivedManifest = try store.create(Self.derived, config: otherConfig, layers: [weights, otherParams])
            vault = VaultStore(rootURL: sandbox.vaultURL)
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            let trash = FakeTrash(folder: sandbox.baseURL.appendingPathComponent("trash"))
            self.trash = trash
            engine = TransferEngine(vault: vault, database: database, moveToTrash: { try trash.moveIn($0) })
        }

        var derivedBlobs: Set<String> { [weights, otherConfig, otherParams, derivedManifest] }
        var pulledBlobs: Set<String> { [weights, config, params, pulledManifest] }

        func options(keepLocalCopy: Bool = false, mode: LocalCleanupMode = .deleteImmediatelyAfterVerify) -> TransferOptions {
            TransferOptions(
                cleanupMode: mode,
                nasSafetyBufferBytes: 1024 * 1024,
                localRestoreSafetyBufferBytes: 1024 * 1024,
                restoreHomeDirectory: sandbox.homeURL.path,
                keepLocalCopyOnArchive: keepLocalCopy
            )
        }

        func scan() async -> ScanResult { await ProviderRegistry().scanAll(env: sandbox.environment()) }

        func model(_ name: String) async throws -> LocalModel {
            try #require(await scan().models.first { $0.displayName == name })
        }

        func names() async -> [String] { await scan().models.map(\.displayName).sorted() }

        func removeEverything() throws { try FileManager.default.removeItem(at: store.root) }

        /// Makes `derived` the only model, with its manifest only in `folder`, such as `manifests/ollama.com`. As Ollama
        /// does, moves it unchanged: `manifests-v2` has a link to a file in `blobs/`, and `manifests` has the file itself.
        func moveDerivedManifest(to folder: String, contents: Data) throws {
            let fm = FileManager.default
            for other in ["manifests", "manifests-v2"] { try? fm.removeItem(at: store.root.appendingPathComponent(other)) }
            try? fm.removeItem(at: store.blob("sha256-" + SyntheticSandbox.sha256Hex(contents)))
            if folder == OllamaStore.Folder.v2.rawValue {
                try store.link(Self.derived, to: store.addBlob(contents))
            } else {
                let url = store.root.appendingPathComponent("\(folder)/\(Self.derived)")
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: url)
            }
        }

        func hasEntry(_ name: String, in folder: OllamaStore.Folder) -> Bool {
            PathHelpers.isSymlink(at: store.entry(name, in: folder))
                || FileManager.default.fileExists(atPath: store.entry(name, in: folder).path)
        }

        /// Whether Ollama could load the model from this folder.
        func works(_ name: String, in folder: OllamaStore.Folder) -> Bool {
            guard let used = OllamaProvider.blobNames(inManifestAt: store.entry(name, in: folder), modelsRootPath: store.root.path)
            else { return false }
            return used.isSubset(of: store.blobs)
        }
    }

    private func expectLocalContentChanged(_ body: () async throws -> Void) async {
        await #expect {
            try await body()
        } throws: { error in
            if case TransferError.localContentChanged = error { true } else { false }
        }
    }

    // MARK: - Scanning

    @Test("A scan lists each Ollama model once, whichever folders have its manifest")
    func scanListsBothFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let scan = await fixture.scan()
        #expect(scan.models.map(\.displayName).sorted() == ["all-minilm:latest", "derived:latest"])

        let pulled = try await fixture.model("all-minilm:latest")
        #expect(pulled.relativePath == "manifests/registry.ollama.ai/library/all-minilm/latest")
        #expect(pulled.id.hasSuffix(":manifests/registry.ollama.ai/library/all-minilm/latest"))
        #expect(pulled.symlinks == [SymlinkRecord(
            linkPath: "manifests-v2/ollama.com/library/all-minilm/latest", target: "../../../../blobs/\(fixture.pulledManifest)"
        )])
        #expect(Set(pulled.ollamaBlobDigests) == fixture.pulledBlobs)

        let derived = try await fixture.model("derived:latest")
        #expect(derived.relativePath == "manifests-v2/ollama.com/library/derived/latest")
        #expect(derived.id.hasSuffix(":manifests/registry.ollama.ai/library/derived/latest"))
        #expect(Set(derived.files.map(\.relativePath)) == Set(fixture.derivedBlobs.map { "blobs/\($0)" }))
        #expect(!pulled.hasIncompleteFiles && !derived.hasIncompleteFiles)

        // Only the weights are shared. A model's own two manifests don't make its files shared.
        let shared = scan.models.flatMap { model in model.files.filter(\.isSharedBlob).map(\.relativePath) }
        #expect(shared == Array(repeating: "blobs/\(fixture.weights)", count: 2))
    }

    @Test("Manifests that belong to one name in Ollama belong to one model")
    func names() {
        func path(_ manifestPath: String) -> String { OllamaModelName(manifestPath: manifestPath).path }
        let name = OllamaModelName(manifestPath: "manifests/registry.ollama.ai/library/llama3/8b")
        for other in [
            "manifests-v2/ollama.com/library/llama3/8b", "manifests/ollama.com/library/llama3/8b",
            "manifests-v2/registry.ollama.ai/library/llama3/8b",
        ] {
            #expect(OllamaModelName(manifestPath: other) == name)
        }
        #expect(name.defaultManifestPath == "manifests/registry.ollama.ai/library/llama3/8b")
        #expect(OllamaModelName(manifestPath: "manifests-v2/ollama.com/library/llama3/70b") != name)

        let local = OllamaModelName(manifestPath: "manifests-v2/localhost%3A5000/me/llama3/8b")
        #expect(local == OllamaModelName(manifestPath: "manifests/localhost:5000/me/llama3/8b"))
        #expect(OllamaProvider.formatDisplayName(fromManifestRelativePath: local.path) == "localhost:5000/me/llama3:8b")
        #expect(local == OllamaModelName(manifestPath: "manifests-v2/localhost%3a5000/me/llama3/8b"))
        #expect(local.defaultManifestPath == "manifests/localhost:5000/me/llama3/8b")

        // Ollama doesn't look here, so nothing says that these are the same model.
        #expect(OllamaModelName(manifestPath: "manifests/odd/8b") != OllamaModelName(manifestPath: "manifests-v2/odd/8b"))
        #expect(OllamaModelName(manifestPath: "manifests-v2/odd/8b").defaultManifestPath == "manifests-v2/odd/8b")
    }

    // MARK: - Cleanup

    @Test("Removing an Ollama model keeps the files of a model that is only in manifests-v2", arguments: [
        LocalCleanupMode.deleteImmediatelyAfterVerify, .moveToTrash,
    ])
    func cleanupKeepsFilesOfV2Models(mode: LocalCleanupMode) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let pulled = try await fixture.model("all-minilm:latest")
        let report = await fixture.engine.preflightArchive(models: [pulled], options: fixture.options(), checkProcesses: false)
        #expect(report.reclaimableLocalBytes == pulled.reclaimableBytes)
        #expect(report.sharedLocalBytesRetained == PathHelpers.fileAttributes(at: fixture.store.blob(fixture.weights)).allocated)

        _ = try await fixture.engine.archive(model: pulled, options: fixture.options(mode: mode))
        #expect(!fixture.hasEntry(Fixture.pulled, in: .legacy) && !fixture.hasEntry(Fixture.pulled, in: .v2))
        #expect(fixture.store.blobs == fixture.derivedBlobs)
        #expect(fixture.works(Fixture.derived, in: .v2))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "archive" })
        #expect(audit.bytesReclaimed == (mode == .moveToTrash ? 0 : report.reclaimableLocalBytes))
        if mode == .moveToTrash {
            #expect(Set(fixture.trash.items) == ["latest", "latest 2", fixture.config, fixture.params, fixture.pulledManifest])
        }

        // The last model takes the rest with it.
        _ = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options(mode: mode))
        #expect(fixture.store.blobs.isEmpty)
        #expect(await fixture.names().isEmpty)
    }

    @Test("Removing an Ollama model that is only in manifests-v2 keeps the files of the model it was made from")
    func cleanupOfV2Model() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        // A second name for the same manifest, as `ollama cp` makes. Without it, the manifest's own blob is unused.
        try fixture.store.create("library/copied/latest", config: fixture.otherConfig, layers: [fixture.weights, fixture.otherParams])
        _ = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        #expect(!fixture.hasEntry(Fixture.derived, in: .v2))
        #expect(fixture.store.blobs == fixture.pulledBlobs.union(fixture.derivedBlobs))
        #expect(fixture.works("library/copied/latest", in: .v2))

        _ = try await fixture.engine.archive(model: fixture.model("copied:latest"), options: fixture.options())
        #expect(fixture.store.blobs == fixture.pulledBlobs)
        #expect(fixture.works(Fixture.pulled, in: .v2) && fixture.works(Fixture.pulled, in: .legacy))
    }

    @Test("Manifests are found if Ollama deleted the empty manifests folder")
    func noLegacyFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try fixture.store.create(Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params])
        try FileManager.default.removeItem(at: fixture.store.root.appendingPathComponent("manifests"))
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest"])
        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        #expect(fixture.store.blobs == fixture.derivedBlobs)
    }

    @Test("Removing an Ollama model keeps its files if a manifest in manifests-v2 can't be read")
    func unreadableV2Manifest() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let pulled = try await fixture.model("all-minilm:latest")
        let manifest = fixture.store.blob(fixture.derivedManifest)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: manifest.path)
        let before = fixture.store.blobs

        let report = await fixture.engine.preflightArchive(models: [pulled], options: fixture.options(), checkProcesses: false)
        #expect(report.warnings.contains { $0.detail.contains("manifests-v2/ollama.com/library/derived/latest") })
        let scan = await fixture.scan()
        #expect(scan.warnings.contains { $0.detail.contains("manifests-v2/ollama.com/library/derived/latest") })
        #expect(scan.models.map(\.id) == [pulled.id])
        #expect(scan.models.first?.reclaimableBytes == report.reclaimableLocalBytes)
        _ = try await fixture.engine.archive(model: pulled, options: fixture.options())
        #expect(!fixture.hasEntry(Fixture.pulled, in: .legacy) && !fixture.hasEntry(Fixture.pulled, in: .v2))
        #expect(fixture.store.blobs == before)
    }

    @Test("If one of a model's two manifests can't be read, a scan lists the model but counts none of its files as reclaimable (MM-45)")
    func oneOfTwoManifestsIsUnreadable() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try Data().write(to: fixture.store.entry(Fixture.pulled, in: .legacy))
        let scan = await fixture.scan()
        #expect(scan.models.map(\.displayName).sorted() == ["all-minilm:latest", "derived:latest"])
        #expect(scan.models.allSatisfy { $0.allocatedBytes > 0 && $0.reclaimableBytes == 0 })
        #expect(ProviderRegistry.computeBatchReclaimableBytes(
            selected: scan.models, sharedBlobRefCounts: scan.sharedBlobRefCounts
        ) == (0, scan.totalLocalAllocatedBytes))
        #expect(scan.warnings.count == 1)
    }

    @Test("A link to a manifest that is gone doesn't keep the files of other models")
    func danglingLink() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        // Older app versions left such links behind.
        let gone = "sha256-" + String(repeating: "0", count: 64)
        try fixture.store.link("library/gone/latest", to: gone)
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest"])
        #expect(await fixture.scan().warnings.isEmpty)
        let pulled = try await fixture.model("all-minilm:latest")
        let report = await fixture.engine.preflightArchive(models: [pulled], options: fixture.options(), checkProcesses: false)
        #expect(!report.warnings.contains { $0.title == "Ollama files will stay on Mac" })
        _ = try await fixture.engine.archive(model: pulled, options: fixture.options())
        #expect(fixture.store.blobs == fixture.derivedBlobs)
    }

    // MARK: - Lists of manifests

    @Test("The files of every manifest in a list count as used, and those that weren't downloaded don't matter")
    func manifestList() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let notDownloaded = "sha256-" + String(repeating: "1", count: 64)
        let (list, child) = try fixture.store.pullList(
            "library/listed/latest", config: fixture.config, layers: [fixture.weights, fixture.params], others: [notDownloaded]
        )
        // Only the list says which files this model needs.
        try FileManager.default.removeItem(at: fixture.store.entry("library/listed/latest", in: .legacy))
        let listed = try await fixture.model("listed:latest")
        #expect(Set(listed.ollamaBlobDigests) == [list, child, fixture.config, fixture.weights, fixture.params])
        #expect(!listed.hasIncompleteFiles)

        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        _ = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        #expect(fixture.store.blobs == Set(listed.ollamaBlobDigests))
        #expect(fixture.works("library/listed/latest", in: .v2))

        let archive = try await fixture.engine.archive(model: listed, options: fixture.options())
        #expect(fixture.store.blobs.isEmpty)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.store.blobs == Set(listed.ollamaBlobDigests))
        #expect(fixture.works("library/listed/latest", in: .v2))
    }

    @Test("A list is incomplete if none of its manifests was downloaded")
    func listWithoutManifests() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (_, child) = try fixture.store.pullList("library/listed/latest", config: fixture.config, layers: [fixture.weights], others: [])
        try FileManager.default.removeItem(at: fixture.store.entry("library/listed/latest", in: .legacy))
        try FileManager.default.removeItem(at: fixture.store.blob(child))
        #expect(try await fixture.model("listed:latest").hasIncompleteFiles)
    }

    @Test("A list needs files that the model's manifest for older Ollama versions doesn't name")
    func listNeedsMoreThanLegacyManifest() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        // The second manifest in the list is `derived`'s, which is on this Mac.
        try fixture.store.pullList(
            "library/listed/latest", config: fixture.config, layers: [fixture.weights, fixture.params], others: [fixture.derivedManifest]
        )
        let listed = try await fixture.model("listed:latest")
        #expect(fixture.derivedBlobs.isSubset(of: listed.ollamaBlobDigests))
        let archive = try await fixture.engine.archive(model: listed, options: fixture.options())
        #expect(fixture.derivedBlobs.isSubset(of: archive.ollamaBlobDigests))
        #expect(fixture.works(Fixture.derived, in: .v2) && fixture.works(Fixture.pulled, in: .v2))

        try fixture.removeEverything()
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.works("library/listed/latest", in: .v2) && fixture.works("library/listed/latest", in: .legacy))
        #expect(fixture.store.blobs == Set(listed.ollamaBlobDigests))
    }

    @Test("A list with a damaged manifest or another list in it can't be read")
    func unreadableList() throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        let damaged = try store.addBlob(Data("{}".utf8))
        let (list, _) = try store.pullList("library/a/latest", config: fixture.config, layers: [], others: [])
        for other in [damaged, list] {
            try store.pullList("library/b/latest", config: fixture.config, layers: [], others: [other])
            #expect(OllamaProvider.blobNames(inManifestAt: store.entry("library/b/latest", in: .v2), modelsRootPath: store.root.path) == nil)
            #expect(throws: UnreadableOllamaManifest.self) { try OllamaProvider.liveLocalBlobRefCounts(in: store.root.path) }
        }
    }

    // MARK: - Archives and restoring

    @Test("Restoring an Ollama model puts its manifests back where they were", arguments: [Fixture.pulled, Fixture.derived])
    func roundtrip(name: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let displayName = name == Fixture.pulled ? "all-minilm:latest" : "derived:latest"
        let model = try await fixture.model(displayName)
        let legacy = try? Data(contentsOf: fixture.store.entry(name, in: .legacy))
        let archive = try await fixture.engine.archive(model: model, options: fixture.options())
        #expect(archive.modelKey == model.id)
        #expect(try await fixture.engine.verifyArchive(manifest: archive).isHealthy)

        try fixture.removeEverything()
        let path = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(path.hasSuffix("/.ollama/models/" + model.relativePath))
        #expect(fixture.works(name, in: .v2))
        let link = fixture.store.entry(name, in: .v2)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == model.symlinks.first?.target)
        #expect((try? Data(contentsOf: fixture.store.entry(name, in: .legacy))) == legacy)
        let restored = try await fixture.model(displayName)
        #expect(restored.id == model.id)
        #expect(restored.files.map(\.relativePath) == model.files.map(\.relativePath))
        #expect(!restored.hasIncompleteFiles)
        #expect(await fixture.scan().models.count == 1)
    }

    @Test("Verifying an archive reads a manifest that is in blobs/, and names a file that the archive lacks")
    func verifyingArchiveOfIncompleteV2Model() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.store.blob(fixture.otherParams))
        let derived = try await fixture.model("derived:latest")
        try #require(derived.hasIncompleteFiles)
        let archive = try await fixture.engine.archive(model: derived, options: fixture.options(keepLocalCopy: true))
        let report = try await fixture.engine.verifyArchive(manifest: archive)
        #expect(report.isIntact)
        #expect(report.mismatches == ["Not in archive: blobs/\(fixture.otherParams), which \(derived.relativePath) needs"])
    }

    @Test("An archived link to a manifest that the archive lacks isn't healthy")
    func verifyingArchiveWithoutLinkedManifest() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.store.blob(fixture.pulledManifest))
        let pulled = try await fixture.model("all-minilm:latest")
        let archive = try await fixture.engine.archive(model: pulled, options: fixture.options(keepLocalCopy: true))
        let report = try await fixture.engine.verifyArchive(manifest: archive)
        #expect(report.isIntact)
        // Both manifests need it, and it's named once.
        #expect(report.mismatches == ["Not in archive: blobs/\(fixture.pulledManifest), which \(pulled.relativePath) needs"])
    }

    @Test("A manifest in a list that wasn't downloaded isn't missing from the archive, even if another archive has it")
    func verifyingArchiveOfList() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        _ = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        try #require(FileManager.default.fileExists(atPath: fixture.vault.ollamaBlobURL(for: fixture.derivedManifest).path))
        let (_, child) = try fixture.store.pullList(
            "library/listed/latest", config: fixture.config, layers: [fixture.weights, fixture.params], others: [fixture.derivedManifest]
        )
        let listed = try await fixture.model("listed:latest")
        try #require(!listed.hasIncompleteFiles)
        let archive = try await fixture.engine.archive(model: listed, options: fixture.options(keepLocalCopy: true))
        #expect(try await fixture.engine.verifyArchive(manifest: archive).mismatches.isEmpty)

        // The files that a downloaded one names are needed.
        try FileManager.default.removeItem(at: fixture.store.entry("library/listed/latest", in: .legacy))
        try FileManager.default.removeItem(at: fixture.store.blob(fixture.params))
        let incomplete = try await fixture.model("listed:latest")
        try #require(incomplete.ollamaBlobDigests.contains(child))
        let second = try await fixture.engine.archive(model: incomplete, options: fixture.options(keepLocalCopy: true))
        #expect(try await fixture.engine.verifyArchive(manifest: second).mismatches == [
            "Not in archive: blobs/\(fixture.params), which \(incomplete.relativePath) needs",
        ])
    }

    @Test("If the downloaded manifest of a list is damaged in the archive, the others aren't called missing", arguments: [false, true])
    func verifyingArchiveOfListWithDamagedManifest(isDeleted: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let notDownloaded = "sha256-" + String(repeating: "1", count: 64)
        let (_, child) = try fixture.store.pullList(
            "library/listed/latest", config: fixture.config, layers: [fixture.weights], others: [notDownloaded]
        )
        try FileManager.default.removeItem(at: fixture.store.entry("library/listed/latest", in: .legacy))
        let archive = try await fixture.engine.archive(
            model: fixture.model("listed:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let archivedChild = fixture.vault.ollamaBlobURL(for: child)
        if isDeleted {
            try FileManager.default.removeItem(at: archivedChild)
        } else {
            try Data("{}".utf8).write(to: archivedChild)
        }

        let report = try await fixture.engine.verifyArchive(manifest: archive)
        #expect(!report.isIntact)
        #expect(report.mismatches.count == 1)
        #expect(report.mismatches.first?.hasPrefix("\(isDeleted ? "Missing file:" : "Size mismatch on") blobs/\(child)") == true)
    }

    /// `archive` as an older app version would have saved it: without the link, which it didn't know about.
    private func changed(
        _ archive: ArchiveManifest, originalRoot: String? = nil, originalRelativePath: String? = nil,
        files: [ModelFileRecord]? = nil, symlinks: [SymlinkRecord]? = nil
    ) -> ArchiveManifest {
        ArchiveManifest(
            archiveId: archive.archiveId, providerId: archive.providerId,
            displayName: archive.displayName, metadata: archive.metadata, originalRoot: originalRoot ?? archive.originalRoot,
            originalRelativePath: originalRelativePath ?? archive.originalRelativePath, archiveFolderRelativePath: archive.archiveFolderRelativePath,
            archivedAt: archive.archivedAt, totalBytes: archive.totalBytes, files: files ?? archive.files,
            symlinks: symlinks ?? archive.symlinks,
            ollamaBlobDigests: archive.ollamaBlobDigests, isSingleFile: archive.isSingleFile
        )
    }

    @Test("An archive without any Ollama manifest isn't healthy and can't be used to free the local copy (MM-70)", arguments: [
        "all-minilm:latest", "derived:latest",
    ])
    func archiveWithoutManifest(displayName: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.model(displayName)
        let complete = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        // The linked manifest is still in `blobs/`, but nothing leads to it.
        let archive = changed(complete, files: complete.files.filter { $0.relativePath.hasPrefix("blobs/") }, symlinks: [])
        try fixture.vault.writeManifestAtomically(archive)

        let report = try await fixture.engine.verifyArchive(manifest: archive)
        #expect(!report.isIntact)
        #expect(report.mismatches == ["Not in archive: \(model.relativePath), without which Ollama can't find the model"])
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive)
        }
        #expect(try await fixture.model(displayName).files.map(\.relativePath) == model.files.map(\.relativePath))
    }

    @Test("With an archive that has no checksums, an Ollama model is freed only if its manifest is the same as the archived one (MM-96)")
    func freeWithoutChecksums() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let saved = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let archive = changed(saved, files: saved.files.map { ModelFileRecord(relativePath: $0.relativePath, sizeBytes: $0.sizeBytes) })

        // Names the same blobs and has the same size.
        let url = fixture.store.entry(Fixture.pulled, in: .legacy)
        let manifest = try Data(contentsOf: url)
        let text = String(decoding: manifest, as: UTF8.self)
        let edited = Data(text.replacingOccurrences(of: "schemaVersion", with: "schemaversion").utf8)
        try #require(edited.count == manifest.count && edited != manifest)
        try edited.write(to: url)
        let model = try await fixture.model("all-minilm:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect((try? Data(contentsOf: url)) == edited)

        try manifest.write(to: url)
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: fixture.model("all-minilm:latest"), manifest: archive)
        #expect(!fixture.hasEntry(Fixture.pulled, in: .legacy) && !fixture.hasEntry(Fixture.pulled, in: .v2))
    }

    @Test("An archive from an older version still matches the model, and restores it")
    func archiveFromOlderVersion() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let pulled = try await fixture.model("all-minilm:latest")
        let current = try await fixture.engine.archive(model: pulled, options: fixture.options(keepLocalCopy: true))
        let archive = changed(current, symlinks: [])
        try fixture.vault.writeManifestAtomically(archive)

        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: pulled, manifest: archive)
        #expect(!fixture.hasEntry(Fixture.pulled, in: .legacy) && !fixture.hasEntry(Fixture.pulled, in: .v2))
        #expect(fixture.store.blobs == fixture.derivedBlobs)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.works(Fixture.pulled, in: .legacy))
        #expect(try await fixture.model("all-minilm:latest").id == pulled.id)

        // The older version also left the link behind. It works again after restoring, so it stays.
        try FileManager.default.removeItem(at: fixture.store.entry(Fixture.pulled, in: .legacy))
        try FileManager.default.removeItem(at: fixture.store.blob(fixture.pulledManifest))
        try fixture.store.link(Fixture.pulled, to: fixture.pulledManifest)
        let report = await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options())
        #expect(!report.warnings.contains { $0.title.hasPrefix("Local copy already exists") })
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.works(Fixture.pulled, in: .legacy) && fixture.works(Fixture.pulled, in: .v2))
    }

    @Test("An archive from an older version, which lacks the link, can't be used to free a model that has only the link left")
    func archiveFromOlderVersionWithoutFile() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let current = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let archive = changed(current, symlinks: [])
        try fixture.vault.writeManifestAtomically(archive)
        try FileManager.default.removeItem(at: fixture.store.entry(Fixture.pulled, in: .legacy))
        let model = try await fixture.model("all-minilm:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(fixture.works(Fixture.pulled, in: .v2))
    }

    @Test("An archive still matches its model if Ollama moved the manifest from or to manifests/ollama.com (MM-54)", arguments: [
        ("manifests/ollama.com", "manifests-v2/ollama.com"), ("manifests-v2/ollama.com", "manifests/ollama.com"),
        ("manifests/ollama.com", "manifests/registry.ollama.ai"),
    ])
    func movedFromOrToOllamaComFolder(from: String, to: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let contents = try Data(contentsOf: fixture.store.blob(fixture.derivedManifest))
        try fixture.moveDerivedManifest(to: from, contents: contents)
        let model = try await fixture.model("derived:latest")
        let older = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        #expect(older.originalRelativePath == "\(from)/\(Fixture.derived)")
        #expect(try fixture.vault.loadAllManifests().map(\.modelKey) == [model.id])

        try fixture.moveDerivedManifest(to: to, contents: contents)
        let moved = try await fixture.model("derived:latest")
        #expect(moved.relativePath == "\(to)/\(Fixture.derived)")
        #expect(try fixture.vault.loadAllManifests().map(\.modelKey) == [moved.id])
        let report = await fixture.engine.preflightArchive(models: [moved], options: fixture.options(), checkProcesses: false)
        #expect(report.warnings.contains { $0.title.hasPrefix("Archive already exists") })
        let newer = try await fixture.engine.archive(model: moved, options: fixture.options())
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [newer.archiveId])

        _ = try await fixture.engine.restore(manifest: newer, options: fixture.options())
        #expect(try await fixture.model("derived:latest").id == moved.id)
        #expect(OllamaProvider.manifestPaths(ofModelAt: to + "/" + Fixture.derived, in: fixture.store.root.path) == [moved.relativePath])
    }

    @Test("The local copy can be freed after Ollama moved its manifest, if the archive has the same one (MM-54)", arguments: [
        ("manifests/ollama.com", "manifests-v2/ollama.com"), ("manifests/registry.ollama.ai", "manifests-v2/ollama.com"),
        ("manifests-v2/ollama.com", "manifests/ollama.com"), ("manifests/ollama.com", "manifests/registry.ollama.ai"),
    ], [false, true])
    func freeingMovedModel(folders: (from: String, to: String), isChanged: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let contents = try Data(contentsOf: fixture.store.blob(fixture.derivedManifest))
        try fixture.moveDerivedManifest(to: folders.from, contents: contents)
        let archive = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )

        // The changed one names the same files, so only its own contents tell that it isn't in the archive.
        try fixture.moveDerivedManifest(to: folders.to, contents: isChanged ? contents + Data("\n".utf8) : contents)
        let moved = try await fixture.model("derived:latest")
        #expect(moved.id == archive.modelKey)
        guard !isChanged else {
            let before = fixture.store.blobs
            await expectLocalContentChanged {
                _ = try await fixture.engine.freeLocalSpaceIfArchived(model: moved, manifest: archive)
            }
            #expect(try await fixture.model("derived:latest").files.map(\.relativePath) == moved.files.map(\.relativePath))
            #expect(fixture.store.blobs == before)
            return
        }

        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: moved, manifest: archive)
        #expect(await fixture.names().isEmpty)
        #expect(fixture.store.blobs.isDisjoint(with: fixture.derivedBlobs))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "delete_local" })
        #expect(!audit.detail.contains("stayed on the Mac"))

        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        let restored = try await fixture.model("derived:latest")
        #expect(restored.id == moved.id && !restored.hasIncompleteFiles)
        #expect(restored.relativePath == "\(folders.from)/\(Fixture.derived)")
    }

    @Test("The local copy can be freed after Ollama deleted one of its two manifests", arguments: [
        OllamaStore.Folder.legacy, .v2,
    ])
    fileprivate func freeingModelWithOneManifestLeft(deleted: OllamaStore.Folder) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )
        try FileManager.default.removeItem(at: fixture.store.entry(Fixture.pulled, in: deleted))
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: fixture.model("all-minilm:latest"), manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
        #expect(fixture.store.blobs == fixture.derivedBlobs)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.works(Fixture.pulled, in: .legacy) && fixture.works(Fixture.pulled, in: .v2))
    }

    enum PulledKind: CaseIterable { case plain, list }

    @Test("The local copy can be freed after Ollama moved a pulled model's manifest to where the link was (MM-77)", arguments: PulledKind.allCases)
    func freeingMigratedModel(kind: PulledKind) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        if kind != .plain {
            let notDownloaded = "sha256-" + String(repeating: "0", count: 64)
            try store.pullList(
                Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params],
                others: [notDownloaded]
            )
        }
        let model = try await fixture.model("all-minilm:latest")
        let archive = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))

        let manifest = try store.migrate(Fixture.pulled)
        let migrated = try await fixture.model("all-minilm:latest")
        #expect(migrated.id == model.id && migrated.ollamaBlobDigests.contains(manifest))
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: migrated, manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
        #expect(fixture.works(Fixture.derived, in: .v2))
        #expect(store.blobs.subtracting(fixture.derivedBlobs).isDisjoint(with: migrated.ollamaBlobDigests))
        let audit = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "delete_local" })
        #expect(!audit.detail.contains("stayed on the Mac"))

        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.works(Fixture.pulled, in: .legacy) && fixture.works(Fixture.pulled, in: .v2))
        #expect(try await Set(fixture.model("all-minilm:latest").ollamaBlobDigests) == Set(model.ollamaBlobDigests))
    }

    @Test("The local copy can be freed after the move if the list in the archive has the digests in capitals (MM-77)")
    func freeingMigratedModelWithListInCapitals() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        let layers = [fixture.weights, fixture.params]
        try store.pullList(Fixture.pulled, config: fixture.config, layers: layers, others: [])
        let saved = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )

        // The app doesn't archive such a list itself, so put one into the archive.
        let other = "library/other/latest"
        let (list, _) = try store.pullList(other, config: fixture.config, layers: layers, others: [], inCapitals: true)
        for folder in [OllamaStore.Folder.legacy, .v2] { try FileManager.default.removeItem(at: store.entry(other, in: folder)) }
        try FileManager.default.moveItem(at: store.blob(list), to: fixture.vault.ollamaBlobURL(for: list))
        let size = PathHelpers.fileAttributes(at: fixture.vault.ollamaBlobURL(for: list)).size
        let archive = changed(
            saved,
            files: saved.files + [ModelFileRecord(
                relativePath: "blobs/\(list)", sizeBytes: size, sha256: String(list.dropFirst("sha256-".count))
            )],
            symlinks: saved.symlinks.map { SymlinkRecord(linkPath: $0.linkPath, target: "../../../../blobs/\(list)") }
        )
        try fixture.vault.writeManifestAtomically(archive)

        try store.migrate(Fixture.pulled)
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: fixture.model("all-minilm:latest"), manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
    }

    enum Difference: CaseIterable { case params, config, missingLayer, layerOrder, accentInTensorName, runner, otherDownloadedVariant }

    @Test("The local copy isn't removed if its moved manifest is of another version than the one that Ollama would use after restoring (MM-77)", arguments: Difference.allCases)
    func freeingMigratedModelOfOtherVersion(difference: Difference) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        // The link stays at the version that `pull` made. The file in `manifests` gets another one that still names the linked
        // manifest, as if an older Ollama version had changed the model.
        let config = difference == .config ? fixture.otherConfig : fixture.config
        let layers = switch difference {
        case .params: [fixture.weights, fixture.otherParams]
        case .missingLayer: [fixture.weights]
        case .layerOrder: [fixture.params, fixture.weights]
        default: [fixture.weights, fixture.params]
        }
        if difference == .otherDownloadedVariant {
            // Ollama prefers the other one in the list, which has other parameters.
            try store.pullList(Fixture.pulled, config: config, layers: layers, others: [fixture.derivedManifest])
        } else {
            let linked = try store.create(
                Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params],
                tensor: difference == .accentInTensorName ? "caf\u{E9}" : nil, runner: difference == .runner ? "mlx" : nil
            )
            try store.writeLegacy(
                Fixture.pulled, config: config, layers: layers, manifest: linked,
                tensor: difference == .accentInTensorName ? "cafe\u{301}" : nil, runner: difference == .runner ? "ggml" : nil
            )
        }
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )

        try store.migrate(Fixture.pulled)
        let migrated = try await fixture.model("all-minilm:latest")
        let before = store.blobs
        await #expect {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: migrated, manifest: archive)
        } throws: { error in
            guard case TransferError.localContentChanged(_, let detail) = error else { return false }
            let path = "manifests-v2/ollama.com/\(Fixture.pulled)"
            return detail == "\(path) is another version of the model than \(path) in the archive"
        }
        #expect(fixture.works(Fixture.pulled, in: .v2))
        #expect(store.blobs == before)
    }

    enum OtherPlace: CaseIterable { case fromOtherRegistryName, toOtherRegistryName, toManifests }

    @Test("The versions are also compared if the link isn't where the archive has it (MM-77)", arguments: OtherPlace.allCases, [false, true])
    func freeingModelWithLinkElsewhere(place: OtherPlace, isSameVersion: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (fm, store) = (FileManager.default, fixture.store)
        let usual = store.entry(Fixture.pulled, in: .v2)
        // Ollama takes this for the same registry.
        let other = store.root.appendingPathComponent("manifests-v2/registry.ollama.ai/\(Fixture.pulled)")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try store.writeLegacy(
            Fixture.pulled, config: fixture.config, layers: [fixture.weights, isSameVersion ? fixture.params : fixture.otherParams],
            manifest: fixture.pulledManifest
        )
        if place == .fromOtherRegistryName { try fm.moveItem(at: usual, to: other) }
        let model = try await fixture.model("all-minilm:latest")
        let archive = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))

        switch place {
        case .fromOtherRegistryName:
            try store.migrate(Fixture.pulled)
            try fm.removeItem(at: other)
        case .toOtherRegistryName:
            try store.migrate(Fixture.pulled)
            try fm.moveItem(at: usual, to: other)
        case .toManifests:
            try fm.removeItem(at: usual)
        }
        let moved = try await fixture.model("all-minilm:latest")
        #expect(moved.id == model.id)
        let before = store.blobs
        guard isSameVersion else {
            await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: moved, manifest: archive) }
            #expect(try await fixture.model("all-minilm:latest").ollamaBlobDigests == moved.ollamaBlobDigests)
            #expect(store.blobs == before)
            return
        }
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: moved, manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(try await Set(fixture.model("all-minilm:latest").ollamaBlobDigests) == Set(model.ollamaBlobDigests))
    }

    enum Deleted: CaseIterable { case nothing, weights, everything }

    @Test("A variant that the model doesn't use can be missing on the Mac, if Ollama still prefers the other one after restoring (MM-77)", arguments: [
        (isMigrated: false, isPreferred: false), (false, true), (true, false), (true, true),
    ], Deleted.allCases)
    func freeingModelWithUnusedVariant(model state: (isMigrated: Bool, isPreferred: Bool), deleted: Deleted) async throws {
        let (isMigrated, isPreferred) = state
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (fm, store) = (FileManager.default, fixture.store)
        let otherWeights = try store.addBlob(Data("weights for another engine".utf8))
        let temporary = "library/temporary/latest"
        let other = try store.create(temporary, config: fixture.config, layers: [otherWeights, fixture.params])
        try fm.removeItem(at: store.entry(temporary, in: .v2))
        try store.pullList(
            Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params], others: [other],
            runners: isPreferred ? ("llamacpp", "ggml") : ("ggml", "llamacpp")
        )
        let model = try await fixture.model("all-minilm:latest")
        #expect(Set(model.ollamaBlobDigests).isSuperset(of: [other, otherWeights]))
        let archive = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))

        if isMigrated { try store.migrate(Fixture.pulled) }
        for blob in deleted == .nothing ? [] : deleted == .weights ? [otherWeights] : [other, otherWeights] {
            try fm.removeItem(at: store.blob(blob))
        }
        let changed = try await fixture.model("all-minilm:latest")
        // Without the migration, the list still leads to the other variant. It's incomplete without its weights.
        let canBeFreed = isMigrated ? isPreferred : deleted == .nothing || (deleted == .everything && isPreferred)
        let before = store.blobs
        guard canBeFreed else {
            await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: changed, manifest: archive) }
            #expect(fixture.hasEntry(Fixture.pulled, in: .v2))
            #expect(store.blobs == before)
            return
        }
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: changed, manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
        #expect(store.blobs.subtracting(fixture.derivedBlobs).isDisjoint(with: changed.ollamaBlobDigests))
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(try await Set(fixture.model("all-minilm:latest").ollamaBlobDigests) == Set(model.ollamaBlobDigests))
    }

    @Test("A model isn't removed if the variant that Ollama prefers in its list is gone, even if another link also led to it (MM-77)")
    func preferredVariantWasAlsoLinked() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (fm, store) = (FileManager.default, fixture.store)
        let layers = [fixture.weights, fixture.params]
        // The same files for another engine, so only the manifest itself goes missing.
        let preferred = try store.create("library/temporary/latest", config: fixture.config, layers: layers, runner: "llamacpp")
        try fm.removeItem(at: store.entry("library/temporary/latest", in: .v2))
        try store.pullList(Fixture.pulled, config: fixture.config, layers: layers, others: [preferred])
        let otherLink = try store.linkUnderOtherRegistryName(Fixture.pulled, to: preferred)
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )

        try fm.removeItem(at: otherLink)
        try fm.removeItem(at: store.blob(preferred))
        let changed = try await fixture.model("all-minilm:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: changed, manifest: archive) }
        #expect(fixture.works(Fixture.pulled, in: .v2) && fixture.works(Fixture.pulled, in: .legacy))
    }

    @Test("A missing manifest that isn't in the list doesn't matter for which one of the list Ollama prefers (MM-77)")
    func missingManifestIsNotInList() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (fm, store) = (FileManager.default, fixture.store)
        let unrelated = try store.create("library/temporary/latest", config: fixture.config, layers: [fixture.weights])
        try fm.removeItem(at: store.entry("library/temporary/latest", in: .v2))
        // The app can't tell which engine Ollama prefers of these.
        try store.pullList(
            Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params], others: [fixture.derivedManifest],
            runners: ("new", "newer")
        )
        let otherLink = try store.linkUnderOtherRegistryName(Fixture.pulled, to: unrelated)
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )

        try fm.removeItem(at: otherLink)
        try fm.removeItem(at: store.blob(unrelated))
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: fixture.model("all-minilm:latest"), manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
    }

    @Test("The local copy can be freed if the archive lacks the checksum of a linked manifest")
    func archiveWithoutChecksum() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.model("derived:latest")
        let saved = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        let archive = changed(saved, files: saved.files.map { file in
            file.relativePath == "blobs/\(fixture.derivedManifest)"
                ? ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes) : file
        })
        try fixture.vault.writeManifestAtomically(archive)
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive)
        #expect(await fixture.names() == ["all-minilm:latest"])
    }

    @Test("Ollama prefers manifests-v2, and there the registry's new name (MM-77)")
    func preferredManifest() {
        let inOrder = [
            "manifests-v2/ollama.com/library/a/b", "manifests-v2/registry.ollama.ai/library/a/b",
            "manifests/registry.ollama.ai/library/a/b", "manifests/ollama.com/library/a/b",
        ]
        #expect(inOrder.reversed().sorted { OllamaModelName.isPreferred($0, to: $1) } == inOrder)
    }

    @Test("An archive can't be used to free a copy of its model with another name")
    func freeingModelWithOtherName() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )
        // `ollama cp`, in a version that writes only to `manifests`.
        let copy = fixture.store.entry("library/copied/latest", in: .legacy)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.store.blob(fixture.derivedManifest), to: copy)
        let model = try await fixture.model("copied:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(await fixture.names() == ["all-minilm:latest", "copied:latest", "derived:latest"])
    }

    @Test("An archive with an edited path can't be used to free a model that restoring it wouldn't bring back")
    func freeingModelWithEditedArchivePath() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let folder = OllamaStore.Folder.legacy.rawValue
        try fixture.moveDerivedManifest(to: folder, contents: Data(contentsOf: fixture.store.blob(fixture.derivedManifest)))
        let saved = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let renamed = "library/renamed/latest"
        try fm.createDirectory(at: fixture.store.entry(renamed, in: .legacy).deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: fixture.store.entry(Fixture.derived, in: .legacy), to: fixture.store.entry(renamed, in: .legacy))

        // Its ID is now that of the renamed model, but it still has the manifest under the old name.
        let archive = changed(saved, originalRelativePath: "\(folder)/\(renamed)")
        try fixture.vault.writeManifestAtomically(archive)
        let model = try await fixture.model("renamed:latest")
        try #require(archive.modelKey == model.id)
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(await fixture.names() == ["renamed:latest"])
    }

    @Test("A linked manifest isn't deleted if the archive has only the link to it, even if it has the same manifest elsewhere")
    func freeingModelWithLinkedManifestThatArchiveLacks() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let contents = try Data(contentsOf: fixture.store.blob(fixture.derivedManifest))
        try fixture.moveDerivedManifest(to: OllamaStore.Folder.legacy.rawValue, contents: contents)
        try fixture.store.link(Fixture.derived, to: fixture.derivedManifest)
        let archive = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )
        try #require(archive.symlinks.count == 1 && !archive.archivedOllamaBlobNames.contains(fixture.derivedManifest))

        try fixture.store.addBlob(contents)
        let model = try await fixture.model("derived:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(fixture.works(Fixture.derived, in: .legacy) && fixture.works(Fixture.derived, in: .v2))
    }

    @Test("Freeing a model doesn't wait for a named pipe that replaced its moved manifest", .timeLimit(.minutes(1)))
    func movedManifestIsNamedPipe() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let contents = try Data(contentsOf: fixture.store.blob(fixture.derivedManifest))
        try fixture.moveDerivedManifest(to: OllamaStore.Folder.legacy.rawValue, contents: contents)
        let moved = try await fixture.model("derived:latest")
        let manifest = fixture.store.entry(Fixture.derived, in: .legacy)
        try FileManager.default.removeItem(at: manifest)
        try #require(mkfifo(manifest.path, 0o600) == 0)
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: moved, manifest: archive) }
        #expect(fixture.hasEntry(Fixture.derived, in: .legacy))
    }

    @Test("Archiving a model keeps an archive whose manifest is in a folder with the same name in capitals", arguments: [
        "MANIFESTS/registry.ollama.ai", "MANIFESTS/ollama.com", "MANIFESTS-V2/ollama.com",
    ])
    func archiveOfFolderInCapitals(folder: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.model("derived:latest")
        let saved = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        // On a case-sensitive volume, this is another folder. The app never saves such a path itself.
        let edited = changed(saved, originalRelativePath: "\(folder)/\(Fixture.derived)")
        try fixture.vault.writeManifestAtomically(edited)
        #expect(edited.modelKey != model.id)

        let archive = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        #expect(try Set(fixture.vault.loadAllManifests().map(\.archiveId)) == [edited.archiveId, archive.archiveId])
    }

    @Test("Restoring an Ollama model replaces a local copy whose manifest is in the other folder", arguments: [false, true])
    func restoreReplacesOtherFolder(archiveHasOnlyLegacy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        var archive: ArchiveManifest
        if archiveHasOnlyLegacy {
            let pulled = try await fixture.model("all-minilm:latest")
            archive = changed(try await fixture.engine.archive(model: pulled, options: fixture.options()), symlinks: [])
            // `ollama create` with the same name.
            try store.create(Fixture.pulled, config: fixture.otherConfig, layers: [fixture.weights])
        } else {
            archive = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
            // An older Ollama version pulled a model with that name.
            try store.pull(Fixture.derived, config: fixture.config, layers: [fixture.weights])
            try FileManager.default.removeItem(at: store.entry(Fixture.derived, in: .v2))
        }
        let name = archiveHasOnlyLegacy ? Fixture.pulled : Fixture.derived
        let (archived, replaced): (OllamaStore.Folder, OllamaStore.Folder) = archiveHasOnlyLegacy ? (.legacy, .v2) : (.v2, .legacy)

        let report = await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options())
        let warning = try #require(report.warnings.first { $0.title.hasPrefix("Local copy already exists") })
        #expect(warning.detail.contains(replaced.rawValue))
        #expect(report.dryRunOperations.compactMap(\.destination).allSatisfy { $0.hasSuffix("/\(archived.rawValue)/\(name)") })
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(!fixture.hasEntry(name, in: replaced))
        #expect(fixture.works(name, in: archived))
        let restored = try await fixture.model(archive.displayName)
        #expect(restored.id == archive.modelKey)
        #expect(restored.ollamaBlobDigests == archive.ollamaBlobDigests)
    }

    @Test("Restoring doesn't write through a link that is where a manifest goes")
    func restoreReplacesLink() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(
            model: fixture.model("derived:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let link = fixture.store.entry(Fixture.derived, in: .v2)
        try fixture.store.link(Fixture.derived, to: fixture.pulledManifest)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path).hasSuffix(fixture.derivedManifest))
        #expect(fixture.works(Fixture.derived, in: .v2) && fixture.works(Fixture.pulled, in: .v2))
        #expect(try SyntheticSandbox.sha256Hex(Data(contentsOf: fixture.store.blob(fixture.pulledManifest)))
            == fixture.pulledManifest.dropFirst("sha256-".count))
    }

    @Test("An Ollama model with a file in manifests and a link in manifests-v2 is restored if one of them is on another disk (MM-85)",
          arguments: ["manifests", "manifests-v2/ollama.com/library/all-minilm"])
    func restoreManifestToOtherDisk(linkedFolder: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )
        let (folder, target) = (fixture.store.root.appendingPathComponent(linkedFolder), volume.url.appendingPathComponent("linked"))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: target)

        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fixture.hasEntry(Fixture.pulled, in: .legacy) && fixture.hasEntry(Fixture.pulled, in: .v2))
        #expect(fixture.works(Fixture.pulled, in: .legacy))
    }

    @Test("An Ollama model isn't archived or removed if its manifest in manifests-v2 changed after the scan")
    func changedAfterScan() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let derived = try await fixture.model("derived:latest")
        let archive = try await fixture.engine.archive(model: derived, options: fixture.options(keepLocalCopy: true))
        let newParams = try fixture.store.addBlob(Data("new params".utf8))
        try fixture.store.create(Fixture.derived, config: fixture.otherConfig, layers: [fixture.weights, newParams])

        await expectLocalContentChanged { _ = try await fixture.engine.archive(model: derived, options: fixture.options()) }
        await expectLocalContentChanged {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: derived, manifest: archive)
        }
        // The new version has a file that the archive lacks.
        let updated = try await fixture.model("derived:latest")
        await expectLocalContentChanged {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: updated, manifest: archive)
        }
        #expect(fixture.works(Fixture.derived, in: .v2))
    }

    @Test("A manifest that isn't in the archive isn't deleted")
    func manifestNotInArchive() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        try FileManager.default.removeItem(at: store.entry(Fixture.pulled, in: .legacy))
        let archive = try await fixture.engine.archive(
            model: fixture.model("all-minilm:latest"), options: fixture.options(keepLocalCopy: true)
        )
        try store.pull(Fixture.pulled, config: fixture.config, layers: [fixture.weights, fixture.params])
        let pulled = try await fixture.model("all-minilm:latest")
        #expect(pulled.id == archive.modelKey)
        await expectLocalContentChanged {
            _ = try await fixture.engine.freeLocalSpaceIfArchived(model: pulled, manifest: archive)
        }
        #expect(fixture.works(Fixture.pulled, in: .legacy) && fixture.works(Fixture.pulled, in: .v2))
    }

    @Test("A model isn't archived or removed if one of its manifests is damaged, or is new since the scan", arguments: [false, true])
    func manifestThatScanDidNotRecord(isDamaged: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let store = fixture.store
        let link = store.entry(Fixture.pulled, in: .v2)
        if !isDamaged { try FileManager.default.removeItem(at: link) }
        let before = try await fixture.model("all-minilm:latest")
        let archive = try await fixture.engine.archive(model: before, options: fixture.options(keepLocalCopy: true))
        if isDamaged {
            try Data(#"{"config":"#.utf8).write(to: store.blob(fixture.pulledManifest))
        } else {
            try store.link(Fixture.pulled, to: fixture.pulledManifest)
        }
        // Another scan still lists the damaged one, because its other manifest can be read.
        let model = isDamaged ? try await fixture.model("all-minilm:latest") : before

        await expectLocalContentChanged {
            _ = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true))
        }
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [archive.archiveId])
        #expect(fixture.hasEntry(Fixture.pulled, in: .legacy) && fixture.hasEntry(Fixture.pulled, in: .v2))
    }

    // MARK: - Unusual folders

    @Test("Models in a linked folder are listed, and can be archived and restored")
    func linkedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let link = fixture.store.root.appendingPathComponent(OllamaStore.Folder.v2.rawValue)
        // Relative links to `blobs/` don't work from here.
        let folder = fixture.sandbox.homeURL.appendingPathComponent("elsewhere")
        try fm.moveItem(at: link, to: folder)
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        for (name, manifest) in [(Fixture.pulled, fixture.pulledManifest), (Fixture.derived, fixture.derivedManifest)] {
            try fm.removeItem(at: folder.appendingPathComponent(name))
            try fm.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: fixture.store.blob(manifest))
        }
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest"])

        for name in ["all-minilm:latest", "derived:latest"] {
            let archive = try await fixture.engine.archive(model: fixture.model(name), options: fixture.options())
            #expect(await !fixture.names().contains(name))
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
            #expect(await fixture.names().contains(name))
        }
        #expect(PathHelpers.isSymlink(at: link))
        #expect(fixture.works(Fixture.pulled, in: .v2) && fixture.works(Fixture.derived, in: .v2))
    }

    @Test("An archive has no path of this Mac in a link, so the model works in another home folder")
    func absoluteLink() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let link = fixture.store.entry(Fixture.derived, in: .v2)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: fixture.store.blob(fixture.derivedManifest))
        let archive = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        #expect(archive.symlinks.map(\.target) == ["../../../../blobs/\(fixture.derivedManifest)"])

        let otherHome = fixture.sandbox.baseURL.appendingPathComponent("other-home")
        try fm.createDirectory(at: otherHome, withIntermediateDirectories: true)
        var options = fixture.options()
        options.restoreHomeDirectory = otherHome.path
        // The sandbox isn't in this Mac's home folder, so the archive has its full path.
        _ = try await fixture.engine.restore(manifest: changed(archive, originalRoot: "~/.ollama/models"), options: options)
        let restored = OllamaStore(root: otherHome.appendingPathComponent(".ollama/models"))
        #expect(fm.contents(atPath: restored.entry(Fixture.derived, in: .v2).path) != nil)
    }

    @Test("Restoring doesn't delete a folder that is where a manifest goes or could be", arguments: [
        OllamaStore.Folder.legacy, .v2,
    ])
    fileprivate func folderInPlaceOfManifest(folder: OllamaStore.Folder) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        let notes = fixture.store.entry(Fixture.derived, in: folder).appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: notes)

        let report = await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options())
        #expect(!report.warnings.contains { $0.title.hasPrefix("Local copy already exists") })
        if folder == .v2 {
            await #expect(throws: (any Error).self) {
                _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
            }
        } else {
            _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
            #expect(fixture.works(Fixture.derived, in: .v2))
        }
        #expect(FileManager.default.fileExists(atPath: notes.path))
    }

    @Test("Restoring keeps the manifest that it restored if the registry's name is in capitals")
    func registryInCapitals() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let folder = fixture.store.root.appendingPathComponent("manifests")
        try fm.moveItem(at: folder.appendingPathComponent("registry.ollama.ai"), to: folder.appendingPathComponent("OLLAMA.COM"))
        try fm.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let archive = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(fm.fileExists(atPath: folder.appendingPathComponent("OLLAMA.COM/\(Fixture.pulled)").path))
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest"])
    }

    // MARK: - Unusual links

    @Test("A model whose first manifest is gone can still be removed")
    func danglingLegacyLink() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let legacy = fixture.store.entry(Fixture.pulled, in: .legacy)
        try FileManager.default.removeItem(at: legacy)
        let gone = "sha256-" + String(repeating: "0", count: 64)
        try FileManager.default.createSymbolicLink(atPath: legacy.path, withDestinationPath: "../../../../blobs/\(gone)")
        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        #expect(!PathHelpers.isSymlink(at: legacy) && !fixture.hasEntry(Fixture.pulled, in: .v2))
        #expect(fixture.store.blobs == fixture.derivedBlobs)
    }

    @Test("A link that leads to a manifest through another link, or names it in capitals, keeps it", arguments: [false, true])
    func indirectLink(inCapitals: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let other = "library/other/latest"
        if inCapitals {
            let digest = fixture.pulledManifest.dropFirst("sha256-".count).uppercased()
            try fixture.store.link(other, to: "sha256-\(digest)")
            guard fm.fileExists(atPath: fixture.store.entry(other, in: .v2).path) else { return } // The volume is case-sensitive.
        } else {
            let middle = fixture.store.root.appendingPathComponent("current-manifest")
            try fm.createSymbolicLink(atPath: middle.path, withDestinationPath: "blobs/\(fixture.pulledManifest)")
            try fixture.store.link(other, to: "../current-manifest")
        }
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest", "other:latest"])
        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        #expect(fixture.store.blobs == fixture.derivedBlobs.union(fixture.pulledBlobs))
        #expect(fm.contents(atPath: fixture.store.entry(other, in: .v2).path) != nil)
    }

    @Test("A model isn't removed if its link leads to another manifest than in the archive", arguments: [false, true])
    func linkToOtherArchivedManifest(wasInOtherPlace: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let name = "library/listed/latest"
        let (list, child) = try fixture.store.pullList(name, config: fixture.config, layers: [fixture.weights], others: [])
        let otherPlace = try fixture.store.linkUnderOtherRegistryName(name, to: list)
        try FileManager.default.removeItem(at: wasInOtherPlace ? fixture.store.entry(name, in: .v2) : otherPlace)
        let archive = try await fixture.engine.archive(
            model: fixture.model("listed:latest"), options: fixture.options(keepLocalCopy: true)
        )
        if wasInOtherPlace { try FileManager.default.removeItem(at: otherPlace) }
        try fixture.store.link(name, to: child)
        let model = try await fixture.model("listed:latest")
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(fixture.hasEntry(name, in: .v2))
    }

    @Test("An empty list can't be read")
    func emptyList() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let list = try fixture.store.addBlob(Data(#"{"mediaType":"\#(OllamaStore.listType)","manifests":[]}"#.utf8))
        try fixture.store.link("library/empty/latest", to: list)
        #expect(await fixture.names() == ["all-minilm:latest", "derived:latest"])
        #expect(throws: UnreadableOllamaManifest.self) {
            try OllamaProvider.liveLocalBlobRefCounts(in: fixture.store.root.path)
        }
    }

    @Test("Restoring replaces a manifest whose folder spells the registry's port in another way")
    func portInLowerCase() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let root = fixture.store.root
        let legacy = root.appendingPathComponent("manifests/localhost:5000")
        try fm.moveItem(at: root.appendingPathComponent(OllamaStore.Folder.legacy.rawValue), to: legacy)
        let archive = try await fixture.engine.archive(
            model: fixture.model("localhost:5000/library/all-minilm:latest"), options: fixture.options()
        )
        let v2 = root.appendingPathComponent("manifests-v2/localhost%3a5000")
        try fm.moveItem(at: root.appendingPathComponent(OllamaStore.Folder.v2.rawValue), to: v2)
        try fm.removeItem(at: v2.appendingPathComponent("library/all-minilm"))
        try fm.moveItem(at: v2.appendingPathComponent("library/derived"), to: v2.appendingPathComponent("library/all-minilm"))

        let report = await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options())
        #expect(report.warnings.contains { $0.title.hasPrefix("Local copy already exists") })
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(!PathHelpers.isSymlink(at: v2.appendingPathComponent(Fixture.pulled)))
        #expect(await fixture.names() == ["localhost:5000/library/all-minilm:latest"])
    }

    @Test("A new manifest is noticed in a folder that can't be listed")
    func folderThatCannotBeListed() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let pulled = try await fixture.model("all-minilm:latest")
        try fixture.store.link(Fixture.pulled, to: fixture.derivedManifest)
        let folder = fixture.store.root.appendingPathComponent(OllamaStore.Folder.v2.rawValue)
        try fm.setAttributes([.posixPermissions: 0o111], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await expectLocalContentChanged { _ = try await fixture.engine.archive(model: pulled, options: fixture.options()) }
        #expect(fixture.hasEntry(Fixture.pulled, in: .legacy) && fixture.hasEntry(Fixture.pulled, in: .v2))
    }

    // MARK: - Manifests that are easy to overlook (MM-73)

    /// `all-minilm` as scanned with its manifest only in `manifests/registry.ollama.ai`, and an archive of that.
    private func archivedLegacyModel(in fixture: Fixture) async throws -> (model: LocalModel, archive: ArchiveManifest) {
        try FileManager.default.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let model = try await fixture.model("all-minilm:latest")
        try #require(model.ollamaManifestFiles == [model.relativePath] && model.symlinks.isEmpty)
        return (model, try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: true)))
    }

    /// Expects that `model` can't be archived or removed, and that the check before archiving says so and names `path`.
    private func expectHeldBack(
        _ model: LocalModel, archivedAs archive: ArchiveManifest, becauseOf path: String, in fixture: Fixture
    ) async throws {
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options(), checkProcesses: false)
        #expect(report.hasBlockingIssues && report.archiveOrder.isEmpty)
        #expect(report.blockingWarnings.map(\.title) == ["all-minilm:latest can't be archived"])
        #expect(report.blockingWarnings.first?.detail.contains("(\(path) ") == true)
        for keepsLocalCopy in [false, true] {
            await expectLocalContentChanged {
                _ = try await fixture.engine.archive(model: model, options: fixture.options(keepLocalCopy: keepsLocalCopy))
            }
        }
        await expectLocalContentChanged { _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive) }
        #expect(fixture.works(Fixture.pulled, in: .legacy))
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [archive.archiveId])
    }

    private func setPermissions(_ permissions: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    @Test("A model isn't archived or removed if it got a manifest that is a hard link to the scanned one", arguments: [
        "manifests/ollama.com", "manifests-v2/ollama.com",
    ], [true, false])
    func newManifestIsHardLink(folder: String, canBeListed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (model, archive) = try await archivedLegacyModel(in: fixture)
        let path = "\(folder)/\(Fixture.pulled)"
        let new = fixture.store.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(atPath: model.fullPath, toPath: new.path)
        if !canBeListed { try setPermissions(0o111, of: new.deletingLastPathComponent()) }
        defer { try? setPermissions(0o755, of: new.deletingLastPathComponent()) }
        try await expectHeldBack(model, archivedAs: archive, becauseOf: path, in: fixture)

        // After another scan, both are archived and removed.
        try setPermissions(0o755, of: new.deletingLastPathComponent())
        let rescanned = try await fixture.model("all-minilm:latest")
        #expect(Set(rescanned.ollamaManifestFiles) == [model.relativePath, path])
        let complete = try await fixture.engine.archive(model: rescanned, options: fixture.options())
        #expect(Set(complete.files.map(\.relativePath)).isSuperset(of: [model.relativePath, path]))
        #expect(await fixture.names() == ["derived:latest"])
    }

    @Test("A model isn't archived or removed if it may have another manifest in a folder that can't be opened", arguments: [
        "manifests-v2", "manifests-v2/ollama.com", "manifests-v2/ollama.com/library", "manifests-v2/ollama.com/library/all-minilm",
    ])
    func newManifestIsInClosedFolder(path: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (model, archive) = try await archivedLegacyModel(in: fixture)
        try fixture.store.link(Fixture.pulled, to: fixture.pulledManifest)
        let folder = fixture.store.root.appendingPathComponent(path)
        try setPermissions(0o000, of: folder)
        defer { try? setPermissions(0o755, of: folder) }
        try await expectHeldBack(model, archivedAs: archive, becauseOf: path, in: fixture)
        // Another scan can't tell either.
        try await expectHeldBack(fixture.model("all-minilm:latest"), archivedAs: archive, becauseOf: path, in: fixture)
        // Restoring doesn't need to: Ollama can't open the folder either.
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())

        try setPermissions(0o755, of: folder)
        try await expectHeldBack(model, archivedAs: archive, becauseOf: "manifests-v2/ollama.com/\(Fixture.pulled)", in: fixture)
        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        #expect(await fixture.names() == ["derived:latest"])
    }

    enum ClosedFolderName: CaseIterable { case linkToMissingFolder, alsoLinkedAsOtherModel, inCapitals }

    @Test("A folder that can't be opened is noticed under each name that leads to it", arguments: ClosedFolderName.allCases)
    func closedFolderWithOtherName(name: ClosedFolderName) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let (model, archive) = try await archivedLegacyModel(in: fixture)
        let folder = fixture.store.entry(Fixture.pulled, in: .v2).deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        try fm.removeItem(at: folder)
        var closed = folder
        switch name {
        case .linkToMissingFolder: // Such as on a disk that isn't connected.
            try fm.createSymbolicLink(atPath: folder.path, withDestinationPath: "/nonexistent/\(UUID().uuidString)")
        case .alsoLinkedAsOtherModel:
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // Whichever order the folder is listed in, one of these comes before the folder itself.
            for link in ["aaa", "zzz"] {
                try fm.createSymbolicLink(at: parent.appendingPathComponent(link), withDestinationURL: folder)
            }
        case .inCapitals:
            closed = parent.appendingPathComponent("ALL-MINILM")
            try fm.createDirectory(at: closed, withIntermediateDirectories: true)
            guard fm.fileExists(atPath: folder.path) else { return } // The volume is case-sensitive.
        }
        if name != .linkToMissingFolder { try setPermissions(0o000, of: closed) }
        defer { if name != .linkToMissingFolder { try? setPermissions(0o755, of: closed) } }
        let path = "manifests-v2/ollama.com/library/all-minilm" + (name == .inCapitals ? "/latest" : "")
        try await expectHeldBack(model, archivedAs: archive, becauseOf: path, in: fixture)
    }

    @Test("A folder that can't be opened or listed doesn't keep a model from being archived if it can't have its manifest", arguments: [
        ("manifests-v2/ollama.com/library/derived", 0o000), ("manifests-v2/example.com", 0o000), ("manifests-v2/ollama.com", 0o111),
    ])
    func closedFolderWithoutManifest(path: String, permissions: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let (model, _) = try await archivedLegacyModel(in: fixture)
        let folder = fixture.store.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try setPermissions(permissions, of: folder)
        defer { try? setPermissions(0o755, of: folder) }
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options(), checkProcesses: false)
        #expect(!report.hasBlockingIssues && report.archiveOrder == [0])
        _ = try await fixture.engine.archive(model: model, options: fixture.options())
        #expect(!fixture.hasEntry(Fixture.pulled, in: .legacy))
    }

    @Test("A model can be archived if the other spelling of its registry's name is too long for a folder")
    func longRegistryName() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        // As long as a name can be. In the other spelling, ":" is "%3A".
        let host = Array(repeating: String(repeating: "a", count: 62), count: 4).joined(separator: ".") + ":443"
        try #require(host.utf8.count == 255)
        try FileManager.default.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let manifests = fixture.store.root.appendingPathComponent("manifests")
        try FileManager.default.moveItem(
            at: manifests.appendingPathComponent("registry.ollama.ai"), to: manifests.appendingPathComponent(host)
        )
        let model = try await fixture.model("\(host)/library/all-minilm:latest")
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options(), checkProcesses: false)
        #expect(!report.hasBlockingIssues && report.archiveOrder == [0])
        _ = try await fixture.engine.archive(model: model, options: fixture.options())
        #expect(await fixture.names() == ["derived:latest"])
    }

    @Test("A scanned manifest isn't new if its folder is now found under another name too", arguments: [false, true])
    func scannedFolderHasOtherName(isMoved: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        let (model, archive) = try await archivedLegacyModel(in: fixture)
        let manifests = fixture.store.root.appendingPathComponent("manifests")
        let names = ["registry.ollama.ai", "ollama.com"]
        if isMoved {
            try fm.moveItem(at: manifests.appendingPathComponent(names[0]), to: manifests.appendingPathComponent(names[1]))
        }
        let (link, target) = isMoved ? (names[0], names[1]) : (names[1], names[0])
        try fm.createSymbolicLink(atPath: manifests.appendingPathComponent(link).path, withDestinationPath: target)
        let report = await fixture.engine.preflightArchive(models: [model], options: fixture.options(), checkProcesses: false)
        #expect(!report.hasBlockingIssues && report.archiveOrder == [0])
        _ = try await fixture.engine.freeLocalSpaceIfArchived(model: model, manifest: archive)
        #expect(await fixture.names() == ["derived:latest"])
    }

    @Test("Restoring replaces a local copy whose name is in other case, if the volume ignores case")
    func nameInOtherCase() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let archive = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        let other = "library/All-MiniLM/latest"
        try fixture.store.link(other, to: fixture.derivedManifest)
        let ignoresCase = fm.fileExists(atPath: fixture.store.entry(Fixture.pulled, in: .v2).path)

        let report = await fixture.engine.preflightRestore(manifests: [archive], options: fixture.options())
        #expect(report.warnings.contains { $0.title.hasPrefix("Local copy already exists") } == ignoresCase)
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(PathHelpers.isSymlink(at: fixture.store.entry(other, in: .v2)) == !ignoresCase)
        #expect(await fixture.names().contains("all-minilm:latest"))
    }

    @Test("Removing an Ollama model keeps a file that another manifest names in capitals (MM-46)")
    func digestInCapitals() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let weights = "sha256-" + fixture.weights.dropFirst("sha256-".count).uppercased()
        try fixture.store.create(Fixture.derived, config: fixture.otherConfig, layers: [weights])
        _ = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        #expect(fixture.store.blobs.contains(fixture.weights))
    }

    @Test("Restoring a damaged archive doesn't delete a file that isn't a manifest", arguments: [
        "notes/local.txt", "manifests/a/../../notes/local.txt", "manifests/../notes/local.txt", "manifests/../../models/notes/local.txt",
    ])
    func damagedPathInArchive(path: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let archive = try await fixture.engine.archive(model: fixture.model("derived:latest"), options: fixture.options())
        let notes = fixture.store.root.appendingPathComponent("notes/local.txt")
        for folder in [notes.deletingLastPathComponent(), fixture.store.root.appendingPathComponent("manifests/a")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("notes".utf8).write(to: notes)
        _ = try? await fixture.engine.restore(manifest: changed(archive, originalRelativePath: path), options: fixture.options())
        #expect(FileManager.default.fileExists(atPath: notes.path))
    }

    @Test("Restoring deletes every manifest of the replaced copy, even if they are hard links to one file")
    func hardLinkedManifests() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.removeItem(at: fixture.store.entry(Fixture.pulled, in: .v2))
        let archive = try await fixture.engine.archive(model: fixture.model("all-minilm:latest"), options: fixture.options())
        let copies = ["ollama.com", "registry.ollama.ai"].map {
            fixture.store.root.appendingPathComponent("manifests-v2/\($0)/\(Fixture.pulled)")
        }
        for copy in copies { try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try fm.copyItem(at: fixture.store.blob(fixture.derivedManifest), to: copies[0])
        try fm.linkItem(at: copies[0], to: copies[1])
        _ = try await fixture.engine.restore(manifest: archive, options: fixture.options())
        #expect(!copies.contains { fm.fileExists(atPath: $0.path) })
        #expect(fixture.works(Fixture.pulled, in: .legacy))
    }
}
