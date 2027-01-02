import Foundation
import CryptoKit

/// Lightweight monotonic-clock throttler (~4 UI updates/sec max) with smoothed instantaneous speed
/// so multi-gigabyte chunk loops report smooth progress without adding measurable I/O overhead.
private final class ChunkProgressThrottler: @unchecked Sendable {
    private let lock = NSLock()
    private let minIntervalNs: UInt64
    private var lastEmitNs: UInt64 = 0
    private var lastSampleNs: UInt64
    private var bytesSinceLastSample: Int64 = 0
    private var smoothedBytesPerSec: Double = 0
    private var currentFileBytes: Int64 = 0
    private var pausedAtNs: UInt64?

    init(minIntervalMs: UInt64 = 250, isPaused: Bool = false) {
        self.minIntervalNs = minIntervalMs * 1_000_000
        self.lastSampleNs = DispatchTime.now().uptimeNanoseconds
        self.pausedAtNs = isPaused ? lastSampleNs : nil
    }

    /// Leaves the time until `resume` out of the speed.
    func pause() {
        lock.lock()
        defer { lock.unlock() }
        pausedAtNs = pausedAtNs ?? DispatchTime.now().uptimeNanoseconds
    }

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard let pausedAtNs else { return }
        lastSampleNs += DispatchTime.now().uptimeNanoseconds - pausedAtNs
        self.pausedAtNs = nil
    }

    var currentSpeed: Double {
        lock.lock()
        defer { lock.unlock() }
        return smoothedBytesPerSec
    }

    /// Creates a `@Sendable` per-chunk callback for `FileHasher` that throttles emissions to ~4/sec.
    func makeChunkHandler(
        baseDisplayBytes: Int64,
        maxDisplayBytes: Int64,
        displayScaleDivisor: Int64,
        totalDisplayBytes: Int64,
        remainingIOMultiplier: Double,
        emit: @escaping @Sendable (_ displayBytes: Int64, _ bytesPerSec: Double, _ etaSeconds: Double?) -> Void
    ) -> @Sendable (Int64) -> Void {
        lock.lock()
        currentFileBytes = 0
        lock.unlock()

        return { [self] delta in
            let now = DispatchTime.now().uptimeNanoseconds
            self.lock.lock()
            self.currentFileBytes += delta
            let currentInFile = self.currentFileBytes
            self.bytesSinceLastSample += delta
            let elapsedSinceEmit = now >= self.lastEmitNs ? (now - self.lastEmitNs) : self.minIntervalNs
            if self.lastEmitNs != 0 && elapsedSinceEmit < self.minIntervalNs {
                self.lock.unlock()
                return
            }

            let elapsedSinceSampleNs = now > self.lastSampleNs ? (now - self.lastSampleNs) : 1
            let elapsedSec = Double(elapsedSinceSampleNs) / 1_000_000_000.0
            if elapsedSec >= 0.05 && self.bytesSinceLastSample > 0 {
                let instant = Double(self.bytesSinceLastSample) / elapsedSec
                self.smoothedBytesPerSec = self.smoothedBytesPerSec > 0
                    ? (self.smoothedBytesPerSec * 0.65 + instant * 0.35)
                    : instant
                self.lastSampleNs = now
                self.bytesSinceLastSample = 0
            }
            let speed = self.smoothedBytesPerSec
            self.lastEmitNs = now
            self.lock.unlock()

            let scaled = displayScaleDivisor > 1 ? (currentInFile / displayScaleDivisor) : currentInFile
            let displayBytes = min(maxDisplayBytes, baseDisplayBytes + scaled)
            let remainingDisplay = max(0, totalDisplayBytes - displayBytes)
            let eta: Double? = (speed > 0 && remainingDisplay > 0)
                ? (Double(remainingDisplay) * remainingIOMultiplier) / speed
                : nil
            emit(displayBytes, speed, eta)
        }
    }
}

