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

    @Test("Archives whose IDs differ only after a null character are separate")
    func idsWithNullCharacters() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        let ids = ["run\0copy", "run\0other", "run"]
        let archives = ids.enumerated().map { archive($1, archivedAt: TimeInterval(-$0)) }
        try await database.replaceManifests(archives, of: vaultA, vaultId: "id\0A")
        #expect(try await database.fetchManifests(of: vaultA).map(\.archiveId) == ids)
        #expect(try await database.fetchList(of: vaultA).vaultId == "id\0A")

        try await database.upsertManifest(archive("run", name: "again", archivedAt: -2), of: vaultA)
        try await database.deleteManifest(archiveId: "run\0copy", of: vaultA)
        #expect(try await database.fetchManifests(of: vaultA).map(\.displayName) == ["model", "again"])
    }

    @Test("A list says which vault it's from, for when another share is mounted at the same path")
    func listHasIdOfItsVault() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        func list(of vault: VaultStore) async throws -> [String?] {
            let list = try await database.fetchList(of: vault)
            return [list.vaultId] + list.manifests.map(\.archiveId)
        }
        #expect(try await list(of: vaultA) == [nil])
        try await database.replaceManifests([archive("other")], of: vaultB, vaultId: "B")
        try await database.replaceManifests([], of: vaultA, vaultId: "first")
        #expect(try await list(of: vaultA) == [nil])
        try await database.upsertManifest(archive("a", archivedAt: 3), of: vaultA, vaultId: "first")
        try await database.upsertManifest(archive("b", archivedAt: 2), of: vaultA) // As if the metadata couldn't be read.
        #expect(try await list(of: vaultA) == ["first", "a", "b"])

        // Archiving to another share before it was read.
        try await database.upsertManifest(archive("c"), of: vaultA, vaultId: "second")
        #expect(try await list(of: vaultA) == ["second", "c"])
        try await database.replaceManifests([archive("d")], of: vaultA, vaultId: "third")
        #expect(try await list(of: vaultA) == ["third", "d"])
        try await database.replaceManifests([archive("e", archivedAt: 1)], of: vaultA)
        #expect(try await list(of: vaultA) == [nil, "e"])

        // It's not known that this list is from another vault.
        try await database.upsertManifest(archive("f"), of: vaultA, vaultId: "third")
        #expect(try await list(of: vaultA) == [nil, "e", "f"])
        #expect(try await list(of: vaultB) == ["B", "other"])
    }

    @Test("The first archive in a vault that was never read says which vault it's in")
    func firstArchiveHasIdOfItsVault() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.upsertManifest(archive("a"), of: vaultA, vaultId: "A")
        let list = try await database.fetchList(of: vaultA)
        #expect(list.vaultId == "A")
        #expect(list.manifests.map(\.archiveId) == ["a"])
    }

    @Test("Adding an archive keeps what a newer version saved in a way that this one can't read")
    func unreadableRowsAreKept() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        try await database.replaceManifests([archive("newer")], of: vaultA, vaultId: "A")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(sandbox.dbURL.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, "UPDATE vault_manifests SET manifest_json = '{}';", nil, nil, nil) == SQLITE_OK)

        try await database.upsertManifest(archive("added"), of: vaultA, vaultId: "A")
        #expect(try await database.fetchManifests(of: vaultA).map(\.archiveId) == ["added"])
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        try #require(sqlite3_prepare_v2(db, "SELECT group_concat(archive_id) FROM vault_manifests;", -1, &stmt, nil) == SQLITE_OK)
        try #require(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(Set(String(cString: sqlite3_column_text(stmt, 0)).split(separator: ",")) == ["newer", "added"])
    }

    @Test("Another vault at the same path is told by its ID, but not while the share is offline")
    func anotherVaultAtSamePath() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let vault = VaultStore(rootURL: sandbox.homeURL.appendingPathComponent("Share/ModelVault"))
        #expect(!vault.isAnotherVault(than: "first"))

        try fm.createDirectory(at: vault.rootURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!vault.isAnotherVault(than: "first"))
        let first = try vault.ensureInitialized().vaultId
        #expect(!vault.isAnotherVault(than: first))
        #expect(vault.isAnotherVault(than: "another"))

        try Data("damaged".utf8).write(to: vault.metadataURL)
        #expect(!vault.isAnotherVault(than: first))
        try fm.removeItem(at: vault.metadataURL)
        #expect(vault.isAnotherVault(than: first))
        #expect(try vault.ensureInitialized().vaultId != first)
        #expect(vault.isAnotherVault(than: first))
    }

    @Test("An index that is read while another share is mounted at the same path isn't taken for the other vault's")
    func indexIsFromVaultWithId() throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let fm = FileManager.default
        let vault = VaultStore(rootURL: sandbox.homeURL.appendingPathComponent("Share/ModelVault"))
        let others = ["B", "C", "D"].map { VaultStore(rootURL: sandbox.homeURL.appendingPathComponent("\($0)/ModelVault")) }
        var ids: [String] = []
        for (store, archiveId) in zip([vault] + others, ["first", "second", "third", "fourth"]) {
            try fm.createDirectory(at: store.rootURL, withIntermediateDirectories: true)
            ids.append(try store.ensureInitialized().vaultId)
            try store.writeManifestAtomically(archive(archiveId))
        }

        let undisturbed = try vault.loadManifestIndexWithVaultId()
        #expect(undisturbed.vaultId == ids[0])
        #expect(undisturbed.index.manifests.map(\.archiveId) == ["first"])

        func mount(_ store: VaultStore) throws {
            try fm.moveItem(at: vault.rootURL, to: sandbox.homeURL.appendingPathComponent("Ejected-\(UUID().uuidString)"))
            try fm.moveItem(at: store.rootURL, to: vault.rootURL)
        }
        var next = [others[0]]
        let disturbed = try vault.loadManifestIndexWithVaultId {
            if let store = next.popLast() { try mount(store) }
        }
        #expect(disturbed.vaultId == ids[1])
        #expect(disturbed.index.manifests.map(\.archiveId) == ["second"])

        // The index is that of the third, but the fourth is there by the time that its ID is read again.
        next = [others[2], others[1]]
        #expect {
            try vault.loadManifestIndexWithVaultId { if let store = next.popLast() { try mount(store) } }
        } throws: {
            if case VaultStoreError.vaultReplaced = $0 { true } else { false }
        }

        // That the metadata can't be read for a moment doesn't mean that another share was mounted.
        let metadata = try Data(contentsOf: vault.metadataURL)
        let unreadable = try vault.loadManifestIndexWithVaultId {
            let isReadable = (try? vault.readMetadata()) != nil
            try (isReadable ? Data("damaged".utf8) : metadata).write(to: vault.metadataURL)
        }
        #expect(unreadable.vaultId == nil)
        #expect(unreadable.index.manifests.map(\.archiveId) == ["fourth"])

        try fm.removeItem(at: vault.metadataURL)
        let unknown = try vault.loadManifestIndexWithVaultId()
        #expect(unknown.vaultId == nil)
        #expect(unknown.index.manifests.map(\.archiveId) == ["fourth"])
    }

    @Test("Two vault paths are the same if they have the same list, whatever `==` says about their accents")
    func samePath() async throws {
        let sandbox = try SyntheticSandbox()
        defer { sandbox.cleanup() }
        let database = try CatalogDatabase(path: sandbox.dbURL.path)
        func check(_ path: String, _ other: String, areSame expected: Bool) async throws {
            let vault = VaultStore(rootPath: path), otherVault = VaultStore(rootPath: other)
            #expect(vault.hasSamePath(as: otherVault) == expected)
            try await database.replaceManifests([archive("a")], of: vault)
            #expect(try await database.fetchManifests(of: otherVault).isEmpty != expected)
        }
        try await check("/Volumes/A/ModelVault", "/Volumes/A/ModelVault/", areSame: true)
        try await check("/Volumes/A/ModelVault", "/Volumes/B/ModelVault", areSame: false)
        // A URL spells most accents in one way, so both lead to the same folder.
        try await check("/Volumes/Caf\u{e9}/ModelVault", "/Volumes/Cafe\u{301}/ModelVault", areSame: true)
        // But not that of the ångström sign.
        let sign = "/Volumes/\u{212b}/ModelVault", letter = "/Volumes/\u{c5}/ModelVault"
        #expect(sign == letter)
        try await check(sign, letter, areSame: false)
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
        #expect(try await database.fetchList(of: vault).vaultId == vault.readMetadata().vaultId)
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
