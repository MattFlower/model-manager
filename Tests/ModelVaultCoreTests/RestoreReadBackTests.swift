import Foundation
import Testing
@testable import ModelVaultCore

/// Remembers which file each copy was when it was checked, and can damage one before that.
private actor CheckedCopies: TransferFaultHook {
    private(set) var byPath: [String: FileIdentity] = [:]
    private let isDamaged: @Sendable (_ relativePath: String, _ copy: URL) -> Bool
    private let damagesCheckedCopy: Bool
    private var checkedCopy: [String: URL] = [:]

    /// With `damagesCheckedCopy`, a copy that was checked is damaged right before it is copied again.
    init(damagesCheckedCopy: Bool = false, damaging isDamaged: @escaping @Sendable (String, URL) -> Bool = { _, _ in false }) {
        self.isDamaged = isDamaged
        self.damagesCheckedCopy = damagesCheckedCopy
    }

    func beforeCopyFile(relativePath: String, destinationURL: URL) throws {
        if damagesCheckedCopy, let copy = checkedCopy[relativePath] { try damage(copy) }
    }

    func afterCopyBeforeVerify(relativePath: String, destinationURL: URL) throws {
        byPath[relativePath] = FileIdentity(try fileStatus(destinationURL.path, followLinks: false))
        checkedCopy[relativePath] = destinationURL
        if isDamaged(relativePath, destinationURL) { try damage(destinationURL) }
    }

    private func damage(_ url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let first = try #require(try file.read(upToCount: 1)?.first)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Data([first ^ 0xFF]))
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [TransferProgress] = []
    var all: [TransferProgress] { lock.withLock { entries } }
    func append(_ progress: TransferProgress) { lock.withLock { entries.append(progress) } }
}

@Suite("Restored files are read back from the Mac's disk (MM-85)")
struct RestoreReadBackTests {
    /// A model that was archived, and whose local copy was kept.
    private struct Setup {
        let sandbox: SyntheticSandbox
        let vault: VaultStore
        let database: CatalogDatabase
        let model: LocalModel
        let archive: ArchiveManifest

        init(provider: ProviderID, prepare: (SyntheticSandbox) throws -> Void = { _ in }) async throws {
            sandbox = try SyntheticSandbox()
            try sandbox.createOMLXAndMTPLXFixtures()
            try sandbox.createComfyUIFixtures()
            _ = try sandbox.createHuggingFaceModel()
            _ = try sandbox.createOllamaSharedBlobFixtures()
            try prepare(sandbox)
            vault = VaultStore(rootURL: sandbox.vaultURL)
            database = try CatalogDatabase(path: sandbox.dbURL.path)
            let models = await ProviderRegistry().scanAll(env: sandbox.environment()).models
            model = try #require(models.first { $0.providerId == provider })
            var options = TransferOptions(nasSafetyBufferBytes: 1024 * 1024)
            options.keepLocalCopyOnArchive = true
            archive = try await TransferEngine(vault: vault, database: database).archive(model: model, options: options)
        }

        func engine(_ hook: any TransferFaultHook = NoOpFaultHook()) -> TransferEngine {
            TransferEngine(vault: vault, database: database, faultHook: hook)
        }

        /// Removes the archive after restoring.
        func options(bufferBytes: Int64 = 1024 * 1024) -> TransferOptions {
            TransferOptions(
                restoreBehavior: .moveRemoveArchive, localRestoreSafetyBufferBytes: bufferBytes, restoreHomeDirectory: sandbox.homeURL.path
            )
        }

        var ollamaRoot: URL { sandbox.homeURL.appendingPathComponent(".ollama/models") }

        /// Moves `folder` in Ollama's models folder to `target`, and leaves a link.
        func moveOllamaFolder(_ folder: String, to target: URL) throws {
            let url = ollamaRoot.appendingPathComponent(folder)
            try FileManager.default.moveItem(at: url, to: target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        }

        func removeLocalFiles(where isRemoved: (ModelFileRecord) -> Bool = { _ in true }) throws {
            for file in model.files where isRemoved(file) {
                try FileManager.default.removeItem(atPath: #require(file.absolutePath))
            }
        }

        /// Which file is at the path of each file of the model, and what it contains. Leaves out those that are missing.
        func localFiles() throws -> [String: [String]] {
            var files: [String: [String]] = [:]
            for file in model.files {
                guard let path = file.absolutePath, FileManager.default.fileExists(atPath: path) else { continue }
                files[file.relativePath] = [
                    "\(FileIdentity(try fileStatus(path, followLinks: true)))",
                    SyntheticSandbox.sha256Hex(try Data(contentsOf: URL(fileURLWithPath: path))),
                ]
            }
            return files
        }

        func expectRestored() throws {
            let local = try localFiles().mapValues { $0[1] }
            #expect(local == Dictionary(uniqueKeysWithValues: archive.files.map { ($0.relativePath, $0.sha256 ?? "") }))
        }

        /// What restores left behind in the home folder, or on `volume`.
        func leftovers(on volume: URL? = nil) -> [String] {
            let names = FileManager.default.enumerator(atPath: (volume ?? sandbox.homeURL).path)?.compactMap { $0 as? String } ?? []
            return names.filter { name in
                let last = (name as NSString).lastPathComponent
                return last.hasPrefix(".modelvault-restore-") || (last.hasPrefix(".") && UUID(uuidString: String(last.dropFirst())) != nil)
            }
        }
    }

    @Test("A file that is damaged while it is written isn't used, and the archive isn't removed from the share", arguments: [
        (ProviderID.omlx, ""), (.huggingFace, ""), (.comfyUI, ""), (.ollama, "blobs/"), (.ollama, "manifests/"),
    ])
    func damagedCopy(provider: ProviderID, damagedFolder: String) async throws {
        let setup = try await Setup(provider: provider)
        defer { setup.sandbox.cleanup() }
        // An intact blob on the Mac wouldn't be copied.
        try setup.removeLocalFiles { $0.relativePath.hasPrefix("blobs/") && provider == .ollama }
        let damaged = try #require(setup.archive.files.last { $0.relativePath.hasPrefix(damagedFolder) }?.relativePath)
        let before = try setup.localFiles()

        let error = await #expect(throws: TransferError.self) {
            try await setup.engine(CheckedCopies(damaging: { path, _ in path == damaged })).restore(manifest: setup.archive, options: setup.options())
        }
        guard case .restoredCopyDamaged(damaged) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        let after = try setup.localFiles()
        #expect(after.filter { before.keys.contains($0.key) } == before)
        #expect(after[damaged] == before[damaged])
        #expect(setup.leftovers().isEmpty)
        // Everything up to the damaged file was copied. An Ollama model's manifests come last, and aren't counted.
        let counted = setup.archive.files.filter { provider != .ollama || $0.relativePath.hasPrefix("blobs/") }
        let copied = counted.prefix((counted.firstIndex { $0.relativePath == damaged } ?? counted.count - 1) + 1)
        let audit = try #require(await setup.database.fetchAuditLog().first { $0.action == "restore" })
        #expect(audit.status == "failed" && audit.bytesTransferred == copied.map(\.sizeBytes).reduce(0, +))
        #expect(try setup.vault.loadAllManifests().map(\.archiveId) == [setup.archive.archiveId])
        #expect(try await setup.engine().verifyArchive(manifest: setup.archive).isHealthy)

        _ = try await setup.engine().restore(manifest: setup.archive, options: setup.options())
        try setup.expectRestored()
        #expect(try setup.vault.loadAllManifests().isEmpty)
    }

    @Test("The progress of a restore includes reading the files back, and never goes backwards", arguments: [ProviderID.omlx, .ollama])
    func progress(provider: ProviderID) async throws {
        let setup = try await Setup(provider: provider)
        defer { setup.sandbox.cleanup() }
        try setup.removeLocalFiles()
        let log = ProgressLog()
        _ = try await setup.engine().restore(manifest: setup.archive, options: setup.options(), onProgress: { log.append($0) })

        let bytes = log.all.map(\.bytesProcessed)
        #expect(bytes == bytes.sorted())
        #expect(bytes.last == setup.archive.totalBytes)
        let staged = setup.archive.files.filter { provider != .ollama || $0.relativePath.hasPrefix("blobs/") }.map(\.relativePath)
        #expect(Set(log.all.filter { $0.phase == .verifying }.compactMap(\.currentFile)) == Set(staged))
        try setup.expectRestored()
    }

    @Test("The time left of a restore is that for copying from the share plus that for reading back from the Mac's disk")
    func secondsLeft() {
        func seconds(toCopy: Int64, at copySpeed: Double, toReadBack: Int64, at readSpeed: Double) -> Double? {
            TransferEngine.secondsLeft(toCopy: toCopy, at: copySpeed, toReadBack: toReadBack, at: readSpeed)
        }
        let gigabyte: Int64 = 1_000_000_000
        #expect(seconds(toCopy: 40 * gigabyte, at: 1e8, toReadBack: 40 * gigabyte, at: 2e9) == 420)
        #expect(seconds(toCopy: 0, at: 1e8, toReadBack: 40 * gigabyte, at: 2e9) == 20)
        // Nothing was read back yet, so that is assumed to be fast, but not slower than the share.
        #expect(seconds(toCopy: 40 * gigabyte, at: 1e8, toReadBack: 40 * gigabyte, at: 0) == 440)
        #expect(seconds(toCopy: 40 * gigabyte, at: 2e9, toReadBack: 40 * gigabyte, at: 0) == 40)
        #expect(seconds(toCopy: gigabyte, at: 0, toReadBack: gigabyte, at: 2e9) == nil)
        #expect(seconds(toCopy: 0, at: 0, toReadBack: 40 * gigabyte, at: 2e9) == 20) // Copying was too short to time it.
        #expect(seconds(toCopy: 0, at: 1e8, toReadBack: 0, at: 2e9) == nil)
    }

    @Test("While a file is copied from a slow share, the time left isn't that of copying it twice")
    func timeLeftWhileCopying() async throws {
        let size: Int64 = 24 * 1024 * 1024
        let setup = try await Setup(provider: .comfyUI) { sandbox in
            for file in ["checkpoints/flux1-dev-fp8", "loras/cinematic_style"] {
                try sandbox.writeFile("Documents/ComfyUI/models/\(file).safetensors", data: Data(count: Int(size)))
            }
        }
        defer { setup.sandbox.cleanup() }
        try #require(setup.archive.files.map(\.sizeBytes) == [size])
        var options = setup.options()
        options.bandwidthLimitMBps = 12
        let log = ProgressLog()
        _ = try await setup.engine().restore(manifest: setup.archive, options: options, onProgress: { log.append($0) })

        func expectTimeLeft(_ progress: TransferProgress, toCopy: Int64) throws {
            let copySpeed = try #require(log.all.last { $0.phase == .staging && $0.bytesPerSecond > 0 }?.bytesPerSecond)
            let speed = progress.phase == .staging ? progress.bytesPerSecond : copySpeed
            let expected = Double(toCopy) / speed + Double(size) / 1e9
            let left = try #require(progress.estimatedSecondsRemaining)
            #expect(abs(left - expected) < expected / 1000, "\(progress)")
        }
        let copied = log.all.filter { $0.phase == .staging && $0.bytesPerSecond > 0 && $0.completedFiles == 0 && $0.bytesProcessed > 0 }
        #expect(!copied.isEmpty) // Only one if the computer is busy.
        for progress in copied { try expectTimeLeft(progress, toCopy: size - 2 * progress.bytesProcessed) }
        try expectTimeLeft(#require(log.all.first { $0.phase == .verifying }), toCopy: 0)
    }

    @Test("With a bandwidth limit, a chunk only counts as copied after the wait for it")
    func progressWithBandwidthLimit() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (source, megabyte) = (sandbox.baseURL.appendingPathComponent("source"), 1024 * 1024)
        try Data(count: 4 * megabyte).write(to: source)
        final class Times: @unchecked Sendable { var all: [TimeInterval] = [] }
        let (times, start) = (Times(), Date())
        _ = try await FileHasher.copyAndHash(
            from: source, to: sandbox.baseURL.appendingPathComponent("copy"), chunkSize: megabyte, bandwidthLimitMBps: 16,
            onChunk: { _ in times.all.append(Date().timeIntervalSince(start)) }
        )
        #expect(times.all.count == 4)
        for (index, time) in times.all.enumerated() { #expect(time > Double(index + 1) / 16 - 0.01) }
    }

    @Test("A link on the Mac to the blob on the share is replaced with a copy, because the one on the share is then deleted",
          arguments: [false, true])
    func linkToBlobOnShare(hasSHA: Bool) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.archive.files.first { $0.relativePath.hasPrefix("blobs/") })
        let local = setup.ollamaRoot.appendingPathComponent(blob.relativePath)
        try FileManager.default.removeItem(at: local)
        try FileManager.default.createSymbolicLink(
            at: local, withDestinationURL: setup.vault.ollamaBlobURL(for: String(blob.relativePath.dropFirst("blobs/".count)))
        )
        let archive = setup.archive.replacingFiles(setup.archive.files.map { file in
            ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes, sha256: hasSHA ? file.sha256 : nil)
        })

        _ = try await setup.engine().restore(manifest: archive, options: setup.options())
        #expect(!PathHelpers.isSymlink(at: local))
        #expect(try setup.vault.loadAllManifests().isEmpty)
        try setup.expectRestored()
    }

    @Test("An Ollama blob on the Mac that can't be read is replaced with one that can", arguments: [false, true])
    func unreadableLocalBlob(hasSHA: Bool) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.model.files.first { $0.relativePath.hasPrefix("blobs/") }?.absolutePath)
        #expect(chmod(blob, 0) == 0)
        let archive = setup.archive.replacingFiles(setup.archive.files.map { file in
            ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes, sha256: hasSHA ? file.sha256 : nil)
        })

        _ = try await setup.engine().restore(manifest: archive, options: setup.options())
        #expect(try fileStatus(blob, followLinks: false).st_mode & 0o7777 == 0o400)
        try setup.expectRestored()
    }

    /// How an archive's record of a blob is wrong.
    enum WrongRecord: CaseIterable { case hasNoSHA, hasSHAOfDamagedFile }

    @Test("An Ollama blob on the share whose contents don't match its name isn't used", arguments: WrongRecord.allCases)
    func blobThatDoesNotMatchItsName(wrongRecord: WrongRecord) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.archive.files.first { $0.relativePath.hasPrefix("blobs/") })
        let stored = setup.vault.ollamaBlobURL(for: String(blob.relativePath.dropFirst("blobs/".count)))
        var contents = try Data(contentsOf: stored)
        contents[0] ^= 0xFF
        try contents.write(to: stored)
        let archive = setup.archive.replacingFiles(setup.archive.files.map { file in
            guard file.relativePath == blob.relativePath else { return file }
            let sha = wrongRecord == .hasNoSHA ? nil : SyntheticSandbox.sha256Hex(contents)
            return ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes, sha256: sha)
        })

        #expect(try await setup.engine().verifyArchive(manifest: archive).isIntact == false)
        let before = try setup.localFiles()
        await #expect(throws: TransferError.self) {
            _ = try await setup.engine().freeLocalSpaceIfArchived(model: setup.model, manifest: archive)
        }
        #expect(try setup.localFiles() == before)

        // The intact blob on the Mac doesn't have to be replaced.
        try setup.removeLocalFiles { $0.relativePath.hasPrefix("manifests/") }
        _ = try await setup.engine().restore(
            manifest: archive, options: TransferOptions(localRestoreSafetyBufferBytes: 0, restoreHomeDirectory: setup.sandbox.homeURL.path)
        )
        #expect(try setup.localFiles()[blob.relativePath] == before[blob.relativePath])
        try setup.expectRestored()

        try setup.removeLocalFiles()
        let error = await #expect(throws: TransferError.self) {
            try await setup.engine().restore(manifest: archive, options: setup.options())
        }
        guard case .verificationFailed(blob.relativePath, _, _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try setup.localFiles()[blob.relativePath] == nil)
        #expect(setup.leftovers().isEmpty)
        #expect(try setup.vault.loadAllManifests().map(\.archiveId) == [setup.archive.archiveId])
    }

    @Test("A damaged Ollama blob on the Mac is replaced even if the archive's record has its SHA-256")
    func damagedLocalBlobWithWrongRecord() async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.archive.files.first { $0.relativePath.hasPrefix("blobs/") })
        let damaged = Data(count: Int(blob.sizeBytes))
        try damaged.write(to: setup.ollamaRoot.appendingPathComponent(blob.relativePath))
        let archive = setup.archive.replacingFiles(setup.archive.files.map { file in
            guard file.relativePath == blob.relativePath else { return file }
            return ModelFileRecord(relativePath: file.relativePath, sizeBytes: file.sizeBytes, sha256: SyntheticSandbox.sha256Hex(damaged))
        })

        let report = await setup.engine().preflightRestore(manifests: [archive], options: setup.options())
        let manifestBytes = archive.files.filter { !$0.relativePath.hasPrefix("blobs/") }.map(\.sizeBytes).reduce(0, +)
        #expect(report.totalTransferBytes == manifestBytes + blob.sizeBytes)
        _ = try await setup.engine().restore(manifest: archive, options: setup.options())
        try setup.expectRestored()
    }

    @Test("The files of a restored Ollama model are the copies that were checked, even if a folder leads to another disk", arguments: [
        "blobs", "manifests", "manifests/registry.ollama.ai/library",
    ])
    func copiesOnOtherDisk(linkedFolder: String) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        try setup.removeLocalFiles()
        try setup.moveOllamaFolder(linkedFolder, to: volume.url.appendingPathComponent("linked"))
        let copies = CheckedCopies()

        _ = try await setup.engine(copies).restore(manifest: setup.archive, options: setup.options())

        let checked = await copies.byPath
        #expect(Set(checked.keys) == Set(setup.archive.files.map(\.relativePath)))
        for (path, copy) in checked {
            let restored = try fileStatus(setup.ollamaRoot.appendingPathComponent(path).path, followLinks: false)
            #expect(FileIdentity(restored) == copy, "\(path) was copied again after the check")
        }
        try setup.expectRestored()
        #expect(setup.leftovers().isEmpty && setup.leftovers(on: volume.url).isEmpty)
        #expect(try setup.vault.loadAllManifests().isEmpty)
    }

    @Test("A manifest that is damaged while it is copied to another disk, or right before, isn't used either",
          arguments: [false, true])
    func damagedManifestOnOtherDisk(isDamagedBefore: Bool) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        try setup.moveOllamaFolder("manifests", to: volume.url.appendingPathComponent("linked"))
        let before = try setup.localFiles()
        let hook = CheckedCopies(damagesCheckedCopy: isDamagedBefore, damaging: { path, copy in
            !isDamagedBefore && path.hasPrefix("manifests/") && !copy.path.contains("/.modelvault-restore-")
        })
        // Then only the first copy tells what the manifest must contain.
        let files = setup.archive.files.map { ModelFileRecord(relativePath: $0.relativePath, sizeBytes: $0.sizeBytes) }
        let archive = isDamagedBefore ? setup.archive.replacingFiles(files) : setup.archive

        let error = await #expect(throws: TransferError.self) {
            try await setup.engine(hook).restore(manifest: archive, options: setup.options())
        }
        guard case .restoredCopyDamaged = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try setup.localFiles() == before)
        #expect(setup.leftovers().isEmpty && setup.leftovers(on: volume.url).isEmpty)
        #expect(try setup.vault.loadAllManifests().map(\.archiveId) == [setup.archive.archiveId])
    }

    @Test("A file that replaces a damaged Ollama blob can't be read by more users than that one")
    func permissionsOfReplacedBlob() async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.model.files.first { $0.relativePath.hasPrefix("blobs/") }?.absolutePath)
        try Data("damaged".utf8).write(to: URL(fileURLWithPath: blob))
        #expect(chmod(blob, 0o4600) == 0) // The set-user-ID bit must not be kept.

        _ = try await setup.engine().restore(manifest: setup.archive, options: setup.options())
        try setup.expectRestored()
        #expect(try fileStatus(blob, followLinks: false).st_mode & 0o7777 == 0o600)
    }

    @Test("Restoring doesn't delete a folder in blobs/ that is named after the job")
    func folderNamedAfterJob() async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let notes = setup.ollamaRoot.appendingPathComponent("blobs/.modelvault-restore-retry/notes")
        try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: notes)

        _ = try await setup.engine().restore(manifest: setup.archive, options: setup.options(), jobId: "retry")
        #expect(FileManager.default.fileExists(atPath: notes.path))
    }

    @Test("A link in the place of an Ollama blob is replaced, not what it leads to", arguments: [false, true])
    func linkInPlaceOfBlob(isBroken: Bool) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let blob = try #require(setup.model.files.first { $0.relativePath.hasPrefix("blobs/") }?.absolutePath)
        let target = setup.sandbox.baseURL.appendingPathComponent("target")
        if !isBroken { try Data("other".utf8).write(to: target) }
        try FileManager.default.removeItem(atPath: blob)
        try FileManager.default.createSymbolicLink(atPath: blob, withDestinationPath: target.path)

        _ = try await setup.engine().restore(manifest: setup.archive, options: setup.options())
        #expect(!PathHelpers.isSymlink(at: URL(fileURLWithPath: blob)))
        #expect((try? Data(contentsOf: target)) == (isBroken ? nil : Data("other".utf8)))
        try setup.expectRestored()
    }

    @Test("Pre-flight checks the free space of the disk that an Ollama model's blobs go to", arguments: [false, true])
    func preflightChecksDiskOfBlobs(isBlobsDiskFull: Bool) async throws {
        let setup = try await Setup(provider: .ollama)
        defer { setup.sandbox.cleanup() }
        let volume = try CaseSensitiveVolume()
        defer { volume.cleanup() }
        try setup.removeLocalFiles()
        if isBlobsDiskFull {
            try setup.moveOllamaFolder("blobs", to: volume.url.appendingPathComponent("linked"))
        } else {
            try setup.moveOllamaFolder("blobs", to: setup.sandbox.baseURL.appendingPathComponent("linked"))
            let ollama = setup.ollamaRoot.deletingLastPathComponent()
            try FileManager.default.moveItem(at: ollama, to: volume.url.appendingPathComponent("ollama"))
            try FileManager.default.createSymbolicLink(at: ollama, withDestinationURL: volume.url.appendingPathComponent("ollama"))
        }
        let options = setup.options(bufferBytes: 50 * 1024 * 1024) // More than the whole volume has.

        let report = await setup.engine().preflightRestore(manifests: [setup.archive], options: options)
        #expect(report.blockingWarnings.count == (isBlobsDiskFull ? 1 : 0))
        #expect(report.blockingWarnings.allSatisfy { $0.title.hasPrefix("Insufficient disk space on ") })
        #expect((try #require(report.targetAvailableBytes) < options.localRestoreSafetyBufferBytes) == isBlobsDiskFull)
        if !isBlobsDiskFull {
            _ = try await setup.engine().restore(manifest: setup.archive, options: options)
            try setup.expectRestored()
        }
    }
}

extension ArchiveManifest {
    fileprivate func replacingFiles(_ files: [ModelFileRecord]) -> ArchiveManifest {
        ArchiveManifest(
            archiveId: archiveId, providerId: providerId, displayName: displayName, metadata: metadata, originalRoot: originalRoot,
            originalRelativePath: originalRelativePath, archiveFolderRelativePath: archiveFolderRelativePath, archivedAt: archivedAt,
            totalBytes: totalBytes, files: files, symlinks: symlinks, ollamaBlobDigests: ollamaBlobDigests, isSingleFile: isSingleFile
        )
    }
}
