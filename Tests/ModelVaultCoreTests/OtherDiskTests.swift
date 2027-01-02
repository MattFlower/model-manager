import Foundation
import Testing
@testable import ModelVaultCore

/// Remembers which file each copy was when it was checked, and can interrupt a transfer.
private actor CopyRecorder: TransferFaultHook {
    struct Interruption: Error {}

    private(set) var copiedPaths: [String] = []
    private(set) var checkedCopies: [String: FileIdentity] = [:]
    private var copiesUntilInterruption: Int?
    private let afterFirstCopy: @Sendable () throws -> Void

    init(interruptAfter copies: Int? = nil, afterFirstCopy: @escaping @Sendable () throws -> Void = {}) {
        copiesUntilInterruption = copies
        self.afterFirstCopy = afterFirstCopy
    }

    func beforeCopyFile(relativePath: String, destinationURL: URL) throws {
        if let left = copiesUntilInterruption {
            copiesUntilInterruption = left == 0 ? nil : left - 1
            if left == 0 { throw Interruption() }
        }
        copiedPaths.append(relativePath)
    }

    func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) throws {
        checkedCopies[relativePath] = FileIdentity(try fileStatus(destinationURL.path, followLinks: false))
        if checkedCopies.count == 1 { try afterFirstCopy() }
    }
}

@Suite("Vaults with a folder on another disk")
struct OtherDiskTests {
    /// A model on the Mac, and a vault with a link to a folder on another disk.
    private struct Setup {
        let volume: CaseSensitiveVolume
        let sandbox: SyntheticSandbox
        let vault: VaultStore
        let database: CatalogDatabase
        let model: LocalModel

        /// `linkedFolder` is relative to the vault. If `isVaultOnVolume`, the vault itself is on the small disk, and the link
        /// leads to the Mac's own.
        init(provider: ProviderID = .omlx, linking linkedFolder: String?, isVaultOnVolume: Bool = false) async throws {
            volume = try CaseSensitiveVolume()
            do {
                sandbox = try SyntheticSandbox()
                try sandbox.createOMLXAndMTPLXFixtures()
                _ = try sandbox.createOllamaSharedBlobFixtures()
                vault = VaultStore(rootURL: isVaultOnVolume ? volume.url.appendingPathComponent("ModelVault") : sandbox.vaultURL)
                try vault.ensureInitialized()
                database = try CatalogDatabase(path: sandbox.dbURL.path)
                let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
                model = try #require(models.first { $0.providerId == provider })
                if let linkedFolder {
                    let target = (isVaultOnVolume ? sandbox.baseURL : volume.url).appendingPathComponent("linked")
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    try link(linkedFolder, to: target)
                }
            } catch {
                volume.cleanup()
                throw error
            }
        }

        func cleanup() {
            volume.cleanup()
            sandbox.cleanup()
        }

        func link(_ folder: String, to target: URL) throws {
            let url = vault.rootURL.appendingPathComponent(folder)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        }

        func engine(_ hook: any TransferFaultHook = NoOpFaultHook()) -> TransferEngine {
            TransferEngine(vault: vault, database: database, faultHook: hook)
        }

        func options(bufferBytes: Int64 = 1024 * 1024) -> TransferOptions {
            TransferOptions(nasSafetyBufferBytes: bufferBytes, restoreHomeDirectory: sandbox.homeURL.path)
        }

        func archivedFile(_ relativePath: String, of manifest: ArchiveManifest) -> URL {
            guard manifest.providerId == .ollama, relativePath.hasPrefix("blobs/") else {
                return vault.payloadDirectoryURL(for: manifest).appendingPathComponent(relativePath)
            }
            return vault.ollamaBlobURL(for: String(relativePath.dropFirst("blobs/".count)))
        }

        var isModelOnMac: Bool { model.files.allSatisfy { FileManager.default.fileExists(atPath: $0.absolutePath ?? "") } }
    }

    @Test("The files of a new archive are the copies that were checked, even if a folder in the vault leads to another disk", arguments: [
        (ProviderID.omlx, "archives/omlx"), (.omlx, "archives"), (.omlx, ".staging"),
        (.ollama, "archives/ollama"), (.ollama, "ollama-blobs"), (.ollama, ".staging"),
    ])
    func archivedFilesAreCheckedCopies(provider: ProviderID, linkedFolder: String) async throws {
        let setup = try await Setup(provider: provider, linking: linkedFolder)
        defer { setup.cleanup() }
        let recorder = CopyRecorder()
        let engine = setup.engine(recorder)

        let manifest = try await engine.archive(model: setup.model, options: setup.options())

        let checked = await recorder.checkedCopies
        #expect(Set(checked.keys) == Set(setup.model.files.map(\.relativePath)))
        for (path, copy) in checked {
            let archived = try fileStatus(setup.archivedFile(path, of: manifest).path, followLinks: false)
            #expect(FileIdentity(archived) == copy, "\(path) was copied again after the check")
        }
        #expect(try await engine.verifyArchive(manifest: manifest).isHealthy)
        #expect(try setup.vault.everyArchive(index: setup.vault.loadManifestIndex()).count == 1)
        #expect(setup.vault.listStaleStagingEntries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: setup.model.fullPath))
    }

