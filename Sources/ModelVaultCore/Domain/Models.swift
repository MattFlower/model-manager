import Foundation

public enum ProviderID: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case huggingFace = "huggingface"
    case ollama = "ollama"
    case omlx = "omlx"
    case comfyUI = "comfyui"
    case mtplx = "mtplx"
    case lmStudio = "lmstudio"
    case llamaCpp = "llamacpp"
    case whisper = "whisper"
    case pytorch = "pytorch"
    case jan = "jan"
    case gpt4All = "gpt4all"
    case drawThings = "drawthings"
    case diffusionBee = "diffusionbee"
    case custom = "custom"
    case stray = "stray"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .huggingFace: return "Hugging Face"
        case .ollama: return "Ollama"
        case .omlx: return "oMLX"
        case .comfyUI: return "ComfyUI"
        case .mtplx: return "MTPLX"
        case .lmStudio: return "LM Studio"
        case .llamaCpp: return "llama.cpp"
        case .whisper: return "Whisper"
        case .pytorch: return "PyTorch"
        case .jan: return "Jan"
        case .gpt4All: return "GPT4All"
        case .drawThings: return "Draw Things"
        case .diffusionBee: return "DiffusionBee"
        case .custom: return "Custom Folder"
        case .stray: return "Stray Models"
        }
    }

    public var systemImage: String {
        switch self {
        case .huggingFace: return "face.smiling"
        case .ollama: return "terminal"
        case .omlx: return "cpu"
        case .comfyUI: return "photo.stack"
        case .mtplx: return "bolt.horizontal"
        case .lmStudio: return "desktopcomputer"
        case .llamaCpp: return "chevron.left.forwardslash.chevron.right"
        case .whisper: return "waveform"
        case .pytorch: return "flame"
        case .jan: return "bubble.left.and.bubble.right"
        case .gpt4All: return "sparkles"
        case .drawThings: return "paintbrush"
        case .diffusionBee: return "wand.and.stars"
        case .custom: return "folder"
        case .stray: return "magnifyingglass.circle"
        }
    }

    /// Lower value = higher specificity when deduplicating overlapping roots.
    public var specificityRank: Int {
        switch self {
        case .ollama: return 10
        case .huggingFace: return 20
        case .omlx: return 30
        case .mtplx: return 35
        case .comfyUI: return 40
        case .lmStudio: return 45
        case .llamaCpp: return 50
        case .drawThings: return 55
        case .diffusionBee: return 56
        case .jan: return 57
        case .gpt4All: return 58
        case .whisper: return 60
        case .pytorch: return 65
        case .custom: return 80
        case .stray: return 90
        }
    }
}

public enum AppInstallStatus: String, Codable, Sendable, Hashable {
    case installed
    case notInstalled
    case unknown
}

public enum StorageState: String, Codable, Sendable, Hashable {
    case localOnly
    case archivedOnly
    case both
    case transferring

    public var label: String {
        switch self {
        case .localOnly: return "On Mac"
        case .archivedOnly: return "Archived"
        case .both: return "On Mac + Archived"
        case .transferring: return "Transferring"
        }
    }
}

public struct DiscoveredRoot: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(providerId.rawValue):\(canonicalPath)" }
    public let providerId: ProviderID
    public let path: String
    public let canonicalPath: String
    /// The provider's other paths that lead to the same folder. It is scanned only by `path`, but these must keep working too.
    public let otherPaths: [String]
    public let label: String
    public let source: String // e.g., "default", "env:HF_HOME", "config:settings.json", "user"
    public let isCustom: Bool

    public init(
        providerId: ProviderID,
        path: String,
        canonicalPath: String? = nil,
        otherPaths: [String] = [],
        label: String,
        source: String,
        isCustom: Bool = false
    ) {
        self.providerId = providerId
        self.path = path
        self.canonicalPath = canonicalPath ?? URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        self.otherPaths = otherPaths
        self.label = label
        self.source = source
        self.isCustom = isCustom
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        providerId = try fields.decode(ProviderID.self, forKey: .providerId)
        path = try fields.decode(String.self, forKey: .path)
        canonicalPath = try fields.decode(String.self, forKey: .canonicalPath)
        // Roots that were encoded before MM-78 don't have it.
        otherPaths = try fields.decodeIfPresent([String].self, forKey: .otherPaths) ?? []
        label = try fields.decode(String.self, forKey: .label)
        source = try fields.decode(String.self, forKey: .source)
        isCustom = try fields.decode(Bool.self, forKey: .isCustom)
    }
}

public struct ModelFileRecord: Codable, Sendable, Hashable {
    /// Relative path inside the model's payload root (or provider root for Ollama).
    public let relativePath: String
    public let absolutePath: String?
    public let sizeBytes: Int64
    public let allocatedBytes: Int64
    public fileprivate(set) var sha256: String?
    public let modifiedAt: Date?
    public let accessedAt: Date?
    public let isSharedBlob: Bool
    /// The same for every hard link to one file, so that they can be told to share disk space. Set only in scans, for
    /// files with several hard links.
    public let hardLinkID: String?

    /// What `ScanResult.sharedBlobRefCounts` lists a shared file under.
    var sharedBlobKey: String? { hardLinkID ?? absolutePath }

    public init(
        relativePath: String,
        absolutePath: String? = nil,
        sizeBytes: Int64,
        allocatedBytes: Int64? = nil,
        sha256: String? = nil,
        modifiedAt: Date? = nil,
        accessedAt: Date? = nil,
        isSharedBlob: Bool = false,
        hardLinkID: String? = nil
    ) {
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.sizeBytes = sizeBytes
        self.allocatedBytes = allocatedBytes ?? sizeBytes
        self.sha256 = sha256
        self.modifiedAt = modifiedAt
        self.accessedAt = accessedAt
        self.isSharedBlob = isSharedBlob
        self.hardLinkID = hardLinkID
    }
}

