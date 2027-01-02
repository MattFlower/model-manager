import Foundation

public struct CustomFolderProvider: ModelProvider {
    public let id: ProviderID = .custom
    public let displayName = "Custom Folder"
    public let runningProcessNames: [String] = []
    public let folders: [String]
    private let place: @Sendable (String) -> PlaceIdentity?

    public init(folders: [String]) {
        self.init(folders: folders, place: { PathHelpers.place(ofItemAt: $0) })
    }

    /// `place` is a parameter so that tests don't need a network share.
    init(folders: [String], place: @escaping @Sendable (String) -> PlaceIdentity?) {
        self.folders = folders
        self.place = place
    }

    static func label(of path: String) -> String {
        "Custom (\(URL(fileURLWithPath: path).lastPathComponent))"
    }

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        let candidates = folders.map { folder in
            let expanded = env.expand(folder)
            return (expanded, Self.label(of: expanded), "user")
        }
        return dedupeExistingDirectories(candidates, providerId: .custom, isCustom: true, place: place)
    }

    /// The folders that `discoverRoots` leaves out because they don't exist, can't be reached or aren't folders, each once.
    func missingFolders(env: ProviderEnvironment) -> [(path: String, error: ScanLocationError)] {
        var seen: Set<Data> = []
        return folders.map(env.expand).compactMap { path in
            let url = PathHelpers.url(ofItemAt: path, place: place)
            guard !PathHelpers.isDirectory(at: url), seen.insert(Data(path.utf8)).inserted else { return nil }
            return (path, ScanLocationError(at: url.path))
        }
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        .unknown
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .custom,
            defaultCategory: "Custom Model",
            env: env,
            installStatus: .unknown,
            maxOrgDepth: 2,
            place: place
        )
    }
}

/// Heuristic scanner for finding unclaimed/stray model files in user-chosen directories
/// (e.g. ~/Downloads or external scratch folders) while respecting already-claimed provider roots
/// and never splitting sharded model directories apart, unless a claimed root is inside one or the way to one goes through it.
/// Removing such a folder as one model would remove the claimed root or the way to it, so its files are listed one by one.
public struct StrayModelScanner: Sendable {
    /// Not a set, because some volumes can hold two links whose names are equal as strings but not as bytes.
    public let claimedRoots: [String]
    public let minimumSingleFileBytes: Int64
    public let maxDepth: Int
    /// The components of each claimed root's path, with links followed and names spelled as on disk.
    private let claimedComponents: [[Substring]]
    /// The same for the folders that hold the links on the way to a claimed root, and those that the way there leaves with
    /// `..`. Without such a link or folder, its provider can't find the root any more.
    private let foldersNeededByClaimed: [[Substring]]
    private let networkIdentities: @Sendable (String) -> Set<NetworkFolderIdentity>
    private let networkMounts: @Sendable () -> [NetworkMount]
    private let place: @Sendable (String) -> PlaceIdentity?

    /// Claimed roots on network shares, which can be mounted a second time at another path. Looked up for each scan, because
    /// folders can be replaced and shares mounted between scans.
    private struct ClaimedNetworkFolders {
        /// The claimed roots themselves.
        let roots: Set<NetworkFolderIdentity>
        /// Those, the folders in `foldersNeededByClaimed`, and every folder of a share around them.
        let rootsAndFoldersAround: Set<NetworkFolderIdentity>
        /// The components of the path of each share that is mounted.
        let mountPoints: [[Substring]]
        /// Those where a folder inside a claimed root is mounted. The claimed root isn't above it there.
        let mountPointsInsideRoots: [[Substring]]
    }

    /// `claimedRoots` can have links in their paths. Give them as their providers have them, so that those links are kept.
    public init(
        claimedRoots: [String],
        minimumSingleFileBytes: Int64 = 50 * 1024 * 1024, // 50 MB default threshold for stray files
        maxDepth: Int = 4
    ) {
        self.init(
            claimedRoots: claimedRoots, minimumSingleFileBytes: minimumSingleFileBytes, maxDepth: maxDepth,
            networkIdentities: NetworkFolderIdentity.identities(ofFolderAt:),
            networkMounts: NetworkFolderIdentity.mounts
        )
    }

