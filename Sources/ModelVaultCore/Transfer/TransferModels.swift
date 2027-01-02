import Foundation

public enum TransferDirection: String, Codable, Sendable {
    case archive
    case restore
    case verify
    case deleteLocal
    case deleteArchive
}

public enum TransferPhase: String, Codable, Sendable {
    case queued
    case preFlight
    case staging
    case verifying
    case committing
    case cleaningLocal
    case completed
    case paused
    case cancelled
    case failed

    public var displayName: String {
        switch self {
        case .queued: return "Queued"
        case .preFlight: return "Checking Safety"
        case .staging: return "Copying Files"
        case .verifying: return "Verifying SHA-256"
        case .committing: return "Committing Atomically"
        case .cleaningLocal: return "Freeing Local Space"
        case .completed: return "Completed"
        case .paused: return "Paused"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed: return true
        default: return false
        }
    }
}

public struct TransferProgress: Sendable, Hashable {
    public let jobId: String
    public let modelName: String
    public let providerId: ProviderID
    public let direction: TransferDirection
    public let phase: TransferPhase
    public let currentFile: String?
    public let completedFiles: Int
    public let totalFiles: Int
    public let bytesProcessed: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let estimatedSecondsRemaining: Double?
    public let message: String?

    public var fractionCompleted: Double {
        guard totalBytes > 0 else {
            return totalFiles > 0 ? Double(completedFiles) / Double(totalFiles) : 0
        }
        return min(1.0, max(0.0, Double(bytesProcessed) / Double(totalBytes)))
    }

    public init(
        jobId: String,
        modelName: String,
        providerId: ProviderID,
        direction: TransferDirection,
        phase: TransferPhase,
        currentFile: String? = nil,
        completedFiles: Int = 0,
        totalFiles: Int = 0,
        bytesProcessed: Int64 = 0,
        totalBytes: Int64 = 0,
        bytesPerSecond: Double = 0,
        estimatedSecondsRemaining: Double? = nil,
        message: String? = nil
    ) {
        self.jobId = jobId
        self.modelName = modelName
        self.providerId = providerId
        self.direction = direction
        self.phase = phase
        self.currentFile = currentFile
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.bytesProcessed = bytesProcessed
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.message = message
    }
}

public struct DryRunOperation: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public let verb: String      // "COPY", "VERIFY", "COMMIT", "DELETE_LOCAL", "KEEP_SHARED", "SYMLINK"
    public let source: String?
    public let destination: String?
    public let bytes: Int64
    public let note: String?

    public init(verb: String, source: String? = nil, destination: String? = nil, bytes: Int64 = 0, note: String? = nil) {
        self.verb = verb
        self.source = source
        self.destination = destination
        self.bytes = bytes
        self.note = note
    }
}

public struct PreFlightReport: Sendable {
    public let direction: TransferDirection
    /// Of every model that was checked, including those that won't be archived.
    public let modelNames: [String]
    /// The order to archive the models in, so that this frees `reclaimableLocalBytes`: their positions in the models that
    /// were checked. Leaves out those that can't be archived, or that another one has all files of. The sizes and operations
    /// here don't include them either. Empty for a restore.
    public let archiveOrder: [Int]
    /// Whether models were left out only because removing one takes files of another. With `keepLocalCopyOnArchive`, they can
    /// be archived too.
    public let leavesOutOverlappingModels: Bool
    public let totalTransferBytes: Int64
    public let reclaimableLocalBytes: Int64
    public let sharedLocalBytesRetained: Int64
    public let targetAvailableBytes: Int64?
    public let targetFreeAfterBytes: Int64?
    public let requiredSafetyBufferBytes: Int64
    /// If the sizes of the target are about another disk than the vault's own: the folders in the vault that lead there and get
    /// files, as paths relative to the vault.
    public let targetFoldersOnOtherDisk: [String]
    public let warnings: [SafetyWarning]
    public let dryRunOperations: [DryRunOperation]

    /// Whether nothing can be transferred.
    public var hasBlockingIssues: Bool {
        warnings.contains { $0.severity == .blocking }
            || (archiveOrder.isEmpty && warnings.contains { $0.severity == .blockingModel })
    }

