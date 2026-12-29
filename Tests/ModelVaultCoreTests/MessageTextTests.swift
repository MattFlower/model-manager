import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Names and Paths in Messages")
struct MessageTextTests {
    private static let name = "Solo\n\nOther: failed"
    private static let shownName = #"Solo\n\nOther: failed"#
    private static let path = "/Volumes/a\\b\n\u{202E}123\u{202C}"
    private static let shownPath = #"/Volumes/a\\b\n\u{202E}123\u{202C}"#

    @Test("A failed restore is one paragraph of the alert, even if the archive's name has line breaks")
    func failedRestoreIsOneParagraph() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (engine, options) = try makeEngine(in: sandbox)
        let archive = makeArchive(displayName: Self.name)

        let error = try #require(await #expect(throws: TransferError.self) {
            try await engine.restore(manifest: archive, options: options)
        })
        let alert = [MessageText.failure(of: archive.displayName, error: error), MessageText.failure(of: "Third", error: error)]
            .joined(separator: "\n\n")
        let paragraphs = alert.components(separatedBy: "\n\n")
        #expect(paragraphs.count == 2)
        #expect(paragraphs.first?.hasPrefix("\(Self.shownName): Source file missing: /") == true)
    }

    @Test("The warning that a restore replaces a local copy shows its path on one line")
    func replacedLocalCopyIsOnOneLine() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (engine, options) = try makeEngine(in: sandbox)
        try sandbox.writeFile(".omlx/models/\(Self.name)/a.safetensors", data: Data([1]))

        let report = await engine.preflightRestore(
            manifests: [makeArchive(displayName: "Solo", originalRelativePath: Self.name)], options: options
        )
        let warning = try #require(report.warnings.first)
        #expect(report.warnings.count == 1)
        #expect(warning.title == "Local copy already exists for Solo")
        #expect(warning.detail.contains("/.omlx/models/\(Self.shownName) already exists"))
        #expect(warning.detail.rangeOfCharacter(from: .newlines) == nil)
        // Only the warning is escaped. The restore still goes to the real path.
        #expect(report.dryRunOperations.first?.destination?.hasSuffix("/.omlx/models/\(Self.name)") == true)
    }

    @Test("Warnings before archiving show a model's name on one line, with text direction controls escaped")
    func preflightArchiveWarningsAreOnOneLine() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let name = "weights\nCompleted\u{202E}\\1"
        let shown = #"weights\nCompleted\u{202E}\\1"#
        let fileURL = try sandbox.writeFile(".omlx/models/weights/a.safetensors", data: Data([1]))
        let rootPath = sandbox.homeURL.appendingPathComponent(".omlx/models").path
        let model = LocalModel(
            providerId: .omlx, displayName: name, rootPath: rootPath, relativePath: "weights",
            fullPath: fileURL.deletingLastPathComponent().path, totalBytes: 1, allocatedBytes: 1, fileCount: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", absolutePath: fileURL.path, sizeBytes: 1, allocatedBytes: 1)],
            hasIncompleteFiles: true
        )
        let existing = ArchiveManifest(
            archiveId: UUID().uuidString, providerId: .omlx, displayName: name, metadata: ModelMetadata(),
            originalRoot: PathHelpers.abbreviateHome(rootPath), originalRelativePath: "weights",
            archiveFolderRelativePath: "archives/omlx/weights", archivedAt: Date(), totalBytes: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", sizeBytes: 1, allocatedBytes: 1)]
        )
        try vault.writeManifestAtomically(existing)

        let options = TransferOptions(nasSafetyBufferBytes: 0, restoreHomeDirectory: sandbox.homeURL.path)
        let report = await engine.preflightArchive(models: [model], options: options, checkProcesses: false)
        #expect(report.warnings.map(\.title) == [
            "Archive already exists for \(shown)",
            "Incomplete files detected in \(shown)",
        ])
        #expect(report.modelNames == [name])
    }

    @Test("Open-file archive warning escapes both the model name and process names")
    func openFileArchiveWarningEscapesProcessNames() throws {
        let model = LocalModel(
            providerId: .omlx, displayName: "weights\nCompleted", rootPath: "/models",
            relativePath: "weights", fullPath: "/models/weights", totalBytes: 1, allocatedBytes: 1,
            fileCount: 1, files: []
        )
        let warning = try #require(TransferEngine.processWarning(
            for: model,
            check: ProcessCheckResult(openFileProcesses: ["worker\u{202E}123", "other\nproc"])
        ))
        #expect(warning.title == #"Open file handles detected on weights\nCompleted"#)
        #expect(warning.detail == #"Processes holding files open: worker\u{202E}123, other\nproc."#)
    }

    private final class RecordedReasons: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []

        func append(_ value: String) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    @Test("The sleep-prevention reason for archiving and restoring shows the model's name on one line")
    func sleepAssertionReasonsAreOnOneLine() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let reasons = RecordedReasons()
        let sleepAssertion = SleepAssertion(createAssertion: { reason in
            reasons.append(reason)
            return 1
        })
        let engine = TransferEngine(
            vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path), sleepAssertion: sleepAssertion
        )
        let name = "weights\nCompleted\u{202E}\\1"
        let shown = #"weights\nCompleted\u{202E}\\1"#
        let fileURL = try sandbox.writeFile(".omlx/models/weights/a.safetensors", data: Data([1]))
        let rootPath = sandbox.homeURL.appendingPathComponent(".omlx/models").path
        let model = LocalModel(
            providerId: .omlx, displayName: name, rootPath: rootPath, relativePath: "weights",
            fullPath: fileURL.deletingLastPathComponent().path, totalBytes: 1, allocatedBytes: 1, fileCount: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", absolutePath: fileURL.path, sizeBytes: 1, allocatedBytes: 1)]
        )
        let options = TransferOptions(
            nasSafetyBufferBytes: 0, localRestoreSafetyBufferBytes: 0,
            restoreHomeDirectory: sandbox.homeURL.path, keepLocalCopyOnArchive: true
        )

        let manifest = try await engine.archive(model: model, options: options)
        _ = try await engine.restore(manifest: manifest, options: options)
        #expect(reasons.all == [
            "ModelVault archiving \(shown)",
            "ModelVault restoring \(shown)",
        ])
    }

    @Test("Sleep-prevention reasons stay within IOKit's 128-character limit when escaping expands a name")
    func sleepAssertionReasonsStayWithinIOKitLimit() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let reasons = RecordedReasons()
        let sleepAssertion = SleepAssertion(createAssertion: { reason in
            reasons.append(reason)
            return 1
        })
        let engine = TransferEngine(
            vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path), sleepAssertion: sleepAssertion
        )
        let name = "weights" + String(repeating: "\u{202E}", count: 16)
        let fileURL = try sandbox.writeFile(".omlx/models/weights/a.safetensors", data: Data([1]))
        let rootPath = sandbox.homeURL.appendingPathComponent(".omlx/models").path
        let model = LocalModel(
            providerId: .omlx, displayName: name, rootPath: rootPath, relativePath: "weights",
            fullPath: fileURL.deletingLastPathComponent().path, totalBytes: 1, allocatedBytes: 1, fileCount: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", absolutePath: fileURL.path, sizeBytes: 1, allocatedBytes: 1)]
        )
        let options = TransferOptions(
            nasSafetyBufferBytes: 0, localRestoreSafetyBufferBytes: 0,
            restoreHomeDirectory: sandbox.homeURL.path, keepLocalCopyOnArchive: true
        )

        let manifest = try await engine.archive(model: model, options: options)
        _ = try await engine.restore(manifest: manifest, options: options)
        #expect(reasons.all.count == 2)
        for (reason, prefix) in zip(reasons.all, ["ModelVault archiving weights", "ModelVault restoring weights"]) {
            #expect(reason.hasPrefix(prefix))
            #expect(reason.hasSuffix("…"))
            #expect(reason.utf16.count <= SleepAssertion.maxReasonLength)
            #expect(!reason.unicodeScalars.contains("\u{202E}"))
        }
    }

    @Test("SleepAssertion.cappedReason leaves strings up to 128 UTF-16 code units alone and caps longer ones cleanly")
    func sleepAssertionCappedReasonBoundaries() {
        let exact = String(repeating: "a", count: 128)
        #expect(SleepAssertion.cappedReason(exact) == exact)

        let oneOver = String(repeating: "a", count: 129)
        #expect(SleepAssertion.cappedReason(oneOver) == String(repeating: "a", count: 127) + "…")

        let emojiAtBoundary = String(repeating: "a", count: 126) + "🦙b"
        let cappedEmoji = SleepAssertion.cappedReason(emojiAtBoundary)
        #expect(cappedEmoji == String(repeating: "a", count: 126) + "…")
        #expect(cappedEmoji.utf16.count == 127)
    }

    /// Finds one folder, which can't be scanned.
    private struct FailingProvider: ModelProvider {
        let id: ProviderID = .omlx
        let displayName = "Failing"
        let runningProcessNames: [String] = []

        func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
            [DiscoveredRoot(providerId: id, path: "/models/\(name)", label: "Custom (\(name))", source: "test")]
        }
        func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus { .unknown }
        func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "“\(name)” couldn’t be opened."])
        }
    }

    @Test("The warning that a folder can't be scanned is on one line")
    func unreadableFolderIsOnOneLine() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let scan = await ProviderRegistry(providers: [FailingProvider()]).scanAll(env: sandbox.environment())
        #expect(scan.warnings.map(\.text) == [
            "Could not scan Custom (\(Self.shownName)). /models/\(Self.shownName): “\(Self.shownName)” couldn’t be opened."
        ])
    }

    @Test("Invisible characters in a name are shown, so that it doesn't look like another name", arguments: [
        (name: "model\u{34F}A", shown: #"model\u{034F}A"#), // An accent to Unicode
        ("model\u{200B}A", #"model\u{200B}A"#), // A format character
        ("model\u{3164}A", #"model\u{3164}A"#), // A letter
        ("model\u{E01EF}A", #"model\u{000E01EF}A"#), // A variation selector
        ("❤\u{FE0F}", #"❤\u{FE0F}"#), // In an emoji too, because the same selector can't be seen after most other characters
    ])
    func invisibleCharactersAreShown(name: String, shown: String) {
        #expect(MessageText.singleLine(name) == shown)
    }

    @Test("Letters, accents, spaces and emoji in a name are shown as they are", arguments: ["café", "cafe\u{301}", "モデル 7B", "नमूना", "🦙"])
    func visibleCharactersStay(name: String) {
        // Compares scalars, because Swift treats both ways to write "é" as equal.
        #expect(Array(MessageText.singleLine(name).unicodeScalars) == Array(name.unicodeScalars))
    }

    @Test("A shortened name stays on one line, with direction controls and backslashes escaped", arguments: [
        (name: "a1b2c3d4-e5f6", maxScalars: 8, shown: "a1b2c3d4"),
        ("ab\nDONE", 8, #"ab\nDONE"#),
        ("ab\r\nDONE1234", 8, #"ab\r\nDONE"#),
        ("ab\u{202E}DONE\u{202C}1234", 8, #"ab\u{202E}DONE\u{202C}"#),
        (#"ab\nDONE"#, 8, #"ab\\nDONE"#),
        ("", 8, ""),
        ("abcdef", 0, ""),
        ("abcdef", -1, ""),
    ])
    func shortenedNameIsOnOneLine(name: String, maxScalars: Int, shown: String) {
        #expect(MessageText.singleLine(name, maxScalars: maxScalars) == shown)
    }

    @Test("A shortened name stays short if it has many invisible characters after a letter")
    func shortenedNameWithManyInvisibleCharactersIsCutOff() {
        let name = "a" + String(repeating: "\u{FE0F}", count: 10_000)
        #expect(MessageText.singleLine(name, maxScalars: 8) == "a" + String(repeating: #"\u{FE0F}"#, count: 7))
    }

    @Test("A staging folder with a line break in its name is escaped when shortened, while its real name still deletes it")
    func staleStagingFolderNameIsEscapedWhenShortened() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let folderName = "ab\nDONE"
        try FileManager.default.createDirectory(at: vault.stagingDirectoryURL(for: folderName), withIntermediateDirectories: true)

        let entry = try #require(vault.listStaleStagingEntries().first)
        #expect(entry.jobId == folderName)
        #expect(MessageText.singleLine(entry.jobId, maxScalars: 8) == #"ab\nDONE"#)
        try vault.removeStagingEntry(jobId: entry.jobId)
        #expect(vault.listStaleStagingEntries().isEmpty)
    }

    @Test("A failure stays on one line whatever the error says, and escaped text isn't escaped again", arguments: [
        (message: "The file “a.gguf” couldn’t be opened.", shown: "The file “a.gguf” couldn’t be opened."),
        ("The file “a\r\n\nOther: failed” couldn’t be opened.", #"The file “a\r\n\nOther: failed” couldn’t be opened."#),
        ("a\u{2028}b\u{2029}c\u{85}d", #"a\u{2028}b\u{2029}c\u{0085}d"#),
        (#"a\\b\n"#, #"a\\b\n"#),
        ("“a\u{202E}123\u{202C}b” couldn’t be removed.", #"“a\u{202E}123\u{202C}b” couldn’t be removed."#),
    ])
    func failureWithAnyError(message: String, shown: String) {
        let error = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        #expect(MessageText.failure(of: Self.name, error: error) == "\(Self.shownName): \(shown)")
    }

    @Test("Transfer errors show names and paths on one line", arguments: [
        TransferError.sourceMissing(name),
        .destinationConflict(name),
        .verificationFailed(file: name, expected: "a", actual: "b"),
        .sizeMismatch(file: name, expected: 1, actual: 2),
        .uncachedVerificationUnavailable(file: name),
        .localContentChanged(model: name, detail: "unexpected local file"),
        .localContentChanged(model: "Solo", detail: name),
        .archiveIncomplete(model: name),
        .archiveNotHealthy(model: name, problems: ["a"]),
        .archiveNotHealthy(model: "Solo", problems: ["Missing file: \(name)"]),
        .linkedFileMissing(model: name, path: "/store/a"),
        .linkedFileMissing(model: "Solo", path: name),
        .archiveNotDeleted(model: name, detail: "a"),
        .archiveNotDeleted(model: "Solo", detail: name),
        .archiveBehindBrokenLink(model: name, link: "archives/ollama", target: "/disk"),
        .archiveBehindBrokenLink(model: "Solo", link: name, target: "/disk"),
        .archiveBehindBrokenLink(model: "Solo", link: "archives/ollama", target: name),
        .ioFailure(path: name, underlying: "a"),
    ])
    func transferErrorIsOneLine(error: TransferError) {
        let message = error.localizedDescription
        #expect(message.contains(Self.shownName))
        #expect(message.rangeOfCharacter(from: .newlines) == nil)
        // The alert must not escape it a second time.
        #expect(MessageText.failure(of: "Solo", error: error) == "Solo: \(message)")
    }

    @Test("The error about a failed checksum shows the start of both checksums on one line, with text direction controls escaped")
    func checksumsAreOnOneLine() {
        let error = TransferError.verificationFailed(file: "a", expected: "bad\nname\u{202E}1234567", actual: "0123456789\n\u{202C}ab")
        #expect(error.localizedDescription == #"SHA-256 verification FAILED for a (expected bad\nname\u{202E}123…, got 0123456789\n\u{202C}…). "#
            + "Local copy was NOT touched.")
    }

    @Test("The error about a failed checksum stays short if a checksum has many invisible characters after a letter")
    func checksumWithManyInvisibleCharactersIsCutOff() {
        let expected = "a" + String(repeating: "\u{FE0F}", count: 10_000)
        let error = TransferError.verificationFailed(file: "a", expected: expected, actual: "0123456789abcdef")
        let shown = "a" + String(repeating: #"\u{FE0F}"#, count: 11)
        #expect(error.localizedDescription == "SHA-256 verification FAILED for a (expected \(shown)…, got 0123456789ab…). Local copy was NOT touched.")
    }

    @Test("The error about an archive with many problems names the first ones and says how many more there are", arguments: [
        (count: 3, shown: "1; 2; 3"), (4, "1; 2; 3; and 1 more"), (20, "1; 2; 3; and 17 more"),
    ])
    func archiveProblemsAreLimited(count: Int, shown: String) {
        let error = TransferError.archiveNotHealthy(model: "Solo", problems: (1...count).map(String.init))
        #expect(error.localizedDescription == "The archive of Solo has problems, so it can't stand in for the local copy: \(shown). "
            + "Local copy was NOT deleted.")
    }

    @Test("Vault errors show names and paths on one line, with text direction controls escaped", arguments: [
        VaultStoreError.vaultNotMounted(path),
        .vaultNotWritable(path),
        .invalidManifest("\(path): The data isn’t in the correct format."),
        .stagingFolderHoldsArchive(folder: path, archiveFolder: nil),
        .stagingFolderHoldsArchive(folder: ".staging/a", archiveFolder: path),
    ])
    func vaultErrorIsOneLine(error: VaultStoreError) {
        let message = error.localizedDescription
        #expect(message.contains(Self.shownPath))
        #expect(!message.unicodeScalars.contains { "\n\u{202E}\u{202C}".unicodeScalars.contains($0) })
        // The alert must not escape it a second time.
        #expect(MessageText.message(of: error) == message)
        #expect(MessageText.failure(of: "Solo", error: error) == "Solo: \(message)")
    }

    @Test("A failed archive shows text direction controls in the path of a share that isn't there")
    func failedArchiveShowsDirectionControls() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let share = sandbox.baseURL.appendingPathComponent("share \u{202E}123\u{202C}")
        let engine = TransferEngine(
            vault: VaultStore(rootURL: share.appendingPathComponent("ModelVault")), database: try CatalogDatabase(path: sandbox.dbURL.path)
        )
        let model = LocalModel(
            providerId: .omlx, displayName: "Solo", rootPath: sandbox.homeURL.path, relativePath: "Solo",
            fullPath: sandbox.homeURL.appendingPathComponent("Solo").path, totalBytes: 0, allocatedBytes: 0, fileCount: 0, files: []
        )

        let error = try #require(await #expect(throws: VaultStoreError.self) { try await engine.archive(model: model) })
        let failure = MessageText.failure(of: model.displayName, error: error)
        #expect(failure.hasPrefix("Solo: Network share vault is not mounted or accessible: /"))
        #expect(failure.hasSuffix(#"/share \u{202E}123\u{202C}/ModelVault"#))
    }

    @Test("Audit log entries about an archive show its name, ID and paths on one line")
    func auditEntriesAreOneLine() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let (engine, options) = try makeEngine(in: sandbox)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let archive = makeArchive(
            archiveId: "a\nb\u{202E}c-1234", displayName: Self.name, originalRelativePath: Self.name, file: "\(Self.name).safetensors"
        )
        func newestEntry() async throws -> AuditRecord { try #require(try await database.fetchAuditLog(limit: 1).first) }

        #expect(try await !engine.verifyArchive(manifest: archive).isHealthy)
        let failedVerify = try await newestEntry()
        #expect(failedVerify.heading == "VERIFY • \(Self.shownName)")
        #expect(failedVerify.shownDetail == "Missing file: \(Self.shownName).safetensors")

        let payload = VaultStore(rootURL: sandbox.vaultURL).payloadDirectoryURL(for: archive)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data([1]).write(to: payload.appendingPathComponent("\(Self.name).safetensors"))
        let restored = try await engine.restore(manifest: archive, options: options)
        #expect(restored.hasSuffix("/.omlx/models/\(Self.name)"))
        let restore = try await newestEntry()
        #expect(restore.heading == "RESTORE • \(Self.shownName)")
        #expect(restore.shownDetail.hasSuffix("/.omlx/models/\(Self.shownName)"))

        let local = LocalModel(
            providerId: .omlx, displayName: Self.name, rootPath: sandbox.homeURL.appendingPathComponent(".omlx/models").path,
            relativePath: Self.name, fullPath: restored, totalBytes: 1, allocatedBytes: 1, fileCount: 1, files: archive.files
        )
        _ = try await engine.freeLocalSpaceIfArchived(model: local, manifest: archive)
        let localDeletion = try await newestEntry()
        #expect(localDeletion.heading == "DELETE_LOCAL • \(Self.shownName)")
        #expect(localDeletion.shownDetail.hasSuffix(#" after verifying archive a\nb\u{202E}c-12"#))

        try await engine.deleteArchive(manifest: archive)
        let deletion = try await newestEntry()
        #expect(deletion.heading == "DELETE_ARCHIVE • \(Self.shownName)")
        #expect(deletion.shownDetail == #"Removed archive a\nb\u{202E}c-12 from share"#)
        #expect(deletion.modelName == Self.name) // Only what is shown is escaped.
    }

    @Test("An audit log entry keeps all of a name that has a NUL character")
    func auditEntryKeepsNameWithNUL() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.appendAudit(makeAuditRecord(modelName: "Solo\0-backup é🦙", detail: "a\0b"))
        try await database.appendAudit(makeAuditRecord(modelName: "", detail: ""))

        let entries = try await database.fetchAuditLog()
        let entry = try #require(entries.first { !$0.modelName.isEmpty })
        #expect(entry.modelName == "Solo\0-backup é🦙")
        #expect(entry.heading == #"VERIFY • Solo\0-backup é🦙"#)
        #expect(entry.detail == "a\0b")
        #expect(entries.contains { $0.modelName.isEmpty && $0.detail.isEmpty })
    }

    @Test("An audit log entry's detail is shown on one line, and escaped text in it isn't escaped again")
    func auditDetailIsOneLine() {
        #expect(makeAuditRecord(modelName: "Solo", detail: "a\r\nb\u{2028}c").shownDetail == #"a\r\nb\u{2028}c"#)
        #expect(makeAuditRecord(modelName: "Solo", detail: #"a\\b\n"#).shownDetail == #"a\\b\n"#)
    }

    @Test("Text direction controls and other invisible characters in an audit log entry's detail are shown", arguments: [
        (detail: "Removed archive a\u{202E}b from share", shown: #"Removed archive a\u{202E}b from share"#), // As older versions stored it
        ("a\u{2067}b\u{2069}", #"a\u{2067}b\u{2069}"#),
        ("a\0b\u{200B}c\u{3164}", #"a\0b\u{200B}c\u{3164}"#),
        ("Freed 4.2 GB • café 🦙 “a”", "Freed 4.2 GB • café 🦙 “a”"),
    ])
    func auditDetailShowsInvisibleCharacters(detail: String, shown: String) {
        let record = makeAuditRecord(modelName: "Solo", detail: detail)
        #expect(record.shownDetail == shown)
        #expect(makeAuditRecord(modelName: "Solo", detail: record.shownDetail).shownDetail == shown) // Escaping again changes nothing.
    }

    private func makeEngine(in sandbox: SyntheticSandbox) throws -> (engine: TransferEngine, options: TransferOptions) {
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        return (
            TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path)),
            TransferOptions(localRestoreSafetyBufferBytes: 0, restoreHomeDirectory: sandbox.homeURL.path)
        )
    }

    private func makeArchive(
        archiveId: String = UUID().uuidString, displayName: String, originalRelativePath: String = "Solo", file: String = "a.safetensors"
    ) -> ArchiveManifest {
        ArchiveManifest(
            archiveId: archiveId, providerId: .omlx, displayName: displayName,
            metadata: ModelMetadata(), originalRoot: "~/.omlx/models", originalRelativePath: originalRelativePath,
            archiveFolderRelativePath: "archives/omlx/solo", archivedAt: Date(), totalBytes: 1,
            files: [ModelFileRecord(relativePath: file, sizeBytes: 1, allocatedBytes: 1)]
        )
    }

    private func makeAuditRecord(modelName: String, detail: String) -> AuditRecord {
        AuditRecord(
            action: "verify", modelName: modelName, providerId: "omlx", bytesTransferred: 0, bytesReclaimed: 0,
            status: "completed", detail: detail
        )
    }
}