    /// `networkIdentities`, `networkMounts` and `place` are parameters so that tests don't need a network share.
    init(
        claimedRoots: [String],
        minimumSingleFileBytes: Int64,
        maxDepth: Int = 4,
        networkIdentities: @escaping @Sendable (String) -> Set<NetworkFolderIdentity>,
        networkMounts: @escaping @Sendable () -> [NetworkMount],
        place: @escaping @Sendable (String) -> PlaceIdentity? = { PathHelpers.place(ofItemAt: $0) }
    ) {
        self.claimedRoots = claimedRoots
        self.minimumSingleFileBytes = minimumSingleFileBytes
        self.maxDepth = maxDepth
        self.claimedComponents = claimedRoots.map(Self.canonicalComponents)
        self.foldersNeededByClaimed = claimedRoots.flatMap(PathHelpers.foldersNeeded).map(Self.canonicalComponents)
        self.networkIdentities = networkIdentities
        self.networkMounts = networkMounts
        self.place = place
    }

    /// Those of `locations` that go when the local copy of `model` is removed, because they are that copy or are inside it. Call
    /// this before it is removed, because links can't be followed afterwards.
    public static func locations(_ locations: [String], removedWith model: LocalModel, env: ProviderEnvironment) -> [String] {
        StrayModelScanner(claimedRoots: [model.fullPath]).locationsInsideClaimedRoots(locations, env: env)
    }

    /// Recognises a location on a second mount of a network share too.
    func locationsInsideClaimedRoots(_ locations: [String], env: ProviderEnvironment) -> [String] {
        let claimedOnNetwork = claimedNetworkFolders()
        return locations.filter { isInsideClaimedRoot(url(ofItemAt: env.expand($0)), claimedOnNetwork) }
    }