public struct SymlinkRecord: Codable, Sendable, Hashable {
    public let linkPath: String
    public let target: String

    public init(linkPath: String, target: String) {
        self.linkPath = linkPath
        self.target = target
    }
}

public struct ModelMetadata: Codable, Sendable, Hashable {
    public var format: String?          // e.g. "GGUF", "SafeTensors", "MLX", "Ollama"
    public var quantization: String?    // e.g. "Q4_K_M", "4-bit", "FP16"
    public var parameterCount: String?  // e.g. "70B", "8B"
    public var architecture: String?    // e.g. "llama", "qwen2", "flux"
    public var category: String?        // e.g. "Checkpoints", "LoRA", "VAE", "LLM"
    public var shardCount: Int?
    public var sourceHost: String?
    public var ollamaManifestRelativePath: String?
    public var extraTags: [String]

    public init(
        format: String? = nil,
        quantization: String? = nil,
        parameterCount: String? = nil,
        architecture: String? = nil,
        category: String? = nil,
        shardCount: Int? = nil,
        sourceHost: String? = nil,
        ollamaManifestRelativePath: String? = nil,
        extraTags: [String] = []
    ) {
        self.format = format
        self.quantization = quantization
        self.parameterCount = parameterCount
        self.architecture = architecture
        self.category = category
        self.shardCount = shardCount
        self.sourceHost = sourceHost
        self.ollamaManifestRelativePath = ollamaManifestRelativePath
        self.extraTags = extraTags
    }
}

public struct SafetyWarning: Codable, Sendable, Hashable, Identifiable {
    public enum Severity: String, Codable, Sendable, Hashable {
        case info
        case warning
        /// The model that the warning names can't be transferred, but others in the same selection can.
        case blockingModel
        case blocking
    }

    public let id: String
    public let severity: Severity
    public let title: String
    public let detail: String

    /// For places that show a warning as plain text.
    public var text: String { "\(title). \(detail)" }

    public init(id: String = UUID().uuidString, severity: Severity, title: String, detail: String) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

/// Can't be decoded, because the ID always has to come from `makeID`.
public struct LocalModel: Encodable, Sendable, Hashable, Identifiable {
    /// Deterministic key across rescans, made by `makeID`. Archiving a model again replaces the archives with the same one, so
    /// it can't be set to anything else.
    public let id: String
    public let providerId: ProviderID
    public let displayName: String
    public let rootPath: String
    public let relativePath: String
    public let fullPath: String
    public let totalBytes: Int64
    public let allocatedBytes: Int64
    /// Bytes exclusively reclaimable if this model alone is removed locally.
    public var reclaimableBytes: Int64
    public let sharedBytes: Int64
    public let fileCount: Int
    public let files: [ModelFileRecord]
    public let symlinks: [SymlinkRecord]
    /// Paths in the model's folder that aren't in `files`, such as `._` files, but are hard links to a file that may be in
    /// `files` of this or another model. By `ModelFileRecord.hardLinkID`.
    public let unlistedHardLinks: [String: [String]]
    public let ollamaBlobDigests: [String]
    /// For an Ollama model, the other places where Ollama may keep models, even if there was nothing in the scan. Models there
    /// may use the same files.
    public let otherOllamaFolders: [OtherOllamaFolder]
    public let modifiedAt: Date?
    public let accessedAt: Date?
    public var metadata: ModelMetadata
    public var installStatus: AppInstallStatus
    public var secondaryProviders: [ProviderID]
    public var hasIncompleteFiles: Bool
    /// True for tiny cache entries (e.g. Hugging Face metadata/config/.no_exist stubs) that contain no actual model weights.
    public var isMetadataStub: Bool
    /// Whether the path in `id` leads to this model however its accents are encoded, so that an archive whose path differs only
    /// in that is of this model too: see `PathHelpers.ignoresAccentEncoding`. Only `ProviderRegistry.scanAll` sets it, because
    /// that takes a look at the disk.
    var ignoresAccentEncoding = false

    /// For a Hugging Face model, the hub folder as `FileManager` spelled it during the scan (following any link on `rootPath`),
    /// kept so `isInSharedStore` and `huggingFaceRepoEntryURL` don't depend on the disk after the scan.
    let huggingFaceHubPath: String?

    private enum CodingKeys: String, CodingKey {
        case id, providerId, displayName, rootPath, relativePath, fullPath, totalBytes, allocatedBytes
        case reclaimableBytes, sharedBytes, fileCount, files, symlinks, unlistedHardLinks
        case ollamaBlobDigests, otherOllamaFolders, modifiedAt, accessedAt, metadata, installStatus
        case secondaryProviders, hasIncompleteFiles, isMetadataStub
    }

    public var isOrphaned: Bool {
        installStatus == .notInstalled || providerId == .stray
    }

