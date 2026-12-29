import Foundation
import IOKit.pwr_mgt

/// Prevents macOS idle system sleep while active NAS transfers are running (display may still sleep).
public final class SleepAssertion: @unchecked Sendable {
    /// `IOPMAssertionCreateWithName` limits `AssertionName` to 128 characters (`IOPMLib.h`).
    static let maxReasonLength = 128

    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false
    private let createAssertion: @Sendable (String) -> IOPMAssertionID?
    private let releaseAssertion: @Sendable (IOPMAssertionID) -> Void

    static func cappedReason(_ reason: String) -> String {
        guard reason.utf16.count > maxReasonLength else { return reason }
        let limit = maxReasonLength - 1 // Reserve one UTF-16 code unit for "…".
        var result = ""
        var utf16Count = 0
        for character in reason {
            let count = character.utf16.count
            if utf16Count + count > limit { break }
            result.append(character)
            utf16Count += count
        }
        return result + "…"
    }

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

        if let id = createAssertion(Self.cappedReason(reason)) {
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
