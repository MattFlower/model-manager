import Foundation

public struct VaultMetadata: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public let schemaVersion: Int
    public let vaultId: String
    public let createdAt: Date
    public let createdByHost: String

    public init(
        schemaVersion: Int = VaultMetadata.currentSchemaVersion,
        vaultId: String = UUID().uuidString,
        createdAt: Date = Date(),
        createdByHost: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) {
        self.schemaVersion = schemaVersion
        self.vaultId = vaultId
        self.createdAt = createdAt
        self.createdByHost = createdByHost
    }
}

public struct StaleStagingEntry: Sendable, Identifiable, Hashable {
    public var id: String { jobId }
    public let jobId: String
    public let url: URL
    public let sizeBytes: Int64
    public let modifiedAt: Date?
}

public struct CorruptManifestEntry: Sendable, Equatable {
    public let fileName: String
    public let errorDescription: String

    public init(fileName: String, errorDescription: String) {
        self.fileName = fileName
        self.errorDescription = errorDescription
    }
}

public struct VaultIndexLoadResult: Sendable {
    public let manifests: [ArchiveManifest]
    public let corruptFiles: [CorruptManifestEntry]

    public init(manifests: [ArchiveManifest], corruptFiles: [CorruptManifestEntry]) {
        self.manifests = manifests
        self.corruptFiles = corruptFiles
    }

    /// All manifests. Throws if any of them couldn't be read, for callers that must not overlook an archive.
    func everyManifest() throws -> [ArchiveManifest] {
        if let bad = corruptFiles.first {
            throw VaultStoreError.invalidManifest("\(bad.fileName): \(bad.errorDescription)")
        }
        return manifests
    }
}

public enum VaultStoreError: Error, LocalizedError {
    case vaultNotMounted(String)
    case vaultNotWritable(String)
    case invalidManifest(String)

    public var errorDescription: String? {
        switch self {
        case .vaultNotMounted(let path): return "Network share vault is not mounted or accessible: \(path)"
        case .vaultNotWritable(let path): return "Network share vault is not writable: \(path)"
        case .invalidManifest(let msg): return "Invalid archive manifest: \(msg)"
        }
    }
}

/// Manages the self-describing archive repository layout on the mounted network share.
public struct VaultStore: Sendable {
    public let rootURL: URL

    public var metadataURL: URL { rootURL.appendingPathComponent("vault.json") }
    public var stagingRootURL: URL { rootURL.appendingPathComponent(".staging", isDirectory: true) }
    public var indexRootURL: URL { rootURL.appendingPathComponent("index", isDirectory: true) }
    public var ollamaBlobsRootURL: URL { rootURL.appendingPathComponent("ollama-blobs", isDirectory: true) }
    public var archivesRootURL: URL { rootURL.appendingPathComponent("archives", isDirectory: true) }

    public init(rootPath: String) {
        self.rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public var isAccessible: Bool {
        let parent = rootURL.deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: rootURL.path) || FileManager.default.fileExists(atPath: parent.path)
    }

    public var isInitialized: Bool {
        FileManager.default.fileExists(atPath: metadataURL.path)
    }

