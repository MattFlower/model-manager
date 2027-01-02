import Foundation
import ModelVaultCore
import SQLite3
import Testing
@testable import ModelVaultApp

@MainActor
@Suite("Using a vault in the background", .timeLimit(.minutes(1)))
struct VaultUseTests {
    private let folder: URL
    private let vault: VaultStore
    private let database: CatalogDatabase

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("VaultUseTests-\(UUID().uuidString)", isDirectory: true)
        vault = VaultStore(rootURL: folder.appendingPathComponent("vault", isDirectory: true))
        try FileManager.default.createDirectory(at: vault.rootURL, withIntermediateDirectories: true)
        try vault.ensureInitialized()
        database = try CatalogDatabase(path: folder.appendingPathComponent("catalog.sqlite").path)
    }

    @Test("A transfer isn't started for another vault than the one it was checked for")
    func otherVaultThanChecked() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = await idleState(.nothing, database: database)
        #expect(state.useVault(at: vault.rootURL.path))
        let request = await restoreRequest(state)
        #expect(request.vault.hasSamePath(as: vault))

        #expect(state.useVault(at: "/other"))
        state.executePendingTransfer(request)
        #expect(state.pendingRequest == nil)
        #expect(state.errorAlertMessage?.contains("another vault was chosen") == true)
        #expect(state.errorAlertMessage?.contains("/other") == true)
        #expect(state.transferringEntryIDs.isEmpty)
        #expect(!state.showTransferQueue)

        state.errorAlertMessage = nil
        #expect(state.useVault(at: vault.rootURL.path))
        state.executePendingTransfer(request) // Is possible again with the vault it was checked for.
        #expect(!state.transferringEntryIDs.isEmpty)
        await wait { state.transferringEntryIDs.isEmpty && !state.isScanning }
    }

    @Test("Temporary files are discarded in the background, once, and a transfer waits for that")
    func discard() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: vault.stagingDirectoryURL(for: "job"), withIntermediateDirectories: true)
        let entry = try #require(vault.listStaleStagingEntries().first)
        let removal = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.removeStagingEntry = { _, _ in try removal.ask().get() }
        let state = await idleState(volumes, database: database)
        #expect(state.useVault(at: vault.rootURL.path))
        let request = await restoreRequest(state)

        state.cleanStaleStaging(entry)
        #expect(state.isDiscarding(entry))
        state.cleanStaleStaging(entry)
        await removal.waitUntilAsked(1)
        state.executePendingTransfer(request)
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(removal.askedCount == 1)
        #expect(!removal.wasAskedOnMainThread)
        #expect(state.bannerMessage == nil)
        #expect(state.queuedEntries.count == 1) // The transfer hasn't started with it.
        #expect(state.errorAlertMessage == nil)

        removal.answer(0, .success(()))
        await wait { !state.isDiscarding(entry) }
        await wait { state.errorAlertMessage != nil && !state.isScanning } // The vault lacks the archive to restore.
        #expect(state.transferringEntryIDs.isEmpty)
        #expect(state.bannerMessage?.hasPrefix("Cleaned temporary staging folder job") == true)

        state.errorAlertMessage = nil
        state.cleanStaleStaging(entry)
        await removal.waitUntilAsked(2)
        removal.answer(1, .failure(TestError()))
        await wait { !state.isDiscarding(entry) }
        #expect(state.errorAlertMessage == "It can't be deleted.")
    }

    @Test("Temporary files that are still being discarded in another vault don't hold up a transfer")
    func discardInOtherVault() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: vault.stagingDirectoryURL(for: "job"), withIntermediateDirectories: true)
        let entry = try #require(vault.listStaleStagingEntries().first)
        let removal = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.removeStagingEntry = { _, _ in try removal.ask().get() }
        let state = await idleState(volumes, database: database)
        #expect(state.useVault(at: vault.rootURL.path))
        try await database.saveCheckpoint(checkpoint("discarded"))
        state.cleanStaleStaging(entry)
        await removal.waitUntilAsked(1)

        #expect(state.useVault(at: folder.appendingPathComponent("other").path))
        state.executePendingTransfer(await restoreRequest(state))
        await wait { state.transferringEntryIDs.isEmpty && !state.isScanning }
        #expect(state.errorAlertMessage != nil) // The vault lacks the archive to restore.
        #expect(state.isDiscarding(entry))
        // As if the same model was being archived in the other vault.
        #expect(try await database.fetchCheckpoints(jobId: "job").isEmpty)
        try await database.saveCheckpoint(checkpoint("archived"))
        removal.answer(0, .success(()))
        await wait { !state.isDiscarding(entry) }
        #expect(try await database.fetchCheckpoints(jobId: "job").keys.sorted() == ["archived"])
    }

    @Test("Temporary files aren't discarded while what was saved about them can't be cleared")
    func discardWithLockedCatalog() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: vault.stagingDirectoryURL(for: "job"), withIntermediateDirectories: true)
        let entry = try #require(vault.listStaleStagingEntries().first)
        let state = await idleState(.nothing, database: database)
        #expect(state.useVault(at: vault.rootURL.path))
        try await database.saveCheckpoint(checkpoint("discarded"))

        var other: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent("catalog.sqlite").path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK) // As the command-line tool does when it saves.
        state.cleanStaleStaging(entry)
        await wait { !state.isDiscarding(entry) }
        #expect(state.errorAlertMessage?.contains("locked") == true)
        #expect(state.bannerMessage == nil)
        #expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK)

        state.cleanStaleStaging(entry)
        await wait { !state.isDiscarding(entry) }
        #expect(state.bannerMessage != nil)
        #expect(try await database.fetchCheckpoints(jobId: "job").isEmpty)
    }

    @Test("Whether Finder can show an item is found out in the background")
    func reveal() async {
        defer { try? FileManager.default.removeItem(at: folder) }
        let problem = HeldAnswers<String?>()
        var volumes = VolumeQueries.nothing
        volumes.problemRevealingInFinder = { _ in problem.ask() }
        let state = await idleState(volumes)
        state.revealInFinder(path: "/share/model")
        await problem.waitUntilAsked(1)
        #expect(state.errorAlertMessage == nil)
        problem.answer(0, "Finder can't show it.")
        await wait { state.errorAlertMessage == "Finder can't show it." }
        #expect(!problem.wasAskedOnMainThread)
    }

    @Test("The warning about unreadable archive files says which vault it's about")
    func unreadableIndex() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("damaged".utf8).write(to: vault.indexFileURL(for: "archive"))
        var volumes = VolumeQueries.nothing
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes, database: database)
        #expect(state.useVault(at: vault.rootURL.path))
        await state.syncVaultIndex()
        #expect(state.bannerMessage == "Warning: 1 unreadable archive index file(s) in the vault at \(vault.rootURL.path).")
    }

    private func checkpoint(_ path: String) -> FileCheckpoint {
        FileCheckpoint(jobId: "job", relativePath: path, expectedSize: 1, sha256: String(repeating: "0", count: 64), verified: true)
    }

    /// For an archive that the vault doesn't have, so that the transfer fails.
    private func restoreRequest(_ state: AppState) async -> PendingTransferRequest {
        state.archivedManifests = [ArchiveManifest(
            archiveId: "missing", providerId: .omlx, displayName: "Missing", metadata: ModelMetadata(),
            originalRoot: folder.appendingPathComponent("models").path, originalRelativePath: "missing",
            archiveFolderRelativePath: "archives/omlx/missing", archivedAt: Date(), totalBytes: 1,
            files: [ModelFileRecord(relativePath: "weights", sizeBytes: 1, sha256: String(repeating: "0", count: 64))]
        )]
        state.prepareRestore(entries: state.allEntries)
        await wait { state.pendingRequest != nil }
        return state.pendingRequest!
    }
}

private struct TestError: LocalizedError {
    var errorDescription: String? { "It can't be deleted." }
}