    @Test("A transfer to another disk goes on where it was interrupted, and its files there can be discarded", arguments: [false, true])
    func interruptedTransferToOtherDisk(isDiscarded: Bool) async throws {
        let setup = try await Setup(provider: .ollama, linking: "ollama-blobs")
        defer { setup.cleanup() }
        let blobs = setup.model.files.filter { $0.relativePath.hasPrefix("blobs/") }
        let isManifestFirst = setup.model.files.first.map { !$0.relativePath.hasPrefix("blobs/") } == true
        let recorder = CopyRecorder(interruptAfter: isManifestFirst ? 2 : 1)
        let engine = setup.engine(recorder)
        let jobId = TransferEngine.resumeJobId(for: setup.model)

        await #expect(throws: CopyRecorder.Interruption.self) { try await engine.archive(model: setup.model, options: setup.options()) }
        let copied = await recorder.copiedPaths
        let left = setup.vault.listStaleStagingEntries()
        #expect(left.map(\.jobId) == [jobId])
        #expect(left.first?.folders == [".staging/\(jobId)", "ollama-blobs/.staging/\(jobId)"])
        #expect(left.first?.sizeBytes == setup.model.files.filter { copied.contains($0.relativePath) }.reduce(0) { $0 + $1.sizeBytes })
        #expect(copied.contains { $0.hasPrefix("blobs/") } && blobs.contains { !copied.contains($0.relativePath) })

        let preflight = await engine.preflightArchive(models: [setup.model], options: setup.options(), checkProcesses: false)
        #expect(preflight.totalTransferBytes < setup.model.totalBytes)
        if isDiscarded {
            for entry in left { try setup.vault.removeStagingEntry(entry) }
            #expect(setup.vault.listStaleStagingEntries().isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.volume.url.appendingPathComponent("linked/.staging").path).isEmpty)
        }

        _ = try await engine.archive(model: setup.model, options: setup.options())
        let copiedAgain = await recorder.copiedPaths.dropFirst(copied.count)
        #expect(Set(copiedAgain).isDisjoint(with: copied) == !isDiscarded)
        #expect(setup.vault.listStaleStagingEntries().isEmpty)
    }