    /// The warnings that say why something can't be transferred.
    public var blockingWarnings: [SafetyWarning] {
        warnings.filter { $0.severity == .blocking || $0.severity == .blockingModel }
    }

    public init(
        direction: TransferDirection,
        modelNames: [String],
        archiveOrder: [Int] = [],
        leavesOutOverlappingModels: Bool = false,
        totalTransferBytes: Int64,
        reclaimableLocalBytes: Int64,
        sharedLocalBytesRetained: Int64 = 0,
        targetAvailableBytes: Int64?,
        targetFreeAfterBytes: Int64?,
        requiredSafetyBufferBytes: Int64,
        targetFoldersOnOtherDisk: [String] = [],
        warnings: [SafetyWarning],
        dryRunOperations: [DryRunOperation] = []
    ) {
        self.direction = direction
        self.modelNames = modelNames
        self.archiveOrder = archiveOrder
        self.leavesOutOverlappingModels = leavesOutOverlappingModels
        self.totalTransferBytes = totalTransferBytes
        self.reclaimableLocalBytes = reclaimableLocalBytes
        self.sharedLocalBytesRetained = sharedLocalBytesRetained
        self.targetAvailableBytes = targetAvailableBytes
        self.targetFreeAfterBytes = targetFreeAfterBytes
        self.requiredSafetyBufferBytes = requiredSafetyBufferBytes
        self.targetFoldersOnOtherDisk = targetFoldersOnOtherDisk
        self.warnings = warnings
        self.dryRunOperations = dryRunOperations
    }
}

public struct TransferOptions: Sendable {
    public var verificationMode: VerificationMode
    public var cleanupMode: LocalCleanupMode
    public var restoreBehavior: RestoreBehavior
    public var bandwidthLimitMBps: Int?
    public var nasSafetyBufferBytes: Int64
    public var localRestoreSafetyBufferBytes: Int64
    /// Optional override for destination home directory during restore (defaults to current user's home).
    public var restoreHomeDirectory: String
    /// When true, skips local cleanup even after verified archive (copy-only backup).
    public var keepLocalCopyOnArchive: Bool
    /// When true, ignores non-blocking process/incomplete warnings.
    public var allowWarnings: Bool

    public init(
        verificationMode: VerificationMode = .fullReadBackSHA256,
        cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify,
        restoreBehavior: RestoreBehavior = .copyKeepArchive,
        bandwidthLimitMBps: Int? = nil,
        nasSafetyBufferBytes: Int64 = 5 * 1024 * 1024 * 1024,
        localRestoreSafetyBufferBytes: Int64 = 10 * 1024 * 1024 * 1024,
        restoreHomeDirectory: String = PathHelpers.homeDirectory,
        keepLocalCopyOnArchive: Bool = false,
        allowWarnings: Bool = true
    ) {
        self.verificationMode = verificationMode
        self.cleanupMode = cleanupMode
        self.restoreBehavior = restoreBehavior
        self.bandwidthLimitMBps = bandwidthLimitMBps
        self.nasSafetyBufferBytes = nasSafetyBufferBytes
        self.localRestoreSafetyBufferBytes = localRestoreSafetyBufferBytes
        self.restoreHomeDirectory = restoreHomeDirectory
        self.keepLocalCopyOnArchive = keepLocalCopyOnArchive
        self.allowWarnings = allowWarnings
    }

    public init(from config: AppConfig) {
        self.init(
            verificationMode: config.verificationMode,
            cleanupMode: config.cleanupMode,
            restoreBehavior: config.restoreBehavior,
            bandwidthLimitMBps: config.bandwidthLimitMBps,
            nasSafetyBufferBytes: config.nasSafetyBufferBytes,
            localRestoreSafetyBufferBytes: config.localRestoreSafetyBufferBytes
        )
    }
}

public struct VerificationReport: Sendable {
    public let archiveId: String
    public let modelName: String
    public let verifiedFileCount: Int
    public let totalBytesVerified: Int64
    public let uncachedReadBackUsed: Bool
    /// Everything that is wrong with the archive, for the user.
    public let mismatches: [String]
    /// True if every file that the archive lists is there and unchanged, and, for an Ollama model, it has a manifest and all of
    /// its manifests can be read. It may still lack files that the model needs, which `mismatches` then names.
    public let isIntact: Bool
    /// The SHA-256 of each file as it was read from the archive, in the order of the manifest's `files`. Nil if it isn't verified.
    var checksums: [String?] = []

