import Foundation
import SwiftUI
import AppKit
import ModelVaultCore

public enum SidebarSection: Hashable, Identifiable {
    case allModels
    case localOnly
    case archivedOnly
    case bothLocations
    case orphaned
    case metadataStubs
    case provider(ProviderID)

    public var id: String {
        switch self {
        case .allModels: return "all"
        case .localOnly: return "local"
        case .archivedOnly: return "archived"
        case .bothLocations: return "both"
        case .orphaned: return "orphaned"
        case .metadataStubs: return "metadata-stubs"
        case .provider(let p): return "provider:\(p.rawValue)"
        }
    }

    public var title: String {
        switch self {
        case .allModels: return "All Models"
        case .localOnly: return "On Mac"
        case .archivedOnly: return "Archived on Share"
        case .bothLocations: return "On Mac + Archived"
        case .orphaned: return "Orphaned / Uninstalled"
        case .metadataStubs: return "Metadata Stubs"
        case .provider(let p): return p.displayName
        }
    }
}

public enum ModelSortOrder: String, CaseIterable, Identifiable {
    case sizeDescending = "Size (Largest First)"
    case nameAscending = "Name (A–Z)"
    case recentFirst = "Most Recently Used"
    case oldestFirst = "Least Recently Used"
    case provider = "Provider"

    public var id: String { rawValue }
}

public struct PendingTransferRequest: Identifiable {
    /// What to transfer, and what the check before that says about it.
    public struct Plan {
        public let entries: [CatalogEntry]
        public let report: PreFlightReport
    }

    public let id = UUID()
    public let direction: TransferDirection
    /// What the check was for.
    public let vault: VaultStore
    public let plan: Plan
    /// For archiving without removing the local copies, if that can include more models.
    public var copyOnlyPlan: Plan?

    public func plan(keepingLocalCopies: Bool) -> Plan { keepingLocalCopies ? copyOnlyPlan ?? plan : plan }
}

@MainActor
@Observable
public final class AppState {
    // Configuration & Infrastructure
    public var config: AppConfig
    private let configURL: URL?
    private let scan: Scan
    private let volumes: VolumeQueries
    private var database: CatalogDatabase?
    private var activeTransferTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var mountObservers: [NSObjectProtocol] = []

    // Discovered Data
    public var scanResult: ScanResult?
    /// The number of the last refresh that started.
    @ObservationIgnored private var refreshCount = 0
    /// The refresh that found `scanResult`. What an earlier one finds after that is out of date, and may lack a folder that
    /// was added since.
    @ObservationIgnored private var shownRefresh = 0
    public var archivedManifests: [ArchiveManifest] = []
    /// The archives as they were when the vault was last read. Unlike `archivedManifests`, may have some that its index lacks.
    private var knownArchives = KnownArchives.none { didSet { knownArchivesVersion += 1 } }
    @ObservationIgnored private var knownArchivesVersion = 0
    /// Shared files of `scanResult` that cleanup may keep, mostly for one of `knownArchives`, so they don't count as
    /// reclaimable.
    private var neededByArchives = SharedFilesNeededByArchives.none
    /// True while the vault, or what was saved of it, is being read. Its archives may have changed, so until then no shared
    /// Hugging Face file counts as reclaimable.
    public var isCheckingArchives: Bool { isReadingArchives || syncsWaitingForVault > 0 }
    private var isReadingArchives = false
    /// How many syncs of the configured vault don't know yet if it can be reached.
    private var syncsWaitingForVault = 0
    /// The number of the last sync that started. Reading what was saved of the vault counts as one too.
    @ObservationIgnored private var vaultSyncCount = 0
    /// The sync that found `archivedManifests`. What an earlier one finds after that is out of date, or from another vault.
    @ObservationIgnored private var listedSync = 0
    /// The ID of the vault that `archivedManifests` is from, if it's known.
    @ObservationIgnored private var listedVaultId: String?
    public var auditRecords: [AuditRecord] = []
    public var staleStagingEntries: [StaleStagingEntry] = []
    /// The entries that are being discarded, by their folder.
    private var stagingRemovals: [URL: (vault: VaultStore, task: Task<Void, Never>)] = [:]
    public var scannedStrayFolders: [String] = []

