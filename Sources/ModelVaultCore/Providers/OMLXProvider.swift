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
/// Throws if the root can't be opened. Folders in it that can't be are added to `env.unopenedFolders`.
/// `place` is a parameter so that tests don't need a network share.
func scanDirectoryPerModel(
    root: DiscoveredRoot,
    providerId: ProviderID,
    defaultCategory: String,
    env: ProviderEnvironment,
    installStatus: AppInstallStatus,
    maxOrgDepth: Int = 2,
    place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
) throws -> [LocalModel] {
    let fm = FileManager.default
    let rootURL = PathHelpers.scannableFolder(PathHelpers.url(ofItemAt: root.path, place: place), place: place)
    var models: [LocalModel] = []

    let topLevel = try fm.contentsOfDirectory(
        at: rootURL,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
    )

    let rootIdentity = (try? fileStatus(rootURL.path, followLinks: true)).map(FileIdentity.init)
    let initialAncestors: Set<FileIdentity> = rootIdentity.map { [$0] } ?? []

    func collectFolder(_ url: URL, relativePath rel: String, depth: Int, ancestors: Set<FileIdentity>) throws {
        if PathHelpers.isIgnoredSystemFile(name: url.lastPathComponent) { return }

        if !PathHelpers.isDirectory(at: url) {
            // Standalone model file directly in root (e.g., .gguf / .safetensors)
            guard isModelWeightFile(url.lastPathComponent),
                  let fileURL = PathHelpers.regularFile(url, place: place) else { return }
            let rec = PathHelpers.fileRecord(at: fileURL, relativePath: rel)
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
                fullPath: fileURL.path,
                totalBytes: rec.sizeBytes,
                allocatedBytes: rec.allocatedBytes,
                fileCount: 1,
                files: [rec],
                modifiedAt: rec.modifiedAt,
                accessedAt: rec.accessedAt,
                metadata: meta,
                installStatus: installStatus,
                hasIncompleteFiles: PathHelpers.isIncompleteFile(name: url.lastPathComponent)
            ))
            return
        }

        let listedURL = PathHelpers.scannableFolder(url, place: place)
        let folderIdentity = (try? fileStatus(listedURL.path, followLinks: true)).map(FileIdentity.init)
        if let folderIdentity, ancestors.contains(folderIdentity) { return }
        let nextAncestors = folderIdentity.map { ancestors.union([$0]) } ?? ancestors

        // Check if this directory directly contains model files (config.json, *.safetensors, *.gguf, etc.)
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: listedURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            env.unopenedFolders?.add(listedURL, error)
            return
        }

        for child in children { env.unopenedFolders?.addIfUnreachable(child) }
        let hasDirectModelFiles = children.contains { child in
            PathHelpers.regularFile(child) != nil && (
                isModelWeightFile(child.lastPathComponent) || child.lastPathComponent == "config.json"
            )
        }
        let childDirs = children.filter { PathHelpers.isDirectory(at: $0) }

        if !hasDirectModelFiles && depth < maxOrgDepth && !childDirs.isEmpty {
            // Looks like an org/publisher folder (e.g. mlx-community/Qwen3-32B)
            for sub in childDirs {
                try collectFolder(sub, relativePath: "\(rel)/\(sub.lastPathComponent)", depth: depth + 1, ancestors: nextAncestors)
            }
            return
        }

        // Treat this directory as a single logical model ONLY if it actually contains weight or incomplete weight files
        let walk = try PathHelpers.walkModelFolder(rootURL: listedURL, onUnopened: env.unopenedFolders?.add, place: place)
        let containsModelWeights = walk.files.contains { file in
            let fileName = URL(fileURLWithPath: file.relativePath).lastPathComponent
            return isModelWeightOrIncompleteWeightFile(fileName)
        }
        guard !walk.files.isEmpty && containsModelWeights else {
            // A linked config.json alongside a linked weights subfolder sets `hasDirectModelFiles`, but `walkModelFolder`
            // doesn't follow symlinks inside a model folder. Fall back to scanning child directories before discarding.
            if hasDirectModelFiles && depth < maxOrgDepth && !childDirs.isEmpty {
                for sub in childDirs {
                    try collectFolder(sub, relativePath: "\(rel)/\(sub.lastPathComponent)", depth: depth + 1, ancestors: nextAncestors)
                }
            }
            return
        }

        let meta = MetadataSniffer.sniff(
            name: rel,
            files: walk.files,
            directoryURL: listedURL,
            defaultCategory: defaultCategory,
            hostName: env.hostName
        )

        models.append(LocalModel(
            providerId: providerId,
            displayName: rel,
            rootPath: root.path,
            relativePath: rel,
            fullPath: listedURL.path,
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
            hasIncompleteFiles: walk.hasIncomplete
        ))
    }

    for item in topLevel {
        env.unopenedFolders?.addIfUnreachable(item)
        try collectFolder(item, relativePath: item.lastPathComponent, depth: 1, ancestors: initialAncestors)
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