    /// Throws if there is nothing at `directory`, or if it can't be opened. Folders in it that can't be are added to
    /// `env.unopenedFolders`.
    public func scan(directory: String, env: ProviderEnvironment) async throws -> [LocalModel] {
        let fm = FileManager.default
        let rootURL = url(ofItemAt: directory)
        // Not with `FileManager`, which can open something else for the same path.
        guard let rootInfo = try? fileStatus(rootURL.path, followLinks: true) else { throw ScanLocationError(at: rootURL.path) }

        let claimedOnNetwork = claimedNetworkFolders()
        if isInsideClaimedRoot(rootURL, claimedOnNetwork) {
            // The location's provider may ignore this folder, and then wouldn't say that it can't be opened.
            if rootInfo.st_mode & S_IFMT == S_IFDIR {
                do {
                    _ = try fm.contentsOfDirectory(at: PathHelpers.scannableFolder(rootURL), includingPropertiesForKeys: [.isDirectoryKey])
                } catch {
                    env.unopenedFolders?.add(rootURL, error)
                }
            }
            return []
        }

        // Support scanning a specific restored single-file stray target directly without scanning its parent directory (F2)
        if rootInfo.st_mode & S_IFMT != S_IFDIR {
            let name = rootURL.lastPathComponent
            guard isModelWeightFile(name) else { return [] }
            // Spelled as a scan of its folder would list it, so that totals recognise the file if both are scanned.
            let path = (try? rootURL.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? rootURL.path
            let rec = PathHelpers.fileRecord(at: url(ofItemAt: path), relativePath: name)
            guard rec.sizeBytes >= minimumSingleFileBytes else { return [] }
            let meta = MetadataSniffer.sniff(
                name: name,
                files: [rec],
                defaultCategory: "Stray Model",
                hostName: env.hostName
            )
            return [LocalModel(
                providerId: .stray,
                displayName: name,
                rootPath: rootURL.deletingLastPathComponent().path,
                relativePath: name,
                fullPath: rootURL.path,
                totalBytes: rec.sizeBytes,
                allocatedBytes: rec.allocatedBytes,
                fileCount: 1,
                files: [rec],
                modifiedAt: rec.modifiedAt,
                accessedAt: rec.accessedAt,
                metadata: meta,
                installStatus: .unknown
            )]
        }

        let listedRootURL = PathHelpers.scannableFolder(rootURL, place: place)
        var found: [LocalModel] = []

        func walk(_ dirURL: URL, depth: Int) throws {
            guard depth <= maxDepth else { return }
            // The folders above it have been checked already.
            if depth > 0, isInsideClaimedRoot(dirURL, claimedOnNetwork, checkingFoldersAbove: false) { return }

            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: dirURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                if depth == 0 { throw error }
                env.unopenedFolders?.add(dirURL, error)
                return
            }

            // Check if this directory itself is a sharded model folder:
            // At depth 0, ONLY match an explicit shard index file (*.safetensors.index.json / *.bin.index.json)
            // so a general folder like ~/Downloads with a loose config.json + .gguf is NEVER grouped as one model (F3, F12).
            let names = entries.map(\.lastPathComponent)
            let hasExplicitShardIndex = names.contains(where: { $0.hasSuffix(".safetensors.index.json") || $0.hasSuffix(".bin.index.json") })
            let isShardedFolder = hasExplicitShardIndex || (
                depth > 0 && names.contains("config.json") && names.contains(where: { isModelWeightFile($0) })
            )

            if isShardedFolder && !containsClaimedRoot(dirURL, claimedOnNetwork) {
                let walkResult = try PathHelpers.walkModelFolder(rootURL: dirURL, onUnopened: env.unopenedFolders?.add)
                if walkResult.totalBytes >= minimumSingleFileBytes {
                    // If the scanned folder is itself the model, and is a link, the model has the path that the link leads to.
                    // With the link's own path it couldn't be restored, because removing it leaves a broken link there.
                    let effectiveRoot = depth == 0 ? dirURL.deletingLastPathComponent().path : rootURL.path
                    let rel = depth == 0 ? dirURL.lastPathComponent : Self.relativePath(of: dirURL, under: listedRootURL, place: place)
                    let meta = MetadataSniffer.sniff(
                        name: dirURL.lastPathComponent,
                        files: walkResult.files,
                        directoryURL: dirURL,
                        defaultCategory: "Stray Model",
                        hostName: env.hostName
                    )
                    found.append(LocalModel(
                        providerId: .stray,
                        displayName: dirURL.lastPathComponent,
                        rootPath: effectiveRoot,
                        relativePath: rel,
                        fullPath: dirURL.path,
                        totalBytes: walkResult.totalBytes,
                        allocatedBytes: walkResult.allocatedBytes,
                        fileCount: walkResult.files.count,
                        files: walkResult.files,
                        symlinks: walkResult.symlinks,
                        unlistedHardLinks: walkResult.unlistedHardLinks,
                        modifiedAt: walkResult.latestModified,
                        accessedAt: walkResult.latestAccessed,
                        metadata: meta,
                        installStatus: .unknown,
                        hasIncompleteFiles: walkResult.hasIncomplete
                    ))
                }
                return
            }

            // Otherwise check individual files and recurse into subdirectories
            for item in entries {
                let name = item.lastPathComponent
                if PathHelpers.isIgnoredSystemFile(name: name) || PathHelpers.isSymlink(at: item) { continue }

                if PathHelpers.isDirectory(at: item) {
                    // Skip macOS app bundles, git repos, node_modules, build dirs
                    let skipDirs: Set<String> = ["node_modules", ".git", ".build", "DerivedData", "Library"]
                    if name.hasSuffix(".app") || skipDirs.contains(name) { continue }
                    if name.hasSuffix(".mlmodelc") && !containsClaimedRoot(item, claimedOnNetwork) {
                        let walkResult = try PathHelpers.walkModelFolder(rootURL: item, onUnopened: env.unopenedFolders?.add)
                        if walkResult.totalBytes >= minimumSingleFileBytes {
                            let rel = Self.relativePath(of: item, under: listedRootURL, place: place)
                            let meta = ModelMetadata(format: "CoreML", category: "Stray Model", sourceHost: env.hostName)
                            found.append(LocalModel(
                                providerId: .stray,
                                displayName: name,
                                rootPath: rootURL.path,
                                relativePath: rel,
                                fullPath: item.path,
                                totalBytes: walkResult.totalBytes,
                                allocatedBytes: walkResult.allocatedBytes,
                                fileCount: walkResult.files.count,
                                files: walkResult.files,
                                symlinks: walkResult.symlinks,
                                unlistedHardLinks: walkResult.unlistedHardLinks,
                                modifiedAt: walkResult.latestModified,
                                accessedAt: walkResult.latestAccessed,
                                metadata: meta,
                                installStatus: .unknown
                            ))
                        }
                        continue
                    }
                    try walk(item, depth: depth + 1)
                } else if isModelWeightFile(name) {
                    let rec = PathHelpers.fileRecord(at: item, relativePath: name)
                    guard rec.sizeBytes >= minimumSingleFileBytes else { continue }
                    let rel = Self.relativePath(of: item, under: listedRootURL, place: place)
                    let meta = MetadataSniffer.sniff(
                        name: name,
                        files: [rec],
                        defaultCategory: "Stray Model",
                        hostName: env.hostName
                    )
                    found.append(LocalModel(
                        providerId: .stray,
                        displayName: name,
                        rootPath: rootURL.path,
                        relativePath: rel,
                        fullPath: item.path,
                        totalBytes: rec.sizeBytes,
                        allocatedBytes: rec.allocatedBytes,
                        fileCount: 1,
                        files: [rec],
                        modifiedAt: rec.modifiedAt,
                        accessedAt: rec.accessedAt,
                        metadata: meta,
                        installStatus: .unknown
                    ))
                }
            }
        }

        try walk(listedRootURL, depth: 0)
        return found
    }