    public init(
        providerId: ProviderID,
        displayName: String,
        rootPath: String,
        relativePath: String,
        fullPath: String,
        totalBytes: Int64,
        allocatedBytes: Int64,
        reclaimableBytes: Int64? = nil,
        sharedBytes: Int64? = nil,
        fileCount: Int,
        files: [ModelFileRecord],
        symlinks: [SymlinkRecord] = [],
        unlistedHardLinks: [String: [String]] = [:],
        ollamaBlobDigests: [String] = [],
        otherOllamaFolders: [OtherOllamaFolder] = [],
        modifiedAt: Date? = nil,
        accessedAt: Date? = nil,
        metadata: ModelMetadata = ModelMetadata(),
        installStatus: AppInstallStatus = .unknown,
        secondaryProviders: [ProviderID] = [],
        hasIncompleteFiles: Bool = false,
        isMetadataStub: Bool = false,
        huggingFaceHubPath: String? = nil
    ) {
        self.id = Self.makeID(
            providerId: providerId, abbreviatedRoot: PathHelpers.abbreviateHome(rootPath), relativePath: relativePath
        )
        self.providerId = providerId
        self.displayName = displayName
        self.rootPath = rootPath
        self.relativePath = relativePath
        self.fullPath = fullPath
        self.totalBytes = totalBytes
        self.allocatedBytes = allocatedBytes
        let sharedBytes = sharedBytes ?? files.filter(\.isSharedBlob).reduce(0) { $0 + $1.allocatedBytes }
        self.reclaimableBytes = reclaimableBytes ?? allocatedBytes - sharedBytes
        self.sharedBytes = sharedBytes
        self.fileCount = fileCount
        self.files = files
        self.symlinks = symlinks
        self.unlistedHardLinks = unlistedHardLinks
        self.ollamaBlobDigests = ollamaBlobDigests
        self.otherOllamaFolders = otherOllamaFolders
        self.modifiedAt = modifiedAt
        self.accessedAt = accessedAt
        self.metadata = metadata
        self.installStatus = installStatus
        self.secondaryProviders = secondaryProviders
        self.hasIncompleteFiles = hasIncompleteFiles
        self.isMetadataStub = isMetadataStub
        self.huggingFaceHubPath = huggingFaceHubPath
    }

    /// "<providerId>:<abbreviatedRoot>:<relativePath>", with the root escaped, so that the first colon after the provider is
    /// where it ends. Otherwise `B:C` in `/A` and `C` in `/A:B` would have the same ID. For Ollama, the path is
    /// `OllamaModelName.pathInID`.
    static func makeID(providerId: ProviderID, abbreviatedRoot: String, relativePath: String) -> String {
        let path = providerId == .ollama ? OllamaModelName.pathInID(ofManifestAt: relativePath) : relativePath
        return makeID(providerId: providerId, abbreviatedRoot: abbreviatedRoot, pathInID: path)
    }

    fileprivate static func makeID(providerId: ProviderID, abbreviatedRoot: String, pathInID path: String) -> String {
        // By scalar, because a colon and an accent after it are one character.
        let root = abbreviatedRoot.unicodeScalars.map { scalar in
            switch scalar {
            case "%": "%25"
            case ":": "%3A"
            default: String(scalar)
            }
        }.joined()
        return "\(providerId.rawValue):\(root):\(path)"
    }

    /// The manifests of an Ollama model that aren't links to a blob, relative to the models folder. The others are in
    /// `symlinks`.
    var ollamaManifestFiles: [String] {
        providerId == .ollama ? files.filter { !isInSharedStore($0) }.map(\.relativePath) : []
    }

    /// Whether something else may use `file`, so that its disk space can't be counted for this model alone. True for every
    /// Ollama file, because a model may have started to use one since the scan.
    func mayShare(_ file: ModelFileRecord) -> Bool {
        file.isSharedBlob || file.hardLinkID != nil || providerId == .ollama
    }

    /// The keys that an archive of this model can have besides its ID: see `CatalogEntry.entries`. Only the encodings that
    /// `ignoresAccentEncoding` is about, because a mixed one could still lead to something else.
    fileprivate var otherArchiveKeys: [String] {
        ignoresAccentEncoding ? [id.precomposedStringWithCanonicalMapping, id.decomposedStringWithCanonicalMapping] : []
    }

    /// The archives that archiving this model replaces: the one that `CatalogEntry.entries` lists with it, and any others with
    /// the same key. `archivesByKey` is from `ArchiveManifest.byKey`.
    func archives(in archivesByKey: [Data: [ArchiveManifest]]) -> [ArchiveManifest] {
        if let withID = archivesByKey[Data(id.utf8)] { return withID }
        func newest(_ archives: [ArchiveManifest]) -> Date { archives.map(\.archivedAt).max() ?? .distantPast }
        return otherArchiveKeys.compactMap { archivesByKey[Data($0.utf8)] }.max { newest($0) < newest($1) } ?? []
    }

    /// For a Hugging Face model, the hub folder spelled as `FileManager` spelled it in the scan. Looks only at the path, not
    /// at the disk.
    var huggingFaceHubURL: URL {
        if let huggingFaceHubPath {
            return URL(fileURLWithFileSystemRepresentation: huggingFaceHubPath, isDirectory: true, relativeTo: nil)
        }
        return URL(fileURLWithPath: fullPath).deletingLastPathComponent()
    }

    /// For a Hugging Face model, the repo's entry in the hub folder (which may be a link to `fullPath`).
    var huggingFaceRepoEntryURL: URL {
        huggingFaceHubURL.appendingPathComponent(relativePath)
    }

    /// Whether any of the model's files is in Hugging Face's shared store, where other repos and archives may need it.
    public var usesHuggingFaceSharedStore: Bool { !HuggingFaceSharedBlobStore.storeBlobs(of: self).isEmpty }

    /// Whether `file` is in a store that several models can use: Ollama's blobs folder or Hugging Face's shared store.
    /// Looks only at the path, not at the disk.
    func isInSharedStore(_ file: ModelFileRecord) -> Bool {
        switch providerId {
        case .ollama:
            return file.relativePath.hasPrefix("blobs/")
        case .huggingFace:
            return file.absolutePath.map { HuggingFaceSharedBlobStore.isStoreFile($0, hubPath: huggingFaceHubURL.path) } ?? false
        default:
            return false
        }
    }
}

public struct ArchiveManifest: Codable, Sendable, Hashable, Identifiable {
    public static let currentSchemaVersion = 1

