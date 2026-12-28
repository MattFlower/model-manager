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
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        try vault.ensureInitialized()
        let engine = TransferEngine(vault: vault, database: try CatalogDatabase(path: sandbox.dbURL.path))
        let options = TransferOptions(localRestoreSafetyBufferBytes: 0, restoreHomeDirectory: sandbox.homeURL.path)
        let archive = ArchiveManifest(
            archiveId: UUID().uuidString, modelKey: "omlx:Solo", providerId: .omlx, displayName: Self.name,
            metadata: ModelMetadata(), originalRoot: "~/.omlx/models", originalRelativePath: "Solo",
            archiveFolderRelativePath: "archives/omlx/solo", archivedAt: Date(), totalBytes: 1,
            files: [ModelFileRecord(relativePath: "a.safetensors", sizeBytes: 1, allocatedBytes: 1)]
        )

        let error = try #require(await #expect(throws: TransferError.self) {
            try await engine.restore(manifest: archive, options: options)
        })
        let alert = [MessageText.failure(of: archive.displayName, error: error), MessageText.failure(of: "Third", error: error)]
            .joined(separator: "\n\n")
        let paragraphs = alert.components(separatedBy: "\n\n")
        #expect(paragraphs.count == 2)
        #expect(paragraphs.first?.hasPrefix("\(Self.shownName): Source file missing: /") == true)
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
}
