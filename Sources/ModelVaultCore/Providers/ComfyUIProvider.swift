import Foundation

public struct ComfyUIProvider: ModelProvider {
    public let id: ProviderID = .comfyUI
    public let displayName = "ComfyUI"
    public let runningProcessNames = ["ComfyUI", "comfyui"]

    private static let knownCategories: [String: String] = [
        "checkpoints": "Checkpoint",
        "diffusion_models": "Diffusion Model",
        "unet": "UNet",
        "loras": "LoRA",
        "vae": "VAE",
        "clip": "CLIP",
        "text_encoders": "Text Encoder",
        "clip_vision": "CLIP Vision",
        "controlnet": "ControlNet",
        "upscale_models": "Upscaler",
        "embeddings": "Embedding",
        "ipadapter": "IP-Adapter",
        "style_models": "Style Model",
        "animatediff_models": "AnimateDiff",
        "photomaker": "PhotoMaker",
        "insightface": "InsightFace",
        "facerestore_models": "Face Restore",
        "ultralytics": "Ultralytics",
        "sams": "SAM",
        "llm": "LLM"
    ]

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
        let fm = FileManager.default
        func url(_ path: String) -> URL { PathHelpers.url(ofItemAt: path, place: place) }

        // 1. Parse ~/Library/Application Support/ComfyUI/extra_models_config.yaml for base_path entries
        let extraConfig = env.expand("~/Library/Application Support/ComfyUI/extra_models_config.yaml")
        do {
            let yamlText = try String(contentsOf: url(extraConfig), encoding: .utf8)
            for basePath in Self.parseBasePathsFromYAML(yamlText) {
                let expanded = env.expand(basePath)
                let modelsSub = url(expanded).appendingPathComponent("models").path
                if PathHelpers.isDirectory(at: url(modelsSub)) {
                    candidates.append((modelsSub, "ComfyUI Models (extra_models_config)", "config:extra_models_config.yaml"))
                } else if PathHelpers.isDirectory(at: url(expanded)) {
                    candidates.append((expanded, "ComfyUI Models (extra_models_config)", "config:extra_models_config.yaml"))
                } else {
                    env.unopenedFolders?.addIfUnreachable(url(expanded))
                }
            }
        } catch {
            env.unopenedFolders?.addSettingsFile(url(extraConfig), of: displayName, error)
        }

        // 2. ComfyUI Desktop shared models folder
        candidates.append((env.expand("~/ComfyUI-Shared/models"), "ComfyUI Shared Models", "default:desktop-shared"))