    public var id: String { archiveId }
    public let schemaVersion: Int
    public let archiveId: String
    /// `modelKey` in the manifest file. Only older versions use it, see `makeKeyForOlderVersions`.
    private let keyForOlderVersions: String
    public let providerId: ProviderID
    public let displayName: String
    public let metadata: ModelMetadata
    /// Stored tilde-relative when under $HOME (e.g. "~/.omlx/models") for portability.
    public let originalRoot: String
    public let originalRelativePath: String
    public private(set) var archiveFolderRelativePath: String
    public let archivedAt: Date
    public let totalBytes: Int64
    public private(set) var files: [ModelFileRecord]
    public let symlinks: [SymlinkRecord]
    public let ollamaBlobDigests: [String]
    /// Whether the archived payload represents a single file (e.g. ComfyUI .safetensors) vs a directory.
    public let isSingleFile: Bool

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, archiveId, keyForOlderVersions = "modelKey", providerId, displayName, metadata, originalRoot
        case originalRelativePath, archiveFolderRelativePath, archivedAt, totalBytes, files, symlinks, ollamaBlobDigests, isSingleFile
    }

    public init(
        schemaVersion: Int = ArchiveManifest.currentSchemaVersion,
        archiveId: String,
        providerId: ProviderID,
        displayName: String,
        metadata: ModelMetadata,
        originalRoot: String,
        originalRelativePath: String,
        archiveFolderRelativePath: String,
        archivedAt: Date,
        totalBytes: Int64,
        files: [ModelFileRecord],
        symlinks: [SymlinkRecord] = [],
        ollamaBlobDigests: [String] = [],
        isSingleFile: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.archiveId = archiveId
        self.keyForOlderVersions = Self.makeKeyForOlderVersions(
            providerId: providerId, originalRoot: originalRoot, originalRelativePath: originalRelativePath
        )
        self.providerId = providerId
        self.displayName = displayName
        self.metadata = metadata
        self.originalRoot = originalRoot
        self.originalRelativePath = originalRelativePath
        self.archiveFolderRelativePath = archiveFolderRelativePath
        self.archivedAt = archivedAt
        self.totalBytes = totalBytes
        self.files = files
        self.symlinks = symlinks
        self.ollamaBlobDigests = ollamaBlobDigests
        self.isSingleFile = isSingleFile
    }

    /// Matches LocalModel.id for automatic correlation between local and archived copies.
    public var modelKey: String {
        LocalModel.makeID(providerId: providerId, abbreviatedRoot: originalRoot, relativePath: originalRelativePath)
    }

    /// Whether this archive has this ID as its key, so that archiving the model with the ID replaces it. Compares bytes, because
    /// `==` ignores how an accent is encoded, and some volumes can hold two models whose paths differ only in that.
    func isReplaced(byModelWithID id: String) -> Bool {
        modelKey.utf8.elementsEqual(id.utf8)
    }

    /// For `LocalModel.archives(in:)`. The keys are in UTF-8, as in `isReplaced`.
    static func byKey(_ archives: [ArchiveManifest]) -> [Data: [ArchiveManifest]] {
        Dictionary(grouping: archives) { Data($0.modelKey.utf8) }
    }

    /// Older versions take an archive with this key for one of the model that has the key as its ID, and delete it when they
    /// archive that model. They don't escape the root, so where there is more than one place that it could end, or something
    /// was escaped, the ID could be another model's there. The key then starts with something that no ID does, so that they
    /// list the archive separately. An Ollama model's key has the path that they would give it, for the same reason.
    private static func makeKeyForOlderVersions(
        providerId: ProviderID, originalRoot: String, originalRelativePath: String
    ) -> String {
        let path = providerId == .ollama
            ? OllamaModelName.pathInIDOfOlderVersions(ofManifestAt: originalRelativePath) : originalRelativePath
        let id = LocalModel.makeID(providerId: providerId, abbreviatedRoot: originalRoot, pathInID: path)
        let isEscaped = originalRoot.unicodeScalars.contains { $0 == "%" || $0 == ":" }
        return isEscaped || id.unicodeScalars.count { $0 == ":" } > 2 ? "v2:" + id : id
    }

    /// The names of the files in `ollama-blobs/` that this Ollama archive uses. The manifest lists them in both
    /// `ollamaBlobDigests` and `files`, and if it was edited or damaged, either list may leave some out, or name a file with
    /// a roundabout path such as `./<name>`. Only the end of a path is returned, whatever folder the path leads to.
    var ollamaBlobNames: Set<String> {
        guard providerId == .ollama else { return [] }
        return Set(ollamaBlobDigests.compactMap(Self.lastComponent)).union(archivedOllamaBlobNames)
    }

    /// The names of the files in `ollama-blobs/` that belong to this Ollama archive, so that restoring it brings them back.
    /// `ollamaBlobDigests` can also name files that the model lacked when it was archived.
    var archivedOllamaBlobNames: Set<String> {
        guard providerId == .ollama else { return [] }
        return Set(files.compactMap { Self.ollamaBlobName(atPath: $0.relativePath) })
    }

    /// The name of the file in `ollama-blobs/` for a path in the `files` of an Ollama archive. Nil for a manifest.
    static func ollamaBlobName(atPath path: String) -> String? {
        let prefix = "blobs/"
        return path.hasPrefix(prefix) ? lastComponent(of: String(path.dropFirst(prefix.count))) : nil
    }

    /// True if this Ollama archive lists no manifest, neither a file nor a link to one in `ollama-blobs/`.
    var lacksOllamaManifest: Bool {
        providerId == .ollama && symlinks.isEmpty && files.allSatisfy { $0.relativePath.hasPrefix("blobs/") }
    }

    private static func lastComponent(of path: String) -> String? {
        // By scalar, because a slash and an accent after it are one character.
        path.unicodeScalars.split(separator: "/").map(String.init).last { $0 != "." }
    }

    /// This manifest with another path for its folder, to compare manifests that may spell the same path differently.
    func withArchiveFolder(_ path: String) -> ArchiveManifest {
        var copy = self
        copy.archiveFolderRelativePath = path
        return copy
    }

