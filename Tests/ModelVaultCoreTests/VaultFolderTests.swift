import Foundation
import Testing
@testable import ModelVaultCore

@Suite("Folders that are or will be a vault")
struct VaultFolderTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("VaultFolderTests-\(UUID().uuidString)", isDirectory: true)

    @Test("A file named vault.json doesn't make a folder a vault, but a vault whose file is damaged still is one")
    func existingVault() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = VaultStore(rootURL: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!vault.isExistingVault)
        try Data(#"{"team": "design"}"#.utf8).write(to: vault.metadataURL)
        #expect(!vault.isExistingVault)
        try FileManager.default.createDirectory(at: vault.archivesRootURL, withIntermediateDirectories: true)
        #expect(!vault.isExistingVault) // Folders of other things can have this name too.

        try FileManager.default.removeItem(at: vault.metadataURL)
        try vault.ensureInitialized()
        #expect(vault.isExistingVault)
        try Data("damaged".utf8).write(to: vault.metadataURL)
        #expect(vault.isExistingVault)
    }

    @Test("The mount point is found before the vault's folder exists, but not if its volume is gone")
    func mountPoint() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let expected = try #require(VaultStore(rootURL: folder).mountPoint)
        #expect(VaultStore(rootURL: folder.appendingPathComponent("vault", isDirectory: true)).mountPoint == expected)
        #expect(VaultStore(rootURL: folder.appendingPathComponent("gone/vault", isDirectory: true)).mountPoint == nil)
        #expect(VaultStore(rootPath: "/dev/vault").mountPoint == "/dev")
        #expect(expected != "/dev")
    }

    @Test("Settings that were saved before the app could go on with a setup are still read")
    func olderSettings() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("config.json")
        try AppConfig(vaultPath: "/share/ModelVault", cleanupMode: .moveToTrash, hasCompletedOnboarding: true).save(to: url)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("unfinishedVaultSetup")) // As an older version saves it.
        let config = AppConfig.load(from: url)
        #expect(config.vaultPath == "/share/ModelVault")
        #expect(config.cleanupMode == .moveToTrash)
        #expect(config.hasCompletedOnboarding)
        #expect(config.unfinishedVaultSetup == nil)
    }
}