    public var isHealthy: Bool { mismatches.isEmpty }
}

public enum TransferError: Error, LocalizedError {
    case preFlightBlocked([SafetyWarning])
    case insufficientSpace(required: Int64, available: Int64, buffer: Int64)
    case sourceMissing(String)
    case destinationConflict(String)
    case verificationFailed(file: String, expected: String, actual: String)
    case sizeMismatch(file: String, expected: Int64, actual: Int64)
    /// A restored file was read from the share correctly, but the copy on the Mac is different.
    case restoredCopyDamaged(file: String)
    case uncachedVerificationUnavailable(file: String)
    case localContentChanged(model: String, detail: String)
    /// `path` is where the model or one of its files is, but `FileManager` opens something else there, or nothing.
    case accentEncodingNotSupported(model: String, path: String)
    /// `path` is a link in the model that leads to a path that can't be read, or that isn't valid UTF-8.
    case linkNotRecordable(model: String, path: String)
    /// `path` is a folder in the model. `reason` must already be escaped, such as by `MessageText.message(of:)`.
    case folderNotReadable(model: String, path: String, reason: String)
    case archiveIncomplete(model: String)
    /// `problems` are the `mismatches` of a `VerificationReport`.
    case archiveNotHealthy(model: String, problems: [String])
    case trashListNotSaved(model: String, detail: String)
    case linkedFileMissing(model: String, path: String)
    case archiveNotDeleted(model: String, detail: String)
    /// `link` is a folder above the archive's own, relative to the vault, that is a link to `target`, where nothing is found.
    case archiveBehindBrokenLink(model: String, link: String, target: String)
    case archiveNotMovedBack(folder: String, stagingFolder: String, detail: String)
    /// `reason` must already be escaped, such as by `MessageText.message(of:)`.
    case archivePartlyDeleted(model: String, stagingFolder: String, reason: String)
    case ioFailure(path: String, underlying: String)
    case cancelled

    /// What `accentEncodingNotSupported` says about `path`, and what helps.
    static func accentEncodingProblem(at path: String) -> String {
        "Its disk tells apart names that differ only in how an accent is encoded, and macOS can't open \(MessageText.singleLine(path)) by its name. It may open another file or folder instead. Give it a name without accents, such as with \"mv\" in Terminal, and rescan."
    }

    /// What `linkNotRecordable` says about `path`, and what helps.
    static func linkProblem(at path: String) -> String {
        "An archive can't record where the link \(MessageText.singleLine(path)) leads, because that can't be read or isn't valid UTF-8 text. Delete the link, or make a new one in its place, and rescan."
    }

    /// What `folderNotReadable` says about `path`, and what helps.
    static func folderProblem(at path: String, reason: String) -> String {
        "The folder \(MessageText.singleLine(path)) can't be opened, so an archive would lack what is in it: \(reason) Change its permissions or delete it, and rescan."
    }