    /// This manifest with the SHA-256 from `checksums` for each file that it lists without one. They are in the order of `files`,
    /// not by path, because two paths that differ only in how an accent is encoded are equal as strings.
    func addingChecksums(_ checksums: [String?]) -> ArchiveManifest {
        var copy = self
        for (index, checksum) in zip(files.indices, checksums) where files[index].sha256 == nil {
            copy.files[index].sha256 = checksum
        }
        return copy
    }

    /// True if this Hugging Face archive holds only a link to some of its files. A restored copy then works only where
    /// those files still exist. Older versions archived every repo with weights in the shared store this way.
    public var isIncomplete: Bool { !linksToUnarchivedFiles.isEmpty }

    /// The links of a Hugging Face archive that lead out of the repo folder, to files the archive doesn't hold.
    public var linksToUnarchivedFiles: [SymlinkRecord] {
        unarchivedFiles(inRoot: PathHelpers.expandTilde(originalRoot)).map(\.link)
    }

    /// True if restoring this incomplete archive and archiving it again saves the missing files. Only links from `blobs/`
    /// to the shared store, which is what Hugging Face creates, are archived as files.
    public var isFixedByArchivingAgain: Bool {
        let hubPath = PathHelpers.expandTilde(originalRoot)
        return isIncomplete && unarchivedFiles(inRoot: hubPath).allSatisfy { link, path in
            link.linkPath.hasPrefix("blobs/") && HuggingFaceSharedBlobStore.isStoreFile(path, hubPath: hubPath)
        }
    }

    /// `linksToUnarchivedFiles` with the path each link leads to when the repo folder is in `root`. The path leaves out a slash
    /// at the end of the link's target. A link to a file can't be opened with one, but cleanup must still find that file.
    func unarchivedFiles(inRoot root: String) -> [(link: SymlinkRecord, path: String)] {
        unarchivedFiles(atRepoPath: root + "/" + originalRelativePath, target: \.target) { $0.starts(with: $1) }
    }

    /// As `unarchivedFiles(inRoot:)`, but for the targets that the links get when the repo is restored there. Another repo's path
    /// can differ from this one's only in how an accent is encoded, so this looks at the disk to tell them apart.
    func unarchivedFiles(inRoot root: String, restoredTargets: RestoredLinkTargets) -> [(link: SymlinkRecord, path: String)] {
        let repoPath = PathHelpers.pathOpenedByFileManager(root + "/" + originalRelativePath)
        return unarchivedFiles(atRepoPath: repoPath, target: restoredTargets.target, isPath: Self.isPath)
    }

    private func unarchivedFiles(
        atRepoPath repoPath: String, target: (SymlinkRecord) -> String, isPath: ([Substring], _ inRepo: [Substring]) -> Bool
    ) -> [(link: SymlinkRecord, path: String)] {
        guard providerId == .huggingFace else { return [] }
        // The repo folder may not exist here, so ".." can only be resolved by name.
        let repo = PathHelpers.componentsResolvedByName(repoPath)
        return symlinks.compactMap { link in
            let target = target(link)
            let path = PathHelpers.componentsResolvedByName(
                PathHelpers.isAbsolute(target) ? target : "\(repoPath)/\(link.linkPath)/../\(target)"
            )
            return isPath(path, repo) ? nil : (link, "/" + path.joined(separator: "/"))
        }
    }

    /// Whether the path with the names `target` is that of the folder `repo` or of something in it. A name in it can encode an
    /// accent in another way than in `repo` if it leads to the same folder, as on a Mac's own disks.
    private static func isPath(_ target: [Substring], in repo: [Substring]) -> Bool {
        func place(_ names: ArraySlice<Substring>) -> PlaceIdentity? { PathHelpers.place(ofItemAt: "/" + names.joined(separator: "/")) }
        return target.starts(with: repo) && repo.indices.allSatisfy { index in
            if target[index].utf8.elementsEqual(repo[index].utf8) { return true }
            guard let targetPlace = place(target[...index]) else { return false }
            return targetPlace == place(repo[...index])
        }
    }

    /// `unarchivedFiles(inRoot:)` when restoring through a leaf symlink to `repoPath` (whose hub link stays at `aliasPaths`).
    /// An absolute link (or a relative link that leaves `repoPath`) pointing into `repoPath` or any of `aliasPaths` counts as
    /// internal only if this archive actually recreates that path; otherwise it depends on what is currently on disk and must
    /// be checked before replacing the local copy.
    func unarchivedFiles(
        atRepoPath repoPath: String, aliasPaths: [String], restoredTargets: RestoredLinkTargets
    ) -> [(link: SymlinkRecord, path: String)] {
        guard providerId == .huggingFace else { return [] }
        let repo = PathHelpers.componentsResolvedByName(repoPath)
        let repoPrefixes = [repo] + aliasPaths.map(PathHelpers.componentsResolvedByName)
        let archivedFilePaths = Set(files.map { PathHelpers.componentsResolvedByName($0.relativePath) })
        let archivedDirPaths: Set<[Substring]> = Set(archivedFilePaths.flatMap { parts in
            (1..<parts.count).map { Array(parts.prefix($0)) }
        })
        return symlinks.compactMap { link in
            let restoredTarget = restoredTargets.target(of: link)
            let isAbsolute = PathHelpers.isAbsolute(restoredTarget)
            let target = PathHelpers.componentsResolvedByName(
                isAbsolute ? restoredTarget : "\(repoPath)/\(link.linkPath)/../\(restoredTarget)"
            )
            if !isAbsolute && Self.isPath(target, in: repo) {
                return nil
            }
            for prefix in repoPrefixes where target.count > prefix.count && Self.isPath(target, in: prefix) {
                let rel = Array(target.dropFirst(prefix.count))
                let isBlobLink = URL(fileURLWithPath: "/" + link.linkPath).standardizedFileURL.path.hasPrefix("/blobs/")
                let endsLikeFolder = link.target.unicodeScalars.last == "/" || PathHelpers.components(link.target).last == "."
                if (!endsLikeFolder && archivedFilePaths.contains(rel)) || (!isBlobLink && archivedDirPaths.contains(rel)) {
                    return nil
                }
            }
            return (link, "/" + target.joined(separator: "/"))
        }
    }

