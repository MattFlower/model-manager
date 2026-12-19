import Foundation

public struct HuggingFaceProvider: ModelProvider {
    public let id: ProviderID = .huggingFace
    public let displayName = "Hugging Face"
    public let runningProcessNames = ["python", "python3", "mlx_lm.server", "vllm", "text-generation-launcher"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(path: String, label: String, source: String)] = []

        if let hubCache = env.envVars["HUGGINGFACE_HUB_CACHE"], !hubCache.isEmpty {
            candidates.append((env.expand(hubCache), "Hugging Face Hub (env)", "env:HUGGINGFACE_HUB_CACHE"))
        }
        if let hfHome = env.envVars["HF_HOME"], !hfHome.isEmpty {
            let hub = URL(fileURLWithPath: env.expand(hfHome)).appendingPathComponent("hub").path
            candidates.append((hub, "Hugging Face Hub (HF_HOME)", "env:HF_HOME"))
        }
        candidates.append((env.expand("~/.cache/huggingface/hub"), "Hugging Face Hub", "default"))

        return dedupeExistingDirectories(candidates, providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["huggingface-cli", "hf", "mlx_lm.generate", "mlx_lm.server"]) {
            return .installed
        }
        let cacheExists = FileManager.default.fileExists(atPath: env.expand("~/.cache/huggingface"))
        return cacheExists ? .unknown : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: root.path)
        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var models: [LocalModel] = []
        for entryURL in entries {
            let folderName = entryURL.lastPathComponent
            guard folderName.hasPrefix("models--"), PathHelpers.isDirectory(at: entryURL) else {
                continue
            }

            let walk = try PathHelpers.walkDirectory(rootURL: entryURL)
            if walk.files.isEmpty && walk.symlinks.isEmpty { continue }

            let displayName = Self.parseRepoDisplayName(folderName)
            var meta = MetadataSniffer.sniff(
                name: displayName,
                files: walk.files,
                directoryURL: entryURL,
                defaultCategory: "Hub Model",
                hostName: env.hostName
            )
            // Also check symlink filenames (HF stores real files in blobs/<hash>, human filenames in snapshots/<rev>/<name>)
            if meta.format == nil || meta.quantization == nil {
                let synthFiles = walk.symlinks.map { ModelFileRecord(relativePath: $0.linkPath, sizeBytes: 0) }
                let symlinkMeta = MetadataSniffer.sniff(
                    name: displayName,
                    files: synthFiles,
                    directoryURL: Self.firstSnapshotDirectory(in: entryURL),
                    defaultCategory: "Hub Model",
                    hostName: env.hostName
                )
                meta.format = meta.format ?? symlinkMeta.format
                meta.quantization = meta.quantization ?? symlinkMeta.quantization
                meta.architecture = meta.architecture ?? symlinkMeta.architecture
                meta.parameterCount = meta.parameterCount ?? symlinkMeta.parameterCount
                meta.shardCount = meta.shardCount ?? symlinkMeta.shardCount
            }

            models.append(LocalModel(
                providerId: .huggingFace,
                displayName: displayName,
                rootPath: root.path,
                relativePath: folderName,
                fullPath: entryURL.path,
                totalBytes: walk.totalBytes,
                allocatedBytes: walk.allocatedBytes,
                reclaimableBytes: walk.allocatedBytes,
                sharedBytes: 0,
                fileCount: walk.files.count,
                files: walk.files,
                symlinks: walk.symlinks,
                modifiedAt: walk.latestModified,
                accessedAt: walk.latestAccessed,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: walk.hasIncomplete
            ))
        }

        return models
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
        let snapshots = modelURL.appendingPathComponent("snapshots")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: snapshots,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return entries.first { PathHelpers.isDirectory(at: $0) }
    }
}

func dedupeExistingDirectories(
    _ candidates: [(path: String, label: String, source: String)],
    providerId: ProviderID,
    isCustom: Bool = false
) -> [DiscoveredRoot] {
    var seen = Set<String>()
    var results: [DiscoveredRoot] = []
    for item in candidates {
        let url = URL(fileURLWithPath: item.path)
        guard PathHelpers.isDirectory(at: url) else { continue }
        let canonical = url.resolvingSymlinksInPath().path
        if seen.insert(canonical).inserted {
            results.append(DiscoveredRoot(
                providerId: providerId,
                path: item.path,
                canonicalPath: canonical,
                label: item.label,
                source: item.source,
                isCustom: isCustom
            ))
        }
    }
    return results
}
