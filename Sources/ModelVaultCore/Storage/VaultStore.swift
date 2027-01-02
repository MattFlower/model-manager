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
    public enum Kind: Sendable, Hashable {
        case unfinishedTransfer
        /// What a deletion left of an archive that isn't needed any more.
        case restOfDeletedArchive
        /// What an interrupted deletion moved, if it may hold an archive that is still needed. `removeStagingEntry` refuses to
        /// delete it. `archiveFolder` is where the archive belongs, relative to the vault, or nil if its manifest doesn't tell.
        /// `problem` is the message about why the app can't tell whether an archive that is needed is there, or nil if it can.
        case archiveToKeep(archiveFolder: String?, problem: String?)
    }

    public var id: String { folder }
    /// For a folder that a deletion moved, the name it was given.
    public let jobId: String
    /// Where it is, relative to the vault.
    public var folder: String { folders[0] }
    /// `folder`, and for a transfer also its folders on other disks: see `VaultStore.stagingDirectoryURL(for:into:)`.
    public let folders: [String]
    /// The folder that each of `folders` was in, for `VaultStore.wasDeletedElsewhere`. Nil if that couldn't be read.
    let parents: [FileIdentity?]
    public let url: URL
    public let sizeBytes: Int64
    public let modifiedAt: Date?
    public let kind: Kind

    public var canBeDiscarded: Bool {
        if case .archiveToKeep = kind { false } else { true }
    }

    /// What Transfers shows above `note`.
    public var heading: String {
        switch kind {
        case .unfinishedTransfer: "Job \(shortId)"
        case .restOfDeletedArchive: "Rest of deleted archive \(shortId)"
        case .archiveToKeep(_, problem: nil): "Archive to move back"
        case .archiveToKeep: "Archive that may still be needed"
        }
    }

    /// Why this can't be discarded and what to do instead, or nil if it can. Names and paths in it are escaped.
    public var note: String? {
        guard case .archiveToKeep(let archiveFolder, let problem) = kind else { return nil }
        let note = "\(MessageText.singleLine(folder)) may hold an archive that is still needed. "
            + VaultStoreError.howToMoveBack(to: archiveFolder)
        return problem.map { "\(note) The app can't tell whether it's needed: \($0)" } ?? note
    }

    private var shortId: String { "\(MessageText.singleLine(jobId, maxScalars: 8))…" }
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
    /// Leaves out those that only spell the path of the same folder differently.
    let differentManifests: [ArchiveManifest]
    /// Where the archive is now, relative to the vault, if `index/` doesn't list it.
    let unlistedFolder: String?

    var allManifests: [ArchiveManifest] { [manifest] + differentManifests }
}

public enum VaultStoreError: Error, LocalizedError {
    case vaultNotMounted(String)
    case vaultNotWritable(String)
    case vaultReplaced(String)
    case invalidManifest(String)
    case stagingFolderHoldsArchive(folder: String, archiveFolder: String?)
    case stagingFolderNotFound(String)

    /// Escapes names and paths, as `TransferError` does. To put this in another message, use `MessageText.message(of:)`.
    public var errorDescription: String? {
        switch self {
        case .vaultNotMounted(let path): return "Network share vault is not mounted or accessible: \(MessageText.singleLine(path))"
        case .vaultNotWritable(let path): return "Network share vault is not writable: \(MessageText.singleLine(path))"
        case .vaultReplaced(let path): return "Another network share was mounted at \(MessageText.singleLine(path)) while it was being read. Scan again to list its archives."
        case .invalidManifest(let msg): return "Invalid archive manifest: \(MessageText.singleLine(msg))"
        case .stagingFolderHoldsArchive(let folder, let archiveFolder):
            return "\(MessageText.singleLine(folder)) was NOT deleted, because it may hold an archive that is still needed. \(Self.howToMoveBack(to: archiveFolder))"
        case .stagingFolderNotFound(let folder):
            return "\(MessageText.singleLine(folder)) was NOT deleted, because it can't be found. The disk that it's on may be disconnected. Try again once it's connected."
        }
    }

    /// What to do with an archive that an interrupted deletion moved. `archiveFolder` is where it belongs, if that is known.
    fileprivate static func howToMoveBack(to archiveFolder: String?) -> String {
        let destination = archiveFolder.map(MessageText.singleLine) ?? "its folder in archives"
        return "It was moved there while an archive was being deleted. To use it again, move it to \(destination) on the share."
    }
}

/// Which archive a folder holds, compared to the one that is expected there.
enum ArchiveFolderContents {
    case expectedArchive
    case anotherArchive
    /// The folder's manifest is missing or too damaged to tell its archive ID.
    case unknown
}

/// A folder in `.staging/`, or one that `moveToStaging` hid in a provider's folder instead, or the folder of a transfer that is
/// elsewhere: see `VaultStore.stagingDirectoryURL(for:into:)`.
private struct StagingFolder {
    /// Relative to the vault.
    let path: String
    /// The job ID of a transfer, or the name that a deletion gave the folder, without the dot that hides it in a provider's
    /// folder.
    let name: String
    /// The folder that it was listed in. Nil if it wasn't listed, or that couldn't be read.
    var parent: FileIdentity?
}

/// Manages the self-describing archive repository layout on the mounted network share.
public struct VaultStore: Sendable {
    private static let archiveManifestFileName = "archive-manifest.json"
    /// Comes before the archive ID in the name that `moveToStaging` gives a folder.
    private static let deletionMarker = "-deleting-"
    /// Ends the name that `markAsDeleted` gives a folder.
    private static let deletedSuffix = "-deleted"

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