        // 3. Individual ComfyUI Desktop installs under ~/ComfyUI-Installs/*/models
        let installsDir = url(env.expand("~/ComfyUI-Installs"))
        do {
            let installs = try fm.contentsOfDirectory(
                at: PathHelpers.scannableFolder(installsDir, place: place),
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            let isLinked = PathHelpers.isSymlink(at: installsDir)
            for install in installs {
                guard PathHelpers.isDirectory(at: install) else {
                    env.unopenedFolders?.addIfUnreachable(install)
                    continue
                }
                // Named by the link, so that moving the folder elsewhere and linking to it doesn't change the models' IDs.
                let installDir = isLinked ? installsDir.appendingPathComponent(install.lastPathComponent) : install
                let modelsDir = installDir.appendingPathComponent("models")
                if PathHelpers.isDirectory(at: modelsDir) {
                    candidates.append((modelsDir.path, "ComfyUI (\(install.lastPathComponent))", "default:desktop-install"))
                } else {
                    env.unopenedFolders?.addIfUnreachable(modelsDir)
                }
            }
        } catch {
            env.unopenedFolders?.add(installsDir, error) // Ignored if the folder doesn't exist.
        }

        // 4. Legacy / default Desktop location: ~/Documents/ComfyUI/models
        candidates.append((env.expand("~/Documents/ComfyUI/models"), "ComfyUI Desktop Models", "default:documents"))

        env.unopenedFolders?.addIfUnreachable(url(env.expand("~/ComfyUI-Shared/models")))
        // Not if macOS keeps the app out of Documents (`EPERM`), because most people have nothing of ComfyUI there.
        env.unopenedFolders?.addIfUnreachable(url(env.expand("~/Documents/ComfyUI/models")), codes: [.EACCES])
        return dedupeExistingDirectories(candidates, providerId: id, place: place)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasAppBundle(named: ["ComfyUI.app", "ComfyUI Desktop.app"]) || env.hasExecutable(named: ["comfy"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        let fm = FileManager.default
        let rootURL = PathHelpers.scannableFolder(PathHelpers.url(ofItemAt: root.path, place: place), place: place)

        let categoryDirs = try fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        let rootIdentity = (try? fileStatus(rootURL.path, followLinks: true)).map(FileIdentity.init)
        var models: [LocalModel] = []

        for catDir in categoryDirs {
            guard PathHelpers.isDirectory(at: catDir) else {
                env.unopenedFolders?.addIfUnreachable(catDir)
                continue
            }
            let catName = catDir.lastPathComponent
            let catKey = catName.lowercased()
            let categoryLabel = Self.knownCategories[catKey] ?? catName.capitalized
            let listedCatDir = PathHelpers.scannableFolder(catDir, place: place)
            let catIdentity = (try? fileStatus(listedCatDir.path, followLinks: true)).map(FileIdentity.init)
            if let catIdentity, catIdentity == rootIdentity { continue }

            let items: [URL]
            do {
                items = try fm.contentsOfDirectory(
                    at: listedCatDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                env.unopenedFolders?.add(listedCatDir, error)
                continue
            }

            for item in items {
                let name = item.lastPathComponent
                let isComfyPlaceholder = name == "put_models_here" || (name.hasPrefix("put_") && !isModelWeightOrIncompleteWeightFile(name))
                if PathHelpers.isIgnoredSystemFile(name: name) || isComfyPlaceholder {
                    continue
                }

                env.unopenedFolders?.addIfUnreachable(item)
                let rel = "\(catName)/\(name)"

                if PathHelpers.isDirectory(at: item) {
                    let listedItem = PathHelpers.scannableFolder(item, place: place)
                    let itemIdentity = (try? fileStatus(listedItem.path, followLinks: true)).map(FileIdentity.init)
                    if let itemIdentity, itemIdentity == rootIdentity || itemIdentity == catIdentity { continue }

                    // Multi-file model directory inside a ComfyUI category (e.g. Florence2, Diffusers)
                    let walk = try PathHelpers.walkModelFolder(rootURL: listedItem, onUnopened: env.unopenedFolders?.add)
                    let hasWeights = walk.files.contains { file in
                        let fileName = URL(fileURLWithPath: file.relativePath).lastPathComponent
                        return isModelWeightOrIncompleteWeightFile(fileName)
                    }
                    guard !walk.files.isEmpty && hasWeights else { continue }

                    let meta = MetadataSniffer.sniff(
                        name: name,
                        files: walk.files,
                        directoryURL: listedItem,
                        defaultCategory: categoryLabel,
                        hostName: env.hostName
                    )

                    models.append(LocalModel(
                        providerId: .comfyUI,
                        displayName: "\(categoryLabel) / \(name)",
                        rootPath: root.path,
                        relativePath: rel,
                        fullPath: listedItem.path,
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
                } else {
                    guard isModelWeightFile(name) || PathHelpers.isIncompleteFile(name: name) else { continue }
                    guard let fileURL = PathHelpers.regularFile(item, place: place) else { continue }
                    let fileRecord = PathHelpers.fileRecord(at: fileURL, relativePath: name)
                    let meta = MetadataSniffer.sniff(
                        name: name,
                        files: [fileRecord],
                        defaultCategory: categoryLabel,
                        hostName: env.hostName
                    )

                    models.append(LocalModel(
                        providerId: .comfyUI,
                        displayName: name,
                        rootPath: root.path,
                        relativePath: rel,
                        fullPath: fileURL.path,
                        totalBytes: fileRecord.sizeBytes,
                        allocatedBytes: fileRecord.allocatedBytes,
                        fileCount: 1,
                        files: [fileRecord],
                        modifiedAt: fileRecord.modifiedAt,
                        accessedAt: fileRecord.accessedAt,
                        metadata: meta,
                        installStatus: installStatus,
                        hasIncompleteFiles: PathHelpers.isIncompleteFile(name: name)
                    ))
                }
            }
        }

        return models
    }

    /// Minimal YAML extractor for `base_path:` lines in ComfyUI's extra_models_config.yaml.
    public static func parseBasePathsFromYAML(_ content: String) -> [String] {
        var paths: [String] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), line.hasPrefix("base_path:") else { continue }
            var value = String(line.dropFirst("base_path:".count)).trimmingCharacters(in: .whitespaces)
            if let commentRange = value.range(of: " #") {
                value = String(value[..<commentRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty {
                paths.append(value)
            }
        }
        return paths
    }
}
