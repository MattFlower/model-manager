import Foundation

public enum VerificationMode: String, Codable, CaseIterable, Sendable {
    /// Writes with F_NOCACHE and independently re-reads staged files from the NAS with F_NOCACHE to verify SHA-256 against source.
    case fullReadBackSHA256

    public var displayName: String {
        switch self {
        case .fullReadBackSHA256: return "Full Read-Back SHA-256 (Always Enforced)"
        }
    }

    public init(from decoder: Decoder) throws {
        // Always enforce fullReadBackSHA256 even if an older config file saved another mode.
        _ = try? decoder.singleValueContainer().decode(String.self)
        self = .fullReadBackSHA256
    }
}

public enum LocalCleanupMode: String, Codable, CaseIterable, Sendable {
    /// Immediately removes local files after verified NAS commit to free SSD space right away.
    case deleteImmediatelyAfterVerify
    /// Moves local files to macOS Trash (space is not reclaimed until Trash is emptied).
    case moveToTrash

    public var displayName: String {
        switch self {
        case .deleteImmediatelyAfterVerify: return "Delete Immediately After Verification"
        case .moveToTrash: return "Move to macOS Trash"
        }
    }
}

public enum RestoreBehavior: String, Codable, CaseIterable, Sendable {
    /// Restores locally and keeps the archive copy on the NAS.
    case copyKeepArchive
    /// Restores locally and deletes the archive from the NAS.
    case moveRemoveArchive

    public var displayName: String {
        switch self {
        case .copyKeepArchive: return "Copy Back & Keep Archive (Recommended)"
        case .moveRemoveArchive: return "Move Back & Remove Archive from Share"
        }
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    /// Full path to the vault folder on the mounted network share (e.g. "/Volumes/NAS/ModelVault").
    public var vaultPath: String?
    public var verificationMode: VerificationMode
    public var cleanupMode: LocalCleanupMode
    public var restoreBehavior: RestoreBehavior
    public var customFolders: [String]
    /// Optional transfer speed cap in megabytes per second (nil = unlimited).
    public var bandwidthLimitMBps: Int?
    /// Minimum free space buffer on NAS in bytes (default 5 GB).
    public var nasSafetyBufferBytes: Int64
    /// Minimum free space buffer on local APFS disk during restore (default 10 GB).
    public var localRestoreSafetyBufferBytes: Int64
    public var hasCompletedOnboarding: Bool
    /// Where the vault's volume is mounted, while the vault is being set up. So the app can go on with that if it quits before
    /// it's done. Empty if that isn't known, because the volume was just disconnected. Optional, because settings that were saved
    /// before this existed lack it and have to stay readable.
    public var unfinishedVaultSetup: String?

    public init(
        vaultPath: String? = nil,
        verificationMode: VerificationMode = .fullReadBackSHA256,
        cleanupMode: LocalCleanupMode = .deleteImmediatelyAfterVerify,
        restoreBehavior: RestoreBehavior = .copyKeepArchive,
        customFolders: [String] = [],
        bandwidthLimitMBps: Int? = nil,
        nasSafetyBufferBytes: Int64 = 5 * 1024 * 1024 * 1024,
        localRestoreSafetyBufferBytes: Int64 = 10 * 1024 * 1024 * 1024,
        hasCompletedOnboarding: Bool = false,
        unfinishedVaultSetup: String? = nil
    ) {
        self.vaultPath = vaultPath
        self.verificationMode = verificationMode
        self.cleanupMode = cleanupMode
        self.restoreBehavior = restoreBehavior
        self.customFolders = customFolders
        self.bandwidthLimitMBps = bandwidthLimitMBps
        self.nasSafetyBufferBytes = nasSafetyBufferBytes
        self.localRestoreSafetyBufferBytes = localRestoreSafetyBufferBytes
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.unfinishedVaultSetup = unfinishedVaultSetup
    }

    public static var defaultSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ModelVault", isDirectory: true)
    }

    public static var defaultConfigURL: URL {
        defaultSupportDirectory.appendingPathComponent("config.json")
    }

    public static func load(from url: URL = defaultConfigURL) -> AppConfig {
        guard let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return config
    }

    public func save(to url: URL = defaultConfigURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }
}