    public func isWritable() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootURL.path) {
            return fm.isWritableFile(atPath: rootURL.path)
        }
        return fm.isWritableFile(atPath: rootURL.deletingLastPathComponent().path)
    }

    /// Initializes the vault directory structure idempotently.
    @discardableResult
    public func ensureInitialized() throws -> VaultMetadata {
        guard isAccessible else {
            throw VaultStoreError.vaultNotMounted(rootURL.path)
        }
        guard isWritable() else {
            throw VaultStoreError.vaultNotWritable(rootURL.path)
        }

        let fm = FileManager.default
        for dir in [rootURL, stagingRootURL, indexRootURL, ollamaBlobsRootURL, archivesRootURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if let existing = try? readMetadata() {
            return existing
        }

        let meta = VaultMetadata()
        try writeJSONAtomically(meta, to: metadataURL)
        return meta
    }

    public func readMetadata() throws -> VaultMetadata {
        let data = try Data(contentsOf: metadataURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VaultMetadata.self, from: data)
    }

    /// Fast index scan over SMB: reads only the small JSON files in `index/` and surfaces corrupt entries.
    public func loadManifestIndex() throws -> VaultIndexLoadResult {
        guard isInitialized || FileManager.default.fileExists(atPath: indexRootURL.path) else {
            throw VaultStoreError.vaultNotMounted(rootURL.path)
        }
        guard FileManager.default.fileExists(atPath: indexRootURL.path) else {
            return VaultIndexLoadResult(manifests: [], corruptFiles: [])
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: indexRootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var manifests: [ArchiveManifest] = []
        var corrupt: [CorruptManifestEntry] = []
        for url in entries where url.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: url)
                let manifest = try decoder.decode(ArchiveManifest.self, from: data)
                manifests.append(manifest)
            } catch {
                corrupt.append(CorruptManifestEntry(
                    fileName: url.lastPathComponent,
                    errorDescription: error.localizedDescription
                ))
            }
        }
        manifests.sort { $0.archivedAt > $1.archivedAt }
        corrupt.sort { $0.fileName < $1.fileName }
        return VaultIndexLoadResult(manifests: manifests, corruptFiles: corrupt)
    }

    /// Loads valid manifests from `index/`. Throws if the vault is missing or not initialized.
    public func loadAllManifests() throws -> [ArchiveManifest] {
        try loadManifestIndex().manifests
    }

    func loadEveryManifest() throws -> [ArchiveManifest] {
        try loadManifestIndex().everyManifest()
    }

    public func indexFileURL(for archiveId: String) -> URL {
        indexRootURL.appendingPathComponent("\(archiveId).json")
    }

    public func archiveDirectoryURL(for manifest: ArchiveManifest) -> URL {
        rootURL.appendingPathComponent(manifest.archiveFolderRelativePath, isDirectory: true)
    }

    public func payloadDirectoryURL(for manifest: ArchiveManifest) -> URL {
        archiveDirectoryURL(for: manifest).appendingPathComponent("payload", isDirectory: true)
    }

    public func ollamaBlobURL(for blobFileName: String) -> URL {
        ollamaBlobsRootURL.appendingPathComponent(blobFileName)
    }

    public func stagingDirectoryURL(for jobId: String) -> URL {
        stagingRootURL.appendingPathComponent(jobId, isDirectory: true)
    }

    public func writeManifestAtomically(_ manifest: ArchiveManifest) throws {
        let archiveDir = archiveDirectoryURL(for: manifest)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        // Write self-contained manifest inside archive directory AND lightweight index copy
        try writeJSONAtomically(manifest, to: archiveDir.appendingPathComponent("archive-manifest.json"))
        try writeJSONAtomically(manifest, to: indexFileURL(for: manifest.archiveId))
    }

    public func writeJSONAtomically<T: Encodable>(_ value: T, to destination: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)

        let tmp = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: destination)
        }
    }

    /// Computes Ollama blob refcounts across all manifests in the vault (so deleting one archived tag won't remove shared blobs).
    public func ollamaArchiveBlobRefCounts() throws -> [String: Int] {
        let manifests = try loadAllManifests()
        var counts: [String: Int] = [:]
        for m in manifests where m.providerId == .ollama {
            for digest in Set(m.ollamaBlobDigests) {
                counts[digest, default: 0] += 1
            }
        }
        return counts
    }

    /// Lists unfinished `.staging/<jobId>` directories left over from interrupted transfers.
    public func listStaleStagingEntries() -> [StaleStagingEntry] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: stagingRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [StaleStagingEntry] = []
        for url in entries where PathHelpers.isDirectory(at: url) {
            let walk = try? PathHelpers.walkDirectory(rootURL: url)
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            results.append(StaleStagingEntry(
                jobId: url.lastPathComponent,
                url: url,
                sizeBytes: walk?.totalBytes ?? 0,
                modifiedAt: mod
            ))
        }
        return results
    }

    public func removeStagingEntry(jobId: String) throws {
        let url = stagingDirectoryURL(for: jobId)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