    @Test("Discarding a transfer deletes nothing while one of its disks is disconnected, so that it can still go on later")
    func discardingTransferNeedsAllItsDisks() async throws {
        let setup = try await Setup(linking: "ollama-blobs")
        defer { setup.cleanup() }
        let vault = setup.vault, fm = FileManager.default
        let folders = [".staging/job", "ollama-blobs/.staging/job"]
        for folder in folders {
            try fm.createDirectory(at: vault.rootURL.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let entry = try #require(vault.listStaleStagingEntries().first)
        #expect(entry.folders == folders)

        let target = setup.volume.url.appendingPathComponent("linked"), disconnected = setup.volume.url.appendingPathComponent("disconnected")
        try fm.moveItem(at: target, to: disconnected)
        let error = #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(entry) }
        guard case .stagingFolderNotFound("ollama-blobs/.staging/job")? = error else {
            Issue.record("Expected stagingFolderNotFound, got \(String(describing: error))")
            return
        }
        #expect(fm.fileExists(atPath: vault.stagingDirectoryURL(for: "job").path))

        try fm.moveItem(at: disconnected, to: target)
        #expect(vault.listStaleStagingEntries() == [entry])
        // Another computer may have deleted some of it.
        try fm.removeItem(at: vault.stagingDirectoryURL(for: "job"))
        try vault.removeStagingEntry(entry)
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    @Test("A folder in .staging that is a link to a disconnected disk isn't reported as discarded")
    func discardingLinkNeedsItsDisk() async throws {
        let setup = try await Setup(linking: nil)
        defer { setup.cleanup() }
        let vault = setup.vault, target = setup.volume.url.appendingPathComponent("job")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try setup.link(".staging/job", to: target)
        let entry = try #require(vault.listStaleStagingEntries().first)

        try FileManager.default.removeItem(at: target)
        #expect(throws: VaultStoreError.self) { try vault.removeStagingEntry(entry) }
        #expect(vault.linkTarget(entry.url) != nil)
    }

    @Test("Pre-flight checks the free space of the disk that the files go to", arguments: [false, true])
    func preflightChecksSpaceOfOtherDisk(isOtherDiskFull: Bool) async throws {
        let setup = try await Setup(linking: "archives/omlx", isVaultOnVolume: !isOtherDiskFull)
        defer { setup.cleanup() }
        let options = setup.options(bufferBytes: 50 * 1024 * 1024) // More than the whole volume has.
        let engine = setup.engine()

        let report = await engine.preflightArchive(models: [setup.model], options: options, checkProcesses: false)
        #expect(report.blockingWarnings.map(\.title) == (isOtherDiskFull ? ["Insufficient space on the disk with archives/omlx"] : []))
        #expect((try #require(report.targetAvailableBytes) < options.nasSafetyBufferBytes) == isOtherDiskFull)
        #expect(report.targetFoldersOnOtherDisk == ["archives/omlx"])
        #expect(report.targetFreeAfterBytes == report.targetAvailableBytes.map { $0 - setup.model.totalBytes })
        if isOtherDiskFull {
            await #expect(throws: TransferError.self) { try await engine.archive(model: setup.model, options: options) }
            #expect(setup.isModelOnMac)
            #expect(setup.vault.listStaleStagingEntries().isEmpty)
        } else {
            _ = try await engine.archive(model: setup.model, options: options)
        }
    }

    @Test("Pre-flight still checks the vault's own disk for the files that go there")
    func preflightChecksSpaceOfVaultDisk() async throws {
        let setup = try await Setup(provider: .ollama, linking: "ollama-blobs", isVaultOnVolume: true)
        defer { setup.cleanup() }
        let report = await setup.engine().preflightArchive(
            models: [setup.model], options: setup.options(bufferBytes: 50 * 1024 * 1024), checkProcesses: false
        )
        // The manifest of the Ollama model goes there.
        #expect(report.blockingWarnings.map(\.title) == ["Insufficient space on network share"])
        #expect(report.targetFoldersOnOtherDisk.isEmpty)
        #expect(report.totalTransferBytes == setup.model.totalBytes)
    }

    @Test("Nothing is copied if the folder for the archive is a link to a disk that isn't connected")
    func brokenLinkBlocksArchiving() async throws {
        let setup = try await Setup(linking: nil)
        defer { setup.cleanup() }
        try setup.link("archives/omlx", to: setup.volume.url.appendingPathComponent("missing\nfolder"))
        let recorder = CopyRecorder()
        let engine = setup.engine(recorder)

        let report = await engine.preflightArchive(models: [setup.model], options: setup.options(), checkProcesses: false)
        #expect(report.blockingWarnings.map(\.title) == ["archives/omlx is a broken link"])
        #expect(report.blockingWarnings.allSatisfy { $0.detail.contains("missing\\nfolder, which can't be found") })
        await #expect(throws: TransferError.self) { try await engine.archive(model: setup.model, options: setup.options()) }
        #expect(await recorder.copiedPaths.isEmpty)
        #expect(setup.isModelOnMac)
    }

    @Test("Archiving fails, and keeps the local copy, if the folder becomes a link to another disk during the transfer")
    func folderMovesToOtherDiskDuringTransfer() async throws {
        let setup = try await Setup(linking: nil)
        defer { setup.cleanup() }
        let target = setup.volume.url.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let recorder = CopyRecorder(afterFirstCopy: { try setup.link("archives/omlx", to: target) })

        let error = await #expect(throws: TransferError.self) {
            try await setup.engine(recorder).archive(model: setup.model, options: setup.options())
        }
        #expect(error?.localizedDescription.contains("The verified files couldn't be moved there") == true)
        #expect(setup.isModelOnMac)
        #expect(try setup.vault.everyArchive(index: setup.vault.loadManifestIndex()).isEmpty)

        // The next attempt stages on the other disk, and also removes what the first one left.
        let manifest = try await setup.engine().archive(model: setup.model, options: setup.options())
        #expect(try await setup.engine().verifyArchive(manifest: manifest).isHealthy)
        #expect(setup.vault.listStaleStagingEntries().isEmpty)
    }

    @Test("Archiving fails if the link leads to another disk by now, even if that has files from an older attempt")
    func linkIsChangedDuringTransfer() async throws {
        let setup = try await Setup(linking: "archives/omlx")
        defer { setup.cleanup() }
        let newTarget = setup.sandbox.baseURL.appendingPathComponent("new")
        let jobId = TransferEngine.resumeJobId(for: setup.model)
        for file in setup.model.files {
            let older = newTarget.appendingPathComponent(".staging/\(jobId)/payload/\(file.relativePath)")
            try FileManager.default.createDirectory(at: older.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0, count: Int(file.sizeBytes)).write(to: older)
        }

        let error = await #expect(throws: TransferError.self) {
            try await setup.engine().archive(model: setup.model, options: setup.options(), onProgress: { progress in
                // Every file was checked by now.
                if progress.phase == .committing { #expect(throws: Never.self) { try setup.link("archives/omlx", to: newTarget) } }
            })
        }
        #expect(error?.localizedDescription.contains("The verified files couldn't be moved there") == true)
        #expect(setup.isModelOnMac)
        #expect(try setup.vault.everyArchive(index: setup.vault.loadManifestIndex()).isEmpty)
    }

    @Test("Only real folders that aren't hidden are listed as unfinished transfers, not what a link leads to")
    func linksAndHiddenFoldersAreNotTransfers() async throws {
        let setup = try await Setup(linking: nil)
        defer { setup.cleanup() }
        let vault = setup.vault, fm = FileManager.default
        let manifest = try await setup.engine().archive(model: setup.model, options: setup.options())
        try fm.createDirectory(at: vault.archivesURL(for: .mtplx), withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: vault.archivesURL(for: .mtplx).appendingPathComponent(".staging"), withDestinationURL: vault.archivesURL(for: .omlx)
        )
        var hidden = vault.ollamaBlobsRootURL.appendingPathComponent(".staging/hidden", isDirectory: true)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isHidden = true
        try hidden.setResourceValues(values)

        #expect(vault.listStaleStagingEntries().isEmpty)
        try vault.removeStagingEntry(jobId: vault.archiveDirectoryURL(for: manifest).lastPathComponent)
        #expect(try await setup.engine().verifyArchive(manifest: manifest).isHealthy)
    }

    @Test("Discarding an unfinished transfer deletes only the folders that its entry is about")
    func discardingDeletesOnlyListedFolders() async throws {
        let setup = try await Setup(linking: nil)
        defer { setup.cleanup() }
        let vault = setup.vault, fm = FileManager.default
        let other = vault.ollamaBlobsRootURL.appendingPathComponent(".staging")
        for folder in [vault.stagingDirectoryURL(for: "file"), vault.stagingDirectoryURL(for: "case"), other.appendingPathComponent("CASE")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: other.appendingPathComponent("file"))

        for name in ["file", "case"] {
            let entry = try #require(vault.listStaleStagingEntries().first { $0.jobId == name })
            #expect(entry.folders == [".staging/\(name)"])
            try vault.removeStagingEntry(entry)
        }
        #expect(try Set(fm.contentsOfDirectory(atPath: other.path)) == ["file", "CASE"])
        #expect(try fm.contentsOfDirectory(atPath: vault.stagingRootURL.path).isEmpty)

        // The folder above it becomes a link after it was listed.
        let entry = try #require(vault.listStaleStagingEntries().first { $0.jobId == "CASE" })
        let backup = setup.sandbox.baseURL.appendingPathComponent("backup")
        try fm.moveItem(at: other, to: backup)
        try fm.createSymbolicLink(at: other, withDestinationURL: backup)
        try vault.removeStagingEntry(entry)
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("CASE").path))
    }

    @Test("Whether files can be moved out of .staging is tried, and the result is remembered for the transfer")
    func stagingFolderThatDisksDontTell() async throws {
        let setup = try await Setup(linking: "archives/omlx")
        defer { setup.cleanup() }
        let vault = setup.vault
        #expect(try !vault.canMove(fromStagingInto: vault.archivesURL(for: .omlx)))
        #expect(try vault.canMove(fromStagingInto: vault.ollamaBlobsRootURL))
        for folder in [vault.stagingRootURL, vault.archivesURL(for: .omlx), vault.ollamaBlobsRootURL] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }

        // As if only the attempt had shown that `ollama-blobs/` is on another disk.
        #expect(vault.stagingDirectoryURL(for: "job", into: vault.ollamaBlobsRootURL) == vault.stagingDirectoryURL(for: "job"))
        let other = vault.ollamaBlobsRootURL.appendingPathComponent(".staging/job", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(vault.stagingDirectoryURL(for: "job", into: vault.ollamaBlobsRootURL) == other)
    }
}
