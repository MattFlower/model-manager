import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct AuditRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let action: String       // "archive", "restore", "verify", "delete_local", "delete_archive"
    public let modelName: String
    public let providerId: String
    public let bytesTransferred: Int64
    public let bytesReclaimed: Int64
    public let status: String       // "started", "completed", "failed", "cancelled"
    public let detail: String

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        action: String,
        modelName: String,
        providerId: String,
        bytesTransferred: Int64,
        bytesReclaimed: Int64,
        status: String,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.modelName = modelName
        self.providerId = providerId
        self.bytesTransferred = bytesTransferred
        self.bytesReclaimed = bytesReclaimed
        self.status = status
        self.detail = detail
    }

    /// What the audit log shows above `shownDetail`. The name is stored as it is, so it's escaped here.
    public var heading: String { "\(action.uppercased()) • \(MessageText.singleLine(modelName))" }

    /// `detail` on one line and with invisible characters escaped, because either could make it look like the app wrote
    /// something else. Entries from older versions can hold an archive's ID as it is.
    public var shownDetail: String {
        // Names in the detail may be escaped already, so its backslashes stay as they are.
        MessageText.singleLineKeepingBackslashes(detail)
    }
}

public struct FileCheckpoint: Codable, Sendable, Hashable {
    public let jobId: String
    public let relativePath: String
    public let expectedSize: Int64
    public let sha256: String
    public let verified: Bool

    public init(jobId: String, relativePath: String, expectedSize: Int64, sha256: String, verified: Bool) {
        self.jobId = jobId
        self.relativePath = relativePath
        self.expectedSize = expectedSize
        self.sha256 = sha256
        self.verified = verified
    }
}

public enum CatalogDatabaseError: Error, LocalizedError {
    case openFailed(String)
    case sqlError(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open catalog database: \(msg)"
        case .sqlError(let msg): return "SQLite error: \(msg)"
        }
    }
}

