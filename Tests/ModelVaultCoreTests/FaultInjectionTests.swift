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
