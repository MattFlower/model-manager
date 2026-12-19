import Foundation
import IOKit.pwr_mgt

/// Prevents macOS idle system sleep while active NAS transfers are running (display may still sleep).
public final class SleepAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false

    public init() {}

    public func acquire(reason: String = "ModelVault is transferring AI models") {
        lock.lock()
        defer { lock.unlock() }
        guard !isActive else { return }

        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            assertionID = id
            isActive = true
        }
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard isActive else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isActive = false
    }

    deinit {
        release()
    }
}