    /// Whether the path from `unarchivedFiles` is certain to be where `link` leads once the repo is restored. After a link,
    /// ".." leads to the parent of the folder that the link leads to, which can't be told by name. So this is true only if
    /// each ".." is at the start of the target, where it leaves folders that restoring creates.
    func leadsWhereItsNameSays(_ link: SymlinkRecord) -> Bool {
        leadsWhereItsNameSays(link, exactSymlinkFolders: Self.exactSymlinkFolderKeys(of: symlinks), foldedSymlinkFolders: nil)
    }

    private static func ignoringCase(_ part: Substring) -> String {
        String(part).folding(options: .caseInsensitive, locale: nil)
    }

    private static func exactSymlinkFolderKeys(of symlinks: [SymlinkRecord]) -> Set<[Substring]> {
        Set(symlinks.compactMap { symlink in
            let parts = PathHelpers.componentsResolvedByName(symlink.linkPath)
            return parts.isEmpty ? nil : parts
        })
    }

    private static func foldedSymlinkFolderKeys(of symlinks: [SymlinkRecord]) -> Set<[String]> {
        Set(symlinks.compactMap { symlink in
            let parts = PathHelpers.componentsResolvedByName(symlink.linkPath)
            return parts.isEmpty ? nil : parts.map(ignoringCase)
        })
    }

    private func leadsWhereItsNameSays(
        _ link: SymlinkRecord,
        exactSymlinkFolders: Set<[Substring]>,
        foldedSymlinkFolders: Set<[String]>?
    ) -> Bool {
        let target = PathHelpers.components(link.target)
        if PathHelpers.isAbsolute(link.target) { return !target.contains("..") }
        let folders = PathHelpers.components("\(originalRelativePath)/\(link.linkPath)").dropLast()
        guard PathHelpers.components(originalRelativePath).count == 1, !folders.contains("..") else { return false }
        let linkParents = PathHelpers.components(link.linkPath).dropLast().filter { $0 != "." }
        if !linkParents.isEmpty {
            let foldedParents = foldedSymlinkFolders == nil ? nil : linkParents.map(Self.ignoringCase)
            for depth in 1...linkParents.count {
                if exactSymlinkFolders.contains(Array(linkParents.prefix(depth))) { return false }
                if let foldedSymlinkFolders, let foldedParents,
                   foldedSymlinkFolders.contains(Array(foldedParents.prefix(depth))) {
                    return false
                }
            }
        }
        let start = target.prefix { $0 == "." || $0 == ".." }
        return start.count { $0 == ".." } <= folders.count { $0 != "." } && !target.dropFirst(start.count).contains("..")
    }

    /// Whether this Hugging Face archive has any link that may lead outside the repo folder, either by name or because its
    /// path has `..` after a folder that may be a link.
    var mayLinkOutsideRepo: Bool {
        guard providerId == .huggingFace, !symlinks.isEmpty else { return false }
        let repoPath = PathHelpers.expandTilde(originalRoot) + "/" + originalRelativePath
        let repo = PathHelpers.componentsResolvedByName(repoPath)
        let exactFolders = Self.exactSymlinkFolderKeys(of: symlinks)
        let foldedFolders = Self.foldedSymlinkFolderKeys(of: symlinks)
        return symlinks.contains { link in
            let target = PathHelpers.componentsResolvedByName(
                PathHelpers.isAbsolute(link.target) ? link.target : "\(repoPath)/\(link.linkPath)/../\(link.target)"
            )
            return !target.starts(with: repo)
                || !leadsWhereItsNameSays(link, exactSymlinkFolders: exactFolders, foldedSymlinkFolders: foldedFolders)
        }
    }

