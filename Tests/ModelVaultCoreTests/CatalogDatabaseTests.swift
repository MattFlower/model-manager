import Foundation
import SQLite3
import Testing
@testable import ModelVaultCore

@Suite("Offline archive lists")
struct CatalogDatabaseTests {
    private let vaultA = VaultStore(rootPath: "/Volumes/A/ModelVault")
    private let vaultB = VaultStore(rootPath: "/Volumes/B/ModelVault")

    private func archive(_ id: String, name: String = "model", archivedAt: TimeInterval = 0) -> ArchiveManifest {
        ArchiveManifest(
            archiveId: id,
            modelKey: "omlx:\(name)",
            providerId: .omlx,
            displayName: name,
            metadata: ModelMetadata(),
            originalRoot: "~/.omlx/models",
            originalRelativePath: name,
            archiveFolderRelativePath: "archives/omlx/\(id)",
            archivedAt: Date(timeIntervalSince1970: archivedAt),
            totalBytes: 1,
            files: []
        )
    }

    /// Creates a catalog as versions before MM-42 did, with one list that doesn't say which vault it's from.
    private func createOldCatalog(at url: URL, archives: [ArchiveManifest]) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, """
            CREATE TABLE archived_manifests (
                archive_id TEXT PRIMARY KEY,
                model_key TEXT NOT NULL,
                provider_id TEXT NOT NULL,
                display_name TEXT NOT NULL,
                archived_at REAL NOT NULL,
                total_bytes INTEGER NOT NULL,
                manifest_json TEXT NOT NULL
            );
            CREATE INDEX idx_archived_model_key ON archived_manifests(model_key);
            """, nil, nil, nil) == SQLITE_OK)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        for archive in archives {
            let json = String(decoding: try encoder.encode(archive), as: UTF8.self)
            try #require(sqlite3_exec(db, """
                INSERT INTO archived_manifests VALUES (\(quoted(archive.archiveId)), \(quoted(archive.modelKey)), 'omlx',
                    \(quoted(archive.displayName)), \(archive.archivedAt.timeIntervalSince1970), 1, \(quoted(json)));
                """, nil, nil, nil) == SQLITE_OK)
        }
    }

    @Test("A vault that was never read has no archives, although another vault's are saved")
    func listIsOnlyForItsVault() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let saved = [archive("new", archivedAt: 2), archive("old", archivedAt: 1)]
        try await CatalogDatabase(path: sandbox.dbURL.path).replaceManifests(saved, of: vaultA)

        // As after a relaunch.
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        #expect(try await database.fetchManifests(of: vaultB).isEmpty)
        #expect(try await database.fetchManifests(of: vaultA) == saved)
        // The path in the settings may end with a slash.
        #expect(try await database.fetchManifests(of: VaultStore(rootPath: "/Volumes/A/ModelVault/")) == saved)
    }

    @Test("Changing one vault's list leaves another's as it is, even if both have an archive with the same ID")
    func listsChangeSeparately() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.replaceManifests([archive("shared", name: "in A")], of: vaultA)
        try await database.replaceManifests([archive("shared", name: "in B"), archive("other")], of: vaultB)
        func names(in vault: VaultStore) async throws -> Set<String> {
            Set(try await database.fetchManifests(of: vault).map(\.displayName))
        }
        #expect(try await names(in: vaultA) == ["in A"])
        #expect(try await names(in: vaultB) == ["in B", "model"])

        try await database.upsertManifest(archive("shared", name: "again in B"), of: vaultB)
        #expect(try await names(in: vaultA) == ["in A"])
        #expect(try await names(in: vaultB) == ["again in B", "model"])

        try await database.deleteManifest(archiveId: "shared", of: vaultB)
        #expect(try await names(in: vaultA) == ["in A"])
        #expect(try await names(in: vaultB) == ["model"])

        try await database.replaceManifests([], of: vaultB)
        #expect(try await names(in: vaultA) == ["in A"])
        #expect(try await names(in: vaultB).isEmpty)
    }

    @Test("Archiving to a vault and deleting from it change only that vault's list")
    func transfersChangeOnlyTheirVault() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try sandbox.createHuggingFaceModel()
        let model = try #require(await ProviderRegistry().scanAll(env: sandbox.environment()).models.first)
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.replaceManifests([archive("in A")], of: vaultA)
        let vault = VaultStore(rootURL: sandbox.vaultURL)
        let engine = TransferEngine(vault: vault, database: database)
        let options = TransferOptions(
            nasSafetyBufferBytes: 1024 * 1024,
            localRestoreSafetyBufferBytes: 1024 * 1024,
            restoreHomeDirectory: sandbox.homeURL.path
        )

        let manifest = try await engine.archive(model: model, options: options)
        #expect(try await database.fetchManifests(of: vault).map(\.archiveId) == [manifest.archiveId])
        // As if vault A were a copy of this one.
        try await database.upsertManifest(manifest, of: vaultA)
        try await engine.deleteArchive(manifest: manifest)
        #expect(try await database.fetchManifests(of: vault).isEmpty)
        #expect(Set(try await database.fetchManifests(of: vaultA).map(\.archiveId)) == ["in A", manifest.archiveId])
    }

    @Test("The list that an older version saved is kept for the vault that is configured at the first launch, and no other")
    func oldListIsAdoptedOnce() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let saved = [archive("new", name: "It's new", archivedAt: 2), archive("old", archivedAt: 1)]
        try createOldCatalog(at: sandbox.dbURL, archives: saved)

        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.adoptListWithoutVault(for: vaultA)
        #expect(try await database.fetchManifests(of: vaultA) == saved)

        // The next launch, after another vault was chosen.
        let relaunched = try CatalogDatabase(path: sandbox.dbURL.path)
        try await relaunched.adoptListWithoutVault(for: vaultB)
        #expect(try await relaunched.fetchManifests(of: vaultB).isEmpty)
        #expect(try await relaunched.fetchManifests(of: vaultA) == saved)
    }

    @Test("The list that an older version saved isn't mixed with a newer one, even if the vault is empty now", arguments: [[], ["new"]])
    func oldListIsObsoleteOnceVaultIsRead(newIds: [String]) async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try createOldCatalog(at: sandbox.dbURL, archives: [archive("old")])
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.replaceManifests(newIds.map { archive($0) }, of: vaultA)
        try await database.adoptListWithoutVault(for: vaultA)
        #expect(try await database.fetchManifests(of: vaultA).map(\.archiveId) == newIds)
    }

    @Test("The list that an older version saved doesn't bring back an archive that a new one replaced")
    func oldListIsObsoleteOnceVaultHasNewArchive() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try createOldCatalog(at: sandbox.dbURL, archives: [archive("old")])
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.upsertManifest(archive("new"), of: vaultA)
        try await database.deleteManifest(archiveId: "old", of: vaultA)
        try await database.adoptListWithoutVault(for: vaultA)
        #expect(try await database.fetchManifests(of: vaultA).map(\.archiveId) == ["new"])
    }

    @Test("The list that an older version saved isn't kept for a vault that is chosen later")
    func oldListIsDroppedWithoutVault() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        try createOldCatalog(at: sandbox.dbURL, archives: [archive("old")])
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.adoptListWithoutVault(for: nil)
        try await database.adoptListWithoutVault(for: vaultA)
        #expect(try await database.fetchManifests(of: vaultA).isEmpty)
    }
}
