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

    /// All manifests in the index. Throws if any of them couldn't be read, for callers that must not overlook an archive.
    /// The index itself may be missing archives, or parts of them: see `VaultStore.everyArchive`.
    func everyManifest() throws -> [ArchiveManifest] {
        if let bad = corruptFiles.first {
            throw VaultStoreError.invalidManifest("\(bad.fileName): \(bad.errorDescription)")
        }
        return manifests
    }
}

/// An archive in the vault with everything its manifests say. The app writes the same manifest to `index/` and to the
/// archive's folder, but one of them may have been edited or damaged since.
struct VaultArchive: Sendable {
    /// The manifest from `index/`, or from the archive's folder if `index/` doesn't list the archive.
    let manifest: ArchiveManifest
    /// Manifests in the folder of a listed archive that aren't the same as `manifest`. Any of them may be the right one.
    let differentManifests: [ArchiveManifest]
    /// Where the archive is now, relative to the vault, if `index/` doesn't list it.
    let unlistedFolder: String?

    var allManifests: [ArchiveManifest] { [manifest] + differentManifests }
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
    private static let archiveManifestFileName = "archive-manifest.json"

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

        var manifests: [ArchiveManifest] = []
        var corrupt: [CorruptManifestEntry] = []
        for url in entries where url.pathExtension == "json" {
            do {
                manifests.append(try readManifest(at: url))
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

    /// Loads every manifest of every archive in the vault, whether or not `index/` lists it. An archive with two different
    /// manifests is included with both. Throws if any of them can't be read, for callers that must not overlook an archive.
    func loadEveryManifest() throws -> [ArchiveManifest] {
        try everyArchive(index: loadManifestIndex()).flatMap(\.allManifests)
    }

    /// The archives in `index`, then those that have a folder in the vault but aren't in `index`. That happens when
    /// `index/` is lost: `ensureInitialized` creates it again, and it then lists only newer archives. It also happens when
    /// a folder is replaced, such as from a backup: `index` can then list the archive that was there before.
    /// Only a folder's own manifest tells which archive it holds, and it may list files that the one in `index` leaves out,
    /// so this reads the manifest of every archive folder. Throws if any manifest, in `index` or in a folder, can't be read.
    func everyArchive(index: VaultIndexLoadResult) throws -> [VaultArchive] {
        let listed = try index.everyManifest()
        let inFolders = try subfolders(of: archivesRootURL.lastPathComponent).flatMap(subfolders).map { folder in
            (folder: folder, manifest: try readArchiveManifest(inFolder: folder))
        }
        let foldersByPath = Dictionary(grouping: inFolders) { $0.folder }
        let listedIds = Dictionary(grouping: listed, by: \.archiveFolderRelativePath).mapValues { Set($0.map(\.archiveId)) }

        return listed.map { manifest in
            let own = (foldersByPath[manifest.archiveFolderRelativePath] ?? []).map { $0.manifest }
            return VaultArchive(
                manifest: manifest,
                differentManifests: own.filter { $0.archiveId == manifest.archiveId && $0 != manifest },
                unlistedFolder: nil
            )
        } + inFolders.filter { listedIds[$0.folder]?.contains($0.manifest.archiveId) != true }.map {
            VaultArchive(manifest: $0.manifest, differentManifests: [], unlistedFolder: $0.folder)
        }
    }

    /// Whether the folder that `manifest` names is there. Throws if that can't be established, such as because a folder
    /// above it can't be accessed. `fileExists` would say no then, as for a folder that is gone.
    func hasFolder(of manifest: ArchiveManifest) throws -> Bool {
        do {
            _ = try fileStatus(archiveDirectoryURL(for: manifest).path, followLinks: true)
            return true
        } catch POSIXError.ENOENT {
            return false
        }
    }

    /// Whether the folder that `manifest` names now holds a different archive. False if the folder's own manifest is
    /// missing or too damaged to tell its archive ID, so that such an archive can still be deleted. Throws if the manifest
    /// can't be opened, such as because of its permissions, because it may be intact and belong to a different archive.
    func folderHoldsAnotherArchive(than manifest: ArchiveManifest) throws -> Bool {
        // Only the ID, because a newer version of the app may have written other fields in a way this one can't read.
        struct Identity: Decodable { let archiveId: String }
        let url = archiveDirectoryURL(for: manifest).appendingPathComponent(Self.archiveManifestFileName)
        do {
            return try JSONDecoder().decode(Identity.self, from: Data(contentsOf: url)).archiveId != manifest.archiveId
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch is DecodingError {
            return false
        }
    }

    /// Reads the manifest that an archive folder holds. `folder` is relative to the vault.
    private func readArchiveManifest(inFolder folder: String) throws -> ArchiveManifest {
        let path = "\(folder)/\(Self.archiveManifestFileName)"
        do {
            return try readManifest(at: rootURL.appendingPathComponent(path))
        } catch {
            throw VaultStoreError.invalidManifest("\(path): \(error.localizedDescription)")
        }
    }

    /// The entries of a folder in the vault that aren't plain files, as paths relative to the vault. Includes folders that
    /// are only marked as hidden, because they can be archives. Leaves out names that start with a dot: archive folders
    /// never get one, but a NAS may keep system folders there.
    private func subfolders(of folder: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: rootURL.appendingPathComponent(folder, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey]
        ).filter {
            try $0.lastPathComponent.unicodeScalars.first != "."
                && $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile != true
        }.map { "\(folder)/\($0.lastPathComponent)" }
    }

    private func readManifest(at url: URL) throws -> ArchiveManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ArchiveManifest.self, from: Data(contentsOf: url))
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
        try writeJSONAtomically(manifest, to: archiveDir.appendingPathComponent(Self.archiveManifestFileName))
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

    /// Computes Ollama blob refcounts across all archives in the vault, whether or not `index/` lists them (so deleting one
    /// archived tag won't remove shared blobs). Throws if any archive can't be read, because it might need any blob.
    public func ollamaArchiveBlobRefCounts() throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for archive in try everyArchive(index: loadManifestIndex()) {
            let manifests = archive.allManifests.filter { $0.providerId == .ollama }
            for digest in Set(manifests.flatMap(\.ollamaBlobDigests)) {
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
