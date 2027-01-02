import Foundation
import ModelVaultCore
import Testing
@testable import ModelVaultApp

@MainActor
@Suite("Volumes that macOS is slow to answer about", .timeLimit(.minutes(1)))
struct VolumeRefreshTests {
    @Test("Each answer is shown when it comes, and nothing waits for it on the main thread")
    func showsAnswersAsTheyCome() async {
        let disk = HeldAnswers<MountedVolumeInfo?>(), external = HeldAnswers<[MountedVolumeInfo]>()
        let connection = HeldAnswers<Bool>(), vault = HeldAnswers<MountedVolumeInfo?>()
        var volumes = VolumeQueries.nothing
        volumes.localDisk = { disk.ask() }
        volumes.externalVolumes = { external.ask() }
        volumes.isAccessible = { _ in connection.ask() }
        volumes.vaultVolume = { _ in vault.ask() }
        let state = await idleState(volumes)
        state.config.vaultPath = "/vault"
        state.refreshVolumes()
        await connection.waitUntilAsked(1)
        #expect(state.localDisk == nil)
        #expect(!state.isVaultConnected)

        external.answer(0, [volume("External")])
        await wait { state.mountedExternalVolumes.map(\.name) == ["External"] }
        connection.answer(0, true)
        await wait { state.isVaultConnected }
        #expect(state.vaultVolume == nil)
        await vault.waitUntilAsked(1)
        vault.answer(0, volume("Share"))
        await wait { state.vaultVolume?.name == "Share" }
        #expect(state.localDisk == nil)
        disk.answer(0, volume("Mac"))
        await wait { state.localDisk?.name == "Mac" }

        #expect(![disk.wasAskedOnMainThread, external.wasAskedOnMainThread].contains(true))
        #expect(![connection.wasAskedOnMainThread, vault.wasAskedOnMainThread].contains(true))
        disk.answerRest(nil)
        external.answerRest([])
    }

    @Test("Refreshes during a read lead to one more read, whose answer is shown last")
    func readsAgainOnce() async {
        let disk = HeldAnswers<MountedVolumeInfo?>()
        var volumes = VolumeQueries.nothing
        volumes.localDisk = { disk.ask() }
        let state = await idleState(volumes)
        await disk.waitUntilAsked(1)
        for _ in 0..<3 { state.refreshVolumes() }

        disk.answer(0, volume("Old"))
        await wait { state.localDisk?.name == "Old" }
        await disk.waitUntilAsked(2)
        disk.answer(1, volume("New"))
        await wait { state.localDisk?.name == "New" }
        #expect(disk.askedCount == 2)

        state.refreshVolumes() // Still possible after that.
        await disk.waitUntilAsked(3)
        disk.answer(2, volume("Newest"))
        await wait { state.localDisk?.name == "Newest" }
    }

    @Test("An older check of the vault that finishes last doesn't replace the result of a newer one")
    func olderCheckFinishesLast() async {
        let connection = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.isAccessible = { _ in connection.ask() }
        let state = await idleState(volumes)
        state.config.vaultPath = "/vault"

        let older = Task { await state.syncVaultIndex() }
        await connection.waitUntilAsked(1)
        #expect(state.isCheckingArchives)
        state.refreshVolumes()
        await connection.waitUntilAsked(2)
        connection.answer(1, false)
        connection.answer(0, true)
        await older.value
        #expect(!state.isVaultConnected)
        #expect(!state.isCheckingArchives)
    }

    @Test("A vault that doesn't answer holds up neither the one chosen after it nor its own sync")
    func otherVault() async {
        let old = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.isAccessible = { $0.rootURL.path == "/old" ? old.ask() : true }
        let state = await idleState(volumes)

        #expect(state.useVault(at: "/old"))
        #expect(state.isFindingVault)
        let oldSync = Task { await state.syncVaultIndex() }
        await old.waitUntilAsked(1)
        #expect(state.useVault(at: "/new"))
        await state.syncVaultIndex()
        #expect(state.isVaultConnected)
        #expect(!state.isFindingVault)
        #expect(!state.isCheckingArchives) // Although the old vault hasn't answered.

        old.answer(0, false)
        await oldSync.value
        #expect(state.isVaultConnected)
        #expect(!state.isCheckingArchives)
    }