/// Transactional Swift actor executing safe, checksum-verified model archives, restores, and vault scrubs.
public actor TransferEngine {
    public let vault: VaultStore
    public let database: CatalogDatabase
    private let registry: ProviderRegistry
    private let faultHook: any TransferFaultHook
    private let moveToTrash: @Sendable (URL) throws -> URL
    private let sleepAssertion: SleepAssertion

    public static func resumeJobId(for model: LocalModel) -> String {
        let digest = SHA256.hash(data: Data(model.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(digest.prefix(16))-archive"
    }

    /// `moveToTrash` returns where the item is in the Trash, which may be under another name. Tests replace it, so that
    /// they don't use the real Trash.
    public init(
        vault: VaultStore,
        database: CatalogDatabase,
        registry: ProviderRegistry = ProviderRegistry(),
        faultHook: any TransferFaultHook = NoOpFaultHook(),
        moveToTrash: @escaping @Sendable (URL) throws -> URL = { url in
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            return trashed as URL? ?? url
        }
    ) {
        self.vault = vault
        self.database = database
        self.registry = registry
        self.faultHook = faultHook
        self.moveToTrash = moveToTrash
        self.sleepAssertion = SleepAssertion()
    }

    init(
        vault: VaultStore,
        database: CatalogDatabase,
        registry: ProviderRegistry = ProviderRegistry(),
        faultHook: any TransferFaultHook = NoOpFaultHook(),
        moveToTrash: @escaping @Sendable (URL) throws -> URL = { url in
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            return trashed as URL? ?? url
        },
        sleepAssertion: SleepAssertion
    ) {
        self.vault = vault
        self.database = database
        self.registry = registry
        self.faultHook = faultHook
        self.moveToTrash = moveToTrash
        self.sleepAssertion = sleepAssertion
    }

    // MARK: - Pre-Flight & Dry Run

    /// Looks at the disk again to tell what cleanup would free, because the scan that `selection` is from may be old. An
    /// Ollama model that can't be archived for that reason gets a warning, and the rest of the report is about the others.
    /// The same goes for a model that can't be archived by itself because its files go with another one: see
    /// `OverlappingModels`.
    public func preflightArchive(
        models selection: [LocalModel],
        options: TransferOptions = TransferOptions(),
        checkProcesses: Bool = true
    ) async -> PreFlightReport {
        var warnings: [SafetyWarning] = []
        var dryRun: [DryRunOperation] = []

        if !vault.isAccessible {
            warnings.append(SafetyWarning(
                severity: .blocking,
                title: "Network share is not mounted",
                detail: "Cannot reach \(vault.rootURL.path). Mount your share in Finder first."
            ))
        } else if !vault.isWritable() {
            warnings.append(SafetyWarning(
                severity: .blocking,
                title: "Network share is read-only",
                detail: "You do not have write permission to \(vault.rootURL.path)."
            ))
        }

        var positions: [Int] = [] // In `selection`, of the models that can be archived.
        for (position, model) in selection.enumerated() {
            let problem = Self.pathNotOpened(of: model).map(TransferError.accentEncodingProblem)
                ?? Self.unarchivableItem(in: model)?.problem
            if let problem {
                warnings.append(SafetyWarning(
                    severity: .blockingModel,
                    title: "\(MessageText.singleLine(model.displayName)) can't be archived",
                    detail: problem
                ))
                continue
            }
            guard let mismatch = Self.ollamaScanMismatch(of: model, files: model.files) else {
                positions.append(position)
                continue
            }
            warnings.append(SafetyWarning(
                severity: .blockingModel,
                title: "\(MessageText.singleLine(model.displayName)) can't be archived",
                detail: "Its files on this Mac don't match the last scan (\(MessageText.singleLine(mismatch))). Rescan and try again. If a manifest or folder can't be read, first repair or delete it."
            ))
        }
        var partsOfOthers: [LocalModel] = []
        var leavesOutOverlappingModels = false
        if !options.keepLocalCopyOnArchive {
            let candidates = positions.map { selection[$0] }
            let overlaps = OverlappingModels(among: candidates)
            warnings += Self.warnings(about: overlaps, among: candidates)
            partsOfOthers = overlaps.parts.values.joined().sorted().map { candidates[$0] }
            leavesOutOverlappingModels = overlaps.separate.count < candidates.count
            positions = overlaps.separate.map { positions[$0] }
        }
        let models = positions.map { selection[$0] }

        // Load existing vault manifests for duplicate detection (F4)
        let index = Result { try vault.loadManifestIndex() }
        let existingArchives = ArchiveManifest.byKey((try? index.get())?.manifests ?? [])

        // Compute transfer bytes (accounting for Ollama blobs already in NAS pool and resumed checkpoints), for each folder in
        // the vault that gets new files, because they can be on different disks.
        var transferBytes: [URL: Int64] = [:]
        var seenUploadOllamaBlobs = Set<String>()
        var plans: [[DryRunOperation]] = [] // Of each model.

        for model in models {
            defer {
                plans.append(dryRun)
                dryRun = []
            }
            let name = MessageText.singleLine(model.displayName)
            if let existing = model.archives(in: existingArchives).max(by: { $0.archivedAt < $1.archivedAt }) {
                let advice = existing.isIncomplete
                    ? "It's missing some of the model's files. Re-archiving will replace it after the new copy is verified."
                    : "Re-archiving will replace the previous archive after the new copy is verified; if local files are unchanged, use \"Free Mac\" instead."
                warnings.append(SafetyWarning(
                    severity: .warning,
                    title: "Archive already exists for \(name)",
                    detail: "Archived on \(existing.archivedAt.formatted(date: .abbreviated, time: .shortened)). \(advice)"
                ))
            }

            if model.hasIncompleteFiles { warnings.append(Self.incompleteFilesWarning(about: model)) }

            let jobId = Self.resumeJobId(for: model)
            let checkpoints = (try? await database.fetchCheckpoints(jobId: jobId)) ?? [:]
            let archivesFolder = vault.archivesURL(for: model.providerId)
            let stagingPayloadDir = vault.stagingDirectoryURL(for: jobId, into: archivesFolder)
                .appendingPathComponent("payload", isDirectory: true)

            if model.providerId == .ollama {
                let stagingOllamaDir = vault.stagingDirectoryURL(for: jobId, into: vault.ollamaBlobsRootURL)
                    .appendingPathComponent("ollama-blobs", isDirectory: true)
                for file in model.files {
                    if file.relativePath.hasPrefix("blobs/") {
                        let blobName = String(file.relativePath.dropFirst("blobs/".count))
                        let nasBlob = vault.ollamaBlobURL(for: blobName)
                        let stagedBlob = stagingOllamaDir.appendingPathComponent(blobName)
                        if Self.isStored(file, at: nasBlob) {
                            dryRun.append(DryRunOperation(
                                verb: "DEDUP_SKIP",
                                source: file.absolutePath,
                                destination: nasBlob.path,
                                bytes: file.sizeBytes,
                                note: "Ollama blob already stored in NAS pool (copied again if it turns out to be damaged)"
                            ))
                        } else if let cp = checkpoints[file.relativePath],
                                  cp.verified,
                                  cp.expectedSize == file.sizeBytes,
                                  [nil, cp.sha256].contains(Self.expectedSHA(ofBlob: file)),
                                  Self.isStored(file, at: stagedBlob) {
                            dryRun.append(DryRunOperation(
                                verb: "RESUME_SKIP",
                                source: file.absolutePath,
                                destination: stagedBlob.path,
                                bytes: file.sizeBytes,
                                note: "Already staged & verified from interrupted transfer"
                            ))
                        } else if seenUploadOllamaBlobs.insert(blobName).inserted {
                            transferBytes[vault.ollamaBlobsRootURL, default: 0] += file.sizeBytes
                            dryRun.append(DryRunOperation(
                                verb: "COPY+VERIFY",
                                source: file.absolutePath,
                                destination: nasBlob.path,
                                bytes: file.sizeBytes
                            ))
                        }
                    } else {
                        transferBytes[archivesFolder, default: 0] += file.sizeBytes
                        dryRun.append(DryRunOperation(
                            verb: "COPY+VERIFY",
                            source: file.absolutePath,
                            destination: "archives/ollama/.../payload/\(file.relativePath)",
                            bytes: file.sizeBytes
                        ))
                    }
                }
            } else {
                var modelRemainingBytes: Int64 = 0
                for file in model.files {
                    let stagedFile = stagingPayloadDir.appendingPathComponent(file.relativePath)
                    if let cp = checkpoints[file.relativePath],
                       cp.verified,
                       cp.expectedSize == file.sizeBytes,
                       Self.isStored(file, at: stagedFile) {
                        continue
                    }
                    modelRemainingBytes += file.sizeBytes
                }
                transferBytes[archivesFolder, default: 0] += modelRemainingBytes
                let resumedBytes = max(0, model.totalBytes - modelRemainingBytes)
                let resumeNote = resumedBytes > 0 ? " (resuming: \(ByteFormatting.format(resumedBytes)) already staged)" : ""
                dryRun.append(DryRunOperation(
                    verb: "COPY+VERIFY",
                    source: model.fullPath,
                    destination: "archives/\(model.providerId.rawValue)/...",
                    bytes: modelRemainingBytes,
                    note: "\(model.fileCount) files, \(model.symlinks.count) symlinks recorded in manifest\(resumeNote)"
                ))
            }

            if checkProcesses { warnings += await processWarnings(about: model) }
        }
        // Their files are archived and removed too.
        for model in partsOfOthers {
            // The other model can't tell that it lacks a file that this one needs.
            if model.hasIncompleteFiles { warnings.append(Self.incompleteFilesWarning(about: model)) }
            if checkProcesses { warnings += await processWarnings(about: model) }
        }

        let archives = models.contains(where: \.usesHuggingFaceSharedStore) ? KnownArchives(in: vault, index: index.get) : .none
        let modelsNow = models.map(Self.asOnDisk)
        let neededByArchives = SharedFilesNeededByArchives(of: modelsNow, by: archives)
        let ollama = Self.ollamaBlobUse(of: models)
        warnings += Self.warnings(about: neededByArchives, by: archives, whenArchiving: modelsNow) + ollama.warnings
        let archiveOrder = neededByArchives.archiveOrder(of: modelsNow)
        dryRun = archiveOrder.flatMap { plans[$0] }
        let batch = ProviderRegistry.computeBatchReclaimableBytes(
            selected: modelsNow,
            sharedBlobRefCounts: ProviderRegistry.holderCounts(for: modelsNow, ollamaRefCounts: ollama.refCounts),
            keptBlobPaths: neededByArchives.paths(whenArchiving: modelsNow).union(ollama.keptPaths)
        )

        if batch.remainingSharedBytes > 0 {
            warnings.append(SafetyWarning(
                severity: .info,
                title: "Shared blobs will stay on Mac",
                detail: "\(ByteFormatting.format(batch.remainingSharedBytes)) is or might still be used outside this selection (by other local models, by archives that don't hold their own copy, or by hard links to the same files, such as from a model in the Trash) and will stay on disk."
            ))
            dryRun.append(DryRunOperation(
                verb: "KEEP_SHARED",
                bytes: batch.remainingSharedBytes,
                note: "Blobs that are or might still be used outside this selection"
            ))
        }

        if !options.keepLocalCopyOnArchive && batch.reclaimableBytes > 0 {
            dryRun.append(DryRunOperation(
                verb: options.cleanupMode == .moveToTrash ? "TRASH_LOCAL" : "DELETE_LOCAL",
                bytes: batch.reclaimableBytes,
                note: "Executed ONLY after F_NOCACHE SHA-256 verification and atomic commit"
            ))
        }

        let (disks, diskWarnings) = disksForArchiving(transferBytes, options: options)
        warnings += diskWarnings
        // The one that will be closest to full is shown, of those that get files.
        let receivingDisks = disks.filter { !$0.folders.isEmpty }
        let tightestDisk = (receivingDisks.isEmpty ? disks : receivingDisks).min {
            ($0.freeAfter ?? .max) - $0.buffer < ($1.freeAfter ?? .max) - $1.buffer
        }

        return PreFlightReport(
            direction: .archive,
            modelNames: selection.map(\.displayName),
            archiveOrder: archiveOrder.map { positions[$0] },
            leavesOutOverlappingModels: leavesOutOverlappingModels,
            totalTransferBytes: transferBytes.values.reduce(0, +),
            reclaimableLocalBytes: options.keepLocalCopyOnArchive ? 0 : batch.reclaimableBytes,
            sharedLocalBytesRetained: batch.remainingSharedBytes,
            targetAvailableBytes: tightestDisk?.available,
            targetFreeAfterBytes: tightestDisk?.freeAfter,
            requiredSafetyBufferBytes: tightestDisk?.buffer ?? 0,
            targetFoldersOnOtherDisk: tightestDisk.map { $0.isVaultDisk ? [] : $0.folders } ?? [],
            warnings: warnings,
            dryRunOperations: dryRun
        )
    }

    /// A disk that archiving writes to.
    private struct TargetDisk {
        let isVaultDisk: Bool
        /// The folders in the vault, as paths relative to it, that are on this disk and get files. Empty if the disk is only the
        /// vault's own, which always gets the new entry in `index/`.
        var folders: [String] = []
        var transferBytes: Int64 = 0
        let available: Int64?
        var buffer: Int64 = 0

        var freeAfter: Int64? { available.map { $0 - transferBytes } }
    }

    /// Enough for the new entries in `index/`.
    private static let indexReserveBytes: Int64 = 10 * 1024 * 1024

    /// The disks that `transferBytes`, the size of the new files in each folder of the vault, go to, with the vault's own disk
    /// first, and what keeps the files from going there. A folder can be on another disk than the rest of the vault if it's a
    /// link. Files are staged on the disk that they stay on, so nothing needs space on two disks.
    private func disksForArchiving(
        _ transferBytes: [URL: Int64], options: TransferOptions
    ) -> (disks: [TargetDisk], warnings: [SafetyWarning]) {
        var warnings: [SafetyWarning] = []
        let vaultFolder = FileManager.default.fileExists(atPath: vault.rootURL.path)
            ? vault.rootURL
            : vault.rootURL.deletingLastPathComponent()
        let vaultDisk = vault.disk(of: vault.rootURL)?.id
        var ids = [vaultDisk]
        var disks = [TargetDisk(isVaultDisk: true, available: PathHelpers.availableCapacityBytes(at: vaultFolder.path))]
        for (folder, bytes) in transferBytes.sorted(by: { $0.key.path < $1.key.path }) {
            if let broken = try? vault.brokenLink(onWayTo: folder) {
                let link = MessageText.singleLine(broken.folder)
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "\(link) is a broken link",
                    detail: "New archives go to \(MessageText.singleLine(vault.pathInVault(folder))) in the vault, but \(link) is a link to \(MessageText.singleLine(broken.target)), which can't be found, such as because its disk isn't connected. Try again once the link works."
                ))
                continue
            }
            let disk = vault.disk(of: folder)
            let index: Int
            if let known = ids.firstIndex(of: disk?.id) {
                index = known
            } else {
                index = disks.count
                ids.append(disk?.id)
                // The path of a link itself would give the space on the link's own disk.
                let path = disk.map { PathHelpers.canonicalFolder($0.folder).path }
                disks.append(TargetDisk(isVaultDisk: false, available: path.flatMap(PathHelpers.availableCapacityBytes)))
            }
            disks[index].folders.append(vault.pathInVault(folder))
            disks[index].transferBytes += bytes
        }

        for index in disks.indices {
            let disk = disks[index]
            let buffer = disk.folders.isEmpty
                ? min(options.nasSafetyBufferBytes, Self.indexReserveBytes)
                : max(options.nasSafetyBufferBytes, disk.transferBytes / 20)
            disks[index].buffer = buffer
            guard let available = disk.available, available < disk.transferBytes + buffer else { continue }
            let name = disk.folders.map(MessageText.singleLine).joined(separator: " and ")
            warnings.append(SafetyWarning(
                severity: .blocking,
                title: "Insufficient space on \(disk.isVaultDisk ? "network share" : "the disk with \(name)")",
                detail: "\(disk.isVaultDisk ? "" : "Some files go to another disk than the rest of the vault. ")Need \(ByteFormatting.format(disk.transferBytes)) plus \(ByteFormatting.format(buffer)) safety buffer\(disk.isVaultDisk ? "" : " there"), but only \(ByteFormatting.format(available)) is available."
            ))
        }
        return (disks, warnings)
    }

    private static func incompleteFilesWarning(about model: LocalModel) -> SafetyWarning {
        SafetyWarning(
            severity: .warning,
            title: "Incomplete files detected in \(MessageText.singleLine(model.displayName))",
            detail: "This model contains .incomplete/.part files or missing blobs. Archiving it will preserve its current incomplete state."
        )
    }

    /// Says so if `model` is in use, or may be.
    private func processWarnings(about model: LocalModel) async -> [SafetyWarning] {
        let name = MessageText.singleLine(model.displayName)
        let pathsToCheck: [String]
        if model.providerId == .ollama {
            pathsToCheck = Array(Set([model.fullPath] + model.files.compactMap(\.absolutePath)))
        } else {
            pathsToCheck = [model.fullPath] + HuggingFaceSharedBlobStore.storeBlobs(of: model).map(\.path)
        }
        let check = await ProcessGuard.inspect(
            providerId: model.providerId,
            processNames: registry.provider(for: model.providerId)?.runningProcessNames ?? [],
            targetPaths: pathsToCheck,
            modelDisplayName: model.displayName
        )
        if !check.ollamaLoadedModels.isEmpty {
            return [SafetyWarning(
                severity: .warning,
                title: "\(name) is currently loaded in Ollama",
                detail: "Unload or stop Ollama before removing local weights to avoid inference errors."
            )]
        } else if !check.openFileProcesses.isEmpty {
            return [SafetyWarning(
                severity: .warning,
                title: "Open file handles detected on \(name)",
                detail: "Processes holding files open: \(check.openFileProcesses.joined(separator: ", "))."
            )]
        } else if !check.runningAppNames.isEmpty {
            return [SafetyWarning(
                severity: .info,
                title: "\(model.providerId.displayName) is currently running",
                detail: "Running process(es): \(check.runningAppNames.joined(separator: ", ")). Files do not appear locked."
            )]
        }
        return []
    }

    /// Says which of `models` won't be archived by themselves, and why.
    private static func warnings(about overlaps: OverlappingModels, among models: [LocalModel]) -> [SafetyWarning] {
        func name(_ index: Int) -> String { MessageText.singleLine(models[index].displayName) }
        // Names such as "models" don't tell much.
        func nameAndPath(_ index: Int) -> String {
            "\(name(index)) (\(MessageText.singleLine(PathHelpers.abbreviateHome(models[index].fullPath))))"
        }
        let ofParts = overlaps.parts.sorted { $0.key < $1.key }.map { container, parts in
            let names = parts.map(name).joined(separator: ", ")
            return SafetyWarning(
                severity: .warning,
                title: "\(parts.count == 1 ? names : "\(parts.count) selected models") will be archived as part of \(name(container))",
                detail: "\(nameAndPath(container)) is selected too and has all the files of \(names). It gets one archive, which can only be restored as a whole. To archive \(parts.count == 1 ? names : "one of them") separately, select it without \(name(container))."
            )
        }
        return ofParts + overlaps.conflicts.map { index, other in
            SafetyWarning(
                severity: .blockingModel,
                title: "\(name(index)) can't be archived together with \(name(other))",
                detail: "Removing one of them from this Mac would also remove files of the other. Archive \(nameAndPath(index)) after this, once you have rescanned."
            )
        }
    }

    /// How many models use each blob now, for `ProviderRegistry.holderCounts`, and the blobs of `models` that cleanup will
    /// keep because that can't be established, by path.
    private static func ollamaBlobUse(
        of models: [LocalModel]
    ) -> (refCounts: [Data: [String: Int]], keptPaths: Set<String>, warnings: [SafetyWarning]) {
        var refCounts: [Data: [String: Int]] = [:]
        var keptPaths: Set<String> = []
        var warnings: [SafetyWarning] = []
        let modelsByRoot = Dictionary(grouping: models.filter { $0.providerId == .ollama }) { Data($0.rootPath.utf8) }
        for (root, models) in modelsByRoot.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            let rootPath = models[0].rootPath
            do {
                refCounts[root] = try OllamaProvider.liveLocalBlobRefCounts(
                    in: rootPath, otherFolders: models[0].otherOllamaFolders
                )
            } catch {
                keptPaths.formUnion(models.flatMap { model in model.files.filter(model.isInSharedStore).compactMap(\.absolutePath) })
                let detail = "\(error.localizedDescription) A model there might need the same files as this selection, so those will stay on disk. To free the space, first repair or delete what can't be read."
                // Folders with the same `blobs` have the same problem.
                guard !warnings.contains(where: { $0.detail == detail }) else { continue }
                warnings.append(SafetyWarning(severity: .warning, title: "Ollama files will stay on Mac", detail: detail))
            }
        }
        return (refCounts, keptPaths, warnings)
    }

    /// Says which archives need shared files of `models`, so that cleanup will keep those.
    private static func warnings(
        about needed: SharedFilesNeededByArchives, by archives: KnownArchives, whenArchiving models: [LocalModel]
    ) -> [SafetyWarning] {
        switch archives.error {
        case nil, VaultStoreError.vaultNotMounted?:
            break // If there is no vault yet, there are no archives.
        case let error?:
            return [SafetyWarning(
                severity: .warning,
                title: "Shared Hugging Face files will stay on Mac",
                detail: "Not every archive on the share can be read. One of them might need the shared files, so none will be deleted. (\(MessageText.message(of: error)))"
            )]
        }

        return needed.needs(whenArchiving: models).compactMap { need in
            guard let archive = need.archive else { return nil }
            let name = MessageText.singleLine(archive.manifest.displayName)
            let advice = if let unlistedFolder = archive.unlistedFolder {
                " The archive isn't in the share's index, so it isn't shown in the app. It's in \(MessageText.singleLine(unlistedFolder))."
            } else if !archive.differentManifests.isEmpty {
                // Restoring uses the index. If that leaves out links, archiving the restored model would lose them for good.
                " The archive's details in the share's index and in \(MessageText.singleLine(archive.manifest.archiveFolderRelativePath)) don't match, so restoring it may give an incomplete model."
            } else if archive.manifest.isFixedByArchivingAgain {
                " To fix the archive, restore \(name) and archive it again."
            } else {
                ""
            }
            return SafetyWarning(
                severity: .warning,
                title: "The archive of \(name) needs files on this Mac",
                detail: "It holds only links to \(need.paths.count) shared file(s) of this selection, so those will stay on disk.\(advice)"
            )
        }
    }

    public func preflightRestore(
        manifests: [ArchiveManifest],
        options: TransferOptions = TransferOptions()
    ) async -> PreFlightReport {
        var warnings: [SafetyWarning] = []
        var dryRun: [DryRunOperation] = []

        if !vault.isAccessible {
            warnings.append(SafetyWarning(
                severity: .blocking,
                title: "Network share is not mounted",
                detail: "Mount \(vault.rootURL.path) to restore archived models."
            ))
        }

        var totalTransferBytes: Int64 = 0
        var bytesRequiredByVolume: [String: (probePath: String, bytes: Int64)] = [:]
        var seenRestoreOllamaBlobs = Set<String>()
        var destinations = Set<RestorePlace>()

        for manifest in manifests {
            let name = MessageText.singleLine(manifest.displayName)
            let destRoot = PathHelpers.expandTilde(manifest.originalRoot, home: options.restoreHomeDirectory)
            let destURL = URL(fileURLWithPath: destRoot, isDirectory: true).appendingPathComponent(manifest.originalRelativePath)
            let destPath = destURL.path
            var resolvedDestURL = destURL
            var throughLeafLink = false
            if manifest.providerId != .ollama {
                switch Self.resolveRestoreDestination(for: destURL, isSingleFile: manifest.isSingleFile) {
                case .resolved(let resolved, let leafLink):
                    resolvedDestURL = resolved
                    throughLeafLink = leafLink
                case .unusableLink(let link, let target, let detail):
                    warnings.append(Self.unusableRestoreLinkWarning(modelName: manifest.displayName, link: link, target: target, detail: detail))
                    continue
                case .nonDirectoryParent(let path):
                    warnings.append(Self.nonDirectoryParentWarning(modelName: manifest.displayName, path: path))
                    continue
                }
            }
            var places: Set = [RestorePlace(resolvedDestURL)]
            if manifest.providerId == .ollama {
                // Ollama keeps a model's manifest in one of several places, and restoring a model deletes those in the others.
                let pathInID = OllamaModelName.pathInID(ofManifestAt: manifest.originalRelativePath)
                places.insert(RestorePlace(URL(fileURLWithPath: destRoot).appendingPathComponent(pathInID)))
            }
            defer { destinations.formUnion(places) }
            if !destinations.isDisjoint(with: places) {
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "Another selected archive would be restored to the same place as \(name)",
                    detail: "Both go to \(MessageText.singleLine(resolvedDestURL.path)), so one would replace the other. Restore one of them, move it somewhere else, and then restore the other."
                ))
            }
            let exactPath = destRoot + "/" + manifest.originalRelativePath
            if !PathHelpers.isOpenedByFileManager(exactPath) {
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "\(name) can't be restored to its own place",
                    detail: "The disk tells apart names that differ only in how an accent is encoded, and macOS can't open \(MessageText.singleLine(exactPath)) there by its name. It would use another name, which another model may have. To restore this archive, first move what has either name somewhere else."
                ))
            }
            // An Ollama model's local copy may have its manifest in another place.
            var localCopyPath = FileManager.default.fileExists(atPath: resolvedDestURL.path) ? destPath : nil
            if manifest.providerId == .ollama, localCopyPath == nil || PathHelpers.isDirectory(at: URL(fileURLWithPath: destPath)) {
                localCopyPath = OllamaProvider.manifestPaths(ofModelAt: manifest.originalRelativePath, in: destRoot)
                    .map { destRoot + "/" + $0 }.first(where: FileManager.default.fileExists)
            }
            let hasLocalCopy = localCopyPath != nil
            let aliasPaths = throughLeafLink ? [
                destPath,
                PathHelpers.canonicalFolder(destURL.deletingLastPathComponent()).appendingPathComponent(destURL.lastPathComponent).path
            ] : []
            let linkTargets = RestoredLinkTargets(modelURL: resolvedDestURL, links: manifest.symlinks)
            let unarchived = throughLeafLink
                ? manifest.unarchivedFiles(atRepoPath: resolvedDestURL.path, aliasPaths: aliasPaths, restoredTargets: linkTargets)
                : manifest.unarchivedFiles(inRoot: destRoot, restoredTargets: linkTargets)
            let missingCount = Self.missingFiles(
                among: unarchived, of: manifest, afterReplacing: [destPath, resolvedDestURL.path]
            ).count
            let wouldReplaceWithIncomplete = hasLocalCopy && missingCount > 0
            if missingCount > 0 {
                warnings.append(SafetyWarning(
                    severity: wouldReplaceWithIncomplete ? .blocking : .warning,
                    title: wouldReplaceWithIncomplete
                        ? "Restoring \(name) would replace the local copy with an incomplete one"
                        : "\(name) will be incomplete after restoring",
                    detail: "The archive holds only links to \(unarchived.count) file(s), and \(missingCount) of those are not on this Mac."
                ))
            } else if !unarchived.isEmpty {
                let advice = manifest.isFixedByArchivingAgain ? " Archive it again afterwards to save them." : ""
                warnings.append(SafetyWarning(
                    severity: .warning,
                    title: "The archive of \(name) is incomplete",
                    detail: "It holds only links to \(unarchived.count) file(s). Those are still on this Mac, so the restored model will work.\(advice)"
                ))
            }
            let lost = (try? Self.localItemsLost(byReplacing: resolvedDestURL, with: manifest)) ?? LostLocalItems()
            let unarchivedLocalPaths = lost.paths
            if !unarchivedLocalPaths.isEmpty {
                let item = Self.unarchivableItem(
                    at: resolvedDestURL.path, providerId: manifest.providerId, displayName: manifest.displayName
                )
                let examples = unarchivedLocalPaths.prefix(3).map(MessageText.singleLine).joined(separator: ", ")
                var problem = "aren't in the archive, such as \(examples)"
                var advice = item.map { "The model can't be archived again as it is. \($0.problem)" }
                    ?? "Archiving the model again would save them on the share, but replaces this archive, along with any files that only it has."
                if let name = lost.secondNames.first.map(MessageText.singleLine) {
                    problem = "restoring wouldn't bring back, such as one of the two named \(name)"
                    advice = "Those two names differ only in how an accent is encoded. An archive can have only one of them, so the model can't be archived again with both."
                }
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "Restoring \(name) would delete local files that its archive lacks",
                    detail: "The local copy has \(unarchivedLocalPaths.count) file(s) or link(s) that \(problem). To restore this archive and keep them, first move the local copy somewhere else. \(advice)"
                ))
            }
            if let closedFolder = lost.closedFolder {
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "Restoring \(name) would delete a folder that can't be opened",
                    detail: "\(MessageText.singleLine(closedFolder.path)) can't be opened, so it may hold files that the archive lacks: \(closedFolder.reason) To restore this archive, first move the local copy somewhere else. Or change the folder's permissions and check what is in it, because restoring replaces the whole local copy."
                ))
            }
            let isFileInPlaceOfFolder = Self.isFileInPlaceOfFolder(at: resolvedDestURL, for: manifest)
            if isFileInPlaceOfFolder {
                warnings.append(SafetyWarning(
                    severity: .blocking,
                    title: "Restoring \(name) would delete a file that is in the place of its folder",
                    detail: "\(MessageText.singleLine(resolvedDestURL.path)) is a file, not the model's folder. To restore this archive, first move that file somewhere else."
                ))
            }
            if let localCopyPath, !wouldReplaceWithIncomplete, unarchivedLocalPaths.isEmpty, lost.closedFolder == nil, !isFileInPlaceOfFolder {
                warnings.append(SafetyWarning(
                    severity: .warning,
                    title: "Local copy already exists for \(name)",
                    detail: "\(MessageText.singleLine(localCopyPath)) already exists and will be safely replaced after verification."
                ))
            }

            // Compute actual bytes to restore (reusing existing local Ollama blobs & deduplicating within the batch)
            let manifestBytesToRestore: Int64
            if manifest.providerId == .ollama {
                var needed: Int64 = 0
                let localBlobsDir = URL(fileURLWithPath: destRoot).appendingPathComponent("blobs", isDirectory: true)
                for file in manifest.files {
                    if file.relativePath.hasPrefix("blobs/") {
                        let blobName = String(file.relativePath.dropFirst("blobs/".count))
                        let dedupKey = "\(destRoot)::\(blobName)"
                        let localBlobURL = localBlobsDir.appendingPathComponent(blobName)
                        if (try? await hasOwnCopy(ofBlob: file, at: localBlobURL)) == true { continue }
                        if seenRestoreOllamaBlobs.insert(dedupKey).inserted {
                            needed += file.sizeBytes
                        }
                    } else {
                        needed += file.sizeBytes
                    }
                }
                manifestBytesToRestore = needed
            } else {
                manifestBytesToRestore = manifest.totalBytes
            }

            totalTransferBytes += manifestBytesToRestore

            // Resolve nearest existing ancestor of the destination so space is checked on the ACTUAL destination volume (F7)
            // An Ollama model's `blobs/` may be a link to another disk. Its manifests are too small to check another disk for.
            let spaceTarget = manifest.providerId == .ollama ? destRoot + "/blobs" : resolvedDestURL.path
            // For a link, the free space would be that of the disk with the link.
            let probePath = Self.nearestExistingAncestor(of: spaceTarget).map { PathHelpers.canonicalFolder(URL(fileURLWithPath: $0)).path }
                ?? options.restoreHomeDirectory
            let volumeKey = VolumeInspector.inspect(path: probePath)?.mountPath ?? probePath
            let existingEntry = bytesRequiredByVolume[volumeKey]
            bytesRequiredByVolume[volumeKey] = (probePath, (existingEntry?.bytes ?? 0) + manifestBytesToRestore)

            dryRun.append(DryRunOperation(
                verb: "RESTORE+VERIFY",
                source: manifest.archiveFolderRelativePath,
                destination: manifest.providerId == .ollama ? destPath : resolvedDestURL.path,
                bytes: manifestBytesToRestore,
                note: "\(manifest.files.count) files, \(manifest.symlinks.count) symlinks to reconstruct"
            ))
        }

        let buffer = options.localRestoreSafetyBufferBytes
        var primaryAvail: Int64?
        var primaryFreeAfter: Int64?

        for (volumeMount, req) in bytesRequiredByVolume.sorted(by: { $0.key < $1.key }) {
            if let avail = PathHelpers.availableCapacityBytes(at: req.probePath) {
                let freeAfter = avail - req.bytes
                if primaryFreeAfter == nil || freeAfter < primaryFreeAfter! {
                    primaryAvail = avail
                    primaryFreeAfter = freeAfter
                }
                if avail < req.bytes + buffer {
                    let shownVolume = MessageText.singleLine(volumeMount)
                    warnings.append(SafetyWarning(
                        severity: .blocking,
                        title: "Insufficient disk space on \(shownVolume) to restore",
                        detail: "Need \(ByteFormatting.format(req.bytes)) plus \(ByteFormatting.format(buffer)) safety buffer on \(shownVolume), but only \(ByteFormatting.format(avail)) is available."
                    ))
                }
            }
        }

        return PreFlightReport(
            direction: .restore,
            modelNames: manifests.map(\.displayName),
            totalTransferBytes: totalTransferBytes,
            reclaimableLocalBytes: 0,
            targetAvailableBytes: primaryAvail,
            targetFreeAfterBytes: primaryFreeAfter,
            requiredSafetyBufferBytes: buffer,
            warnings: warnings,
            dryRunOperations: dryRun
        )
    }

    /// Where a restored model goes, to tell whether one would replace another. Two paths can lead to the same place: a Mac's own
    /// disks ignore case and how accents are encoded, and there can be a link on the way to an Ollama folder.
    private struct RestorePlace: Hashable {
        /// The nearest folder above it that is there already.
        private let folder: FileIdentity?
        /// From that folder on, and the same for names that are the same on its volume.
        private let names: [Data]

        init(_ url: URL) {
            var folderURL = url.deletingLastPathComponent()
            var names = [url.lastPathComponent]
            var info = try? fileStatus(folderURL.path, followLinks: true)
            while info == nil, folderURL.path != "/" {
                names.append(folderURL.lastPathComponent)
                folderURL.deleteLastPathComponent()
                info = try? fileStatus(folderURL.path, followLinks: true)
            }
            // Of a link, these would be the values of the volume with the link.
            let volume = try? PathHelpers.canonicalFolder(folderURL)
                .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey, .volumeIsLocalKey])
            let ignoresCase = volume?.volumeSupportsCaseSensitiveNames != true
            // `URL` puts accents after their letters already, but leaves others such as the sign for kelvin, which is a K to a
            // Mac's own disks. A network share may tell those apart.
            let ignoresEncoding = volume?.volumeIsLocal != false
            folder = info.map(FileIdentity.init)
            self.names = names.map { name in
                let name = ignoresCase ? VaultStore.ignoringCase(name) : name
                return Data((ignoresEncoding ? name.precomposedStringWithCanonicalMapping : name).utf8)
            }
        }
    }

    enum RestoreDestination {
        /// The concrete path where the model will be placed, and whether the final path component itself was a symlink.
        case resolved(url: URL, throughLeafLink: Bool)
        /// A symlink along the path (or at the leaf) cannot be restored through.
        case unusableLink(link: String, target: String, detail: String)
        /// An existing non-directory (such as a regular file) occupies a parent folder along the path.
        case nonDirectoryParent(path: String)
    }

    private static func unusableRestoreLinkWarning(modelName: String, link: String, target: String, detail: String) -> SafetyWarning {
        SafetyWarning(
            severity: .blocking,
            title: "Can't restore \(MessageText.singleLine(modelName)) through link",
            detail: "\(MessageText.singleLine(link)) is a link to \(MessageText.singleLine(target)) (\(detail)). Connect the disk or remove the link, then try again."
        )
    }

    private static func nonDirectoryParentWarning(modelName: String, path: String) -> SafetyWarning {
        SafetyWarning(
            severity: .blocking,
            title: "Can't restore \(MessageText.singleLine(modelName))",
            detail: "\(MessageText.singleLine(path)) is not a folder, so the model can't be restored inside it."
        )
    }

    /// Resolves symlinks along a non-Ollama restore destination so a model whose folder, parent folder, or file is a symlink
    /// (working or broken after cleanup) is restored where the link leads. Blocks if an intermediate link is broken, if a
    /// leaf link's target folder can't be found, if links loop or lead to an ancestor folder, or if a single-file model's link
    /// requires a folder. Also blocks if `FileManager` would open something else than what a link leads to, because restoring
    /// could then replace another model: see `PathHelpers.isOpenedByFileManager`. `place` is there for tests.
    static func resolveRestoreDestination(
        for url: URL, isSingleFile: Bool, place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
    ) -> RestoreDestination {
        let fm = FileManager.default
        let notOpened = "its disk tells apart names that differ only in how an accent is encoded, and macOS can't open what it leads to by its name"
        func folderLeadingToOpenedPath(_ url: URL) -> URL? {
            PathHelpers.followingLinks(url, place: place).flatMap { PathHelpers.isOpenedByFileManager($0.path, place: place) ? $0 : nil }
        }
        let allComponents = PathHelpers.components(url.path)
        guard !allComponents.isEmpty else {
            return .unusableLink(link: url.path, target: url.path, detail: "cannot restore to the root folder")
        }

        let parentComponents = Array(allComponents.dropLast())
        let leafName = String(allComponents.last!)
        var location = URL(fileURLWithPath: "/")

        for (index, part) in parentComponents.enumerated() {
            if part == "." { continue }
            if part == ".." {
                location.deleteLastPathComponent()
                continue
            }
            let next = location.appendingPathComponent(String(part))
            let entry: stat
            do {
                entry = try fileStatus(next.path, followLinks: false)
            } catch let error as POSIXError where error.code == .ENOENT {
                var remaining = location
                for rest in parentComponents[index...] {
                    remaining.appendPathComponent(String(rest))
                }
                remaining.appendPathComponent(leafName)
                return .resolved(url: remaining, throughLeafLink: false)
            } catch {
                var remaining = location
                for rest in parentComponents[index...] {
                    remaining.appendPathComponent(String(rest))
                }
                remaining.appendPathComponent(leafName)
                return .resolved(url: remaining, throughLeafLink: false)
            }

            if entry.st_mode & S_IFMT == S_IFLNK {
                let target = (try? fm.destinationOfSymbolicLink(atPath: next.path)) ?? ""
                if let resolved = try? fileStatus(next.path, followLinks: true), resolved.st_mode & S_IFMT == S_IFDIR {
                    guard let folder = folderLeadingToOpenedPath(next) else {
                        return .unusableLink(link: next.path, target: target, detail: notOpened)
                    }
                    location = folder
                } else {
                    return .unusableLink(link: next.path, target: target, detail: "the folder it leads to can't be found")
                }
            } else if entry.st_mode & S_IFMT == S_IFDIR {
                location = next
            } else {
                return .nonDirectoryParent(path: next.path)
            }
        }

        var currentParent = location
        var current = currentParent.appendingPathComponent(leafName)
        guard let leafStat = try? fileStatus(current.path, followLinks: false), leafStat.st_mode & S_IFMT == S_IFLNK else {
            return .resolved(url: current, throughLeafLink: false)
        }

        // Collect all ancestor directories so a link can never point to a folder above itself (e.g. `..` or `/`).
        var ancestorIdentities: Set<FileIdentity> = []
        var ancestor = currentParent
        while let info = try? fileStatus(ancestor.path, followLinks: true) {
            guard ancestorIdentities.insert(FileIdentity(info)).inserted else { break }
            ancestor.deleteLastPathComponent()
        }

        let firstLinkPath = current.path
        let firstTarget = (try? fm.destinationOfSymbolicLink(atPath: current.path)) ?? ""
        var requiresDirectory = false
        var linksFollowed = 0

        while let info = try? fileStatus(current.path, followLinks: false), info.st_mode & S_IFMT == S_IFLNK {
            linksFollowed += 1
            if linksFollowed > Int(MAXSYMLINKS) {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "too many links")
            }
            guard let target = try? fm.destinationOfSymbolicLink(atPath: current.path) else {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "the link can't be read")
            }
            if target.unicodeScalars.last == "/" {
                requiresDirectory = true
            }
            if isSingleFile && requiresDirectory {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "the link ends with a slash, so it can only lead to a folder")
            }

            var trimmedScalars = target.unicodeScalars[...]
            while trimmedScalars.last == "/" {
                trimmedScalars = trimmedScalars.dropLast()
            }
            let trimmedTarget = String(trimmedScalars)
            let targetParts = PathHelpers.components(trimmedTarget)
            guard !trimmedTarget.isEmpty, let targetLeaf = targetParts.last, targetLeaf != ".", targetLeaf != ".." else {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "the link doesn't name a file or folder that can be replaced")
            }

            let targetParentParts = targetParts.dropLast()
            let parentBase = PathHelpers.isAbsolute(target) ? URL(fileURLWithPath: "/") : currentParent
            let parentPath: String
            if targetParentParts.isEmpty {
                parentPath = parentBase.path
            } else {
                let prefix = parentBase.path == "/" ? "" : parentBase.path
                parentPath = prefix + "/" + targetParentParts.joined(separator: "/")
            }

            guard let parentInfo = try? fileStatus(parentPath, followLinks: true),
                  parentInfo.st_mode & S_IFMT == S_IFDIR else {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "its folder can't be found")
            }
            guard let folder = folderLeadingToOpenedPath(PathHelpers.url(ofItemAt: parentPath, place: place)),
                  PathHelpers.isOpenedByFileManager(folder.path + "/" + targetLeaf, place: place) else {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: notOpened)
            }
            currentParent = folder
            current = currentParent.appendingPathComponent(String(targetLeaf))
        }

        if let resolvedInfo = try? fileStatus(current.path, followLinks: false) {
            if ancestorIdentities.contains(FileIdentity(resolvedInfo)) {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "it leads to a folder above the link")
            }
            if isSingleFile && resolvedInfo.st_mode & S_IFMT == S_IFDIR {
                return .unusableLink(link: firstLinkPath, target: firstTarget, detail: "it leads to a folder instead of a file")
            }
        }
        return .resolved(url: current, throughLeafLink: true)
    }

    /// The paths of the `unarchived` files of `archive` that won't be there once the local copy at `repoPaths` has been
    /// replaced.
    private static func missingFiles(
        among unarchived: [(link: SymlinkRecord, path: String)], of archive: ArchiveManifest, afterReplacing repoPaths: [String]
    ) -> [String] {
        unarchived.filter { link, path in
            // A link that ends in a slash or "/." works only if it leads to a folder, but `path` leaves that ending out. If the
            // link may lead somewhere else than `path`, what is at `path` doesn't matter.
            let endsLikeFolder = link.target.unicodeScalars.last == "/" || PathHelpers.components(link.target).last == "."
            let needsFolder = endsLikeFolder && archive.leadsWhereItsNameSays(link)
            return !willWork(link, leadingTo: needsFolder ? path + "/" : path, afterReplacing: repoPaths)
        }.map(\.path)
    }

    /// What would be lost if an archive replaced the local copy of a model.
    private struct LostLocalItems {
        /// Files and working links, by their relative paths.
        var paths: [String] = []
        /// Those of `paths` that are a second hard link, whose name differs only in how an accent is encoded from that of another
        /// one. Both have the same path here. Restoring brings back only one of them, whatever the archive has.
        var secondNames: [String] = []
        /// A folder that can't be opened, so what is in it isn't known. `reason` is escaped. It counts even if it is an unfinished
        /// download: removing the local copy would fail there, after other files of it have been deleted.
        var closedFolder: (path: String, reason: String)?
    }

    /// The files and working links in the folder at `url`, the local copy of a model, that would be lost if `archive` replaced
    /// it, because the archive has nothing at their paths. Older versions left out files in packages such as `.mlpackage`.
    /// Leaves out empty files and unfinished downloads, so that a damaged copy can be replaced. An Ollama model isn't a folder,
    /// and restoring one keeps files that the archive lacks.
    private static func localItemsLost(byReplacing url: URL, with archive: ArchiveManifest) throws -> LostLocalItems {
        guard archive.providerId != .ollama, PathHelpers.isDirectory(at: url) else { return LostLocalItems() }
        var unrecordedLinks: [String] = []
        var closedFolders: [(path: String, reason: String)] = []
        // Removing the local copy also removes folders that a walk ignores, and would fail at one of those too.
        let walk = try PathHelpers.walkDirectory(
            rootURL: url, opensIgnoredFolders: true,
            onUnopened: { if !UnopenedFolders.isMissing($1) { closedFolders.append(($0.path, MessageText.message(of: $1))) } },
            onUnrecordedLink: { unrecordedLinks.append($0) }
        )
        let closedFolder = closedFolders.min { $0.path < $1.path }
        let linkPaths = walk.symlinks.map(\.linkPath) + unrecordedLinks
        let files = walk.files.filter { $0.sizeBytes > 0 }.map(\.relativePath)
        let links = linkPaths.filter { link in
            // Not with `FileManager`, which can look at another link whose path only encodes an accent in another way.
            (try? fileStatus(url.path + "/" + link, followLinks: true)) != nil
        }
        // An edited manifest can have paths such as `./<name>`. A path with `..` matches nothing, because it can lead out of the
        // folder or, after a link, to another place than its name says.
        let archivedPaths = (archive.files.map(\.relativePath) + archive.symlinks.map(\.linkPath))
            .map { PathHelpers.components($0).filter { $0 != "." }.joined(separator: "/") }
        // Compared by their bytes, because some file systems, unlike a Mac's own, tell two encodings of an accent apart.
        let archivedBytes = Set(archivedPaths.map { Array($0.utf8) })
        let localPaths = (files + links).filter { path in
            // Safari's unfinished downloads are folders. A folder such as `experiments.tmp` can hold finished files.
            let names = PathHelpers.components(path).map { $0.lowercased() }
            return !PathHelpers.isIncompleteFile(name: names.last ?? "") && !names.dropLast().contains { $0.hasSuffix(".download") }
        }
        var firstNames: Set<[UInt8]> = []
        let secondNames = localPaths.filter { !firstNames.insert(Array($0.utf8)).inserted }.sorted()
        let unarchived = firstNames.subtracting(archivedBytes).map { String(decoding: $0, as: UTF8.self) }
        guard !unarchived.isEmpty else { return LostLocalItems(paths: secondNames, secondNames: secondNames, closedFolder: closedFolder) }
        // An archived path that differs only in case or in how it encodes an accent is the same file if the volume ignores that.
        // If the folder lists both paths, they are two names, even if those are hard links to one file.
        let listedBytes = Set((walk.files.map(\.relativePath) + linkPaths).map { Array($0.utf8) })
        let volume = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let comparable = volume?.volumeSupportsCaseSensitiveNames == true ? { $0 } : VaultStore.ignoringCase
        let spellings = Dictionary(grouping: archivedPaths.filter { !listedBytes.contains(Array($0.utf8)) }, by: comparable)
        let lost = unarchived.filter { path in
            itemIdentities(of: spellings[comparable(path)] ?? [], in: url)
                .isDisjoint(with: itemIdentities(of: [path], in: url))
        }
        return LostLocalItems(paths: (lost + secondNames).sorted(), secondNames: secondNames, closedFolder: closedFolder)
    }

    /// Whether there is a file at `url`, where the folder of the model in `archive` goes. It isn't the model's, so restoring
    /// must not delete it, unless it is empty.
    private static func isFileInPlaceOfFolder(at url: URL, for archive: ArchiveManifest) -> Bool {
        archive.providerId != .ollama && !archive.isSingleFile
            && FileManager.default.fileExists(atPath: url.path) && !PathHelpers.isDirectory(at: url)
            && PathHelpers.fileAttributes(at: url).size > 0
    }

    /// Whether an archived link will work once the local copy at `repoPaths` has been replaced. It must lead to a file
    /// without going through that copy. A link that isn't in `blobs/` may also lead to a folder, such as a whole
    /// snapshot, if every entry in it leads to such a file.
    private static func willWork(_ link: SymlinkRecord, leadingTo path: String, afterReplacing repoPaths: [String]) -> Bool {
        guard let target = resolve(path, avoiding: repoPaths) else { return false }
        guard PathHelpers.isDirectory(atPath: target) else { return true }
        let isBlobLink = URL(fileURLWithPath: "/" + link.linkPath).standardizedFileURL.path.hasPrefix("/blobs/")
        let folder = PathHelpers.url(ofItemAt: target)
        guard !isBlobLink,
              let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] else {
            return false
        }
        // Entries of real folders are listed too. A linked folder's are not, so that counts as not working.
        let leaves = entries.filter { PathHelpers.isSymlink(at: $0) || !PathHelpers.isDirectory(at: $0) }
        return !leaves.isEmpty && leaves.allSatisfy { leaf in
            guard let file = resolve(leaf.path, avoiding: repoPaths) else { return false }
            return !PathHelpers.isDirectory(atPath: file)
        }
    }

    /// Where `path` leads after following every link, or nil if that's nowhere or the way there goes through any of `avoidedPaths`.
    /// Doesn't use `FileManager` or `URL`, which can look at another item whose path only encodes an accent in another way: a
    /// restored link leads to the one that its archived target names.
    private static func resolve(_ path: String, avoiding avoidedPaths: [String]) -> String? {
        // A link can have hard links elsewhere, which are the same item, so the folder it's in counts too.
        let avoidedPlaces = Set(avoidedPaths.compactMap(PathHelpers.place(ofItemAt:)))
        // The parts of a path, last one first. A slash at the end means the same as "/.": only a folder can be there.
        func parts(_ path: String) -> [Substring] {
            PathHelpers.components(path.unicodeScalars.last == "/" ? path + "." : path).reversed()
        }
        var remaining = parts(path)
        var folders: [Substring] = []
        var location: String { "/" + folders.joined(separator: "/") }
        var linksFollowed = 0

        while let part = remaining.popLast() {
            guard PathHelpers.isDirectory(atPath: location) else { return nil }
            if part == "." { continue }
            if part == ".." { _ = folders.popLast(); continue }
            folders.append(part)
            guard let item = try? fileStatus(location, followLinks: false),
                  let place = PathHelpers.place(ofItemAt: location), !avoidedPlaces.contains(place) else { return nil }
            guard item.st_mode & S_IFMT == S_IFLNK else { continue }
            linksFollowed += 1
            guard linksFollowed <= Int(MAXSYMLINKS), let target = PathHelpers.linkTarget(at: location) else { return nil }
            if PathHelpers.isAbsolute(target) { folders = [] } else { folders.removeLast() }
            remaining += parts(target)
        }
        return location
    }

    private static func pruneStaleStagedFiles(in rootDir: URL, keepingRelativePaths allowed: Set<String>) {
        let fm = FileManager.default
        guard let walk = try? PathHelpers.walkDirectory(rootURL: rootDir) else { return }
        for file in walk.files where !allowed.contains(file.relativePath) {
            if let abs = file.absolutePath {
                try? fm.removeItem(atPath: abs)
                var parent = URL(fileURLWithPath: abs).deletingLastPathComponent().standardizedFileURL
                let stop = rootDir.standardizedFileURL
                while parent.path != stop.path && parent.path.hasPrefix(stop.path + "/") {
                    let contents = (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
                    if contents.isEmpty {
                        try? fm.removeItem(at: parent)
                        parent = parent.deletingLastPathComponent()
                    } else {
                        break
                    }
                }
            }
        }
    }

    private static func nearestExistingAncestor(of path: String) -> String? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: path)
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
        return current.path
    }

    // MARK: - Archive Transaction

    /// Archives a single local model to the NAS with full SHA-256 verification and atomic commit before local cleanup.
    /// `onWarning` gets a message for the user about each older archive of the model that couldn't be deleted, or whose files
    /// may still be somewhere else: see `deleteArchive`. The new archive is saved by then, even if this throws later.
    public func archive(
        model: LocalModel,
        options: TransferOptions = TransferOptions(),
        jobId explicitJobId: String? = nil,
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil,
        onWarning: (@Sendable (String) async -> Void)? = nil
    ) async throws -> ArchiveManifest {
        let jobId = explicitJobId ?? Self.resumeJobId(for: model)
        sleepAssertion.acquire(reason: "ModelVault archiving \(MessageText.singleLine(model.displayName))")
        defer { sleepAssertion.release() }

        let startedAt = Date()
        let throttler = ChunkProgressThrottler(minIntervalMs: 250)
        var totalTransferred: Int64 = 0
        var totalReclaimed: Int64 = 0
        var cleanupResultNote = ""
        var auditId = UUID().uuidString

        @Sendable func emit(
            phase: TransferPhase,
            file: String? = nil,
            completedFiles: Int = 0,
            bytesProcessed: Int64 = 0,
            totalBytes: Int64 = model.totalBytes,
            speedOverride: Double? = nil,
            etaOverride: Double? = nil,
            message: String? = nil
        ) {
            let speed: Double
            if let speedOverride {
                speed = speedOverride
            } else if throttler.currentSpeed > 0 {
                speed = throttler.currentSpeed
            } else {
                let elapsed = max(0.01, Date().timeIntervalSince(startedAt))
                speed = bytesProcessed > 0 ? Double(bytesProcessed) / elapsed : 0
            }
            let eta: Double?
            if let etaOverride {
                eta = etaOverride
            } else if speed > 0 && totalBytes > bytesProcessed {
                eta = (Double(totalBytes - bytesProcessed) * 2.0) / speed
            } else {
                eta = nil
            }
            onProgress?(TransferProgress(
                jobId: jobId,
                modelName: model.displayName,
                providerId: model.providerId,
                direction: .archive,
                phase: phase,
                currentFile: file,
                completedFiles: completedFiles,
                totalFiles: model.files.count,
                bytesProcessed: bytesProcessed,
                totalBytes: totalBytes,
                bytesPerSecond: speed,
                estimatedSecondsRemaining: eta,
                message: message
            ))
        }

        do {
            // PHASE 1: Pre-Flight
            emit(phase: .preFlight, message: "Checking mount, space, and file safety")
            let vaultId = try vault.ensureInitialized().vaultId

            let preflight = await preflightArchive(
                models: [model],
                options: options,
                checkProcesses: false
            )
            // First, because the error of the pre-flight check wouldn't say what is wrong with the model.
            try Self.checkPaths(of: model)
            try Self.checkOllamaBlobs(of: model, files: model.files)
            if preflight.hasBlockingIssues {
                throw TransferError.preFlightBlocked(preflight.blockingWarnings)
            }

            guard !vault.isReservedForDeletions(jobId: jobId) else {
                throw TransferError.ioFailure(
                    path: vault.stagingDirectoryURL(for: jobId).path,
                    underlying: "A transfer can't use this name, because it is for archives that are being deleted."
                )
            }
            // Prepare staging directory and prune any obsolete files left over from a prior interrupted attempt (F6, F15).
            // It's on the disk where the files will stay, so the commit only renames the copies that were checked.
            func createStagingDirectory(into folder: URL) throws -> URL {
                do {
                    return try vault.createStagingDirectory(for: jobId, into: folder)
                } catch {
                    throw TransferError.ioFailure(path: folder.path, underlying: MessageText.message(of: error))
                }
            }
            let stagingDir = try createStagingDirectory(into: vault.archivesURL(for: model.providerId))
            let stagingPayloadDir = stagingDir.appendingPathComponent("payload", isDirectory: true)
            let stagingOllamaDir = try (model.providerId == .ollama ? createStagingDirectory(into: vault.ollamaBlobsRootURL) : stagingDir)
                .appendingPathComponent("ollama-blobs", isDirectory: true)
            try FileManager.default.createDirectory(at: stagingPayloadDir, withIntermediateDirectories: true)
            let expectedPayloadRelPaths = Set(model.files.filter { !(model.providerId == .ollama && $0.relativePath.hasPrefix("blobs/")) }.map(\.relativePath))
            Self.pruneStaleStagedFiles(in: stagingPayloadDir, keepingRelativePaths: expectedPayloadRelPaths)
            if model.providerId == .ollama {
                try FileManager.default.createDirectory(at: stagingOllamaDir, withIntermediateDirectories: true)
                let expectedBlobNames = Set(model.files.compactMap { $0.relativePath.hasPrefix("blobs/") ? String($0.relativePath.dropFirst("blobs/".count)) : nil })
                Self.pruneStaleStagedFiles(in: stagingOllamaDir, keepingRelativePaths: expectedBlobNames)
            }

            // Load existing resume checkpoints for this jobId (if resuming after disconnect)
            let existingCheckpoints = try await database.fetchCheckpoints(jobId: jobId)

            // PHASE 2 & 3: Per-file Staging (chunked copy + streaming SHA-256) + Immediate Independent Read-Back Verification (F_NOCACHE)
            // Verifying and checkpointing each file immediately ensures mid-transfer disconnects resume from the exact next file (F1).
            emit(phase: .staging, message: "Copying and verifying files on network share")
            var stagedFiles: [(record: ModelFileRecord, stagedURL: URL, computedSHA: String, isPooledOllamaBlob: Bool, alreadyInPool: Bool)] = []
            var verifiedRecords: [ModelFileRecord] = []
            var copiedBytesSoFar: Int64 = 0
            let requireUncached = options.verificationMode == .fullReadBackSHA256

            func verifyStagedFile(
                record: ModelFileRecord,
                stagedURL: URL,
                expectedSHA: String,
                completedFiles: Int,
                baseDisplayBytes: Int64,
                maxDisplayBytes: Int64,
                divisor: Int64
            ) async throws {
                try await faultHook.afterCopyBeforeVerify(relativePath: record.relativePath, destinationURL: stagedURL)
                let actualAttrs = PathHelpers.fileAttributes(at: stagedURL)
                if actualAttrs.size != record.sizeBytes {
                    throw TransferError.sizeMismatch(
                        file: record.relativePath,
                        expected: record.sizeBytes,
                        actual: actualAttrs.size
                    )
                }
                if requireUncached {
                    let verifyChunk = throttler.makeChunkHandler(
                        baseDisplayBytes: baseDisplayBytes,
                        maxDisplayBytes: maxDisplayBytes,
                        displayScaleDivisor: divisor,
                        totalDisplayBytes: model.totalBytes,
                        remainingIOMultiplier: 2.0
                    ) { displayBytes, speed, eta in
                        emit(
                            phase: .verifying,
                            file: record.relativePath,
                            completedFiles: completedFiles,
                            bytesProcessed: displayBytes,
                            speedOverride: speed,
                            etaOverride: eta,
                            message: "Verifying SHA-256 on share"
                        )
                    }
                    let readBack = try await FileHasher.hashFile(at: stagedURL, bypassCache: true, onChunk: verifyChunk)
                    if !readBack.uncachedReadUsed {
                        throw TransferError.uncachedVerificationUnavailable(file: record.relativePath)
                    }
                    if readBack.sizeBytes != record.sizeBytes {
                        throw TransferError.sizeMismatch(
                            file: record.relativePath,
                            expected: record.sizeBytes,
                            actual: readBack.sizeBytes
                        )
                    }
                    if readBack.sha256 != expectedSHA {
                        throw TransferError.verificationFailed(
                            file: record.relativePath,
                            expected: expectedSHA,
                            actual: readBack.sha256
                        )
                    }
                }
            }

            for (idx, file) in model.files.enumerated() {
                try Task.checkCancellation()

                guard let srcPath = file.absolutePath, FileManager.default.fileExists(atPath: srcPath) else {
                    throw TransferError.sourceMissing(file.absolutePath ?? file.relativePath)
                }
                let srcURL = URL(fileURLWithPath: srcPath)

                // Handle Ollama deduplicated blob pool
                if model.providerId == .ollama && file.relativePath.hasPrefix("blobs/") {
                    let blobName = String(file.relativePath.dropFirst("blobs/".count))
                    let poolURL = vault.ollamaBlobURL(for: blobName)
                    var expectedSHA = Self.expectedSHA(ofBlob: file)
                    // A linked manifest can have any name, so another archive may need a file with this name and other contents.
                    var isNameTaken = false
                    if try OllamaProvider.sha256(inBlobName: blobName) == nil && vault.exists(poolURL, followLinks: false) {
                        // Before comparing the files, so that a local file that is replaced after that isn't copied.
                        expectedSHA = try await FileHasher.hashFile(at: srcURL, bypassCache: false).sha256
                        isNameTaken = !((try? fileStatus(poolURL.path, followLinks: true)).map { Self.isLocalFile(file, $0) } ?? false)
                    }
                    if Self.isStored(file, at: poolURL) {
                        if let expectedSHA {
                            var verifiedPool: FileVerifyResult?
                            do {
                                verifiedPool = try await FileHasher.hashFile(at: poolURL, bypassCache: requireUncached)
                            } catch let error as CancellationError {
                                throw error
                            } catch {
                                // It can't be read, such as because of a bad block. So it's damaged, and the local file replaces
                                // it. If the share is gone instead, copying fails too.
                            }
                            if let verifiedPool, requireUncached && !verifiedPool.uncachedReadUsed {
                                throw TransferError.uncachedVerificationUnavailable(file: file.relativePath)
                            }
                            if verifiedPool?.sha256 == expectedSHA {
                                copiedBytesSoFar += file.sizeBytes
                                stagedFiles.append((file, poolURL, expectedSHA, true, true))
                                verifiedRecords.append(ModelFileRecord(
                                    relativePath: file.relativePath,
                                    absolutePath: nil,
                                    sizeBytes: file.sizeBytes,
                                    allocatedBytes: file.allocatedBytes,
                                    sha256: expectedSHA,
                                    modifiedAt: file.modifiedAt,
                                    accessedAt: file.accessedAt,
                                    isSharedBlob: file.isSharedBlob
                                ))
                                emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: copiedBytesSoFar, message: "Reused verified Ollama blob on share")
                                continue
                            }
                        }
                    }

                    guard !isNameTaken else {
                        throw TransferError.ioFailure(
                            path: poolURL.path,
                            underlying: "The vault has another file with this name, and another archive may need it. Local copy was NOT touched."
                        )
                    }

                    let dstURL = stagingOllamaDir.appendingPathComponent(blobName)
                    if let cp = existingCheckpoints[file.relativePath],
                       cp.verified,
                       cp.expectedSize == file.sizeBytes,
                       Self.isStored(file, at: dstURL) {
                        // Confirm live local source file still matches checkpoint SHA-256 before reusing (F5)
                        let liveSrc = try await FileHasher.hashFile(at: srcURL, bypassCache: false)
                        if liveSrc.sha256 == cp.sha256 && liveSrc.sizeBytes == cp.expectedSize && [nil, cp.sha256].contains(expectedSHA) {
                            try await verifyStagedFile(
                                record: file,
                                stagedURL: dstURL,
                                expectedSHA: cp.sha256,
                                completedFiles: idx,
                                baseDisplayBytes: copiedBytesSoFar,
                                maxDisplayBytes: copiedBytesSoFar + file.sizeBytes,
                                divisor: 1
                            )
                            copiedBytesSoFar += file.sizeBytes
                            stagedFiles.append((file, dstURL, cp.sha256, true, false))
                            verifiedRecords.append(ModelFileRecord(
                                relativePath: file.relativePath,
                                absolutePath: nil,
                                sizeBytes: file.sizeBytes,
                                allocatedBytes: file.allocatedBytes,
                                sha256: cp.sha256,
                                modifiedAt: file.modifiedAt,
                                accessedAt: file.accessedAt,
                                isSharedBlob: file.isSharedBlob
                            ))
                            emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: copiedBytesSoFar, message: "Resumed verified blob")
                            continue
                        }
                    }

                    try await faultHook.beforeCopyFile(relativePath: file.relativePath, destinationURL: dstURL)
                    let baseBytes = copiedBytesSoFar
                    let midBytes = baseBytes + (file.sizeBytes / 2)
                    let copyChunk = throttler.makeChunkHandler(
                        baseDisplayBytes: baseBytes,
                        maxDisplayBytes: midBytes,
                        displayScaleDivisor: 2,
                        totalDisplayBytes: model.totalBytes,
                        remainingIOMultiplier: 2.0
                    ) { displayBytes, speed, eta in
                        emit(
                            phase: .staging,
                            file: file.relativePath,
                            completedFiles: idx,
                            bytesProcessed: displayBytes,
                            speedOverride: speed,
                            etaOverride: eta,
                            message: "Copying blob to share"
                        )
                    }
                    let copyRes = try await FileHasher.copyAndHash(
                        from: srcURL,
                        to: dstURL,
                        bypassDestinationCache: requireUncached,
                        bandwidthLimitMBps: options.bandwidthLimitMBps,
                        onChunk: copyChunk
                    )
                    if requireUncached && !copyRes.uncachedWriteUsed {
                        throw TransferError.uncachedVerificationUnavailable(file: file.relativePath)
                    }
                    totalTransferred += copyRes.sizeBytes

                    // Verify against Ollama's embedded sha256 digest if present
                    if let expectedSHA, expectedSHA != copyRes.sha256 {
                        throw TransferError.verificationFailed(file: file.relativePath, expected: expectedSHA, actual: copyRes.sha256)
                    }

                    emit(phase: .verifying, file: file.relativePath, completedFiles: idx, bytesProcessed: midBytes, message: "Verifying SHA-256 on share")
                    try await verifyStagedFile(
                        record: file,
                        stagedURL: dstURL,
                        expectedSHA: copyRes.sha256,
                        completedFiles: idx,
                        baseDisplayBytes: midBytes,
                        maxDisplayBytes: baseBytes + copyRes.sizeBytes,
                        divisor: 2
                    )

                    try await database.saveCheckpoint(FileCheckpoint(
                        jobId: jobId,
                        relativePath: file.relativePath,
                        expectedSize: copyRes.sizeBytes,
                        sha256: copyRes.sha256,
                        verified: true
                    ))
                    copiedBytesSoFar = baseBytes + copyRes.sizeBytes
                    stagedFiles.append((file, dstURL, copyRes.sha256, true, false))
                    verifiedRecords.append(ModelFileRecord(
                        relativePath: file.relativePath,
                        absolutePath: nil,
                        sizeBytes: file.sizeBytes,
                        allocatedBytes: file.allocatedBytes,
                        sha256: copyRes.sha256,
                        modifiedAt: file.modifiedAt,
                        accessedAt: file.accessedAt,
                        isSharedBlob: file.isSharedBlob
                    ))
                    emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: copiedBytesSoFar)
                    continue
                }

                // Standard payload file
                let dstURL = stagingPayloadDir.appendingPathComponent(file.relativePath)
                // A folder can hold Ollama's files too. A damaged one isn't archived, just like with an Ollama model. The blobs
                // of an Ollama model were checked above, which leaves its manifests. Those are called after the model's tag,
                // which can look like the name of a blob. In a folder, such a manifest is taken for a damaged blob, because
                // telling them apart by their paths could miss real damage. It's gone once its model is archived by itself.
                let ollamaSHA = model.providerId == .ollama ? nil : OllamaProvider.sha256(inBlobName: srcURL.lastPathComponent)

                // Check resume checkpoint (verifying live source still matches checkpoint SHA-256) (F5)
                if let cp = existingCheckpoints[file.relativePath],
                   cp.verified,
                   cp.expectedSize == file.sizeBytes,
                   Self.isStored(file, at: dstURL) {
                    let liveSrc = try await FileHasher.hashFile(at: srcURL, bypassCache: false)
                    if liveSrc.sha256 == cp.sha256 && liveSrc.sizeBytes == cp.expectedSize && [nil, cp.sha256].contains(ollamaSHA) {
                        try await verifyStagedFile(
                            record: file,
                            stagedURL: dstURL,
                            expectedSHA: cp.sha256,
                            completedFiles: idx,
                            baseDisplayBytes: copiedBytesSoFar,
                            maxDisplayBytes: copiedBytesSoFar + file.sizeBytes,
                            divisor: 1
                        )
                        copiedBytesSoFar += file.sizeBytes
                        stagedFiles.append((file, dstURL, cp.sha256, false, false))
                        verifiedRecords.append(ModelFileRecord(
                            relativePath: file.relativePath,
                            absolutePath: nil,
                            sizeBytes: file.sizeBytes,
                            allocatedBytes: file.allocatedBytes,
                            sha256: cp.sha256,
                            modifiedAt: file.modifiedAt,
                            accessedAt: file.accessedAt,
                            isSharedBlob: file.isSharedBlob
                        ))
                        emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: copiedBytesSoFar, message: "Resumed verified file")
                        continue
                    }
                }

                try await faultHook.beforeCopyFile(relativePath: file.relativePath, destinationURL: dstURL)
                let baseBytes = copiedBytesSoFar
                let midBytes = baseBytes + (file.sizeBytes / 2)
                let copyChunk = throttler.makeChunkHandler(
                    baseDisplayBytes: baseBytes,
                    maxDisplayBytes: midBytes,
                    displayScaleDivisor: 2,
                    totalDisplayBytes: model.totalBytes,
                    remainingIOMultiplier: 2.0
                ) { displayBytes, speed, eta in
                    emit(
                        phase: .staging,
                        file: file.relativePath,
                        completedFiles: idx,
                        bytesProcessed: displayBytes,
                        speedOverride: speed,
                        etaOverride: eta,
                        message: "Copying file to share"
                    )
                }
                let copyRes = try await FileHasher.copyAndHash(
                    from: srcURL,
                    to: dstURL,
                    bypassDestinationCache: requireUncached,
                    bandwidthLimitMBps: options.bandwidthLimitMBps,
                    onChunk: copyChunk
                )
                if requireUncached && !copyRes.uncachedWriteUsed {
                    throw TransferError.uncachedVerificationUnavailable(file: file.relativePath)
                }
                totalTransferred += copyRes.sizeBytes

                if let ollamaSHA, ollamaSHA != copyRes.sha256 {
                    throw TransferError.verificationFailed(file: file.relativePath, expected: ollamaSHA, actual: copyRes.sha256)
                }

                emit(phase: .verifying, file: file.relativePath, completedFiles: idx, bytesProcessed: midBytes, message: "Verifying SHA-256 on share")
                try await verifyStagedFile(
                    record: file,
                    stagedURL: dstURL,
                    expectedSHA: copyRes.sha256,
                    completedFiles: idx,
                    baseDisplayBytes: midBytes,
                    maxDisplayBytes: baseBytes + copyRes.sizeBytes,
                    divisor: 2
                )

                try await database.saveCheckpoint(FileCheckpoint(
                    jobId: jobId,
                    relativePath: file.relativePath,
                    expectedSize: copyRes.sizeBytes,
                    sha256: copyRes.sha256,
                    verified: true
                ))

                copiedBytesSoFar += copyRes.sizeBytes
                stagedFiles.append((file, dstURL, copyRes.sha256, false, false))
                verifiedRecords.append(ModelFileRecord(
                    relativePath: file.relativePath,
                    absolutePath: nil,
                    sizeBytes: file.sizeBytes,
                    allocatedBytes: file.allocatedBytes,
                    sha256: copyRes.sha256,
                    modifiedAt: file.modifiedAt,
                    accessedAt: file.accessedAt,
                    isSharedBlob: file.isSharedBlob
                ))
                emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: copiedBytesSoFar)
            }

            // The local manifest may have been replaced after the check above and before it was copied. Check the copy before
            // it replaces an older archive.
            if model.providerId == .ollama {
                try Self.checkOllamaBlobs(of: model, copiesFolder: stagingPayloadDir, files: verifiedRecords)
            } else if let item = Self.unarchivableItem(in: model) {
                throw item.error // It may have been added since the check above.
            }

            // PHASE 4: Atomic Commit on NAS
            emit(phase: .committing, completedFiles: model.files.count, bytesProcessed: model.totalBytes, message: "Committing archive to vault")
            let archiveId = UUID().uuidString.lowercased()
            let shortId = String(archiveId.prefix(8))
            let slug = PathHelpers.sanitizeSlug(model.displayName)
            let archiveRelPath = "archives/\(model.providerId.rawValue)/\(slug)--\(shortId)"
            let finalArchiveDir = vault.rootURL.appendingPathComponent(archiveRelPath, isDirectory: true)
            let finalPayloadDir = finalArchiveDir.appendingPathComponent("payload", isDirectory: true)
            let fm = FileManager.default

            try fm.createDirectory(at: finalArchiveDir, withIntermediateDirectories: true)

            // Not `moveItem`: if a folder in the vault leads to another disk by now, that copies the files, and nothing would
            // check those copies.
            func moveVerified(_ staged: URL, to destination: URL, replacing: Bool = true) throws {
                do {
                    try vault.rename(staged, to: destination, replacing: replacing)
                } catch {
                    rmdir(finalArchiveDir.path) // Without a manifest, it would keep the app from reading every archive.
                    throw TransferError.ioFailure(
                        path: destination.path,
                        underlying: "The verified files couldn't be moved there. Local copy was NOT touched. (\(MessageText.message(of: error)))"
                    )
                }
            }

            // Move verified Ollama blobs into shared pool
            if model.providerId == .ollama {
                for item in stagedFiles where item.isPooledOllamaBlob && !item.alreadyInPool {
                    let blobName = item.stagedURL.lastPathComponent
                    let poolDest = vault.ollamaBlobURL(for: blobName)
                    // What is there already is damaged or a link, or another computer just saved it. The copy was checked, and
                    // the name is the SHA-256 of the contents, so the copy is right for every archive that uses the file. If the
                    // name isn't a SHA-256, another computer may have saved a different file there since the check above.
                    let isSafeToReplace = OllamaProvider.sha256(inBlobName: blobName) != nil
                        || (try? fileStatus(poolDest.path, followLinks: true)).map { Self.isLocalFile(item.record, $0) } ?? false
                    try moveVerified(item.stagedURL, to: poolDest, replacing: isSafeToReplace)
                }
            }

            // Move staged payload folder into final archive directory
            try moveVerified(stagingPayloadDir, to: finalPayloadDir)

            let isSingleFile = !PathHelpers.isDirectory(at: URL(fileURLWithPath: model.fullPath))
            let manifest = ArchiveManifest(
                archiveId: archiveId,
                providerId: model.providerId,
                displayName: model.displayName,
                metadata: model.metadata,
                originalRoot: PathHelpers.abbreviateHome(model.rootPath),
                originalRelativePath: model.relativePath,
                archiveFolderRelativePath: archiveRelPath,
                archivedAt: Date(),
                totalBytes: model.totalBytes,
                files: verifiedRecords,
                symlinks: model.symlinks,
                ollamaBlobDigests: model.ollamaBlobDigests,
                isSingleFile: isSingleFile
            )

            try vault.writeManifestAtomically(manifest)
            try await database.upsertManifest(manifest, of: vault, vaultId: vaultId)

            vault.retryUnfinishedDeletions()
            // Safely supersede any older archive of the same model now that the new archive is committed (F4)
            if let existingManifests = try? vault.loadAllManifests() {
                let otherArchives = ArchiveManifest.byKey(existingManifests.filter { $0.archiveId != manifest.archiveId })
                for older in model.archives(in: otherArchives) {
                    do {
                        try await deleteArchiveWithoutRetries(manifest: older, onWarning: onWarning)
                    } catch {
                        // The new archive is safe, so this isn't a failure. But the app shows only the newest archive of a
                        // model, so nobody would find out about the older one.
                        let warning = Self.olderArchiveWarning(model: model, older: older, error: error)
                        try? await database.appendAudit(AuditRecord(
                            action: "delete_archive",
                            modelName: older.displayName,
                            providerId: older.providerId.rawValue,
                            bytesTransferred: 0,
                            bytesReclaimed: 0,
                            status: "failed",
                            detail: warning
                        ))
                        await onWarning?(warning)
                    }
                }
            }

            // Clean up staging directory & checkpoints now that archive is committed
            try? vault.removeStagingEntry(jobId: jobId)
            try? await database.clearCheckpoints(jobId: jobId)

            // PHASE 5: Provider-Aware Local Cleanup (ONLY after verified atomic commit + confirming local files did not change after scan/copy!)
            if !options.keepLocalCopyOnArchive {
                emit(phase: .cleaningLocal, completedFiles: model.files.count, bytesProcessed: model.totalBytes, message: "Verifying local files unchanged before freeing space")
                let checked = try await verifyLocalMatchesArchivedContent(
                    model: model,
                    expectedFiles: verifiedRecords,
                    expectedSymlinks: model.symlinks
                )
                let cleanup = try await performLocalCleanup(model: model, archivedFiles: verifiedRecords, checked: checked, mode: options.cleanupMode)
                totalReclaimed = cleanup.reclaimedBytes
                cleanupResultNote = cleanup.note
                auditId = cleanup.auditId
            }

            let cleanupNote = options.keepLocalCopyOnArchive
                ? "kept local copy"
                : (options.cleanupMode == .moveToTrash
                    ? "moved local copy to Trash (empty Trash to reclaim space)"
                    : "reclaimed \(ByteFormatting.format(totalReclaimed))") + cleanupResultNote
            try? await database.appendAudit(AuditRecord(
                id: auditId,
                action: "archive",
                modelName: model.displayName,
                providerId: model.providerId.rawValue,
                bytesTransferred: totalTransferred,
                bytesReclaimed: totalReclaimed,
                status: "completed",
                detail: "Archived (\(archiveId.prefix(8))) with \(options.verificationMode.rawValue); \(cleanupNote)"
            ))

            emit(phase: .completed, completedFiles: model.files.count, bytesProcessed: model.totalBytes, message: "Archived safely")
            return manifest

        } catch is CancellationError {
            try? await database.appendAudit(AuditRecord(
                action: "archive",
                modelName: model.displayName,
                providerId: model.providerId.rawValue,
                bytesTransferred: totalTransferred,
                bytesReclaimed: 0,
                status: "cancelled",
                detail: "Cancelled by user. Local files untouched."
            ))
            emit(phase: .cancelled, message: "Cancelled — local files untouched")
            throw TransferError.cancelled
        } catch {
            try? await database.appendAudit(AuditRecord(
                action: "archive",
                modelName: model.displayName,
                providerId: model.providerId.rawValue,
                bytesTransferred: totalTransferred,
                bytesReclaimed: 0,
                status: "failed",
                detail: error.localizedDescription
            ))
            emit(phase: .failed, message: error.localizedDescription)
            throw error
        }
    }

    private static func olderArchiveWarning(model: LocalModel, older: ArchiveManifest, error: any Error) -> String {
        var (folder, reason) = (older.archiveFolderRelativePath, MessageText.message(of: error))
        if case TransferError.archivePartlyDeleted(_, let stagingFolder, let leftoverReason) = error {
            (folder, reason) = (stagingFolder, leftoverReason)
        }
        return "The new archive of \(MessageText.singleLine(model.displayName)) was saved, but its older archive couldn't be deleted completely. "
            + "It may still use space on the share, in \(MessageText.singleLine(folder)). Reason: \(reason)"
    }

    // MARK: - Restore Transaction

    /// Restores an archived model from the NAS back to its original local location with SHA-256 verification. Every copied file
    /// is read back from the Mac's disk before it replaces a local one, and so before the archive may be deleted.
    /// If the archive is deleted after that, `onWarning` is for `deleteArchive`. The model is restored by then.
    public func restore(
        manifest: ArchiveManifest,
        options: TransferOptions = TransferOptions(),
        jobId: String = UUID().uuidString,
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil,
        onWarning: (@Sendable (String) async -> Void)? = nil
    ) async throws -> String {
        sleepAssertion.acquire(reason: "ModelVault restoring \(MessageText.singleLine(manifest.displayName))")
        defer { sleepAssertion.release() }

        let startedAt = Date()
        // Timed separately, because the Mac's own disk is usually much faster than the share.
        let copying = ChunkProgressThrottler(minIntervalMs: 250, isPaused: true)
        let readingBack = ChunkProgressThrottler(minIntervalMs: 250, isPaused: true)
        var totalTransferred: Int64 = 0

        /// Without `bytesLeft`, everything after `bytesProcessed` must still be both copied and read back.
        @Sendable func emit(
            phase: TransferPhase,
            file: String? = nil,
            completedFiles: Int = 0,
            bytesProcessed: Int64 = 0,
            bytesLeft: (toCopy: Int64, toReadBack: Int64)? = nil,
            message: String? = nil
        ) {
            let (copySpeed, readSpeed) = (copying.currentSpeed, readingBack.currentSpeed)
            let left = max(0, manifest.totalBytes - bytesProcessed)
            let speed: Double
            let eta: Double?
            if copySpeed > 0 || bytesLeft != nil {
                speed = phase == .verifying && readSpeed > 0 ? readSpeed : copySpeed
                eta = Self.secondsLeft(
                    toCopy: bytesLeft?.toCopy ?? left, at: copySpeed, toReadBack: bytesLeft?.toReadBack ?? left, at: readSpeed
                )
            } else {
                let elapsed = max(0.01, Date().timeIntervalSince(startedAt))
                speed = bytesProcessed > 0 ? Double(bytesProcessed) / elapsed : 0
                eta = speed > 0 && left > 0 ? Double(left) / speed : nil
            }
            onProgress?(TransferProgress(
                jobId: jobId,
                modelName: manifest.displayName,
                providerId: manifest.providerId,
                direction: .restore,
                phase: phase,
                currentFile: file,
                completedFiles: completedFiles,
                totalFiles: manifest.files.count,
                bytesProcessed: bytesProcessed,
                totalBytes: manifest.totalBytes,
                bytesPerSecond: speed,
                estimatedSecondsRemaining: eta,
                message: message
            ))
        }

        /// Copies a file to `staged` and checks it. Shows copying as the first half of the progress, and reading back as the rest.
        /// Adds what was copied to `transferredBytes` even if the check fails.
        func stage(
            _ file: ModelFileRecord, from source: URL, to staged: URL, completedFiles: Int, baseBytes: Int64, transferredBytes: inout Int64,
            message: String
        ) async throws {
            let midBytes = baseBytes + file.sizeBytes / 2
            let endBytes = baseBytes + file.sizeBytes
            @Sendable func emitWithinFile(phase: TransferPhase, bytesProcessed: Int64, message: String) {
                let later = max(0, manifest.totalBytes - endBytes)
                // The progress has only half of the bytes that are copied, and half of those that are read back.
                let left = (
                    toCopy: later + 2 * max(0, midBytes - bytesProcessed), toReadBack: later + 2 * (endBytes - max(midBytes, bytesProcessed))
                )
                emit(
                    phase: phase, file: file.relativePath, completedFiles: completedFiles, bytesProcessed: bytesProcessed, bytesLeft: left,
                    message: message
                )
            }
            func chunkHandler(
                _ throttler: ChunkProgressThrottler, phase: TransferPhase, from start: Int64, to end: Int64, message: String
            ) -> @Sendable (Int64) -> Void {
                throttler.makeChunkHandler(
                    baseDisplayBytes: start,
                    maxDisplayBytes: end,
                    displayScaleDivisor: 2,
                    totalDisplayBytes: manifest.totalBytes,
                    remainingIOMultiplier: 1.0
                ) { displayBytes, _, _ in
                    emitWithinFile(phase: phase, bytesProcessed: displayBytes, message: message)
                }
            }
            copying.resume()
            let copied = try await copyUncached(
                file,
                from: source,
                to: staged,
                bandwidthLimitMBps: options.bandwidthLimitMBps,
                onChunk: chunkHandler(copying, phase: .staging, from: baseBytes, to: midBytes, message: message)
            )
            copying.pause()
            transferredBytes += copied.sizeBytes
            try Self.checkIsArchived(copied, file, of: manifest)

            let verifyMessage = "Verifying SHA-256 on this Mac"
            emitWithinFile(phase: .verifying, bytesProcessed: midBytes, message: verifyMessage)
            readingBack.resume()
            try await readBack(
                file, at: staged, sha256: copied.sha256,
                onChunk: chunkHandler(readingBack, phase: .verifying, from: midBytes, to: endBytes, message: verifyMessage)
            )
            readingBack.pause()
            emit(phase: .staging, file: file.relativePath, completedFiles: completedFiles + 1, bytesProcessed: endBytes)
        }

        do {
            emit(phase: .preFlight, message: "Checking local free space and archive availability")
            let preflight = await preflightRestore(manifests: [manifest], options: options)
            if preflight.hasBlockingIssues {
                throw TransferError.preFlightBlocked(preflight.blockingWarnings)
            }

            let fm = FileManager.default
            let expandedRoot = PathHelpers.expandTilde(manifest.originalRoot, home: options.restoreHomeDirectory)
            let destRootURL = URL(fileURLWithPath: expandedRoot, isDirectory: true)
            let finalDestURL = destRootURL.appendingPathComponent(manifest.originalRelativePath)
            var resolvedDestURL = finalDestURL
            var throughLeafLink = false
            let stageParentURL: URL
            if manifest.providerId == .ollama {
                try fm.createDirectory(at: destRootURL, withIntermediateDirectories: true)
                stageParentURL = destRootURL
            } else {
                switch Self.resolveRestoreDestination(for: finalDestURL, isSingleFile: manifest.isSingleFile) {
                case .resolved(let resolved, let leafLink):
                    resolvedDestURL = resolved
                    throughLeafLink = leafLink
                case .unusableLink(let link, let target, let detail):
                    throw TransferError.preFlightBlocked([
                        Self.unusableRestoreLinkWarning(modelName: manifest.displayName, link: link, target: target, detail: detail)
                    ])
                case .nonDirectoryParent(let path):
                    throw TransferError.preFlightBlocked([
                        Self.nonDirectoryParentWarning(modelName: manifest.displayName, path: path)
                    ])
                }
                stageParentURL = resolvedDestURL.deletingLastPathComponent()
                try fm.createDirectory(at: stageParentURL, withIntermediateDirectories: true)
            }

            // Stage on the SAME local volume as the final target so final rename is atomic and instant
            let localStageDir = stageParentURL.appendingPathComponent(".modelvault-restore-\(jobId)", isDirectory: true)
            try fm.createDirectory(at: localStageDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: localStageDir) }

            let payloadURL = vault.payloadDirectoryURL(for: manifest)
            var bytesSoFar: Int64 = 0

            if manifest.providerId == .ollama {
                // OLLAMA RESTORE: Place blobs into ~/.ollama/models/blobs FIRST, then write manifest atomically LAST
                let localBlobsDir = destRootURL.appendingPathComponent("blobs", isDirectory: true)
                try fm.createDirectory(at: localBlobsDir, withIntermediateDirectories: true)
                // `blobs/` may be a link to another disk. Staged there, the copies that were checked only have to be renamed.
                // Not named after the job: if there is a folder with that name already, it may hold something else.
                let blobStageDir = localBlobsDir.appendingPathComponent(".modelvault-restore-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: blobStageDir) }

                var manifestFiles: [ModelFileRecord] = []
                emit(phase: .staging, message: "Restoring Ollama blobs from share")

                for (idx, file) in manifest.files.enumerated() {
                    try Task.checkCancellation()
                    if file.relativePath.hasPrefix("blobs/") {
                        let blobName = String(file.relativePath.dropFirst("blobs/".count))
                        let localBlobURL = localBlobsDir.appendingPathComponent(blobName)

                        // Skip if already present locally and verified!
                        if try await hasOwnCopy(ofBlob: file, at: localBlobURL) {
                            bytesSoFar += file.sizeBytes
                            emit(phase: .staging, file: file.relativePath, completedFiles: idx + 1, bytesProcessed: bytesSoFar, message: "Blob already present locally")
                            continue
                        }

                        let srcBlob = vault.ollamaBlobURL(for: blobName)
                        guard fm.fileExists(atPath: srcBlob.path) else {
                            throw TransferError.sourceMissing(srcBlob.path)
                        }
                        let stagedBlob = blobStageDir.appendingPathComponent(blobName)
                        try await stage(
                            file, from: srcBlob, to: stagedBlob, completedFiles: idx, baseBytes: bytesSoFar, transferredBytes: &totalTransferred,
                            message: "Restoring Ollama blob"
                        )
                        bytesSoFar += file.sizeBytes
                        // Only some users may be allowed to read the damaged file that is replaced, but its owner must be.
                        if let replaced = try? fileStatus(localBlobURL.path, followLinks: false), replaced.st_mode & S_IFMT == S_IFREG,
                           chmod(stagedBlob.path, replaced.st_mode & 0o777 | S_IRUSR) != 0 {
                            throw TransferError.ioFailure(path: stagedBlob.path, underlying: String(cString: strerror(errno)))
                        }
                        // Not `moveItem`, which copies the file if it can't be renamed.
                        guard rename(stagedBlob.path, localBlobURL.path) == 0 else {
                            throw TransferError.ioFailure(path: localBlobURL.path, underlying: String(cString: strerror(errno)))
                        }
                    } else {
                        manifestFiles.append(file)
                    }
                }

                // Write manifests LAST so Ollama sees a complete model atomically
                let stagedManifest = localStageDir.appendingPathComponent("manifest.json")
                for mf in manifestFiles {
                    emit(phase: .committing, file: mf.relativePath, completedFiles: manifest.files.count, bytesProcessed: bytesSoFar, message: "Writing Ollama manifest")
                    let srcManifest = payloadURL.appendingPathComponent(mf.relativePath)
                    let copied = try await copyUncached(mf, from: srcManifest, to: stagedManifest)
                    try Self.checkIsArchived(copied, mf, of: manifest)
                    try await readBack(mf, at: stagedManifest, sha256: copied.sha256)
                    try await place(stagedManifest, at: destRootURL.appendingPathComponent(mf.relativePath), file: (mf, copied.sha256))
                }
                for link in manifest.symlinks {
                    let destination = destRootURL.appendingPathComponent(link.linkPath)
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let target = OllamaProvider.linkTarget(for: link, modelsRootPath: destRootURL.path)
                    try fm.createSymbolicLink(atPath: stagedManifest.path, withDestinationPath: target)
                    try await place(stagedManifest, at: destination, file: nil)
                }
                try Self.removeReplacedOllamaManifests(of: manifest, in: destRootURL)
            } else {
                // STANDARD / HUGGINGFACE / COMFYUI / OMLX / MTPLX RESTORE
                emit(phase: .staging, message: "Downloading and verifying model files")

                for (idx, file) in manifest.files.enumerated() {
                    try Task.checkCancellation()
                    let srcFile = payloadURL.appendingPathComponent(file.relativePath)
                    guard fm.fileExists(atPath: srcFile.path) else {
                        throw TransferError.sourceMissing(srcFile.path)
                    }
                    let dstFile = localStageDir.appendingPathComponent(file.relativePath)
                    try await stage(
                        file, from: srcFile, to: dstFile, completedFiles: idx, baseBytes: bytesSoFar, transferredBytes: &totalTransferred,
                        message: "Downloading and verifying model files"
                    )
                    bytesSoFar += file.sizeBytes
                }

                // Reconstruct POSIX symlinks natively on local APFS (e.g. Hugging Face snapshots/* -> ../../blobs/*)
                let linkTargets = RestoredLinkTargets(modelURL: resolvedDestURL, links: manifest.symlinks)
                for link in manifest.symlinks {
                    let linkURL = localStageDir.appendingPathComponent(link.linkPath)
                    try fm.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: linkURL.path) || PathHelpers.isSymlink(at: linkURL) {
                        try fm.removeItem(at: linkURL)
                    }
                    // `symlink` would use only what comes before a NUL.
                    guard !(link.linkPath + link.target).utf8.contains(0) else {
                        throw TransferError.ioFailure(path: linkURL.path, underlying: String(cString: strerror(EINVAL)))
                    }
                    // Not with `createSymbolicLink`, which puts each accent in the target after its letter.
                    guard symlink(linkTargets.target(of: link), linkURL.path) == 0 else {
                        throw TransferError.ioFailure(path: linkURL.path, underlying: String(cString: strerror(errno)))
                    }
                }

                // Atomic move into final destination
                emit(phase: .committing, completedFiles: manifest.files.count, bytesProcessed: bytesSoFar, message: "Placing restored model into original location")
                try fm.createDirectory(at: resolvedDestURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                if manifest.isSingleFile, let singleFile = manifest.files.first {
                    let stagedSingle = localStageDir.appendingPathComponent(singleFile.relativePath)
                    if fm.fileExists(atPath: resolvedDestURL.path) {
                        _ = try fm.replaceItemAt(resolvedDestURL, withItemAt: stagedSingle)
                    } else {
                        try fm.moveItem(at: stagedSingle, to: resolvedDestURL)
                    }
                } else {
                    let repoEntryURL = PathHelpers.canonicalFolder(destRootURL).appendingPathComponent(manifest.originalRelativePath)
                    var displacedBlobs: Set<URL> = []
                    if fm.fileExists(atPath: resolvedDestURL.path) {
                        if manifest.providerId == .huggingFace {
                            let replaced = try HuggingFaceSharedBlobStore.walkRepo(at: repoEntryURL, targetURL: resolvedDestURL)
                            displacedBlobs = HuggingFaceSharedBlobStore.storeBlobsUsedOnly(
                                byRepoAt: repoEntryURL, files: replaced.files, archives: vault.loadEveryManifest
                            )
                        }
                        // Pre-flight checked this too, but a linked file may have been deleted since, or a local one added.
                        // Keep these checks right before the removal, after anything slow.
                        let aliasPaths = throughLeafLink ? [
                            finalDestURL.path,
                            PathHelpers.canonicalFolder(finalDestURL.deletingLastPathComponent()).appendingPathComponent(finalDestURL.lastPathComponent).path
                        ] : []
                        let unarchived = throughLeafLink
                            ? manifest.unarchivedFiles(
                                atRepoPath: resolvedDestURL.path, aliasPaths: aliasPaths, restoredTargets: linkTargets
                            )
                            : manifest.unarchivedFiles(inRoot: expandedRoot, restoredTargets: linkTargets)
                        if let missing = Self.missingFiles(
                            among: unarchived, of: manifest, afterReplacing: [finalDestURL.path, resolvedDestURL.path]
                        ).first {
                            throw TransferError.linkedFileMissing(model: manifest.displayName, path: missing)
                        }
                        let lost = try Self.localItemsLost(byReplacing: resolvedDestURL, with: manifest)
                        guard lost.paths.isEmpty else {
                            throw TransferError.localContentChanged(
                                model: manifest.displayName, detail: "new local file(s): \(lost.paths.prefix(3).joined(separator: ", "))"
                            )
                        }
                        if let closedFolder = lost.closedFolder {
                            throw TransferError.localContentChanged(
                                model: manifest.displayName, detail: "the folder \(closedFolder.path) can't be opened"
                            )
                        }
                        guard !Self.isFileInPlaceOfFolder(at: resolvedDestURL, for: manifest) else {
                            throw TransferError.localContentChanged(
                                model: manifest.displayName, detail: "a file is now in the place of the model's folder"
                            )
                        }
                        try fm.removeItem(at: resolvedDestURL)
                    }
                    try fm.moveItem(at: localStageDir, to: resolvedDestURL)
                    // The restored repo holds its own blobs, so shared ones the old copy linked to may now be unused.
                    _ = removeUnreferencedSharedBlobs(displacedBlobs, ofRepoAt: repoEntryURL, mode: .deleteImmediatelyAfterVerify)
                }
            }

            // Optionally remove archive from NAS if user explicitly requested Move Back
            if options.restoreBehavior == .moveRemoveArchive {
                try await deleteArchive(manifest: manifest, onWarning: onWarning)
            }

            try? await database.appendAudit(AuditRecord(
                action: "restore",
                modelName: manifest.displayName,
                providerId: manifest.providerId.rawValue,
                bytesTransferred: totalTransferred,
                bytesReclaimed: 0,
                status: "completed",
                detail: "Restored to \(MessageText.singleLine(finalDestURL.path))"
            ))

            emit(phase: .completed, completedFiles: manifest.files.count, bytesProcessed: manifest.totalBytes, message: "Restored successfully")
            return finalDestURL.path

        } catch is CancellationError {
            emit(phase: .cancelled, message: "Restore cancelled")
            throw TransferError.cancelled
        } catch {
            try? await database.appendAudit(AuditRecord(
                action: "restore",
                modelName: manifest.displayName,
                providerId: manifest.providerId.rawValue,
                bytesTransferred: totalTransferred,
                bytesReclaimed: 0,
                status: "failed",
                detail: error.localizedDescription
            ))
            emit(phase: .failed, message: error.localizedDescription)
            throw error
        }
    }

    /// Whether there is a file with the size of `file`, which is from a scan, at `url` in the vault or in staging. Its contents
    /// may still be damaged. False for a link to another file, and if it's the local file itself, as a hard link: the archive
    /// needs a copy of its own.
    private static func isStored(_ file: ModelFileRecord, at url: URL) -> Bool {
        guard let stored = try? fileStatus(url.path, followLinks: false),
              stored.st_mode & S_IFMT == S_IFREG, stored.st_size == file.sizeBytes else { return false }
        return !isLocalFile(file, stored)
    }

    /// Whether `other` is the local file that `file` from a scan is about.
    private static func isLocalFile(_ file: ModelFileRecord, _ other: stat) -> Bool {
        guard let path = file.absolutePath, let local = try? fileStatus(path, followLinks: true) else { return false }
        return FileIdentity(local) == FileIdentity(other)
    }

    /// The SHA-256 that a file in an Ollama model's `blobs/` must have. Its name decides, because archives share the file by
    /// that. Nil if it isn't known, such as for a linked manifest with another name.
    private static func expectedSHA(ofBlob file: ModelFileRecord) -> String? {
        OllamaProvider.sha256(inBlobName: (file.relativePath as NSString).lastPathComponent) ?? file.sha256
    }

    /// The SHA-256 that `file` of `archive` must have. Nil if it isn't known.
    private static func expectedSHA(of file: ModelFileRecord, in archive: ArchiveManifest) -> String? {
        archive.providerId == .ollama && file.relativePath.hasPrefix("blobs/") ? expectedSHA(ofBlob: file) : file.sha256
    }

    /// Whether the Mac already has the blob `file` of an Ollama archive at `local`, so that it doesn't have to be restored. False
    /// if that one can't be read, because then it's damaged, and if it's the file in the vault itself, such as through a link:
    /// that one may be deleted along with the archive.
    private func hasOwnCopy(ofBlob file: ModelFileRecord, at local: URL) async throws -> Bool {
        guard let expectedSHA = Self.expectedSHA(ofBlob: file), let status = try? fileStatus(local.path, followLinks: true),
              status.st_mode & S_IFMT == S_IFREG, status.st_size == file.sizeBytes else { return false }
        let stored = vault.ollamaBlobURL(for: String(file.relativePath.dropFirst("blobs/".count)))
        if let storedStatus = try? fileStatus(stored.path, followLinks: true), FileIdentity(storedStatus) == FileIdentity(status) {
            return false
        }
        do {
            let existing = try await FileHasher.hashFile(at: local, bypassCache: false)
            return existing.sha256 == expectedSHA && existing.sizeBytes == file.sizeBytes // It may have been replaced by now.
        } catch let error as CancellationError {
            throw error
        } catch {
            return false
        }
    }

    /// How many seconds a restore still takes, if this many bytes must still be copied from the share and read back from the
    /// Mac's disk, at these speeds in bytes per second. A speed of 0 isn't known yet. Nil if nothing is left, or if something
    /// must still be copied and it isn't known how fast the share is.
    static func secondsLeft(toCopy: Int64, at copySpeed: Double, toReadBack: Int64, at readSpeed: Double) -> Double? {
        guard toCopy == 0 || copySpeed > 0, toCopy > 0 || toReadBack > 0 else { return nil }
        // While the first file is copied, nothing was read back yet. A Mac's internal disk is faster than this.
        let readSpeed = readSpeed > 0 ? readSpeed : max(copySpeed, 1_000_000_000)
        return (toCopy > 0 ? Double(toCopy) / copySpeed : 0) + Double(toReadBack) / readSpeed
    }

    /// Copies `file` of an archive to the Mac without leaving the written bytes in memory. Otherwise `readBack` would get them
    /// from there, and say nothing about the disk.
    private func copyUncached(
        _ file: ModelFileRecord,
        from source: URL,
        to destination: URL,
        bandwidthLimitMBps: Int? = nil,
        onChunk: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> FileCopyResult {
        try await faultHook.beforeCopyFile(relativePath: file.relativePath, destinationURL: destination)
        let copied = try await FileHasher.copyAndHash(
            from: source, to: destination, bypassDestinationCache: true, bandwidthLimitMBps: bandwidthLimitMBps, onChunk: onChunk
        )
        guard copied.uncachedWriteUsed else { throw TransferError.uncachedVerificationUnavailable(file: file.relativePath) }
        return copied
    }

    /// Throws if what was copied from the share isn't the `file` of `archive`.
    private static func checkIsArchived(_ copied: FileCopyResult, _ file: ModelFileRecord, of archive: ArchiveManifest) throws {
        guard copied.sizeBytes == file.sizeBytes else {
            throw TransferError.sizeMismatch(file: file.relativePath, expected: file.sizeBytes, actual: copied.sizeBytes)
        }
        if let expectedSHA = expectedSHA(of: file, in: archive), copied.sha256 != expectedSHA {
            throw TransferError.verificationFailed(file: file.relativePath, expected: expectedSHA, actual: copied.sha256)
        }
    }

    /// Reads the `copy` of an archive's `file` from the Mac's disk, and throws if its SHA-256 isn't `sha256`.
    private func readBack(
        _ file: ModelFileRecord, at copy: URL, sha256: String, onChunk: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        try await faultHook.afterCopyBeforeVerify(relativePath: file.relativePath, destinationURL: copy)
        let result = try await FileHasher.hashFile(at: copy, bypassCache: true, onChunk: onChunk)
        guard result.uncachedReadUsed else { throw TransferError.uncachedVerificationUnavailable(file: file.relativePath) }
        guard result.sha256 == sha256 else { throw TransferError.restoredCopyDamaged(file: file.relativePath) }
    }

    /// Moves a file or link to `destination`, replacing the file or link there. If that is a link, replaces the link and not
    /// the file it leads to. Throws if a folder is there. `file` is nil for a link, or else the archive's
    /// record of the file and the SHA-256 of the copy that was checked.
    private func place(_ staged: URL, at destination: URL, file: (record: ModelFileRecord, sha256: String)?) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if rename(staged.path, destination.path) == 0 { return }
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        guard error.code == .EXDEV else { throw error }
        // The folder is on another volume. Copying there can fail, so what is there stays until the copy was checked.
        let copy = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        do {
            if let file {
                _ = try await copyUncached(file.record, from: staged, to: copy)
                try await readBack(file.record, at: copy, sha256: file.sha256)
                try fm.removeItem(at: staged) // The next file or link is staged at the same path.
            } else {
                try fm.moveItem(at: staged, to: copy)
            }
            guard rename(copy.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
    }

    /// Deletes the manifests that the local copy of a restored model had in other places than the archived one. Ollama might
    /// use one of those instead. Keeps a link to a manifest that the archive has too: older app versions didn't archive the
    /// link, and left it behind when they removed the model.
    private static func removeReplacedOllamaManifests(of archive: ArchiveManifest, in rootURL: URL) throws {
        let archived = Set(archive.files.map(\.relativePath) + archive.symlinks.map(\.linkPath))
        // One of these may be found under another spelling of its path.
        let restored = itemIdentities(of: archived.filter { !$0.hasPrefix("blobs/") }, in: rootURL)
        for path in OllamaProvider.manifestPaths(ofModelAt: archive.originalRelativePath, in: rootURL.path) {
            let url = rootURL.appendingPathComponent(path)
            let linkedBlob = OllamaProvider.linkedBlobName(at: url.path, modelsRootPath: rootURL.path)
            if linkedBlob.map({ archived.contains("blobs/" + $0) }) == true { continue }
            guard restored.isDisjoint(with: itemIdentities(of: [path], in: rootURL)) else { continue }
            // Unlike `removeItem`, this can't delete a folder.
            guard unlink(url.path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    /// What is at `paths`, which are relative to `rootURL`. For a link, that is the link itself.
    private static func itemIdentities(of paths: some Sequence<String>, in rootURL: URL) -> Set<FileIdentity> {
        Set(paths.compactMap { path in
            (try? fileStatus(rootURL.path + "/" + path, followLinks: false)).map { FileIdentity($0) }
        })
    }

    // MARK: - Vault Integrity Scrubbing & Safe Cleanup

    /// Verifies every file of an archived model on the NAS against its manifest SHA-256 using F_NOCACHE. Also reports files
    /// that the model needs but the archive doesn't have.
    public func verifyArchive(
        manifest: ArchiveManifest,
        onProgress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws -> VerificationReport {
        let jobId = UUID().uuidString
        let throttler = ChunkProgressThrottler(minIntervalMs: 250)
        let payloadURL = vault.payloadDirectoryURL(for: manifest)
        var mismatches: [String] = []
        var totalBytes: Int64 = 0
        var verifiedPaths: Set<String> = []
        var checksums: [String?] = Array(repeating: nil, count: manifest.files.count)
        var verifiedCount = 0
        var uncachedUsed = true

        for (idx, file) in manifest.files.enumerated() {
            try Task.checkCancellation()
            let targetURL: URL
            if manifest.providerId == .ollama && file.relativePath.hasPrefix("blobs/") {
                let blobName = String(file.relativePath.dropFirst("blobs/".count))
                targetURL = vault.ollamaBlobURL(for: blobName)
            } else {
                targetURL = payloadURL.appendingPathComponent(file.relativePath)
            }

            guard FileManager.default.fileExists(atPath: targetURL.path) else {
                mismatches.append("Missing file: \(file.relativePath)")
                continue
            }

            let baseBytes = totalBytes
            let verifyChunk = throttler.makeChunkHandler(
                baseDisplayBytes: baseBytes,
                maxDisplayBytes: baseBytes + file.sizeBytes,
                displayScaleDivisor: 1,
                totalDisplayBytes: manifest.totalBytes,
                remainingIOMultiplier: 1.0
            ) { displayBytes, speed, eta in
                onProgress?(TransferProgress(
                    jobId: jobId,
                    modelName: manifest.displayName,
                    providerId: manifest.providerId,
                    direction: .verify,
                    phase: .verifying,
                    currentFile: file.relativePath,
                    completedFiles: idx,
                    totalFiles: manifest.files.count,
                    bytesProcessed: displayBytes,
                    totalBytes: manifest.totalBytes,
                    bytesPerSecond: speed,
                    estimatedSecondsRemaining: eta
                ))
            }
            let res = try await FileHasher.hashFile(at: targetURL, bypassCache: true, onChunk: verifyChunk)
            uncachedUsed = uncachedUsed && res.uncachedReadUsed
            totalBytes += res.sizeBytes

            if res.sizeBytes != file.sizeBytes {
                mismatches.append("Size mismatch on \(file.relativePath): expected \(file.sizeBytes), got \(res.sizeBytes)")
            } else if let expected = Self.expectedSHA(of: file, in: manifest), res.sha256 != expected {
                mismatches.append("SHA-256 mismatch on \(file.relativePath): expected \(expected.prefix(12)), got \(res.sha256.prefix(12))")
            } else {
                verifiedCount += 1
                verifiedPaths.insert(file.relativePath)
                checksums[idx] = res.sha256
            }

            let speed = throttler.currentSpeed
            let remaining = max(0, manifest.totalBytes - totalBytes)
            let eta: Double? = (speed > 0 && remaining > 0) ? Double(remaining) / speed : nil
            onProgress?(TransferProgress(
                jobId: jobId,
                modelName: manifest.displayName,
                providerId: manifest.providerId,
                direction: .verify,
                phase: .verifying,
                currentFile: file.relativePath,
                completedFiles: idx + 1,
                totalFiles: manifest.files.count,
                bytesProcessed: totalBytes,
                totalBytes: manifest.totalBytes,
                bytesPerSecond: speed,
                estimatedSecondsRemaining: eta
            ))
        }

        let lacking = blobsLacking(inOllamaArchive: manifest, verifiedPaths: verifiedPaths)
        mismatches += lacking.unreadableManifests.map { "Can't be read: \($0), so files that it names may not be in the archive" }
        if manifest.lacksOllamaManifest {
            mismatches.append("Not in archive: \(manifest.originalRelativePath), without which Ollama can't find the model")
        }
        let isIntact = mismatches.isEmpty
        mismatches += lacking.blobs.sorted { $0.key < $1.key }.map { blob, path in
            "Not in archive: blobs/\(blob), which \(path) needs"
        }
        for link in manifest.linksToUnarchivedFiles {
            mismatches.append("Not in archive: \(link.linkPath) is only a link to \(link.target)")
        }

        try? await database.appendAudit(AuditRecord(
            action: "verify",
            modelName: manifest.displayName,
            providerId: manifest.providerId.rawValue,
            bytesTransferred: 0,
            bytesReclaimed: 0,
            status: mismatches.isEmpty ? "completed" : "failed",
            detail: mismatches.isEmpty
                ? "Verified \(verifiedCount) files (\(ByteFormatting.format(totalBytes)))"
                : mismatches.map(MessageText.singleLine).joined(separator: "; ")
        ))

        return VerificationReport(
            archiveId: manifest.archiveId,
            modelName: manifest.displayName,
            verifiedFileCount: verifiedCount,
            totalBytesVerified: totalBytes,
            uncachedReadBackUsed: uncachedUsed,
            mismatches: mismatches,
            isIntact: isIntact,
            checksums: checksums
        )
    }

    /// The blobs that the manifests in an Ollama archive name but the archive lacks, each with the path of a manifest that needs
    /// it, and the paths of the manifests that can't be read. Leaves out what only a file that isn't in `verifiedPaths` could
    /// tell, because something else is wrong with that one.
    private func blobsLacking(
        inOllamaArchive archive: ArchiveManifest, verifiedPaths: Set<String>
    ) -> (blobs: [String: String], unreadableManifests: [String]) {
        guard archive.providerId == .ollama else { return ([:], []) }
        // The names are digests, so they mean the same in capitals.
        let archivedBlobs = Set(archive.archivedOllamaBlobNames.map { $0.lowercased() })
        let verifiedBlobs = Dictionary(
            verifiedPaths.compactMap(ArchiveManifest.ollamaBlobName).map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }
        )
        // Other archives' files are in the same folder, but restoring this archive wouldn't bring those back.
        func locateBlob(_ name: String) -> OllamaProvider.BlobLocation {
            if let verified = verifiedBlobs[name.lowercased()] { return .path(vault.ollamaBlobURL(for: verified).path) }
            return archivedBlobs.contains(name.lowercased()) ? .damaged : .missing
        }

        let payloadURL = vault.payloadDirectoryURL(for: archive)
        let manifestFiles = archive.files.map(\.relativePath).filter { verifiedPaths.contains($0) && !$0.hasPrefix("blobs/") }
        let namesByManifest = manifestFiles.map { path in
            (path, OllamaProvider.blobNames(inDocumentAt: payloadURL.appendingPathComponent(path).path, locateBlob: locateBlob))
        } + archive.symlinks.map { link in
            let blob = (link.target as NSString).lastPathComponent
            return (link.linkPath, OllamaProvider.blobNames(inManifestBlob: blob, locateBlob: locateBlob))
        }

        var blobs: [String: String] = [:]
        var unreadableManifests: [String] = []
        for (path, names) in namesByManifest {
            guard let names else {
                unreadableManifests.append(path)
                continue
            }
            for name in names where !archivedBlobs.contains(name.lowercased()) && blobs[name] == nil { blobs[name] = path }
        }
        return (blobs, unreadableManifests)
    }

    /// Removes a local model copy ONLY after verifying BOTH that the NAS archive is intact
    /// AND that the current local files still match the archived manifest byte-for-byte.
    /// The archive of an Ollama model may lack files that the model needs, if the local copy lacks them too. It may also have
    /// some that the local copy lacks, if the model doesn't use them now, such as those of a variant that was deleted, and the
    /// model's manifest in another place, because Ollama can move it, even to where another manifest of the same version was.
    public func freeLocalSpaceIfArchived(
        model: LocalModel,
        manifest: ArchiveManifest,
        cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify
    ) async throws -> Int64 {
        try Self.checkPaths(of: model)
        guard !manifest.isIncomplete else {
            throw TransferError.archiveIncomplete(model: model.displayName)
        }
        let report = try await verifyArchive(manifest: manifest)
        // If an Ollama archive lacks a file that is on this Mac, the check of the local files below throws.
        guard report.isIntact else {
            throw TransferError.archiveNotHealthy(model: model.displayName, problems: report.mismatches)
        }
        // Without these, files that the archive lists without a checksum would be compared only by size.
        let archive = manifest.addingChecksums(report.checksums)
        let (archivedFiles, archivedSymlinks) = try await contents(of: archive, whereOllamaMovedThemFor: model)
        // CRITICAL (F2): Confirm live local content still matches the archived manifest before deleting!
        let checked = try await verifyLocalMatchesArchivedContent(
            model: model,
            expectedFiles: archivedFiles,
            expectedSymlinks: archivedSymlinks
        )
        let cleanup = try await performLocalCleanup(model: model, archivedFiles: archivedFiles, checked: checked, mode: cleanupMode)
        let reclaimed = cleanup.reclaimedBytes
        let shortId = MessageText.singleLine(String(manifest.archiveId.prefix(8)))
        let detail = cleanupMode == .moveToTrash
            ? "Moved local copy to macOS Trash after verifying archive \(shortId) (empty Trash to reclaim space)"
            : "Freed \(ByteFormatting.format(reclaimed)) after verifying archive \(shortId)"
        let lacking = report.isHealthy
            ? "" : ". The archive lacks \(report.mismatches.count) file(s) that the model needs, and so did the local copy when it was checked"
        try? await database.appendAudit(AuditRecord(
            id: cleanup.auditId,
            action: "delete_local",
            modelName: model.displayName,
            providerId: model.providerId.rawValue,
            bytesTransferred: 0,
            bytesReclaimed: reclaimed,
            status: "completed",
            detail: detail + lacking + cleanup.note
        ))
        return reclaimed
    }

    /// Deletes an archived model from the NAS (safely refcounting Ollama shared blobs on the NAS!). Its Ollama blobs all
    /// stay if any other archive can't be read, because that one might need them.
    /// If its folder now holds a different archive, that folder stays. If the folder has a manifest that can't be opened,
    /// it might hold a different archive, so nothing is deleted.
    /// Nothing is deleted either if a folder above its own is a broken link: the archive may still be there once a disk is
    /// connected again, and other archives need the link.
    /// If its folder is a link, only the link is deleted. The files in the folder that it leads to stay, or may still be there
    /// once a disk is connected again, so `onWarning` then gets a message for the user that says where, even if this throws
    /// later.
    /// Throws `vaultNotMounted` if the vault isn't there, such as because its share was disconnected. The archive then stays in
    /// the catalog.
    /// Throws `archivePartlyDeleted` if the archive is gone but some files of its folder couldn't be deleted. The next
    /// deletion, or the next time a model is archived, tries to delete those again.
    public func deleteArchive(
        manifest: ArchiveManifest,
        onWarning: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        vault.retryUnfinishedDeletions()
        do {
            try await deleteArchiveWithoutRetries(manifest: manifest, onWarning: onWarning)
        } catch let error as TransferError {
            if case .archivePartlyDeleted = error {
                try? await database.appendAudit(AuditRecord(
                    action: "delete_archive",
                    modelName: manifest.displayName,
                    providerId: manifest.providerId.rawValue,
                    bytesTransferred: 0,
                    bytesReclaimed: 0,
                    status: "failed",
                    detail: error.localizedDescription
                ))
            }
            throw error
        }
    }

    /// `deleteArchive`, but doesn't try again to delete what is left of other archives, and leaves it to the caller to
    /// record a failure in the audit log.
    private func deleteArchiveWithoutRetries(
        manifest: ArchiveManifest,
        onWarning: (@Sendable (String) async -> Void)?
    ) async throws {
        let fm = FileManager.default
        let indexFile = vault.indexFileURL(for: manifest.archiveId)
        let moved = try await moveFolderAway(of: manifest)

        // Remove index entry first so refcount calculations reflect remaining archives
        let hasIndexEntry = fm.fileExists(atPath: indexFile.path)
        // Without the share, nothing is found either. This is checked last, so that it also notices a share that was
        // disconnected while looking.
        guard moved != nil || hasIndexEntry || vault.isPresent else {
            throw VaultStoreError.vaultNotMounted(vault.rootURL.path)
        }
        if hasIndexEntry {
            do {
                try fm.removeItem(at: indexFile)
            } catch {
                // The archive is still listed, so it has to stay usable.
                if let moved { try await moveBack(moved.url, of: manifest) }
                throw error
            }
        }
        // The archive can't be found any more, so finish deleting it even if some files of its folder can't be deleted now.
        var leftover: (folder: URL, reason: String)?
        var linkNote: String?
        if let moved, let link = moved.link {
            linkNote = await deleteLink(moved.url, link, of: manifest)
        } else if let moved {
            var folder = moved.url
            do {
                folder = try vault.markAsDeleted(folder)
                try fm.removeItem(at: folder)
            } catch {
                if !vault.wasDeletedElsewhere(folder, from: moved.parent) { leftover = (folder, MessageText.message(of: error)) }
            }
        }

        // For Ollama, garbage-collect NAS blobs no longer referenced by any remaining archive
        var auditDetail = "Removed archive \(MessageText.singleLine(String(manifest.archiveId.prefix(8)))) from share"
        if let linkNote { auditDetail += ". \(linkNote)" }
        if manifest.providerId == .ollama {
            do {
                for blob in try vault.unusedOllamaBlobs(of: manifest) {
                    // Not `removeItem`: if this is a folder, that deletes everything in it.
                    unlink(blob.path)
                }
            } catch {
                // The archive itself is already gone, so finish deleting it.
                let note = "Its files in ollama-blobs/ were kept, because not every archive on the share can be read and one of them might need them. (\(MessageText.message(of: error)))"
                auditDetail += ". \(note)"
                leftover?.reason += " \(note)"
            }
        }

        // Before anything else can fail, because nothing else says where the link led.
        if let linkNote {
            await onWarning?("The archive of \(MessageText.singleLine(manifest.displayName)) was deleted. \(linkNote).")
        }
        try await database.deleteManifest(archiveId: manifest.archiveId, of: vault)
        if let leftover {
            throw TransferError.archivePartlyDeleted(
                model: manifest.displayName,
                stagingFolder: vault.pathInVault(leftover.folder),
                reason: leftover.reason
            )
        }
        try? await database.appendAudit(AuditRecord(
            action: "delete_archive",
            modelName: manifest.displayName,
            providerId: manifest.providerId.rawValue,
            bytesTransferred: 0,
            bytesReclaimed: 0,
            status: "completed",
            detail: auditDetail
        ))
    }

    /// What was in place of an archive's folder, moved away until the archive's index entry is gone.
    private struct MovedFolder {
        let url: URL
        /// The `parentIdentity` of `url`, if it's a folder.
        var parent: FileIdentity?
        /// Set if it's only a link.
        var link: Link?

        struct Link {
            /// The path that it leads to: as written in the link if nothing is found there, otherwise the full path of the folder.
            let target: String
            let found: Found
        }

        /// What is where a link leads.
        enum Found { case nothing, emptyFolder, files }
    }

    /// Moves the folder of an archive that is being deleted into `.staging/`, or hides it where it is if it's on another disk,
    /// and returns its new location. If there is only a link in its place, hides that where it is too, because a relative link
    /// leads somewhere else from `.staging/`.
    /// Returns nil if there is nothing to delete: the folder is gone, or it holds a different archive, which stays.
    ///
    /// Another computer can replace the folder at any time, so what it holds is only certain once it has been moved.
    /// Checking it before that too means that a different archive that is already there is never moved.
    private func moveFolderAway(of manifest: ArchiveManifest) async throws -> MovedFolder? {
        func notDeleted(_ reason: String) -> TransferError {
            .archiveNotDeleted(
                model: manifest.displayName, detail: "\(manifest.archiveFolderRelativePath): \(reason)"
            )
        }
        func check<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch {
                throw notDeleted(error.localizedDescription)
            }
        }

        let folder = vault.archiveDirectoryURL(for: manifest)
        guard try check({ try vault.hasFolder(of: manifest) }) else {
            if let broken = try check({ try vault.brokenLink(aboveFolderOf: manifest) }) {
                throw TransferError.archiveBehindBrokenLink(model: manifest.displayName, link: broken.folder, target: broken.target)
            }
            guard let link = vault.link(inPlaceOfFolderOf: manifest) else { return nil }
            return try await hideBrokenLink(link, of: manifest)
        }
        let before = try check { try vault.contents(of: folder, expecting: manifest.archiveId) }
        guard before != .anotherArchive else { return nil }

        let isLink = vault.linkTarget(folder) != nil
        let moved: URL
        do {
            if isLink {
                moved = vault.hiddenURL(forDeleting: folder)
                try await faultHook.beforeMoveArchiveFolder(from: folder, to: moved)
                try vault.rename(folder, to: moved)
            } else {
                try await faultHook.beforeMoveArchiveFolder(from: folder, to: vault.stagingRootURL)
                moved = try vault.moveToStaging(folder, deleting: manifest.archiveId)
            }
        } catch {
            throw TransferError.ioFailure(
                path: folder.path,
                underlying: "The archive was NOT deleted, because its folder couldn't be moved. (\(MessageText.singleLine(error.localizedDescription)))"
            )
        }

        let parent = vault.parentIdentity(of: moved)
        let linkTarget = vault.linkTarget(moved)
        let wasSwapped = (linkTarget != nil) != isLink
        let after = Result { try check { try vault.contents(of: moved, expecting: manifest.archiveId) } }
        if case .success(let found) = after, found == .expectedArchive || found == before, !wasSwapped {
            guard let linkTarget else { return MovedFolder(url: moved, parent: parent) }
            // The full path, because a relative one doesn't tell the user where to look. If the folder's disk was just
            // disconnected, this is still `moved`.
            let target = PathHelpers.canonicalFolder(moved)
            // If it can't be listed, there may be files in it.
            let names = try? FileManager.default.contentsOfDirectory(atPath: target.path)
            // A folder counts whatever its name, because there may be other files in it.
            let isEmpty = names?.allSatisfy {
                PathHelpers.isIgnoredSystemFile(name: $0) && !PathHelpers.isDirectory(at: target.appendingPathComponent($0))
            } == true
            return MovedFolder(url: moved, link: .init(
                target: target == moved ? linkTarget : target.path, found: isEmpty ? .emptyFolder : .files
            ))
        }
        try await moveBack(moved, of: manifest)
        guard !wasSwapped else {
            // `after` may be about another folder, because a relative link leads somewhere else from `.staging/`.
            throw TransferError.ioFailure(
                path: folder.path,
                underlying: "The archive was NOT deleted, because its folder was replaced during the deletion. Try again."
            )
        }
        guard try after.get() == .anotherArchive else {
            // A different archive may be on its way into the folder, with its manifest still to come.
            throw notDeleted("The manifest disappeared or was damaged during the deletion.")
        }
        return nil
    }

    /// Renames the broken link in place of an archive's folder so that it's hidden. Throws, and leaves everything as it is, if
    /// something else is there by then, or if the link works again because its disk was connected.
    private func hideBrokenLink(_ link: URL, of manifest: ArchiveManifest) async throws -> MovedFolder {
        func notDeleted(_ reason: String) -> TransferError {
            .ioFailure(
                path: link.path,
                underlying: "The archive was NOT deleted, because the broken link in place of its folder \(reason)"
            )
        }

        let hidden = vault.hiddenURL(forDeleting: link)
        do {
            try await faultHook.beforeMoveArchiveFolder(from: link, to: hidden)
            try vault.rename(link, to: hidden)
        } catch {
            throw notDeleted("couldn't be deleted. (\(MessageText.message(of: error)))")
        }
        if let target = vault.linkTarget(hidden), (try? vault.exists(hidden)) == false {
            return MovedFolder(url: hidden, link: .init(target: target, found: .nothing))
        }
        try await moveBack(hidden, of: manifest)
        throw notDeleted("was replaced or works again now. Try again.")
    }

    /// Deletes a link that `moveFolderAway` hid, and returns what to tell the user about it. If it can't be deleted, it stays
    /// hidden, so it doesn't keep the app from reading the other archives. If it isn't found, it may still exist, such as on a
    /// share that was disconnected, so the message leaves that open.
    private func deleteLink(_ hidden: URL, _ link: MovedFolder.Link, of manifest: ArchiveManifest) async -> String {
        var intro = "Its folder \(MessageText.singleLine(manifest.archiveFolderRelativePath)) was a link to \(MessageText.singleLine(link.target))"
        // An empty folder can stay behind where a disk was mounted, so the files may still exist then too.
        let whereFilesAre: (ifLinkStays: String, ifLinkIsGone: String)
        switch link.found {
        case .nothing:
            intro += ", which can't be found"
            whereFilesAre = (
                "If the archive's files still exist, such as on a disk that isn't connected, they still use space",
                "if the archive's files are still there, such as on a disk that isn't connected, they still use space"
            )
        case .emptyFolder:
            intro += ", which was an empty folder when it was checked"
            whereFilesAre = (
                "If the archive's files are somewhere else, such as on a disk that isn't connected, they still use space",
                "if the archive's files are somewhere else, such as on a disk that isn't connected, they still use space"
            )
        case .files:
            whereFilesAre = (
                "The files in the folder that it leads to were kept and still use space",
                "the files in the folder that it led to are still there and still use space"
            )
        }
        do {
            try await faultHook.beforeDeleteLink(at: hidden)
            guard unlink(hidden.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            return "\(intro). The link couldn't be deleted. (\(MessageText.message(of: error))) If it's still on the share, it is hidden as \(MessageText.singleLine(vault.pathInVault(hidden))), and the app ignores it. \(whereFilesAre.ifLinkStays)"
        }
        return "\(intro). Only the link was deleted, so \(whereFilesAre.ifLinkIsGone)"
    }

    /// Moves something that must not be deleted back to where `moveFolderAway` took it from.
    private func moveBack(_ staged: URL, of manifest: ArchiveManifest) async throws {
        let folder = vault.archiveDirectoryURL(for: manifest)
        do {
            try await faultHook.beforeMoveArchiveFolder(from: staged, to: folder)
            try FileManager.default.moveItem(at: staged, to: folder)
        } catch {
            throw TransferError.archiveNotMovedBack(
                folder: manifest.archiveFolderRelativePath,
                stagingFolder: vault.pathInVault(staged),
                detail: error.localizedDescription
            )
        }
    }

    // MARK: - Provider-Aware Local Verification & Cleanup

    /// The files and links in an archive, with an Ollama model's manifests where `model`, the local copy, has them. Ollama can
    /// move a manifest without changing it, such as from a file in `manifests` to one in `blobs/` that `manifests-v2` links
    /// to, or delete one of two. Leaves out files in `blobs/` that the local copy lacks and doesn't use, such as those of
    /// another manifest in a list.
    ///
    /// These are as archived if the local copy has a manifest whose contents aren't in the archive. Throws if the archive has
    /// them, but only as part of a list, or if Ollama would use another version of the model after restoring the archive than it
    /// does now: that brings back every archived manifest where it was, and Ollama uses only one of them.
    /// This only compares manifests, so `verifyLocalMatchesArchivedContent` still has to check the files and links.
    private func contents(
        of archive: ArchiveManifest, whereOllamaMovedThemFor model: LocalModel
    ) async throws -> (files: [ModelFileRecord], symlinks: [SymlinkRecord]) {
        let asArchived = (archive.files, archive.symlinks)
        guard model.providerId == .ollama, archive.modelKey == model.id else { return asArchived }
        let rootURL = URL(fileURLWithPath: model.rootPath, isDirectory: true)
        func isOnMac(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(path).path)
        }
        func linkedBlobPath(_ link: SymlinkRecord) -> String { "blobs/" + (link.target as NSString).lastPathComponent }

        // Another model can have the same manifest, but restoring the archive wouldn't bring back its name. Not even the
        // archive's ID tells whose manifests it has, if it was edited.
        let pathInID = OllamaModelName.pathInID(ofManifestAt: model.relativePath)
        func isOfModel(_ path: String) -> Bool { OllamaModelName.pathInID(ofManifestAt: path) == pathInID }
        let linkedPaths = Set(archive.symlinks.filter { isOfModel($0.linkPath) }.map(linkedBlobPath))
        let manifests = archive.files.filter { isOfModel($0.relativePath) || linkedPaths.contains($0.relativePath) }
        let manifestsByHash = Dictionary(manifests.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })

        let archivedPaths = Set(archive.files.map(\.relativePath))
        var moved: [ModelFileRecord] = []
        var localHashes: [String: String] = [:]
        // Older app versions saved a linked manifest without the link.
        var lacksLink = false
        for path in Set(model.ollamaManifestFiles + model.symlinks.map(linkedBlobPath)) where isOnMac(path) {
            let url = rootURL.appendingPathComponent(path)
            // Reading something else, such as a named pipe, may never end.
            guard let status = try? fileStatus(url.path, followLinks: true), status.st_mode & S_IFMT == S_IFREG else {
                return asArchived
            }
            let hash = try await FileHasher.hashFile(at: url, bypassCache: false).sha256
            localHashes[path] = hash
            guard let archived = manifestsByHash[hash] else {
                guard archive.files.contains(where: { $0.relativePath == path && $0.sha256 == hash }) else { return asArchived }
                guard linkedPaths.isEmpty else {
                    throw TransferError.localContentChanged(
                        model: model.displayName, detail: "\(path) isn't a manifest of this model in the archive, but is used as one now"
                    )
                }
                lacksLink = true
                continue
            }
            guard !archivedPaths.contains(path) else { continue }
            // Restoring the archive would bring back a link to this file, but not the file.
            guard !linkedPaths.contains(path) else { return asArchived }
            moved.append(ModelFileRecord(relativePath: path, sizeBytes: archived.sizeBytes, sha256: hash))
        }
        let manifestPaths = Set(manifests.map(\.relativePath))
        // The names are digests, so they mean the same in capitals.
        let usedBlobs = Set(model.ollamaBlobDigests.map { $0.lowercased() })
        let missing = Set(archive.files.map(\.relativePath).filter { !isOnMac($0) })
        let unneeded = missing.filter { path in
            manifestPaths.contains(path) && !lacksLink
                || ArchiveManifest.ollamaBlobName(atPath: path).map { !usedBlobs.contains($0.lowercased()) } ?? false
        }
        let files = archive.files.filter { !unneeded.contains($0.relativePath) } + moved

        /// The manifest that Ollama uses, and the file with its contents, which for a link is in `blobs/`.
        func usedManifest(files: [String], links: [SymlinkRecord]) -> (path: String, file: String)? {
            (files.map { (path: $0, file: $0) } + links.map { (path: $0.linkPath, file: linkedBlobPath($0)) })
                .min { OllamaModelName.isPreferred($0.path, to: $1.path) }
        }
        let now = usedManifest(
            files: model.ollamaManifestFiles.filter { localHashes[$0] != nil },
            links: model.symlinks.filter { localHashes[linkedBlobPath($0)] != nil }
        )
        let restored = usedManifest(
            files: archive.files.map(\.relativePath).filter(isOfModel),
            links: archive.symlinks.filter { isOfModel($0.linkPath) && archivedPaths.contains(linkedBlobPath($0)) }
        )
        guard let now, let restored else { return asArchived }
        let archivedBlobs = Dictionary(
            archive.archivedOllamaBlobNames.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let restoredURL = ArchiveManifest.ollamaBlobName(atPath: restored.file).map(vault.ollamaBlobURL)
            ?? vault.payloadDirectoryURL(for: archive).appendingPathComponent(restored.file)
        let isSameManifest = localHashes[now.file] == archive.files.first { $0.relativePath == restored.file }?.sha256
        func locateArchivedBlob(_ name: String) -> OllamaProvider.BlobLocation {
            archivedBlobs[name.lowercased()].map { .path(vault.ollamaBlobURL(for: $0).path) } ?? .missing
        }
        // The same list can lead to another version, if the archive has more of its manifests than this Mac.
        let missingBlobs = Set(unneeded.compactMap(ArchiveManifest.ollamaBlobName).map { $0.lowercased() })
        let hasSameBlobs = OllamaProvider.blobNames(inDocumentAt: restoredURL.path, locateBlob: locateArchivedBlob)?
            .allSatisfy { !missingBlobs.contains($0.lowercased()) } ?? false
        guard isSameManifest && hasSameBlobs || OllamaProvider.isSameVersion(
            manifestAt: rootURL.appendingPathComponent(now.file).path,
            locateBlob: { isOnMac("blobs/\($0)") ? .path(rootURL.appendingPathComponent("blobs/\($0)").path) : .missing },
            asManifestAt: restoredURL.path,
            locateOtherBlob: locateArchivedBlob
        ) else {
            throw TransferError.localContentChanged(
                model: model.displayName, detail: "\(now.path) is another version of the model than \(restored.path) in the archive"
            )
        }
        // Where the links led in the scan, because those are the manifests that were compared.
        return (files, model.symlinks + archive.symlinks.filter { !isOfModel($0.linkPath) })
    }

    /// Confirms that the live local files on disk still match the archived file list, symlinks, sizes, and SHA-256 hashes
    /// before removing local files. Prevents data loss if a model was updated or new files were downloaded after scan/archive.
    /// Returns the state of the local copy from before the comparison, or nil for an Ollama model. Compare it again right before
    /// removing the copy, because reading the files can take long enough for something to change.
    private func verifyLocalMatchesArchivedContent(
        model: LocalModel,
        expectedFiles: [ModelFileRecord],
        expectedSymlinks: [SymlinkRecord]
    ) async throws -> LocalCopyState? {
        let fm = FileManager.default

        if model.providerId == .ollama {
            let rootURL = URL(fileURLWithPath: model.rootPath, isDirectory: true)
            let manifestURL = URL(fileURLWithPath: model.fullPath)
            guard fm.fileExists(atPath: manifestURL.path) else {
                throw TransferError.localContentChanged(model: model.displayName, detail: "local manifest is missing")
            }

            for expected in expectedFiles {
                let liveURL = rootURL.appendingPathComponent(expected.relativePath)
                guard fm.fileExists(atPath: liveURL.path) else {
                    throw TransferError.localContentChanged(model: model.displayName, detail: "missing local file \(expected.relativePath)")
                }
                let attrs = PathHelpers.fileAttributes(at: liveURL)
                if attrs.size != expected.sizeBytes {
                    throw TransferError.localContentChanged(model: model.displayName, detail: "\(expected.relativePath) size changed on disk")
                }
                if let expectedSHA = expected.sha256 {
                    let liveHash = try await FileHasher.hashFile(at: liveURL, bypassCache: false)
                    if liveHash.sha256 != expectedSHA {
                        throw TransferError.localContentChanged(model: model.displayName, detail: "\(expected.relativePath) contents changed on disk")
                    }
                }
            }
            // Last, because reading the files can take long enough for the manifest to be replaced.
            try Self.checkOllamaBlobs(of: model, files: expectedFiles)
            for link in expectedSymlinks {
                let blob = OllamaProvider.linkedBlobName(at: rootURL.path + "/" + link.linkPath, modelsRootPath: rootURL.path)
                if let blob, blob != (link.target as NSString).lastPathComponent {
                    throw TransferError.localContentChanged(model: model.displayName, detail: "\(link.linkPath) links to another file")
                }
            }
            return nil
        }

        let targetURL = URL(fileURLWithPath: model.fullPath)
        guard fm.fileExists(atPath: targetURL.path) else {
            throw TransferError.localContentChanged(model: model.displayName, detail: "local path no longer exists")
        }
        if PathHelpers.isSymlink(at: targetURL) {
            throw TransferError.localContentChanged(model: model.displayName, detail: "local path was replaced by a symlink")
        }
        if model.providerId == .huggingFace {
            let repoEntryURL = model.huggingFaceRepoEntryURL
            guard let targetStat = try? fileStatus(targetURL.path, followLinks: false),
                  let entryStat = try? fileStatus(repoEntryURL.path, followLinks: true),
                  FileIdentity(targetStat) == FileIdentity(entryStat) else {
                throw TransferError.localContentChanged(model: model.displayName, detail: "local link target changed")
            }
        }

        let state = try LocalCopyState(of: model)
        if !PathHelpers.isDirectory(at: targetURL) {
            guard expectedFiles.count == 1, let expected = expectedFiles.first else {
                throw TransferError.localContentChanged(model: model.displayName, detail: "local single-file structure does not match archive")
            }
            let attrs = PathHelpers.fileAttributes(at: targetURL)
            if attrs.size != expected.sizeBytes {
                throw TransferError.localContentChanged(model: model.displayName, detail: "file size changed on disk")
            }
            if let expectedSHA = expected.sha256 {
                let liveHash = try await FileHasher.hashFile(at: targetURL, bypassCache: false)
                if liveHash.sha256 != expectedSHA {
                    throw TransferError.localContentChanged(model: model.displayName, detail: "file contents changed on disk")
                }
            }
            return state
        }

        // Directory model: re-walk live directory to ensure no files/symlinks were added, removed, or modified
        let liveWalk = try Self.walkFolder(of: model)
        try Self.checkPaths(of: model, in: liveWalk)
        let liveRelPaths = Set(liveWalk.files.map(\.relativePath))
        let expectedRelPaths = Set(expectedFiles.map(\.relativePath))

        if liveRelPaths != expectedRelPaths {
            let added = liveRelPaths.subtracting(expectedRelPaths).sorted()
            let removed = expectedRelPaths.subtracting(liveRelPaths).sorted()
            var parts: [String] = []
            if !added.isEmpty { parts.append("new local file(s): \(added.prefix(3).joined(separator: ", "))") }
            if !removed.isEmpty { parts.append("missing local file(s): \(removed.prefix(3).joined(separator: ", "))") }
            throw TransferError.localContentChanged(model: model.displayName, detail: parts.joined(separator: "; "))
        }

        if Set(liveWalk.symlinks) != Set(expectedSymlinks) {
            throw TransferError.localContentChanged(model: model.displayName, detail: "symlinks changed on disk")
        }
        // Targets that only encode an accent in another way are equal as strings. A restore can change that, which is fine unless
        // they lead to different items, as they can on some network shares.
        let expectedTargets = Dictionary(expectedSymlinks.map { ($0.linkPath, $0.target) }, uniquingKeysWith: { first, _ in first })
        for link in liveWalk.symlinks {
            guard let expected = expectedTargets[link.linkPath], !expected.utf8.elementsEqual(link.target.utf8) else { continue }
            let folder = (model.fullPath + "/" + link.linkPath as NSString).deletingLastPathComponent
            func place(_ target: String) -> PlaceIdentity? {
                PathHelpers.place(ofItemAt: PathHelpers.isAbsolute(target) ? target : folder + "/" + target)
            }
            if place(expected) != place(link.target) {
                throw TransferError.localContentChanged(model: model.displayName, detail: "\(link.linkPath) links to another file")
            }
        }

        // Older versions listed two hard links whose names differ only in how an accent is encoded as one path, twice.
        let expectedByPath = Dictionary(grouping: expectedFiles, by: \.relativePath)
        for liveFile in liveWalk.files {
            guard let expected = expectedByPath[liveFile.relativePath] else {
                throw TransferError.localContentChanged(model: model.displayName, detail: "unexpected local file \(liveFile.relativePath)")
            }
            if expected.contains(where: { $0.sizeBytes != liveFile.sizeBytes }) {
                throw TransferError.localContentChanged(model: model.displayName, detail: "\(liveFile.relativePath) size changed on disk")
            }
            let expectedHashes = Set(expected.compactMap(\.sha256))
            if !expectedHashes.isEmpty, let abs = liveFile.absolutePath {
                let liveHash = try await FileHasher.hashFile(at: URL(fileURLWithPath: abs), bypassCache: false)
                if expectedHashes != [liveHash.sha256] {
                    throw TransferError.localContentChanged(model: model.displayName, detail: "\(liveFile.relativePath) contents changed on disk")
                }
            }
        }
        return state
    }

    /// Throws if moving the folder of `model` to the Trash could move another one instead. What is in it goes along, whatever its
    /// name.
    public static func checkCanBeTrashed(_ model: LocalModel) throws {
        guard PathHelpers.isOpenedByFileManager(model.fullPath) else {
            throw TransferError.accentEncodingNotSupported(model: model.displayName, path: model.fullPath)
        }
    }

    /// Throws if reading, removing or restoring the files of `model` would open others instead (see `pathNotOpened`), or if
    /// an archive can't hold all that is in its folder (see `unarchivableItem`).
    private static func checkPaths(of model: LocalModel, in walk: ModelFolderWalk? = nil) throws {
        if let path = pathNotOpened(of: model, in: walk) {
            throw TransferError.accentEncodingNotSupported(model: model.displayName, path: path)
        }
        if let item = unarchivableItem(in: model) { throw item.error }
    }

    /// Something that is in the folder of `model` now but that a scan leaves out: a folder that can't be opened, or a link whose
    /// target can't be recorded (see `PathHelpers.linkTarget`). An archive would lack it, and removing the model would lose it.
    /// Nil for an Ollama model, which isn't a folder: `ollamaScanMismatch` finds manifests that a scan leaves out.
    private static func unarchivableItem(in model: LocalModel) -> (problem: String, error: TransferError)? {
        unarchivableItem(at: model.fullPath, providerId: model.providerId, displayName: model.displayName)
    }

    private static func unarchivableItem(
        at path: String, providerId: ProviderID, displayName: String
    ) -> (problem: String, error: TransferError)? {
        let folder = URL(fileURLWithPath: path)
        guard providerId != .ollama, PathHelpers.isDirectory(at: folder) else { return nil }
        var closed: [(path: String, error: any Error)] = []
        var links: [String] = []
        // If this throws, so does the walk that compares the files before they are removed.
        _ = try? PathHelpers.walkDirectory(
            rootURL: folder,
            onUnopened: { if !UnopenedFolders.isMissing($1) { closed.append(($0.path, $1)) } },
            onUnrecordedLink: { links.append($0) }
        )
        if let (path, error) = closed.min(by: { $0.path < $1.path }) {
            let reason = MessageText.message(of: error)
            return (
                TransferError.folderProblem(at: path, reason: reason),
                .folderNotReadable(model: displayName, path: path, reason: reason)
            )
        }
        return links.min().map {
            let link = path + "/" + $0
            return (TransferError.linkProblem(at: link), .linkNotRecordable(model: displayName, path: link))
        }
    }

    /// The path of `model`, or of one of its files or links, if `FileManager` would open something else there, such as the file
    /// of another model: see `PathHelpers.isOpenedByFileManager`. Also one of two in the model whose names differ only in how an
    /// accent is encoded if that can't tell them apart, because they are hard links: restoring would put both in one place.
    /// `walk` is what the model's folder holds now, if the scan may be out of date.
    static func pathNotOpened(
        of model: LocalModel, in walk: ModelFolderWalk? = nil, place: (String) -> PlaceIdentity? = PathHelpers.place(ofItemAt:)
    ) -> String? {
        let folder = model.providerId == .ollama ? model.rootPath : model.fullPath
        let links = (walk?.symlinks ?? model.symlinks).map { (name: $0.linkPath, path: "\(folder)/\($0.linkPath)") }
        let items = (walk?.files ?? model.files).map { (name: $0.relativePath, path: $0.absolutePath) } + links
        let paths = [model.fullPath] + items.compactMap(\.path) + pathsUsedByCleanup(of: model)
        if let path = paths.first(where: { !PathHelpers.isOpenedByFileManager($0, place: place) }) { return path }
        // Two manifests of an Ollama model can name one file, and its names have no accents.
        guard model.providerId != .ollama else { return nil }
        var names: Set<String> = [] // Equal however their accents are encoded.
        return items.first { !names.insert($0.name).inserted }?.path
    }

    /// Where cleanup looks for what it removes, if that isn't where the scan found the files. Links can lead from there to those,
    /// so one path can be a problem and the other not.
    private static func pathsUsedByCleanup(of model: LocalModel) -> [String] {
        switch model.providerId {
        case .ollama: model.files.map { model.rootPath + "/" + $0.relativePath }
        case .huggingFace: [model.huggingFaceRepoEntryURL.path]
        default: []
        }
    }

    /// Throws if an Ollama model isn't as in the scan that `model` is from: see `ollamaScanMismatch`.
    private static func checkOllamaBlobs(of model: LocalModel, copiesFolder: URL? = nil, files: [ModelFileRecord]) throws {
        if let mismatch = ollamaScanMismatch(of: model, copiesFolder: copiesFolder, files: files) {
            throw TransferError.localContentChanged(model: model.displayName, detail: mismatch)
        }
    }

    /// How an Ollama model differs from the scan that `model` is from, for example because of `ollama pull`: its manifests
    /// can't be read or name other blobs, it has a manifest that the scan didn't find or couldn't read, or may have one in a
    /// folder that can't be opened, or `files`, which are the files in the archive, lack one of its manifests or a blob that is
    /// on this Mac, or include one that is gone from this Mac or has another size here. If `copiesFolder` is given, checks the
    /// copies of the manifests there, and not whether `files` are still on this Mac. Nil if it doesn't differ, and for models
    /// that aren't Ollama's.
    private static func ollamaScanMismatch(
        of model: LocalModel, copiesFolder: URL? = nil, files: [ModelFileRecord]
    ) -> String? {
        guard model.providerId == .ollama else { return nil }
        guard let blobNames = OllamaProvider.blobNames(usedBy: model, copiesFolder: copiesFolder) else {
            return "manifest can't be read"
        }
        guard blobNames == Set(model.ollamaBlobDigests) else { return "manifest names different files" }
        let rootURL = URL(fileURLWithPath: model.rootPath, isDirectory: true)
        // By place, because a path may be spelled in another way now, and a new manifest can be a hard link to a scanned one.
        func place(_ path: String) -> PlaceIdentity? { try? PlaceIdentity(rootURL.path + "/" + path) }
        let scanned = Set((model.ollamaManifestFiles + model.symlinks.map(\.linkPath)).compactMap(place))
        var unreadable: [String] = []
        let manifests = OllamaProvider.manifestPaths(
            ofModelAt: model.relativePath, in: model.rootPath, onUnreadable: { unreadable.append($0) }
        )
        if let new = manifests.first(where: { path in place(path).map { !scanned.contains($0) } ?? true }) {
            return "\(new) is new or can't be read"
        }
        if let path = unreadable.first { return "\(path) can't be read" }
        // The scan leaves out blobs that are missing, but they may have been downloaded since.
        let added = Set(blobNames.map { "blobs/\($0)" } + model.ollamaManifestFiles).subtracting(files.map(\.relativePath))
            .filter { FileManager.default.fileExists(atPath: rootURL.appendingPathComponent($0).path) }.sorted()
        guard added.isEmpty else { return "new local file(s): \(added.prefix(3).joined(separator: ", "))" }

        // Once the files are copied, the archive has them, whatever happens to those on this Mac.
        guard copiesFolder == nil else { return nil }
        // Where the scan found each file, because it is copied from there. The files of an archive have no such path.
        func url(of file: ModelFileRecord) -> URL {
            file.absolutePath.map { URL(fileURLWithPath: $0) } ?? rootURL.appendingPathComponent(file.relativePath)
        }
        let missing = files.filter { !FileManager.default.fileExists(atPath: url(of: $0).path) }.map(\.relativePath).sorted()
        guard missing.isEmpty else { return "missing local file(s): \(missing.prefix(3).joined(separator: ", "))" }
        let resized = files.first { PathHelpers.fileAttributes(at: url(of: $0)).size != $0.sizeBytes }
        return resized.map { "\($0.relativePath) size changed on disk" }
    }

    /// What tells whether anything in the local copy of a model was added, removed or changed, other than an Ollama model.
    private struct LocalCopyState: Equatable {
        /// Compared by their bytes, because strings are equal if they differ only in how an accent is encoded.
        private struct Item: Hashable {
            let path: Data
            /// Of a link.
            var target: Data?
            /// Of a file or folder: its device, number, size, and when its contents and attributes changed. The last can't be set by a
            /// program that keeps the date of what it copies.
            var status: [Int] = []
        }

        private var items: Set<Item> = []

        /// Throws if something in the folder can't be read or recorded. Goes through it only once, so that nothing is missed
        /// in between.
        init(of model: LocalModel) throws {
            let folder = URL(fileURLWithPath: model.fullPath)
            var paths = HuggingFaceSharedBlobStore.storeBlobs(of: model).map(\.path)
            if PathHelpers.isDirectory(at: folder) {
                var problem: TransferError?
                let walk = try PathHelpers.walkDirectory(
                    rootURL: folder,
                    onUnopened: {
                        problem = .folderNotReadable(model: model.displayName, path: $0.path, reason: MessageText.message(of: $1))
                    },
                    onUnrecordedLink: { problem = .linkNotRecordable(model: model.displayName, path: model.fullPath + "/" + $0) }
                )
                if let problem { throw problem }
                items = Set(walk.symlinks.map { Item(path: Data($0.linkPath.utf8), target: Data($0.target.utf8)) })
                paths += walk.files.compactMap(\.absolutePath)
                // After the files, because the date of a folder tells if something was added since it was listed. It also tells
                // if something was moved away and back.
                var folders: Set<String> = [""]
                for item in walk.files.map(\.relativePath) + walk.symlinks.map(\.linkPath) {
                    var parent = (item as NSString).deletingLastPathComponent
                    while folders.insert(parent).inserted { parent = (parent as NSString).deletingLastPathComponent }
                }
                paths += folders.map { model.fullPath + "/" + $0 }
            } else {
                paths.append(folder.path)
            }
            for path in paths {
                // Nil if it's gone.
                let status = (try? fileStatus(path, followLinks: false)).map { info in
                    [
                        Int(info.st_dev), Int(truncatingIfNeeded: info.st_ino), Int(info.st_size),
                        info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec,
                    ]
                }
                items.insert(Item(path: Data(path.utf8), status: status ?? []))
            }
        }
    }

    private struct LocalCleanupResult {
        /// 0 when moving to the Trash.
        var reclaimedBytes: Int64 = 0
        /// Where shared-store files are in the Trash if they became items of their own, because they couldn't go in with
        /// their repo.
        var separatelyTrashed: [URL] = []
        /// Why an Ollama model's blobs stayed, if they did because it can't be told whether another model needs them.
        var blobsKeptBecause: (any Error)?
        /// Whether any of an Ollama model's blobs were removed.
        var deletedOtherBlobs = false
        /// An Ollama model's blobs that stayed because the archive lacks them.
        var unarchivedBlobs: Set<String> = []
        /// The ID for the audit record of the finished cleanup. It replaces the record that `recordTrashStart` saved, if
        /// any. If it can't be saved, that one still lists the files that went to the Trash separately.
        var auditId = UUID().uuidString

        /// For the end of an audit message: which files stayed on the Mac, or what "Put Back" on the repo folder alone would
        /// leave in the Trash.
        var note: String {
            var note = ""
            if !unarchivedBlobs.isEmpty {
                let names = unarchivedBlobs.map(MessageText.singleLine).sorted().joined(separator: ", ")
                note += ". \(unarchivedBlobs.count) file(s) in blobs/ stayed on the Mac, because the archive lacks them: \(names)"
            }
            if let blobsKeptBecause {
                let files = deletedOtherBlobs ? "Some of its files" : "Its files"
                note += ". \(files) in blobs/ stayed on the Mac, because another Ollama model might need them. (\(blobsKeptBecause.localizedDescription))"
            }
            if !separatelyTrashed.isEmpty {
                note += ". \(separatelyTrashed.count) weight file(s) went to the Trash as separate items. "
                    + "To use this copy again, put these back along with the model's folder: \(TransferEngine.auditNames(of: separatelyTrashed))"
            }
            return note
        }
    }

    /// The names of `items` for an audit record. They are escaped here, because the audit log leaves backslashes as they are.
    private static func auditNames(of items: some Sequence<URL>) -> String {
        items.map { MessageText.singleLine($0.lastPathComponent) }.sorted().joined(separator: ", ")
    }

    /// Saves which weight files are about to go to the Trash as separate items, and returns the record's ID. Nothing may
    /// go there if this throws: the files are named only by their hash, so nobody could tell what they belong to.
    private func recordTrashStart(of model: LocalModel, separateItems: Set<URL>) async throws -> String {
        let record = Self.trashRecord(
            of: model, status: "started",
            detail: "Moving local copy to macOS Trash, with \(separateItems.count) weight file(s) as separate items. "
                + "To use this copy again, put back the model's folder and any of these that are in the Trash, where their "
                + "names may have a suffix: \(Self.auditNames(of: separateItems))"
        )
        do {
            try await database.appendAudit(record)
        } catch {
            throw TransferError.trashListNotSaved(model: model.displayName, detail: error.localizedDescription)
        }
        return record.id
    }

    private static func trashRecord(
        id: String = UUID().uuidString, of model: LocalModel, status: String, detail: String
    ) -> AuditRecord {
        AuditRecord(
            id: id,
            action: "delete_local",
            modelName: model.displayName,
            providerId: model.providerId.rawValue,
            bytesTransferred: 0,
            bytesReclaimed: 0,
            status: status,
            detail: detail
        )
    }

    /// `archivedFiles` are the files that the archive has. `verifyLocalMatchesArchivedContent` must have compared them.
    /// `checked` is what it returned.
    private func performLocalCleanup(
        model: LocalModel, archivedFiles: [ModelFileRecord], checked: LocalCopyState?, mode: LocalCleanupMode
    ) async throws -> LocalCleanupResult {
        let fm = FileManager.default
        var reclaimed: Int64 = 0
        let freesSpaceImmediately = (mode == .deleteImmediatelyAfterVerify)

        if model.providerId == .ollama {
            // 1. Delete the model's local manifests FIRST, wherever Ollama keeps them
            let rootURL = URL(fileURLWithPath: model.rootPath)
            for path in model.ollamaManifestFiles + model.symlinks.map(\.linkPath) {
                let manifestURL = rootURL.appendingPathComponent(path)
                // `fileExists` is false for a link to a blob that is gone.
                let isLink = PathHelpers.isSymlink(at: manifestURL)
                guard isLink || fm.fileExists(atPath: manifestURL.path) else { continue }
                if freesSpaceImmediately && !isLink {
                    reclaimed += Self.bytesFreedByDeletingFile(at: manifestURL)
                }
                try removeOrTrash(url: manifestURL, mode: mode)
                pruneEmptyParentDirectories(
                    startingAt: manifestURL.deletingLastPathComponent(),
                    stoppingAt: rootURL.appendingPathComponent(String(path.prefix { $0 != "/" }))
                )
            }

            // 2. Delete ONLY blobs that the archive has and that no local model uses, also under a name in other case. Count
            // the LIVE uses on disk again right before each deletion, because Ollama may have added a model by then. It has
            // no lock to take, so a model that it adds between a count and that deletion can still lose the blob.
            let blobsRoot = rootURL.appendingPathComponent("blobs")
            let archivedPaths = Set(archivedFiles.map(\.relativePath))
            let blobNames = Set(model.ollamaBlobDigests)
            let archivedBlobs = blobNames.filter { archivedPaths.contains("blobs/\($0)") }
            var result = LocalCleanupResult()
            for digest in archivedBlobs {
                let blobURL = blobsRoot.appendingPathComponent(digest)
                guard fm.fileExists(atPath: blobURL.path) else { continue }
                let liveRefs: [String: Int]
                do {
                    liveRefs = try OllamaProvider.liveLocalBlobRefCounts(
                        in: model.rootPath, otherFolders: model.otherOllamaFolders
                    )
                } catch {
                    // Without the counts, any blob might still be needed.
                    result.blobsKeptBecause = error
                    break
                }
                guard liveRefs[digest.lowercased()] == nil else { continue }
                let freed = freesSpaceImmediately ? Self.bytesFreedByDeletingFile(at: blobURL) : 0
                try removeOrTrash(url: blobURL, mode: mode)
                reclaimed += freed
                result.deletedOtherBlobs = true
            }
            // The model lacked these at the last check, so any that are here now finished downloading after it.
            // Two names that differ only in case can be the same file.
            var seenFiles: Set<FileIdentity> = []
            result.unarchivedBlobs = blobNames.subtracting(archivedBlobs).filter { name in
                guard let file = try? fileStatus(blobsRoot.path + "/" + name, followLinks: true) else { return false }
                return seenFiles.insert(FileIdentity(file)).inserted
            }
            result.reclaimedBytes = reclaimed
            return result
        }

        // Standard directory or single-file local cleanup
        var result = LocalCleanupResult()
        let targetURL = URL(fileURLWithPath: model.fullPath)
        if fm.fileExists(atPath: targetURL.path) {
            // Hugging Face weights can live outside the repo folder, in the shared store: remove the repo's links
            // first, then only the shared files that nothing links to any more, in the cache or from an archive.
            let repoEntryURL = model.huggingFaceRepoEntryURL
            let storeBlobs = HuggingFaceSharedBlobStore.storeBlobs(of: model)
            var removableBlobs = storeBlobs.isEmpty
                ? [] : HuggingFaceSharedBlobStore.storeBlobsUsedOnly(
                    byRepoAt: repoEntryURL, files: model.files, archives: vault.loadEveryManifest
                )
            if freesSpaceImmediately {
                // Files outside the repo folder are counted when they are removed. A file that is also hard-linked from
                // elsewhere frees nothing. Look again, because that may have changed since the scan.
                if PathHelpers.isDirectory(at: targetURL) {
                    let storePaths = Set(storeBlobs.map(\.path))
                    let files = (try? Self.walkFolder(of: model).files) ?? model.files
                    reclaimed = files.filter { !$0.isSharedBlob && !storePaths.contains($0.absolutePath ?? "") }
                        .reduce(0) { $0 + $1.allocatedBytes }
                } else {
                    reclaimed = Self.bytesFreedByDeletingFile(at: targetURL)
                }
            }
            // After everything above that can take long.
            try await faultHook.beforeLastCheck(ofLocalCopyAt: targetURL)
            guard try LocalCopyState(of: model) == checked else {
                throw TransferError.localContentChanged(model: model.displayName, detail: "files or links changed while they were checked")
            }
            if mode == .moveToTrash, !storeBlobs.isEmpty {
                // Make the repo folder complete first, so that it is one Trash item and "Put Back" restores a working
                // model. That includes files other repos use too: those repos may be gone by the time it is put back.
                // The stored files are then only second names for data the folder holds. Remove those before the folder
                // goes, so that nothing is left behind if it can't be moved to the Trash.
                let heldByRepo = HuggingFaceSharedBlobStore.replaceStoreLinks(
                    inRepoAt: repoEntryURL, targetURL: targetURL, files: model.files
                )
                _ = removeUnreferencedSharedBlobs(
                    removableBlobs.intersection(heldByRepo), ofRepoAt: repoEntryURL, mode: .deleteImmediatelyAfterVerify
                )
                removableBlobs.subtract(heldByRepo)
            }
            let listsSeparateItems = mode == .moveToTrash && !removableBlobs.isEmpty
            if listsSeparateItems {
                result.auditId = try await recordTrashStart(of: model, separateItems: removableBlobs)
            }
            do {
                try removeOrTrash(url: targetURL, mode: mode)
            } catch {
                if listsSeparateItems {
                    try? await database.appendAudit(Self.trashRecord(
                        id: result.auditId, of: model, status: "failed",
                        detail: "Couldn't move local copy to macOS Trash. (\(MessageText.singleLine(error.localizedDescription)))"
                    ))
                }
                throw error
            }
            let removed = removeUnreferencedSharedBlobs(removableBlobs, ofRepoAt: repoEntryURL, mode: mode)
            result.reclaimedBytes = reclaimed + removed.freedBytes
            result.separatelyTrashed = removed.trashed
        }
        return result
    }

    /// What the folder of a model that isn't an Ollama model or a single file holds now, as a scan would report it.
    private static func walkFolder(of model: LocalModel) throws -> ModelFolderWalk {
        let folderURL = URL(fileURLWithPath: model.fullPath)
        return model.providerId == .huggingFace
            ? try HuggingFaceSharedBlobStore.walkRepo(at: model.huggingFaceRepoEntryURL, targetURL: folderURL)
            : try PathHelpers.walkModelFolder(rootURL: folderURL)
    }

    /// `model` with the disk space and hard links that its files have now, for counting what removing it would free. Leaves
    /// out files that the scan didn't list, because cleanup doesn't remove a folder that has any. Also leaves out what
    /// counting doesn't need, such as the metadata.
    private static func asOnDisk(_ model: LocalModel) -> LocalModel {
        let files = model.files.map { file in
            file.absolutePath.map {
                PathHelpers.fileRecord(
                    at: URL(fileURLWithPath: $0), relativePath: file.relativePath, isInSharedStore: model.isInSharedStore(file)
                )
            } ?? file
        }
        let folderURL = URL(fileURLWithPath: model.fullPath)
        let unlistedHardLinks = PathHelpers.isDirectory(at: folderURL)
            ? try? PathHelpers.walkModelFolder(rootURL: folderURL).unlistedHardLinks : nil
        return LocalModel(
            providerId: model.providerId,
            displayName: model.displayName,
            rootPath: model.rootPath,
            relativePath: model.relativePath,
            fullPath: model.fullPath,
            totalBytes: files.reduce(0) { $0 + $1.sizeBytes },
            allocatedBytes: files.reduce(0) { $0 + $1.allocatedBytes },
            fileCount: files.count,
            files: files,
            symlinks: model.symlinks,
            unlistedHardLinks: unlistedHardLinks ?? [:],
            huggingFaceHubPath: model.huggingFaceHubPath
        )
    }

    /// 0 if the file has another hard link, because that keeps its data on disk.
    private static func bytesFreedByDeletingFile(at url: URL) -> Int64 {
        PathHelpers.hardLinkID(ofFileAt: url) == nil ? PathHelpers.fileAttributes(at: url).allocated : 0
    }

    /// `blobs` are those from `storeBlobsUsedOnly`. Returns where the files are in the Trash, or the bytes freed immediately
    /// if they were deleted.
    private func removeUnreferencedSharedBlobs(
        _ blobs: Set<URL>, ofRepoAt repoURL: URL, mode: LocalCleanupMode
    ) -> (trashed: [URL], freedBytes: Int64) {
        var trashed: [URL] = []
        var freedBytes: Int64 = 0
        // Look again, because there may be a new link to one by now, such as in an archive that another computer saved.
        let unused = HuggingFaceSharedBlobStore.storeBlobsStillUnused(blobs, withoutRepoAt: repoURL, archives: vault.loadEveryManifest)
        for blob in unused {
            let freed = HuggingFaceSharedBlobStore.removeIfUnreferenced(blob) { url in
                if let inTrash = try removeOrTrash(url: url, mode: mode) { trashed.append(inTrash) }
                // Keep the manifest when trashing, so "Put Back" restores a blob that is still tracked.
                if mode == .deleteImmediatelyAfterVerify {
                    try? FileManager.default.removeItem(at: HuggingFaceSharedBlobStore.manifestURL(for: url))
                }
            }
            if mode == .deleteImmediatelyAfterVerify { freedBytes += freed }
        }
        return (trashed, freedBytes)
    }

    /// Returns where the item is in the Trash, or nil if it was deleted.
    @discardableResult
    private func removeOrTrash(url: URL, mode: LocalCleanupMode) throws -> URL? {
        switch mode {
        case .deleteImmediatelyAfterVerify:
            try FileManager.default.removeItem(at: url)
            return nil
        case .moveToTrash:
            return try moveToTrash(url)
        }
    }

    private func pruneEmptyParentDirectories(startingAt dir: URL, stoppingAt stopDir: URL) {
        let fm = FileManager.default
        var current = dir.standardizedFileURL
        let stop = stopDir.standardizedFileURL

        while current.path != stop.path && current.path.hasPrefix(stop.path + "/") && !PathHelpers.isSymlink(at: current) {
            let contents = (try? fm.contentsOfDirectory(atPath: current.path)) ?? []
            if contents.isEmpty {
                try? fm.removeItem(at: current)
                current = current.deletingLastPathComponent()
            } else {
                break
            }
        }
    }
}
