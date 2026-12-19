import Foundation

public struct OMLXProvider: ModelProvider {
    public let id: ProviderID = .omlx
    public let displayName = "oMLX"
    public let runningProcessNames = ["omlx", "oMLX"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(path: String, label: String, source: String)] = []

        // Parse ~/.omlx/settings.json if present for custom model_dir / model_dirs
        let settingsPath = env.expand("~/.omlx/settings.json")
        if let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let dir = json["model_dir"] as? String, !dir.isEmpty {
                candidates.append((env.expand(dir), "oMLX Models (settings.json)", "config:~/.omlx/settings.json"))
            }
            if let dir = json["modelDir"] as? String, !dir.isEmpty {
                candidates.append((env.expand(dir), "oMLX Models (settings.json)", "config:~/.omlx/settings.json"))
            }
            if let dirs = json["model_dirs"] as? [String] {
                for d in dirs where !d.isEmpty {
                    candidates.append((env.expand(d), "oMLX Models (settings.json)", "config:~/.omlx/settings.json"))
                }
            }
        }

        candidates.append((env.expand("~/.omlx/models"), "oMLX Models", "default"))
        return dedupeExistingDirectories(candidates, providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["omlx"]) || env.hasAppBundle(named: ["oMLX.app", "OMLX.app"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .omlx,
            defaultCategory: "MLX Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 2
        )
    }
}

/// Shared scanner for directory-organized model stores (oMLX, MTPLX, LM Studio, custom folders).
/// Supports both flat `<root>/<model>/` and `<root>/<org>/<model>/` layouts.
func scanDirectoryPerModel(
    root: DiscoveredRoot,
    providerId: ProviderID,
    defaultCategory: String,
    env: ProviderEnvironment,
    installStatus: AppInstallStatus,
    maxOrgDepth: Int = 2
) throws -> [LocalModel] {
    let fm = FileManager.default
    let rootURL = URL(fileURLWithPath: root.path)
    var models: [LocalModel] = []

    guard let topLevel = try? fm.contentsOfDirectory(
        at: rootURL,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    func collectFolder(_ url: URL, depth: Int) throws {
        if PathHelpers.isIgnoredSystemFile(name: url.lastPathComponent) { return }

        if !PathHelpers.isDirectory(at: url) {
            // Standalone model file directly in root (e.g., .gguf / .safetensors)
            guard isModelWeightFile(url.lastPathComponent) else { return }
            let attrs = PathHelpers.fileAttributes(at: url)
            let rel = PathHelpers.relativePath(of: url, under: rootURL)
            let rec = ModelFileRecord(
                relativePath: rel,
                absolutePath: url.path,
                sizeBytes: attrs.size,
                allocatedBytes: attrs.allocated,
                modifiedAt: attrs.modified,
                accessedAt: attrs.accessed
            )
            let meta = MetadataSniffer.sniff(
                name: url.lastPathComponent,
                files: [rec],
                defaultCategory: defaultCategory,
                hostName: env.hostName
            )
            models.append(LocalModel(
                providerId: providerId,
                displayName: url.lastPathComponent,
                rootPath: root.path,
                relativePath: rel,
                fullPath: url.path,
                totalBytes: attrs.size,
                allocatedBytes: attrs.allocated,
                fileCount: 1,
                files: [rec],
                modifiedAt: attrs.modified,
                accessedAt: attrs.accessed,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: PathHelpers.isIncompleteFile(name: url.lastPathComponent)
            ))
            return
        }

        // Check if this directory directly contains model files (config.json, *.safetensors, *.gguf, etc.)
        let children = (try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let hasDirectModelFiles = children.contains { child in
            !PathHelpers.isDirectory(at: child) && (
                isModelWeightFile(child.lastPathComponent) || child.lastPathComponent == "config.json"
            )
        }
        let childDirs = children.filter { PathHelpers.isDirectory(at: $0) }

        if !hasDirectModelFiles && depth < maxOrgDepth && !childDirs.isEmpty {
            // Looks like an org/publisher folder (e.g. mlx-community/Qwen3-32B)
            for sub in childDirs {
                try collectFolder(sub, depth: depth + 1)
            }
            return
        }

        // Treat this directory as a single logical model ONLY if it actually contains weight or incomplete weight files
        let walk = try PathHelpers.walkDirectory(rootURL: url)
        let containsModelWeights = walk.files.contains { file in
            let fileName = URL(fileURLWithPath: file.relativePath).lastPathComponent
            return isModelWeightOrIncompleteWeightFile(fileName)
        }
        guard !walk.files.isEmpty && containsModelWeights else { return }

        let rel = PathHelpers.relativePath(of: url, under: rootURL)
        let meta = MetadataSniffer.sniff(
            name: rel,
            files: walk.files,
            directoryURL: url,
            defaultCategory: defaultCategory,
            hostName: env.hostName
        )

        models.append(LocalModel(
            providerId: providerId,
            displayName: rel,
            rootPath: root.path,
            relativePath: rel,
            fullPath: url.path,
            totalBytes: walk.totalBytes,
            allocatedBytes: walk.allocatedBytes,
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

    for item in topLevel {
        try collectFolder(item, depth: 1)
    }

    return models
}

func isModelWeightFile(_ fileName: String) -> Bool {
    let lower = fileName.lowercased()
    let modelExts = [".gguf", ".safetensors", ".ckpt", ".bin", ".pt", ".pth", ".onnx", ".mlx", ".npz"]
    return modelExts.contains { lower.hasSuffix($0) }
}

/// Returns true for model weight files or incomplete downloads of model weight files (e.g. `model.safetensors.part`),
/// while rejecting non-model partial downloads like `thumbnail.jpg.part` (F11).
func isModelWeightOrIncompleteWeightFile(_ fileName: String) -> Bool {
    if isModelWeightFile(fileName) { return true }
    let lower = fileName.lowercased()
    for suffix in [".incomplete", ".part", ".tmp", ".download"] {
        if lower.hasSuffix(suffix) {
            let stripped = String(lower.dropLast(suffix.count))
            return isModelWeightFile(stripped)
        }
    }
    return false
}