    @Test("A check that was still to start when another vault was chosen isn't shown for that one")
    func otherVaultBeforeCheckStarts() async {
        let old = HeldAnswers<Bool>()
        var volumes = VolumeQueries.nothing
        volumes.isAccessible = { _ in old.ask() }
        let state = await idleState(volumes)

        #expect(state.useVault(at: "/old"))
        state.refreshVolumes()
        #expect(state.useVault(at: "/new"))
        old.answerRest(true)
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(old.askedCount == 0)
        #expect(!state.isVaultConnected)
        #expect(state.isFindingVault)
    }

    @Test("The size of a share that was disconnected isn't shown for the next one at the same path")
    func otherShareAtSamePath() async {
        let connection = HeldAnswers<Bool>(), vault = HeldAnswers<MountedVolumeInfo?>()
        var volumes = VolumeQueries.nothing
        volumes.isAccessible = { _ in connection.ask() }
        volumes.vaultVolume = { _ in vault.ask() }
        let state = await idleState(volumes)
        #expect(state.useVault(at: "/vault"))

        state.refreshVolumes()
        await connection.waitUntilAsked(1)
        connection.answer(0, true)
        await vault.waitUntilAsked(1) // The first share doesn't answer.
        state.refreshVolumes()
        await connection.waitUntilAsked(2)
        connection.answer(1, false)
        await wait { !state.isVaultConnected }
        state.refreshVolumes()
        await connection.waitUntilAsked(3)
        connection.answer(2, true)
        await vault.waitUntilAsked(2)
        vault.answer(1, volume("Second"))
        await wait { state.vaultVolume?.name == "Second" }

        vault.answer(0, volume("First"))
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(state.vaultVolume?.name == "Second")
    }

    private func volume(_ name: String) -> MountedVolumeInfo {
        MountedVolumeInfo(
            name: name, mountPath: "/\(name)", totalBytes: 2, availableBytes: 1,
            isLocal: true, isReadOnly: false, isEjectable: false, fileSystemType: "APFS"
        )
    }
}

extension VolumeQueries {
    /// Finds no volumes, without asking macOS, which can take seconds to answer while other tests mount disks.
    static let nothing = VolumeQueries(
        localDisk: { nil }, externalVolumes: { [] }, isAccessible: { _ in false }, vaultVolume: { _ in nil },
        vaultPath: { $0.path }, mountPoint: { _ in "/" }, setUpVault: { _ in }, removeStagingEntry: { _, _ in },
        problemRevealingInFinder: { _ in nil }
    )
}

/// After the refresh that `AppState` starts by itself. Without a vault, unless `config` has one.
@MainActor
func idleState(
    _ volumes: VolumeQueries, config: AppConfig = AppConfig(), configURL: URL? = nil, database: CatalogDatabase? = nil
) async -> AppState {
    let state = AppState(config: config, configURL: configURL, database: database, volumes: volumes, watchesVolumes: false) { _, _ in
        ScanResult(models: [], roots: [], installStatuses: [:], sharedBlobRefCounts: [:])
    }
    await wait { state.scanResult != nil && !state.isScanning }
    return state
}

/// Until the time limit of the test.
@MainActor
func wait(until condition: () -> Bool) async {
    while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
}

/// Answers that block the thread that asks until they are given, numbered from 0 in the order in which they are asked for.
final class HeldAnswers<Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var asked = 0
    private var askedOnMainThread = false
    private var answers: [Int: Value] = [:]
    private var rest: Value?

    func ask() -> Value {
        condition.withLock {
            let number = asked
            asked += 1
            if Thread.isMainThread { askedOnMainThread = true }
            while true {
                if let answer = answers[number] ?? rest { return answer }
                condition.wait()
            }
        }
    }

    func answer(_ number: Int, _ value: Value) {
        condition.withLock {
            answers.updateValue(value, forKey: number)
            condition.broadcast()
        }
    }

    /// So that no thread stays blocked after the test.
    func answerRest(_ value: Value) {
        condition.withLock {
            rest = .some(value)
            condition.broadcast()
        }
    }

    var askedCount: Int { condition.withLock { asked } }
    var wasAskedOnMainThread: Bool { condition.withLock { askedOnMainThread } }

    @MainActor
    func waitUntilAsked(_ count: Int) async { await wait { askedCount >= count } }
}
