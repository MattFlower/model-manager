import Foundation

/// Injectable environment context so providers can be tested deterministically against temporary directories.
public struct ProviderEnvironment: Sendable {
    public let homeDirectory: String
    public let envVars: [String: String]
    public let searchPaths: [String]
    public let applicationDirectories: [String]
    public let hostName: String
    /// Where scans report folders that they can't open. `scanAll` sets it, and turns what it gets into warnings.
    var unopenedFolders: UnopenedFolders?

    public init(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        envVars: [String: String] = ProcessInfo.processInfo.environment,
        searchPaths: [String]? = nil,
        applicationDirectories: [String]? = nil,
        hostName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) {
        self.homeDirectory = homeDirectory
        self.envVars = envVars
        if let searchPaths {
            self.searchPaths = searchPaths
        } else {
            let pathEnv = envVars["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            var dirs = pathEnv.split(separator: ":").map(String.init)
            let common = ["/opt/homebrew/bin", "/usr/local/bin", "\(homeDirectory)/.local/bin", "\(homeDirectory)/.cargo/bin"]
            for c in common where !dirs.contains(c) {
                dirs.append(c)
            }
            self.searchPaths = dirs
        }
        self.applicationDirectories = applicationDirectories ?? [
            "/Applications",
            "\(homeDirectory)/Applications"
        ]
        self.hostName = hostName
    }

    public func expand(_ path: String) -> String {
        PathHelpers.expandTilde(path, home: homeDirectory)
    }

    public func hasExecutable(named names: [String]) -> Bool {
        let fm = FileManager.default
        for name in names {
            for dir in searchPaths {
                let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
                if fm.isExecutableFile(atPath: candidate) {
                    return true
                }
            }
        }
        return false
    }

    public func hasAppBundle(named bundleNames: [String]) -> Bool {
        let fm = FileManager.default
        for appDir in applicationDirectories {
            for bundle in bundleNames {
                let candidate = URL(fileURLWithPath: appDir).appendingPathComponent(bundle).path
                if fm.fileExists(atPath: candidate) {
                    return true
                }
            }
        }
        return false
    }
}

public protocol ModelProvider: Sendable {
    var id: ProviderID { get }
    var displayName: String { get }
    var runningProcessNames: [String] { get }

    func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot]
    func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus
    func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel]
}

/// Lightweight metadata sniffer that extracts quantization, format, parameter size, and architecture
/// from filenames and small JSON config files without loading large weight files into memory.
public enum MetadataSniffer {
    private static let quantPatterns: [(pattern: String, label: String)] = [
        ("q2_k", "Q2_K"), ("q3_k_s", "Q3_K_S"), ("q3_k_m", "Q3_K_M"), ("q3_k_l", "Q3_K_L"),
        ("q4_k_s", "Q4_K_S"), ("q4_k_m", "Q4_K_M"), ("q4_0", "Q4_0"), ("q4_1", "Q4_1"),
        ("q5_k_s", "Q5_K_S"), ("q5_k_m", "Q5_K_M"), ("q5_0", "Q5_0"), ("q5_1", "Q5_1"),
        ("q6_k", "Q6_K"), ("q8_0", "Q8_0"), ("iq4_xs", "IQ4_XS"), ("iq3_xxs", "IQ3_XXS"),
        ("bf16", "BF16"), ("fp16", "FP16"), ("fp8", "FP8"), ("f16", "FP16"), ("f32", "FP32"),
        ("mxfp4", "MXFP4"), ("8bit", "8-bit"), ("6bit", "6-bit"), ("4bit", "4-bit"), ("3bit", "3-bit"), ("2bit", "2-bit"),
        ("8-bit", "8-bit"), ("6-bit", "6-bit"), ("4-bit", "4-bit"), ("3-bit", "3-bit")
    ]

