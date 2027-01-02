import Foundation
import ModelVaultCore
import Testing
@testable import ModelVaultApp

@MainActor
@Suite("Setting up a vault on a share that is slow to answer", .timeLimit(.minutes(1)))
struct VaultSetupTests {
    @Test("Nothing waits for the setup on the main thread, and the vault is used only once it's done")
    func usedOnceSetUp() async {
        let path = HeldAnswers<String>(), setup = HeldAnswers<Result<Void, TestError>>()
        let connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.vaultPath = { _ in path.ask() }
        volumes.setUpVault = { _ in try setup.ask().get() }
        volumes.isAccessible = { _ in connection.ask() }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/share"))
        #expect(state.isSettingUpVault)
        await path.waitUntilAsked(1)
        #expect(state.config.vaultPath == nil)
        path.answer(0, "/share/ModelVault")
        await setup.waitUntilAsked(1)
        #expect(state.config.vaultPath == "/share/ModelVault")

        state.refreshVolumes()
        let sync = Task { await state.syncVaultIndex() }
        await settle()
        #expect(connection.askedCount == 0) // Its parent folder is there, so it would count as connected already.
        #expect(!state.isVaultConnected)
        #expect(state.isFindingVault)
        #expect(state.isSettingUpVault)
        #expect(state.isCheckingArchives)
        #expect(state.bannerMessage == nil)

        setup.answer(0, .success(()))
        await wait { !state.isSettingUpVault }
        #expect(state.isVaultConnected)
        #expect(state.bannerMessage == "Connected to vault at /share/ModelVault")
        #expect(state.errorAlertMessage == nil)
        connection.answerRest(true)
        await sync.value
        await wait { !state.isCheckingArchives }
        #expect(state.isVaultConnected)
        #expect(![path.wasAskedOnMainThread, setup.wasAskedOnMainThread, connection.wasAskedOnMainThread].contains(true))
    }

    @Test("An error in the setup is shown, and the connection is still checked after it")
    func failure() async {
        let setup = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { _ in try setup.ask().get() }
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/vault"))
        await setup.waitUntilAsked(1)
        #expect(state.errorAlertMessage == nil)
        setup.answer(0, .failure(TestError()))
        await wait { !state.isSettingUpVault }
        #expect(state.errorAlertMessage == "It can't be written to.")
        #expect(state.bannerMessage == nil)
        await wait { state.isVaultConnected && !state.isCheckingArchives }
    }

    @Test("A vault that finishes its setup after another was chosen isn't shown for that one")
    func otherVaultDuringSetup() async {
        let old = HeldAnswers<Result<Void, TestError>>(), new = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { try ($0.rootURL.path == "/old" ? old : new).ask().get() }
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/old"))
        await old.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/new"))
        await new.waitUntilAsked(1)
        old.answer(0, .success(()))
        await settle()
        #expect(state.config.vaultPath == "/new")
        #expect(!state.isVaultConnected)
        #expect(state.isFindingVault)
        #expect(state.isSettingUpVault)
        #expect(state.bannerMessage == nil)

        new.answer(0, .success(()))
        await wait { state.isVaultConnected && !state.isCheckingArchives }
        #expect(state.bannerMessage == "Connected to vault at /new")
    }

    @Test("A folder that answers only after another was chosen isn't used")
    func otherVaultBeforePathIsKnown() async {
        let old = HeldAnswers<String>()
        var volumes = VolumeQueries.nothing
        volumes.vaultPath = { $0.path == "/old" ? old.ask() : $0.path }
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/old"))
        await old.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/new"))
        await wait { !state.isSettingUpVault }
        old.answer(0, "/old")
        await settle()
        #expect(state.config.vaultPath == "/new")
        #expect(state.bannerMessage == "Connected to vault at /new")
    }

