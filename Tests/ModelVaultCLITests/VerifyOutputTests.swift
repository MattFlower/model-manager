import Foundation
import Testing
@testable import ModelVaultCLI
@testable import ModelVaultCore

@Suite("Output of verify")
struct VerifyOutputTests {
    @Test("A line break in an archive's name can't add a result line")
    func nameStaysOnOneLine() {
        #expect(resultLine(name: "Solo\n  [OK]   Other")
            == #"  [OK]   Solo\n  [OK]   Other (1 files, \#(ByteFormatting.format(1)))"#)
        #expect(resultLine(name: "Solo\u{2028}  [OK]   Other\u{202E}", mismatches: ["Missing file: a"])
            == #"  [FAIL] Solo\u{2028}  [OK]   Other\u{202E}: Missing file: a"#)
    }

    @Test("A line break in a path can't add a result line")
    func pathsStayOnOneLine() {
        #expect(resultLine(name: "Solo", mismatches: ["Missing file: a\n  [OK]   Other", "Missing file: b\r\nc"])
            == #"  [FAIL] Solo: Missing file: a\n  [OK]   Other; Missing file: b\r\nc"#)
    }

    private func resultLine(name: String, mismatches: [String] = []) -> String {
        ModelVaultCLI.resultLine(for: VerificationReport(
            archiveId: "a", modelName: name, verifiedFileCount: 1, totalBytesVerified: 1, uncachedReadBackUsed: true,
            mismatches: mismatches, isIntact: mismatches.isEmpty
        ))
    }
}
