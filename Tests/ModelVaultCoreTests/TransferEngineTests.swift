import Foundation
import SQLite3
import Testing
@testable import ModelVaultCore

@Suite("Transactional Transfer Engine Roundtrips")
struct TransferEngineTests {
    private func testOptions(home: URL) -> TransferOptions {
        TransferOptions(
            verificationMode: .fullReadBackSHA256,
            cleanupMode: .deleteImmediatelyAfterVerify,
            restoreBehavior: .copyKeepArchive,
            nasSafetyBufferBytes: 1024 * 1024,
            localRestoreSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: home.path
        )
    }

    @Test("Hugging Face archive avoids SMB symlinks and restores exact relative symlinks & checksums")
    func huggingFaceArchiveAndRestoreRoundtrip() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        let modelURL = try sandbox.createHuggingFaceModel()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let hfModel = try #require(scan.models.first { $0.providerId == .huggingFace })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = testOptions(home: sandbox.homeURL)

        // Archive
        let manifest = try await engine.archive(model: hfModel, options: opts)

        // Verify local copy was removed after verified commit
        #expect(!FileManager.default.fileExists(atPath: modelURL.path))
        // Verify archive contains ZERO symlinks on NAS (SMB-safe!)
        let payloadDir = vault.payloadDirectoryURL(for: manifest)
        let payloadWalk = try PathHelpers.walkDirectory(rootURL: payloadDir)
        #expect(payloadWalk.symlinks.isEmpty)
        #expect(manifest.symlinks.count == 2)

        // Verify scrub passes
        let scrub = try await engine.verifyArchive(manifest: manifest)
        #expect(scrub.isHealthy)
        #expect(scrub.verifiedFileCount == 3)

        // Verify offline catalog mirror contains the manifest
        let cached = try await db.fetchManifests(of: vault)
        #expect(cached.count == 1)
        #expect(cached[0].archiveId == manifest.archiveId)

        // Restore back to original home
        let restoredPath = try await engine.restore(manifest: manifest, options: opts)
        #expect(FileManager.default.fileExists(atPath: restoredPath))

