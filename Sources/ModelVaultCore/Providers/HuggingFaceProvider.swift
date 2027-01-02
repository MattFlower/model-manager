import Foundation

public struct HuggingFaceProvider: ModelProvider {
    public let id: ProviderID = .huggingFace
    public let displayName = "Hugging Face"
    public let runningProcessNames = ["python", "python3", "mlx_lm.server", "vllm", "text-generation-launcher"]

    private let place: @Sendable (String) -> PlaceIdentity?

    public init() {
        self.init(place: { PathHelpers.place(ofItemAt: $0) })
    }

    /// `place` is a parameter so that tests don't need a network share.
    init(place: @escaping @Sendable (String) -> PlaceIdentity?) {
        self.place = place
    }

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(path: String, label: String, source: String)] = []

        if let hubCache = env.envVars["HUGGINGFACE_HUB_CACHE"], !hubCache.isEmpty {
            candidates.append((env.expand(hubCache), "Hugging Face Hub (env)", "env:HUGGINGFACE_HUB_CACHE"))
        }
        if let hfHome = env.envVars["HF_HOME"], !hfHome.isEmpty {
            let hub = PathHelpers.url(ofItemAt: env.expand(hfHome), place: place).appendingPathComponent("hub").path
            candidates.append((hub, "Hugging Face Hub (HF_HOME)", "env:HF_HOME"))
        }
        candidates.append((env.expand("~/.cache/huggingface/hub"), "Hugging Face Hub", "default"))
        for candidate in candidates { env.unopenedFolders?.addIfUnreachable(PathHelpers.url(ofItemAt: candidate.path, place: place)) }

        return dedupeExistingDirectories(candidates, providerId: id, place: place)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["huggingface-cli", "hf", "mlx_lm.generate", "mlx_lm.server"]) {
            return .installed
        }
        let cacheExists = FileManager.default.fileExists(atPath: env.expand("~/.cache/huggingface"))
        return cacheExists ? .unknown : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        let holders = HuggingFaceSharedBlobStore.StoreHolders(hubURL: PathHelpers.url(ofItemAt: root.path, place: place))
        return try scan(root: root, env: env, installStatus: installStatus, holders: holders)
    }

    /// `holders` is for the root. Throws if the root can't be opened.
    func scan(
        root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus,
        holders: HuggingFaceSharedBlobStore.StoreHolders
    ) throws -> [LocalModel] {
        let fm = FileManager.default
        let rootURL = PathHelpers.scannableFolder(PathHelpers.url(ofItemAt: root.path, place: place), place: place)
        let entries = try fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        let rootIdentity = (try? fileStatus(rootURL.path, followLinks: true)).map(FileIdentity.init)
        var models: [LocalModel] = []
        for entryURL in entries {
            let folderName = entryURL.lastPathComponent
            guard folderName.hasPrefix("models--") else { continue }
            guard PathHelpers.isDirectory(at: entryURL) else {
                env.unopenedFolders?.addIfUnreachable(entryURL)
                continue
            }
            let targetURL = PathHelpers.scannableFolder(entryURL, place: place)
            if let rootIdentity, (try? fileStatus(targetURL.path, followLinks: true)).map(FileIdentity.init) == rootIdentity {
                continue
            }

            // Such a link isn't in `walk`. It can lead to weights, so list the repo, and not as a stub. Archiving it says what is
            // wrong.
            var hasUnrecordedLink = false
            let walk = try HuggingFaceSharedBlobStore.walkRepo(
                at: entryURL, targetURL: targetURL, holders: holders, unopenedFolders: env.unopenedFolders,
                onUnrecordedLink: { _ in hasUnrecordedLink = true }
            )
            if walk.files.isEmpty && walk.symlinks.isEmpty && !hasUnrecordedLink { continue }

            let displayName = Self.parseRepoDisplayName(folderName)
            let synthFiles = walk.symlinks.map { ModelFileRecord(relativePath: $0.linkPath, sizeBytes: 0) }
            var meta = MetadataSniffer.sniff(
                name: displayName,
                files: walk.files,
                directoryURL: targetURL,
                // Together, because a component can have some of each. Files in `.no_exist` only record that the repo lacks them.
                shardFiles: (walk.files + synthFiles).filter { !$0.relativePath.hasPrefix(".no_exist/") },
                defaultCategory: "Hub Model",
                hostName: env.hostName
            )
            // Also check symlink filenames (HF stores real files in blobs/<hash>, human filenames in snapshots/<rev>/<name>)
            if !walk.symlinks.isEmpty, meta.format == nil || meta.quantization == nil || meta.architecture == nil {
                let symlinkMeta = MetadataSniffer.sniff(
                    name: displayName,
                    files: synthFiles,
                    directoryURL: Self.firstSnapshotDirectory(in: targetURL),
                    shardFiles: [],
                    defaultCategory: "Hub Model",
                    hostName: env.hostName
                )
                meta.format = meta.format ?? symlinkMeta.format
                meta.quantization = meta.quantization ?? symlinkMeta.quantization
                meta.architecture = meta.architecture ?? symlinkMeta.architecture
                meta.parameterCount = meta.parameterCount ?? symlinkMeta.parameterCount
            }

            let isStub = !hasUnrecordedLink && Self.isMetadataOnlyStub(
                modelURL: targetURL,
                files: walk.files,
                symlinks: walk.symlinks,
                totalBytes: walk.totalBytes
            )

            models.append(LocalModel(
                providerId: .huggingFace,
                displayName: displayName,
                rootPath: root.path,
                relativePath: folderName,
                fullPath: targetURL.path,
                totalBytes: walk.totalBytes,
                allocatedBytes: walk.allocatedBytes,
                fileCount: walk.files.count,
                files: walk.files,
                symlinks: walk.symlinks,
                unlistedHardLinks: walk.unlistedHardLinks,
                modifiedAt: walk.latestModified,
                accessedAt: walk.latestAccessed,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: walk.hasIncomplete,
                isMetadataStub: isStub,
                huggingFaceHubPath: entryURL.deletingLastPathComponent().path
            ))
        }

        return models
    }

    /// Identifies tiny Hugging Face cache entries (e.g. refs/main + config.json + .no_exist markers or dangling symlinks)
    /// that contain no actual model weights. Any entry >= 5 MB is never classified as a stub.
    public static func isMetadataOnlyStub(
        modelURL: URL,
        files: [ModelFileRecord],
        symlinks: [SymlinkRecord],
        totalBytes: Int64
    ) -> Bool {
        // Safety backstop: never hide anything >= 5 MB as a metadata stub
        if totalBytes >= 5 * 1024 * 1024 {
            return false
        }

        let minRealWeightBytes: Int64 = 1024

        // Check regular weight files (excluding .no_exist/ negative-cache markers)
        for file in files {
            if file.relativePath.hasPrefix(".no_exist/") { continue }
            let fileName = URL(fileURLWithPath: file.relativePath).lastPathComponent
            if isModelWeightOrIncompleteWeightFile(fileName) && file.sizeBytes >= minRealWeightBytes {
                return false
            }
        }

        // Check snapshot symlinks pointing to real non-empty blob weights
        for sym in symlinks {
            if sym.linkPath.hasPrefix(".no_exist/") { continue }
            let linkName = URL(fileURLWithPath: sym.linkPath).lastPathComponent
            guard isModelWeightOrIncompleteWeightFile(linkName) else { continue }
            if let fileURL = PathHelpers.regularFile(modelURL.appendingPathComponent(sym.linkPath)),
               PathHelpers.fileAttributes(at: fileURL).size >= minRealWeightBytes {
                return false
            }
        }

        return true
    }

    public static func parseRepoDisplayName(_ folderName: String) -> String {
        let stripped = folderName.hasPrefix("models--")
            ? String(folderName.dropFirst("models--".count))
            : folderName
        let parts = stripped.components(separatedBy: "--")
        if parts.count >= 2 {
            return parts[0] + "/" + parts.dropFirst().joined(separator: "--")
        }
        return stripped
    }

    private static func firstSnapshotDirectory(in modelURL: URL) -> URL? {
        let snapshots = PathHelpers.scannableFolder(PathHelpers.url(ofItemAt: modelURL.appendingPathComponent("snapshots").path))
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: snapshots,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return entries.first { PathHelpers.isDirectory(at: $0) }
    }
}

