import Foundation
import Testing
@testable import ModelVaultCore

/// `ollama pull` can change which files a model uses after the scan (MM-39).
@Suite("Ollama Models Updated After the Scan")
struct OllamaUpdateTests {
    /// Runs `action` right before the file at `relativePath` is copied to the share.
    private struct BeforeCopyHook: TransferFaultHook {
        let relativePath: String
        let action: @Sendable () throws -> Void

        func beforeCopyFile(relativePath: String, destinationURL: URL) async throws {
            if relativePath == self.relativePath { try action() }
        }
        func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) async throws {}
    }

    /// The `llama3:8b` model of `createOllamaSharedBlobFixtures`, and a vault to archive it to.
    private struct Fixture {
        let sandbox: SyntheticSandbox
        let vault: VaultStore
        let database: CatalogDatabase
        let blobsFolder: URL
        /// A file that only this model uses.
        let oldBlob: URL
        /// The file that `update` replaces it with.
        let newBlob: URL
        private let newData = Data("{\"model\": \"llama3\", \"system\": \"next\"}".utf8)

        init() throws {
            sandbox = try SyntheticSandbox()
            let blobs = try sandbox.createOllamaSharedBlobFixtures()
            vault = VaultStore(rootURL: sandbox.vaultURL)
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            blobsFolder = sandbox.homeURL.appendingPathComponent(".ollama/models/blobs")
            oldBlob = blobsFolder.appendingPathComponent(blobs.uniqueBlob1)
            newBlob = blobsFolder.appendingPathComponent("sha256-" + SyntheticSandbox.sha256Hex(newData))
        }

        func engine(hook: any TransferFaultHook = NoOpFaultHook()) -> TransferEngine {
            TransferEngine(vault: vault, database: database, faultHook: hook)
        }

        /// Calls `onTrash` after an item was moved to `trash`, with where it was.
        func engine(trash: FakeTrash, onTrash: @escaping @Sendable (URL) throws -> Void) -> TransferEngine {
            TransferEngine(vault: vault, database: database, moveToTrash: { url in
                let itemURL = try trash.moveIn(url)
                try onTrash(url)
                return itemURL
            })
        }

        func options(keepLocalCopy: Bool = false, cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify) -> TransferOptions {
            TransferOptions(
                cleanupMode: cleanupMode,
                nasSafetyBufferBytes: 1024 * 1024,
                localRestoreSafetyBufferBytes: 1024 * 1024,
                restoreHomeDirectory: sandbox.homeURL.path,
                keepLocalCopyOnArchive: keepLocalCopy
            )
        }

        func scan(_ name: String = "llama3:8b") async throws -> LocalModel {
            let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
            return try #require(models.first { $0.providerId == .ollama && $0.displayName == name })
        }

        func preview(_ models: [LocalModel]) async -> PreFlightReport {
            await engine().preflightArchive(models: models, options: options(), checkProcesses: false)
        }

        /// Does what `ollama pull` does: adds the new file, and then replaces the manifest. Its length stays the same.
        func update(_ model: LocalModel) throws {
            try newData.write(to: newBlob)
            let manifest = URL(fileURLWithPath: model.fullPath)
            let old = try String(contentsOf: manifest, encoding: .utf8)
            func digest(_ blob: URL) -> String { blob.lastPathComponent.replacingOccurrences(of: "sha256-", with: "sha256:") }
            let new = old.replacingOccurrences(of: digest(oldBlob), with: digest(newBlob))
            try #require(new != old && new.utf8.count == old.utf8.count)
            try Data(new.utf8).write(to: manifest)
        }

        /// `archive` with `data` as its Ollama manifest, on the share too.
        func replacingManifest(of archive: ArchiveManifest, with data: Data) throws -> ArchiveManifest {
            let path = archive.originalRelativePath
            try data.write(to: vault.payloadDirectoryURL(for: archive).appendingPathComponent(path))
            let changed = ArchiveManifest(
                archiveId: archive.archiveId, providerId: archive.providerId,
                displayName: archive.displayName, metadata: archive.metadata, originalRoot: archive.originalRoot,
                originalRelativePath: path, archiveFolderRelativePath: archive.archiveFolderRelativePath,
                archivedAt: archive.archivedAt, totalBytes: archive.totalBytes,
                files: archive.files.map { file in
                    guard file.relativePath == path else { return file }
                    return ModelFileRecord(
                        relativePath: path, sizeBytes: Int64(data.count), sha256: SyntheticSandbox.sha256Hex(data)
                    )
                },
                symlinks: archive.symlinks, ollamaBlobDigests: archive.ollamaBlobDigests, isSingleFile: archive.isSingleFile
            )
            try vault.writeManifestAtomically(changed)
            return changed
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
        func hasLocalCopy(of model: LocalModel) -> Bool { FileManager.default.fileExists(atPath: model.fullPath) }
    }

    private func expectLocalContentChanged(_ body: () async throws -> Void) async {
        await #expect {
            try await body()
        } throws: { error in
            if case TransferError.localContentChanged = error { true } else { false }
        }
    }

    @Test("An Ollama model that was updated after the scan isn't archived", arguments: [false, true])
    func updatedBeforeArchiving(keepsLocalCopy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        try fixture.update(model)

        await expectLocalContentChanged {
            _ = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: keepsLocalCopy))
        }
        #expect(fixture.hasLocalCopy(of: model))
        #expect(fixture.exists(fixture.oldBlob) && fixture.exists(fixture.newBlob))
        #expect(try fixture.vault.loadAllManifests().isEmpty)
        #expect(fixture.vault.listStaleStagingEntries().isEmpty) // It stopped before copying anything.

        // After another scan, it can be archived, and the archive has every file.
        let updated = try await fixture.scan()
        let archive = try await fixture.engine().archive(model: updated, options: fixture.options())
        #expect(!fixture.hasLocalCopy(of: model) && !fixture.exists(fixture.newBlob))
        _ = try await fixture.engine().restore(manifest: archive, options: fixture.options())
        #expect(try await fixture.scan().hasIncompleteFiles == false)
        #expect(fixture.exists(fixture.newBlob))
    }

    // MARK: - The check before archiving (MM-50)

    private func expectHeldBack(_ report: PreFlightReport, because reason: String) throws {
        #expect(report.hasBlockingIssues)
        #expect(report.archiveOrder.isEmpty)
        #expect(report.modelNames == ["llama3:8b"])
        #expect(report.totalTransferBytes == 0 && report.reclaimableLocalBytes == 0 && report.sharedLocalBytesRetained == 0)
        #expect(report.dryRunOperations.isEmpty)
        #expect(report.warnings.count == 1) // Nothing else matters for a model that can't be archived.
        let warning = try #require(report.warnings.first)
        #expect(warning.severity == .blockingModel)
        #expect(warning.title == "llama3:8b can't be archived")
        #expect(warning.detail.contains("(\(reason))"))
    }

    @Test("The check before archiving says that an Ollama model that was updated after the scan can't be archived")
    func previewOfUpdatedModel() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let before = await fixture.preview([model])
        #expect(!before.hasBlockingIssues && before.archiveOrder == [0] && before.blockingWarnings.isEmpty)

        try fixture.update(model)
        try expectHeldBack(await fixture.preview([model]), because: "manifest names different files")
        // After another scan, it can be archived.
        let updated = await fixture.preview([try await fixture.scan()])
        #expect(!updated.hasBlockingIssues && updated.archiveOrder == [0] && updated.blockingWarnings.isEmpty)
    }

    @Test("The check before archiving says that an Ollama model whose manifest can't be read or is gone can't be archived",
          arguments: [false, true])
    func previewOfUnreadableModel(isGone: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let manifest = URL(fileURLWithPath: model.fullPath)
        if isGone {
            try FileManager.default.removeItem(at: manifest)
        } else {
            try Data().write(to: manifest)
        }
        try expectHeldBack(await fixture.preview([model]), because: "manifest can't be read")
    }

    @Test("The check before archiving says that an Ollama model can't be archived if a file it lacked was downloaded")
    func previewOfModelWithDownloadedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let data = try Data(contentsOf: fixture.oldBlob)
        try FileManager.default.removeItem(at: fixture.oldBlob)
        let incomplete = try await fixture.scan()
        #expect(await !fixture.preview([incomplete]).hasBlockingIssues)
        try data.write(to: fixture.oldBlob)
        try expectHeldBack(
            await fixture.preview([incomplete]), because: "new local file(s): blobs/\(fixture.oldBlob.lastPathComponent)"
        )
    }

    enum ChangedFile: CaseIterable {
        case deletedBlob, shortenedBlob
        /// It still names the same files.
        case manifestWithSpaceAtEnd
    }

    @Test("An Ollama model with a file that is gone or has another size than in the scan can't be archived (MM-72)",
          arguments: ChangedFile.allCases, [false, true])
    func previewOfModelWithChangedFile(change: ChangedFile, keepsLocalCopy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let reason: String
        switch change {
        case .deletedBlob:
            try FileManager.default.removeItem(at: fixture.oldBlob)
            reason = "missing local file(s): blobs/\(fixture.oldBlob.lastPathComponent)"
        case .shortenedBlob:
            try Data(contentsOf: fixture.oldBlob).dropLast().write(to: fixture.oldBlob)
            reason = "blobs/\(fixture.oldBlob.lastPathComponent) size changed on disk"
        case .manifestWithSpaceAtEnd:
            let manifest = URL(fileURLWithPath: model.fullPath)
            try (Data(contentsOf: manifest) + Data(" ".utf8)).write(to: manifest)
            reason = "\(model.relativePath) size changed on disk"
        }
        try expectHeldBack(await fixture.preview([model]), because: reason)
        await expectLocalContentChanged {
            _ = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: keepsLocalCopy))
        }
        #expect(fixture.hasLocalCopy(of: model))
        #expect(try fixture.vault.loadAllManifests().isEmpty)
        #expect(fixture.vault.listStaleStagingEntries().isEmpty) // It stopped before copying anything.

        // After another scan, it can be archived, unless a file is damaged.
        let rescanned = try await fixture.scan()
        #expect(rescanned.hasIncompleteFiles == (change == .deletedBlob))
        let report = await fixture.preview([rescanned])
        #expect(!report.hasBlockingIssues && report.archiveOrder == [0] && report.blockingWarnings.isEmpty)
        guard change != .shortenedBlob else { return }
        _ = try await fixture.engine().archive(model: rescanned, options: fixture.options(keepLocalCopy: keepsLocalCopy))
        #expect(fixture.hasLocalCopy(of: model) == keepsLocalCopy)
    }

    @Test("An updated Ollama model doesn't keep the rest of a selection from being archived", arguments: [false, true])
    func previewOfSelectionWithUpdatedModel(updatedIsFirst: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let outdated = try await fixture.scan()
        let other = try await fixture.scan("llama3-coder:8b")
        try fixture.update(outdated)

        let selection = updatedIsFirst ? [outdated, other] : [other, outdated]
        let report = await fixture.preview(selection)
        #expect(!report.hasBlockingIssues)
        #expect(report.archiveOrder.map { selection[$0].id } == [other.id])
        #expect(report.modelNames == selection.map(\.displayName))
        #expect(report.blockingWarnings.map(\.title) == ["llama3:8b can't be archived"])
        #expect(!report.leavesOutOverlappingModels) // Keeping the local copies wouldn't help.
        // The files that both use are copied for the other model, and stay on the Mac for the updated one.
        let alone = await fixture.preview([other])
        #expect(alone.totalTransferBytes == other.totalBytes && alone.sharedLocalBytesRetained > 0)
        #expect(report.totalTransferBytes == alone.totalTransferBytes)
        #expect(report.reclaimableLocalBytes == alone.reclaimableLocalBytes)
        #expect(report.sharedLocalBytesRetained == alone.sharedLocalBytesRetained)
        #expect(report.dryRunOperations.map(\.verb) == alone.dryRunOperations.map(\.verb))

        _ = try await fixture.engine().archive(model: other, options: fixture.options())
        #expect(!fixture.hasLocalCopy(of: other) && fixture.hasLocalCopy(of: outdated))
        #expect(try await fixture.scan().hasIncompleteFiles == false)
    }

    // MARK: - Updates while archiving

    @Test("An Ollama model that is updated just before its manifest is copied doesn't replace its older archive")
    func updatedWhileArchiving() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let older = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))

        let hook = BeforeCopyHook(relativePath: model.relativePath) { try fixture.update(model) }
        await expectLocalContentChanged {
            _ = try await fixture.engine(hook: hook).archive(model: model, options: fixture.options())
        }
        #expect(fixture.hasLocalCopy(of: model))
        #expect(fixture.exists(fixture.oldBlob) && fixture.exists(fixture.newBlob))
        #expect(try fixture.vault.loadAllManifests().map(\.archiveId) == [older.archiveId])
        #expect(try await fixture.engine().verifyArchive(manifest: older).isHealthy)
    }

    @Test("An Ollama model that is deleted after its files were copied is still archived (MM-72)")
    func deletedWhileArchiving() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let last = try #require(model.files.last)
        let copied = model.files.dropLast().compactMap(\.absolutePath)
        try #require(copied.contains(model.fullPath) && copied.count == 2)

        let hook = BeforeCopyHook(relativePath: last.relativePath) {
            for path in copied { try FileManager.default.removeItem(atPath: path) }
        }
        let archive = try await fixture.engine(hook: hook).archive(model: model, options: fixture.options(keepLocalCopy: true))
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isHealthy)
        _ = try await fixture.engine().restore(manifest: archive, options: fixture.options())
        #expect(try await fixture.scan().hasIncompleteFiles == false)
    }

    @Test("An Ollama model whose manifest became unreadable after the scan isn't archived")
    func manifestIsUnreadable() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let manifest = URL(fileURLWithPath: model.fullPath)
        try Data(repeating: 0x20, count: Data(contentsOf: manifest).count).write(to: manifest)

        await expectLocalContentChanged {
            _ = try await fixture.engine().archive(model: model, options: fixture.options())
        }
        #expect(fixture.hasLocalCopy(of: model) && fixture.exists(fixture.oldBlob))
        #expect(try fixture.vault.loadAllManifests().isEmpty)
    }

    @Test("Cleanup with an outdated scan keeps an Ollama model, because it would leave the new files behind")
    func freeingSpaceWithOutdatedScan() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let outdated = try await fixture.scan()
        try fixture.update(outdated)
        let updated = try await fixture.scan()
        let archive = try await fixture.engine().archive(model: updated, options: fixture.options(keepLocalCopy: true))

        await expectLocalContentChanged {
            _ = try await fixture.engine().freeLocalSpaceIfArchived(model: outdated, manifest: archive)
        }
        #expect(fixture.hasLocalCopy(of: updated) && fixture.exists(fixture.newBlob))

        _ = try await fixture.engine().freeLocalSpaceIfArchived(model: updated, manifest: archive)
        #expect(!fixture.hasLocalCopy(of: updated) && !fixture.exists(fixture.newBlob))
    }

    @Test("A file that an Ollama model lacked in the scan is not deleted if the archive doesn't have it")
    func missingFileWasDownloaded() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let data = try Data(contentsOf: fixture.oldBlob)
        try FileManager.default.removeItem(at: fixture.oldBlob)
        let incomplete = try await fixture.scan()
        try #require(incomplete.hasIncompleteFiles)
        let archive = try await fixture.engine().archive(model: incomplete, options: fixture.options(keepLocalCopy: true))

        try data.write(to: fixture.oldBlob)
        await expectLocalContentChanged {
            _ = try await fixture.engine().archive(model: incomplete, options: fixture.options())
        }
        let complete = try await fixture.scan()
        try #require(!complete.hasIncompleteFiles)
        await expectLocalContentChanged {
            _ = try await fixture.engine().freeLocalSpaceIfArchived(model: complete, manifest: archive)
        }
        #expect(fixture.hasLocalCopy(of: complete) && fixture.exists(fixture.oldBlob))
    }

    enum SpecialCase: CaseIterable {
        case none
        /// Another model whose manifest can't be read is added during cleanup.
        case otherManifestIsUnreadable
        /// The model's manifest names the missing file twice, once in capitals.
        case digestIsInBothCases
    }

    /// Cleanup removes the manifest first, so the test can add the file once that is in the Trash.
    @Test("A missing file of an Ollama model that finishes downloading during cleanup stays (MM-51)",
          arguments: [false, true], SpecialCase.allCases)
    func missingFileIsDownloadedDuringCleanup(archivesFirst: Bool, specialCase: SpecialCase) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let data = try Data(contentsOf: fixture.oldBlob)
        try FileManager.default.removeItem(at: fixture.oldBlob)
        // Then no other model uses any of the files.
        let others = await ProviderRegistry().scanAll(env: fixture.sandbox.environment()).models
            .filter { $0.providerId == .ollama && $0.displayName != "llama3:8b" }
        for other in others { try FileManager.default.removeItem(atPath: other.fullPath) }
        let missingName = fixture.oldBlob.lastPathComponent
        if specialCase == .digestIsInBothCases {
            let manifest = URL(fileURLWithPath: try await fixture.scan().fullPath)
            let hash = String(missingName.dropFirst("sha256-".count))
            let old = try String(contentsOf: manifest, encoding: .utf8)
            let new = old.replacing(#/"layers"\s*:\s*\[/#) { "\($0.output){\"digest\": \"sha256:\(hash.uppercased())\"}, " }
            try #require(new != old)
            try Data(new.utf8).write(to: manifest)
        }
        let model = try await fixture.scan()
        try #require(model.hasIncompleteFiles)
        let missingNames = Set(model.ollamaBlobDigests.filter { $0.lowercased() == missingName })
        try #require(missingNames.count == (specialCase == .digestIsInBothCases ? 2 : 1))
        let archivedBlobs = Set(model.ollamaBlobDigests).subtracting(missingNames)
        try #require(!archivedBlobs.isEmpty)

        let trash = FakeTrash(folder: fixture.sandbox.baseURL.appendingPathComponent("trash"))
        let manifestName = URL(fileURLWithPath: model.fullPath).lastPathComponent
        let otherManifest = fixture.blobsFolder.deletingLastPathComponent()
            .appendingPathComponent("manifests/registry.ollama.ai/library/other/latest")
        let engine = fixture.engine(trash: trash) { [oldBlob = fixture.oldBlob] trashed in
            guard trashed.lastPathComponent == manifestName else { return }
            try data.write(to: oldBlob)
            guard specialCase == .otherManifestIsUnreadable else { return }
            try FileManager.default.createDirectory(at: otherManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{".utf8).write(to: otherManifest)
        }
        let archive = try await engine.archive(
            model: model, options: fixture.options(keepLocalCopy: archivesFirst, cleanupMode: .moveToTrash)
        )
        if archivesFirst {
            _ = try await engine.freeLocalSpaceIfArchived(model: model, manifest: archive, cleanupMode: .moveToTrash)
        }
        #expect(!fixture.hasLocalCopy(of: model))
        #expect(fixture.exists(fixture.oldBlob))
        #expect(Set(trash.items) == (specialCase == .otherManifestIsUnreadable ? [] : archivedBlobs).union([manifestName]))
        let audit = try #require(
            try await fixture.database.fetchAuditLog().first { $0.action == (archivesFirst ? "delete_local" : "archive") }
        )
        let note = ". 1 file(s) in blobs/ stayed on the Mac, because the archive lacks them: "
        #expect(missingNames.contains { audit.detail.contains(note + $0) })
        #expect(audit.detail.contains(". Its files in blobs/ stayed on the Mac") == (specialCase == .otherManifestIsUnreadable))

        // The archive brings back the rest. If the volume doesn't ignore case, the file in capitals is still missing.
        func isMissing(_ name: String) -> Bool { !fixture.exists(fixture.blobsFolder.appendingPathComponent(name)) }
        let stillMissing = missingNames.filter(isMissing)
        _ = try await fixture.engine().restore(manifest: archive, options: fixture.options())
        #expect(try await fixture.scan().ollamaBlobDigests.filter(isMissing) == stillMissing.sorted())
    }

    @Test("An Ollama model that still lacks a file can be archived as it is")
    func missingFileIsStillMissing() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.oldBlob)
        let model = try await fixture.scan()
        try #require(model.hasIncompleteFiles)

        _ = try await fixture.engine().archive(model: model, options: fixture.options())
        #expect(!fixture.hasLocalCopy(of: model))
    }

    // MARK: - Verifying archives that lack a file (MM-43)

    @Test("Verifying the archive of an Ollama model that lacked a file names the file, and can still free the same local copy")
    func verifyingArchiveOfIncompleteModel() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        try FileManager.default.removeItem(at: fixture.oldBlob)
        let model = try await fixture.scan()
        let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))

        let report = try await fixture.engine().verifyArchive(manifest: archive)
        #expect(!report.isHealthy && report.isIntact)
        #expect(report.verifiedFileCount == archive.files.count)
        #expect(report.mismatches == [
            "Not in archive: blobs/\(fixture.oldBlob.lastPathComponent), which \(model.relativePath) needs",
        ])

        _ = try await fixture.engine().freeLocalSpaceIfArchived(model: model, manifest: archive)
        #expect(!fixture.hasLocalCopy(of: model))
        let deletion = try #require(try await fixture.database.fetchAuditLog().first { $0.action == "delete_local" })
        #expect(deletion.detail.hasSuffix(
            ". The archive lacks 1 file(s) that the model needs, and so did the local copy when it was checked"
        ))
    }

    @Test("Verifying an archive with a newer Ollama manifest than its files names the new file", arguments: [false, true])
    func verifyingArchiveWithNewerManifest(anotherArchiveHasFile: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let outdated = try await fixture.scan()
        let complete = try await fixture.engine().archive(model: outdated, options: fixture.options(keepLocalCopy: true))
        #expect(try await fixture.engine().verifyArchive(manifest: complete).isHealthy)
        try fixture.update(outdated)
        let updated = try await fixture.scan()
        // What older app versions saved if the update came between the scan and copying the manifest.
        let archive = try fixture.replacingManifest(of: complete, with: Data(contentsOf: URL(fileURLWithPath: updated.fullPath)))
        if anotherArchiveHasFile {
            try FileManager.default.copyItem(at: fixture.newBlob, to: fixture.vault.ollamaBlobURL(for: fixture.newBlob.lastPathComponent))
        }

        let report = try await fixture.engine().verifyArchive(manifest: archive)
        #expect(!report.isHealthy)
        #expect(report.mismatches == [
            "Not in archive: blobs/\(fixture.newBlob.lastPathComponent), which \(updated.relativePath) needs",
        ])
        await expectLocalContentChanged {
            _ = try await fixture.engine().freeLocalSpaceIfArchived(model: updated, manifest: archive)
        }
        #expect(fixture.hasLocalCopy(of: updated) && fixture.exists(fixture.newBlob))
    }

    @Test("An archive whose Ollama manifest can't be read isn't healthy and can't be used to free the local copy")
    func verifyingArchiveWithUnreadableManifest() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let complete = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        let archive = try fixture.replacingManifest(of: complete, with: Data("{}".utf8))

        let report = try await fixture.engine().verifyArchive(manifest: archive)
        #expect(!report.isHealthy && !report.isIntact)
        #expect(report.mismatches == [
            "Can't be read: \(model.relativePath), so files that it names may not be in the archive",
        ])
        let error = try #require(await #expect(throws: TransferError.self) {
            _ = try await fixture.engine().freeLocalSpaceIfArchived(model: model, manifest: archive)
        })
        #expect(error.localizedDescription == "The archive of llama3:8b has problems, so it can't stand in for the local copy: "
            + "\(report.mismatches[0]). Local copy was NOT deleted.")
        #expect(fixture.hasLocalCopy(of: model))
    }

    @Test("If files of the archive are missing, the error when freeing the local copy names them (MM-71)")
    func freeingSpaceWithDamagedArchive() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        try FileManager.default.removeItem(at: fixture.vault.payloadDirectoryURL(for: archive))
        for blob in archive.archivedOllamaBlobNames { try FileManager.default.removeItem(at: fixture.vault.ollamaBlobURL(for: blob)) }

        let error = try #require(await #expect(throws: TransferError.self) {
            _ = try await fixture.engine().freeLocalSpaceIfArchived(model: model, manifest: archive)
        })
        let named = archive.files.map { "Missing file: \($0.relativePath)" }.joined(separator: "; ")
        #expect(error.localizedDescription == "The archive of llama3:8b has problems, so it can't stand in for the local copy: "
            + "\(named). Local copy was NOT deleted.")
        #expect(fixture.hasLocalCopy(of: model))
    }

    @Test("Verifying reports a damaged file of an Ollama archive only once", arguments: [false, true])
    func verifyingDamagedArchive(damagesManifest: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        if damagesManifest {
            try Data("{}".utf8).write(to: fixture.vault.payloadDirectoryURL(for: archive).appendingPathComponent(model.relativePath))
        } else {
            try FileManager.default.removeItem(at: fixture.vault.ollamaBlobURL(for: fixture.oldBlob.lastPathComponent))
        }

        let report = try await fixture.engine().verifyArchive(manifest: archive)
        #expect(!report.isIntact)
        #expect(report.mismatches.count == 1)
        #expect(report.mismatches.first?.hasPrefix(damagesManifest ? "Size mismatch on manifests/" : "Missing file: blobs/") == true)
    }

    enum PoolDamage: CaseIterable { case changedByte, truncated, brokenLink, unreadable }

    @Test("Archiving an Ollama model again repairs a damaged file in ollama-blobs/ (MM-84)", arguments: PoolDamage.allCases)
    func repairsDamagedPoolFile(damage: PoolDamage) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let shared = try #require(model.files.first { $0.isSharedBlob && $0.relativePath.hasPrefix("blobs/") })
        let name = String(shared.relativePath.dropFirst("blobs/".count))
        let pooled = fixture.vault.ollamaBlobURL(for: name)
        // Another archive that uses the same file.
        let other = try await fixture.engine().archive(
            model: try await fixture.scan("llama3-coder:8b"), options: fixture.options(keepLocalCopy: true)
        )
        _ = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))

        let good = try Data(contentsOf: pooled)
        switch damage {
        case .changedByte:
            var bad = good
            bad[bad.startIndex] ^= 0xFF
            try bad.write(to: pooled)
        case .truncated:
            try good.dropLast().write(to: pooled)
        case .unreadable:
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: pooled.path)
        case .brokenLink:
            try FileManager.default.removeItem(at: pooled)
            try FileManager.default.createSymbolicLink(atPath: pooled.path, withDestinationPath: "gone")
        }

        // The check before archiving can't tell that a file with the right size is damaged.
        let operation = try #require(await fixture.preview([model]).dryRunOperations.first { $0.destination == pooled.path })
        #expect(operation.verb == ([.changedByte, .unreadable].contains(damage) ? "DEDUP_SKIP" : "COPY+VERIFY"))

        let archive = try await fixture.engine().archive(model: model, options: fixture.options())
        #expect(!fixture.hasLocalCopy(of: model))
        #expect(try Data(contentsOf: pooled) == good)
        #expect(throws: (any Error).self) { try FileManager.default.destinationOfSymbolicLink(atPath: pooled.path) }
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
        #expect(try await fixture.engine().verifyArchive(manifest: other).isIntact)
        #expect(fixture.vault.listStaleStagingEntries().isEmpty)
    }

    @Test("Archiving an Ollama model replaces a link in ollama-blobs/ with the file, even if it leads to the local one (MM-84)")
    func replacesLinkToLocalFile() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        _ = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        let pooled = fixture.vault.ollamaBlobURL(for: fixture.oldBlob.lastPathComponent)
        let good = try Data(contentsOf: pooled)
        try FileManager.default.removeItem(at: pooled)
        try FileManager.default.createSymbolicLink(at: pooled, withDestinationURL: fixture.oldBlob)

        let operation = try #require(await fixture.preview([model]).dryRunOperations.first { $0.destination == pooled.path })
        #expect(operation.verb == "COPY+VERIFY")
        let archive = try await fixture.engine().archive(model: model, options: fixture.options())
        #expect(!fixture.exists(fixture.oldBlob))
        #expect(try Data(contentsOf: pooled) == good)
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
    }

    @Test("A link that was left in .staging isn't moved to ollama-blobs/ (MM-84)")
    func replacesStagedLink() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let name = fixture.oldBlob.lastPathComponent
        let jobId = TransferEngine.resumeJobId(for: model)
        let staging = fixture.vault.stagingDirectoryURL(for: jobId).appendingPathComponent("ollama-blobs")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let size = try Data(contentsOf: fixture.oldBlob).count
        let target = String(repeating: "t", count: size)
        try FileManager.default.createSymbolicLink(atPath: staging.appendingPathComponent(name).path, withDestinationPath: target)
        // The link's own size is that of the file, so only its type shows that the copy can't be resumed.
        try Data(contentsOf: fixture.oldBlob).write(to: staging.appendingPathComponent(target))
        try await fixture.database.saveCheckpoint(FileCheckpoint(
            jobId: jobId, relativePath: "blobs/\(name)", expectedSize: Int64(size),
            sha256: String(name.dropFirst("sha256-".count)), verified: true
        ))
        let pooled = fixture.vault.ollamaBlobURL(for: name)
        let operation = try #require(await fixture.preview([model]).dryRunOperations.first { $0.destination == pooled.path })
        #expect(operation.verb == "COPY+VERIFY")

        let archive = try await fixture.engine().archive(model: model, options: fixture.options())
        #expect(throws: (any Error).self) {
            try FileManager.default.destinationOfSymbolicLink(atPath: pooled.path)
        }
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
    }

    @Test("A damaged local file isn't moved to ollama-blobs/ when a transfer resumes (MM-84)", arguments: [false, true])
    func resumingWithDamagedFile(scanLacksSHA: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        var model = try await fixture.scan()
        if scanLacksSHA {
            model = LocalModel(
                providerId: model.providerId, displayName: model.displayName, rootPath: model.rootPath,
                relativePath: model.relativePath, fullPath: model.fullPath, totalBytes: model.totalBytes,
                allocatedBytes: model.allocatedBytes, fileCount: model.fileCount,
                files: model.files.map {
                    ModelFileRecord(relativePath: $0.relativePath, absolutePath: $0.absolutePath, sizeBytes: $0.sizeBytes)
                },
                ollamaBlobDigests: model.ollamaBlobDigests
            )
        }
        let name = fixture.oldBlob.lastPathComponent
        let jobId = TransferEngine.resumeJobId(for: model)
        var bad = try Data(contentsOf: fixture.oldBlob)
        bad[bad.startIndex] ^= 0xFF
        let staging = fixture.vault.stagingDirectoryURL(for: jobId).appendingPathComponent("ollama-blobs")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try bad.write(to: staging.appendingPathComponent(name))
        try await fixture.database.saveCheckpoint(FileCheckpoint(
            jobId: jobId, relativePath: "blobs/\(name)", expectedSize: Int64(bad.count),
            sha256: SyntheticSandbox.sha256Hex(bad), verified: true
        ))
        // The staged copy has other contents than the file's name says, so it can't be used.
        let pooled = fixture.vault.ollamaBlobURL(for: name)
        let operation = try #require(await fixture.preview([model]).dryRunOperations.first { $0.destination == pooled.path })
        #expect(operation.verb == "COPY+VERIFY")

        try bad.write(to: fixture.oldBlob)
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine().archive(model: model, options: fixture.options())
        }
        #expect(!fixture.exists(fixture.vault.ollamaBlobURL(for: name)))
        #expect(fixture.hasLocalCopy(of: model))
    }

    @Test("A hard link to the local file that was left in .staging is replaced with a copy (MM-84)", arguments: [false, true])
    func replacesStagedHardLink(hasCheckpoint: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        let name = fixture.oldBlob.lastPathComponent
        let good = try Data(contentsOf: fixture.oldBlob)
        let jobId = TransferEngine.resumeJobId(for: model)
        let staging = fixture.vault.stagingDirectoryURL(for: jobId).appendingPathComponent("ollama-blobs")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: fixture.oldBlob, to: staging.appendingPathComponent(name))
        if hasCheckpoint {
            try await fixture.database.saveCheckpoint(FileCheckpoint(
                jobId: jobId, relativePath: "blobs/\(name)", expectedSize: Int64(good.count),
                sha256: SyntheticSandbox.sha256Hex(good), verified: true
            ))
        }
        let pooled = fixture.vault.ollamaBlobURL(for: name)
        #expect(await fixture.preview([model]).dryRunOperations.contains { $0.verb == "COPY+VERIFY" && $0.destination == pooled.path })

        let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        #expect(try Data(contentsOf: fixture.oldBlob) == good)
        #expect(PathHelpers.hardLinkID(ofFileAt: fixture.oldBlob) == nil)
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
    }

    @Test("A hard link to the local file in ollama-blobs/ is replaced with a copy (MM-84)")
    func replacesHardLinkToLocalFile() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let model = try await fixture.scan()
        _ = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        let pooled = fixture.vault.ollamaBlobURL(for: fixture.oldBlob.lastPathComponent)
        try FileManager.default.removeItem(at: pooled)
        try FileManager.default.linkItem(at: fixture.oldBlob, to: pooled)

        let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
        #expect(PathHelpers.hardLinkID(ofFileAt: pooled) == nil)
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
    }

    @Test("A link to the local file of another provider's model that was left in .staging is replaced with a copy (MM-84)",
          arguments: [false, true])
    func replacesStagedLinkOfOtherProvider(isHardLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        // As long as the path in the link, so that the link has the same size as the file.
        let source = sandbox.homeURL.appendingPathComponent(".omlx/models/org/A/model.safetensors")
        try sandbox.writeFile(".omlx/models/org/A/model.safetensors", data: Data(repeating: 1, count: source.path.utf8.count))
        let data = try Data(contentsOf: source)
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first)
        let file = try #require(model.files.first)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let jobId = TransferEngine.resumeJobId(for: model)
        let staged = vault.stagingDirectoryURL(for: jobId).appendingPathComponent("payload/\(file.relativePath)")
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isHardLink {
            try FileManager.default.linkItem(at: source, to: staged)
        } else {
            try FileManager.default.createSymbolicLink(atPath: staged.path, withDestinationPath: source.path)
        }
        try await database.saveCheckpoint(FileCheckpoint(
            jobId: jobId, relativePath: file.relativePath, expectedSize: Int64(data.count),
            sha256: SyntheticSandbox.sha256Hex(data), verified: true
        ))

        let archive = try await TransferEngine(vault: vault, database: database).archive(model: model, options: TransferOptions(
            nasSafetyBufferBytes: 1024 * 1024, restoreHomeDirectory: sandbox.homeURL.path, keepLocalCopyOnArchive: true
        ))
        let archived = vault.payloadDirectoryURL(for: archive).appendingPathComponent(file.relativePath)
        #expect(throws: (any Error).self) { try FileManager.default.destinationOfSymbolicLink(atPath: archived.path) }
        #expect(PathHelpers.hardLinkID(ofFileAt: source) == nil)
        #expect(try Data(contentsOf: source) == data && Data(contentsOf: archived) == data)
    }

    @Test("A linked Ollama manifest whose name isn't a SHA-256 is archived, but doesn't replace another file (MM-84)",
          arguments: ["sha256-ABCD", "manifest"])
    func linkedManifestWithOtherName(name: String) async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifest = URL(fileURLWithPath: try await fixture.scan().fullPath)
        let blob = fixture.blobsFolder.appendingPathComponent(name)
        try FileManager.default.moveItem(at: manifest, to: blob)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: blob)
        let model = try await fixture.scan()
        #expect(try #require(model.files.first { $0.relativePath == "blobs/\(name)" }).sha256 == nil)

        // The second time, the file is there already.
        for _ in 0..<2 {
            let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
            #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
        }

        // A link to the local file isn't another file, so a copy replaces it.
        let pooled = fixture.vault.ollamaBlobURL(for: name)
        for isHardLink in [false, true] {
            try FileManager.default.removeItem(at: pooled)
            if isHardLink {
                try FileManager.default.linkItem(at: blob, to: pooled)
            } else {
                try FileManager.default.createSymbolicLink(at: pooled, withDestinationURL: blob)
            }
            let archive = try await fixture.engine().archive(model: model, options: fixture.options(keepLocalCopy: true))
            #expect(throws: (any Error).self) { try FileManager.default.destinationOfSymbolicLink(atPath: pooled.path) }
            #expect(PathHelpers.hardLinkID(ofFileAt: pooled) == nil)
            #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
        }

        let other = Data("of another archive".utf8)
        try other.write(to: pooled)
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine().archive(model: model, options: fixture.options())
        }
        #expect(try Data(contentsOf: pooled) == other)
        #expect(fixture.hasLocalCopy(of: model) && fixture.exists(blob))
    }

    @Test("A linked Ollama manifest whose name isn't a SHA-256 doesn't replace a file that was saved during the transfer (MM-84)")
    func linkedManifestSavedMeanwhile() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let manifest = URL(fileURLWithPath: try await fixture.scan().fullPath)
        let blob = fixture.blobsFolder.appendingPathComponent("manifest")
        try FileManager.default.moveItem(at: manifest, to: blob)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: blob)
        let model = try await fixture.scan()

        let pooled = fixture.vault.ollamaBlobURL(for: "manifest")
        let other = Data("of another archive".utf8)
        let hook = BeforeCopyHook(relativePath: "blobs/manifest") { try other.write(to: pooled) }
        await #expect(throws: TransferError.self) {
            _ = try await fixture.engine(hook: hook).archive(model: model, options: fixture.options())
        }
        #expect(try Data(contentsOf: pooled) == other)
        #expect(fixture.hasLocalCopy(of: model) && fixture.exists(blob))
        #expect(try fixture.vault.loadAllManifests().isEmpty)
    }

    @Test("An interrupted transfer of a file whose name has an uppercase SHA-256 can be resumed (MM-84)")
    func resumingFileWithUppercaseName() async throws {
        let fixture = try Fixture()
        defer { fixture.sandbox.cleanup() }
        let sha = String(fixture.oldBlob.lastPathComponent.dropFirst("sha256-".count))
        let name = "sha256-" + sha.uppercased()
        let manifest = URL(fileURLWithPath: try await fixture.scan().fullPath)
        let text = try String(contentsOf: manifest, encoding: .utf8)
        try Data(text.replacingOccurrences(of: sha, with: sha.uppercased()).utf8).write(to: manifest)
        try FileManager.default.moveItem(at: fixture.oldBlob, to: fixture.blobsFolder.appendingPathComponent(name))
        let model = try await fixture.scan()

        let data = try Data(contentsOf: fixture.blobsFolder.appendingPathComponent(name))
        let jobId = TransferEngine.resumeJobId(for: model)
        let staging = fixture.vault.stagingDirectoryURL(for: jobId).appendingPathComponent("ollama-blobs")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try data.write(to: staging.appendingPathComponent(name))
        try await fixture.database.saveCheckpoint(FileCheckpoint(
            jobId: jobId, relativePath: "blobs/\(name)", expectedSize: Int64(data.count), sha256: sha, verified: true
        ))

        let operations = await fixture.preview([model]).dryRunOperations
        #expect(operations.contains { $0.verb == "RESUME_SKIP" && $0.destination?.hasSuffix(name) == true })
        let archive = try await fixture.engine().archive(model: model, options: fixture.options())
        #expect(try await fixture.engine().verifyArchive(manifest: archive).isIntact)
    }

    @Test("Copying a file replaces a link to it at the destination (MM-84)", arguments: [false, true])
    func copyingOntoLinkToSource(isHardLink: Bool) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let source = sandbox.homeURL.appendingPathComponent("source")
        let destination = sandbox.homeURL.appendingPathComponent("destination")
        let data = Data("weights".utf8)
        try data.write(to: source)
        if isHardLink {
            try FileManager.default.linkItem(at: source, to: destination)
        } else {
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: source)
        }

        let result = try await FileHasher.copyAndHash(from: source, to: destination)
        #expect(result.sha256 == SyntheticSandbox.sha256Hex(data))
        #expect(try Data(contentsOf: source) == data && Data(contentsOf: destination) == data)
        #expect(throws: (any Error).self) { try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) }
        #expect(PathHelpers.hardLinkID(ofFileAt: source) == nil)
    }
}