    /// The path in the scanned folder of a model that was found by listing its folders, for the model's ID.
    /// `PathHelpers.relativePath` always encodes accents in the same way, and the IDs of archives have them like that. But where
    /// that path leads to something else, such as another model, this is the path as it is on disk, so that each has its own ID.
    static func relativePath(
        of itemURL: URL, under rootURL: URL, place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
    ) -> String {
        let path = PathHelpers.relativePath(of: itemURL, under: rootURL)
        if PathHelpers.isOpenedByFileManager(itemURL.path, place: place) { return path }
        let pathOnDisk = PathHelpers.components(itemURL.path).suffix(PathHelpers.components(path).count).joined(separator: "/")
        return pathOnDisk == path ? pathOnDisk : path
    }

    private func url(ofItemAt path: String) -> URL { PathHelpers.url(ofItemAt: path, place: place) }

    private func claimedNetworkFolders() -> ClaimedNetworkFolders {
        // In UTF-8, because two folders can have names that are equal as strings but not as bytes.
        var seenPaths: Set<Data> = []
        let paths = (claimedComponents + foldersNeededByClaimed).flatMap(Self.withFoldersAbove)
            .filter { seenPaths.insert(Data($0.utf8)).inserted }
        let around = Set(paths.flatMap(networkIdentities))
        let roots = claimedComponents.map { (path: Self.path($0), identities: networkIdentities(Self.path($0))) }
            .filter { !$0.identities.isEmpty }
        let mounts = around.isEmpty ? [] : networkMounts()
        return ClaimedNetworkFolders(
            roots: Set(roots.flatMap(\.identities)),
            rootsAndFoldersAround: around,
            mountPoints: mounts.map { PathHelpers.components($0.path) },
            mountPointsInsideRoots: mounts.filter { mount in
                roots.contains { isFolder(mountedAt: mount, insideRootAt: $0.path, $0.identities) }
            }.map { PathHelpers.components($0.path) }
        )
    }