    /// Whether this folder was set up as a vault before. Unlike `isInitialized`, false if its `vault.json` belongs to something
    /// else, because setting up a vault here would replace that file. If the metadata is damaged or can't be read, the folders
    /// that every vault has tell.
    public var isExistingVault: Bool {
        guard isInitialized else { return false }
        if (try? readMetadata()) != nil { return true }
        return [indexRootURL, archivesRootURL].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Where the volume is mounted that the vault is on, or will be on once its folder is created. Nil if that isn't there.
    public var mountPoint: String? {
        var volume = statfs()
        guard statfs(rootURL.path, &volume) == 0 || statfs(rootURL.deletingLastPathComponent().path, &volume) == 0 else { return nil }
        return withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Whether the vault is here, judging by its metadata, index and archives. Its folder alone doesn't count, because an empty
    /// one can stay behind where a share was mounted.
    var isPresent: Bool {
        isInitialized || [indexRootURL, archivesRootURL].contains { FileManager.default.fileExists(atPath: $0.path) }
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

    /// Whether the vault that is here now isn't the one with the ID `vaultId`, such as because another share is mounted at the
    /// same path. False if that can't be told, such as while the share is offline. Reads a file on the share.
    public func isAnotherVault(than vaultId: String) -> Bool {
        do {
            return try readMetadata().vaultId != vaultId
        } catch CocoaError.fileReadNoSuchFile {
            // Without its folder, the vault is most likely offline.
            return FileManager.default.fileExists(atPath: rootURL.path)
        } catch {
            return false
        }
    }

    /// Whether `other` has the same path, so that both have the same list in `CatalogDatabase`. Doesn't compare with `==`,
    /// because that ignores how a path spells its accents, and the share may not. A URL spells most of them in one way, but not
    /// all.
    public func hasSamePath(as other: VaultStore) -> Bool {
        rootURL.path.utf8.elementsEqual(other.rootURL.path.utf8)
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

    /// `loadManifestIndex` with the ID of the vault that the index is from, or nil if its metadata can't be read. Throws if
    /// other shares keep being mounted here meanwhile.
    public func loadManifestIndexWithVaultId() throws -> (index: VaultIndexLoadResult, vaultId: String?) {
        try loadManifestIndexWithVaultId(afterReadingIndex: {})
    }

    /// `afterReadingIndex` lets tests change the vault in the middle of this.
    func loadManifestIndexWithVaultId(afterReadingIndex: () throws -> Void) throws -> (index: VaultIndexLoadResult, vaultId: String?) {
        func currentId() -> String? { try? readMetadata().vaultId }
        var vaultId = currentId()
        for _ in 0..<2 {
            let index = try loadManifestIndex()
            try afterReadingIndex()
            let idAfterwards = currentId()
            if idAfterwards == vaultId { return (index, vaultId) }
            guard vaultId != nil, idAfterwards != nil else { return (index, nil) }
            vaultId = idAfterwards // Another share was mounted here meanwhile, and the index may be from either.
        }
        throw VaultStoreError.vaultReplaced(rootURL.path)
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
    ///
    /// A deletion can move an archive that must be kept into `.staging/`, or hide it in its provider's folder, for a moment,
    /// or leave it there if it's interrupted: see `moveToStaging`. `afterFirstPass` lets tests move one in the middle of this.
    func everyArchive(index: VaultIndexLoadResult, afterFirstPass: () throws -> Void = {}) throws -> [VaultArchive] {
        let entries = try index.everyManifest()
        // Reading the archive folders both before and after those that deletions moved finds one that is moved meanwhile.
        let firstPass = try readArchiveFolders()
        try afterFirstPass()
        let staged = try stagingFoldersToKeep().map { (folder: $0, manifest: try readArchiveManifest(inFolder: $0)) }
        let secondPass = try readArchiveFolders().filter { again in !firstPass.contains { $0 == again } }

        // The first spelling of each place stands for the others, so that places can be compared with `==`.
        var spellings: [String: [String]] = [:]
        func firstSpelling(of place: String) -> String {
            let key = Self.ignoringCase(place)
            if let first = spellings[key]?.first(where: { isSamePlace($0, place) }) { return first }
            spellings[key, default: []].append(place)
            return place
        }

        // `place` is the folder that `index` would list for the archive.
        let inFolders = (firstPass + secondPass).map {
            (place: firstSpelling(of: resolvedPath($0.folder)), folder: $0.folder, manifest: $0.manifest)
        } + staged.map {
            (place: firstSpelling(of: place(of: $0.manifest.archiveFolderRelativePath)), folder: $0.folder, manifest: $0.manifest)
        }
        let listed = entries.map { (place: firstSpelling(of: place(of: $0.archiveFolderRelativePath)), manifest: $0) }
        let foldersByPlace = Dictionary(grouping: inFolders) { $0.place }
        let listedIds = Dictionary(grouping: listed) { $0.place }.mapValues { Set($0.map(\.manifest.archiveId)) }

        return listed.map { place, manifest in
            let own = (foldersByPlace[place] ?? []).map { $0.manifest }
            return VaultArchive(
                manifest: manifest,
                differentManifests: own.filter { $0.archiveId == manifest.archiveId && !isCopy($0, of: manifest) },
                unlistedFolder: nil
            )
        } + inFolders.filter { listedIds[$0.place]?.contains($0.manifest.archiveId) != true }.map {
            VaultArchive(manifest: $0.manifest, differentManifests: [], unlistedFolder: $0.folder)
        }
    }

    /// The path to compare for `folder`, which a manifest gives as its archive's folder: `resolvedPath`, if `folder` leads
    /// there. With `..` it may not, because the file system can't go through a folder that doesn't exist, and goes to the
    /// parent of the folder that a link leads to. Replacing or deleting the archive then leaves the folder at `resolvedPath`
    /// where it is, so that isn't the one `folder` names, and this returns `folder` itself, which no other path matches.
    private func place(of folder: String) -> String {
        let parts = PathHelpers.components(folder)
        guard let last = parts.lastIndex(of: "..") else { return resolvedPath(folder) }
        // The rest leads to the same place from there. A deletion may have moved the archive's own folder.
        let start = parts[...last].joined(separator: "/")
        func identity(_ path: String) -> FileIdentity? { (try? fileStatus(path, followLinks: true)).map(FileIdentity.init) }
        guard let reached = identity(rootURL.appendingPathComponent(start, isDirectory: true).path),
              reached == identity(resolvedPath(start)) else { return folder }
        return resolvedPath(folder)
    }

    /// The full path of `folder`, which is relative to the vault, without `.`, `..` and repeated slashes. A manifest that
    /// was edited by hand or by another tool can spell the path of its folder with those. Only for comparing paths: `..`
    /// is resolved by name, so this may be a different folder. See `place`.
    private func resolvedPath(_ folder: String) -> String {
        "/" + PathHelpers.componentsResolvedByName("\(rootURL.path)/\(folder)").joined(separator: "/")
    }

    /// Whether `manifest`, from `index/`, is for `archive`, as `everyArchive` tells. Another folder can hold an archive with
    /// the same ID, such as a copy.
    func isEntry(_ manifest: ArchiveManifest, for archive: VaultArchive) -> Bool {
        guard manifest.archiveId == archive.manifest.archiveId else { return false }
        let entryPlace = place(of: manifest.archiveFolderRelativePath)
        if let folder = archive.unlistedFolder, !wasMovedByDeletion(folder) {
            return isSamePlace(entryPlace, resolvedPath(folder))
        }
        return isSamePlace(entryPlace, place(of: archive.manifest.archiveFolderRelativePath))
    }

    /// Whether `other` says the same as `manifest`, except that it may spell the path of the same folder differently.
    func isCopy(_ other: ArchiveManifest, of manifest: ArchiveManifest) -> Bool {
        let folder = manifest.archiveFolderRelativePath
        let expectedPlace = place(of: folder), otherPlace = place(of: other.archiveFolderRelativePath)
        // `isSamePlace` ignores how a path spells its accents too, but the share may not.
        guard isSamePlace(otherPlace, expectedPlace),
              otherPlace.utf8.elementsEqual(expectedPlace.utf8) || leadToSameFolder(otherPlace, expectedPlace) != false
        else { return false }
        let respelled = other.withArchiveFolder(folder)
        guard respelled == manifest else { return false }
        // `==` ignores how a path spells its accents, and links to both spellings can lead to different files.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(respelled), let expected = try? encoder.encode(manifest) else { return false }
        return data == expected
    }

    /// Whether two results of `place` or `resolvedPath` are the same folder: the same path, or one that differs only in case
    /// and leads to the same folder, as on a share that ignores case.
    private func isSamePlace(_ place: String, _ other: String) -> Bool {
        if place == other { return true }
        // `place` leaves `..` in a path if it couldn't tell where that leads.
        guard Self.ignoringCase(place) == Self.ignoringCase(other), !PathHelpers.components(place).contains("..") else { return false }
        // A deletion may have moved the folder.
        return leadToSameFolder(place, other) ?? ignoresCase
    }

    /// Whether two paths are the same folder on disk. Nil if both lead nowhere. If only one does, they aren't the same.
    private func leadToSameFolder(_ place: String, _ other: String) -> Bool? {
        // A link in place of the archive's own folder isn't that folder: deleting the archive there only removes the link.
        let folder = try? fileStatus(place, followLinks: false), otherFolder = try? fileStatus(other, followLinks: false)
        guard folder != nil || otherFolder != nil else { return nil }
        return folder.map(FileIdentity.init) == otherFolder.map(FileIdentity.init)
    }

    /// For comparing names and paths that a volume which ignores case may treat as the same.
    static func ignoringCase(_ name: String) -> String { name.folding(options: .caseInsensitive, locale: nil) }

    /// Whether names that differ only in case are the same on the vault's share. False if there is no `index/` to tell by.
    private var ignoresCase: Bool {
        let inCapitals = rootURL.appendingPathComponent(indexRootURL.lastPathComponent.uppercased())
        guard let index = try? fileStatus(indexRootURL.path, followLinks: false),
              let other = try? fileStatus(inCapitals.path, followLinks: false) else { return false }
        return FileIdentity(index) == FileIdentity(other)
    }

    /// Every archive in a vault that has no index, and maybe no `archives/` either. Throws if any manifest can't be read.
    func everyArchiveWithoutIndex() throws -> [VaultArchive] {
        guard try exists(archivesRootURL) else {
            return try stagingFoldersToKeep().map {
                VaultArchive(manifest: try readArchiveManifest(inFolder: $0), differentManifests: [], unlistedFolder: $0)
            }
        }
        return try everyArchive(index: VaultIndexLoadResult(manifests: [], corruptFiles: []))
    }

    /// Every folder in `archives/`, relative to the vault, with its manifest.
    private func readArchiveFolders() throws -> [(folder: String, manifest: ArchiveManifest)] {
        try subfolders(of: archivesRootURL.lastPathComponent).flatMap(subfolders).map {
            (folder: $0, manifest: try readArchiveManifest(inFolder: $0))
        }
    }

    /// Whether the folder that `manifest` names is there. Throws if that can't be established, such as because a folder
    /// above it can't be accessed. `fileExists` would say no then, as for a folder that is gone. Also says no if a folder
    /// above it is a broken link: see `brokenLink(aboveFolderOf:)`.
    func hasFolder(of manifest: ArchiveManifest) throws -> Bool {
        try exists(archiveDirectoryURL(for: manifest))
    }

    /// The first folder above the one that `manifest` names that is a broken link, such as `archives/ollama` if it leads to a
    /// disk that isn't connected, relative to the vault, and the path that is written in the link. The archive's folder may
    /// then still be there, although it isn't found. Returns nil if there is no such link.
    func brokenLink(aboveFolderOf manifest: ArchiveManifest) throws -> (folder: String, target: String)? {
        try brokenLink(among: PathHelpers.components(manifest.archiveFolderRelativePath).dropLast())
    }

    /// Like `brokenLink(aboveFolderOf:)`, for `folder`, which is in the vault, and the folders above it.
    func brokenLink(onWayTo folder: URL) throws -> (folder: String, target: String)? {
        try brokenLink(among: PathHelpers.components(pathInVault(folder))[...])
    }

    private func brokenLink(among parts: ArraySlice<Substring>) throws -> (folder: String, target: String)? {
        for end in parts.indices {
            let folder = parts[...end].joined(separator: "/")
            let url = rootURL.appendingPathComponent(folder, isDirectory: true)
            if let target = linkTarget(url), try !exists(url) { return (folder, target) }
        }
        return nil
    }

    /// The path of `url`, which is in the vault, relative to the vault.
    func pathInVault(_ url: URL) -> String {
        PathHelpers.components(url.path).dropFirst(PathHelpers.components(rootURL.path).count).joined(separator: "/")
    }

    /// The link where `manifest` says its folder is. If the link is broken, no manifest tells which archive it's for, so this
    /// returns nil unless its name ends with the archive's ID, as `TransferEngine.archive` names every archive folder.
    func link(inPlaceOfFolderOf manifest: ArchiveManifest) -> URL? {
        let url = archiveDirectoryURL(for: manifest)
        // The share may ignore case.
        let hasOwnName = url.lastPathComponent.lowercased().hasSuffix("--\(manifest.archiveId.prefix(8))".lowercased())
        return hasOwnName && linkTarget(url) != nil ? url : nil
    }

    /// The path that a link leads to, as it is written in the link. Returns nil if `url` isn't a link.
    func linkTarget(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// A unique name in the same folder for a link that is being deleted. A relative link still leads to the same place from
    /// there. The name starts with a dot, so `subfolders` leaves it out, even if deleting the link is interrupted.
    func hiddenURL(forDeleting link: URL) -> URL {
        link.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)-deleted-link")
    }

    func exists(_ url: URL, followLinks: Bool = true) throws -> Bool {
        do {
            _ = try fileStatus(url.path, followLinks: followLinks)
            return true
        } catch POSIXError.ENOENT {
            return false
        }
    }

    /// Reads the manifest in `folder` to tell whether it holds the archive with the ID `archiveId`. Throws if the manifest
    /// can't be opened, such as because of its permissions, because it may be intact and belong to a different archive.
    func contents(of folder: URL, expecting archiveId: String) throws -> ArchiveFolderContents {
        do {
            let manifest = try Data(contentsOf: folder.appendingPathComponent(Self.archiveManifestFileName))
            return try Self.archiveId(inManifest: manifest) == archiveId ? .expectedArchive : .anotherArchive
        } catch CocoaError.fileReadNoSuchFile, is DecodingError {
            return .unknown
        }
    }

    private static func archiveId(inManifest manifest: Data) throws -> String {
        // Only the ID, because a newer version of the app may have written other fields in a way this one can't read.
        struct Identity: Decodable { let archiveId: String }
        return try JSONDecoder().decode(Identity.self, from: manifest).archiveId
    }

    /// Where the archive with this manifest belongs, relative to the vault. Nil if the manifest doesn't tell, or names a place
    /// that isn't in `archives/`, because the app wouldn't find the archive there. A path with `..` may not be, because of links,
    /// and the app never writes one.
    private func archiveFolder(inManifest manifest: Data) -> String? {
        // Only this field, for the same reason as in `archiveId(inManifest:)`.
        struct Location: Decodable { let archiveFolderRelativePath: String }
        guard let folder = (try? JSONDecoder().decode(Location.self, from: manifest))?.archiveFolderRelativePath else { return nil }
        let parts = PathHelpers.components(folder).filter { $0 != "." }, archives = archivesRootURL.lastPathComponent
        guard parts.count > 1, !parts.contains("..") else { return nil }
        let isInArchives = parts[0] == archives || ignoresCase && Self.ignoringCase(String(parts[0])) == archives
        return isInArchives ? folder : nil
    }

    /// Moves the folder of an archive that is being deleted to a unique name in `.staging/`, where no other computer
    /// replaces it, and returns its new location. It may turn out to hold a different archive, so until `markAsDeleted`,
    /// its name says that it must be checked before it's deleted, and which archive the deletion was for.
    ///
    /// If the folder is on another disk than `.staging/`, such as because its provider's folder is a link to that disk, it gets
    /// the same name where it is instead, with a dot before it so that `subfolders` leaves it out.
    func moveToStaging(_ folder: URL, deleting archiveId: String) throws -> URL {
        try FileManager.default.createDirectory(at: stagingRootURL, withIntermediateDirectories: true)
        let name = "\(UUID().uuidString)\(Self.deletionMarker)\(archiveId)"
        let staged = stagingDirectoryURL(for: name)
        do {
            try rename(folder, to: staged)
            return staged
        } catch let error as POSIXError where error.code == .EXDEV {
            // Anywhere else, `hiddenStagingFolders` wouldn't find it after an interruption.
            guard let parent = try providerFolder(holding: folder) else { throw error }
            let hidden = rootURL.appendingPathComponent("\(parent)/.\(name)", isDirectory: true)
            try rename(folder, to: hidden)
            return hidden
        }
    }

    /// The folder in `archives/` that `folder` is directly in, relative to the vault, however the path of `folder` is spelled.
    private func providerFolder(holding folder: URL) throws -> String? {
        let parent = FileIdentity(try fileStatus(folder.deletingLastPathComponent().path, followLinks: true))
        return try subfolders(of: archivesRootURL.lastPathComponent).first {
            (try? fileStatus(rootURL.appendingPathComponent($0).path, followLinks: true)).map(FileIdentity.init) == parent
        }
    }

    /// Gives a folder from `moveToStaging` a name that says it isn't needed any more, and returns its new location. If
    /// deleting it is interrupted, `removeStagingEntry` can delete the rest, even once its manifest is gone.
    func markAsDeleted(_ staged: URL) throws -> URL {
        let dot = Self.isHidden(staged.lastPathComponent) ? "." : ""
        let marked = staged.deletingLastPathComponent()
            .appendingPathComponent("\(dot)\(UUID().uuidString)\(Self.deletedSuffix)", isDirectory: true)
        try rename(staged, to: marked)
        return marked
    }

    /// Whether `name` starts with a dot. `hasPrefix` would miss the dot if a combining accent comes after it.
    private static func isHidden(_ name: String) -> Bool { name.unicodeScalars.first == "." }

    /// Whether a folder that `everyArchive` found, relative to the vault, is where `moveToStaging` put it.
    private func wasMovedByDeletion(_ folder: String) -> Bool {
        folder.hasPrefix(stagingRootURL.lastPathComponent + "/") || Self.isHidden((folder as NSString).lastPathComponent)
    }

    /// Whether `markAsDeleted` gave a folder its name. The share may ignore case, so this does too.
    private static func isMarkedAsDeleted(_ stagingFolderName: String) -> Bool {
        guard let suffix = stagingFolderName.range(of: deletedSuffix, options: [.caseInsensitive, .anchored, .backwards]) else {
            return false
        }
        return UUID(uuidString: String(stagingFolderName[..<suffix.lowerBound])) != nil
    }

    /// Whether a transfer with this job ID would keep its files where `retryUnfinishedDeletions` deletes them. `.staging/`
    /// must exist.
    func isReservedForDeletions(jobId: String) -> Bool {
        // Only the folder directly in `.staging/` counts. A job ID with several parts can lead there by `..` or a link.
        var folder = PathHelpers.canonicalFolder(stagingRootURL)
        let root = PathHelpers.componentsResolvedByName(folder.path)
        let vaultRoot = PathHelpers.componentsResolvedByName(PathHelpers.canonicalFolder(rootURL).path)
        for part in PathHelpers.components(jobId) {
            let next = folder.appendingPathComponent(String(part), isDirectory: true)
            folder = PathHelpers.canonicalFolder(next)
            for path in [next.path, folder.path] { // A link's own name counts too.
                let parts = PathHelpers.componentsResolvedByName(path)
                if parts.count > root.count, parts.starts(with: root), Self.isNameFromDeletion(String(parts[root.count])) { return true }
                // Deletions also use these names in a provider's folder, but hidden. That folder may not exist yet, or not be
                // readable, so this counts them anywhere, except above `.staging/` or the vault.
                let above = [root, vaultRoot].first { parts.starts(with: $0) } ?? []
                if parts.dropFirst(above.count).contains(where: { Self.nameFromDeletion(ofHiddenFolder: String($0)) != nil }) { return true }
            }
        }
        return false
    }

    /// Whether `moveToStaging` or `markAsDeleted` gave a folder its name.
    private static func isNameFromDeletion(_ stagingFolderName: String) -> Bool {
        isMarkedAsDeleted(stagingFolderName) || deletedArchiveId(inStagingFolderName: stagingFolderName) != nil
    }

    /// The name that a deletion gave a folder outside `.staging/`, without the dot that hides it. Nil if it's another hidden
    /// folder, such as a system folder of a NAS.
    private static func nameFromDeletion(ofHiddenFolder name: String) -> String? {
        guard isHidden(name) else { return nil }
        let rest = String(name.unicodeScalars.dropFirst())
        return isNameFromDeletion(rest) ? rest : nil
    }

    /// Where the folder of a transfer is, or one that a deletion moved into `.staging/`.
    private func stagingFolder(named name: String) -> StagingFolder {
        StagingFolder(path: "\(stagingRootURL.lastPathComponent)/\(name)", name: name)
    }

    /// The folders that `moveToStaging` hid in a provider's folder, which is relative to the vault.
    private func hiddenStagingFolders(in providerFolder: String) throws -> [StagingFolder] {
        let parent = identity(ofFolder: providerFolder)
        return try folderNames(in: providerFolder, where: { Self.nameFromDeletion(ofHiddenFolder: $0) != nil }).compactMap { name in
            Self.nameFromDeletion(ofHiddenFolder: name).map { StagingFolder(path: "\(providerFolder)/\(name)", name: $0, parent: parent) }
        }
    }

    /// For `StagingFolder.parent`. Read this before listing the folder, so that it's the right one even if its disk is
    /// disconnected in between. `folder` is relative to the vault.
    private func identity(ofFolder folder: String) -> FileIdentity? {
        (try? fileStatus(rootURL.appendingPathComponent(folder).path, followLinks: true)).map(FileIdentity.init)
    }

    /// The folders that `moveToStaging` hid in any provider's folder. Leaves out those that can't be read now, such as because
    /// they are on a disk that isn't connected.
    private func reachableHiddenStagingFolders() -> [StagingFolder] {
        ((try? subfolders(of: archivesRootURL.lastPathComponent)) ?? []).flatMap { (try? hiddenStagingFolders(in: $0)) ?? [] }
    }

    private func url(of folder: StagingFolder) -> URL { rootURL.appendingPathComponent(folder.path, isDirectory: true) }

    /// Keeps the same folders as `mustKeep`, and those for which that throws.
    private func kind(of folder: StagingFolder) -> StaleStagingEntry.Kind {
        if Self.isMarkedAsDeleted(folder.name) { return .restOfDeletedArchive }
        guard let deletedId = Self.deletedArchiveId(inStagingFolderName: folder.name) else { return .unfinishedTransfer }
        let url = manifestURL(in: folder)
        var manifest: Data?, problem: (any Error)?
        do {
            let data = try Data(contentsOf: url) // Only once, so that everything here is about the same archive.
            manifest = data
            guard try Self.archiveId(inManifest: data) != deletedId || isListed(deletedId) else { return .restOfDeletedArchive }
        } catch let error as DecodingError { // Doesn't say which file it's about.
            problem = VaultStoreError.invalidManifest("\(pathInVault(url)): \(error.localizedDescription)")
        } catch {
            problem = error
        }
        return .archiveToKeep(
            archiveFolder: manifest.flatMap(archiveFolder(inManifest:)), problem: problem.map(MessageText.message(of:))
        )
    }

    private func manifestURL(in folder: StagingFolder) -> URL { url(of: folder).appendingPathComponent(Self.archiveManifestFileName) }

    /// Tries again to delete what deletions left before, on this or another computer. What still can't be deleted stays where
    /// it is, and `listStaleStagingEntries` lists it.
    func retryUnfinishedDeletions() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRootURL.path)) ?? []
        for staged in names.map(stagingFolder) + reachableHiddenStagingFolders() where kind(of: staged) == .restOfDeletedArchive {
            var folder = url(of: staged)
            if !Self.isMarkedAsDeleted(staged.name) {
                guard let marked = try? markAsDeleted(folder) else { continue }
                folder = marked
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The folder that a folder from `moveToStaging` is in, for `wasDeletedElsewhere`. Nil if `staged` isn't found.
    func parentIdentity(of staged: URL) -> FileIdentity? {
        let parent = try? fileStatus(staged.deletingLastPathComponent().path, followLinks: true)
        // After reading the parent, so that it's the right one even if the disk is disconnected in between.
        return (try? exists(staged, followLinks: false)) == true ? parent.map(FileIdentity.init) : nil
    }

    /// Whether a folder of a transfer or from `moveToStaging` is gone because another computer deleted it, such as in
    /// `retryUnfinishedDeletions`. `parent` is the folder that it was in when it was still there. While its disk is
    /// disconnected, that folder is gone too, or an empty one is there instead, where the disk was mounted. It may still be on
    /// the disk then.
    func wasDeletedElsewhere(_ staged: URL, from parent: FileIdentity?) -> Bool {
        guard let parent, (try? exists(staged, followLinks: false)) == false else { return false }
        return (try? fileStatus(staged.deletingLastPathComponent().path, followLinks: true)).map(FileIdentity.init) == parent
    }

    /// Not `moveItem`: between volumes it copies the folder and then deletes it by its path, whatever it holds by then.
    /// Unless `replacing`, throws if there is anything at `destination`.
    func rename(_ url: URL, to destination: URL, replacing: Bool = true) throws {
        if !replacing {
            if renamex_np(url.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            // Not every share can do this. Checking first leaves only a moment in which another computer could save a file there.
            guard [.ENOTSUP, .EINVAL].contains(code) else { throw POSIXError(code) }
            guard try !exists(destination, followLinks: false) else { throw POSIXError(.EEXIST) }
        }
        guard Darwin.rename(url.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Whether a folder may hold an archive that is still needed. That is so for one from `moveToStaging`, unless it holds the
    /// archive that was being deleted and `index/` no longer lists that.
    private func mustKeep(_ folder: StagingFolder) throws -> Bool {
        guard let deletedId = Self.deletedArchiveId(inStagingFolderName: folder.name) else { return false }
        return try contents(of: url(of: folder), expecting: deletedId) != .expectedArchive
            || isListed(deletedId)
    }

    /// Whether `index/` lists the archive with this ID. The name of the file there may not be the ID, such as if a sync tool
    /// or a person renamed or copied it. Throws if any file in `index/` can't be read, because it might list the archive.
    private func isListed(_ archiveId: String) throws -> Bool {
        try exists(indexFileURL(for: archiveId))
            || loadManifestIndex().everyManifest().contains { $0.archiveId == archiveId }
    }

    /// The ID of the archive that was being deleted, if `moveToStaging` gave a folder its name.
    private static func deletedArchiveId(inStagingFolderName name: String) -> String? {
        // The share may ignore case, so a name in another case can lead to the same folder.
        guard let marker = name.range(of: deletionMarker, options: .caseInsensitive),
              UUID(uuidString: String(name[..<marker.lowerBound])) != nil else { return nil }
        return String(name[marker.upperBound...])
    }

    /// The folders, relative to the vault, that deletions moved and that may hold an archive that is still needed.
    private func stagingFoldersToKeep() throws -> [String] {
        let staged = try exists(stagingRootURL) ? folderNames(in: stagingRootURL.lastPathComponent, where: { !Self.isHidden($0) }) : []
        let hidden = try exists(archivesRootURL) ? subfolders(of: archivesRootURL.lastPathComponent).flatMap(hiddenStagingFolders) : []
        return try (staged.map(stagingFolder) + hidden).filter(mustKeep).map(\.path)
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
    /// only get one while they are deleted (see `hiddenStagingFolders`), but a NAS may keep system folders there. Throws if
    /// `folder` is a broken link, because archives may be behind it.
    private func subfolders(of folder: String) throws -> [String] {
        try folderNames(in: folder, where: { !Self.isHidden($0) }).map { "\(folder)/\($0)" }
    }

    /// The names of the entries of a folder in the vault that `isIncluded` accepts and that aren't plain files. If `folder` is a
    /// link, such as after moving a provider's archives, this lists the folder that it leads to. Throws if the link is broken.
    private func folderNames(in folder: String, where isIncluded: (String) -> Bool) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: PathHelpers.listableFolder(rootURL.appendingPathComponent(folder, isDirectory: true)),
            includingPropertiesForKeys: [.isRegularFileKey]
        ).filter {
            try isIncluded($0.lastPathComponent) && $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile != true
        }.map(\.lastPathComponent)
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

    /// The folder with the archives of `provider`.
    func archivesURL(for provider: ProviderID) -> URL {
        archivesRootURL.appendingPathComponent(provider.rawValue, isDirectory: true)
    }

    /// Where a transfer keeps the files that go into `destination`, a folder in the vault, until they are checked. That has to
    /// be on the disk of `destination`: moving them to another disk would copy them again, and nothing would check that copy.
    /// So this is in `.staging/` only if that is on the same disk, and otherwise in a hidden folder in `destination`. It isn't
    /// on the same disk if `destination` is a link to another one, for example. Nothing here needs to exist.
    func stagingDirectoryURL(for jobId: String, into destination: URL) -> URL {
        let other = Self.stagingRootURL(in: destination).appendingPathComponent(jobId, isDirectory: true)
        // If it exists, `createStagingDirectory` may have found out something that the disks don't tell.
        if (try? exists(other)) == true { return other }
        return disk(of: destination)?.id == disk(of: stagingRootURL)?.id ? stagingDirectoryURL(for: jobId) : other
    }

    /// Creates the folder from `stagingDirectoryURL(for:into:)`, and `destination` if it's missing. `.staging/` must exist.
    /// Returns its path without links, so that it stays the same folder if a link in the vault is changed during the transfer.
    /// Otherwise, the files that are moved to the archive in the end could be others than those that were checked.
    func createStagingDirectory(for jobId: String, into destination: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var folder = stagingDirectoryURL(for: jobId, into: destination)
        if folder == stagingDirectoryURL(for: jobId), try !canMove(fromStagingInto: destination) {
            folder = Self.stagingRootURL(in: destination).appendingPathComponent(jobId, isDirectory: true)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return PathHelpers.canonicalFolder(folder)
    }

    /// Whether something in `.staging/` can be moved into `destination` without copying it. Tries it with an empty folder,
    /// because the disks that the Mac sees don't always tell: a NAS can have links of its own to its other disks, and those
    /// look like any other folder from here.
    func canMove(fromStagingInto destination: URL) throws -> Bool {
        let name = ".\(UUID().uuidString)-move-test"
        let folder = stagingRootURL.appendingPathComponent(name, isDirectory: true)
        let moved = destination.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { for url in [folder, moved] { rmdir(url.path) } }
        do {
            try rename(folder, to: moved)
            return true
        } catch POSIXError.EXDEV {
            return false
        }
    }

    /// The disk that `folder`, which is in the vault, is on or would be created on, and the folder that tells: `folder` itself
    /// or the closest one above it that exists. Nil if the vault isn't there.
    func disk(of folder: URL) -> (id: dev_t, folder: URL)? {
        var folder = folder
        for _ in 0...PathHelpers.components(pathInVault(folder)).count {
            if let status = try? fileStatus(folder.path, followLinks: true) { return (status.st_dev, folder) }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    private static func stagingRootURL(in destination: URL) -> URL {
        destination.appendingPathComponent(".staging", isDirectory: true)
    }

    /// The folders like `.staging/` in other folders of the vault, relative to the vault: see `stagingDirectoryURL(for:into:)`.
    /// Leaves out those that can't be found now, such as because they are on a disk that isn't connected, and links, because
    /// the app doesn't create any there, and what they lead to may be needed.
    private func otherStagingRoots() -> [String] {
        var found = Set((try? fileStatus(stagingRootURL.path, followLinks: true)).map { [FileIdentity($0)] } ?? [])
        let folders = [ollamaBlobsRootURL.lastPathComponent] + ((try? subfolders(of: archivesRootURL.lastPathComponent)) ?? [])
        return folders.map { "\($0)/\(stagingRootURL.lastPathComponent)" }.filter { root in
            guard let status = try? fileStatus(rootURL.appendingPathComponent(root).path, followLinks: false),
                  status.st_mode & S_IFMT == S_IFDIR else { return false }
            return found.insert(FileIdentity(status)).inserted // Two links above it can lead to the same folder.
        }
    }

    /// The folders of transfers and deletions in `root`, a folder like `.staging/`, relative to the vault.
    private func stagingFolders(in root: String) -> [StagingFolder] {
        let parent = identity(ofFolder: root)
        return ((try? FileManager.default.contentsOfDirectory(
            at: rootURL.appendingPathComponent(root, isDirectory: true), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []).filter(PathHelpers.isDirectory).map {
            StagingFolder(path: "\(root)/\($0.lastPathComponent)", name: $0.lastPathComponent, parent: parent)
        }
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
            for name in Set(archive.allManifests.flatMap(\.ollamaBlobNames)) {
                counts[name, default: 0] += 1
            }
        }
        return counts
    }

    /// The files in `ollama-blobs/` that `deleted` uses and no archive in the vault does. `deleted` itself must be gone from
    /// the vault already. Throws if any archive can't be read, because it might need any of them.
    func unusedOllamaBlobs(of deleted: ArchiveManifest) throws -> [URL] {
        let stillUsed = try ollamaArchiveBlobRefCounts().keys
        guard try exists(ollamaBlobsRootURL) else { return [] }
        let present = Set(try FileManager.default.contentsOfDirectory(atPath: ollamaBlobsRootURL.path))

        // The share may ignore case, and a name then leads to a file that is spelled in another case. If the share respects
        // case, it can have a file for each spelling, so a file with exactly the right name comes first.
        let spellings = Dictionary(grouping: present, by: Self.ignoringCase)
        func files(named names: some Sequence<String>) throws -> Set<String> {
            Set(try names.flatMap { name in
                if present.contains(name) { return [name] }
                guard let others = spellings[Self.ignoringCase(name)], try exists(ollamaBlobURL(for: name), followLinks: false) else {
                    return []
                }
                return others
            })
        }
        return try files(named: deleted.ollamaBlobNames).subtracting(files(named: stillUsed)).map(ollamaBlobURL)
    }

    /// Lists what interrupted transfers and deletions left in `.staging/`, and what they left in other folders instead, such as
    /// on other disks. All folders of one transfer are one entry, because its checkpoints are about all of them.
    public func listStaleStagingEntries() -> [StaleStagingEntry] {
        // Deletions don't use the other folders like `.staging/`.
        let elsewhere = otherStagingRoots().flatMap(stagingFolders).filter { !Self.isNameFromDeletion($0.name) }
        let inStaging = stagingFolders(in: stagingRootURL.lastPathComponent)
        let ownNames = Set(inStaging.map(\.name))
        var entries = inStaging.map { folder in [folder] + elsewhere.filter { $0.name == folder.name } }
        for (_, folders) in Dictionary(grouping: elsewhere.filter { !ownNames.contains($0.name) }, by: \.name).sorted(by: { $0.key < $1.key }) {
            entries.append(folders)
        }
        entries += reachableHiddenStagingFolders().filter { PathHelpers.isDirectory(at: url(of: $0)) }.map { [$0] }
        return entries.map { folders in
            let urls = folders.map(url)
            return StaleStagingEntry(
                jobId: folders[0].name,
                folders: folders.map(\.path),
                parents: folders.map(\.parent),
                url: urls[0],
                sizeBytes: urls.reduce(0) { $0 + ((try? PathHelpers.walkDirectory(rootURL: $1))?.totalBytes ?? 0) },
                modifiedAt: urls.compactMap {
                    (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                }.max(),
                kind: kind(of: folders[0])
            )
        }
    }

    /// Deletes all folders of a transfer that can be found now, or one that a deletion moved into `.staging/`.
    /// Throws, and deletes nothing, if the folder may hold an archive that is still needed: see `moveToStaging`.
    public func removeStagingEntry(jobId: String) throws {
        var folders = [stagingFolder(named: jobId)]
        if !Self.isNameFromDeletion(jobId) {
            folders += otherStagingRoots().map { StagingFolder(path: "\($0)/\(jobId)", name: jobId) }
        }
        for folder in folders where FileManager.default.fileExists(atPath: url(of: folder).path) { try remove(folder) }
    }

    /// Deletes what `listStaleStagingEntries` listed, unless another computer already did.
    /// Throws, and deletes nothing, if the folder may hold an archive that is still needed (see `moveToStaging`), or if any
    /// folder of the entry isn't found because its disk may be disconnected.
    public func removeStagingEntry(_ entry: StaleStagingEntry) throws {
        let folders = zip(entry.folders, entry.parents).map { StagingFolder(path: $0, name: entry.jobId, parent: $1) }
        // Before deleting any of them, because the transfer can only go on later if it still has all of them.
        for folder in folders { _ = try isFound(folder) }
        for folder in folders {
            // Again, because deleting the one before may have taken long.
            guard try isFound(folder) else { continue }
            let root = (folder.path as NSString).deletingLastPathComponent
            if !Self.isNameFromDeletion(entry.jobId), root != stagingRootURL.lastPathComponent {
                // It may have been replaced with a link since, and what that leads to may be needed.
                let status = try fileStatus(rootURL.appendingPathComponent(root).path, followLinks: false)
                guard status.st_mode & S_IFMT == S_IFDIR else { continue }
            }
            try remove(folder)
        }
    }

    /// Whether `folder`, which was listed before, is there. Throws if it isn't found and that may only be because its disk is
    /// disconnected.
    private func isFound(_ folder: StagingFolder) throws -> Bool {
        let url = url(of: folder)
        if try exists(url) { return true }
        if wasDeletedElsewhere(url, from: folder.parent) { return false }
        throw isPresent ? VaultStoreError.stagingFolderNotFound(folder.path) : .vaultNotMounted(rootURL.path)
    }

    private func remove(_ folder: StagingFolder) throws {
        var url = url(of: folder)
        if try mustKeep(folder) {
            let place = (try? Data(contentsOf: manifestURL(in: folder))).flatMap(archiveFolder(inManifest:))
            throw VaultStoreError.stagingFolderHoldsArchive(folder: folder.path, archiveFolder: place)
        }
        if Self.deletedArchiveId(inStagingFolderName: folder.name) != nil {
            // Rename before removing so that if removal stops after deleting the manifest, the rest can still be deleted.
            url = try markAsDeleted(url)
        }
        try FileManager.default.removeItem(at: url)
    }
}
