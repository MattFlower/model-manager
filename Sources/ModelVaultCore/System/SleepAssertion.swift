import Foundation
import IOKit.pwr_mgt

/// Prevents macOS idle system sleep while active NAS transfers are running (display may still sleep).
public final class SleepAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false
    private let createAssertion: @Sendable (String) -> IOPMAssertionID?
    private let releaseAssertion: @Sendable (IOPMAssertionID) -> Void

    public convenience init() {
        self.init(
            createAssertion: { reason in
                var id: IOPMAssertionID = 0
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    reason as CFString,
                    &id
                )
                return result == kIOReturnSuccess ? id : nil
            },
            releaseAssertion: { id in
                IOPMAssertionRelease(id)
            }
        )
    }

    init(
        createAssertion: @escaping @Sendable (String) -> IOPMAssertionID?,
        releaseAssertion: @escaping @Sendable (IOPMAssertionID) -> Void = { _ in }
    ) {
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
    }

    public func acquire(reason: String = "ModelVault is transferring AI models") {
        lock.lock()
        defer { lock.unlock() }
        guard !isActive else { return }

        if let id = createAssertion(reason) {
            assertionID = id
            isActive = true
        }
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard isActive else { return }
        releaseAssertion(assertionID)
        assertionID = 0
        isActive = false
    }

    deinit {
        release()
    }
}