        // Confirm relative symlinks were faithfully reconstructed and resolve to real blob files!
        let restoredSnap = URL(fileURLWithPath: restoredPath).appendingPathComponent("snapshots/abc123def/model.safetensors")
        #expect(PathHelpers.isSymlink(at: restoredSnap))
        let linkTarget = try FileManager.default.destinationOfSymbolicLink(atPath: restoredSnap.path)
        #expect(linkTarget.hasPrefix("../../blobs/"))
        let resolvedData = try Data(contentsOf: restoredSnap)
        #expect(resolvedData.count == 64 * 1024)
    }

    @Test("Models in a folder whose name starts with a combining accent keep it in their path (MM-60)", arguments: [false, true])
    func folderNameStartingWithAccent(scansLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default

        let names = ["a.gguf", "\u{301}org/a.gguf", "\u{301}org/M/\u{301}sub/b.gguf", "\u{301}org/M/config.json"]
        let contents = Dictionary(uniqueKeysWithValues: names.enumerated().map { index, name in
            (name, Data(repeating: UInt8(index + 1), count: 4096))
        })
        for (name, data) in contents where name != "\u{301}org/a.gguf" { try sandbox.writeFile("custom/" + name, data: data) }
        for name in names.prefix(2) { try sandbox.writeFile("stray/" + name, data: try #require(contents[name])) }
        if scansLink {
            try sandbox.moveAndLink("custom")
            try sandbox.moveAndLink("stray")
        }

        let env = sandbox.environment()
        let customURL = sandbox.homeURL.appendingPathComponent("custom"), strayURL = sandbox.homeURL.appendingPathComponent("stray")
        let provider = CustomFolderProvider(folders: [customURL.path])
        let root = try #require(await provider.discoverRoots(env: env).first)
        let custom = try await provider.scan(root: root, env: env, installStatus: .unknown)
        let strays = try await StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1).scan(directory: strayURL.path, env: env)
        #expect(Set(custom.map(\.relativePath)) == ["a.gguf", "\u{301}org/M"])
        #expect(Set(strays.map(\.relativePath)) == ["a.gguf", "\u{301}org/a.gguf"])
        let folderModel = try #require(custom.first { $0.files.count == 2 })
        #expect(Set(folderModel.files.map(\.relativePath)) == ["\u{301}sub/b.gguf", "config.json"])

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let models = custom + strays
        for model in models {
            _ = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
            #expect(!fm.fileExists(atPath: model.fullPath))
        }

        let archives = try vault.loadAllManifests()
        #expect(Set(archives.map(\.modelKey)) == Set(models.map(\.id)))
        try #require(archives.count == 4)
        for archive in archives { _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL)) }
        for (name, data) in contents {
            let folders = name == "a.gguf" ? [customURL, strayURL] : [name == "\u{301}org/a.gguf" ? strayURL : customURL]
            for folder in folders { #expect(try Data(contentsOf: URL(fileURLWithPath: folder.path + "/" + name)) == data) }
        }

        for archive in archives { try await engine.deleteArchive(manifest: archive) }
        #expect(try vault.loadAllManifests().isEmpty)
        for archive in archives { #expect(!fm.fileExists(atPath: vault.rootURL.path + "/" + archive.archiveFolderRelativePath)) }
    }

    /// Two stray models, each scanned in its own folder, whose paths are the same if a colon joins folder and file.
    private func modelsDifferingInPlaceOfColon(in sandbox: SyntheticSandbox) async throws -> [(model: LocalModel, contents: Data)] {
        var models: [(LocalModel, Data)] = []
        for (index, (folder, name)) in [("A", "B:C.gguf"), ("A:B", "C.gguf")].enumerated() {
            let contents = Data(repeating: UInt8(index + 1), count: 4096)
            let file = try sandbox.writeFile("\(folder)/\(name)", data: contents)
            let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1)
            let found = try await scanner.scan(directory: file.deletingLastPathComponent().path, env: sandbox.environment())
            try #require(found.map(\.relativePath) == [name])
            models.append((found[0], contents))
        }
        return models
    }

    @Test("Archiving a model keeps the archive of another whose path differs only in where a colon is (MM-64)")
    func modelsDifferingInPlaceOfColon() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = testOptions(home: sandbox.homeURL)
        let models = try await modelsDifferingInPlaceOfColon(in: sandbox)

        for (model, _) in models {
            #expect(await engine.preflightArchive(models: [model], options: options, checkProcesses: false).warnings.isEmpty)
            _ = try await engine.archive(model: model, options: options)
            #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        }

        let archives = try vault.loadAllManifests()
        try #require(archives.count == 2)
        #expect(Set(archives.map(\.modelKey)) == Set(models.map(\.model.id)))
        for archive in archives { _ = try await engine.restore(manifest: archive, options: options) }
        for (model, contents) in models {
            #expect(try Data(contentsOf: URL(fileURLWithPath: model.fullPath)) == contents)
        }
    }

    @Test("An archive whose key was saved before colons were escaped matches its own model only (MM-64)")
    func archiveWithUnescapedColonInKey() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: database)
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let models = try await modelsDifferingInPlaceOfColon(in: sandbox).map(\.model)

        // Only the second model's folder has a colon, so its key is what older versions saved differently.
        let saved = try await engine.archive(model: models[1], options: options)
        let older = try withStoredKey("stray:\(saved.originalRoot):\(saved.originalRelativePath)", saved)
        try vault.writeManifestAtomically(older)
        try await database.upsertManifest(older, of: vault)
        #expect(try vault.loadAllManifests().map(\.modelKey) == [models[1].id])
        #expect(try await database.fetchManifests(of: vault).map(\.modelKey) == [models[1].id])

        // Its old key is the first model's ID.
        #expect(await engine.preflightArchive(models: [models[0]], options: options, checkProcesses: false).warnings.isEmpty)
        let first = try await engine.archive(model: models[0], options: options)
        #expect(try Set(vault.loadAllManifests().map(\.archiveId)) == [older.archiveId, first.archiveId])

        #expect(await engine.preflightArchive(models: [models[1]], options: options, checkProcesses: false).warnings.count == 1)
        let newer = try await engine.archive(model: models[1], options: options)
        #expect(try Set(vault.loadAllManifests().map(\.archiveId)) == [newer.archiveId, first.archiveId])
    }

    /// `archive` read from a manifest file that has `key` as its `modelKey`.
    private func withStoredKey(_ key: String, _ archive: ArchiveManifest) throws -> ArchiveManifest {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(archive)) as? [String: Any])
        try #require(json["modelKey"] is String)
        json["modelKey"] = key
        return try JSONDecoder().decode(ArchiveManifest.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("A model's ID tells its folder from its path, and its archive has that ID whatever key was saved (MM-64)", arguments: [
        ("/A", "B:C.gguf", "/A:B:C.gguf"), ("/A:B", "C.gguf", "/A%3AB:C.gguf"), ("/A%3AB", "C.gguf", "/A%253AB:C.gguf"),
        ("/A%", "%:C.gguf", "/A%25:%:C.gguf"), ("/A:", "C.gguf", "/A%3A:C.gguf"), ("/A", ":C.gguf", "/A::C.gguf"),
        ("/A:\u{301}B", "\u{301}C.gguf", "/A%3A\u{301}B:\u{301}C.gguf"), ("/A:B:", "C:D.gguf", "/A%3AB%3A:C:D.gguf"),
        ("/A", "C.gguf", "/A:C.gguf"), ("/Caf\u{E9}:B", "C.gguf", "/Caf\u{E9}%3AB:C.gguf")
    ])
    func idsOfPathsWithColons(root: String, path: String, expected: String) throws {
        let (model, archive) = modelAndArchive(.stray, root: root, path: path)
        #expect(Array(model.id.utf8) == Array("stray:\(expected)".utf8))
        #expect(archive.modelKey == model.id)
        // As older versions saved it, as the first version with escaped IDs did, and the ID of another model.
        for key in ["stray:\(root):\(path)", model.id, "stray:/Cafe\u{301}:B:other.gguf"] {
            #expect(try Array(withStoredKey(key, archive).modelKey.utf8) == Array(model.id.utf8))
        }
    }

    @Test("An older version, which doesn't escape IDs, can't take an archive for one of another model (MM-64)", arguments: [
        (.stray, "/A", "C.gguf", nil), (.stray, "/A", "100%.gguf", nil), (.stray, "/A:B", "C.gguf", "v2:stray:/A%3AB:C.gguf"),
        (.stray, "/A", "B:C.gguf", "v2:stray:/A:B:C.gguf"), (.stray, "/A%", "C.gguf", "v2:stray:/A%25:C.gguf"),
        (.stray, "/A", "B/:\u{301}C.gguf", "v2:stray:/A:B/:\u{301}C.gguf"),
        (.ollama, "~/m", "manifests/registry.ollama.ai/library/a/b", nil),
        // To older versions, these aren't the models in `manifests/registry.ollama.ai` and `manifests/host:5000` (MM-54).
        (.ollama, "~/m", "manifests/ollama.com/library/a/b", nil), (.ollama, "~/m", "manifests/host%3A5000/library/a/b", nil),
        (.ollama, "~/m", "manifests-v2/host%3A5000/library/a/b", "v2:ollama:~/m:manifests/host:5000/library/a/b"),
    ] as [(ProviderID, String, String, String?)])
    func keysForOlderVersions(provider: ProviderID, root: String, path: String, expected: String?) throws {
        let archive = modelAndArchive(provider, root: root, path: path).archive
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(archive)) as? [String: Any])
        let key = try #require(json["modelKey"] as? String)
        // If the ID can't be another model's, older versions still find the archive of this one.
        #expect(Array(key.utf8) == Array((expected ?? "\(provider.rawValue):\(root):\(path)").utf8))
        // Every ID in an older version starts with a provider.
        #expect(ProviderID.allCases.contains { key.hasPrefix($0.rawValue + ":") } == (expected == nil))
    }

    @Test("An Ollama model has the same ID wherever Ollama looks for its manifest, but not in another folder (MM-64, MM-54)", arguments: [
        ("manifests/host/library/a/latest", "manifests/host/library/a/latest"),
        ("manifests-v2/host/library/a/latest", "manifests/host/library/a/latest"),
        ("MANIFESTS/host/library/a/latest", "MANIFESTS/host/library/a/latest"),
        ("MANIFESTS-V2/host/library/a/latest", "MANIFESTS-V2/host/library/a/latest"),
        ("manifests-v2/ollama.com/library/a/latest", "manifests/registry.ollama.ai/library/a/latest"),
        ("manifests/ollama.com/library/a/latest", "manifests/registry.ollama.ai/library/a/latest"),
        ("manifests/OLLAMA.COM/library/a/latest", "manifests/registry.ollama.ai/library/a/latest"),
        ("manifests/host%3A5000/library/a/latest", "manifests/host:5000/library/a/latest"),
        ("manifests/host:5000/library/a/latest", "manifests/host:5000/library/a/latest"),
        ("manifests/a/latest", "manifests/a/latest"), ("manifests/ollama.com/a/latest", "manifests/ollama.com/a/latest"),
        ("manifests-v2/a/latest", "manifests-v2/a/latest"), ("backup/host/library/a/latest", "backup/host/library/a/latest"),
    ])
    func idsOfOllamaModels(path: String, expected: String) {
        let (model, archive) = modelAndArchive(.ollama, root: "/m", path: path)
        #expect(model.id == "ollama:/m:\(expected)")
        #expect(archive.modelKey == model.id)
    }

    private func modelAndArchive(_ provider: ProviderID, root: String, path: String) -> (model: LocalModel, archive: ArchiveManifest) {
        let model = LocalModel(
            providerId: provider, displayName: "C", rootPath: root, relativePath: path, fullPath: "\(root)/\(path)", totalBytes: 0,
            allocatedBytes: 0, fileCount: 0, files: []
        )
        let archive = ArchiveManifest(
            archiveId: "id", providerId: provider, displayName: "C", metadata: ModelMetadata(), originalRoot: root,
            originalRelativePath: path, archiveFolderRelativePath: "archives/a", archivedAt: Date(), totalBytes: 0, files: []
        )
        return (model, archive)
    }

    @Test("Relative paths compare whole names, and treat /private/var as /var", arguments: [
        ("/r/a/b", "/r", "a/b"), ("/r/a", "/r/", "a"), ("/a", "/", "a"), ("/r/\u{301}a/b", "/r", "\u{301}a/b"),
        ("/\u{301}a/b", "/", "\u{301}a/b"), ("/\u{301}r/\u{301}a", "/\u{301}r", "\u{301}a"), ("/r2/a", "/r", "a"),
        ("/private/\u{301}a/b", "/", "private/\u{301}a/b"), ("/private/none/b", "/", "private/none/b"),
        ("/r\u{301}/x/a", "/r", "a"), ("/r", "/r", "r"),
        ("/private/var/none/a/b", "/var/none", "a/b"), ("/var/none/a/b", "/private/var/none", "a/b")
    ])
    func relativePaths(item: String, root: String, expected: String) {
        let path = PathHelpers.relativePath(of: URL(fileURLWithPath: item), under: URL(fileURLWithPath: root))
        #expect(Array(path.utf8) == Array(expected.utf8))
    }

    @Test("Ollama archive protects shared local blobs, deduplicates on NAS, and restores cleanly")
    func ollamaSharedBlobProtectionAndRestore() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        let fixtures = try sandbox.createOllamaSharedBlobFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let ollamaModels = scan.models.filter { $0.providerId == .ollama }.sorted { $0.displayName < $1.displayName }
        #expect(ollamaModels.count == 2)

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = testOptions(home: sandbox.homeURL)

        let localBlobsDir = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs")
        let sharedLocalBlob = localBlobsDir.appendingPathComponent(fixtures.sharedBlobName)

        // 1. Archive first Ollama tag (`llama3-coder:8b`)
        let manifest1 = try await engine.archive(model: ollamaModels[0], options: opts)

        // CRITICAL: Shared blob MUST STILL EXIST locally because tag 2 still references it!
        #expect(FileManager.default.fileExists(atPath: sharedLocalBlob.path))
        // First tag's manifest should be removed
        #expect(!FileManager.default.fileExists(atPath: ollamaModels[0].fullPath))
        // Shared blob should now exist in NAS ollama-blobs pool
        #expect(FileManager.default.fileExists(atPath: vault.ollamaBlobURL(for: fixtures.sharedBlobName).path))

        // 2. Archive second Ollama tag (`llama3:8b`)
        let manifest2 = try await engine.archive(model: ollamaModels[1], options: opts)

        // NOW shared blob local refcount hit 0, so it MUST be deleted locally!
        #expect(!FileManager.default.fileExists(atPath: sharedLocalBlob.path))
        #expect(!FileManager.default.fileExists(atPath: ollamaModels[1].fullPath))

        // 3. Delete archive 1 from NAS -> NAS shared blob MUST STAY because archive 2 still references it!
        try await engine.deleteArchive(manifest: manifest1)
        #expect(FileManager.default.fileExists(atPath: vault.ollamaBlobURL(for: fixtures.sharedBlobName).path))

        // 4. Restore archive 2 -> both shared blob and manifest come back!
        let restoredManifestPath = try await engine.restore(manifest: manifest2, options: opts)
        #expect(FileManager.default.fileExists(atPath: restoredManifestPath))
        #expect(FileManager.default.fileExists(atPath: sharedLocalBlob.path))

        // Rescanning locally should find llama3:8b cleanly with 0 missing blobs
        let rescan = await registry.scanAll(env: sandbox.environment())
        let restoredOllama = rescan.models.filter { $0.providerId == .ollama }
        #expect(restoredOllama.count == 1)
        #expect(restoredOllama[0].hasIncompleteFiles == false)
    }

    @Test("A model in a location that is a link is removed from the folder it leads to, and restored there")
    func linkedLocationRoundtrip() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        try sandbox.writeFile(".omlx/models/org/A/model.safetensors", data: weights)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        func scan() async -> [LocalModel] { await ProviderRegistry().scanAll(env: sandbox.environment()).models }

        // An archive from before the folder was moved is of the same model.
        options.keepLocalCopyOnArchive = true
        let older = try await engine.archive(model: try #require(await scan().first), options: options)
        let folder = try sandbox.moveAndLink(".omlx/models")
        let file = folder.appendingPathComponent("org/A/model.safetensors")
        let model = try #require(await scan().first)
        #expect(try await engine.freeLocalSpaceIfArchived(
            model: model, manifest: older, cleanupMode: .deleteImmediatelyAfterVerify
        ) == model.allocatedBytes)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        _ = try await engine.restore(manifest: older, options: options)
        #expect(try Data(contentsOf: file) == weights)
        #expect(await scan().map(\.id) == [model.id])

        options.keepLocalCopyOnArchive = false
        let newer = try await engine.archive(model: try #require(await scan().first), options: options)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(newer.originalRoot == older.originalRoot)
        _ = try await engine.restore(manifest: newer, options: options)
        #expect(try Data(contentsOf: file) == weights)
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent(".omlx/models")))
    }

    @Test("A stray model whose folder was scanned by a link to it can be archived and restored")
    func linkedStrayModelRoundtrip() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        try sandbox.writeFile("Downloads/A/model.safetensors.index.json", data: Data("{}".utf8))
        try sandbox.writeFile("Downloads/A/model-00001-of-00001.safetensors", data: weights)
        try sandbox.moveAndLink("Downloads/A")
        let link = sandbox.homeURL.appendingPathComponent("Downloads/A")

        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1024)
        let model = try #require(try await scanner.scan(directory: link.path, env: sandbox.environment()).first)
        #expect(model.fileCount == 2)

        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
        #expect(!FileManager.default.fileExists(atPath: link.path))
        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        #expect(PathHelpers.isSymlink(at: link))
        #expect(try Data(contentsOf: link.appendingPathComponent("model-00001-of-00001.safetensors")) == weights)
    }

    @Test("Linked models and folders inside a scan location can be archived, freed, trashed, and restored through their links (MM-58)")
    func linkedItemsInsideLocationsRoundtrip() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x29, count: 16 * 1024)
        let trash = FakeTrash(folder: sandbox.baseURL.appendingPathComponent("Trash", isDirectory: true))
        let engine = TransferEngine(
            vault: VaultStore(rootURL: sandbox.vaultURL),
            database: try CatalogDatabase(path: sandbox.dbURL.path),
            moveToTrash: trash.moveIn
        )
        var options = testOptions(home: sandbox.homeURL)
        func scan() async -> [String: LocalModel] {
            let result = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
            return Dictionary(uniqueKeysWithValues: result.models.map { ($0.id, $0) })
        }

        try sandbox.writeFile("my-models/BigModel/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/org/SubModel/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/single.gguf", data: weights)
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/flux.safetensors", data: weights)
        try sandbox.createHuggingFaceModel(org: "meta-llama", repo: "Llama-3.3-8B-Instruct")

        // Archive everything BEFORE moving & linking so we verify IDs still match afterwards.
        options.keepLocalCopyOnArchive = true
        let before = await scan()
        try #require(before.count == 5)
        var olderByID: [String: ArchiveManifest] = [:]
        for (id, model) in before {
            olderByID[id] = try await engine.archive(model: model, options: options)
        }

        let movedModel = try sandbox.moveAndLink("my-models/BigModel")
        let movedOrg = try sandbox.moveAndLink("my-models/org")
        let movedSingle = try sandbox.moveAndLink("my-models/single.gguf")
        let movedCheckpoints = try sandbox.moveAndLink("Documents/ComfyUI/models/checkpoints")
        let movedHF = try sandbox.moveAndLink(".cache/huggingface/hub/models--meta-llama--Llama-3.3-8B-Instruct")

        let afterMove = await scan()
        #expect(Set(afterMove.keys) == Set(before.keys))

        // Free space using the archives made before moving.
        for (id, model) in afterMove {
            let manifest = try #require(olderByID[id])
            let freed = try await engine.freeLocalSpaceIfArchived(
                model: model, manifest: manifest, cleanupMode: .deleteImmediatelyAfterVerify
            )
            #expect(freed == model.allocatedBytes)
            #expect(freed > 0)
            #expect(!fm.fileExists(atPath: model.fullPath))
        }
        // Broken links are not listed while archived.
        #expect(await scan().isEmpty)
        // Links stay in place.
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/BigModel")))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/single.gguf")))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub/models--meta-llama--Llama-3.3-8B-Instruct")))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/org")))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models/checkpoints")))

        // Pre-flight restore sees no blocking issues and no false "Local copy already exists" warning for broken links.
        let preflightBroken = await engine.preflightRestore(manifests: Array(olderByID.values), options: options)
        #expect(!preflightBroken.hasBlockingIssues)
        #expect(!preflightBroken.warnings.contains { $0.title.hasPrefix("Local copy already exists") })

        // Restoring places every model back at its link target and keeps all symlinks working.
        for manifest in olderByID.values {
            _ = try await engine.restore(manifest: manifest, options: options)
        }
        #expect(try Data(contentsOf: movedModel.appendingPathComponent("model.safetensors")) == weights)
        #expect(try Data(contentsOf: movedOrg.appendingPathComponent("SubModel/model.safetensors")) == weights)
        #expect(try Data(contentsOf: movedSingle) == weights)
        #expect(try Data(contentsOf: movedCheckpoints.appendingPathComponent("flux.safetensors")) == weights)
        #expect(fm.fileExists(atPath: movedHF.appendingPathComponent("snapshots/abc123def/model.safetensors").path))
        #expect(Set(await scan().keys) == Set(before.keys))

        // Restoring over a working symlink warns about the existing local copy and replaces the target, keeping the link.
        let singleModel = try #require(await scan().values.first { $0.relativePath == "single.gguf" })
        let singleManifest = try #require(olderByID[singleModel.id])
        let preflightWorking = await engine.preflightRestore(manifests: [singleManifest], options: options)
        #expect(!preflightWorking.hasBlockingIssues)
        #expect(preflightWorking.warnings.contains { $0.title.hasPrefix("Local copy already exists") })
        _ = try await engine.restore(manifest: singleManifest, options: options)
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/single.gguf")))
        #expect(try Data(contentsOf: movedSingle) == weights)

        // Trash mode moves the target folder/file to Trash, and Put Back reconnects the link.
        var trashOptions = options
        trashOptions.keepLocalCopyOnArchive = false
        trashOptions.cleanupMode = .moveToTrash
        let bigModel = try #require(await scan().values.first { $0.relativePath == "BigModel" })
        _ = try await engine.archive(model: bigModel, options: trashOptions)
        #expect(!fm.fileExists(atPath: movedModel.path))
        #expect(trash.items == ["BigModel"])
        try trash.putBack("BigModel")
        #expect(try Data(contentsOf: sandbox.homeURL.appendingPathComponent("my-models/BigModel/model.safetensors")) == weights)
    }

    @Test("Restoring works through relative, chained, and trailing-slash directory links (MM-58)")
    func restoreThroughRelativeChainedAndTrailingSlashLinks() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x37, count: 8 * 1024)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = testOptions(home: sandbox.homeURL)

        let target = sandbox.homeURL.appendingPathComponent("elsewhere/ChainModel")
        try sandbox.writeFile("elsewhere/ChainModel/model.safetensors", data: weights)
        try fm.createDirectory(at: sandbox.homeURL.appendingPathComponent("my-models"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sandbox.homeURL.appendingPathComponent("mid"), withIntermediateDirectories: true)
        // Chain with relative path and trailing slash (as produced by shell tab-completion)
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("mid/link2").path,
            withDestinationPath: "../elsewhere/ChainModel/"
        )
        try fm.createSymbolicLink(
            atPath: sandbox.homeURL.appendingPathComponent("my-models/ChainModel").path,
            withDestinationPath: "../mid/link2"
        )

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        let model = try #require(scan.models.first)
        let archive = try await engine.archive(model: model, options: options)
        #expect(!fm.fileExists(atPath: target.path))

        _ = try await engine.restore(manifest: archive, options: options)
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/ChainModel")))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("mid/link2")))
        #expect(try Data(contentsOf: target.appendingPathComponent("model.safetensors")) == weights)
    }

    @Test("Restoring blocks when a link along the destination is broken, loops, points to an ancestor, or conflicts with a file (MM-58)")
    func restoreBlocksUnusableLinks() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x41, count: 8 * 1024)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = testOptions(home: sandbox.homeURL)

        try sandbox.writeFile("my-models/DirModel/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/single.gguf", data: weights)
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/flux.safetensors", data: weights)
        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"])
        let byRel = Dictionary(uniqueKeysWithValues: scan.models.map { ($0.relativePath, $0) })
        let dirArchive = try await engine.archive(model: try #require(byRel["DirModel"]), options: options)
        let fileArchive = try await engine.archive(model: try #require(byRel["single.gguf"]), options: options)
        let comfyArchive = try await engine.archive(model: try #require(byRel["checkpoints/flux.safetensors"]), options: options)

        let dirLink = sandbox.homeURL.appendingPathComponent("my-models/DirModel")
        let fileLink = sandbox.homeURL.appendingPathComponent("my-models/single.gguf")
        let checkpointsDir = sandbox.homeURL.appendingPathComponent("Documents/ComfyUI/models/checkpoints")

        func expectBlocked(_ manifest: ArchiveManifest) async {
            let report = await engine.preflightRestore(manifests: [manifest], options: options)
            #expect(report.hasBlockingIssues)
            await #expect(throws: TransferError.self) {
                _ = try await engine.restore(manifest: manifest, options: options)
            }
        }

        // 1. Leaf broken link whose parent doesn't exist (e.g. external drive disconnected)
        try fm.createSymbolicLink(atPath: dirLink.path, withDestinationPath: sandbox.homeURL.appendingPathComponent("unmounted/DirModel").path)
        await expectBlocked(dirArchive)
        try fm.removeItem(at: dirLink)

        // 2. Broken intermediate link (ComfyUI checkpoints -> missing)
        try fm.removeItem(at: checkpointsDir)
        try fm.createSymbolicLink(atPath: checkpointsDir.path, withDestinationPath: sandbox.homeURL.appendingPathComponent("unmounted/checkpoints").path)
        await expectBlocked(comfyArchive)

        // 3. Symlink loop at leaf
        try fm.createSymbolicLink(atPath: dirLink.path, withDestinationPath: "DirModel")
        await expectBlocked(dirArchive)
        try fm.removeItem(at: dirLink)

        // 4. Symlink pointing to parent/ancestor folder (`..`)
        try fm.createSymbolicLink(atPath: dirLink.path, withDestinationPath: "..")
        await expectBlocked(dirArchive)
        try fm.removeItem(at: dirLink)

        // 5. Single-file model behind a symlink with a trailing slash
        try fm.createDirectory(at: sandbox.homeURL.appendingPathComponent("elsewhere"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: fileLink.path, withDestinationPath: "../elsewhere/single.gguf/")
        await expectBlocked(fileArchive)
        try fm.removeItem(at: fileLink)

        // 6. Single-file model behind a symlink pointing to an existing directory
        let existingDir = sandbox.homeURL.appendingPathComponent("elsewhere/actually-a-dir")
        try fm.createDirectory(at: existingDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: fileLink, withDestinationURL: existingDir)
        await expectBlocked(fileArchive)

        // 7. Unusable-link warning escapes special characters in the model name only once
        try fm.createSymbolicLink(atPath: dirLink.path, withDestinationPath: sandbox.homeURL.appendingPathComponent("unmounted/DirModel").path)
        let newlineArchive = ArchiveManifest(
            archiveId: dirArchive.archiveId,
            providerId: dirArchive.providerId,
            displayName: "Solo\nBeta",
            metadata: dirArchive.metadata,
            originalRoot: dirArchive.originalRoot,
            originalRelativePath: dirArchive.originalRelativePath,
            archiveFolderRelativePath: dirArchive.archiveFolderRelativePath,
            archivedAt: dirArchive.archivedAt,
            totalBytes: dirArchive.totalBytes,
            files: dirArchive.files,
            symlinks: dirArchive.symlinks,
            isSingleFile: dirArchive.isSingleFile
        )
        let report = await engine.preflightRestore(manifests: [newlineArchive], options: options)
        let warning = try #require(report.blockingWarnings.first)
        #expect(warning.title == "Can't restore Solo\\nBeta through link")

        // 8. A regular file occupying a parent folder blocks restore in pre-flight
        try fm.removeItem(at: checkpointsDir)
        try Data("not a folder".utf8).write(to: checkpointsDir)
        let fileParentReport = await engine.preflightRestore(manifests: [comfyArchive], options: options)
        #expect(fileParentReport.hasBlockingIssues)
        #expect(fileParentReport.dryRunOperations.isEmpty)
        await #expect(throws: TransferError.self) {
            _ = try await engine.restore(manifest: comfyArchive, options: options)
        }
    }

    @Test("Cleanup refuses to delete if a scanned model path was replaced by a symlink (MM-58)")
    func cleanupRefusesModelReplacedBySymlink() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x51, count: 8 * 1024)
        try sandbox.writeFile("my-models/single.gguf", data: weights)

        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        let archive = try await engine.archive(model: model, options: options)

        // Replace the regular file with a symlink after scanning.
        let moved = try sandbox.moveAndLink("my-models/single.gguf")
        await #expect(throws: TransferError.self) {
            _ = try await engine.freeLocalSpaceIfArchived(model: model, manifest: archive, cleanupMode: .deleteImmediatelyAfterVerify)
        }
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(PathHelpers.isSymlink(at: sandbox.homeURL.appendingPathComponent("my-models/single.gguf")))
    }

    @Test("Archiving what a stray scan finds in a folder keeps another location's models that are inside it")
    func strayModelAroundClaimedLocation() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x21, count: 8 * 1024)
        try sandbox.writeFile("A/model.safetensors.index.json", data: Data("{}".utf8))
        let shard = try sandbox.writeFile("A/model-00001-of-00001.safetensors", data: weights)
        let other = try sandbox.writeFile("A/managed/B/weights.gguf", data: weights)

        let claimed = sandbox.homeURL.appendingPathComponent("A/managed").resolvingSymlinksInPath().path
        let scanner = StrayModelScanner(claimedRoots: [claimed], minimumSingleFileBytes: 1024)
        let strays = try await scanner.scan(directory: sandbox.homeURL.appendingPathComponent("A").path, env: sandbox.environment())
        try #require(!strays.isEmpty)

        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        for model in strays {
            let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
            #expect(!FileManager.default.fileExists(atPath: shard.path))
            #expect(try Data(contentsOf: other) == weights)
            _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
            #expect(try Data(contentsOf: shard) == weights)
        }
    }

    /// Two archived Ollama models that share their weights in the vault, and no longer have a local copy.
    private struct OllamaArchives {
        let sandbox: SyntheticSandbox
        let vault: VaultStore
        let database: CatalogDatabase
        let engine: TransferEngine
        let deleted: ArchiveManifest
        let kept: ArchiveManifest
        let sharedBlob: URL
        /// A file in `ollama-blobs/` that only `deleted` uses.
        let unsharedBlob: URL

        init(in parent: URL = FileManager.default.temporaryDirectory, options: (URL) -> TransferOptions) async throws {
            sandbox = try SyntheticSandbox(in: parent)
            let blobs = try sandbox.createOllamaSharedBlobFixtures()
            vault = VaultStore(rootURL: sandbox.vaultURL)
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            engine = TransferEngine(vault: vault, database: database)
            let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
            var manifests: [ArchiveManifest] = []
            for name in ["llama3:8b", "llama3-coder:8b"] {
                let model = try #require(models.first { $0.providerId == .ollama && $0.displayName == name })
                manifests.append(try await engine.archive(model: model, options: options(sandbox.homeURL)))
            }
            (deleted, kept) = (manifests[0], manifests[1])
            sharedBlob = vault.ollamaBlobURL(for: blobs.sharedBlobName)
            unsharedBlob = vault.ollamaBlobURL(for: blobs.uniqueBlob1)
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        /// Moves a folder of the vault to another disk, and leaves a link to it in its place, or mounts the disk there.
        /// Returns the disk, which must be ejected before the sandbox is deleted.
        func moveToOtherDisk(_ folder: String = "archives/ollama", isLink: Bool = true) throws -> CaseSensitiveVolume {
            let fm = FileManager.default
            let url = vault.rootURL.appendingPathComponent(folder)
            let aside = sandbox.baseURL.appendingPathComponent("aside")
            try fm.moveItem(at: url, to: aside)
            let disk = try CaseSensitiveVolume(at: isLink ? nil : url)
            let moved = isLink ? disk.url.appendingPathComponent("moved") : disk.url
            try fm.createDirectory(at: moved, withIntermediateDirectories: true)
            for name in try fm.contentsOfDirectory(atPath: aside.path) {
                try fm.copyItem(at: aside.appendingPathComponent(name), to: moved.appendingPathComponent(name))
            }
            try fm.removeItem(at: aside)
            if isLink { try fm.createSymbolicLink(at: url, withDestinationURL: moved) }
            return disk
        }

        /// The names in `archives/ollama/` that start with a dot, other than what macOS puts on a disk.
        func hiddenNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: vault.archivesRootURL.path + "/ollama").filter {
                $0.hasPrefix(".") && UUID(uuidString: String($0.dropFirst().prefix(36))) != nil
            }
        }

        /// What is in `ollama-blobs/`.
        func blobNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: vault.ollamaBlobsRootURL.path)
        }

        /// Makes an archive's manifest name the shared file as `name`, in both of its lists.
        func nameSharedBlob(_ name: String, in manifest: ArchiveManifest) throws -> ArchiveManifest {
            let current = sharedBlob.lastPathComponent
            return try edit(manifest) { json in
                json["ollamaBlobDigests"] = try #require(json["ollamaBlobDigests"] as? [String]).map { $0 == current ? name : $0 }
                json["files"] = try #require(json["files"] as? [[String: Any]]).map { file in
                    file["relativePath"] as? String == "blobs/\(current)" ? file.merging(["relativePath": "blobs/\(name)"]) { $1 } : file
                }
            }
        }

        /// Changes both copies of an archive's manifest, in `index/` and in its folder, and returns the result.
        func edit(_ manifest: ArchiveManifest, _ change: (inout [String: Any]) throws -> Void) throws -> ArchiveManifest {
            let entry = vault.indexFileURL(for: manifest.archiveId)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: entry)) as? [String: Any])
            try change(&json)
            let data = try JSONSerialization.data(withJSONObject: json)
            try data.write(to: entry)
            try data.write(to: vault.archiveDirectoryURL(for: manifest).appendingPathComponent("archive-manifest.json"))
            return try #require(try vault.loadAllManifests().first { $0.archiveId == manifest.archiveId })
        }
    }

    enum IndexDamage: CaseIterable {
        case entryIsMissing, entryIsUnreadable, entryLeavesOutFiles, indexIsLost, indexAndMetadataAreLost
    }

    @Test("Deleting an Ollama archive keeps shared files that another archive needs if the index is damaged", arguments: IndexDamage.allCases)
    func deletingOllamaArchiveKeepsBlobsIfIndexIsDamaged(damage: IndexDamage) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let fm = FileManager.default
        let keptEntry = vault.indexFileURL(for: archives.kept.archiveId)
        switch damage {
        case .entryIsMissing: try fm.removeItem(at: keptEntry)
        case .entryIsUnreadable: try Data("{".utf8).write(to: keptEntry)
        case .entryLeavesOutFiles:
            let listed = archives.kept.ollamaBlobDigests.filter { $0 != archives.sharedBlob.lastPathComponent }
            try setJSONField("ollamaBlobDigests", to: listed, in: keptEntry)
        case .indexIsLost: try fm.removeItem(at: vault.indexRootURL)
        case .indexAndMetadataAreLost:
            try fm.removeItem(at: vault.indexRootURL)
            try fm.removeItem(at: vault.metadataURL)
        }

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(!archives.exists(vault.indexFileURL(for: archives.deleted.archiveId)))
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])

        // Files that no archive needs are deleted too, unless the app can't tell. It then says so.
        let canCount = damage != .entryIsUnreadable && damage != .indexAndMetadataAreLost
        #expect(archives.exists(archives.unsharedBlob) == !canCount)
        if canCount {
            let counts = try vault.ollamaArchiveBlobRefCounts()
            #expect(counts == Dictionary(uniqueKeysWithValues: Set(archives.kept.ollamaBlobDigests).map { ($0, 1) }))
        }
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.status == "completed")
        #expect(audit.detail.contains("ollama-blobs/") == !canCount)

        let options = testOptions(home: archives.sandbox.homeURL)
        let restored = try await archives.engine.restore(manifest: archives.kept, options: options)
        #expect(fm.fileExists(atPath: restored))
    }

    @Test("Deleting an Ollama archive logs the name of an index file that can't be read, and escapes it only once")
    func deletingOllamaArchiveLogsUnreadableIndexFile() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        try Data("{".utf8).write(to: archives.vault.indexFileURL(for: "damaged\n[OK]\\\u{202E}"))

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.detail.contains(#": damaged\n[OK]\\\u{202E}.json: "#))
        #expect(audit.shownDetail == audit.detail)
    }

    @Test("Deleting an Ollama archive keeps a shared file that another archive's manifest names in only one of its two lists", arguments: ["ollamaBlobDigests", "files"])
    func deletingOllamaArchiveKeepsBlobMissingFromOneList(list: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let sharedName = archives.sharedBlob.lastPathComponent
        let kept = try archives.edit(archives.kept) { manifest in
            if list == "files" {
                let files = try #require(manifest[list] as? [[String: Any]])
                manifest[list] = files.filter { $0["relativePath"] as? String != "blobs/\(sharedName)" }
            } else {
                manifest[list] = try #require(manifest[list] as? [String]).filter { $0 != sharedName }
            }
        }
        #expect(kept.ollamaBlobDigests.contains(sharedName) == (list == "files"))
        #expect(kept.files.contains { $0.relativePath == "blobs/\(sharedName)" } == (list != "files"))

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(try vault.ollamaArchiveBlobRefCounts()[sharedName] == 1)
        let options = testOptions(home: archives.sandbox.homeURL)
        let restored = try await archives.engine.restore(manifest: kept, options: options)
        #expect(FileManager.default.fileExists(atPath: restored))

        // Once no archive uses the file, it doesn't stay on the share.
        try await archives.engine.deleteArchive(manifest: kept)
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("Deleting an Ollama archive keeps a shared file that the two archives name in different case", arguments: [false, true])
    func deletingOllamaArchiveKeepsBlobNamedInOtherCase(isDeletedOneInCapitals: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let capitals = archives.sharedBlob.lastPathComponent.uppercased()
        let deleted = isDeletedOneInCapitals ? try archives.nameSharedBlob(capitals, in: archives.deleted) : archives.deleted
        let kept = isDeletedOneInCapitals ? archives.kept : try archives.nameSharedBlob(capitals, in: archives.kept)

        try await archives.engine.deleteArchive(manifest: deleted)
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))
        try await archives.engine.deleteArchive(manifest: kept)
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("Deleting an Ollama archive keeps a shared file that another archive names with a roundabout path", arguments: ["./", "/", ".//./", "../ollama-blobs/"])
    func deletingOllamaArchiveKeepsBlobWithRoundaboutPath(prefix: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let kept = try archives.nameSharedBlob(prefix + archives.sharedBlob.lastPathComponent, in: archives.kept)
        #expect(try await archives.engine.verifyArchive(manifest: kept).isHealthy)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(try await archives.engine.verifyArchive(manifest: kept).isHealthy)
        try await archives.engine.deleteArchive(manifest: kept)
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("Deleting Ollama archives deletes each of two files whose names differ only in case", arguments: [false, true])
    func deletingOllamaArchivesDeletesBlobsThatDifferInCase(isDeletedOneInCapitals: Bool) async throws {
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        let archives = try await OllamaArchives(in: volume.url, options: testOptions)
        let name = archives.sharedBlob.lastPathComponent
        let capitals = archives.vault.ollamaBlobURL(for: name.uppercased())
        try #require(!archives.exists(capitals))
        try FileManager.default.copyItem(at: archives.sharedBlob, to: capitals)
        let deleted = isDeletedOneInCapitals ? try archives.nameSharedBlob(name.uppercased(), in: archives.deleted) : archives.deleted
        let kept = isDeletedOneInCapitals ? archives.kept : try archives.nameSharedBlob(name.uppercased(), in: archives.kept)

        try await archives.engine.deleteArchive(manifest: deleted)
        #expect(archives.exists(archives.sharedBlob) == isDeletedOneInCapitals)
        #expect(archives.exists(capitals) == !isDeletedOneInCapitals)
        #expect(try await archives.engine.verifyArchive(manifest: kept).isHealthy)
        try await archives.engine.deleteArchive(manifest: kept)
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("An Ollama archive's file is recognized behind a roundabout path if its name starts with a combining accent")
    func blobNameStartingWithAccentIsRecognized() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let edited = try archives.nameSharedBlob("./\u{301}weights", in: archives.kept)
        #expect(edited.ollamaBlobNames.contains("\u{301}weights"))
    }

    @Test("Deleting an Ollama archive keeps files that differ in case from a name that leads to no file")
    func deletingOllamaArchiveKeepsBlobsThatOnlyResembleItsName() async throws {
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        let archives = try await OllamaArchives(in: volume.url, options: testOptions)
        let name = archives.sharedBlob.lastPathComponent
        try FileManager.default.copyItem(at: archives.sharedBlob, to: archives.vault.ollamaBlobURL(for: name.uppercased()))

        for manifest in [archives.deleted, archives.kept] {
            try await archives.engine.deleteArchive(manifest: archives.nameSharedBlob(name.capitalized, in: manifest))
        }
        #expect(try Set(archives.blobNames()) == [name, name.uppercased()])
    }

    @Test("Deleting Ollama archives deletes a broken link in ollama-blobs/ that they name in other case")
    func deletingOllamaArchivesDeletesBrokenLinkNamedInOtherCase() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.removeItem(at: archives.sharedBlob)
        try fm.createSymbolicLink(atPath: archives.sharedBlob.path, withDestinationPath: "missing")

        let capitals = archives.sharedBlob.lastPathComponent.uppercased()
        for manifest in [archives.deleted, archives.kept] {
            try await archives.engine.deleteArchive(manifest: archives.nameSharedBlob(capitals, in: manifest))
        }
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("Deleting an Ollama archive keeps a folder that has the name of one of its files")
    func deletingOllamaArchiveKeepsFolderNamedLikeBlob() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let file = archives.unsharedBlob.appendingPathComponent("keep")
        try FileManager.default.removeItem(at: archives.unsharedBlob)
        try FileManager.default.createDirectory(at: archives.unsharedBlob, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(archives.exists(file))
    }

    @Test("Deleting an Ollama archive deletes only files in ollama-blobs/, whatever its manifest names", arguments: ["", ".", "..", "../index", "../vault.json"])
    func deletingOllamaArchiveDeletesOnlyBlobs(name: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let deleted = try archives.edit(archives.deleted) { manifest in
            var files = try #require(manifest["files"] as? [[String: Any]])
            files.append(["relativePath": "blobs/\(name)", "sizeBytes": 1, "allocatedBytes": 1, "isSharedBlob": false])
            manifest["files"] = files
            manifest["ollamaBlobDigests"] = try #require(manifest["ollamaBlobDigests"] as? [String]) + [name]
        }

        try await archives.engine.deleteArchive(manifest: deleted)
        #expect(archives.exists(vault.metadataURL))
        #expect(archives.exists(vault.indexFileURL(for: archives.kept.archiveId)))
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))
    }

    @Test("Deleting an Ollama archive keeps shared files that a different archive in its folder needs")
    func deletingOllamaArchiveKeepsBlobsOfArchiveInItsFolder() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let fm = FileManager.default
        let folder = vault.archiveDirectoryURL(for: archives.deleted)
        try fm.removeItem(at: folder)
        try fm.moveItem(at: vault.archiveDirectoryURL(for: archives.kept), to: folder)
        try fm.removeItem(at: vault.indexFileURL(for: archives.kept.archiveId))

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(archives.exists(folder))
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))

        // Put the folder back where its manifest says it is, to restore it.
        try fm.moveItem(at: folder, to: vault.archiveDirectoryURL(for: archives.kept))
        let options = testOptions(home: archives.sandbox.homeURL)
        let restored = try await archives.engine.restore(manifest: archives.kept, options: options)
        #expect(fm.fileExists(atPath: restored))
    }

    private enum MissingShare: CaseIterable {
        case folderIsGone, emptyFolderIsLeft, vaultIsBrokenLink

        /// Makes `vault` look as if its share was disconnected, runs `action`, and connects it again.
        func whileDisconnected(_ vault: VaultStore, in sandbox: SyntheticSandbox, _ action: () async throws -> Void) async throws {
            let fm = FileManager.default
            let share = sandbox.baseURL.appendingPathComponent("share"), unmounted = sandbox.baseURL.appendingPathComponent("unmounted")
            try fm.moveItem(at: vault.rootURL, to: unmounted)
            switch self {
            case .folderIsGone: break
            case .emptyFolderIsLeft: try fm.createDirectory(at: vault.rootURL, withIntermediateDirectories: false)
            case .vaultIsBrokenLink: try fm.createSymbolicLink(at: vault.rootURL, withDestinationURL: share)
            }
            try await action()
            switch self {
            case .folderIsGone: break
            case .emptyFolderIsLeft:
                #expect(try fm.contentsOfDirectory(atPath: vault.rootURL.path).isEmpty)
                try fm.removeItem(at: vault.rootURL)
            case .vaultIsBrokenLink: return try fm.moveItem(at: unmounted, to: share)
            }
            try fm.moveItem(at: unmounted, to: vault.rootURL)
        }
    }

    @Test("Deleting an Ollama archive fails if the share is not mounted, and works once it is back", arguments: MissingShare.allCases)
    private func deletingOllamaArchiveNeedsMountedShare(missing: MissingShare) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }

        try await missing.whileDisconnected(archives.vault, in: archives.sandbox) { () async throws in
            await #expect(throws: VaultStoreError.self) { try await archives.engine.deleteArchive(manifest: archives.deleted) }
            #expect(try await archives.database.fetchManifests(of: archives.vault).count == 2)
        }

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))
        try await archives.engine.deleteArchive(manifest: archives.kept)
        #expect(!archives.exists(archives.sharedBlob))
    }

    /// Archives a ComfyUI model, which keeps no files outside its archive's folder.
    private func archiveComfyUIModel(in sandbox: SyntheticSandbox, with engine: TransferEngine) async throws -> ArchiveManifest {
        try sandbox.createComfyUIFixtures()
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first { $0.providerId == .comfyUI })
        return try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
    }

    @Test("Deleting an archive that isn't from Ollama fails too if the share is not mounted, and works once it is back", arguments: MissingShare.allCases)
    private func deletingArchiveNeedsMountedShare(missing: MissingShare) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: database)
        let manifest = try await archiveComfyUIModel(in: sandbox, with: engine)

        try await missing.whileDisconnected(vault, in: sandbox) { () async throws in
            let error = await #expect(throws: VaultStoreError.self) { try await engine.deleteArchive(manifest: manifest) }
            guard case .vaultNotMounted(vault.rootURL.path)? = error else {
                Issue.record("Expected vaultNotMounted, got \(String(describing: error))")
                return
            }
            #expect(try await database.fetchManifests(of: vault).map(\.archiveId) == [manifest.archiveId])
            #expect(try await !database.fetchAuditLog().contains { $0.action == "delete_archive" })
        }
        #expect(try vault.loadAllManifests().map(\.archiveId) == [manifest.archiveId])

        try await engine.deleteArchive(manifest: manifest)
        #expect(!FileManager.default.fileExists(atPath: vault.archiveDirectoryURL(for: manifest).path))
        #expect(try vault.loadAllManifests().isEmpty)
        #expect(try await database.fetchManifests(of: vault).isEmpty)
        #expect(try await database.fetchAuditLog().first { $0.action == "delete_archive" }?.status == "completed")
    }

    @Test("Deleting an archive that another computer already deleted takes it off this Mac's list")
    func deletingArchiveThatIsAlreadyGone() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: database)
        let manifest = try await archiveComfyUIModel(in: sandbox, with: engine)
        try FileManager.default.removeItem(at: vault.archiveDirectoryURL(for: manifest))
        try FileManager.default.removeItem(at: vault.indexFileURL(for: manifest.archiveId))

        try await engine.deleteArchive(manifest: manifest)
        #expect(try await database.fetchManifests(of: vault).isEmpty)
    }

    @Test("Deleting an Ollama archive finishes if the share disconnects once its folder is gone")
    func deletingOllamaArchiveFinishesIfShareDisconnects() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        try fm.removeItem(at: archives.vault.indexRootURL)
        try fm.removeItem(at: archives.vault.metadataURL)
        // Only `archives/` still shows that the vault is there. Deleting it as the archive's folder hides the vault, just
        // like a share that disconnects at that point.
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(archives.deleted))
        var fields = try #require(encoded as? [String: Any])
        fields["archiveFolderRelativePath"] = "archives"
        let manifest = try JSONDecoder().decode(ArchiveManifest.self, from: JSONSerialization.data(withJSONObject: fields))

        try await archives.engine.deleteArchive(manifest: manifest)
        #expect(!archives.exists(archives.vault.archivesRootURL))
        #expect(archives.exists(archives.sharedBlob))
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])
    }

    /// Runs `action` before an archive folder is moved into `.staging/`, or hidden, or moved back, and `beforeDeleteLink`
    /// before the link that was in its place is deleted.
    private struct ArchiveMoveHook: TransferFaultHook {
        let action: @Sendable (_ isMoveBack: Bool) throws -> Void
        var beforeDeleteLink: @Sendable (_ hidden: URL) throws -> Void = { _ in }

        func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {}
        func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
        func beforeMoveArchiveFolder(from source: URL, to destination: URL) async throws {
            try action(source.deletingLastPathComponent().lastPathComponent == ".staging" || source.lastPathComponent.hasPrefix("."))
        }
        func beforeDeleteLink(at url: URL) async throws { try beforeDeleteLink(url) }
    }

    /// Deletes `archives.deleted` while another computer puts `archives.kept`, which the index doesn't list, in its folder
    /// right after the app checked it. `beforeMoveBack` runs before the app moves that folder back.
    private func deleteArchiveWhileFolderIsReplaced(
        _ archives: OllamaArchives,
        beforeMoveBack: @escaping @Sendable (_ folder: URL) throws -> Void = { _ in }
    ) async throws {
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.deleted)
        let replacement = vault.archiveDirectoryURL(for: archives.kept)
        let movedAside = archives.sandbox.baseURL.appendingPathComponent("moved-aside")
        try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.kept.archiveId))
        let hook = ArchiveMoveHook { isMoveBack in
            if isMoveBack { return try beforeMoveBack(folder) }
            try FileManager.default.moveItem(at: folder, to: movedAside)
            try FileManager.default.moveItem(at: replacement, to: folder)
        }
        let engine = TransferEngine(vault: vault, database: archives.database, faultHook: hook)
        try await engine.deleteArchive(manifest: archives.deleted)
    }

    /// Puts `archives.kept` back where its manifest says it is, and checks that it can be restored.
    private func expectKeptArchiveRestores(_ archives: OllamaArchives, from folder: URL) async throws {
        try FileManager.default.moveItem(at: folder, to: archives.vault.archiveDirectoryURL(for: archives.kept))
        let restored = try await archives.engine.restore(manifest: archives.kept, options: testOptions(home: archives.sandbox.homeURL))
        #expect(FileManager.default.fileExists(atPath: restored))
    }

    @Test("Deleting an archive keeps a different one that is put in its folder during the deletion", arguments: [false, true])
    func deletingArchiveKeepsArchiveThatReplacesIt(isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault

        try await deleteArchiveWhileFolderIsReplaced(archives)
        #expect(try vault.loadAllManifests().isEmpty)
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))
        try await expectKeptArchiveRestores(archives, from: vault.archiveDirectoryURL(for: archives.deleted))
    }

    @Test("Deleting an archive deletes nothing if its folder is replaced by one whose manifest is still to come")
    func deletingArchiveKeepsUnfinishedFolderThatReplacesIt() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.deleted)
        try FileManager.default.removeItem(
            at: vault.archiveDirectoryURL(for: archives.kept).appendingPathComponent("archive-manifest.json")
        )
        let partialFile = vault.archiveDirectoryURL(for: archives.kept).appendingPathComponent("partial")
        try Data("partial".utf8).write(to: partialFile)

        let error = await #expect(throws: TransferError.self) { try await deleteArchiveWhileFolderIsReplaced(archives) }
        #expect(error?.localizedDescription.contains(archives.deleted.archiveFolderRelativePath) == true)
        #expect(archives.exists(folder.appendingPathComponent("partial")))
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.deleted.archiveId])
        #expect(archives.exists(archives.sharedBlob) && archives.exists(archives.unsharedBlob))
    }

    @Test("An archive that a deletion couldn't move back from .staging stays there with its shared files", arguments: [false, true], [false, true])
    func archiveLeftInStagingIsKept(isInterrupted: Bool, isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault

        let error = await #expect(throws: TransferError.self) {
            try await deleteArchiveWhileFolderIsReplaced(archives) { folder in
                if isInterrupted { throw CancellationError() }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }
        let left = try #require(vault.listStaleStagingEntries().first)
        #expect(left.folder == (isOnOtherDisk ? "archives/ollama/." : ".staging/") + left.jobId)
        #expect(error?.localizedDescription.contains(left.folder) == true)
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.deleted.archiveId])

        // Transfers says where it belongs instead of offering to discard it, and the cleanup of staging folders keeps it.
        #expect(left.kind == .archiveToKeep(archiveFolder: archives.kept.archiveFolderRelativePath, problem: nil))
        #expect(!left.canBeDiscarded)
        #expect(left.heading == "Archive to move back")
        #expect(left.note == "\(left.folder) may hold an archive that is still needed. It was moved there while an archive was being "
            + "deleted. To use it again, move it to \(archives.kept.archiveFolderRelativePath) on the share.")
        let refusal = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(left) }
        #expect(refusal?.localizedDescription.contains(left.folder) == true)
        #expect(refusal?.localizedDescription.contains(archives.kept.archiveFolderRelativePath) == true)

        // Deleting the other archive for good keeps the files that this one needs.
        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(try vault.loadAllManifests().isEmpty)
        #expect(archives.exists(archives.sharedBlob))
        #expect(!archives.exists(archives.unsharedBlob))
        try await expectKeptArchiveRestores(archives, from: left.url)
    }

    @Test("An archive that is moved back from .staging while archives are being read isn't overlooked", arguments: [false, true], [false, true])
    func archiveMovedBackDuringScanIsFound(isReplacedMeanwhile: Bool, isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault
        let fm = FileManager.default
        let folder = vault.archiveDirectoryURL(for: archives.kept)
        let staged = try vault.moveToStaging(folder, deleting: archives.deleted.archiveId)
        try fm.removeItem(at: vault.indexFileURL(for: archives.kept.archiveId))
        if isReplacedMeanwhile { try fm.copyItem(at: vault.archiveDirectoryURL(for: archives.deleted), to: folder) }

        let found = try vault.everyArchive(index: vault.loadManifestIndex()) {
            if isReplacedMeanwhile { try fm.removeItem(at: folder) }
            try fm.moveItem(at: staged, to: folder)
        }
        let kept = found.filter { $0.manifest.archiveId == archives.kept.archiveId }
        #expect(kept.map(\.unlistedFolder) == [archives.kept.archiveFolderRelativePath])
    }

    @Test("An archive that a deletion moved and the index lists isn't reported as missing from the index", arguments: [false, true])
    func listedArchiveInStagingIsListedOnce(isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault
        _ = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId)

        let found = try vault.everyArchive(index: vault.loadManifestIndex())
        #expect(Set(found.map(\.manifest.archiveId)) == [archives.deleted.archiveId, archives.kept.archiveId])
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.unlistedFolder == nil && $0.differentManifests.isEmpty })
    }

    @Test("An archive is counted once if its manifests spell its folder path differently", arguments: [
        "archives/ollama/./NAME", "archives/ollama/../ollama/NAME",
        "scratch/\u{301}/../../archives/ollama/NAME", // The accent and the slash before it are one `Character`.
    ], [false, true])
    func otherSpellingOfFolderIsCountedOnce(spelling: String, isInStaging: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.kept)
        try setJSONField(
            "archiveFolderRelativePath", to: spelling.replacingOccurrences(of: "NAME", with: folder.lastPathComponent),
            in: vault.indexFileURL(for: archives.kept.archiveId)
        )
        try FileManager.default.createDirectory(atPath: vault.rootURL.path + "/scratch/\u{301}", withIntermediateDirectories: true)
        if isInStaging { _ = try vault.moveToStaging(folder, deleting: archives.deleted.archiveId) }

        let found = try vault.everyArchive(index: vault.loadManifestIndex())
        #expect(found.count == 2)
        #expect(found.allSatisfy { $0.unlistedFolder == nil && $0.differentManifests.isEmpty })
        #expect(try vault.ollamaArchiveBlobRefCounts()[archives.sharedBlob.lastPathComponent] == 2)
    }

    @Test("An archive whose index entry has its folder path in another case is counted once only if the share ignores case", arguments: [false, true], [false, true])
    func otherCaseOfFolderIsCountedOnce(isCaseSensitive: Bool, isInStaging: Bool) async throws {
        let volume = isCaseSensitive ? try CaseSensitiveVolume() : nil
        defer { volume?.cleanup() }
        let archives = if let volume {
            try await OllamaArchives(in: volume.url, options: testOptions)
        } else {
            try await OllamaArchives(options: testOptions)
        }
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let folder = archives.kept.archiveFolderRelativePath
        let ignoresCase = archives.exists(vault.rootURL.appendingPathComponent("INDEX")) // The Mac's own volume may not.
        try setJSONField("archiveFolderRelativePath", to: folder.uppercased(), in: vault.indexFileURL(for: archives.kept.archiveId))
        if isInStaging { _ = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId) }

        let found = try vault.everyArchive(index: vault.loadManifestIndex())
        #expect(found.count == (ignoresCase ? 2 : 3))
        #expect(found.filter { $0.unlistedFolder != nil }.count == (ignoresCase ? 0 : 1))
        #expect(found.allSatisfy { $0.differentManifests.isEmpty })
        #expect(try vault.ollamaArchiveBlobRefCounts()[archives.sharedBlob.lastPathComponent] == (ignoresCase ? 2 : 3))
    }

    @Test("An index entry in another case doesn't name an archive on a volume in the vault where case matters")
    func otherCaseOnNestedVolumeIsAnotherPlace() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.kept), name = folder.lastPathComponent
        let aside = archives.sandbox.homeURL.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: folder.deletingLastPathComponent(), to: aside)
        let volume = try CaseSensitiveVolume(at: folder.deletingLastPathComponent())
        defer { volume.cleanup() }
        try FileManager.default.copyItem(at: aside.appendingPathComponent(name), to: folder)
        try setJSONField(
            "archiveFolderRelativePath", to: "archives/ollama/\(name.uppercased())", in: vault.indexFileURL(for: archives.kept.archiveId)
        )

        let found = try vault.everyArchive(index: vault.loadManifestIndex())
        #expect(found.compactMap(\.unlistedFolder) == [archives.kept.archiveFolderRelativePath])
    }

    @Test("A link whose name differs from the archive's folder only in case isn't the same place")
    func linkInOtherCaseIsAnotherPlace() async throws {
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        let archives = try await OllamaArchives(in: volume.url, options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.kept)
        let link = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent.uppercased())
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: folder.lastPathComponent)
        try setJSONField(
            "archiveFolderRelativePath", to: "archives/ollama/\(link.lastPathComponent)", in: vault.indexFileURL(for: archives.kept.archiveId)
        )

        // Deleting the archive in the index would only remove the link.
        let found = try vault.everyArchive(index: vault.loadManifestIndex())
        #expect(found.compactMap(\.unlistedFolder) == [archives.kept.archiveFolderRelativePath])
    }

    enum StagedFolder: CaseIterable {
        case holdsAnotherArchive, hasNoManifest, hasDamagedManifest, hasNoArchiveId, isFromNewerVersion, isStillListed, isListedWithoutPlace

        var isListed: Bool { self == .isStillListed || self == .isListedWithoutPlace }
        var tellsItsArchive: Bool { ![.hasNoManifest, .hasDamagedManifest, .hasNoArchiveId].contains(self) }
        var tellsItsPlace: Bool { ![.hasNoManifest, .hasDamagedManifest, .isListedWithoutPlace].contains(self) }
    }

    @Test("Cleaning up .staging keeps a folder that may hold an archive that is still needed", arguments: StagedFolder.allCases, [false, true])
    func stagingCleanupKeepsNeededArchive(staged state: StagedFolder, inOtherCase: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let archive = state.isListed ? archives.deleted : archives.kept
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archive), deleting: archives.deleted.archiveId)
        let manifest = staged.appendingPathComponent("archive-manifest.json")
        switch state {
        case .hasNoManifest: try FileManager.default.removeItem(at: manifest)
        case .hasDamagedManifest: try Data("{".utf8).write(to: manifest)
        case .hasNoArchiveId: try setJSONField("archiveId", to: NSNull(), in: manifest)
        case .isFromNewerVersion: try setJSONField("providerId", to: "a-new-provider", in: manifest)
        case .isListedWithoutPlace: try setJSONField("archiveFolderRelativePath", to: NSNull(), in: manifest)
        case .holdsAnotherArchive, .isStillListed: break
        }
        if !state.isListed { try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.deleted.archiveId)) }

        // On a volume where case matters, a name in another case leads nowhere, and there is no error.
        let name = staged.lastPathComponent
        let jobId = inOtherCase ? name.replacingOccurrences(of: "-deleting-", with: "-DELETING-") : name
        if archives.exists(vault.stagingDirectoryURL(for: jobId)) {
            #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(jobId: jobId) }
        }
        #expect(archives.exists(staged))
        let left = try #require(vault.listStaleStagingEntries().first)
        #expect(!left.canBeDiscarded)
        let place = state.tellsItsPlace ? archive.archiveFolderRelativePath : "its folder in archives"
        if state.tellsItsArchive {
            #expect(left.heading == "Archive to move back")
            #expect(left.note?.hasSuffix(" move it to \(place) on the share.") == true)
        } else {
            #expect(left.heading == "Archive that may still be needed")
            let parts = left.note?.components(separatedBy: " move it to \(place) on the share. The app can't tell whether it's needed: ")
            #expect(parts?.count == 2)
            #expect(parts?.last?.contains("archive-manifest.json") == true)
        }
    }

    @Test("An archive in .staging isn't to be moved to a place outside archives/, whatever its manifest says")
    func stagedArchiveIsNotSentOutsideArchives() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId)
        let ignoresCase = archives.exists(vault.rootURL.appendingPathComponent("ARCHIVES"))
        for (place, shown) in [
            ("Archives/ollama/a", ignoresCase ? "Archives/ollama/a" : nil),
            ("index", nil), ("archives", nil), ("../other-share/a", nil), ("archives/ollama/../../index/a", nil),
            ("archives/ollama/../ollama/a", nil), ("./archives//ollama/a", "./archives//ollama/a"),
        ] as [(String, String?)] {
            try setJSONField("archiveFolderRelativePath", to: place, in: staged.appendingPathComponent("archive-manifest.json"))
            let left = try #require(vault.listStaleStagingEntries().first)
            #expect(left.kind == .archiveToKeep(archiveFolder: shown, problem: nil))
            let error = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(left) }
            for message in [left.note, error?.localizedDescription] {
                #expect(message?.hasSuffix(" move it to \(shown ?? "its folder in archives") on the share.") == true)
            }
        }
    }

    @Test("Transfers says why it can't tell whether an archive in .staging is needed if its manifest can't be opened")
    func stagedArchiveWithClosedManifestIsShown() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: staged.appendingPathComponent("archive-manifest.json").path)

        let left = try #require(vault.listStaleStagingEntries().first)
        let refusal = try #require(#expect(throws: (any Error).self) { try vault.removeStagingEntry(left) })
        #expect(left.kind == .archiveToKeep(archiveFolder: nil, problem: MessageText.message(of: refusal)))
        #expect(!left.canBeDiscarded)
        #expect(left.heading == "Archive that may still be needed")
        #expect(left.note?.hasSuffix(" The app can't tell whether it's needed: \(MessageText.message(of: refusal))") == true)
    }

    @Test("What the app says about an archive in .staging escapes the folder name from its manifest")
    func stagedArchiveErrorEscapesFolderName() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId)
        try setJSONField(
            "archiveFolderRelativePath", to: "archives/ollama/a\nb\u{202E}", in: staged.appendingPathComponent("archive-manifest.json")
        )

        let note = try #require(vault.listStaleStagingEntries().first?.note)
        let error = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(jobId: staged.lastPathComponent) }
        for message in [note, error?.localizedDescription] {
            #expect(message?.contains(#"archives/ollama/a\nb\u{202E} on"#) == true)
        }
    }

    @Test("A transfer whose job ID looks like a deletion's can be cleaned up, and doesn't stop archives from being read")
    func transferNamedLikeDeletionIsCleanedUp() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = vault.stagingDirectoryURL(for: "retry-deleting-cache")
        try FileManager.default.createDirectory(at: staged.appendingPathComponent("payload"), withIntermediateDirectories: true)

        #expect(try vault.everyArchive(index: vault.loadManifestIndex()).count == 2)
        try vault.removeStagingEntry(jobId: staged.lastPathComponent)
        #expect(!archives.exists(staged))
    }

    @Test("What an interrupted deletion leaves of an archive can be cleaned up, and keeps no shared files", arguments: [false, true], [false, true])
    func leftoverOfDeletedArchiveIsCleanedUp(isPartlyDeleted: Bool, isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault
        var staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
        try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.deleted.archiveId))
        if isPartlyDeleted {
            staged = try vault.markAsDeleted(staged)
            try FileManager.default.removeItem(at: staged.appendingPathComponent("archive-manifest.json"))
        }

        #expect(try vault.ollamaArchiveBlobRefCounts()[archives.sharedBlob.lastPathComponent] == 1)
        let left = vault.listStaleStagingEntries()
        #expect(left.map(\.folder) == ["\(isOnOtherDisk ? "archives/ollama" : ".staging")/\(staged.lastPathComponent)"])
        #expect(left.map(\.kind) == [.restOfDeletedArchive])
        #expect(left.map(\.canBeDiscarded) == [true])
        #expect(left.map(\.note) == [nil])
        #expect(left.first?.heading == left.first.map { "Rest of deleted archive \($0.jobId.prefix(8))…" })
        try vault.removeStagingEntry(#require(left.first))
        #expect(!archives.exists(staged))
        #expect(try archives.hiddenNames().isEmpty)
    }

    @Test("Discarding an unmarked deleted archive that fails halfway leaves a folder that can still be deleted", arguments: [true, false])
    func discardingUnmarkedDeletedArchiveHalfwayCanBeFinished(discardAgain: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
        try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.deleted.archiveId))
        try setPayloadLocked(true, in: staged)
        defer { try? setPayloadLocked(false, in: staged) }

        #expect(throws: (any Error).self) { try vault.removeStagingEntry(jobId: staged.lastPathComponent) }
        #expect(!archives.exists(staged))
        let left = try #require(vault.listStaleStagingEntries().first)
        defer { try? setPayloadLocked(false, in: left.url) }
        #expect(left.jobId != staged.lastPathComponent)
        #expect(left.kind == .restOfDeletedArchive)
        // Ensure the manifest is absent regardless of directory removal order.
        try? FileManager.default.removeItem(at: left.url.appendingPathComponent("archive-manifest.json"))
        #expect(vault.listStaleStagingEntries().map(\.kind) == [.restOfDeletedArchive])
        #expect(try vault.everyArchive(index: vault.loadManifestIndex()).map(\.manifest.archiveId) == [archives.kept.archiveId])
        #expect(try vault.ollamaArchiveBlobRefCounts()[archives.sharedBlob.lastPathComponent] == 1)

        try setPayloadLocked(false, in: left.url)
        if discardAgain {
            try vault.removeStagingEntry(jobId: left.jobId)
        } else {
            vault.retryUnfinishedDeletions()
        }
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    @Test("Discarding an unmarked deleted archive keeps its manifest if .staging can't be renamed in")
    func discardingUnmarkedDeletedArchiveKeepsManifestWhenStagingIsReadOnly() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
        try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.deleted.archiveId))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vault.stagingRootURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vault.stagingRootURL.path) }

        #expect(throws: (any Error).self) { try vault.removeStagingEntry(jobId: staged.lastPathComponent) }
        #expect(archives.exists(staged.appendingPathComponent("archive-manifest.json")))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vault.stagingRootURL.path)
        try vault.removeStagingEntry(jobId: staged.lastPathComponent)
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    /// Whether the files in an archive's payload can be deleted. Its folder can be moved either way.
    private func setPayloadLocked(_ isLocked: Bool, in folder: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: folder.appendingPathComponent("payload").path
        )
    }

    @Test("Files of a deleted archive that couldn't be deleted are reported, and deleted when another archive is", arguments: [false, true])
    func partlyDeletedArchiveIsFinishedByNextDeletion(isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault
        try setPayloadLocked(true, in: vault.archiveDirectoryURL(for: archives.deleted))

        let error = await #expect(throws: (any Error).self) { try await archives.engine.deleteArchive(manifest: archives.deleted) }
        let left = try #require(vault.listStaleStagingEntries().first)
        defer { try? setPayloadLocked(false, in: left.url) }
        #expect(left.folder == (isOnOtherDisk ? "archives/ollama/." : ".staging/") + left.jobId)
        #expect(error?.localizedDescription.contains(left.folder) == true)
        let audit = try await archives.database.fetchAuditLog().filter { $0.action == "delete_archive" }
        #expect(audit.map(\.status) == ["failed"])
        #expect(audit.first?.detail == error?.localizedDescription)

        // It isn't offered as an archive any more, and the files in `ollama-blobs/` that only it used are gone.
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))

        try setPayloadLocked(false, in: left.url)
        try await archives.engine.deleteArchive(manifest: archives.kept)
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(!archives.exists(archives.sharedBlob))
    }

    @Test("What is left of a deleted archive doesn't stop another one from being deleted")
    func leftoverDoesNotStopNextDeletion() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        try setPayloadLocked(true, in: vault.archiveDirectoryURL(for: archives.deleted))
        _ = try? await archives.engine.deleteArchive(manifest: archives.deleted)
        let left = try #require(vault.listStaleStagingEntries().first)
        defer { try? setPayloadLocked(false, in: left.url) }

        try await archives.engine.deleteArchive(manifest: archives.kept)
        #expect(vault.listStaleStagingEntries().map(\.jobId) == [left.jobId])
        #expect(try vault.loadAllManifests().isEmpty)
        #expect(try archives.blobNames().isEmpty)
    }

    @Test("Only a folder that a deletion named is deleted without asking, not a transfer's or an archive that must be kept")
    func otherStagingFoldersAreNotDeleted() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let transfer = vault.stagingDirectoryURL(for: "my-model-deleted")
        try FileManager.default.createDirectory(at: transfer, withIntermediateDirectories: true)
        let keptFolder = vault.archiveDirectoryURL(for: archives.kept)
        let staged = try vault.moveToStaging(keptFolder, deleting: archives.deleted.archiveId)
        let leftover = try vault.markAsDeleted(vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId))
        let shown = Dictionary(uniqueKeysWithValues: vault.listStaleStagingEntries().map { ($0.jobId, $0) })
        #expect(shown.mapValues(\.kind) == [
            transfer.lastPathComponent: .unfinishedTransfer,
            staged.lastPathComponent: .archiveToKeep(archiveFolder: archives.kept.archiveFolderRelativePath, problem: nil),
            leftover.lastPathComponent: .restOfDeletedArchive,
        ])
        #expect(shown[transfer.lastPathComponent]?.canBeDiscarded == true)
        #expect(shown[transfer.lastPathComponent]?.heading == "Job my-model…")
        #expect(shown[transfer.lastPathComponent]?.note == nil)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(leftover))
        #expect(archives.exists(transfer))
        #expect(archives.exists(staged))
    }

    @Test("A deletion that stopped before the archive's folder was marked as deleted is finished by the next one", arguments: [false, true])
    func deletionThatStoppedBeforeMarkingIsFinished(isOnOtherDisk: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = isOnOtherDisk ? try archives.moveToOtherDisk() : nil
        defer { disk?.cleanup() }
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.deleted)
        let staged = try vault.moveToStaging(folder, deleting: archives.deleted.archiveId)
        func shownKinds() -> [StaleStagingEntry.Kind] { vault.listStaleStagingEntries().map(\.kind) }

        // While the index lists the archive, it may still be needed.
        vault.retryUnfinishedDeletions()
        #expect(archives.exists(staged))
        #expect(shownKinds() == [.archiveToKeep(archiveFolder: archives.deleted.archiveFolderRelativePath, problem: nil)])

        try FileManager.default.removeItem(at: vault.indexFileURL(for: archives.deleted.archiveId))
        #expect(shownKinds() == [.restOfDeletedArchive])
        try await archives.engine.deleteArchive(manifest: archives.kept)
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    @Test("An interrupted deletion isn't finished while a file in the index, whatever its name, may list the archive")
    func archiveListedUnderAnotherFileNameIsKept() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let vault = archives.vault
        let archiveId = archives.deleted.archiveId
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archiveId)
        let renamed = vault.indexRootURL.appendingPathComponent("recovered.json")
        try fm.moveItem(at: vault.indexFileURL(for: archiveId), to: renamed)
        #expect(try vault.loadAllManifests().contains { $0.archiveId == archiveId })

        func expectKept(canTell: Bool) throws {
            vault.retryUnfinishedDeletions()
            let refusal = try #require(#expect(throws: VaultStoreError.self) {
                try vault.removeStagingEntry(jobId: staged.lastPathComponent)
            })
            #expect(vault.listStaleStagingEntries().map(\.kind) == [.archiveToKeep(
                archiveFolder: archives.deleted.archiveFolderRelativePath, problem: canTell ? nil : refusal.localizedDescription
            )])
            #expect(archives.exists(staged.appendingPathComponent("payload")))
        }
        try expectKept(canTell: true)

        // A file that can't be read might list it.
        try Data("{".utf8).write(to: renamed)
        try expectKept(canTell: false)

        try fm.removeItem(at: renamed)
        vault.retryUnfinishedDeletions()
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    @Test("A folder in .staging counts as deleted by another computer only while the share is connected")
    func disconnectedShareIsNotADeletion() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let staged = try vault.markAsDeleted(
            vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
        )
        let parent = vault.parentIdentity(of: staged)
        #expect(!vault.wasDeletedElsewhere(staged, from: parent))

        let unmounted = archives.sandbox.baseURL.appendingPathComponent("unmounted")
        try FileManager.default.moveItem(at: vault.rootURL, to: unmounted)
        #expect(!vault.wasDeletedElsewhere(staged, from: parent))

        try FileManager.default.moveItem(at: unmounted, to: vault.rootURL)
        try FileManager.default.removeItem(at: staged)
        #expect(vault.wasDeletedElsewhere(staged, from: parent))
    }

    @Test("The error about a partly deleted Ollama archive says so if its shared files were kept")
    func partlyDeletedArchiveErrorMentionsKeptBlobs() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        try setPayloadLocked(true, in: vault.archiveDirectoryURL(for: archives.deleted))
        try Data("{".utf8).write(to: vault.archiveDirectoryURL(for: archives.kept).appendingPathComponent("archive-manifest.json"))

        let error = await #expect(throws: TransferError.self) { try await archives.engine.deleteArchive(manifest: archives.deleted) }
        let left = try #require(vault.listStaleStagingEntries().first)
        defer { try? setPayloadLocked(false, in: left.url) }
        #expect(error?.localizedDescription.contains("ollama-blobs/ were kept") == true)
        #expect(archives.exists(archives.unsharedBlob))
        let audit = try await archives.database.fetchAuditLog().filter { $0.action == "delete_archive" }
        #expect(audit.map(\.detail) == [error?.localizedDescription])
    }

    @Test("Only the folder directly in .staging tells whether a job ID is reserved for deletions")
    func jobIdIsReservedByItsFirstFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.createComfyUIFixtures()
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let marked = "\(UUID().uuidString)-deleted"
        try vault.ensureInitialized()
        #expect(vault.isReservedForDeletions(jobId: "batch/../\(marked)")) // There is no `batch` yet.
        let fm = FileManager.default
        try fm.createDirectory(at: vault.stagingDirectoryURL(for: "batch"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: vault.stagingDirectoryURL(for: "link").path, withDestinationPath: ".")
        try fm.createDirectory(at: vault.stagingDirectoryURL(for: "\(marked)/payload"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: vault.stagingDirectoryURL(for: "resume").path, withDestinationPath: "\(marked)/payload")
        let markedLink = "\(UUID().uuidString)-deleted"
        try fm.createSymbolicLink(atPath: vault.stagingDirectoryURL(for: markedLink).path, withDestinationPath: "batch")
        for jobId in ["\(marked)/resume", "../.staging/\(marked)/resume", "batch/../\(marked)", "link/\(marked)/resume", "resume/batch", "\(markedLink)/batch"] {
            #expect(vault.isReservedForDeletions(jobId: jobId), "\(jobId)")
        }
        for jobId in ["batch/\(marked)/resume", "retry-deleting-cache", "../\(marked)", TransferEngine.resumeJobId(for: model), ""] {
            #expect(!vault.isReservedForDeletions(jobId: jobId), "\(jobId)")
        }
        // In another case, this only leads back to `.staging/` if the volume ignores case.
        let ignoresCase = fm.fileExists(atPath: vault.rootURL.appendingPathComponent(".STAGING").path)
        #expect(vault.isReservedForDeletions(jobId: "../.STAGING/\(marked)") == ignoresCase)
        // Where a deletion hides an archive on another disk. The transfer could create the provider's folder.
        #expect(vault.isReservedForDeletions(jobId: "../archives/ollama/.\(marked)/resume"))
        try fm.createDirectory(at: vault.archivesRootURL.appendingPathComponent("ollama"), withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o311], ofItemAtPath: vault.archivesRootURL.path) // It can't be listed.
        #expect(vault.isReservedForDeletions(jobId: "../archives/ollama/.\(marked)/resume"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vault.archivesRootURL.path)
        #expect(vault.isReservedForDeletions(jobId: "../archives/ollama/.\(marked)/resume"))
        #expect(!vault.isReservedForDeletions(jobId: "../archives/ollama/\(marked)/resume"))

        // The folders that the vault is in don't matter.
        let inMarkedFolder = VaultStore(rootURL: sandbox.baseURL.appendingPathComponent(".\(marked)/Vault"))
        try fm.createDirectory(at: inMarkedFolder.rootURL, withIntermediateDirectories: true)
        try inMarkedFolder.ensureInitialized()
        #expect(!inMarkedFolder.isReservedForDeletions(jobId: UUID().uuidString))
    }

    @Test("A transfer can't use a folder name in .staging that a deletion uses", arguments: [
        "ID-deleted", "./ID-deleted", "ID-DELETED", "ID-deleted/resume", "ID-deleting-A", "../.staging/ID-deleted",
    ])
    func transferCannotUseNameOfDeletedArchive(jobId: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.createComfyUIFixtures()
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))

        await #expect(throws: TransferError.self) {
            _ = try await engine.archive(
                model: model, options: testOptions(home: sandbox.homeURL),
                jobId: jobId.replacingOccurrences(of: "ID", with: UUID().uuidString)
            )
        }
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(FileManager.default.fileExists(atPath: model.fullPath))
    }

    @Test("An archive stays usable if its index entry can't be deleted")
    func archiveStaysUsableIfIndexEntryStays() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vault.indexRootURL.path)

        await #expect(throws: (any Error).self) { try await archives.engine.deleteArchive(manifest: archives.deleted) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vault.indexRootURL.path)
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(try await archives.engine.verifyArchive(manifest: archives.deleted).isHealthy)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    /// Moves the folder of `archives.deleted` out of `archives/` and leaves a link in its place. Returns the link and where
    /// the folder is now. Until something is at `target`, which the link leads to, the link is broken.
    private func replaceFolderWithLink(_ archives: OllamaArchives, to target: String) throws -> (link: URL, moved: URL) {
        let link = archives.vault.archiveDirectoryURL(for: archives.deleted)
        let moved = archives.sandbox.baseURL.appendingPathComponent("moved-archive")
        try FileManager.default.moveItem(at: link, to: moved)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        return (link, moved)
    }

    private func linkTarget(_ link: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
    }

    @Test("Deleting an archive whose folder is a broken link deletes the link and says where its files may be", arguments: ["/nonexistent/disk\nB", "../../gone"])
    func deletingArchiveDeletesBrokenLink(target: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let (link, moved) = try replaceFolderWithLink(archives, to: target)
        let warnings = Warnings()

        try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).count == 1)
        #expect(archives.exists(moved.appendingPathComponent("archive-manifest.json")))
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])
        #expect(vault.listStaleStagingEntries().isEmpty)
        // The other archives can be read again, so files that only this one used are deleted.
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))

        let shownTarget = target.replacingOccurrences(of: "\n", with: "\\n")
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.status == "completed")
        for text in [try #require(await warnings.messages.first), audit.detail] {
            #expect(text.contains(archives.deleted.archiveFolderRelativePath))
            #expect(text.contains("a link to \(shownTarget),"))
            #expect(text.contains("Only the link was deleted"))
        }

        try await archives.engine.deleteArchive(manifest: archives.kept, onWarning: { await warnings.append($0) })
        #expect(try archives.blobNames().isEmpty)
        #expect(await warnings.messages.count == 1)
    }

    /// The path to the folder that `replaceFolderWithLink` moves, for a link to it.
    private func targetOfWorkingLink(_ archives: OllamaArchives, isRelative: Bool) -> String {
        let base = archives.sandbox.baseURL
        guard isRelative else { return base.appendingPathComponent("moved-archive").path }
        let linkFolder = archives.vault.archiveDirectoryURL(for: archives.deleted).deletingLastPathComponent()
        return String(repeating: "../", count: linkFolder.pathComponents.count - base.pathComponents.count) + "moved-archive"
    }

    @Test("Deleting an archive whose folder is a working link deletes only the link and says where its files are", arguments: [false, true])
    func deletingArchiveDeletesWorkingLink(isRelative: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let (link, moved) = try replaceFolderWithLink(archives, to: targetOfWorkingLink(archives, isRelative: isRelative))
        #expect(try await archives.engine.verifyArchive(manifest: archives.deleted).isHealthy)
        let files = try fm.subpathsOfDirectory(atPath: moved.path)
        let warnings = Warnings()

        try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        #expect(try fm.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).count == 1)
        #expect(try fm.subpathsOfDirectory(atPath: moved.path) == files)
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])
        #expect(try fm.contentsOfDirectory(atPath: archives.vault.stagingRootURL.path).isEmpty)
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))

        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.status == "completed")
        #expect(await warnings.messages.count == 1)
        for text in [try #require(await warnings.messages.first), audit.detail] {
            #expect(text.contains(archives.deleted.archiveFolderRelativePath))
            // The full path, even if the link has a relative one.
            #expect(text.contains("a link to \(PathHelpers.canonicalFolder(moved).path)."))
            #expect(text.contains("Only the link was deleted"))
            #expect(!text.contains("can't be found"))
        }
    }

    @Test("A working link in place of an archive's folder stays if the archive can't be deleted", arguments: [false, true], [false, true])
    func workingLinkStaysIfArchiveIsNotDeleted(isRelative: Bool, isIndexLocked: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let target = targetOfWorkingLink(archives, isRelative: isRelative)
        let (link, _) = try replaceFolderWithLink(archives, to: target)
        let locked = isIndexLocked ? archives.vault.indexRootURL : link.deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let warnings = Warnings()

        await #expect(throws: (any Error).self) {
            try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        #expect(linkTarget(link) == target)
        #expect(try fm.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).count == 2)
        #expect(await warnings.messages.isEmpty)
        #expect(try archives.vault.loadAllManifests().count == 2)
        #expect(try await archives.engine.verifyArchive(manifest: archives.deleted).isHealthy)
    }

    @Test("Deleting an archive keeps a link in its place that leads to a different archive", arguments: [false, true])
    func linkToAnotherArchiveStays(isReplacedDuringDeletion: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let (link, moved) = try replaceFolderWithLink(archives, to: targetOfWorkingLink(archives, isRelative: true))
        let target = archives.vault.archiveDirectoryURL(for: archives.kept).lastPathComponent
        let replaceLink: @Sendable () throws -> Void = {
            let fm = FileManager.default
            // Only before the first move.
            guard try fm.destinationOfSymbolicLink(atPath: link.path) != target else { return }
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
        if !isReplacedDuringDeletion { try replaceLink() }
        let hook = ArchiveMoveHook { _ in if FileManager.default.fileExists(atPath: link.path) { try replaceLink() } }
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        #expect(linkTarget(link) == target)
        #expect(archives.exists(moved))
        #expect(await warnings.messages.isEmpty)
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try await engine.verifyArchive(manifest: archives.kept).isHealthy)
    }

    @Test("Deleting an archive deletes nothing if its folder is replaced by a link during the deletion, or a link by the folder", arguments: [false, true], [false, true])
    func deletingArchiveDeletesNothingIfFolderAndLinkAreSwapped(isLinkFirst: Bool, isRelative: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let folder = archives.vault.archiveDirectoryURL(for: archives.deleted)
        let moved = archives.sandbox.baseURL.appendingPathComponent("moved-archive")
        let target = targetOfWorkingLink(archives, isRelative: isRelative)
        if isLinkFirst { _ = try replaceFolderWithLink(archives, to: target) }
        let hook = ArchiveMoveHook { _ in
            // Only before the first move.
            let fm = FileManager.default
            guard fm.fileExists(atPath: folder.path) else { return }
            if isLinkFirst {
                try fm.removeItem(at: folder)
                try fm.moveItem(at: moved, to: folder)
            } else {
                try fm.moveItem(at: folder, to: moved)
                try fm.createSymbolicLink(atPath: folder.path, withDestinationPath: target)
            }
        }
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        let error = await #expect(throws: TransferError.self) {
            try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        #expect(error?.localizedDescription.contains("was replaced during the deletion") == true)
        #expect(await warnings.messages.isEmpty)
        #expect(linkTarget(folder) == (isLinkFirst ? nil : target))
        #expect(try fm.contentsOfDirectory(atPath: archives.vault.stagingRootURL.path).isEmpty)
        #expect(try archives.vault.loadAllManifests().count == 2)
        #expect(try await engine.verifyArchive(manifest: archives.deleted).isHealthy)
    }

    @Test("If an archive's working link can't be deleted, the message says so and where its files are", arguments: [false, true])
    func workingLinkThatCannotBeDeletedIsReported(isDiskDisconnected: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let (link, moved) = try replaceFolderWithLink(archives, to: targetOfWorkingLink(archives, isRelative: false))
        let movedPath = PathHelpers.canonicalFolder(moved).path
        let folder = link.deletingLastPathComponent()
        let hook = ArchiveMoveHook(action: { _ in }, beforeDeleteLink: { _ in
            let fm = FileManager.default
            if isDiskDisconnected { try fm.moveItem(at: moved, to: moved.appendingPathExtension("disconnected")) }
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        })
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let hidden = try #require(try fm.contentsOfDirectory(atPath: folder.path).first { $0.hasPrefix(".") })
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(await warnings.messages.count == 1)
        for text in [try #require(await warnings.messages.first), audit.detail] {
            #expect(text.contains("a link to \(movedPath)."))
            #expect(!text.contains("Only the link was deleted"))
            #expect(text.contains("The link couldn't be deleted."))
            #expect(text.contains("hidden as archives/ollama/\(hidden),"))
        }
        #expect(try archives.vault.loadEveryManifest().map(\.archiveId) == [archives.kept.archiveId])
    }

    @Test("If an archive's folder is a link to a folder without files, the message doesn't say that files are there", arguments: [nil, ".DS_Store", "weights.bin", "._backup/weights.bin"], [false, true])
    func linkToEmptyFolderIsReported(filePath: String?, isLinkLocked: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let (link, moved) = try replaceFolderWithLink(archives, to: targetOfWorkingLink(archives, isRelative: true))
        try fm.removeItem(at: moved)
        try fm.createDirectory(at: moved, withIntermediateDirectories: false)
        if let filePath {
            let file = moved.appendingPathComponent(filePath)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("file".utf8).write(to: file)
        }
        let folder = link.deletingLastPathComponent()
        let hook = ArchiveMoveHook(action: { _ in }, beforeDeleteLink: { _ in
            if isLinkLocked { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path) }
        })
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(archives.exists(moved))
        let isEmpty = filePath?.hasSuffix("weights.bin") != true
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(await warnings.messages.count == 1)
        for text in [try #require(await warnings.messages.first), audit.detail] {
            #expect(text.contains("a link to \(PathHelpers.canonicalFolder(moved).path)\(isEmpty ? ", which was an empty folder when it was checked." : ".")"))
            #expect(text.contains("The link couldn't be deleted.") == isLinkLocked)
            #expect(text.contains("Only the link was deleted") == !isLinkLocked)
            #expect(text.contains("if the archive's files are somewhere else") == (isEmpty && !isLinkLocked))
            #expect(text.contains("If the archive's files are somewhere else") == (isEmpty && isLinkLocked))
            #expect(text.contains("The files in the folder that it leads to were kept") == (!isEmpty && isLinkLocked))
            #expect(text.contains("the files in the folder that it led to are still there") == (!isEmpty && !isLinkLocked))
        }
    }

    @Test("Archiving a model again deletes its older archive's broken link and says where its files may be")
    func replacingArchiveDeletesBrokenLink() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let options = testOptions(home: archives.sandbox.homeURL)
        _ = try await archives.engine.restore(manifest: archives.deleted, options: options)
        let (link, _) = try replaceFolderWithLink(archives, to: "/nonexistent/disk")
        let model = try #require(await ProviderRegistry().scanAll(env: archives.sandbox.environment()).models.first {
            $0.id == archives.deleted.modelKey
        })
        let warnings = Warnings()

        let newer = try await archives.engine.archive(model: model, options: options, onWarning: { await warnings.append($0) })
        #expect(linkTarget(link) == nil)
        #expect(await warnings.messages.count == 1)
        #expect(await warnings.messages.first?.contains("/nonexistent/disk") == true)
        #expect(Set(try archives.vault.loadAllManifests().map(\.archiveId)) == [newer.archiveId, archives.kept.archiveId])
    }

    @Test("Deleting an archive deletes its broken link if the manifest writes the path in capitals")
    func deletingArchiveDeletesBrokenLinkNamedInCapitals() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let (link, _) = try replaceFolderWithLink(archives, to: "/nonexistent/disk")
        let manifest = archives.deleted.withArchiveFolder(archives.deleted.archiveFolderRelativePath.uppercased())
        let ignoresCase = archives.exists(archives.vault.rootURL.appendingPathComponent("ARCHIVES"))

        try await archives.engine.deleteArchive(manifest: manifest)
        #expect((linkTarget(link) == nil) == ignoresCase)
    }

    @Test("Where a deleted archive's files may be is reported even if the catalog can't be written")
    func brokenLinkIsReportedIfCatalogIsLocked() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        _ = try replaceFolderWithLink(archives, to: "/nonexistent/disk")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(archives.sandbox.dbURL.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, """
            CREATE TRIGGER refuse_delete BEFORE DELETE ON vault_manifests BEGIN SELECT RAISE(ABORT, 'refused'); END
            """, nil, nil, nil) == SQLITE_OK)
        let warnings = Warnings()

        await #expect(throws: (any Error).self) {
            try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        #expect(await warnings.messages.count == 1)
        #expect(await warnings.messages.first?.contains("a link to /nonexistent/disk,") == true)
    }

    @Test("Move Back says where an archive's files may be if their disk disconnects before the archive is deleted")
    func moveBackWarnsAboutBrokenLink() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.createComfyUIFixtures()
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first {
            $0.displayName == "flux1-dev-fp8.safetensors"
        })
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        let manifest = try await engine.archive(model: model, options: options)
        let link = vault.archiveDirectoryURL(for: manifest)
        let disk = sandbox.baseURL.appendingPathComponent("disk")
        let disconnected = sandbox.baseURL.appendingPathComponent("disconnected")
        try FileManager.default.moveItem(at: link, to: disk)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disk)
        let warnings = Warnings()

        options.restoreBehavior = .moveRemoveArchive
        let restored = try await engine.restore(manifest: manifest, options: options, onProgress: { progress in
            if progress.phase == .committing { try? FileManager.default.moveItem(at: disk, to: disconnected) }
        }, onWarning: { await warnings.append($0) })
        #expect(FileManager.default.fileExists(atPath: restored))
        #expect(linkTarget(link) == nil)
        #expect(await warnings.messages.count == 1)
        #expect(await warnings.messages.first?.contains("a link to \(disk.path),") == true)
    }

    private enum LinkChange: CaseIterable {
        case replacedByFolder, replacedByFile, diskIsConnected
    }

    @Test("Deleting an archive deletes nothing if its broken link is replaced or works again during the deletion", arguments: LinkChange.allCases)
    private func deletingArchiveDeletesNothingIfBrokenLinkChanges(change: LinkChange) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = archives.sandbox.baseURL.appendingPathComponent("disk")
        let (link, moved) = try replaceFolderWithLink(archives, to: disk.path)
        let hook = ArchiveMoveHook { _ in
            // Only before the first move.
            let fm = FileManager.default
            guard (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { return }
            if change != .diskIsConnected { try fm.removeItem(at: link) }
            switch change {
            case .replacedByFolder: try fm.moveItem(at: moved, to: link)
            case .replacedByFile: try Data("file".utf8).write(to: link)
            case .diskIsConnected: try fm.moveItem(at: moved, to: disk)
            }
        }
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        let error = await #expect(throws: TransferError.self) {
            try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        #expect(error?.localizedDescription.contains(archives.deleted.archiveFolderRelativePath) == true)
        #expect(error?.localizedDescription.contains("was replaced or works again now") == true)
        #expect(await warnings.messages.isEmpty)
        #expect(archives.exists(link))
        #expect(try archives.vault.loadAllManifests().count == 2)
        if change != .replacedByFile {
            #expect(try await engine.verifyArchive(manifest: archives.deleted).isHealthy)
        }
    }

    @Test("If what replaced a broken link can't be moved back, the error says where it is", arguments: ["archives", "\u{301}shelf"])
    func replacementOfBrokenLinkThatStaysHidden(archivesFolder: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let (link, _) = try replaceFolderWithLink(archives, to: "/nonexistent/disk")
        var manifest = archives.deleted
        if archivesFolder != "archives" {
            // Another name for `archives/`. Its accent is one character with the slash before it.
            try FileManager.default.createSymbolicLink(atPath: "\(archives.vault.rootURL.path)/\(archivesFolder)", withDestinationPath: "archives")
            manifest = manifest.withArchiveFolder(archivesFolder + manifest.archiveFolderRelativePath.dropFirst("archives".count))
        }
        let hook = ArchiveMoveHook { _ in
            // First replaces the link with a folder. Before that is moved back, puts another one there.
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        }
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)

        let error = await #expect(throws: TransferError.self) { try await engine.deleteArchive(manifest: manifest) }
        let hidden = try #require(try FileManager.default.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).first { $0.hasPrefix(".") })
        #expect(error?.localizedDescription.contains("it is now in \(archivesFolder)/ollama/\(hidden) on the share") == true)
        #expect(try archives.vault.loadManifestIndex().manifests.count == 2)
    }

    private enum LinkObstacle: CaseIterable {
        case folderIsLocked, shareIsDisconnected, folderIsUnmounted
    }

    @Test("If an archive's broken link can't be deleted, the message says so and gives its hidden name", arguments: LinkObstacle.allCases)
    private func brokenLinkThatCannotBeDeletedIsReported(obstacle: LinkObstacle) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let unmounted = archives.sandbox.baseURL.appendingPathComponent("unmounted")
        let (link, _) = try replaceFolderWithLink(archives, to: "/nonexistent/disk")
        let folder = link.deletingLastPathComponent()
        let disconnected = obstacle == .shareIsDisconnected ? archives.vault.rootURL : folder
        let hook = ArchiveMoveHook(action: { _ in }, beforeDeleteLink: { _ in
            let fm = FileManager.default
            if obstacle == .folderIsLocked { return try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path) }
            try fm.moveItem(at: disconnected, to: unmounted)
            // An empty folder can stay behind where a disk was mounted.
            if obstacle == .folderIsUnmounted { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        })
        let engine = TransferEngine(vault: archives.vault, database: archives.database, faultHook: hook)
        let warnings = Warnings()

        try await engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        if obstacle == .folderIsUnmounted { try fm.removeItem(at: folder) }
        if obstacle != .folderIsLocked { try fm.moveItem(at: unmounted, to: disconnected) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)

        let hiddenNames = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }
        #expect(hiddenNames.count == 1)
        let hidden = try #require(hiddenNames.first)
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.status == "completed")
        #expect(await warnings.messages.count == 1)
        for text in [try #require(await warnings.messages.first), audit.detail] {
            #expect(text.contains("a link to /nonexistent/disk,"))
            #expect(!text.contains("Only the link was deleted"))
            #expect(text.contains("The link couldn't be deleted."))
            #expect(text.contains("hidden as archives/ollama/\(hidden),"))
        }
        // The archive is still gone, and the hidden link doesn't keep the app from reading the other one.
        #expect(try await archives.database.fetchManifests(of: archives.vault).map(\.archiveId) == [archives.kept.archiveId])
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(archives.exists(archives.unsharedBlob) == (obstacle == .shareIsDisconnected))
        #expect(archives.exists(archives.sharedBlob))
    }

    @Test("Deleting an archive keeps a broken link that its manifest names but that isn't named after the archive", arguments: ["notes/last-export", "archives/ollama/last-export"])
    func deletingArchiveKeepsUnrelatedBrokenLink(path: String) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let original = archives.vault.archiveDirectoryURL(for: archives.deleted)
        let manifest = try archives.edit(archives.deleted) { $0["archiveFolderRelativePath"] = path }
        try fm.removeItem(at: original)
        let link = archives.vault.archiveDirectoryURL(for: manifest)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/disk")

        try await archives.engine.deleteArchive(manifest: manifest)
        #expect(linkTarget(link) == "/nonexistent/disk")
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
    }

    @Test("A broken link in place of an archive's folder stays if the archive can't be deleted", arguments: [false, true])
    func brokenLinkStaysIfArchiveIsNotDeleted(isIndexLocked: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let disk = archives.sandbox.baseURL.appendingPathComponent("disk")
        let (link, moved) = try replaceFolderWithLink(archives, to: disk.path)
        let locked = isIndexLocked ? archives.vault.indexRootURL : link.deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let warnings = Warnings()

        await #expect(throws: (any Error).self) {
            try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        #expect(linkTarget(link) == disk.path)
        #expect(try fm.contentsOfDirectory(atPath: link.deletingLastPathComponent().path).count == 2)
        #expect(await warnings.messages.isEmpty)
        #expect(try archives.vault.loadAllManifests().count == 2)
        #expect(try await archives.database.fetchManifests(of: archives.vault).count == 2)
        #expect(archives.exists(archives.unsharedBlob))

        // The archive works again once the disk is back.
        try fm.moveItem(at: moved, to: disk)
        #expect(try await archives.engine.verifyArchive(manifest: archives.deleted).isHealthy)
    }

    @Test("Deleting an archive deletes nothing if a folder above its own is a broken link", arguments: [
        (folder: "archives", isRelative: false), ("archives/ollama", false), ("archives/ollama", true),
    ])
    func archiveBehindBrokenLinkIsNotDeleted(linkedFolder: String, isRelative: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let link = archives.vault.rootURL.appendingPathComponent(linkedFolder)
        let disk = isRelative
            ? link.deletingLastPathComponent().appendingPathComponent("../disk\nB").standardizedFileURL
            : archives.sandbox.baseURL.appendingPathComponent("disk\nB")
        let target = isRelative ? "../disk\nB" : disk.path
        let disconnected = archives.sandbox.baseURL.appendingPathComponent("disconnected")
        try fm.moveItem(at: link, to: disconnected)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        let warnings = Warnings()

        let error = await #expect(throws: TransferError.self) {
            try await archives.engine.deleteArchive(manifest: archives.deleted, onWarning: { await warnings.append($0) })
        }
        let message = try #require(error?.localizedDescription)
        #expect(message.contains("was NOT deleted"))
        #expect(message.contains("\(linkedFolder) is a link to \(target.replacingOccurrences(of: "\n", with: "\\n")),"))
        #expect(await warnings.messages.isEmpty)
        // The other archive needs the link too.
        #expect(linkTarget(link) == target)
        #expect(try archives.vault.loadAllManifests().count == 2)
        #expect(try await archives.database.fetchManifests(of: archives.vault).count == 2)
        #expect(try await archives.database.fetchAuditLog().allSatisfy { $0.action != "delete_archive" })
        #expect(archives.exists(archives.unsharedBlob))

        // Once the disk is back, both archives work, and deleting one deletes its files.
        try fm.moveItem(at: disconnected, to: disk)
        #expect(try await archives.engine.verifyArchive(manifest: archives.kept).isHealthy)
        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(archives.vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))
        #expect(linkTarget(link) == target)
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
    }

    @Test("Deleting an Ollama archive deletes the files that only it used if a folder in the vault is a working link (MM-74)", arguments: [
        (folder: "archives", target: "../moved"), ("archives/ollama", "../../moved"), ("archives/ollama", "../.moved"),
        (".staging", "../moved"),
    ], [false, true])
    func blobsAreDeletedIfFolderIsWorkingLink(linked: (folder: String, target: String), isKeptArchiveListed: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let link = archives.vault.rootURL.appendingPathComponent(linked.folder)
        try fm.moveItem(atPath: link.path, toPath: link.deletingLastPathComponent().path + "/" + linked.target)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: linked.target)
        // Then only the manifest behind the link says which files the other archive needs.
        if !isKeptArchiveListed { try fm.removeItem(at: archives.vault.indexFileURL(for: archives.kept.archiveId)) }

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(archives.vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(Set(try archives.blobNames()) == Set(archives.kept.ollamaBlobNames))
        #expect(linkTarget(link) == linked.target)
        let left = try archives.vault.everyArchive(index: archives.vault.loadManifestIndex())
        #expect(left.map(\.manifest.archiveId) == [archives.kept.archiveId])
        // Relative to the vault, not where the link leads.
        #expect(left.map(\.unlistedFolder) == [isKeptArchiveListed ? nil : archives.kept.archiveFolderRelativePath])
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.status == "completed")
        #expect(!audit.detail.contains("ollama-blobs/"))
        #expect(try await archives.engine.verifyArchive(manifest: archives.kept).isHealthy)
    }

    @Test("An archive on another disk than the vault can be deleted (MM-75)", arguments: [
        (folder: "archives", isLink: true), ("archives/ollama", true), ("archives/ollama", false),
    ])
    func archiveOnOtherDiskIsDeleted(moved: (folder: String, isLink: Bool)) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = try archives.moveToOtherDisk(moved.folder, isLink: moved.isLink)
        defer { disk.cleanup() }
        let vault = archives.vault
        let link = vault.rootURL.appendingPathComponent(moved.folder)
        let target = linkTarget(link)
        // Otherwise, this tests nothing.
        #expect(rename(vault.archiveDirectoryURL(for: archives.deleted).path, vault.rootURL.path + "/test") == -1 && errno == EXDEV)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(try archives.hiddenNames().isEmpty)
        #expect(vault.listStaleStagingEntries().isEmpty)
        #expect(linkTarget(link) == target)
        #expect(Set(try archives.blobNames()) == Set(archives.kept.ollamaBlobNames))
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try await archives.engine.verifyArchive(manifest: archives.kept).isHealthy)
        let audit = try await archives.database.fetchAuditLog().filter { $0.action == "delete_archive" }
        #expect(audit.map(\.status) == ["completed"])
    }

    @Test("Move Back and archiving a model again delete the old archive if it's on another disk (MM-75)")
    func archiveOnOtherDiskIsReplacedAndMovedBack() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = try archives.moveToOtherDisk()
        defer { disk.cleanup() }
        let vault = archives.vault
        var options = testOptions(home: archives.sandbox.homeURL)
        _ = try await archives.engine.restore(manifest: archives.deleted, options: options)
        let model = try #require(await ProviderRegistry().scanAll(env: archives.sandbox.environment()).models.first {
            $0.id == archives.deleted.modelKey
        })
        let warnings = Warnings()

        let newer = try await archives.engine.archive(model: model, options: options, onWarning: { await warnings.append($0) })
        #expect(await warnings.messages.isEmpty)
        #expect(!archives.exists(vault.archiveDirectoryURL(for: archives.deleted)))
        #expect(Set(try vault.loadAllManifests().map(\.archiveId)) == [newer.archiveId, archives.kept.archiveId])

        options.restoreBehavior = .moveRemoveArchive
        let restored = try await archives.engine.restore(manifest: newer, options: options, onWarning: { await warnings.append($0) })
        #expect(archives.exists(URL(fileURLWithPath: restored)))
        #expect(await warnings.messages.isEmpty)
        #expect(!archives.exists(vault.archiveDirectoryURL(for: newer)))
        #expect(try vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
        #expect(try archives.hiddenNames().isEmpty)
    }

    @Test("An archive on another disk isn't moved if it isn't directly in a provider's folder, where an interrupted deletion is found")
    func archiveDeeperOnOtherDiskStays() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let disk = try archives.moveToOtherDisk()
        defer { disk.cleanup() }
        let fm = FileManager.default
        let folder = archives.vault.archiveDirectoryURL(for: archives.deleted)
        let deeper = "archives/ollama/old/\(folder.lastPathComponent)"
        let manifest = try archives.edit(archives.deleted) { $0["archiveFolderRelativePath"] = deeper }
        try fm.createDirectory(at: folder.deletingLastPathComponent().appendingPathComponent("old"), withIntermediateDirectories: false)
        try fm.moveItem(at: folder, to: archives.vault.rootURL.appendingPathComponent(deeper))

        let error = await #expect(throws: TransferError.self) { try await archives.engine.deleteArchive(manifest: manifest) }
        #expect(error?.localizedDescription.contains("was NOT deleted") == true)
        #expect(archives.exists(archives.vault.archiveDirectoryURL(for: manifest).appendingPathComponent("payload")))
        #expect(archives.exists(archives.vault.indexFileURL(for: manifest.archiveId)))
        #expect(archives.exists(archives.unsharedBlob))
    }

    @Test("Only hidden folders that a deletion named are listed and deleted in a provider's folder")
    func otherHiddenFoldersStay() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let vault = archives.vault
        let folder = vault.archiveDirectoryURL(for: archives.kept).deletingLastPathComponent()
        let others = [".snapshots", ".Trash-deleted", ".cache-deleting-old", ".\(UUID().uuidString)", ".\(UUID().uuidString)-deleted-link"]
        let fromDeletion = ".\(UUID().uuidString)-deleted"
        for name in others + [fromDeletion, "\(UUID().uuidString)-deleted"] {
            try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        try Data("file".utf8).write(to: folder.appendingPathComponent(".\(UUID().uuidString)-deleted"))

        #expect(vault.listStaleStagingEntries().map(\.folder) == ["archives/ollama/\(fromDeletion)"])
        let names = Set(try fm.contentsOfDirectory(atPath: folder.path))
        vault.retryUnfinishedDeletions()
        #expect(names.subtracting(try fm.contentsOfDirectory(atPath: folder.path)) == [fromDeletion])
    }

    @Test("What a deletion left on a disk that isn't connected counts neither as gone nor as readable")
    func leftoverOnDisconnectedDiskIsNotGone() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let vault = archives.vault
        let disk = try archives.moveToOtherDisk()
        defer { disk.cleanup() }
        let staged = try vault.moveToStaging(vault.archiveDirectoryURL(for: archives.kept), deleting: archives.deleted.archiveId)
        let parent = vault.parentIdentity(of: staged)
        let target = disk.url.appendingPathComponent("moved"), disconnected = disk.url.appendingPathComponent("disconnected")

        try fm.moveItem(at: target, to: disconnected)
        #expect(!vault.wasDeletedElsewhere(staged, from: parent))
        #expect(vault.listStaleStagingEntries().isEmpty)
        // It may hold any archive, so no shared file may be deleted now.
        #expect(throws: (any Error).self) { try vault.ollamaArchiveBlobRefCounts() }

        try fm.moveItem(at: disconnected, to: target)
        #expect(vault.listStaleStagingEntries().map(\.kind) == [
            .archiveToKeep(archiveFolder: archives.kept.archiveFolderRelativePath, problem: nil),
        ])
        #expect(try vault.ollamaArchiveBlobRefCounts()[archives.sharedBlob.lastPathComponent] == 2)
        try fm.removeItem(at: staged)
        #expect(vault.wasDeletedElsewhere(staged, from: parent))
    }

    @Test("What a deletion left on a disk that was mounted in the vault doesn't count as gone once the disk is disconnected")
    func leftoverOnUnmountedDiskIsNotGone() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let disk = try archives.moveToOtherDisk(isLink: false)
        let staged: URL, parent: FileIdentity?
        do {
            defer { disk.cleanup() }
            staged = try vault.markAsDeleted(
                vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
            )
            parent = vault.parentIdentity(of: staged)
            #expect(parent != nil)
        }

        // The folder that the disk was mounted on is still there.
        #expect(archives.exists(staged.deletingLastPathComponent()) && !archives.exists(staged))
        #expect(!vault.wasDeletedElsewhere(staged, from: parent))
        #expect(vault.parentIdentity(of: staged) == nil)
    }

    @Test("Discarding temp files fails if the share is not mounted, and works once it is back", arguments: MissingShare.allCases)
    private func discardingNeedsMountedShare(missing: MissingShare) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        try FileManager.default.createDirectory(at: vault.stagingDirectoryURL(for: "job"), withIntermediateDirectories: true)
        let entry = try #require(vault.listStaleStagingEntries().first)

        try await missing.whileDisconnected(vault, in: sandbox) {
            let error = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(entry) }
            guard case .vaultNotMounted(vault.rootURL.path)? = error else {
                Issue.record("Expected vaultNotMounted, got \(String(describing: error))")
                return
            }
        }

        #expect(vault.listStaleStagingEntries() == [entry])
        try vault.removeStagingEntry(entry)
        #expect(vault.listStaleStagingEntries().isEmpty)
        // As if another computer had discarded them first.
        try vault.removeStagingEntry(entry)
    }

    @Test("Discarding what a deletion left fails if its disk is disconnected, even if that leaves an empty folder", arguments: [true, false])
    func discardingLeftoverNeedsItsDisk(isLink: Bool) async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let vault = archives.vault
        let disk = try archives.moveToOtherDisk(isLink: isLink)
        let entry: StaleStagingEntry
        do {
            defer { disk.cleanup() }
            _ = try vault.markAsDeleted(
                vault.moveToStaging(vault.archiveDirectoryURL(for: archives.deleted), deleting: archives.deleted.archiveId)
            )
            entry = try #require(vault.listStaleStagingEntries().first)
        }

        #expect(archives.exists(vault.archivesURL(for: .ollama)) == !isLink)
        let error = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(entry) }
        guard case .stagingFolderNotFound(entry.folder)? = error else {
            Issue.record("Expected stagingFolderNotFound, got \(String(describing: error))")
            return
        }
    }

    @Test("Deleting an Ollama archive keeps every shared file if another provider's folder is a broken link")
    func blobsAreKeptIfAnotherProvidersFolderIsBrokenLink() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let link = archives.vault.archivesRootURL.appendingPathComponent("ollama-old")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/disk")
        let names = Set(try archives.blobNames())

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(Set(try archives.blobNames()) == names)
        let audit = try #require(try await archives.database.fetchAuditLog().first { $0.action == "delete_archive" })
        #expect(audit.detail.contains("ollama-blobs/"))
    }

    @Test("Deleting an archive whose folder is gone removes it from the index if the folder above it is a working link")
    func archiveWithoutFolderBehindWorkingLinkIsRemovedFromIndex() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let link = archives.vault.archiveDirectoryURL(for: archives.deleted).deletingLastPathComponent()
        let disk = archives.sandbox.baseURL.appendingPathComponent("disk")
        try FileManager.default.removeItem(at: archives.vault.archiveDirectoryURL(for: archives.deleted))
        try FileManager.default.moveItem(at: link, to: disk)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disk)

        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(linkTarget(link) == disk.path)
        #expect(try archives.vault.loadAllManifests().map(\.archiveId) == [archives.kept.archiveId])
    }

    @Test("Files in folders that macOS treats as packages are archived and restored with their model (MM-80)", arguments: [
        "my-models/A", ".lmstudio/models/org/A", "Documents/ComfyUI/models/diffusers/A", "stray/A.mlmodelc"
    ])
    func filesInPackages(folder: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let names = [
            "model.safetensors", "encoder.mlpackage/Data/weights.bin", "decoder.mlmodelc/weights/weight.bin",
            "decoder.mlmodelc/inner.mlpackage/Manifest.json", "extra.bundle/a.txt", "tool.app/Contents/Info.plist"
        ]
        let contents = Dictionary(uniqueKeysWithValues: names.enumerated().map { index, name in
            (name, Data(repeating: UInt8(index + 1), count: 4096))
        })
        for (name, data) in contents { try sandbox.writeFile("\(folder)/\(name)", data: data) }

        let env = sandbox.environment()
        let models = folder.hasPrefix("stray/")
            ? try await StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1)
                .scan(directory: sandbox.homeURL.appendingPathComponent("stray").path, env: env)
            : await ProviderRegistry().scanAll(env: env, customFolders: ["~/my-models"]).models
        try #require(models.count == 1)
        #expect(Set(models[0].files.map(\.relativePath)) == Set(names))
        #expect(models[0].totalBytes == Int64(names.count * 4096))

        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: models[0], options: testOptions(home: sandbox.homeURL))
        #expect(!FileManager.default.fileExists(atPath: models[0].fullPath))
        #expect(try await engine.verifyArchive(manifest: archive).verifiedFileCount == names.count)

        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        for (name, data) in contents {
            #expect(try Data(contentsOf: sandbox.homeURL.appendingPathComponent("\(folder)/\(name)")) == data)
        }
    }

    @Test("Files in a folder named like a file that macOS makes, such as `._a`, are archived and restored, but such files aren't (MM-80)")
    func filesInFolderNamedLikeSystemFile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let names = ["model.safetensors", "._backup/weights.bin", "._backup/._older/weights.bin", ".DS_Store/weights.bin"]
        let data = Data(repeating: 0x35, count: 4096)
        for name in names + ["._model.safetensors", "._backup/._weights.bin", "._backup/.DS_Store"] { try sandbox.writeFile("my-models/A/\(name)", data: data) }

        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        #expect(Set(model.files.map(\.relativePath)) == Set(names))
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        for name in names { #expect((try? Data(contentsOf: URL(fileURLWithPath: model.fullPath + "/" + name))) == data) }
    }

    @Test("A Hugging Face snapshot's links in a package are archived and restored (MM-80)")
    func huggingFaceLinksInPackage() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let repo = try sandbox.createHuggingFaceModel()
        let weights = Data(repeating: 0x35, count: 4096)
        try weights.write(to: repo.appendingPathComponent("blobs/encoder-weights"))
        let link = repo.appendingPathComponent("snapshots/abc123def/Encoder.mlmodelc/weights/weight.bin")
        let target = "../../../../blobs/encoder-weights"
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)

        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
        #expect(!FileManager.default.fileExists(atPath: repo.path))
        #expect(archive.symlinks.contains(SymlinkRecord(
            linkPath: "snapshots/abc123def/Encoder.mlmodelc/weights/weight.bin", target: target
        )))

        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target)
        #expect(try Data(contentsOf: link) == weights)
    }

    @Test("A model with a link whose target isn't valid UTF-8 isn't archived or freed, and a restore doesn't replace one that works (MM-97)")
    func linkTargetNotUTF8() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        // Unlike APFS, HFS+ can hold what such a link leads to: it changes the name to `bad%FF`, also when looking for it.
        let volume = try CaseSensitiveVolume(at: sandbox.homeURL.appendingPathComponent("my-models"))
        defer { volume.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096)
        try sandbox.writeFile("my-models/A/model.safetensors", data: weights)
        try sandbox.writeFile("my-models/A/sub/config.json", data: Data("{}".utf8))
        func scan() async throws -> LocalModel {
            try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        }
        let clean = try await scan()
        let link = clean.fullPath + "/sub/link"
        func makeLink(_ target: [UInt8]) throws {
            unlink(link)
            let made = (target + [0]).withUnsafeBufferPointer { bytes in
                bytes.withMemoryRebound(to: CChar.self) { symlink($0.baseAddress!, link) }
            }
            try #require(made == 0)
        }
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        func expectRefused(_ action: () async throws -> Void) async {
            do {
                try await action()
                Issue.record("Not refused")
            } catch TransferError.linkNotRecordable(_, let path) {
                #expect(path == link)
            } catch {
                Issue.record(error)
            }
            #expect((try? fileStatus(link, followLinks: false)) != nil)
            #expect((try? Data(contentsOf: URL(fileURLWithPath: clean.fullPath + "/model.safetensors"))) == weights)
        }

        let target = Array("../../bad".utf8) + [0xFF]
        try makeLink(target)
        #expect(PathHelpers.linkTarget(at: link) == nil)
        let model = try await scan()
        #expect(model.symlinks.isEmpty)
        let options = testOptions(home: sandbox.homeURL)
        // Also if the link was made after the scan.
        for model in [model, clean] {
            let warnings = await engine.preflightArchive(models: [model], options: options).warnings
            #expect(warnings.contains { $0.severity == .blockingModel && $0.detail.contains(link) })
            await expectRefused { _ = try await engine.archive(model: model, options: options) }
        }
        #expect(try VaultStore(rootURL: sandbox.vaultURL).loadAllManifests().isEmpty)

        unlink(link)
        var keepingCopy = options
        keepingCopy.keepLocalCopyOnArchive = true
        let archive = try await engine.archive(model: clean, options: keepingCopy)
        try makeLink(target)
        await expectRefused { _ = try await engine.freeLocalSpaceIfArchived(model: clean, manifest: archive) }

        // A broken link doesn't block a restore, like any other link that the archive lacks.
        #expect(await !engine.preflightRestore(manifests: [archive], options: options).hasBlockingIssues)
        // But with it, archiving again can't save what does.
        let notes = try sandbox.writeFile("my-models/A/notes.txt", data: Data("x".utf8))
        let blocked = await engine.preflightRestore(manifests: [archive], options: options).blockingWarnings
        #expect(blocked.contains { $0.detail.contains("notes.txt") && $0.detail.contains("can't be archived again") })
        try FileManager.default.removeItem(at: notes)
        try sandbox.writeFile("my-models/bad%FF", data: Data("{}".utf8))
        try #require(try fileStatus(link, followLinks: true).st_size == 2)
        let blocking = await engine.preflightRestore(manifests: [archive], options: options).blockingWarnings
        #expect(blocking.contains { $0.detail.contains("sub/link") && $0.detail.contains("can't be archived again") })
        await #expect(throws: (any Error).self) { try await engine.restore(manifest: archive, options: options) }
        #expect((try? fileStatus(link, followLinks: false)) != nil)
    }

    @Test("Links named like a file that macOS makes are archived and restored (MM-97)")
    func linksNamedLikeSystemFile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("my-models/A/model.safetensors", data: Data(repeating: 0x35, count: 4096))
        try sandbox.writeFile("my-models/A/sub/config.json", data: Data("{}".utf8))
        let folder = sandbox.homeURL.path + "/my-models/A/"
        let links = [".DS_Store": "sub", "._link": "/gone", "sub/._weights": "../model.safetensors"]
        for (link, target) in links { try FileManager.default.createSymbolicLink(atPath: folder + link, withDestinationPath: target) }

        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        #expect(Set(model.symlinks) == Set(links.map { SymlinkRecord(linkPath: $0.key, target: $0.value) }))
        #expect(model.files.count == 2)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        for (link, target) in links { #expect(PathHelpers.linkTarget(at: folder + link) == target) }
    }

    @Test("A model with a folder that can't be opened isn't archived, even if the local copy is kept (MM-97)", arguments: [0o000, 0o444, 0o111])
    func folderNotOpened(permissions: Int) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("my-models/A/model.safetensors", data: Data(repeating: 0x35, count: 4096))
        let closed = try sandbox.writeFile("my-models/A/private/weights.bin", data: Data("x".utf8)).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path) }

        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let warnings = await engine.preflightArchive(models: [model], options: options).warnings
        #expect(warnings.contains { $0.severity == .blockingModel && $0.detail.contains("/A/private") })
        do {
            _ = try await engine.archive(model: model, options: options)
            Issue.record("Not refused")
        } catch TransferError.folderNotReadable(_, let path, _) {
            #expect(path.hasSuffix("/A/private"))
        }
        #expect(try vault.loadAllManifests().isEmpty)
    }

    @Test("A Hugging Face repo with only links that can't be recorded is listed, but not archived (MM-97)")
    func huggingFaceRepoWithUnrecordableLinks() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let snapshot = sandbox.homeURL.appendingPathComponent(".cache/huggingface/hub/models--org--A/snapshots/rev1")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        func scan() async throws -> [LocalModel] {
            let env = sandbox.environment()
            let provider = HuggingFaceProvider()
            let root = try #require(await provider.discoverRoots(env: env).first)
            return try await provider.scan(root: root, env: env, installStatus: .unknown)
        }
        #expect(try await scan().isEmpty)
        let target: [CChar] = [0x62, -1, 0]
        try #require(symlink(target, snapshot.path + "/model.safetensors") == 0)
        let model = try #require(try await scan().first)
        #expect(!model.isMetadataStub)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let warnings = await engine.preflightArchive(models: [model], options: testOptions(home: sandbox.homeURL)).warnings
        #expect(warnings.contains { $0.severity == .blockingModel && $0.detail.contains("rev1/model.safetensors") })
    }

    @Test("A model can be freed if a link's target only encodes an accent in another way than in the archive (MM-97)")
    func linkTargetInOtherAccentEncoding() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("my-models/A/caf\u{E9}.safetensors", data: Data(repeating: 0x35, count: 4096))
        let links = ["there": ".safetensors", "gone": ".gguf"]
        let folder = sandbox.homeURL.path + "/my-models/A/"
        for (link, suffix) in links { try #require(symlink("caf\u{E9}" + suffix, folder + link) == 0) }
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let archive = try await engine.archive(model: model, options: options)
        for (link, suffix) in links {
            try #require(unlink(folder + link) == 0 && symlink("cafe\u{301}" + suffix, folder + link) == 0)
        }
        _ = try await engine.freeLocalSpaceIfArchived(model: model, manifest: archive)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
    }

    private struct LinkAddedWhileStaging: TransferFaultHook {
        let link: String
        func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {
            try #require(symlink([0x62, -1, 0] as [CChar], link) == 0)
        }
        func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
    }

    @Test("A model isn't archived if a link that can't be recorded was added while it was copied, even if the local copy is kept (MM-97)")
    func unrecordableLinkAddedWhileStaging() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("my-models/A/model.safetensors", data: Data(repeating: 0x35, count: 4096))
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(
            vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path),
            faultHook: LinkAddedWhileStaging(link: model.fullPath + "/link")
        )
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        await #expect(throws: TransferError.self) { try await engine.archive(model: model, options: options) }
        #expect(try vault.loadAllManifests().isEmpty)
    }

    private struct ChangeBeforeLastCheck: TransferFaultHook {
        let change: @Sendable (URL) throws -> Void
        func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {}
        func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
        func beforeLastCheck(ofLocalCopyAt url: URL) async throws { try change(url) }
    }

    @Test("A local copy stays if it changes while its files are compared with the archive (MM-97)", arguments: 0..<7)
    func changedWhileComparing(change: Int) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = try sandbox.writeFile("my-models/A/model.safetensors", data: Data(repeating: 0x35, count: 4096))
        try sandbox.writeFile("my-models/A/sub/config.json", data: Data("{}".utf8))
        let link = sandbox.homeURL.path + "/my-models/A/link"
        try #require(symlink("/gone/caf\u{E9}", link) == 0)
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        let hook = ChangeBeforeLastCheck { folder in
            let new = folder.appendingPathComponent("new")
            switch change {
            case 0: try FileManager.default.createSymbolicLink(atPath: new.path, withDestinationPath: "model.safetensors")
            case 1: try #require(symlink([0x62, -1, 0] as [CChar], new.path) == 0)
            case 2: try Data("x".utf8).write(to: new)
            case 3: // Keeps the size and the date.
                let file = folder.appendingPathComponent("model.safetensors")
                let date = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate])
                try Data(repeating: 0x36, count: 4096).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            case 4: // Equal to the other target as a string.
                try #require(unlink(link) == 0 && symlink("/gone/cafe\u{301}", link) == 0)
            case 5: // Moved away and back.
                let moved = folder.deletingLastPathComponent().appendingPathComponent("moved")
                try FileManager.default.moveItem(at: folder.appendingPathComponent("sub"), to: moved)
                try FileManager.default.moveItem(at: moved, to: folder.appendingPathComponent("sub"))
            default: break
            }
        }
        let engine = TransferEngine(
            vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path), faultHook: hook
        )
        if change == 6 { // Nothing changes.
            _ = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
            #expect(!FileManager.default.fileExists(atPath: model.fullPath))
            return
        }
        await #expect(throws: TransferError.self) { try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL)) }
        #expect(FileManager.default.fileExists(atPath: weights.path))
        #expect(change >= 3 || (try? fileStatus(model.fullPath + "/new", followLinks: false)) != nil)
    }

    @Test("A local copy stays if its archive lacks the files in a package, as one from an older version does (MM-80)")
    func archiveWithoutFilesInPackage() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096)
        try sandbox.writeFile("my-models/A/model.safetensors", data: weights)
        let packaged = try sandbox.writeFile("my-models/A/encoder.mlpackage/Data/weights.bin", data: weights)

        func scan() async throws -> LocalModel {
            try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        }
        let model = try await scan()
        let seenByOlderVersion = model.files.filter { !$0.relativePath.contains(".mlpackage/") }
        try #require(seenByOlderVersion.count == 1)
        let olderScan = LocalModel(
            providerId: model.providerId, displayName: model.displayName, rootPath: model.rootPath, relativePath: model.relativePath,
            fullPath: model.fullPath, totalBytes: 4096, allocatedBytes: 4096, fileCount: 1, files: seenByOlderVersion
        )

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let older = try await engine.archive(model: olderScan, options: options)
        try #require(older.files.map(\.relativePath) == ["model.safetensors"])

        do {
            _ = try await engine.freeLocalSpaceIfArchived(model: scan(), manifest: older)
            Issue.record("Deleted a local copy whose archive lacks a file")
        } catch TransferError.localContentChanged(_, let detail) {
            #expect(detail == "new local file(s): encoder.mlpackage/Data/weights.bin")
        }
        #expect(await engine.preflightRestore(manifests: [older], options: options).hasBlockingIssues)
        await #expect(throws: TransferError.self) { _ = try await engine.restore(manifest: older, options: options) }
        #expect(try Data(contentsOf: packaged) == weights)

        // Archiving it again replaces that archive with a complete one.
        options.keepLocalCopyOnArchive = false
        let newer = try await engine.archive(model: scan(), options: options)
        #expect(newer.files.map(\.relativePath) == ["encoder.mlpackage/Data/weights.bin", "model.safetensors"])
        #expect(try vault.loadAllManifests().map(\.archiveId) == [newer.archiveId])
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))
    }

    @Test("Links in a stray Core ML model are archived and restored (MM-80)")
    func linksInStrayPackage() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x35, count: 4096)
        let links = ["weights/alias.bin": "weight.bin", "inner.mlpackage/Data/alias.bin": "../../weights/weight.bin"]
        try sandbox.writeFile("stray/A.mlmodelc/weights/weight.bin", data: weights)
        let folder = sandbox.homeURL.appendingPathComponent("stray/A.mlmodelc")
        for (path, target) in links {
            let link = folder.appendingPathComponent(path)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }

        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 1)
        let model = try #require(await scanner.scan(
            directory: folder.deletingLastPathComponent().path, env: sandbox.environment()
        ).first)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let archive = try await engine.archive(model: model, options: testOptions(home: sandbox.homeURL))
        #expect(!fm.fileExists(atPath: folder.path))

        _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL))
        for (path, target) in links {
            let link = folder.appendingPathComponent(path)
            #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == target)
            #expect(try Data(contentsOf: link) == weights)
        }
    }

    /// An engine, and a complete archive of `my-models/A`, whose only file is `model.safetensors`. The local copy is still there.
    private func archivedModelWithLocalCopy(
        in sandbox: SyntheticSandbox, weights: Data
    ) async throws -> (engine: TransferEngine, archive: ArchiveManifest, folder: URL) {
        let file = try sandbox.writeFile("my-models/A/model.safetensors", data: weights)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        return (engine, try await engine.archive(model: model, options: options), file.deletingLastPathComponent())
    }

    @Test("Restoring is blocked if it would delete a local file or link that the archive lacks (MM-80)", arguments: [
        ("encoder.mlpackage/Data/weights.bin", false), ("line\nbreak.txt", false), ("linked.safetensors", true),
        ("experiments.tmp/final.safetensors", false), ("old.part/final.safetensors", false), ("._backup/weights.bin", false),
        (".DS_Store/weights.bin", false)
    ])
    func restoreKeepsUnarchivedLocalFiles(path: String, isLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096), extra = Data(repeating: 0x36, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        let options = testOptions(home: sandbox.homeURL)
        let added = folder.appendingPathComponent(path)
        if isLink {
            try FileManager.default.createSymbolicLink(at: added, withDestinationURL: sandbox.writeFile("elsewhere/extra", data: extra))
        } else {
            try sandbox.writeFile("my-models/A/" + path, data: extra)
        }

        let report = await engine.preflightRestore(manifests: [archive], options: options)
        let warning = try #require(report.warnings.first)
        #expect(report.warnings.count == 1)
        #expect(warning.severity == .blocking)
        #expect(warning.title == "Restoring A would delete local files that its archive lacks")
        #expect(warning.detail.contains("has 1 file(s) or link(s) that aren't in the archive, such as \(MessageText.singleLine(path)). "))
        #expect(warning.detail.contains("replaces this archive, along with any files that only it has"))
        do {
            _ = try await engine.restore(manifest: archive, options: options)
            Issue.record("Deleted a local file that the archive lacks")
        } catch TransferError.preFlightBlocked {}
        #expect(try Data(contentsOf: added) == extra)

        // The way out that the warning names.
        try FileManager.default.moveItem(at: folder, to: sandbox.homeURL.appendingPathComponent("moved"))
        _ = try await engine.restore(manifest: archive, options: options)
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == weights)
    }

    @Test("Restoring a model's folder is blocked if a file is in its place, unless that is empty (MM-80)", arguments: [false, true])
    func restoreKeepsFileInPlaceOfFolder(isLinked: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x35, count: 4096), notes = Data("notes".utf8)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        let options = testOptions(home: sandbox.homeURL)
        try fm.removeItem(at: folder)
        let file = try sandbox.writeFile(isLinked ? "elsewhere/notes" : "my-models/A", data: notes)
        if isLinked { try fm.createSymbolicLink(at: folder, withDestinationURL: file) }

        let report = await engine.preflightRestore(manifests: [archive], options: options)
        let warning = try #require(report.warnings.first)
        #expect(report.warnings.count == 1)
        #expect(warning.severity == .blocking)
        #expect(warning.title == "Restoring A would delete a file that is in the place of its folder")
        #expect(warning.detail.contains(isLinked ? "/elsewhere/notes is a file" : "/my-models/A is a file"))
        do {
            _ = try await engine.restore(manifest: archive, options: options)
            Issue.record("Deleted a file that isn't the model's")
        } catch TransferError.preFlightBlocked {}
        #expect(try Data(contentsOf: file) == notes)

        try Data().write(to: file)
        _ = try await engine.restore(manifest: archive, options: options)
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == weights)
    }

    @Test("Restoring keeps a file that appears in the place of the model's folder meanwhile (MM-80)")
    func restoreKeepsFileAddedInPlaceOfFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: Data(repeating: 0x35, count: 4096))
        try FileManager.default.removeItem(at: folder)
        let notes = Data("notes".utf8)
        do {
            _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL), onProgress: { progress in
                if progress.phase == .committing { try? notes.write(to: folder) }
            })
            Issue.record("Deleted a file that isn't the model's")
        } catch TransferError.localContentChanged(_, let detail) {
            #expect(detail == "a file is now in the place of the model's folder")
        }
        #expect(try Data(contentsOf: folder) == notes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path) == ["A"])
    }

    @Test("Restoring replaces a damaged local copy whose other files hold nothing to lose (MM-80)")
    func restoreReplacesDamagedLocalCopy() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x35, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        for (name, size) in [
            ("model.safetensors", 100), ("model-2.safetensors.incomplete", 100), ("encoder.zip.download/encoder.zip", 100),
            ("model.lock", 0), (".DS_Store", 100)
        ] {
            try sandbox.writeFile("my-models/A/" + name, data: Data(repeating: 0, count: size))
        }
        try fm.createSymbolicLink(atPath: folder.path + "/broken.safetensors", withDestinationPath: "missing")

        let options = testOptions(home: sandbox.homeURL)
        let report = await engine.preflightRestore(manifests: [archive], options: options)
        #expect(report.warnings.map(\.title) == ["Local copy already exists for A"])
        _ = try await engine.restore(manifest: archive, options: options)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["model.safetensors"])
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == weights)
    }

    @Test("Restoring replaces a local file that was renamed only in case, unless the volume can hold both (MM-80)", arguments: [false, true])
    func restoreOverFileRenamedInCase(isCaseSensitive: Bool) async throws {
        let volume = isCaseSensitive ? try CaseSensitiveVolume() : nil
        defer { volume?.cleanup() }
        let sandbox = if let volume { try SyntheticSandbox(in: volume.url) } else { try SyntheticSandbox() }
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x35, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        try fm.moveItem(atPath: folder.path + "/model.safetensors", toPath: folder.path + "/Model.safetensors")
        try #require(fm.contentsOfDirectory(atPath: folder.path) == ["Model.safetensors"])
        let ignoresCase = fm.fileExists(atPath: folder.path + "/model.safetensors") // The Mac's own volume may not.

        let options = testOptions(home: sandbox.homeURL)
        #expect(await engine.preflightRestore(manifests: [archive], options: options).hasBlockingIssues == !ignoresCase)
        if ignoresCase {
            _ = try await engine.restore(manifest: archive, options: options)
            #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["model.safetensors"])
        } else {
            // Two names of one file, and the archive has only one of them.
            try fm.linkItem(atPath: folder.path + "/Model.safetensors", toPath: folder.path + "/model.safetensors")
            #expect(await engine.preflightRestore(manifests: [archive], options: options).hasBlockingIssues)
        }
    }

    @Test("Restoring isn't blocked if an archived name encodes an accent in another way than the local file's name does (MM-80)", arguments: [false, true])
    func restoreOverNameWithOtherAccentEncoding(isCaseSensitive: Bool) async throws {
        let volume = isCaseSensitive ? try CaseSensitiveVolume() : nil
        defer { volume?.cleanup() }
        let sandbox = if let volume { try SyntheticSandbox(in: volume.url) } else { try SyntheticSandbox() }
        defer { sandbox.cleanup() }
        let data = Data(repeating: 0x35, count: 4096)
        let (engine, saved, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: data)
        let local = try sandbox.writeFile("my-models/A/Cafe\u{301}.safetensors", data: data)
        let archivedName = "Caf\u{e9}.safetensors"
        let localNames = try FileManager.default.contentsOfDirectory(atPath: folder.path).map { Array($0.utf8) }
        try #require(localNames.count == 2 && !localNames.contains(Array(archivedName.utf8)))

        let archive = ArchiveManifest(
            archiveId: saved.archiveId, providerId: saved.providerId, displayName: saved.displayName, metadata: saved.metadata,
            originalRoot: saved.originalRoot, originalRelativePath: saved.originalRelativePath,
            archiveFolderRelativePath: saved.archiveFolderRelativePath, archivedAt: saved.archivedAt, totalBytes: 2 * saved.totalBytes,
            files: saved.files + [ModelFileRecord(relativePath: archivedName, sizeBytes: 4096, sha256: saved.files[0].sha256)]
        )
        let options = testOptions(home: sandbox.homeURL)
        #expect(await engine.preflightRestore(manifests: [archive], options: options).warnings.map(\.title) == ["Local copy already exists for A"])

        if isCaseSensitive {
            // A second name of the same file, which the archive lacks.
            try FileManager.default.linkItem(at: local, to: folder.appendingPathComponent("cafe\u{301}.safetensors"))
            let warning = try #require(await engine.preflightRestore(manifests: [archive], options: options).blockingWarnings.first)
            #expect(warning.detail.contains("has 1 file(s) or link(s) that aren't in the archive, such as cafe\u{301}.safetensors. "))
        }
    }

    /// A `..` can lead out of the model's folder or, after a link, to another place in it than its name says.
    @Test("Restoring is blocked if an archived path matches a local file only without its `..`, but not without its `.` (MM-80)",
          arguments: ["./", ".//", "../", "sub/../"], [false, true])
    func restoreWithRoundaboutPath(prefix: String, isLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (engine, saved, _) = try await archivedModelWithLocalCopy(in: sandbox, weights: Data(repeating: 0x35, count: 4096))
        let archive = ArchiveManifest(
            archiveId: saved.archiveId, providerId: saved.providerId, displayName: saved.displayName, metadata: saved.metadata,
            originalRoot: saved.originalRoot, originalRelativePath: saved.originalRelativePath,
            archiveFolderRelativePath: saved.archiveFolderRelativePath, archivedAt: saved.archivedAt, totalBytes: saved.totalBytes,
            files: isLink ? [] : saved.files.map {
                ModelFileRecord(relativePath: prefix + $0.relativePath, sizeBytes: $0.sizeBytes, sha256: $0.sha256)
            },
            symlinks: isLink ? saved.files.map { SymlinkRecord(linkPath: prefix + $0.relativePath, target: "elsewhere") } : []
        )
        let report = await engine.preflightRestore(manifests: [archive], options: testOptions(home: sandbox.homeURL))
        let isBlocked = report.warnings.contains { $0.title == "Restoring A would delete local files that its archive lacks" }
        #expect(isBlocked == prefix.contains(".."))
    }

    @Test("Restoring is blocked if the local copy has a folder that can't be listed, because it may hold files that the archive lacks (MM-96)",
          arguments: [0o000, 0o311, 0o444], ["private", "private.download", ".Trashes", ".Trashes/501"])
    func restoreKeepsFolderThatCannotBeListed(permissions: Int, name: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let weights = Data(repeating: 0x35, count: 4096), extra = Data(repeating: 0x36, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        let options = testOptions(home: sandbox.homeURL)
        let added = try sandbox.writeFile("my-models/A/\(name)/extra.safetensors", data: extra)
        let moved = sandbox.homeURL.appendingPathComponent("moved")
        func setPermissions(_ permissions: Int, in folder: URL) throws {
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        try setPermissions(permissions, in: folder)
        defer { for folder in [folder, moved] { try? setPermissions(0o755, in: folder) } }

        let report = await engine.preflightRestore(manifests: [archive], options: options)
        let warning = try #require(report.warnings.first)
        #expect(report.warnings.count == 1)
        #expect(warning.severity == .blocking)
        #expect(warning.title == "Restoring A would delete a folder that can't be opened")
        #expect(warning.detail.contains("/my-models/A/\(name) "))
        // Once it can be opened, it may not block the restore any more, such as if it is an unfinished download.
        #expect(warning.detail.contains("check what is in it"))
        await #expect(throws: TransferError.self) { try await engine.restore(manifest: archive, options: options) }
        #expect((try? Data(contentsOf: folder.appendingPathComponent("model.safetensors"))) == weights)

        // The ways out that the warning names.
        try setPermissions(0o755, in: folder)
        #expect(try Data(contentsOf: added) == extra)
        #expect(await engine.preflightRestore(manifests: [archive], options: options).hasBlockingIssues == (name == "private"))
        try setPermissions(permissions, in: folder)
        try fm.moveItem(at: folder, to: moved)
        _ = try await engine.restore(manifest: archive, options: options)
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == weights)
    }

    @Test("Restoring keeps the local copy if a folder that can't be listed appears in it meanwhile (MM-96)")
    func restoreKeepsUnlistableFolderAddedMeanwhile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        let added = folder.appendingPathComponent("private")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: added.path) }
        do {
            _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL), onProgress: { progress in
                guard progress.phase == .committing else { return }
                try? FileManager.default.createDirectory(at: added, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o311])
            })
            Issue.record("Deleted a folder that may have held files that the archive lacks")
        } catch TransferError.localContentChanged(_, let detail) {
            #expect(detail.contains("/my-models/A/private can't be opened"))
        }
        #expect((try? Data(contentsOf: folder.appendingPathComponent("model.safetensors"))) == weights)
        #expect(FileManager.default.fileExists(atPath: added.path))
    }

    @Test("Checksums are added only where an archive has none, and not to another file whose name differs only in how an accent is encoded (MM-96)")
    func addingChecksums() {
        let files = [("caf\u{e9}", nil), ("cafe\u{301}", nil), ("weights", "saved"), ("unverified", nil)].map {
            ModelFileRecord(relativePath: $0.0, sizeBytes: 1, sha256: $0.1)
        }
        let archive = ArchiveManifest(
            archiveId: "a", providerId: .custom, displayName: "A", metadata: ModelMetadata(), originalRoot: "/models",
            originalRelativePath: "A", archiveFolderRelativePath: "archives/custom/a", archivedAt: Date(), totalBytes: 4, files: files
        )
        #expect(archive.addingChecksums(["1", "2", "3", nil]).files.map(\.sha256) == ["1", "2", "saved", nil])
    }

    @Test("With an archive that has no checksums, a model is freed only if its files are the same as the archived ones (MM-96)",
          arguments: [false, true])
    func freeWithoutChecksums(isSingleFile: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096)
        let file = try sandbox.writeFile(isSingleFile ? "my-models/A.gguf" : "my-models/A/model.safetensors", data: weights)
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        var options = testOptions(home: sandbox.homeURL)
        options.keepLocalCopyOnArchive = true
        func scan() async throws -> LocalModel {
            try #require(await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/my-models"]).models.first)
        }
        let saved = try await engine.archive(model: try await scan(), options: options)
        try #require(saved.isSingleFile == isSingleFile)
        let archive = saved.replacingFiles(saved.files.map { ModelFileRecord(relativePath: $0.relativePath, sizeBytes: $0.sizeBytes) })

        let edited = Data(repeating: 0x36, count: weights.count)
        try edited.write(to: file)
        await #expect(throws: TransferError.self) {
            try await engine.freeLocalSpaceIfArchived(model: try await scan(), manifest: archive)
        }
        #expect((try? Data(contentsOf: file)) == edited)

        try weights.write(to: file)
        _ = try await engine.freeLocalSpaceIfArchived(model: try await scan(), manifest: archive)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Restoring keeps the local copy if a file that the archive lacks appears in it meanwhile (MM-80)")
    func restoreKeepsFileAddedMeanwhile() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let weights = Data(repeating: 0x35, count: 4096)
        let (engine, archive, folder) = try await archivedModelWithLocalCopy(in: sandbox, weights: weights)
        let added = folder.appendingPathComponent("added.safetensors")
        do {
            _ = try await engine.restore(manifest: archive, options: testOptions(home: sandbox.homeURL), onProgress: { progress in
                if progress.phase == .committing { try? weights.write(to: added) }
            })
            Issue.record("Deleted a local file that the archive lacks")
        } catch TransferError.localContentChanged(_, let detail) {
            #expect(detail == "new local file(s): added.safetensors")
        }
        #expect(try Data(contentsOf: added) == weights)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path) == ["A"])
    }

    @Test("ComfyUI single-file checkpoint archives and restores to exact original subfolder")
    func comfyUISingleFileRoundtrip() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createComfyUIFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let ckpt = try #require(scan.models.first { $0.displayName == "flux1-dev-fp8.safetensors" })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = testOptions(home: sandbox.homeURL)

        let manifest = try await engine.archive(model: ckpt, options: opts)
        #expect(manifest.isSingleFile == true)
        #expect(!FileManager.default.fileExists(atPath: ckpt.fullPath))

        let restored = try await engine.restore(manifest: manifest, options: opts)
        #expect(URL(fileURLWithPath: restored).resolvingSymlinksInPath().path == URL(fileURLWithPath: ckpt.fullPath).resolvingSymlinksInPath().path)
        #expect(FileManager.default.fileExists(atPath: restored))
        let data = try Data(contentsOf: URL(fileURLWithPath: restored))
        #expect(data.count == 48 * 1024)
    }
}