/// Tells whether two locations are the same folder. Some volumes can hold two folders whose paths are equal as strings but not
/// as bytes, so this also looks at the folder on disk, if there is one.
struct LocationFolder: Hashable {
    let canonicalPath: String
    private let identity: FileIdentity?

    init(
        canonicalPath: String,
        identify: (String) -> FileIdentity? = { (try? fileStatus($0, followLinks: true)).map(FileIdentity.init) }
    ) {
        self.canonicalPath = canonicalPath
        identity = identify(canonicalPath)
    }
}

/// The folders that `candidates` lead to, each once. The first path to a folder is its root's `path`, and the rest are its
/// `otherPaths`. `place` is a parameter so that tests don't need a network share.
func dedupeExistingDirectories(
    _ candidates: [(path: String, label: String, source: String)],
    providerId: ProviderID,
    isCustom: Bool = false,
    place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
) -> [DiscoveredRoot] {
    let existing = candidates.compactMap { item -> (item: (path: String, label: String, source: String), folder: LocationFolder)? in
        let url = PathHelpers.url(ofItemAt: item.path, place: place)
        guard PathHelpers.isDirectory(at: url) else { return nil }
        var canonicalPath = url.resolvingSymlinksInPath().path
        // That puts each accent after its letter, so it can end up in another folder.
        if let folder = PathHelpers.followingLinks(url, place: place)?.path,
           ![url.path, folder].allSatisfy({ PathHelpers.isOpenedByFileManager($0, place: place) }) {
            canonicalPath = folder
        }
        return (item, LocationFolder(canonicalPath: canonicalPath))
    }
    let pathsByFolder = Dictionary(grouping: existing, by: \.folder).mapValues { $0.map(\.item.path) }
    var seen = Set<LocationFolder>()
    return existing.filter { seen.insert($0.folder).inserted }.map { item, folder in
        DiscoveredRoot(
            providerId: providerId,
            path: item.path,
            canonicalPath: folder.canonicalPath,
            otherPaths: Array(pathsByFolder[folder, default: []].dropFirst()),
            label: item.label,
            source: item.source,
            isCustom: isCustom
        )
    }
}
