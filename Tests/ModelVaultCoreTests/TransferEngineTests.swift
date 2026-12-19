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