    /// Names and paths can come from an archive on the share, so this escapes them.
    public var errorDescription: String? {
        switch self {
        case .preFlightBlocked(let warnings):
            return "Pre-flight safety check blocked transfer: " + warnings.map(\.title).joined(separator: "; ")
        case .insufficientSpace(let required, let available, let buffer):
            return "Insufficient free space: need \(ByteFormatting.format(required)) + \(ByteFormatting.format(buffer)) safety buffer, but only \(ByteFormatting.format(available)) available."
        case .sourceMissing(let path):
            return "Source file missing: \(MessageText.singleLine(path))"
        case .destinationConflict(let path):
            return "Destination already exists: \(MessageText.singleLine(path))"
        case .verificationFailed(let file, let expected, let actual):
            // Counts scalars, because one Character can hold thousands of them, and each could be escaped.
            let shown = [expected, actual].map { MessageText.singleLine(String($0.unicodeScalars.prefix(12))) }
            return "SHA-256 verification FAILED for \(MessageText.singleLine(file)) (expected \(shown[0])…, got \(shown[1])…). Local copy was NOT touched."
        case .sizeMismatch(let file, let expected, let actual):
            return "File size mismatch for \(MessageText.singleLine(file)) (expected \(expected) bytes, got \(actual) bytes). Local copy was NOT touched."
        case .restoredCopyDamaged(let file):
            return "\(MessageText.singleLine(file)) was damaged while it was written to this Mac: what was read back from the disk differs from the archive. The damaged copy is NOT used, and the archive is still on the share. If this happens again, check the disk."
        case .uncachedVerificationUnavailable(let file):
            return "Could not enable F_NOCACHE uncached verification for \(MessageText.singleLine(file)). Local copy was NOT touched."
        case .localContentChanged(let model, let detail):
            return "Local files for \(MessageText.singleLine(model)) changed since scanning/archiving (\(MessageText.singleLine(detail))). Local copy was NOT deleted to prevent data loss."
        case .accentEncodingNotSupported(let model, let path):
            return "\(MessageText.singleLine(model)) can't be archived or removed from this Mac. \(Self.accentEncodingProblem(at: path)) Local copy was NOT touched."
        case .linkNotRecordable(let model, let path):
            return "\(MessageText.singleLine(model)) can't be archived or removed from this Mac. \(Self.linkProblem(at: path)) Local copy was NOT touched."
        case .folderNotReadable(let model, let path, let reason):
            return "\(MessageText.singleLine(model)) can't be archived or removed from this Mac. \(Self.folderProblem(at: path, reason: reason)) Local copy was NOT touched."
        case .archiveIncomplete(let model):
            return "The archive of \(MessageText.singleLine(model)) holds only links to some of its files, so it can't stand in for the local copy. Local copy was NOT deleted."
        case .archiveNotHealthy(let model, let problems):
            // Verifying the archive shows all of them.
            let named = problems.prefix(3).map(MessageText.singleLine) + (problems.count > 3 ? ["and \(problems.count - 3) more"] : [])
            return "The archive of \(MessageText.singleLine(model)) has problems, so it can't stand in for the local copy: \(named.joined(separator: "; ")). Local copy was NOT deleted."
        case .trashListNotSaved(let model, let detail):
            return "The local copy of \(MessageText.singleLine(model)) was NOT moved to the Trash. Some of its weight files would become separate items there, and the list of them couldn't be saved in the audit log. Its archive on the share is saved. (\(MessageText.singleLine(detail)))"
        case .linkedFileMissing(let model, let path):
            return "The archive of \(MessageText.singleLine(model)) holds only a link to \(MessageText.singleLine(path)), which is not on this Mac, so the restored model wouldn't work. Local copy was NOT touched."
        case .archiveNotDeleted(let model, let detail):
            return "The archive of \(MessageText.singleLine(model)) was NOT deleted from the share. The manifest in its folder can't be read, so the folder might now hold a different archive. (\(MessageText.singleLine(detail)))"
        case .archiveBehindBrokenLink(let model, let link, let target):
            return "The archive of \(MessageText.singleLine(model)) was NOT deleted from the share. \(MessageText.singleLine(link)) is a link to \(MessageText.singleLine(target)), which can't be found, so the archive's files may still be there, such as on a disk that isn't connected. Try again once the link works."
        case .archiveNotMovedBack(let folder, let stagingFolder, let detail):
            return "The archive in \(MessageText.singleLine(folder)) was NOT deleted, but it is now in \(MessageText.singleLine(stagingFolder)) on the share and couldn't be moved back. Move it back to use it again. (\(MessageText.singleLine(detail)))"
        case .archivePartlyDeleted(let model, let stagingFolder, let reason):
            return "The archive of \(MessageText.singleLine(model)) couldn't be deleted completely. It can't be used any more, but some of its files still use space on the share, in \(MessageText.singleLine(stagingFolder)). Once the problem is fixed, discard them under Transfers. (\(reason))"
        case .ioFailure(let path, let underlying):
            return "I/O error on \(MessageText.singleLine(path)): \(underlying)"
        case .cancelled:
            return "Transfer cancelled. Local files remain intact."
        }
    }
}