    /// The paths on disk that this Hugging Face archive's links may lead to outside the repo when restored in `root`, with
    /// whether the path by name is certain to be where the link leads.
    ///
    /// When `leadsWhereItsNameSays` is false, `..` after a link to a folder can lead somewhere other than what resolving by
    /// name says. In that case this also includes the path as written once it leaves the restored repo, so cleanup follows
    /// folder links on disk before going up.
    func cleanupTargetPaths(inRoot root: String) -> [(paths: [String], isCertain: Bool)] {
        guard providerId == .huggingFace, !symlinks.isEmpty else { return [] }
        let repoPath = root + "/" + originalRelativePath
        let repo = PathHelpers.componentsResolvedByName(repoPath)
        let exactFolders = Self.exactSymlinkFolderKeys(of: symlinks)
        let foldedFolders = Self.foldedSymlinkFolderKeys(of: symlinks)

        lazy var repoPrefixes: [[Substring]] = {
            let repoParts = PathHelpers.components(originalRelativePath).filter { $0 != "." }
            guard !repoParts.isEmpty, !repoParts.contains("..") else { return [] }
            let rootParts = PathHelpers.componentsResolvedByName(root)
            var prefixes: [[Substring]] = [rootParts + repoParts]
            if rootParts.count > 1, rootParts[0] == "private", ["var", "tmp", "etc"].contains(rootParts[1]) {
                prefixes.append(Array(rootParts.dropFirst()) + repoParts)
            }
            let expandedOriginalRoot = PathHelpers.expandTilde(originalRoot)
            if PathHelpers.isAbsolute(expandedOriginalRoot) {
                let originalRepo = PathHelpers.componentsResolvedByName(expandedOriginalRoot) + repoParts
                if !prefixes.contains(originalRepo) { prefixes.append(originalRepo) }
            }
            return prefixes
        }()
        lazy var symlinkMaps: (exact: [[Substring]: String], folded: [[String]: String]) = {
            var exact: [[Substring]: String] = [:]
            var folded: [[String]: String] = [:]
            // Restore creates links in manifest order, replacing earlier ones at the same path, so the last record wins.
            for symlink in symlinks {
                let parts = PathHelpers.components(symlink.linkPath).filter { $0 != "." }
                guard !parts.isEmpty, !parts.contains("..") else { continue }
                exact[parts] = symlink.target
                folded[parts.map(Self.ignoringCase)] = symlink.target
            }
            return (exact, folded)
        }()

        return symlinks.compactMap { link in
            let byNameComponents = PathHelpers.componentsResolvedByName(
                PathHelpers.isAbsolute(link.target) ? link.target : "\(repoPath)/\(link.linkPath)/../\(link.target)"
            )
            let byNamePath = byNameComponents.starts(with: repo) ? nil : "/" + byNameComponents.joined(separator: "/")
            let isCertain = leadsWhereItsNameSays(
                link, exactSymlinkFolders: exactFolders, foldedSymlinkFolders: foldedFolders
            )
            if isCertain {
                return byNamePath.map { ([$0], true) }
            }
            var paths = byNamePath.map { [$0] } ?? []
            func append(_ path: String?) {
                if let path, !paths.contains(path) { paths.append(path) }
            }
            let primaryPrefix = repoPrefixes.first ?? []
            append(walkDiskPath(
                of: link, repoPrefix: primaryPrefix, symlinksExact: symlinkMaps.exact, symlinksFolded: nil, requireRepoMatch: false
            ))
            append(walkDiskPath(
                of: link, repoPrefix: primaryPrefix, symlinksExact: nil, symlinksFolded: symlinkMaps.folded, requireRepoMatch: false
            ))
            if PathHelpers.isAbsolute(link.target) {
                for aliasPrefix in repoPrefixes.dropFirst() {
                    append(walkDiskPath(
                        of: link, repoPrefix: aliasPrefix, symlinksExact: symlinkMaps.exact, symlinksFolded: nil, requireRepoMatch: true
                    ))
                    append(walkDiskPath(
                        of: link, repoPrefix: aliasPrefix, symlinksExact: nil, symlinksFolded: symlinkMaps.folded, requireRepoMatch: true
                    ))
                }
            }
            return paths.isEmpty ? nil : (paths, false)
        }
    }

    /// Single deterministic walk of `link` assuming the restored repo sits at `repoPrefix`, using either exact-case or
    /// case-folded matching consistently throughout. Keeping the two modes separate avoids exponential branching and ensures
    /// a folded match can never shadow an exact-case folder or distinct sibling repo on a case-sensitive volume.
    private func walkDiskPath(
        of link: SymlinkRecord,
        repoPrefix: [Substring],
        symlinksExact: [[Substring]: String]?,
        symlinksFolded: [[String]: String]?,
        requireRepoMatch: Bool
    ) -> String? {
        guard !link.target.isEmpty else { return nil }
        let targetParts = PathHelpers.components(link.target).filter { $0 != "." }
        var current: [Substring]
        var remaining: [Substring]
        if PathHelpers.isAbsolute(link.target) {
            current = []
            remaining = Array(targetParts.reversed())
        } else {
            guard !repoPrefix.isEmpty else { return nil }
            let linkParentParts = Array(PathHelpers.components(link.linkPath).filter { $0 != "." }.dropLast())
            current = repoPrefix
            remaining = Array((linkParentParts + targetParts).reversed())
        }

        let foldedPrefix = symlinksFolded == nil ? nil : repoPrefix.map(Self.ignoringCase)
        func isInRepo(_ path: [Substring]) -> Bool {
            guard !repoPrefix.isEmpty, path.count >= repoPrefix.count else { return false }
            if let foldedPrefix {
                return path.prefix(repoPrefix.count).map(Self.ignoringCase) == foldedPrefix
            }
            return path.starts(with: repoPrefix)
        }

        var enteredRepo = !PathHelpers.isAbsolute(link.target)
        var linksFollowed = 0

        while let part = remaining.popLast() {
            let inRepo = isInRepo(current)
            if inRepo { enteredRepo = true }
            if part == ".." {
                if inRepo {
                    current.removeLast()
                } else {
                    current.append("..")
                }
                continue
            }
            current.append(part)
            guard isInRepo(current) else { continue }
            enteredRepo = true
            guard current.count > repoPrefix.count else { continue }
            let relInRepo = Array(current.dropFirst(repoPrefix.count))
            let nextTarget = symlinksFolded != nil
                ? symlinksFolded?[relInRepo.map(Self.ignoringCase)]
                : symlinksExact?[relInRepo]
            guard let nextTarget else { continue }
            linksFollowed += 1
            guard linksFollowed <= Int(MAXSYMLINKS), !nextTarget.isEmpty else { return nil }
            let nextParts = PathHelpers.components(nextTarget).filter { $0 != "." }
            if PathHelpers.isAbsolute(nextTarget) {
                current = []
            } else {
                current.removeLast()
            }
            remaining += nextParts.reversed()
        }

        guard !isInRepo(current), !requireRepoMatch || enteredRepo else { return nil }
        return "/" + current.joined(separator: "/")
    }
}

/// Unified UI/CLI item combining a local model, an archived manifest, or both.
public struct CatalogEntry: Sendable, Hashable, Identifiable {
    /// The ID of a model, compared by its bytes as in `ArchiveManifest.isReplaced`. Otherwise two models whose paths differ only
    /// in how an accent is encoded would be one entry.
    public struct ID: Sendable, Hashable {
        private let bytes: Data

        public init(modelID: String) { bytes = Data(modelID.utf8) }
    }

    public let id: ID
    public let providerId: ProviderID
    public let displayName: String
    public let local: LocalModel?
    public let archive: ArchiveManifest?
    public let isTransferring: Bool

