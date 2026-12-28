import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Names and Paths in Messages")
struct MessageTextTests {
    private static let name = "Solo\n\nOther: failed"
    private static let shownName = #"Solo\n\nOther: failed"#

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

    @Test("A failure stays on one line whatever the error says, and escaped text isn't escaped again", arguments: [
        (message: "The file “a.gguf” couldn’t be opened.", shown: "The file “a.gguf” couldn’t be opened."),
        ("The file “a\r\n\nOther: failed” couldn’t be opened.", #"The file “a\r\n\nOther: failed” couldn’t be opened."#),
        ("a\u{2028}b\u{2029}c\u{85}d", #"a\u{2028}b\u{2029}c\u{0085}d"#),
        (#"a\\b\n"#, #"a\\b\n"#),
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
        .linkedFileMissing(model: name, path: "/store/a"),
        .linkedFileMissing(model: "Solo", path: name),
        .archiveNotDeleted(model: name, detail: "a"),
        .archiveNotDeleted(model: "Solo", detail: name),
        .ioFailure(path: name, underlying: "a"),
    ])
    func transferErrorIsOneLine(error: TransferError) {
        let message = error.localizedDescription
        #expect(message.contains(Self.shownName))
        #expect(message.rangeOfCharacter(from: .newlines) == nil)
        // The alert must not escape it a second time.
        #expect(MessageText.failure(of: "Solo", error: error) == "Solo: \(message)")
    }

    private func makeEngine(in sandbox: SyntheticSandbox) throws -> (engine: TransferEngine, options: TransferOptions) {
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        return (
            TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path)),
            TransferOptions(localRestoreSafetyBufferBytes: 0, restoreHomeDirectory: sandbox.homeURL.path)
        )
    }

    private func makeArchive(displayName: String, originalRelativePath: String = "Solo") -> ArchiveManifest {
        ArchiveManifest(
            archiveId: UUID().uuidString, modelKey: "omlx:Solo", providerId: .omlx, displayName: displayName,
            metadata: ModelMetadata(), originalRoot: "~/.omlx/models", originalRelativePath: originalRelativePath,
            archiveFolderRelativePath: "archives/omlx/solo", archivedAt: Date(), totalBytes: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", sizeBytes: 1, allocatedBytes: 1)]
        )
    }
}
