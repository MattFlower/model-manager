import Foundation
import Testing
@testable import ModelVaultCore

private struct CorruptFirstFileHook: TransferFaultHook {
    func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {}

    func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {
        // Flip 1 byte in the staged file on the NAS before read-back verification!
        var data = try Data(contentsOf: destinationURL)
        guard !data.isEmpty else { return }
        data[0] ^= 0xFF
        try data.write(to: destinationURL)
    }
}

private actor FailOnSecondFileOnceHook: TransferFaultHook {
    private var copiedCount = 0
    private var didFail = false

    func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {
        copiedCount += 1
        if copiedCount == 2 && !didFail {
            didFail = true
            throw TransferError.ioFailure(path: destinationURL.path, underlying: "Simulated SMB disconnect (EIO)")
        }
    }

    func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
}

@Suite("Fault Injection & Safety Guarantees")
struct FaultInjectionTests {
    @Test("Corrupted byte on NAS is caught by read-back SHA-256 and local model stays 100% untouched")
    func catchesSilentDestinationCorruptionAndProtectsLocal() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createOMLXAndMTPLXFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(scan.models.first { $0.providerId == .omlx })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db, faultHook: CorruptFirstFileHook())
        let opts = TransferOptions(
            verificationMode: .fullReadBackSHA256,
            nasSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path
        )

        var caughtVerificationError = false
        do {
            _ = try await engine.archive(model: omlx, options: opts)
        } catch TransferError.verificationFailed {
            caughtVerificationError = true
        }

        #expect(caughtVerificationError == true)
        // Local files MUST remain completely intact!
        #expect(FileManager.default.fileExists(atPath: omlx.fullPath))
        // Vault must NOT have committed an archive manifest
        let manifests = try vault.loadAllManifests()
        #expect(manifests.isEmpty)
    }

    @Test("A damaged Ollama file is caught when a folder with it is archived, even in a transfer that is resumed",
          arguments: [".ollama/models", ".ollama/models/blobs", "weights/store"], [false, true])
    func damagedOllamaFileInFolder(folderPath: String, isResumed: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let blobs = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs")
        let blob = blobs.appendingPathComponent(try sandbox.createOllamaSharedBlobFixtures().sharedBlobName)
        try sandbox.writeFile("weights/readme.txt", data: Data("x".utf8))
        if folderPath == "weights/store" {
            let store = sandbox.homeURL.appendingPathComponent(folderPath)
            try FileManager.default.moveItem(at: blobs, to: store)
            try FileManager.default.createSymbolicLink(at: blobs, withDestinationURL: store)
        }
        try sandbox.writeFile("\(folderPath)/extra.gguf", data: Data(repeating: 1, count: 4096))
        // Ollama doesn't use files with these names as finished downloads, so they can have any contents.
        for name in ["sha256-\(String(repeating: "a", count: 64))-partial", "sha256:\(String(repeating: "a", count: 64))"] {
            try sandbox.writeFile("\(folderPath)/\(name)", data: Data("x".utf8))
        }
        let intact = try Data(contentsOf: blob)
        var damaged = intact
        damaged[0] ^= 0xFF
        try damaged.write(to: blob)

        let scan = await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/.ollama", "~/weights"])
        let folder = try #require(scan.models.first { $0.providerId == .custom && $0.fullPath.hasSuffix("/\(folderPath)") })
        let file = try #require(folder.files.first { $0.relativePath.hasSuffix(blob.lastPathComponent) })
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let options = TransferOptions(nasSafetyBufferBytes: 1024 * 1024)
        if isResumed {
            // Copied by a version of the app that didn't look for damage.
            let jobId = TransferEngine.resumeJobId(for: folder)
            let copy = vault.stagingDirectoryURL(for: jobId).appendingPathComponent("payload/\(file.relativePath)")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try damaged.write(to: copy)
            try await db.saveCheckpoint(FileCheckpoint(
                jobId: jobId, relativePath: file.relativePath, expectedSize: file.sizeBytes,
                sha256: SyntheticSandbox.sha256Hex(damaged), verified: true
            ))
        }

        let error = await #expect(throws: TransferError.self) { try await engine.archive(model: folder, options: options) }
        guard case .verificationFailed(file.relativePath, SyntheticSandbox.sha256Hex(intact), SyntheticSandbox.sha256Hex(damaged)) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try vault.loadAllManifests().isEmpty)
        #expect(try Data(contentsOf: blob) == damaged)
        #expect(folder.files.allSatisfy { FileManager.default.fileExists(atPath: $0.absolutePath ?? "") })

        // As after `ollama pull`.
        try intact.write(to: blob)
        let archive = try await engine.archive(model: folder, options: options)
        #expect(archive.files.count == folder.files.count)
        #expect(!FileManager.default.fileExists(atPath: folder.fullPath))
    }

    @Test("An Ollama model whose tag looks like the name of a blob can be archived, and then the folder that had it",
          arguments: ["manifests", "manifests-v2"])
    func tagLikeBlobName(manifestsFolder: String) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        _ = try sandbox.createOllamaSharedBlobFixtures()
        let tag = "sha256-" + String(repeating: "0", count: 64)
        let root = sandbox.homeURL.appendingPathComponent(".ollama/models")
        let manifest = try Data(contentsOf: root.appendingPathComponent("manifests/registry.ollama.ai/library/llama3/8b"))
        try sandbox.writeFile(".ollama/models/\(manifestsFolder)/registry.ollama.ai/library/demo/\(tag)", data: manifest)
        try sandbox.writeFile(".ollama/models/extra.gguf", data: Data(repeating: 1, count: 4096))
        func scan() async -> [LocalModel] {
            await ProviderRegistry().scanAll(env: sandbox.environment(), customFolders: ["~/.ollama"]).models
        }
        let engine = TransferEngine(vault: VaultStore(rootURL: sandbox.vaultURL), database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(nasSafetyBufferBytes: 1024 * 1024)

        let model = try #require(await scan().first { $0.providerId == .ollama && $0.fullPath.hasSuffix("/demo/\(tag)") })
        #expect(try await engine.archive(model: model, options: options).files.count == model.files.count)
        #expect(!FileManager.default.fileExists(atPath: model.fullPath))

        let folder = try #require(await scan().first { $0.providerId == .custom })
        _ = try await engine.archive(model: folder, options: options)
        #expect(!FileManager.default.fileExists(atPath: folder.fullPath))
    }

    @Test("Mid-transfer SMB error leaves local intact and allows clean resume with same jobId")
    func midTransferFailureCanResumeCleanly() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createOMLXAndMTPLXFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(scan.models.first { $0.providerId == .omlx })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let hook = FailOnSecondFileOnceHook()
        let engine = TransferEngine(vault: vault, database: db, faultHook: hook)
        let opts = TransferOptions(
            verificationMode: .fullReadBackSHA256,
            nasSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path
        )

        let sharedJobId = "resume-job-test-1"

        // First attempt fails on file #2
        var firstFailed = false
        do {
            _ = try await engine.archive(model: omlx, options: opts, jobId: sharedJobId)
        } catch TransferError.ioFailure {
            firstFailed = true
        }
        #expect(firstFailed == true)
        #expect(FileManager.default.fileExists(atPath: omlx.fullPath))
        #expect(vault.listStaleStagingEntries().count == 1)

        // Second attempt resumes cleanly and succeeds!
        let manifest = try await engine.archive(model: omlx, options: opts, jobId: sharedJobId)
        #expect(!FileManager.default.fileExists(atPath: omlx.fullPath))
        #expect(vault.listStaleStagingEntries().isEmpty)
        let scrub = try await engine.verifyArchive(manifest: manifest)
        #expect(scrub.isHealthy)
    }

    @Test("Pre-flight blocks archive when target disk lacks required safety buffer")
    func preflightBlocksInsufficientSpace() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createOMLXAndMTPLXFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let omlx = try #require(scan.models.first { $0.providerId == .omlx })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)

        // Set absurdly large safety buffer (1 exabyte) to force insufficient space check
        let opts = TransferOptions(
            nasSafetyBufferBytes: Int64.max / 2,
            restoreHomeDirectory: sandbox.homeURL.path
        )

        var blocked = false
        do {
            _ = try await engine.archive(model: omlx, options: opts)
        } catch TransferError.preFlightBlocked {
            blocked = true
        }

        #expect(blocked == true)
        #expect(FileManager.default.fileExists(atPath: omlx.fullPath))
    }

    @Test("Vault integrity scrubber catches post-archive bit rot on NAS")
    func scrubberDetectsPostArchiveBitRot() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }

        try sandbox.createComfyUIFixtures()
        let registry = ProviderRegistry()
        let scan = await registry.scanAll(env: sandbox.environment())
        let ckpt = try #require(scan.models.first { $0.displayName == "flux1-dev-fp8.safetensors" })

        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let db = try CatalogDatabase(path: sandbox.dbURL.path)
        let engine = TransferEngine(vault: vault, database: db)
        let opts = TransferOptions(nasSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path)

        let manifest = try await engine.archive(model: ckpt, options: opts)

        // Simulate NAS bit rot
        let archivedFile = vault.payloadDirectoryURL(for: manifest).appendingPathComponent("flux1-dev-fp8.safetensors")
        var bytes = try Data(contentsOf: archivedFile)
        bytes[100] ^= 0xAA
        try bytes.write(to: archivedFile)

        let scrub = try await engine.verifyArchive(manifest: manifest)
        #expect(scrub.isHealthy == false)
        #expect(!scrub.mismatches.isEmpty)
    }
}