    public var state: StorageState {
        if isTransferring { return .transferring }
        switch (local != nil, archive != nil) {
        case (true, true): return .both
        case (true, false): return .localOnly
        case (false, true): return .archivedOnly
        case (false, false): return .archivedOnly
        }
    }

    public var reclaimableOnMac: Int64 { local?.reclaimableBytes ?? 0 }
    public var sizeInArchive: Int64 { archive?.totalBytes ?? 0 }
    public var displaySize: Int64 { local?.allocatedBytes ?? archive?.totalBytes ?? 0 }
    public var isOrphaned: Bool { local?.isOrphaned ?? false }
    public var isMetadataStub: Bool { local?.isMetadataStub ?? false }
    public var metadata: ModelMetadata { local?.metadata ?? archive?.metadata ?? ModelMetadata() }
    public var lastActivityDate: Date? {
        local?.accessedAt ?? local?.modifiedAt ?? archive?.archivedAt
    }

    public init(
        id: ID,
        providerId: ProviderID,
        displayName: String,
        local: LocalModel?,
        archive: ArchiveManifest?,
        isTransferring: Bool = false
    ) {
        self.id = id
        self.providerId = providerId
        self.displayName = displayName
        self.local = local
        self.archive = archive
        self.isTransferring = isTransferring
    }

    /// One entry for each of `models`, with its archive if it has one, and one for each other archive. Of several archives with
    /// the same key, only the newest is listed.
    ///
    /// An archive is of the model whose ID is its key. If there is none, it can also be of a model whose ID differs from the key
    /// only in how accents are encoded, because restoring encodes them in its own way, and so may the user when adding a folder.
    /// But that is only so if the model's volume ignores the difference. Otherwise it can be the archive of another model.
    public static func entries(
        models: [LocalModel], archives: [ArchiveManifest], transferring: Set<ID> = []
    ) -> [CatalogEntry] {
        var newestArchives: [ID: ArchiveManifest] = [:]
        for archive in archives {
            let id = ID(modelID: archive.modelKey)
            if let other = newestArchives[id], other.archivedAt >= archive.archivedAt { continue }
            newestArchives[id] = archive
        }
        // A model is listed twice if both it and the folder it is in were scanned.
        var localModels: [ID: LocalModel] = [:]
        var modelIDs: [ID] = []
        for model in models {
            let id = ID(modelID: model.id)
            if localModels.updateValue(model, forKey: id) == nil { modelIDs.append(id) }
        }

        var archiveOfModel: [ID: ArchiveManifest] = [:]
        for id in modelIDs { archiveOfModel[id] = newestArchives.removeValue(forKey: id) }
        for id in modelIDs where archiveOfModel[id] == nil {
            guard let archive = localModels[id]?.otherArchiveKeys.compactMap({ newestArchives[ID(modelID: $0)] })
                .max(by: { $0.archivedAt < $1.archivedAt }) else { continue }
            archiveOfModel[id] = newestArchives.removeValue(forKey: ID(modelID: archive.modelKey))
        }

        let local = modelIDs.compactMap { id in
            localModels[id].map { model in
                CatalogEntry(
                    id: id, providerId: model.providerId, displayName: model.displayName,
                    local: model, archive: archiveOfModel[id], isTransferring: transferring.contains(id)
                )
            }
        }
        let archivedOnly = newestArchives.map { id, archive in
            CatalogEntry(
                id: id, providerId: archive.providerId, displayName: archive.displayName,
                local: nil, archive: archive, isTransferring: transferring.contains(id)
            )
        }
        return local + archivedOnly
    }
}

public struct ScanResult: Sendable {
    public let models: [LocalModel]
    public let roots: [DiscoveredRoot]
    public let installStatuses: [ProviderID: AppInstallStatus]
    /// How many models and other hard links use each shared file, keyed by absolute path (or by
    /// `ModelFileRecord.hardLinkID`, if the file has several names). Also has how many models use each name of a file in a
    /// store that models share, under other keys that only `ProviderRegistry.computeBatchReclaimableBytes` needs.
    public let sharedBlobRefCounts: [String: Int]
    public let scannedAt: Date
    public let warnings: [SafetyWarning]

    /// Counts each file once, however many models use it and whichever of its hard links they use.
    public var totalLocalAllocatedBytes: Int64 {
        Self.allocatedBytes(of: models)
    }

    /// `totalLocalAllocatedBytes` for the models of one provider. A file that several providers' models use counts for
    /// each of those providers.
    public func localAllocatedBytes(for provider: ProviderID) -> Int64 {
        Self.allocatedBytes(of: models.filter { $0.providerId == provider })
    }

    private static func allocatedBytes(of models: [LocalModel]) -> Int64 {
        // A stray model is listed twice if both it and the folder it is in were scanned. The path counts too, because Ollama
        // manifests in `manifests` and `manifests-v2` have the same ID. In UTF-8, as in `computeBatchReclaimableBytes`.
        var seen: Set<[Data]> = []
        let distinct = models.filter { seen.insert([Data($0.id.utf8), Data($0.relativePath.utf8)]).inserted }
        // What removing all of these models would free if nothing else used their files.
        return ProviderRegistry.computeBatchReclaimableBytes(selected: distinct, sharedBlobRefCounts: [:]).reclaimableBytes
    }

    public init(
        models: [LocalModel],
        roots: [DiscoveredRoot],
        installStatuses: [ProviderID: AppInstallStatus],
        sharedBlobRefCounts: [String: Int],
        scannedAt: Date = Date(),
        warnings: [SafetyWarning] = []
    ) {
        self.models = models
        self.roots = roots
        self.installStatuses = installStatuses
        self.sharedBlobRefCounts = sharedBlobRefCounts
        self.scannedAt = scannedAt
        self.warnings = warnings
    }
}