    // Volume Status
    public private(set) var localDisk: MountedVolumeInfo?
    /// Can be nil although the vault is connected, until macOS has answered.
    public private(set) var vaultVolume: MountedVolumeInfo?
    public private(set) var mountedExternalVolumes: [MountedVolumeInfo] = []
    public private(set) var isVaultConnected: Bool = false
    /// True until it's known for the first time if the configured vault can be reached.
    public private(set) var isFindingVault = false
    /// True from when the user chooses a vault until it's set up, or that has failed.
    public private(set) var isSettingUpVault = false
    /// Whether a volume was mounted while `isSettingUpVault`. The setup may have found before that that it's offline.
    @ObservationIgnored private var resumesVaultSetupAgain = false
    /// True while the folder that the user chose hasn't answered yet, so that the vault's path isn't known.
    @ObservationIgnored private var isFindingVaultPath = false
    /// Whether the user has completed onboarding while `isFindingVaultPath`.
    @ObservationIgnored private var completesOnboardingWithVaultPath = false
    /// How often the user chose a vault, also if it's the one that is configured.
    @ObservationIgnored private var vaultChoiceCount = 0
    /// The setups that are still running, by the vault's path in UTF-8.
    @ObservationIgnored private var vaultSetups: [Data: Task<Result<Void, any Error>, Never>] = [:]
    /// How often another vault was configured. What is found out about one that was configured before that doesn't matter any
    /// more.
    @ObservationIgnored private var vaultChangeCount = 0
    /// The number of the last check that started of whether the vault can be reached.
    @ObservationIgnored private var vaultCheckCount = 0
    /// The check that found `isVaultConnected`. What an earlier one finds after that is out of date.
    @ObservationIgnored private var shownVaultCheck = 0
    @ObservationIgnored private let localDiskRead = RepeatedRead<MountedVolumeInfo?>()
    @ObservationIgnored private let externalVolumesRead = RepeatedRead<[MountedVolumeInfo]>()
    /// Replaced when the vault is disconnected, because another share may be mounted there next, or another vault chosen. That
    /// one then doesn't wait for the old one's answer, and isn't shown with it.
    @ObservationIgnored private var vaultVolumeRead = RepeatedRead<MountedVolumeInfo?>()

    // UI Navigation & Filters
    public var selectedSection: SidebarSection = .allModels
    public var selectedEntryIDs: Set<CatalogEntry.ID> = []
    public var searchText: String = ""
    public var onlyLargeModels: Bool = false // > 10 GB
    public var showMetadataStubs: Bool = false
    public var sortOrder: ModelSortOrder = .sizeDescending
    public var showInspector: Bool = true

    // Sheets & Alerts
    public var showOnboarding: Bool = false
    public var showTransferQueue: Bool = false
    public var pendingRequest: PendingTransferRequest?
    public var isPreparingPreFlight: Bool = false
    public var bannerMessage: String?
    /// The last message in `bannerMessage` about the configured vault, which is out of date once a vault is chosen.
    @ObservationIgnored private var vaultBanner: String?
    /// What the last scan couldn't read. Nil if there is nothing, or if the user closed the message.
    public var scanWarningMessage: String?
    public var errorAlertMessage: String?

    // Activity & Transfers
    public var isScanning: Bool = false
    public var activeProgress: TransferProgress?
    public var queuedEntries: [CatalogEntry] = []
    public var transferringEntryIDs: Set<CatalogEntry.ID> = []
    public var lastVerificationReport: VerificationReport?

    /// Lists the models on this Mac, including those in the given custom folders and folders for stray scans.
    typealias Scan = @Sendable (_ customFolders: [String], _ strayFolders: [String]) async -> ScanResult

    public convenience init() {
        let registry = ProviderRegistry()
        self.init(
            config: .load(), configURL: AppConfig.defaultConfigURL, database: try? CatalogDatabase(), volumes: .live,
            watchesVolumes: true
        ) {
            await registry.scanAll(customFolders: $0, includeStrayScanIn: $1)
        }
    }

    /// `configURL` is where to save changes of the settings, or nil to not save them. `watchesVolumes` is whether to refresh when
    /// a disk is mounted or unmounted.
    init(
        config: AppConfig, configURL: URL?, database: CatalogDatabase?, volumes: VolumeQueries, watchesVolumes: Bool,
        scan: @escaping Scan
    ) {
        self.config = config
        self.configURL = configURL
        self.database = database
        self.volumes = volumes
        self.scan = scan
        self.showOnboarding = !config.hasCompletedOnboarding
        self.isFindingVault = configuredVault != nil

        resumeVaultSetup()
        refreshVolumes()
        if watchesVolumes { installVolumeObservers() }

        Task {
            await loadOfflineCache()
            await refreshAll()
        }
    }

