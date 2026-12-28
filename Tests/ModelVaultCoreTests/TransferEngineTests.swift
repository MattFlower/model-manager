import Foundation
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
        let cached = try await db.fetchAllManifests()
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

        init(options: (URL) -> TransferOptions) async throws {
            sandbox = try SyntheticSandbox()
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
        #expect(try await archives.database.fetchAllManifests().map(\.archiveId) == [archives.kept.archiveId])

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

    @Test("Deleting an Ollama archive fails if the share is not mounted, and works once it is back")
    func deletingOllamaArchiveNeedsMountedShare() async throws {
        let archives = try await OllamaArchives(options: testOptions)
        defer { archives.sandbox.cleanup() }
        let fm = FileManager.default
        let unmounted = archives.sandbox.baseURL.appendingPathComponent("unmounted")
        try fm.moveItem(at: archives.vault.rootURL, to: unmounted)

        await #expect(throws: VaultStoreError.self) { try await archives.engine.deleteArchive(manifest: archives.deleted) }
        #expect(try await archives.database.fetchAllManifests().count == 2)

        try fm.moveItem(at: unmounted, to: archives.vault.rootURL)
        try await archives.engine.deleteArchive(manifest: archives.deleted)
        #expect(!archives.exists(archives.unsharedBlob))
        #expect(archives.exists(archives.sharedBlob))
        try await archives.engine.deleteArchive(manifest: archives.kept)
        #expect(!archives.exists(archives.sharedBlob))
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
        #expect(try await archives.database.fetchAllManifests().map(\.archiveId) == [archives.kept.archiveId])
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