    /// `directoryURL` is the folder to look for `config.json` in, and where relative paths start. `shardFiles` are the files to
    /// count shards in, if those aren't `files`.
    public static func sniff(
        name: String,
        files: [ModelFileRecord],
        directoryURL: URL? = nil,
        shardFiles: [ModelFileRecord]? = nil,
        defaultCategory: String? = nil,
        hostName: String? = nil
    ) -> ModelMetadata {
        var meta = ModelMetadata(category: defaultCategory, sourceHost: hostName)

        let weightFileNames = files
            .map { URL(fileURLWithPath: $0.relativePath).lastPathComponent }
            .filter { isModelWeightFile($0) }
        let combinedWeightNames = ([name] + weightFileNames)
            .joined(separator: " ")
            .lowercased()

        // Format detection
        let extensions = Set(files.map { URL(fileURLWithPath: $0.relativePath).pathExtension.lowercased() })
        if extensions.contains("gguf") {
            meta.format = "GGUF"
        } else if extensions.contains("safetensors") {
            meta.format = combinedWeightNames.contains("mlx") ? "MLX SafeTensors" : "SafeTensors"
        } else if extensions.contains("ckpt") {
            meta.format = "Checkpoint"
        } else if extensions.contains("onnx") {
            meta.format = "ONNX"
        } else if extensions.contains("pt") || extensions.contains("pth") {
            meta.format = "PyTorch"
        } else if extensions.contains("bin") {
            meta.format = "Binary Weights"
        }

        // Quantization detection from model name and weight filenames only (never non-weight notes like .txt)
        for (pattern, label) in quantPatterns {
            if combinedWeightNames.contains(pattern) {
                meta.quantization = label
                break
            }
        }

        // Parameter count regex (e.g. 70b, 32B, 8B, 7b, 1.5b, 0.5b, 8x7b, 235b)
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^a-z0-9])(\d+(?:\.\d+)?(?:x\d+(?:\.\d+)?)?[bm])(?:$|[^a-z0-9])"#, options: .caseInsensitive) {
            let ns = name as NSString
            if let match = regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges > 1 {
                let raw = ns.substring(with: match.range(at: 1)).uppercased()
                if raw.hasSuffix("B") || raw.hasSuffix("M") {
                    meta.parameterCount = raw
                }
            }
        }

        meta.shardCount = shardCount(of: shardFiles ?? files, in: directoryURL)

        // Read config.json if available and tiny (< 1 MB)
        if let dir = directoryURL {
            let configURL = findConfigJSON(in: dir, files: files)
            if let configURL,
               let attrs = try? configURL.resourceValues(forKeys: [.fileSizeKey]),
               (attrs.fileSize ?? 0) < 1_048_576,
               let data = try? Data(contentsOf: configURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let modelType = json["model_type"] as? String {
                    meta.architecture = modelType
                } else if let archs = json["architectures"] as? [String], let first = archs.first {
                    meta.architecture = first
                }
                if meta.quantization == nil, let quant = json["quantization"] as? [String: Any],
                   let bits = quant["bits"] as? Int {
                    meta.quantization = "\(bits)-bit"
                } else if meta.quantization == nil, let quant = json["quantization_config"] as? [String: Any],
                          let bits = quant["bits"] as? Int {
                    meta.quantization = "\(bits)-bit"
                }
            }
        }

        return meta
    }

    /// The largest number of files that the weights of one component are split into, or nil if none are split. A repo can have
    /// several components and revisions, each with an index, with numbered names (`<prefix>-00001-of-0000N.<ext>`), or with both.
    /// Files with different prefixes or totals, or in different folders, are never added up. `folderURL` is where relative paths
    /// start.
    private static func shardCount(of files: [ModelFileRecord], in folderURL: URL?) -> Int? {
        var counts: [Int] = []

        // Revisions can link to the same index, which is read only once.
        var readIndexes: Set<FileIdentity> = []
        for file in files {
            // Also with a variant, such as `model.safetensors.index.fp16.json`.
            guard file.relativePath.range(
                    of: #"\.(safetensors|bin)\.index(\.[^./]+)?\.json\z"#, options: [.regularExpression, .caseInsensitive]
                  ) != nil,
                  let indexURL = file.absolutePath.map({ PathHelpers.url(ofItemAt: $0) })
                    ?? folderURL.map({ PathHelpers.openableURL($0.appendingPathComponent(file.relativePath)) }),
                  let status = try? fileStatus(indexURL.path, followLinks: true),
                  !readIndexes.contains(FileIdentity(status)),
                  let data = try? Data(contentsOf: indexURL) else { continue }
            // Only now, because another link may still work if this one is removed meanwhile.
            readIndexes.insert(FileIdentity(status))
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let weightMap = json["weight_map"] as? [String: String] else { continue }
            counts.append(fileCount(ofNames: weightMap.values, in: (indexURL.path as NSString).deletingLastPathComponent))
        }

        if let splitRegex = try? NSRegularExpression(pattern: #"^(.+)-([0-9]{5})-of-([0-9]{5})\.(safetensors|gguf|bin)$"#, options: .caseInsensitive) {
            var groups: [Data: Int] = [:] // By folder, prefix, total and extension, in UTF-8.
            for file in files {
                let baseName = URL(fileURLWithPath: file.relativePath).lastPathComponent
                let ns = baseName as NSString
                if let match = splitRegex.firstMatch(in: baseName, range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges >= 5,
                   // Not a leftover such as `-00003-of-00002`.
                   let number = Int(ns.substring(with: match.range(at: 2))), let total = Int(ns.substring(with: match.range(at: 3))),
                   number >= 1, number <= total {
                    let folder = (file.relativePath as NSString).deletingLastPathComponent
                    let prefix = ns.substring(with: match.range(at: 1))
                    let ext = ns.substring(with: match.range(at: 4)).lowercased()
                    groups[Data("\(folder)/\(prefix)-of-\(total).\(ext)".utf8), default: 0] += 1
                }
            }
            counts += groups.values
        }

        return counts.max().flatMap { $0 > 1 ? $0 : nil }
    }

    /// How many files in `folder` an index means by `names`, which can have one file in several ways, such as `a` and `./a`.
    /// `place` is a parameter so that tests don't need a network share.
    static func fileCount(
        ofNames names: some Sequence<String>, in folder: String, place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
    ) -> Int {
        // An index has a name for each tensor, so there are far fewer different ones. In UTF-8, to keep each encoding.
        let differentNames = Set(names.lazy.map { Data($0.utf8) }).map { String(decoding: $0, as: UTF8.self) }
        let paths = Set(differentNames.compactMap { name -> Data? in
            // Otherwise it is a folder.
            guard let last = PathHelpers.components(name).last, last != ".", last != ".." else { return nil }
            // With the folder, because a name can start with `..`.
            return Data(("/" + PathHelpers.componentsResolvedByName("\(folder)/\(name)").joined(separator: "/")).utf8)
        }).map { String(decoding: $0, as: UTF8.self) }
        // Paths that are equal as strings differ only in how an accent is encoded. Most volumes have one file for all of those.
        return Dictionary(grouping: paths, by: { $0 }).values.reduce(0) { count, encodings in
            count + (encodings.count == 1 ? 1 : Set(encodings.map(place)).count)
        }
    }

    private static func findConfigJSON(in directory: URL, files: [ModelFileRecord]) -> URL? {
        let direct = PathHelpers.url(ofItemAt: directory.appendingPathComponent("config.json").path)
        if (try? fileStatus(direct.path, followLinks: true)) != nil {
            return direct
        }
        if let match = files.first(where: { URL(fileURLWithPath: $0.relativePath).lastPathComponent == "config.json" }),
           let abs = match.absolutePath {
            return PathHelpers.url(ofItemAt: abs)
        }
        return nil
    }
}

