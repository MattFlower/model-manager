import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Change Review Regression Tests")
struct ReviewRegressionTests {
    @Test("F1: ProcessGuard.detectRunningProcesses drains large ps output without deadlocking")
    func processGuardDoesNotDeadlockOnLargePSOutput() {
        // Running on a real macOS host invokes `/bin/ps -axo comm` (> 64 KB) and must return promptly
        let result = ProcessGuard.detectRunningProcesses(matching: ["launchd"])
        #expect(result.contains("launchd") || result.isEmpty)
    }

    @Test("F2: freeLocalSpaceIfArchived refuses to delete local copy if local files changed after archive")
    func freeLocalSpaceRefusesIfLocalDrifted() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createOMLXAndMTPLXFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(scan.models.first { $0.providerId == .omlx })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)

        // Archive with keepLocalCopyOnArchive = true
        let backupOpts = TransferOptions(
            verificationMode: .fullReadBackSHA256,
            nasSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path,
            keepLocalCopyOnArchive: true
        )
        let manifest = try await engine.archive(model: omlx, options: backupOpts)
        #expect(FileManager.default.fileExists(atPath: omlx.fullPath))

        // Mutate local model after archive (simulating an update or new download!)
        let shardURL = URL(fileURLWithPath: omlx.fullPath).appendingPathComponent("model-00001-of-00002.safetensors")
        var bytes = try Data(contentsOf: shardURL)
        bytes[0] ^= 0xFF
        try bytes.write(to: shardURL)

        var blocked = false
        do {
            _ = try await engine.freeLocalSpaceIfArchived(model: omlx, manifest: manifest)
        } catch TransferError.localContentChanged {
            blocked = true
        }
        #expect(blocked == true)
        #expect(FileManager.default.fileExists(atPath: omlx.fullPath))
    }

    @Test("F3: archive refuses to delete local directory if a new file was added after scan")
    func archiveRefusesCleanupIfFileAddedAfterScan() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createOMLXAndMTPLXFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(scan.models.first { $0.providerId == .omlx })

        // Add a brand-new file into the directory AFTER scanning!
        let extraFile = URL(fileURLWithPath: omlx.fullPath).appendingPathComponent("new-revision.safetensors")
        try Data(repeating: 0x99, count: 1024).write(to: extraFile)

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = TransferOptions(
            verificationMode: .fullReadBackSHA256,
            nasSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path
        )

        var caughtLocalChange = false
        do {
            _ = try await engine.archive(model: omlx, options: opts)
        } catch TransferError.localContentChanged {
            caughtLocalChange = true
        }
        #expect(caughtLocalChange == true)
        // New file and original directory MUST remain untouched on disk!
        #expect(FileManager.default.fileExists(atPath: extraFile.path))
    }

    @Test("F4: Re-archiving supersedes older archive and preflight emits duplicate warning")
    func rearchivingSupersedesOlderArchive() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createComfyUIFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let ckpt = try #require(scan.models.first { $0.displayName == "flux1-dev-fp8.safetensors" })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = TransferOptions(
            nasSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path,
            keepLocalCopyOnArchive: true
        )

        let first = try await engine.archive(model: ckpt, options: opts)
        let preflight = await engine.preflightArchive(models: [ckpt], options: opts, checkProcesses: false)
        #expect(preflight.warnings.contains { $0.title.contains("Archive already exists") })

        let second = try await engine.archive(model: ckpt, options: opts)
        let all = try vault.loadAllManifests()
        #expect(all.count == 1)
        #expect(all[0].archiveId == second.archiveId)
        #expect(all[0].archiveId != first.archiveId)
    }

    @Test("Archiving a model keeps the archive of one whose path differs only in how an accent is encoded")
    func archivingKeepsArchiveOfSimilarPath() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.writeFile("caf\u{e9}/B/weights.gguf", data: Data(repeating: 1, count: 4096))
        // The Mac's own volume has one folder by both names, but the IDs are those of two models on a volume that has two. The scan
        // finds out which it is, so that has to be changed too.
        var models: [LocalModel] = []
        for name in ["caf\u{e9}", "cafe\u{301}"] {
            let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/" + name])
            var model = try #require(scan.models.first)
            try #require(model.ignoresAccentEncoding)
            model.ignoresAccentEncoding = false
            models.append(model)
        }
        try #require(models[0].id == models[1].id && !models[0].id.utf8.elementsEqual(models[1].id.utf8))

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(
            nasSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path, keepLocalCopyOnArchive: true
        )
        let first = try await engine.archive(model: models[0], options: options)
        let preflight = await engine.preflightArchive(models: [models[1]], options: options, checkProcesses: false)
        #expect(!preflight.warnings.contains { $0.title.contains("Archive already exists") })
        let second = try await engine.archive(model: models[1], options: options)
        #expect(Set(try vault.loadAllManifests().map(\.archiveId)) == [first.archiveId, second.archiveId])

        // Each is still replaced by its own model.
        let third = try await engine.archive(model: models[0], options: options)
        #expect(Set(try vault.loadAllManifests().map(\.archiveId)) == [second.archiveId, third.archiveId])
    }

    @Test("F11: Stray scanner groups a sharded model folder selected directly at depth 0")
    func strayScannerHandlesDepthZeroShardedFolder() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.writeFile("Downloads/direct-model/model.safetensors.index.json", data: Data("{}".utf8))
        try sandbox.writeFile("Downloads/direct-model/model-00001-of-00002.safetensors", data: Data(repeating: 0x11, count: 60_000))
        try sandbox.writeFile("Downloads/direct-model/model-00002-of-00002.safetensors", data: Data(repeating: 0x22, count: 60_000))

        let directDir = sandbox.homeURL.appendingPathComponent("Downloads/direct-model").path
        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 100_000)
        let strays = try await scanner.scan(directory: directDir, env: sandbox.environment())

        #expect(strays.count == 1)
        #expect(strays[0].displayName == "direct-model")
        #expect(strays[0].fileCount == 3)
    }

    @Test("F12, F19, F20, F21: Document folders, .Trashes descendants, preview videos excluded; put_*.safetensors kept")
    func scannerFiltersJunkAndPreservesValidWeights() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        // F12: Custom folder with ordinary documents (no weights)
        try sandbox.writeFile("MyCustom/notes/readme.pdf", data: Data(repeating: 0x01, count: 4096))
        // F19: Model directory containing .Trashes/501/old.gguf
        try sandbox.writeFile(".omlx/models/RealModel/weights.safetensors", data: Data(repeating: 0x02, count: 4096))
        try sandbox.writeFile(".omlx/models/RealModel/.Trashes/501/old.gguf", data: Data(repeating: 0x03, count: 8192))
        // F20 & F21: ComfyUI put_it_in_frame.safetensors (valid) + previews/demo.mp4 (not a model)
        try sandbox.writeFile("Documents/ComfyUI/models/loras/put_it_in_frame.safetensors", data: Data(repeating: 0x04, count: 4096))
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/previews/demo.mp4", data: Data(repeating: 0x05, count: 12_000))

        let registry = ProviderRegistry()
        let result = await registry.scanAll(
            env: sandbox.environment(),
            customFolders: [sandbox.homeURL.appendingPathComponent("MyCustom").path]
        )

        // F12: Document folder must NOT be cataloged
        #expect(result.models.filter { $0.providerId == .custom }.isEmpty)
        // F19: .Trashes descendants must NOT be included in RealModel
        let omlx = try #require(result.models.first { $0.providerId == .omlx })
        #expect(omlx.fileCount == 1)
        #expect(!omlx.files.contains { $0.relativePath.contains(".Trashes") })
        // F20 & F21: put_it_in_frame.safetensors IS discovered; previews/demo.mp4 is NOT
        let comfy = result.models.filter { $0.providerId == .comfyUI }
        #expect(comfy.count == 1)
        #expect(comfy[0].displayName == "put_it_in_frame.safetensors")
    }

    @Test("F18, F22, F23: UTF-8 byte slug cap, BF16 vs FP16 note immunity, independent GGUFs not shards")
    func metadataAndSlugHardening() {
        // F18: 63 4-byte emojis = 252 UTF-8 bytes -> must truncate to <= 80 UTF-8 bytes
        let emojis = String(repeating: "😀", count: 63)
        let slug = PathHelpers.sanitizeSlug(emojis)
        #expect(slug.utf8.count <= 80)

        // F22: BF16 model with conversion-from-fp16.txt must be detected as BF16
        let bf16Meta = MetadataSniffer.sniff(
            name: "example-bf16",
            files: [
                ModelFileRecord(relativePath: "weights-bf16.safetensors", sizeBytes: 1000),
                ModelFileRecord(relativePath: "conversion-from-fp16.txt", sizeBytes: 100)
            ]
        )
        #expect(bf16Meta.quantization == "BF16")

        // F23: Two independent GGUF quantizations must NOT be labeled as shards
        let ggufMeta = MetadataSniffer.sniff(
            name: "example-gguf",
            files: [
                ModelFileRecord(relativePath: "example-Q4_K_M.gguf", sizeBytes: 1000),
                ModelFileRecord(relativePath: "example-Q8_0.gguf", sizeBytes: 2000)
            ]
        )
        #expect(ggufMeta.shardCount == nil)
    }

    @Test("F13, F24, F25: Missing vault throws, corrupt JSON is reported, missing payload file not counted as verified")
    func vaultAndVerifyReporting() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        // F13: Uninitialized/missing vault throws on loadManifestIndex
        let missingVault = VaultStore(rootURL: sandbox.baseURL.appendingPathComponent("does-not-exist"))
        var threwMissing = false
        do {
            _ = try missingVault.loadManifestIndex()
        } catch VaultStoreError.vaultNotMounted {
            threwMissing = true
        }
        #expect(threwMissing == true)

        // F24: Corrupt index JSON is reported in corruptFiles instead of silently skipped
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        try Data("{".utf8).write(to: vault.indexRootURL.appendingPathComponent("corrupt.json"))
        let loaded = try vault.loadManifestIndex()
        #expect(loaded.corruptFiles.count == 1)
        #expect(loaded.corruptFiles[0].fileName == "corrupt.json")

        // F25: verifyArchive reports verifiedFileCount == 0 when payload file is missing
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let missingManifest = ArchiveManifest(
            archiveId: "test-missing",
            providerId: .custom,
            displayName: "missing.gguf",
            metadata: ModelMetadata(),
            originalRoot: "~/x",
            originalRelativePath: "missing.gguf",
            archiveFolderRelativePath: "archives/custom/missing--test",
            archivedAt: Date(),
            totalBytes: 1024,
            files: [ModelFileRecord(relativePath: "missing.gguf", sizeBytes: 1024, sha256: "abc")]
        )
        let report = try await engine.verifyArchive(manifest: missingManifest)
        #expect(report.isHealthy == false)
        #expect(report.verifiedFileCount == 0)
    }

    @Test("F16: preflightRestore skips already-present local Ollama blobs and deduplicates shared batch blobs")
    func preflightRestoreDeduplicatesOllamaBlobs() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        _ = try sandbox.createOllamaSharedBlobFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let ollamaModels = scan.models.filter { $0.providerId == .ollama }.sorted { $0.displayName < $1.displayName }

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = TransferOptions(nasSafetyBufferBytes: 1024 * 1024, localRestoreSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path)

        // Archive only the first tag (shared blob remains locally for tag 2!)
        let manifest1 = try await engine.archive(model: ollamaModels[0], options: opts)
        let restorePreflight1 = await engine.preflightRestore(manifests: [manifest1], options: opts)
        // Must NOT charge the 128 KB shared blob that is already on local disk!
        #expect(restorePreflight1.totalTransferBytes < manifest1.totalBytes)

        // Archive the second tag too (now shared blob is gone locally)
        let manifest2 = try await engine.archive(model: ollamaModels[1], options: opts)
        let batchPreflight = await engine.preflightRestore(manifests: [manifest1, manifest2], options: opts)
        // Batch restore must NOT double-charge the shared 128 KB blob!
        #expect(batchPreflight.totalTransferBytes < manifest1.totalBytes + manifest2.totalBytes)
    }

    @Test("Round-2 fixes: depth-0 loose config.json not grouped, thumbnail.jpg.part rejected, slug cap honored, unique jobId prefix, stale staging pruned")
    func roundTwoRegressionGuards() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        // F3 / F12: Downloads folder with loose config.json + 120KB .gguf + tax-return.pdf must NOT group Downloads as one model
        try sandbox.writeFile("Downloads/config.json", data: Data("{}".utf8))
        try sandbox.writeFile("Downloads/standalone.gguf", data: Data(repeating: 0x12, count: 120_000))
        try sandbox.writeFile("Downloads/tax-return.pdf", data: Data(repeating: 0x34, count: 5_000))
        let downloadsDir = sandbox.homeURL.appendingPathComponent("Downloads").path
        let scanner = StrayModelScanner(claimedRoots: [], minimumSingleFileBytes: 100_000)
        let strays = try await scanner.scan(directory: downloadsDir, env: sandbox.environment())
        #expect(strays.count == 1)
        #expect(strays[0].displayName == "standalone.gguf")
        #expect(strays[0].fileCount == 1)

        // F11: ComfyUI previews/thumbnail.jpg.part must NOT qualify previews/ as a model
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/previews/thumbnail.jpg.part", data: Data(repeating: 0x01, count: 4096))
        try sandbox.writeFile("Documents/ComfyUI/models/checkpoints/previews/readme.txt", data: Data("hi".utf8))
        let registry = ProviderRegistry()
        let comfyScan = await registry.scanAll(env: sandbox.environment())
        #expect(comfyScan.models.filter { $0.providerId == .comfyUI }.isEmpty)

        // F10: sanitizeSlug honors tiny maxUTF8Bytes even on fallback
        let tinySlug = PathHelpers.sanitizeSlug("界", maxUTF8Bytes: 2)
        #expect(tinySlug.utf8.count <= 2)

        // F13: Two distinct models have distinct 8-char resumeJobId prefixes
        let m1 = LocalModel(providerId: .omlx, displayName: "A", rootPath: "/a", relativePath: "A", fullPath: "/a/A", totalBytes: 1, allocatedBytes: 1, fileCount: 1, files: [])
        let m2 = LocalModel(providerId: .omlx, displayName: "B", rootPath: "/a", relativePath: "B", fullPath: "/a/B", totalBytes: 1, allocatedBytes: 1, fileCount: 1, files: [])
        #expect(TransferEngine.resumeJobId(for: m1).prefix(8) != TransferEngine.resumeJobId(for: m2).prefix(8))

        // F6 / F15: Stale file left in staging directory is pruned and NOT committed into final archive
        try sandbox.createOMLXAndMTPLXFixtures()
        let omlxScan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(omlxScan.models.first { $0.providerId == .omlx })
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let jobId = TransferEngine.resumeJobId(for: omlx)
        let staleFile = vault.stagingDirectoryURL(for: jobId).appendingPathComponent("payload/obsolete-removed.txt")
        try FileManager.default.createDirectory(at: staleFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: staleFile)

        let opts = TransferOptions(nasSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path, keepLocalCopyOnArchive: true)
        let manifest = try await engine.archive(model: omlx, options: opts, jobId: jobId)
        let committedStale = vault.payloadDirectoryURL(for: manifest).appendingPathComponent("obsolete-removed.txt")
        #expect(!FileManager.default.fileExists(atPath: committedStale.path))
    }
}