    /// Whether what is mounted at `mount` is a folder inside the claimed root at `root`, which is on a network share too.
    private func isFolder(
        mountedAt mount: NetworkMount, insideRootAt root: String, _ rootIdentities: Set<NetworkFolderIdentity>
    ) -> Bool {
        let names = mount.sourceComponents
        let pathFromServer = names.map { Data($0.utf8) }
        if rootIdentities.contains(where: { $0.pathFromServer.map { pathFromServer.starts(with: $0) } ?? false }) { return true }
        // The two mounts may name the server differently, so look in the root for a folder that the source can end in.
        // The mount itself is looked at only if there is one, because its server may not answer.
        return names.indices.dropFirst().contains { start in
            let inRoot = networkIdentities(root + "/" + names[start...].joined(separator: "/"))
            return !inRoot.isEmpty && !inRoot.isDisjoint(with: networkIdentities(mount.path))
        }
    }

    private func isInsideClaimedRoot(
        _ url: URL, _ claimedOnNetwork: ClaimedNetworkFolders, checkingFoldersAbove: Bool = true
    ) -> Bool {
        let path = Self.canonicalComponents(url.path)
        if claimedComponents.contains(where: { Self.isFolder($0, onTheWayTo: path) }) { return true }
        guard !claimedOnNetwork.roots.isEmpty else { return false }
        if claimedOnNetwork.mountPointsInsideRoots.contains(where: { Self.isFolder($0, onTheWayTo: path) }) { return true }
        let folders = checkingFoldersAbove ? Self.withFoldersAbove(path) : [Self.path(path)]
        return folders.contains { !networkIdentities($0).isDisjoint(with: claimedOnNetwork.roots) }
    }

    /// Whether a claimed root is in the folder at `url`, or can't be found without that folder.
    private func containsClaimedRoot(_ url: URL, _ claimedOnNetwork: ClaimedNetworkFolders) -> Bool {
        let path = Self.canonicalComponents(url.path)
        if (claimedComponents + foldersNeededByClaimed).contains(where: { Self.isFolder(path, onTheWayTo: $0) }) { return true }
        guard !claimedOnNetwork.rootsAndFoldersAround.isEmpty else { return false }
        // A share can also be mounted somewhere in the folder.
        if claimedOnNetwork.mountPointsInsideRoots.contains(where: { Self.isFolder(path, onTheWayTo: $0) }) { return true }
        return ([path] + claimedOnNetwork.mountPoints.filter { Self.isFolder(path, onTheWayTo: $0) }).contains {
            !networkIdentities(Self.path($0)).isDisjoint(with: claimedOnNetwork.rootsAndFoldersAround)
        }
    }

    private static func path(_ components: some Sequence<Substring>) -> String {
        "/" + components.joined(separator: "/")
    }

    /// The path of a folder and those of all folders above it.
    private static func withFoldersAbove(_ components: [Substring]) -> [String] {
        (0...components.count).map { path(components.prefix($0)) }
    }

    /// Whether the path `path` is the folder `folder` or goes through it. Both are canonical.
    /// Some volumes can hold two folders whose names are equal as strings but not as bytes. Others have one folder by both names
    /// and don't always spell it as on disk, so only the folders themselves can tell. If they can't, they count as the same,
    /// because then nothing that is needed gets removed.
    static func isFolder(
        _ folder: [Substring], onTheWayTo path: [Substring],
        identify: (String) -> FileIdentity? = { (try? fileStatus($0, followLinks: false)).map(FileIdentity.init) }
    ) -> Bool {
        guard path.starts(with: folder) else { return false }
        let name = Self.path(folder)
        let otherName = Self.path(path.prefix(folder.count))
        if name.utf8.elementsEqual(otherName.utf8) { return true }
        guard let identity = identify(name), let otherIdentity = identify(otherName) else { return true }
        return identity == otherIdentity
    }

    private static func canonicalComponents(_ path: String) -> [Substring] {
        // Not through a `URL`, which can change how accents are encoded. Some shares have two folders that differ only in that.
        guard let canonical = realpath(path, nil) else {
            let start = PathHelpers.isAbsolute(path) ? "" : FileManager.default.currentDirectoryPath + "/"
            return PathHelpers.components(start + path)
        }
        defer { free(canonical) }
        return PathHelpers.components(String(cString: canonical))
    }
}