/// Zero-dependency SQLite3 actor storing the offline archive manifest cache,
/// resumable transfer file checkpoints, and the transfer audit log.
public actor CatalogDatabase {
    private nonisolated(unsafe) var db: OpaquePointer?
    public let path: String

    public init(path: String? = nil) throws {
        let resolvedPath = path ?? AppConfig.defaultSupportDirectory
            .appendingPathComponent("catalog.sqlite").path
        self.path = resolvedPath

        let parent = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        if sqlite3_open_v2(resolvedPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw CatalogDatabaseError.openFailed(msg)
        }
        self.db = handle
        try Self.exec(handle, sql: "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
        try Self.createTables(handle)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func createTables(_ db: OpaquePointer?) throws {
        let schema = """
        CREATE TABLE IF NOT EXISTS vault_manifests (
            vault_path TEXT NOT NULL,
            archive_id TEXT NOT NULL,
            archived_at REAL NOT NULL,
            manifest_json TEXT NOT NULL,
            PRIMARY KEY (vault_path, archive_id)
        );

        CREATE TABLE IF NOT EXISTS vault_ids (
            vault_path TEXT NOT NULL PRIMARY KEY,
            vault_id TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS transfer_checkpoints (
            job_id TEXT NOT NULL,
            relative_path TEXT NOT NULL,
            expected_size INTEGER NOT NULL,
            sha256 TEXT NOT NULL,
            verified INTEGER NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (job_id, relative_path)
        );

        CREATE TABLE IF NOT EXISTS audit_log (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            action TEXT NOT NULL,
            model_name TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            bytes_transferred INTEGER NOT NULL,
            bytes_reclaimed INTEGER NOT NULL,
            status TEXT NOT NULL,
            detail TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_audit_timestamp ON audit_log(timestamp DESC);
        """
        try exec(db, sql: schema)
    }

    private static func exec(_ db: OpaquePointer?, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQL execution failed"
            sqlite3_free(errMsg)
            throw CatalogDatabaseError.sqlError(msg)
        }
    }

    // MARK: - Archived Manifest Mirror

    // Each vault has its own list, so that one vault's archives are never shown for another. A copy of a vault has archives
    // with the same IDs. A list is for a path, because that is all that's known of a vault while it's offline. Another share
    // may be mounted at that path later, so a list also says which vault it's from.

    /// Saves what a read of `vault` found. `vaultId` is the ID in its metadata, or nil if that couldn't be read. A list that
    /// an older version saved is obsolete then: see `adoptListWithoutVault`.
    public func replaceManifests(_ manifests: [ArchiveManifest], of vault: VaultStore, vaultId: String? = nil) throws {
        try inTransaction {
            try Self.exec(db, sql: "DROP TABLE IF EXISTS archived_manifests;")
            try startList(of: vault, vaultId: vaultId)
            for m in manifests {
                try insert(m, of: vault)
            }
        }
    }

    /// Adds a new archive to the list of `vault`. If the list is from another vault, which was at the same path before, this
    /// starts a new one. `vaultId` is as in `replaceManifests`.
    public func upsertManifest(_ manifest: ArchiveManifest, of vault: VaultStore, vaultId: String? = nil) throws {
        try inTransaction {
            if let vaultId {
                let key = Self.key(of: vault)
                // If it's not known where the list is from, it most likely is from this vault.
                let isFromOther = try hasRow("SELECT 1 FROM vault_ids WHERE vault_path = ? AND vault_id <> ?;", binding: [key, vaultId])
                if try isFromOther || !hasRow("SELECT 1 FROM vault_manifests WHERE vault_path = ?;", binding: [key]) {
                    try startList(of: vault, vaultId: vaultId)
                }
            }
            try insert(manifest, of: vault)
        }
    }

    /// Makes the list of `vault` an empty one.
    private func startList(of vault: VaultStore, vaultId: String?) throws {
        let key = Self.key(of: vault)
        try run("DELETE FROM vault_manifests WHERE vault_path = ?;", binding: [key])
        try run("DELETE FROM vault_ids WHERE vault_path = ?;", binding: [key])
        if let vaultId {
            try run("INSERT INTO vault_ids (vault_path, vault_id) VALUES (?, ?);", binding: [key, vaultId])
        }
    }

    private func insert(_ manifest: ArchiveManifest, of vault: VaultStore) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        let jsonStr = String(data: data, encoding: .utf8) ?? "{}"

        let sql = """
        INSERT OR REPLACE INTO vault_manifests (vault_path, archive_id, archived_at, manifest_json)
        VALUES (?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        try bind(Self.key(of: vault), at: 1, of: stmt)
        try bind(manifest.archiveId, at: 2, of: stmt)
        sqlite3_bind_double(stmt, 3, manifest.archivedAt.timeIntervalSince1970)
        try bind(jsonStr, at: 4, of: stmt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    public func deleteManifest(archiveId: String, of vault: VaultStore) throws {
        try run(
            "DELETE FROM vault_manifests WHERE vault_path = ? AND archive_id = ?;",
            binding: [Self.key(of: vault), archiveId]
        )
    }

    /// The archives that `vault` had when it was last read, with those archived or deleted since. Empty if it was never read.
    public func fetchManifests(of vault: VaultStore) throws -> [ArchiveManifest] {
        try fetchList(of: vault).manifests
    }

    /// `fetchManifests` with the ID of the vault that they are from. That isn't `vault` if another vault was at the same path
    /// when the list was saved: see `VaultStore.isAnotherVault`. The ID is nil if it isn't known or if there are no archives.
    public func fetchList(of vault: VaultStore) throws -> (manifests: [ArchiveManifest], vaultId: String?) {
        // In one statement, because another process, such as the CLI, may save another list at any time.
        let sql = """
        SELECT manifest_json, (SELECT vault_id FROM vault_ids WHERE vault_path = ?1)
        FROM vault_manifests WHERE vault_path = ?1 ORDER BY archived_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        try bind(Self.key(of: vault), at: 1, of: stmt)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var results: [ArchiveManifest] = []
        var vaultId: String?
        while sqlite3_step(stmt) == SQLITE_ROW {
            vaultId = Self.text(at: 1, of: stmt)
            if let cStr = sqlite3_column_text(stmt, 0) {
                let str = String(cString: cStr)
                if let data = str.data(using: .utf8),
                   let manifest = try? decoder.decode(ArchiveManifest.self, from: data) {
                    results.append(manifest)
                }
            }
        }
        return (results, vaultId)
    }

    /// Older versions of the app saved a single list, in `archived_manifests`, without its vault. Most likely it's from the
    /// vault that is configured when this version first runs, so this makes it the list of `vault`. Not if `vault` has a list
    /// or any vault was read since, because then it's obsolete. Deletes the old list, so that it can't become the list of a
    /// vault that is chosen later.
    public func adoptListWithoutVault(for vault: VaultStore?) throws {
        try inTransaction {
            guard try hasTable("archived_manifests") else { return }
            if let vault {
                try run("""
                    INSERT OR IGNORE INTO vault_manifests (vault_path, archive_id, archived_at, manifest_json)
                    SELECT ?1, archive_id, archived_at, manifest_json FROM archived_manifests
                    WHERE NOT EXISTS (SELECT 1 FROM vault_manifests WHERE vault_path = ?1);
                    """, binding: [Self.key(of: vault)])
            }
            try Self.exec(db, sql: "DROP TABLE archived_manifests;")
        }
    }

    private static func key(of vault: VaultStore) -> String {
        vault.rootURL.path
    }

    private func hasTable(_ name: String) throws -> Bool {
        try hasRow("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?;", binding: [name])
    }

    private func hasRow(_ sql: String, binding values: [String]) throws -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            try bind(value, at: Int32(index + 1), of: stmt)
        }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    private func inTransaction(_ body: () throws -> Void) throws {
        try Self.exec(db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try body()
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Runs a statement that returns no rows.
    private func run(_ sql: String, binding values: [String]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            try bind(value, at: Int32(index + 1), of: stmt)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    /// With an explicit length, because SQLite would otherwise cut a name or an ID from the share short at a NUL character.
    /// Throws if the text is too long for SQLite.
    private func bind(_ text: String, at index: Int32, of stmt: OpaquePointer?) throws {
        let length = sqlite3_uint64(text.utf8.count)
        guard sqlite3_bind_text64(stmt, index, text, length, SQLITE_TRANSIENT, UInt8(SQLITE_UTF8)) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    private static func text(at column: Int32, of stmt: OpaquePointer?) -> String? {
        guard let text = sqlite3_column_text(stmt, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(stmt, column))), as: UTF8.self)
    }

    // MARK: - Transfer Checkpoints

    public func saveCheckpoint(_ cp: FileCheckpoint) throws {
        let sql = """
        INSERT OR REPLACE INTO transfer_checkpoints
            (job_id, relative_path, expected_size, sha256, verified, updated_at)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, cp.jobId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, cp.relativePath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, cp.expectedSize)
        sqlite3_bind_text(stmt, 4, cp.sha256, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 5, cp.verified ? 1 : 0)
        sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    public func fetchCheckpoints(jobId: String) throws -> [String: FileCheckpoint] {
        let sql = "SELECT relative_path, expected_size, sha256, verified FROM transfer_checkpoints WHERE job_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, jobId, -1, SQLITE_TRANSIENT)
        var map: [String: FileCheckpoint] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let relPtr = sqlite3_column_text(stmt, 0),
                  let shaPtr = sqlite3_column_text(stmt, 2) else { continue }
            let rel = String(cString: relPtr)
            let size = sqlite3_column_int64(stmt, 1)
            let sha = String(cString: shaPtr)
            let verified = sqlite3_column_int(stmt, 3) != 0
            map[rel] = FileCheckpoint(jobId: jobId, relativePath: rel, expectedSize: size, sha256: sha, verified: verified)
        }
        return map
    }

    public func clearCheckpoints(jobId: String) throws {
        let sql = "DELETE FROM transfer_checkpoints WHERE job_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, jobId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    // MARK: - Audit Log

    /// Replaces the record with the same ID, if there is one. If this throws, that record is still there.
    public func appendAudit(_ record: AuditRecord) throws {
        let sql = """
        INSERT OR REPLACE INTO audit_log
            (id, timestamp, action, model_name, provider_id, bytes_transferred, bytes_reclaimed, status, detail)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }

        try bind(record.id, at: 1, of: stmt)
        sqlite3_bind_double(stmt, 2, record.timestamp.timeIntervalSince1970)
        try bind(record.action, at: 3, of: stmt)
        try bind(record.modelName, at: 4, of: stmt)
        try bind(record.providerId, at: 5, of: stmt)
        sqlite3_bind_int64(stmt, 6, record.bytesTransferred)
        sqlite3_bind_int64(stmt, 7, record.bytesReclaimed)
        try bind(record.status, at: 8, of: stmt)
        try bind(record.detail, at: 9, of: stmt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
    }

    public func fetchAuditLog(limit: Int = 200) throws -> [AuditRecord] {
        let sql = """
        SELECT id, timestamp, action, model_name, provider_id, bytes_transferred, bytes_reclaimed, status, detail
        FROM audit_log ORDER BY timestamp DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CatalogDatabaseError.sqlError(lastError())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var rows: [AuditRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String { Self.text(at: i, of: stmt) ?? "" }
            rows.append(AuditRecord(
                id: col(0),
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                action: col(2),
                modelName: col(3),
                providerId: col(4),
                bytesTransferred: sqlite3_column_int64(stmt, 5),
                bytesReclaimed: sqlite3_column_int64(stmt, 6),
                status: col(7),
                detail: col(8)
            ))
        }
        return rows
    }

    private func lastError() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
    }
}
