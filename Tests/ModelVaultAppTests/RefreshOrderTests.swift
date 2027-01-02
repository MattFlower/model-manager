import Foundation
import ModelVaultCore
import Testing
@testable import ModelVaultApp

@MainActor
@Suite("Refreshes that overlap", .timeLimit(.minutes(1)))
struct RefreshOrderTests {
    @Test("An older refresh that finishes last doesn't replace the results and warnings of a newer one")
    func olderFinishesLast() async {
        let scans = HeldScans()
        let state = await idleState(scans)

        let older = Task { await state.refreshAll(includeStrayScanIn: ["/first"]) }
        await scans.waitUntilStarted(1)
        let newer = Task { await state.refreshAll(includeStrayScanIn: ["/second"]) }
        await scans.waitUntilStarted(2)

        await scans.finish(2)
        await newer.value
        #expect(state.shownFolders == ["/first", "/second"])
        #expect(state.scanWarningMessage == "/first. \n/second. ")
        #expect(!state.isScanning) // What the older one finds isn't shown, so there is nothing to wait for.

        state.scanWarningMessage = nil // As if the user closed it.
        await scans.finish(1)
        await older.value
        #expect(state.shownFolders == ["/first", "/second"])
        #expect(state.scanWarningMessage == nil)
        #expect(!state.isScanning)
    }

    @Test("An older refresh that finishes first is shown until the newer one finishes")
    func olderFinishesFirst() async {
        let scans = HeldScans()
        let state = await idleState(scans)

        let older = Task { await state.refreshAll(includeStrayScanIn: ["/first"]) }
        await scans.waitUntilStarted(1)
        let newer = Task { await state.refreshAll(includeStrayScanIn: ["/second"]) }
        await scans.waitUntilStarted(2)

        await scans.finish(1)
        await older.value
        #expect(state.shownFolders == ["/first"])
        #expect(state.isScanning)

        await scans.finish(2)
        await newer.value
        #expect(state.shownFolders == ["/first", "/second"])
        #expect(!state.isScanning)
    }

    /// After the refresh that `AppState` starts by itself, which is scan 0.
    private func idleState(_ scans: HeldScans) async -> AppState {
        let state = AppState(config: AppConfig(), configURL: nil, database: nil, volumes: .nothing, watchesVolumes: false) {
            await scans.scan($1)
        }
        await scans.waitUntilStarted(0)
        await scans.finish(0)
        while state.scanResult == nil || state.isScanning { await Task.yield() }
        return state
    }
}

private extension AppState {
    /// The folders of the scan that is shown.
    var shownFolders: [String]? { scanResult?.roots.map(\.path) }
}

/// Scans that finish only when told to, numbered from 0 in the order in which they start. Each finds its stray folders as
/// locations, and has a warning for each of them.
private actor HeldScans {
    private var started = 0
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]

    func scan(_ folders: [String]) async -> ScanResult {
        let number = started
        started += 1
        await withCheckedContinuation {
            held[number] = $0
            waiting.removeValue(forKey: number)?.resume()
        }
        return ScanResult(
            models: [],
            roots: folders.map { DiscoveredRoot(providerId: .stray, path: $0, label: $0, source: "user") },
            installStatuses: [:],
            sharedBlobRefCounts: [:],
            warnings: folders.map { SafetyWarning(severity: .warning, title: MessageText.singleLine($0), detail: "") }
        )
    }

    func waitUntilStarted(_ number: Int) async {
        guard started <= number else { return }
        await withCheckedContinuation { waiting[number] = $0 }
    }

    func finish(_ number: Int) {
        held.removeValue(forKey: number)?.resume()
    }
}