/// Orchestrates all built-in and custom model providers, deduplicates overlapping roots,
/// and computes shared-blob reference counts.
public final class ProviderRegistry: Sendable {
    public let providers: [any ModelProvider]

    public init(providers: [any ModelProvider] = ProviderRegistry.defaultProviders()) {
        self.providers = providers
    }

    public static func defaultProviders() -> [any ModelProvider] {
        [
            HuggingFaceProvider(),
            OllamaProvider(),
            OMLXProvider(),
            ComfyUIProvider(),
            MTPLXProvider(),
            LMStudioProvider(),
            LlamaCppProvider(),
            WhisperProvider(),
            PyTorchProvider(),
            JanProvider(),
            GPT4AllProvider(),
            DrawThingsProvider(),
            DiffusionBeeProvider()
        ]
    }

    public func provider(for id: ProviderID) -> (any ModelProvider)? {
        providers.first { $0.id == id }
    }

    public func scanAll(
        env: ProviderEnvironment = ProviderEnvironment(),
        customFolders: [String] = [],
        includeStrayScanIn: [String] = []
    ) async -> ScanResult {
        var env = env
        let unopenedFolders = UnopenedFolders()
        env.unopenedFolders = unopenedFolders
        var installStatuses: [ProviderID: AppInstallStatus] = [:]
        var rawRoots: [DiscoveredRoot] = []
        var warnings: [SafetyWarning] = []

        for provider in providers {
            let status = await provider.detectInstallStatus(env: env)
            installStatuses[provider.id] = status
            let roots = await provider.discoverRoots(env: env)
            rawRoots.append(contentsOf: roots)
        }

        // Add user custom folders
        let customProvider = CustomFolderProvider(folders: customFolders)
        let customRoots = await customProvider.discoverRoots(env: env)
        rawRoots.append(contentsOf: customRoots)
        for (path, error) in customProvider.missingFolders(env: env) {
            warnings.append(Self.couldNotScan(CustomFolderProvider.label(of: path), at: path, error))
            unopenedFolders.markReported(URL(fileURLWithPath: path))
        }

        // Deduplicate roots pointing to the same canonical path; keep highest-specificity provider as owner
        // and track secondary providers that also reference the same directory.
        var groupedByFolder: [LocationFolder: [DiscoveredRoot]] = [:]
        for root in rawRoots {
            groupedByFolder[LocationFolder(canonicalPath: root.canonicalPath), default: []].append(root)
        }

        var winningRoots: [(root: DiscoveredRoot, secondaryProviders: [ProviderID])] = []
        for (_, group) in groupedByFolder {
            let sorted = group.sorted { a, b in
                if a.providerId.specificityRank != b.providerId.specificityRank {
                    return a.providerId.specificityRank < b.providerId.specificityRank
                }
                return a.path < b.path
            }
            guard let winner = sorted.first else { continue }
            let secondaries = Array(Set(sorted.dropFirst().map(\.providerId).filter { $0 != winner.providerId }))
                .sorted { $0.rawValue < $1.rawValue }
            winningRoots.append((winner, secondaries))
        }

        // Scan each winning root
        var allModels: [LocalModel] = []
        var scannedRoots: [DiscoveredRoot] = []
        var claimedCanonicalPaths: [String] = []
        // By the root's path in UTF-8, because two locations can have paths that are equal as strings but not as bytes.
        var storeHolders: [Data: HuggingFaceSharedBlobStore.StoreHolders] = [:]
        var ollamaRefCounts: [Data: [String: Int]] = [:]

        for entry in winningRoots.sorted(by: { $0.root.providerId.specificityRank < $1.root.providerId.specificityRank }) {
            let root = entry.root
            claimedCanonicalPaths.append(root.canonicalPath)

            let providerObj: any ModelProvider
            if root.providerId == .custom {
                providerObj = customProvider
            } else if let found = provider(for: root.providerId) {
                providerObj = found
            } else {
                continue
            }

            let status = installStatuses[root.providerId] ?? .unknown
            do {
                var scanned: [LocalModel]
                if let huggingFace = providerObj as? HuggingFaceProvider {
                    let holders = HuggingFaceSharedBlobStore.StoreHolders(hubURL: PathHelpers.url(ofItemAt: root.path))
                    storeHolders[Data(root.path.utf8)] = holders
                    scanned = try huggingFace.scan(root: root, env: env, installStatus: status, holders: holders)
                } else if let ollama = providerObj as? OllamaProvider {
                    let result = ollama.scanCountingBlobs(root: root, env: env, installStatus: status)
                    scanned = result.models
                    switch result.blobRefCounts {
                    case .success(let counts):
                        ollamaRefCounts[Data(root.path.utf8)] = counts
                    case .failure(let error):
                        let detail = "\(MessageText.message(of: error)) A model there might need any of the Ollama files stored with it, so none of those count as reclaimable. To fix this, repair or delete what can't be read."
                        // Folders with the same `blobs` have the same problem.
                        if !warnings.contains(where: { $0.detail == detail }) {
                            warnings.append(SafetyWarning(severity: .warning, title: "Not every Ollama model can be read", detail: detail))
                        }
                    }
                } else {
                    scanned = try await providerObj.scan(root: root, env: env, installStatus: status)
                }
                if !entry.secondaryProviders.isEmpty {
                    for idx in scanned.indices {
                        scanned[idx].secondaryProviders = entry.secondaryProviders
                    }
                }
                allModels.append(contentsOf: scanned)
                scannedRoots.append(root)
            } catch {
                warnings.append(Self.couldNotScan(root.label, at: root.path, error))
                unopenedFolders.markReported(PathHelpers.url(ofItemAt: root.path))
            }
        }

        // Optional stray model scan in requested directories, skipping already-claimed roots
        if !includeStrayScanIn.isEmpty {
            // With every path that providers have too, because those can lead through links in a stray folder.
            let providerPaths = rawRoots.flatMap { [$0.path] + $0.otherPaths }
            var seenPaths: Set<Data> = [] // In UTF-8, as in `holderCounts`.
            let claimedRoots = (claimedCanonicalPaths + providerPaths).filter { seenPaths.insert(Data($0.utf8)).inserted }
            let strayScanner = StrayModelScanner(claimedRoots: claimedRoots)
            for location in PathHelpers.withoutRepeats(includeStrayScanIn.map(env.expand)) {
                do {
                    allModels.append(contentsOf: try await strayScanner.scan(directory: location, env: env))
                } catch {
                    let name = URL(fileURLWithPath: location).lastPathComponent
                    warnings.append(Self.couldNotScan("\(ProviderID.stray.displayName) (\(name))", at: location, error))
                    unopenedFolders.markReported(PathHelpers.url(ofItemAt: location))
                }
            }
        }

        // Only now, because a folder in one location can be another location, which has a warning of its own.
        if let warning = unopenedFolders.takeWarning() { warnings.append(warning) }
        warnings += unopenedFolders.takeSettingsWarnings()

        Self.findWhatIgnoresAccentEncoding(in: &allModels)

        // Sort deterministically by allocated size descending, then name
        allModels.sort {
            if $0.allocatedBytes != $1.allocatedBytes {
                return $0.allocatedBytes > $1.allocatedBytes
            }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        return ScanResult(
            models: allModels,
            roots: scannedRoots,
            installStatuses: installStatuses,
            sharedBlobRefCounts: Self.holderCounts(for: allModels, ollamaRefCounts: ollamaRefCounts, storeHolders: storeHolders),
            warnings: warnings
        )
    }

    /// Sets `ignoresAccentEncoding` of each model. `place` is there for tests.
    static func findWhatIgnoresAccentEncoding(
        in models: inout [LocalModel], place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
    ) {
        for idx in models.indices {
            let path = "\(models[idx].rootPath)/\(models[idx].relativePath)"
            models[idx].ignoresAccentEncoding = PathHelpers.ignoresAccentEncoding(at: path, place: place)
        }
        // A share that tells the encodings apart can also have both as hard links to one file. Those can't be told from one item
        // that has both names, but a scan lists them as two models, and each can have its own archive.
        for sameIfIgnored in Dictionary(grouping: models.indices.filter({ models[$0].ignoresAccentEncoding }), by: { models[$0].id }).values
        where Set(sameIfIgnored.map { Data(models[$0].id.utf8) }).count > 1 {
            for idx in sameIfIgnored { models[idx].ignoresAccentEncoding = false }
        }
    }

    private static func couldNotScan(_ label: String, at path: String, _ error: any Error) -> SafetyWarning {
        SafetyWarning(
            severity: .warning,
            title: "Could not scan \(MessageText.singleLine(label))",
            detail: "\(MessageText.singleLine(path)): \(MessageText.message(of: error))"
        )
    }

    /// Stands for the models that use an Ollama blob if they can't be counted: more than any selection has. It isn't `Int.max`,
    /// because the blob still goes with a selected folder that holds all of its names.
    private static let unknownUserCount = Int(Int32.max)

    /// How many models and other hard links keep each shared file of `models` on disk, keyed like
    /// `ScanResult.sharedBlobRefCounts`. `Int.max` when that can't be established. For each name of a file in a shared store,
    /// this also has how many of those are models that use the file by that name, under `storeNameKey`.
    ///
    /// `ollamaRefCounts` says how many models use each Ollama blob, by models folder and then by blob name in lower
    /// case, including the models in other folders with the same `blobs`. A blob that is missing from its folder's counts has
    /// no users. If a folder is missing, its blobs count as having `unknownUserCount`.
    /// `storeHolders` is what the scan found in each Hugging Face hub folder. A hub folder that isn't in it is read now.
    /// Both have the folders by `LocalModel.rootPath` in UTF-8.
    static func holderCounts(
        for models: [LocalModel],
        ollamaRefCounts: [Data: [String: Int]],
        storeHolders: [Data: HuggingFaceSharedBlobStore.StoreHolders] = [:]
    ) -> [String: Int] {
        var counts: [String: Int] = [:]
        var countedPaths: Set<Data> = [] // In UTF-8, as in `computeBatchReclaimableBytes`.
        var countedStorePaths: Set<Data> = []
        var storeHolders = storeHolders
        // By file and hub folder, the names of the file in Hugging Face's shared store. Whoever uses it counts for each.
        var hubNames: [String: [Data: Set<Data>]] = [:]
        for model in models {
            let root = Data(model.rootPath.utf8)
            for file in model.files where model.mayShare(file) {
                guard let path = file.absolutePath, let key = file.sharedBlobKey else { continue }
                // A folder around a shared store lists the files in it as its own, so it can't tell who uses them. The models
                // that use the store can, whichever comes first.
                let isInStore = model.isInSharedStore(file)
                let isNewPath = countedPaths.insert(Data(path.utf8)).inserted
                guard isInStore ? countedStorePaths.insert(Data(path.utf8)).inserted : isNewPath else { continue }
                guard counts[key] != .max, let info = try? fileStatus(path, followLinks: false) else {
                    counts[key] = .max
                    continue
                }
                // Every name of the file holds it, except that a name in a shared store stands for the models that use it
                // there.
                let names = Int(info.st_nlink)
                var holders = names
                if isInStore {
                    let url = PathHelpers.url(ofItemAt: path)
                    if model.providerId == .huggingFace {
                        let ofHub = storeHolders[root]
                            ?? HuggingFaceSharedBlobStore.StoreHolders(hubURL: PathHelpers.url(ofItemAt: model.rootPath))
                        storeHolders[root] = ofHub
                        holders = ofHub.count(of: url)
                        hubNames[key, default: [:]][root, default: []].insert(Data(path.utf8))
                    } else {
                        let users = ollamaRefCounts[root].map { $0[url.lastPathComponent.lowercased()] ?? 0 }
                        holders = names - 1 + (users ?? unknownUserCount)
                    }
                    if holders != .max { counts[storeNameKey(Data(path.utf8), ofFile: key)] = holders - (names - 1) }
                }
                counts[key] = holders == .max ? .max : (counts[key] ?? names) + holders - names
            }
        }

        // `computeBatchReclaimableBytes` counts unlisted names, and models that use a file in a shared store, as they were in
        // the scan. Make up for those that are gone.
        func addGoneHolder(of key: String) {
            if let count = counts[key], count != .max { counts[key] = count + 1 }
        }
        for (key, names) in models.flatMap(\.unlistedHardLinks) {
            for name in names where countedPaths.insert(Data(name.utf8)).inserted {
                if PathHelpers.hardLinkID(ofFileAt: PathHelpers.url(ofItemAt: name)) != key { addGoneHolder(of: key) }
            }
        }
        for model in models {
            let root = Data(model.rootPath.utf8)
            let ollamaBlobs = model.providerId == .ollama
                ? OllamaProvider.blobNames(usedBy: model) ?? [] : []
            // A model counts once for each, however many links it has to it. By file for Hugging Face, otherwise by path.
            var checked: Set<String> = []
            for file in model.files where model.mayShare(file) && model.isInSharedStore(file) {
                guard let path = file.absolutePath, let key = file.sharedBlobKey,
                      checked.insert(model.providerId == .huggingFace ? key : path).inserted else { continue }
                let url = PathHelpers.url(ofItemAt: path)
                let isUsed = model.providerId == .ollama
                    ? ollamaBlobs.contains(url.lastPathComponent)
                    : storeHolders[root]?.isUsed(url, byRepoAt: model.huggingFaceRepoEntryURL) ?? true
                if !isUsed {
                    for name in hubNames[key]?[root] ?? [Data(path.utf8)] {
                        addGoneHolder(of: key)
                        addGoneHolder(of: storeNameKey(name, ofFile: key))
                    }
                }
            }
        }
        return counts
    }

    /// What `ScanResult.sharedBlobRefCounts` lists the models under that use a file by one name in a shared store. `name` is
    /// its path in UTF-8, and `key` is the file's own key there.
    static func storeNameKey(_ name: Data, ofFile key: String) -> String {
        // Can't be the key of a file, which starts with "/" or a digit. In Base64, because names can be equal as strings but
        // not as bytes.
        "name:\(name.base64EncodedString()):\(key)"
    }

    /// Computes exact reclaimable bytes for a batch of selected models (crucial when several Ollama tags or
    /// Hugging Face repos share blobs, when folders hold hard links to the same file, or when one scanned folder is inside
    /// another). Files in `keptBlobPaths` stay whatever their reference count.
    ///
    /// `sharedBlobRefCounts` is keyed like `ScanResult.sharedBlobRefCounts`. A file it doesn't list counts as used only
    /// by the selection.
    public static func computeBatchReclaimableBytes(
        selected: [LocalModel],
        sharedBlobRefCounts: [String: Int],
        keptBlobPaths: Set<String> = []
    ) -> (reclaimableBytes: Int64, remainingSharedBytes: Int64) {
        var reclaimable: Int64 = 0
        var stillShared: Int64 = 0

        // What holds each shared file in the selection, as paths in UTF-8. The keys are those of
        // `ScanResult.sharedBlobRefCounts`, also in UTF-8. Some volumes can hold two names that are equal as strings but not as
        // bytes. The counts of two such files are added up there, so a file may seem to be needed still, but never the reverse.
        var selectedHolders: [Data: SelectedHolders] = [:]
        var blobAllocatedSize: [Data: Int64] = [:]
        var keptBlobs = Set<String>()

        // The disk space of each file whose only name goes with a selected model, by path in UTF-8. Folders that overlap can
        // list one file in several models.
        var removedFiles: [Data: Int64] = [:]

        for model in selected {
            reclaimable += model.allocatedBytes
            for file in model.files {
                guard let path = file.absolutePath, let key = file.sharedBlobKey else { continue }
                reclaimable -= file.allocatedBytes
                let isKept = keptBlobPaths.contains(path)
                guard model.mayShare(file) || isKept else {
                    let name = Data(path.utf8)
                    removedFiles[name] = max(removedFiles[name] ?? 0, file.allocatedBytes)
                    continue
                }
                if isKept { keptBlobs.insert(key) }
                let fileKey = Data(key.utf8)
                blobAllocatedSize[fileKey] = max(blobAllocatedSize[fileKey] ?? 0, file.allocatedBytes)
                if model.isInSharedStore(file) {
                    // The model, once for each name in the store, however many links it has to that name. The name goes with
                    // the last model that uses it.
                    let name = Data(path.utf8)
                    let user = Data((model.providerId == .huggingFace ? model.huggingFaceRepoEntryURL.path : model.fullPath).utf8)
                    selectedHolders[fileKey, default: SelectedHolders()].storeUsers[name, default: []].insert(user)
                    if model.providerId == .huggingFace {
                        selectedHolders[fileKey]?.namesByHub[Data(model.rootPath.utf8), default: [:]][user, default: []].insert(name)
                    }
                } else {
                    // By path, because folders that overlap can list one name in two models.
                    selectedHolders[fileKey, default: SelectedHolders()].names.insert(Data(path.utf8))
                }
            }
            for (key, names) in model.unlistedHardLinks {
                selectedHolders[Data(key.utf8), default: SelectedHolders()].names.formUnion(names.map { Data($0.utf8) })
            }
        }

        reclaimable += removedFiles.values.reduce(0, +)
        // A file may be shared in one model, such as an Ollama blob, and be removed with the folder of another.
        for (fileKey, holders) in selectedHolders where removedFiles[fileKey] == nil {
            let key = String(decoding: fileKey, as: UTF8.self)
            let totalRefs = sharedBlobRefCounts[key] ?? 0
            let size = blobAllocatedSize[fileKey] ?? 0
            if totalRefs != .max && holders.count(of: key, in: sharedBlobRefCounts) >= totalRefs && !keptBlobs.contains(key) {
                reclaimable += size
            } else {
                stillShared += size
            }
        }

        return (reclaimable, stillShared)
    }

    /// What holds one file in a selection of models. Paths are in UTF-8.
    private struct SelectedHolders {
        /// Names of the file that go with the folder they are in, even if that is a shared store.
        var names: Set<Data> = []
        /// The models that use the file by a name in a shared store, by that name.
        var storeUsers: [Data: Set<Data>] = [:]
        /// By hub folder and Hugging Face repo, the names in `storeUsers` that the repo uses.
        var namesByHub: [Data: [Data: Set<Data>]] = [:]

        /// How many of the holders that `refCounts` has for the file go with the selection.
        func count(of key: String, in refCounts: [String: Int]) -> Int {
            // A name in a shared store that goes with its folder is gone for every model that uses it, selected or not. Those
            // models hold the file by that one name, so they don't count again.
            let byName = names.reduce(0) { $0 + (refCounts[storeNameKey($1, ofFile: key)] ?? 1) }
            let byUser = storeUsers.reduce(byName) { names.contains($1.key) ? $0 : $0 + $1.value.count }
            // Cleanup of a repo keeps the file, by all its names, while another repo in the hub uses any of them. So
            // `refCounts` has each repo for every name. The last repo removes only the names it uses itself, so the others
            // count for every name only if one repo can remove them all. `archiveOrder` puts that one last.
            return namesByHub.values.reduce(byUser) { count, namesByRepo in
                let all = namesByRepo.values.reduce(into: Set<Data>()) { $0.formUnion($1) }
                guard namesByRepo.values.contains(all) else { return count }
                let remaining = all.subtracting(names) // `byName` has every user of the others.
                return namesByRepo.values.reduce(count) { $0 + remaining.subtracting($1).count }
            }
        }
    }
}