    @Test("A setup that finishes while the next choice is looked at is used, but only that choice's message is shown")
    func nextChoiceStillLookedAt() async {
        let setup = HeldAnswers<Result<Void, TestError>>(), next = HeldAnswers<String>()
        var volumes = VolumeQueries.nothing
        volumes.vaultPath = { $0.path == "/next" ? next.ask() : $0.path }
        volumes.setUpVault = { if $0.rootURL.path == "/first" { try setup.ask().get() } }
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/first"))
        await setup.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/next"))
        await next.waitUntilAsked(1)
        setup.answer(0, .success(()))
        await wait { state.isVaultConnected && !state.isCheckingArchives }
        #expect(state.config.vaultPath == "/first")
        #expect(state.bannerMessage == nil)
        #expect(state.isSettingUpVault)

        next.answer(0, "/next")
        await wait { !state.isSettingUpVault }
        #expect(state.config.vaultPath == "/next")
        #expect(state.bannerMessage == "Connected to vault at /next")
    }

    @Test("A vault that is chosen again while it's being set up isn't set up twice at once")
    func sameVaultAgain() async {
        let setup = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { if $0.rootURL.path == "/vault" { try setup.ask().get() } }
        volumes.isAccessible = { _ in true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/vault"))
        await setup.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/other"))
        await wait { state.isVaultConnected && !state.isCheckingArchives } // Although the first hasn't answered.
        #expect(state.bannerMessage == "Connected to vault at /other")
        state.setVaultFolder(url: folder("/vault"))
        await wait { state.config.vaultPath == "/vault" }
        await settle()
        #expect(setup.askedCount == 1)
        #expect(!state.isVaultConnected)
        setup.answer(0, .success(()))
        await wait { state.isVaultConnected && !state.isCheckingArchives }
        #expect(state.bannerMessage == "Connected to vault at /vault")

        state.setVaultFolder(url: folder("/vault")) // Still possible after that.
        await setup.waitUntilAsked(2)
        #expect(state.isVaultConnected)
        setup.answer(1, .success(()))
        await wait { !state.isSettingUpVault }
    }

    @Test("A check that is running when its vault is chosen again doesn't show it as connected during the setup")
    func checkRunsBeforeSetup() async {
        let setup = HeldAnswers<Result<Void, TestError>>(), connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { _ in try setup.ask().get() }
        volumes.isAccessible = { _ in connection.ask() }
        let state = await idleState(volumes)
        #expect(state.useVault(at: "/vault"))

        let sync = Task { await state.syncVaultIndex() }
        await connection.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/vault"))
        await setup.waitUntilAsked(1)
        connection.answer(0, true)
        await settle()
        #expect(!state.isVaultConnected)
        #expect(state.isCheckingArchives)
        #expect(connection.askedCount == 1)

        setup.answer(0, .success(()))
        connection.answerRest(true)
        await sync.value
        #expect(state.isVaultConnected)
    }

    @Test("A sync doesn't wait for the setup of a vault that isn't chosen any more")
    func checkOfAbandonedVaultRunsBeforeSetup() async {
        let setup = HeldAnswers<Result<Void, TestError>>(), connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { if $0.rootURL.path == "/old" { try setup.ask().get() } }
        volumes.isAccessible = { $0.rootURL.path == "/old" ? connection.ask() : true }
        let state = await idleState(volumes)
        #expect(state.useVault(at: "/old"))

        let sync = Task { await state.syncVaultIndex() }
        await connection.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/old"))
        await setup.waitUntilAsked(1)
        state.setVaultFolder(url: folder("/new"))
        await wait { state.isVaultConnected && !state.isCheckingArchives }
        connection.answer(0, true)
        await sync.value // Although the old vault is still being set up.
        #expect(state.isVaultConnected)
        setup.answer(0, .success(()))
    }

    @Test("A share isn't asked about any more if another vault was chosen while it was set up")
    func checksOfAbandonedVault() async {
        let setup = HeldAnswers<Result<Void, TestError>>(), connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { if $0.rootURL.path == "/old" { try setup.ask().get() } }
        volumes.isAccessible = { $0.rootURL.path == "/old" ? connection.ask() : true }
        let state = await idleState(volumes)

        state.setVaultFolder(url: folder("/old"))
        await setup.waitUntilAsked(1)
        for _ in 0..<3 { state.refreshVolumes() }
        await settle() // So that they wait for the setup.
        state.setVaultFolder(url: folder("/new"))
        await wait { state.isVaultConnected }
        setup.answer(0, .success(()))
        connection.answerRest(false)
        await settle()
        #expect(connection.askedCount == 0)
        #expect(state.isVaultConnected)
    }

    @Test("That onboarding is complete is saved only with the chosen vault, which would be lost otherwise")
    func onboardingCompletedBeforePathIsKnown() async {
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("VaultSetupTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let path = HeldAnswers<String>()
        var volumes = VolumeQueries.nothing
        volumes.vaultPath = { _ in path.ask() }
        let state = await idleState(volumes, configURL: configURL)

        state.setVaultFolder(url: folder("/share"))
        await path.waitUntilAsked(1)
        state.config.cleanupMode = .moveToTrash
        state.completeOnboarding()
        state.completeOnboarding()
        state.saveConfig() // As for a change in Settings.
        #expect(!AppConfig.load(from: configURL).hasCompletedOnboarding)
        #expect(AppConfig.load(from: configURL).cleanupMode == .moveToTrash)
        path.answer(0, "/share/ModelVault")
        await wait { !state.isSettingUpVault }
        let saved = AppConfig.load(from: configURL)
        #expect(saved.hasCompletedOnboarding)
        #expect(saved.vaultPath == "/share/ModelVault")
    }

    @Test("Onboarding can be completed without a vault")
    func onboardingWithoutVault() async {
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("VaultSetupTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let state = await idleState(.nothing, configURL: configURL)
        state.completeOnboarding()
        #expect(AppConfig.load(from: configURL).hasCompletedOnboarding)
    }

    @Test("The archives saved of a vault are listed only once it's set up, and not if it turns out to be another one", arguments: [false, true])
    func savedArchivesAfterSetup(isOtherVault: Bool) async throws {
        let share = FileManager.default.temporaryDirectory.appendingPathComponent("VaultSetupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: share) }
        let vault = VaultStore(rootURL: share.appendingPathComponent("ModelVault", isDirectory: true))
        // Before the setup, a vault that is gone can't be told from one that is offline.
        let savedId = isOtherVault ? "gone" : try vault.ensureInitialized().vaultId
        let database = try CatalogDatabase(path: share.appendingPathComponent("catalog.sqlite").path)
        try await database.replaceManifests([ArchiveManifest(
            archiveId: "saved", providerId: .omlx, displayName: "Saved", metadata: ModelMetadata(), originalRoot: "~/models",
            originalRelativePath: "saved", archiveFolderRelativePath: "archives/omlx/saved", archivedAt: Date(), totalBytes: 1, files: []
        )], of: vault, vaultId: savedId)

        let setup = HeldAnswers<Result<Void, TestError>>(), connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.vaultPath = VolumeQueries.live.vaultPath
        volumes.setUpVault = {
            try setup.ask().get()
            try VolumeQueries.live.setUpVault($0)
        }
        volumes.isAccessible = { _ in connection.ask() }
        let state = await idleState(volumes, database: database)

        state.setVaultFolder(url: share)
        await setup.waitUntilAsked(1)
        await settle()
        #expect(state.archivedManifests.isEmpty)
        setup.answer(0, .success(()))
        await connection.waitUntilAsked(2) // By the refresh after saving the settings, and by the sync.
        #expect(state.archivedManifests.map(\.archiveId) == (isOtherVault ? [] : ["saved"]))
        connection.answerRest(true)
        await wait { !state.isCheckingArchives }
        #expect(state.archivedManifests.isEmpty) // As in the vault itself.
        #expect(try await database.fetchManifests(of: vault).isEmpty)
    }

    @Test("The vault goes in a folder of its own, unless the chosen folder is a vault")
    func vaultPath() throws {
        let share = FileManager.default.temporaryDirectory.appendingPathComponent("VaultSetupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: share) }
        let vaultPath = VolumeQueries.live.vaultPath
        #expect(vaultPath(share) == share.path + "/ModelVault")
        #expect(vaultPath(share.appendingPathComponent("ModelVault")) == share.path + "/ModelVault")
        let unrelated = share.appendingPathComponent("vault.json"), content = Data(#"{"team": "design"}"#.utf8)
        try content.write(to: unrelated)
        #expect(vaultPath(share) == share.path + "/ModelVault") // Otherwise, the setup would replace that file.
        try VolumeQueries.live.setUpVault(VaultStore(rootPath: vaultPath(share)))
        #expect(try Data(contentsOf: unrelated) == content)

        try FileManager.default.removeItem(at: unrelated)
        try VolumeQueries.live.setUpVault(VaultStore(rootURL: share))
        #expect(vaultPath(share) == share.path)
    }

    @Test("A setup that quitting the app interrupted goes on at the next start, before the vault is used")
    func resumesAfterQuitting() async {
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("VaultSetupTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let interrupted = HeldAnswers<Result<Void, TestError>>(), resumed = HeldAnswers<Result<Void, TestError>>()
        let connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.mountPoint = { _ in "/share" }
        volumes.setUpVault = { _ in try interrupted.ask().get() }
        let first = await idleState(volumes, configURL: configURL)
        first.setVaultFolder(url: folder("/share/ModelVault"))
        await interrupted.waitUntilAsked(1)
        let saved = AppConfig.load(from: configURL)
        #expect(saved.unfinishedVaultSetup == "/share")

        volumes.setUpVault = { _ in try resumed.ask().get() }
        volumes.isAccessible = { _ in connection.ask() }
        let state = AppState(config: saved, configURL: configURL, database: nil, volumes: volumes, watchesVolumes: false) { _, _ in
            ScanResult(models: [], roots: [], installStatuses: [:], sharedBlobRefCounts: [:])
        }
        await resumed.waitUntilAsked(1)
        await settle()
        #expect(connection.askedCount == 0)
        #expect(!state.isVaultConnected)
        #expect(AppConfig.load(from: configURL).unfinishedVaultSetup == "/share")
        resumed.answer(0, .success(()))
        connection.answerRest(true)
        await wait { state.isVaultConnected && !state.isSettingUpVault && !state.isScanning }
        #expect(AppConfig.load(from: configURL).unfinishedVaultSetup == nil)
        #expect(AppConfig.load(from: configURL).vaultPath == "/share/ModelVault")

        state.resumeVaultSetup()
        #expect(!state.isSettingUpVault) // There is nothing left to do.
        interrupted.answer(0, .failure(TestError()))
    }

    @Test("An interrupted setup waits without a message until the vault's volume is mounted again")
    func resumesOnceMounted() async {
        let mountPoint = HeldAnswers<String?>(), setup = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.mountPoint = { _ in mountPoint.ask() }
        volumes.setUpVault = { _ in try setup.ask().get() }
        volumes.isAccessible = { _ in true } // An empty folder stayed behind where the share was mounted.
        mountPoint.answer(0, "/")
        let state = await idleState(volumes, config: AppConfig(vaultPath: "/share/ModelVault", unfinishedVaultSetup: "/share"))
        await wait { !state.isSettingUpVault }
        #expect(setup.askedCount == 0)
        #expect(state.errorAlertMessage == nil)
        #expect(state.bannerMessage == nil)
        #expect(state.config.unfinishedVaultSetup == "/share")

        mountPoint.answer(1, "/share")
        setup.answer(0, .success(()))
        state.resumeVaultSetup() // As when a volume is mounted.
        await wait { !state.isSettingUpVault }
        #expect(state.bannerMessage == "Connected to vault at /share/ModelVault")
        #expect(state.config.unfinishedVaultSetup == nil)
    }

    @Test("A volume that is mounted while the app finds it offline isn't missed")
    func mountedDuringOfflineCheck() async {
        let mountPoint = HeldAnswers<String?>()
        var volumes = VolumeQueries.nothing
        volumes.mountPoint = { _ in mountPoint.ask() }
        let config = AppConfig(vaultPath: "/share/ModelVault", unfinishedVaultSetup: "/share")
        let state = AppState(config: config, configURL: nil, database: nil, volumes: volumes, watchesVolumes: false) { _, _ in
            ScanResult(models: [], roots: [], installStatuses: [:], sharedBlobRefCounts: [:])
        }
        await mountPoint.waitUntilAsked(1)
        state.resumeVaultSetup() // As when a volume is mounted.
        mountPoint.answer(0, "/")
        await mountPoint.waitUntilAsked(2)
        mountPoint.answer(1, "/share")
        await wait { !state.isSettingUpVault }
        #expect(state.config.unfinishedVaultSetup == nil)
        #expect(state.bannerMessage == "Connected to vault at /share/ModelVault")
        await settle()
        #expect(mountPoint.askedCount == 2)
    }

    @Test("A setup goes on later too if the share was disconnected before it was known where it's mounted")
    func disconnectedBeforeMountPointIsKnown() async {
        let setup = HeldAnswers<Result<Void, VaultStoreError>>()
        var volumes = VolumeQueries.nothing
        volumes.mountPoint = { _ in nil }
        volumes.setUpVault = { _ in try setup.ask().get() }
        let state = await idleState(volumes)
        state.setVaultFolder(url: folder("/share/ModelVault"))
        setup.answer(0, .failure(.vaultNotMounted("/share/ModelVault")))
        await wait { !state.isSettingUpVault }
        #expect(state.errorAlertMessage != nil)
        #expect(state.config.unfinishedVaultSetup == "")

        setup.answer(1, .success(()))
        state.resumeVaultSetup() // As when a volume is mounted.
        await wait { !state.isSettingUpVault }
        #expect(state.config.unfinishedVaultSetup == nil)
        #expect(state.bannerMessage == "Connected to vault at /share/ModelVault")
    }

    @Test("A setup that failed isn't tried again at each start, unless the share was disconnected")
    func failedSetupIsFinished() async {
        var volumes = VolumeQueries.nothing
        volumes.mountPoint = { _ in "/share" }
        volumes.setUpVault = {
            if $0.rootURL.path == "/share/gone" { throw VaultStoreError.vaultNotMounted("/share/gone") }
            throw TestError()
        }
        let state = await idleState(volumes)
        state.setVaultFolder(url: folder("/share/read-only"))
        await wait { !state.isSettingUpVault }
        #expect(state.errorAlertMessage == "It can't be written to.")
        #expect(state.config.unfinishedVaultSetup == nil)

        state.setVaultFolder(url: folder("/share/gone"))
        await wait { !state.isSettingUpVault }
        #expect(state.errorAlertMessage == VaultStoreError.vaultNotMounted("/share/gone").errorDescription)
        #expect(state.config.unfinishedVaultSetup == "/share")
    }

    @Test("What was shown about a vault goes away once another is set up, but other messages stay")
    func messageAboutVaultBefore() async {
        let setup = HeldAnswers<Result<Void, TestError>>()
        var volumes = VolumeQueries.nothing
        volumes.setUpVault = { if $0.rootURL.path == "/second" { try setup.ask().get() } }
        let state = await idleState(volumes)
        state.setVaultFolder(url: folder("/first"))
        await wait { !state.isSettingUpVault }
        #expect(state.bannerMessage == "Connected to vault at /first")

        state.setVaultFolder(url: folder("/second"))
        await setup.waitUntilAsked(1)
        #expect(state.bannerMessage == nil)
        setup.answer(0, .failure(TestError()))
        await wait { !state.isSettingUpVault }
        #expect(state.bannerMessage == nil)

        state.bannerMessage = "Archived 1 model(s) safely."
        state.setVaultFolder(url: folder("/second"))
        await setup.waitUntilAsked(2)
        #expect(state.bannerMessage == "Archived 1 model(s) safely.")
        setup.answer(1, .success(()))
        await wait { !state.isSettingUpVault }
    }

    private func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    /// Long enough for what shouldn't happen to happen.
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

private struct TestError: LocalizedError {
    var errorDescription: String? { "It can't be written to." }
}