    deinit {
        for token in mountObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    // MARK: - Computed Catalog

    public var allEntries: [CatalogEntry] {
        CatalogEntry.entries(models: scanResult?.models ?? [], archives: archivedManifests, transferring: transferringEntryIDs)
    }

    public var metadataStubEntries: [CatalogEntry] {
        allEntries.filter { $0.isMetadataStub && $0.archive == nil }
    }

    public var nonStubEntries: [CatalogEntry] {
        allEntries.filter { !($0.isMetadataStub && $0.archive == nil) }
    }

    public var filteredEntries: [CatalogEntry] {
        var list = allEntries

        switch selectedSection {
        case .allModels:
            if !showMetadataStubs {
                list = list.filter { !($0.isMetadataStub && $0.archive == nil) }
            }
        case .localOnly:
            list = list.filter { $0.local != nil }
            if !showMetadataStubs {
                list = list.filter { !($0.isMetadataStub && $0.archive == nil) }
            }
        case .archivedOnly:
            list = list.filter { $0.state == .archivedOnly }
        case .bothLocations:
            list = list.filter { $0.state == .both }
        case .orphaned:
            list = list.filter { $0.isOrphaned && !($0.isMetadataStub && $0.archive == nil) }
        case .metadataStubs:
            list = list.filter { $0.isMetadataStub && $0.archive == nil }
        case .provider(let providerId):
            list = list.filter { $0.providerId == providerId }
            if !showMetadataStubs {
                list = list.filter { !($0.isMetadataStub && $0.archive == nil) }
            }
        }

        if onlyLargeModels {
            let tenGB: Int64 = 10 * 1024 * 1024 * 1024
            list = list.filter { $0.displaySize >= tenGB }
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter { entry in
                entry.displayName.lowercased().contains(query)
                    || entry.providerId.displayName.lowercased().contains(query)
                    || (entry.metadata.category?.lowercased().contains(query) ?? false)
                    || (entry.metadata.quantization?.lowercased().contains(query) ?? false)
                    || (entry.local?.fullPath.lowercased().contains(query) ?? false)
            }
        }

        list.sort { a, b in
            switch sortOrder {
            case .sizeDescending:
                if a.displaySize != b.displaySize { return a.displaySize > b.displaySize }
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            case .nameAscending:
                return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            case .recentFirst:
                let dA = a.lastActivityDate ?? .distantPast
                let dB = b.lastActivityDate ?? .distantPast
                return dA > dB
            case .oldestFirst:
                let dA = a.lastActivityDate ?? .distantFuture
                let dB = b.lastActivityDate ?? .distantFuture
                return dA < dB
            case .provider:
                if a.providerId != b.providerId {
                    return a.providerId.displayName < b.providerId.displayName
                }
                return a.displaySize > b.displaySize
            }
        }

        return list
    }

    public var selectedEntries: [CatalogEntry] {
        let map = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
        return selectedEntryIDs.compactMap { map[$0] }
    }

    public var primaryInspectedEntry: CatalogEntry? {
        guard let firstId = selectedEntryIDs.first else { return nil }
        return allEntries.first { $0.id == firstId }
    }

    public var activeProviders: [ProviderID] {
        let present = Set(allEntries.map(\.providerId))
        return ProviderID.allCases.filter { present.contains($0) }
    }

    public var totalLocalModelBytes: Int64 {
        scanResult?.totalLocalAllocatedBytes ?? 0
    }

    public var totalArchivedBytes: Int64 {
        archivedManifests.reduce(Int64(0)) { $0 + $1.totalBytes }
    }

    public var orphanedLocalBytes: Int64 {
        batchReclaimableBytes(for: allEntries.filter(\.isOrphaned)).reclaimable
    }

    public func localBytes(for provider: ProviderID) -> Int64 {
        scanResult?.localAllocatedBytes(for: provider) ?? 0
    }

    public func providerInstallStatus(_ provider: ProviderID) -> AppInstallStatus {
        scanResult?.installStatuses[provider] ?? .unknown
    }

    /// `isPreliminary` is true if more may be reclaimable once the vault has been read.
    public func batchReclaimableBytes(
        for entries: [CatalogEntry]
    ) -> (reclaimable: Int64, sharedRetained: Int64, isPreliminary: Bool) {
        let locals = entries.compactMap(\.local)
        let refs = scanResult?.sharedBlobRefCounts ?? [:]
        let keptPaths = (isCheckingArchives ? .unknown : neededByArchives).paths(whenArchiving: locals)
        let result = ProviderRegistry.computeBatchReclaimableBytes(
            selected: locals,
            sharedBlobRefCounts: refs,
            keptBlobPaths: keptPaths
        )
        return (result.reclaimableBytes, result.remainingSharedBytes, isCheckingArchives && !keptPaths.isEmpty)
    }

    // MARK: - Volume Monitoring

    private func installVolumeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let mountToken = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.resumeVaultSetup()
                self?.refreshVolumes()
                await self?.syncVaultIndex()
            }
        }
        let unmountToken = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshVolumes()
            }
        }
        mountObservers = [mountToken, unmountToken]
    }

    /// Returns at once. What macOS answers is shown when it comes, each part by itself.
    public func refreshVolumes() {
        localDiskRead.refresh(volumes.localDisk) { [weak self] in self?.localDisk = $0 }
        externalVolumesRead.refresh(volumes.externalVolumes) { [weak self] in self?.mountedExternalVolumes = $0 }

        guard let vault = configuredVault else {
            showVault(isConnected: false, asOfCheck: vaultCheckCount)
            return
        }
        Task {
            guard await checkConnection(to: vault) else { return }
            let query = volumes.vaultVolume
            vaultVolumeRead.refresh({ query(vault) }) { self.vaultVolume = $0 }
        }
    }

    /// Finds out, and shows, if `vault` can be reached. False if another one was chosen in the meantime.
    private func checkConnection(to vault: VaultStore) async -> Bool {
        let change = vaultChangeCount
        // Compares the paths too, because another vault may have been chosen before this check started.
        func isStillChosen() -> Bool { change == vaultChangeCount && configuredVault?.hasSamePath(as: vault) == true }
        let isAccessible = volumes.isAccessible
        let key = setupKey(of: vault)
        var thisCheck: Int, isConnected: Bool
        repeat { // Again if a setup started meanwhile. Otherwise, a vault that is only partly set up could be read or used.
            while let setup = vaultSetups[key] { _ = await setup.value }
            guard isStillChosen() else { return false }
            vaultCheckCount += 1
            thisCheck = vaultCheckCount
            isConnected = await offMainThread { isAccessible(vault) }
            guard isStillChosen() else { return false }
        } while vaultSetups[key] != nil
        if thisCheck > shownVaultCheck { showVault(isConnected: isConnected, asOfCheck: thisCheck) }
        return isVaultConnected
    }

    /// Checks up to `check` are ignored from now on.
    private func showVault(isConnected: Bool, asOfCheck check: Int) {
        shownVaultCheck = check
        isFindingVault = false
        isVaultConnected = isConnected
        if !isConnected {
            vaultVolumeRead.stop()
            vaultVolumeRead = RepeatedRead()
            vaultVolume = nil
            staleStagingEntries = []
        }
    }

    // MARK: - Scanning & Vault Sync

    public func loadOfflineCache() async {
        guard let db = database else { return }
        try? await db.adoptListWithoutVault(for: configuredVault)
        await loadSavedArchives()
        if let audits = try? await db.fetchAuditLog(limit: 200) {
            auditRecords = audits
        }
    }

    private var configuredVault: VaultStore? {
        guard let vaultPath = config.vaultPath, !vaultPath.isEmpty else { return nil }
        return VaultStore(rootPath: vaultPath)
    }

    /// Lists the archives that the configured vault had when it was last read, for until it's read again. Lists none if the
    /// vault that is there now is another one.
    private func loadSavedArchives() async {
        // Until it's known what these archives need, as in a sync.
        vaultSyncCount += 1
        let thisSync = vaultSyncCount
        isReadingArchives = true
        defer { if thisSync == vaultSyncCount { isReadingArchives = false } }

        guard let db = database, let vault = configuredVault, let (manifests, vaultId) = try? await db.fetchList(of: vault),
              await !isAnotherVault(vault, than: vaultId), thisSync > listedSync else { return }
        listedSync = thisSync
        archivedManifests = manifests
        listedVaultId = vaultId
        let known = KnownArchives(manifests: manifests)
        knownArchives = known
        let needed = await sharedFilesNeeded(of: scanResult?.models ?? [], by: known)
        guard thisSync == vaultSyncCount else { return }
        neededByArchives = needed
    }

    private func isAnotherVault(_ vault: VaultStore, than vaultId: String?) async -> Bool {
        guard let vaultId else { return false }
        return await Task.detached(priority: .userInitiated) { vault.isAnotherVault(than: vaultId) }.value
    }

    /// For when another vault takes the place of the one that is listed. Its archives aren't in the new one, what they need
    /// doesn't matter for that, and neither do its leftover transfers. Syncs up to `sync` are ignored from now on, because
    /// they may have read the old one.
    private func forgetVault(readBySyncsUpTo sync: Int) {
        listedSync = sync
        archivedManifests = []
        listedVaultId = nil
        knownArchives = .none
        neededByArchives = neededByArchives.withoutArchives
        staleStagingEntries = []
    }

    /// Those of `scannedStrayFolders` that go when the app removes the local copy of `model`. A stray folder or restored file
    /// can be a model itself, and scans would warn that it can't be found if it stayed in the list.
    private func strayFolders(removedWith model: LocalModel) async -> [String] {
        let folders = scannedStrayFolders
        return await Task.detached(priority: .userInitiated) {
            StrayModelScanner.locations(folders, removedWith: model, env: ProviderEnvironment())
        }.value
    }

    /// Stops scanning `removed`, apart from what is there now, such as if a link was changed to lead to another folder.
    private func forgetStrayFolders(_ removed: [String]) async {
        let gone = await Task.detached(priority: .userInitiated) {
            let env = ProviderEnvironment()
            // Not with `FileManager`, which can find another folder whose path only encodes an accent in another way.
            return removed.filter { Darwin.access(env.expand($0), F_OK) != 0 }
        }.value
        scannedStrayFolders.removePaths(gone)
    }

    public func refreshAll(includeStrayScanIn: [String] = []) async {
        refreshCount += 1
        let thisRefresh = refreshCount
        isScanning = true
        defer { if thisRefresh == refreshCount { isScanning = false } } // Otherwise, a later refresh does that.

        for dir in includeStrayScanIn { scannedStrayFolders.addPath(dir) }

        refreshVolumes()
        let customFolders = config.customFolders
        let strayFolders = scannedStrayFolders
        let scan = self.scan
        let result = await Task.detached(priority: .userInitiated) {
            await scan(customFolders, strayFolders)
        }.value
        // Set together, so that no total is shown for new models without what the known archives need of them.
        var needed: SharedFilesNeededByArchives
        var version: Int
        repeat { // Again if other archives are known by then, such as because another vault was chosen.
            version = knownArchivesVersion
            needed = await sharedFilesNeeded(of: result.models, by: knownArchives)
        } while version != knownArchivesVersion
        guard thisRefresh > shownRefresh else { return } // The later refresh reads the vault and the audit log too.
        shownRefresh = thisRefresh
        scanResult = result
        scanWarningMessage = result.warnings.isEmpty ? nil : result.warnings.map(\.text).joined(separator: "\n")
        neededByArchives = needed

        await syncVaultIndex()
        await refreshAuditLog()
    }

    public func syncVaultIndex() async {
        guard let store = configuredVault else { return }
        let change = vaultChangeCount
        syncsWaitingForVault += 1
        let isConnected = await checkConnection(to: store)
        guard change == vaultChangeCount else { return } // `useVault` has stopped counting this sync.
        syncsWaitingForVault -= 1
        guard isConnected else { return }
        vaultSyncCount += 1
        let thisSync = vaultSyncCount
        isReadingArchives = true
        defer { if thisSync == vaultSyncCount { isReadingArchives = false } }

        // Another share may have been mounted at the same path.
        if await isAnotherVault(store, than: listedVaultId), thisSync == vaultSyncCount {
            forgetVault(readBySyncsUpTo: thisSync - 1)
        }

        // Walk .staging and read index/*.json off the main actor so SMB latency never freezes UI (F8)
        let stagingResult = await Task.detached(priority: .utility) {
            store.listStaleStagingEntries()
        }.value
        if thisSync == vaultSyncCount { staleStagingEntries = stagingResult } // Otherwise, a later sync sets them.

        let indexResult = await Task.detached(priority: .utility) {
            Result { try store.loadManifestIndexWithVaultId() }
        }.value
        guard thisSync > listedSync else { return }
        do {
            let (index, vaultId) = try indexResult.get()
            listedSync = thisSync
            archivedManifests = index.manifests
            listedVaultId = vaultId
            if !index.corruptFiles.isEmpty {
                showVaultBanner("Warning: \(index.corruptFiles.count) unreadable archive index file(s) in the vault at \(MessageText.singleLine(store.rootURL.path)).")
            }
            if let db = database {
                try? await db.replaceManifests(index.manifests, of: store, vaultId: vaultId)
            }
        } catch VaultStoreError.vaultNotMounted {
            listedSync = thisSync
            archivedManifests = []
        } catch {
            showVaultBanner("Could not read the index of the vault at \(MessageText.singleLine(store.rootURL.path)): \(MessageText.message(of: error))")
        }

        // Reading every archive's own manifest takes longer, so do that only if it can matter.
        let usesSharedStore = scanResult?.models.contains(where: \.usesHuggingFaceSharedStore) ?? false
        let manifests = archivedManifests
        let known = knownArchives
        let archives = await Task.detached(priority: .utility) {
            usesSharedStore ? KnownArchives(in: store) { try indexResult.get().index } : known.updated(withIndex: manifests, of: store)
        }.value
        if case VaultStoreError.vaultNotMounted? = archives.error { return } // Keep what is known from before.
        let needed = await sharedFilesNeeded(of: scanResult?.models ?? [], by: archives)
        guard thisSync == vaultSyncCount else { return } // Otherwise, a later sync sets these.
        knownArchives = archives
        neededByArchives = needed
    }

    private func sharedFilesNeeded(of models: [LocalModel], by archives: KnownArchives) async -> SharedFilesNeededByArchives {
        await Task.detached(priority: .utility) {
            SharedFilesNeededByArchives(of: models, by: archives)
        }.value
    }

    public func refreshAuditLog() async {
        guard let db = database else { return }
        if let audits = try? await db.fetchAuditLog(limit: 200) {
            auditRecords = audits
        }
    }

    // MARK: - Config Mutations

    public func saveConfig() {
        if writeConfig() { refreshVolumes() }
    }

    /// Returns whether that worked. If not, the error is shown.
    private func writeConfig() -> Bool {
        do {
            if let configURL { try config.save(to: configURL) }
            return true
        } catch {
            errorAlertMessage = "Failed to save settings: \(MessageText.message(of: error))"
            return false
        }
    }

    /// If the vault's path isn't known yet, onboarding counts as completed only once it is. Otherwise, quitting before that would
    /// lose the chosen vault, and onboarding wouldn't ask for it again.
    public func completeOnboarding() {
        if isFindingVaultPath { completesOnboardingWithVaultPath = true } else { config.hasCompletedOnboarding = true }
        saveConfig()
    }

    /// Returns at once. Whether the vault is connected, or the error, is shown once it's set up, unless the user has chosen again
    /// by then.
    public func setVaultFolder(url: URL) {
        vaultChoiceCount += 1
        let choice = vaultChoiceCount
        isSettingUpVault = true
        isFindingVaultPath = true
        let vaultPath = volumes.vaultPath, findMountPoint = volumes.mountPoint
        Task {
            let (path, mountPoint) = await offMainThread {
                let path = vaultPath(url)
                return (path, findMountPoint(VaultStore(rootPath: path)))
            }
            guard choice == vaultChoiceCount else { return }
            isFindingVaultPath = false
            if completesOnboardingWithVaultPath { config.hasCompletedOnboarding = true }
            if bannerMessage == vaultBanner { bannerMessage = nil }
            let vault = VaultStore(rootPath: path)
            let isOtherVault = useVault(at: path)
            config.unfinishedVaultSetup = mountPoint ?? ""
            let setup = setUp(vault) // Before `saveConfig`, whose check of the vault then waits for it.
            saveConfig()
            await finish(setup, of: vault, choice: choice, isOtherVault: isOtherVault)
        }
    }

    /// Goes on with the setup of the configured vault if the app quit before it was done. If its volume isn't mounted, that waits
    /// until this is called again. Otherwise, the vault could be created on the Mac itself, in an empty folder that stayed behind
    /// where the volume was mounted.
    func resumeVaultSetup() {
        guard !isSettingUpVault else {
            resumesVaultSetupAgain = true
            return
        }
        guard let mountPoint = config.unfinishedVaultSetup, let vault = configuredVault else { return }
        vaultChoiceCount += 1
        let choice = vaultChoiceCount
        isSettingUpVault = true
        let setup = setUp(vault, ifMountedAt: mountPoint)
        Task { await finish(setup, of: vault, choice: choice, isOtherVault: false, isResumed: true) }
    }

    /// Shows the result of `setup`, and then reads the vault.
    private func finish(
        _ setup: Task<Result<Void, any Error>, Never>, of vault: VaultStore, choice: Int, isOtherVault: Bool, isResumed: Bool = false
    ) async {
        let change = vaultChangeCount
        let result = await setup.value
        let isOffline = if case .failure(VaultStoreError.vaultNotMounted) = result { true } else { false }
        if choice == vaultChoiceCount {
            isSettingUpVault = false
            defer {
                if isOffline, resumesVaultSetupAgain { resumeVaultSetup() }
                resumesVaultSetupAgain = false
            }
            switch result {
            case .success: showVaultBanner("Connected to vault at \(vault.rootURL.path)")
            case .failure where isResumed && isOffline: break // The app shows that the vault is offline, as it does without a setup.
            case .failure(let error): errorAlertMessage = MessageText.message(of: error)
            }
        }
        guard change == vaultChangeCount else { return }
        if !isOffline {
            config.unfinishedVaultSetup = nil
            _ = writeConfig()
        }
        if case .success = result { showVault(isConnected: true, asOfCheck: vaultCheckCount) }
        if isOtherVault { await loadSavedArchives() }
        await syncVaultIndex()
    }

    private func showVaultBanner(_ text: String) {
        vaultBanner = text
        bannerMessage = text
    }

    /// Joins a setup of the same vault that is still running, because two at once could each give it an ID. With `mountPoint`,
    /// throws `vaultNotMounted` if the vault's volume isn't mounted there.
    private func setUp(_ vault: VaultStore, ifMountedAt mountPoint: String? = nil) -> Task<Result<Void, any Error>, Never> {
        let key = setupKey(of: vault)
        if let running = vaultSetups[key] { return running }
        let setUpVault = volumes.setUpVault, findMountPoint = volumes.mountPoint
        let setup = Task {
            let result = await offMainThread {
                Result {
                    // If it's empty, the folder went away with the volume. So if it's there now, the volume is too.
                    if let mountPoint, !mountPoint.isEmpty, findMountPoint(vault) != mountPoint {
                        throw VaultStoreError.vaultNotMounted(vault.rootURL.path)
                    }
                    try setUpVault(vault)
                }
            }
            vaultSetups[key] = nil
            return result
        }
        vaultSetups[key] = setup
        return setup
    }

    /// Not the path itself, for the reason given at `VaultStore.hasSamePath`.
    private func setupKey(of vault: VaultStore) -> Data { Data(vault.rootURL.path.utf8) }

    /// Forgets what was known of the vault that was configured before, if it's another one. Returns whether it is, and then
    /// `loadSavedArchives` has to follow.
    func useVault(at path: String) -> Bool {
        let isOtherVault = configuredVault?.hasSamePath(as: VaultStore(rootPath: path)) != true
        if isOtherVault {
            vaultSyncCount += 1 // So that no sync of the old vault is the last one.
            forgetVault(readBySyncsUpTo: vaultSyncCount)
            isReadingArchives = true // Until `loadSavedArchives` is done.

            vaultChangeCount += 1
            syncsWaitingForVault = 0
            showVault(isConnected: false, asOfCheck: vaultCheckCount)
            isFindingVault = true
        }
        config.vaultPath = path
        return isOtherVault
    }

    public func addCustomFolder(_ path: String) {
        let normalized = PathHelpers.abbreviateHome(path)
        guard config.customFolders.addPath(normalized) else { return }
        saveConfig()
        Task { await refreshAll() }
    }

    public func removeCustomFolder(_ path: String) {
        config.customFolders.removePaths([path])
        saveConfig()
        Task { await refreshAll() }
    }

    // MARK: - Pre-Flight & Transfers

    public func prepareArchive(entries: [CatalogEntry]) {
        let localEntries = entries.filter { $0.local != nil }
        guard !localEntries.isEmpty else { return }
        guard let vaultPath = config.vaultPath, !vaultPath.isEmpty else {
            errorAlertMessage = "Please choose a mounted network share in Settings or Onboarding first."
            return
        }
        guard let db = database else { return }

        isPreparingPreFlight = true
        let locals = localEntries.compactMap(\.local)
        let options = TransferOptions(from: config)
        let store = VaultStore(rootPath: vaultPath)
        let engine = TransferEngine(vault: store, database: db)

        Task {
            func plan(_ options: TransferOptions) async -> PendingTransferRequest.Plan {
                let report = await engine.preflightArchive(models: locals, options: options, checkProcesses: true)
                return .init(entries: report.archiveOrder.map { localEntries[$0] }, report: report)
            }
            var request = PendingTransferRequest(direction: .archive, vault: store, plan: await plan(options))
            if request.plan.report.leavesOutOverlappingModels {
                // They can all be archived if none is removed, and the user can still choose that.
                var copyOnly = options
                copyOnly.keepLocalCopyOnArchive = true
                request.copyOnlyPlan = await plan(copyOnly)
            }
            self.isPreparingPreFlight = false
            self.pendingRequest = request
        }
    }

    public func prepareRestore(entries: [CatalogEntry]) {
        let archivedEntries = entries.filter { $0.archive != nil }
        guard !archivedEntries.isEmpty else { return }
        guard let vaultPath = config.vaultPath, !vaultPath.isEmpty else {
            errorAlertMessage = "No network share configured."
            return
        }
        guard let db = database else { return }

        isPreparingPreFlight = true
        let manifests = archivedEntries.compactMap(\.archive)
        let options = TransferOptions(from: config)
        let store = VaultStore(rootPath: vaultPath)
        let engine = TransferEngine(vault: store, database: db)

        Task {
            let report = await engine.preflightRestore(manifests: manifests, options: options)
            self.isPreparingPreFlight = false
            self.pendingRequest = PendingTransferRequest(
                direction: .restore, vault: store, plan: .init(entries: archivedEntries, report: report)
            )
        }
    }

    public func executePendingTransfer(_ request: PendingTransferRequest, optionsOverride: TransferOptions? = nil) {
        pendingRequest = nil
        guard let store = configuredVault, let db = database else { return }
        guard store.hasSamePath(as: request.vault) else {
            errorAlertMessage = "Nothing was transferred, because another vault was chosen after this was checked. Try again to check it for the vault at \(MessageText.singleLine(store.rootURL.path))."
            return
        }
        let engine = TransferEngine(vault: store, database: db)
        let options = optionsOverride ?? TransferOptions(from: config)

        showTransferQueue = true
        let entries = request.plan(keepingLocalCopies: options.keepLocalCopyOnArchive).entries
        transferringEntryIDs = Set(entries.map(\.id))
        queuedEntries = entries

        activeTransferTask?.cancel()
        activeTransferTask = Task {
            // One may be deleting the temporary files that this would go on with.
            for removal in stagingRemovals.values where removal.vault.hasSamePath(as: store) { await removal.task.value }
            var succeeded = 0
            var failedMessages: [String] = []
            var warnings: [String] = []

            for (index, entry) in entries.enumerated() {
                if Task.isCancelled { break }
                queuedEntries = Array(entries.dropFirst(index + 1))

                do {
                    switch request.direction {
                    case .archive:
                        guard let local = entry.local else { continue }
                        let removedFolders = options.keepLocalCopyOnArchive ? [] : await strayFolders(removedWith: local)
                        let resumeId = TransferEngine.resumeJobId(for: local)
                        _ = try await engine.archive(model: local, options: options, jobId: resumeId, onProgress: { progress in
                            Task { @MainActor in
                                self.activeProgress = progress
                            }
                        }, onWarning: { @MainActor warning in
                            warnings.append(warning)
                        })
                        await forgetStrayFolders(removedFolders)
                        succeeded += 1
                    case .restore:
                        guard let manifest = entry.archive else { continue }
                        let restoredPath = try await engine.restore(manifest: manifest, options: options, onProgress: { progress in
                            Task { @MainActor in
                                self.activeProgress = progress
                            }
                        }, onWarning: { @MainActor warning in
                            warnings.append(warning)
                        })
                        if manifest.providerId == .stray {
                            // Track the restored stray target path itself — never its parent directory like `~` (F2)
                            scannedStrayFolders.addPath(restoredPath)
                        }
                        succeeded += 1
                    default:
                        break
                    }
                } catch {
                    failedMessages.append(MessageText.failure(of: entry.displayName, error: error))
                }
                transferringEntryIDs.remove(entry.id)
            }

            activeProgress = nil
            queuedEntries = []
            transferringEntryIDs.removeAll()
            await refreshAll()

            let alertMessages = failedMessages + warnings
            if !alertMessages.isEmpty {
                errorAlertMessage = alertMessages.joined(separator: "\n\n")
            }
            if failedMessages.isEmpty, succeeded > 0 {
                let verb = request.direction == .archive ? "Archived" : "Restored"
                bannerMessage = "\(verb) \(succeeded) model(s) safely."
            }
        }
    }

    public func cancelActiveTransfer() {
        activeTransferTask?.cancel()
        activeTransferTask = nil
        bannerMessage = "Cancelling transfer… local files will remain untouched."
    }

    public func verifyArchive(entry: CatalogEntry) {
        guard let manifest = entry.archive, let vaultPath = config.vaultPath, let db = database else { return }
        let store = VaultStore(rootPath: vaultPath)
        let engine = TransferEngine(vault: store, database: db)

        activeTransferTask?.cancel()
        activeTransferTask = Task {
            do {
                let report = try await engine.verifyArchive(manifest: manifest) { progress in
                    Task { @MainActor in
                        self.activeProgress = progress
                    }
                }
                activeProgress = nil
                lastVerificationReport = report
                await refreshAuditLog()
                if report.isHealthy {
                    bannerMessage = "Verified \(MessageText.singleLine(report.modelName)): \(report.verifiedFileCount) files healthy (\(ByteFormatting.format(report.totalBytesVerified)))."
                } else {
                    errorAlertMessage = "Archive verification FAILED for \(MessageText.singleLine(report.modelName)):\n"
                        + report.mismatches.map(MessageText.singleLine).joined(separator: "\n")
                }
            } catch {
                activeProgress = nil
                errorAlertMessage = MessageText.message(of: error)
            }
        }
    }

    public func freeLocalCopy(entry: CatalogEntry) {
        guard let local = entry.local, let manifest = entry.archive, let vaultPath = config.vaultPath, let db = database else { return }
        let store = VaultStore(rootPath: vaultPath)
        let engine = TransferEngine(vault: store, database: db)
        let mode = config.cleanupMode

        Task {
            do {
                let removedFolders = await strayFolders(removedWith: local)
                let reclaimed = try await engine.freeLocalSpaceIfArchived(model: local, manifest: manifest, cleanupMode: mode)
                await forgetStrayFolders(removedFolders)
                await refreshAll()
                bannerMessage = "Verified archive and freed \(ByteFormatting.format(reclaimed)) on Mac."
            } catch {
                await refreshAuditLog()
                errorAlertMessage = MessageText.message(of: error)
            }
        }
    }

    public func deleteArchive(entry: CatalogEntry) {
        guard let manifest = entry.archive, let vaultPath = config.vaultPath, let db = database else { return }
        let store = VaultStore(rootPath: vaultPath)
        let engine = TransferEngine(vault: store, database: db)

        Task {
            var warnings: [String] = []
            do {
                try await engine.deleteArchive(manifest: manifest, onWarning: { @MainActor warning in
                    warnings.append(warning)
                })
                await refreshAll()
                bannerMessage = "Removed archive for \(MessageText.singleLine(entry.displayName)) from network share."
                if !warnings.isEmpty {
                    errorAlertMessage = warnings.joined(separator: "\n\n")
                }
            } catch {
                errorAlertMessage = ([MessageText.message(of: error)] + warnings).joined(separator: "\n\n")
                // Some of the archive may be gone, and what is left of it is then listed under Transfers.
                await syncVaultIndex()
                await refreshAuditLog()
            }
        }
    }

    public func cleanStaleStaging(_ entry: StaleStagingEntry) {
        guard let store = configuredVault, stagingRemovals[entry.url] == nil else { return }
        let removeStagingEntry = volumes.removeStagingEntry
        stagingRemovals[entry.url] = (store, Task {
            defer {
                stagingRemovals[entry.url] = nil
                // Even on failure, the folder may have been marked as deleted or partly removed. Not part of this task, because a
                // transfer that waits for it doesn't need that.
                Task { await syncVaultIndex() }
            }
            do {
                // First, because a transfer of the same model to another vault has the same job ID, and may save its own until the
                // files are gone. If they can't be deleted, they are just copied again when they are needed.
                try await database?.clearCheckpoints(jobId: entry.jobId)
                try await offMainThread { Result { try removeStagingEntry(store, entry) } }.get()
                bannerMessage = "Cleaned temporary staging folder \(MessageText.singleLine(entry.jobId, maxScalars: 8))."
            } catch {
                errorAlertMessage = MessageText.message(of: error)
            }
        })
    }

    public func isDiscarding(_ entry: StaleStagingEntry) -> Bool { stagingRemovals[entry.url] != nil }

    /// Moves local metadata-only Hugging Face cache stubs (zero model weights) to macOS Trash.
    public func trashMetadataStubs(_ entries: [CatalogEntry]) {
        let validStubs = entries.filter { $0.isMetadataStub && $0.archive == nil && $0.local != nil }
        guard !validStubs.isEmpty else { return }

        Task {
            var trashedCount = 0
            var failures: [String] = []
            for entry in validStubs {
                guard let local = entry.local else { continue }
                let url = URL(fileURLWithPath: local.fullPath)
                do {
                    try TransferEngine.checkCanBeTrashed(local)
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                        trashedCount += 1
                    }
                    if let db = database {
                        try? await db.appendAudit(AuditRecord(
                            action: "trash_stub",
                            modelName: entry.displayName,
                            providerId: entry.providerId.rawValue,
                            bytesTransferred: 0,
                            bytesReclaimed: 0,
                            status: "completed",
                            detail: "Moved metadata-only cache stub to macOS Trash"
                        ))
                    }
                } catch {
                    failures.append(MessageText.failure(of: entry.displayName, error: error))
                }
            }

            selectedEntryIDs.subtract(validStubs.map(\.id))
            await refreshAll()
            if !failures.isEmpty {
                errorAlertMessage = failures.joined(separator: "\n")
            } else if trashedCount > 0 {
                bannerMessage = "Moved \(trashedCount) metadata stub(s) to macOS Trash."
            }
        }
    }

    public func revealInFinder(path: String) {
        let problemRevealingInFinder = volumes.problemRevealingInFinder
        Task {
            // The URL too, because making it asks the volume whether this is a folder.
            let (problem, url) = await offMainThread { (problemRevealingInFinder(path), URL(fileURLWithPath: path)) }
            if let problem {
                errorAlertMessage = problem
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    public func pickFolder(title: String, startingAt: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = startingAt
        return panel.runModal() == .OK ? panel.url : nil
    }
}
