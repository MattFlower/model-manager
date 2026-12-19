import Foundation

public struct MountedVolumeInfo: Sendable, Hashable, Identifiable {
    public var id: String { mountPath }
    public let name: String
    public let mountPath: String
    public let totalBytes: Int64
    public let availableBytes: Int64
    public let isLocal: Bool
    public let isReadOnly: Bool
    public let isEjectable: Bool
    public let fileSystemType: String

    public var usedBytes: Int64 { max(0, totalBytes - availableBytes) }
    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    public init(
        name: String,
        mountPath: String,
        totalBytes: Int64,
        availableBytes: Int64,
        isLocal: Bool,
        isReadOnly: Bool,
        isEjectable: Bool,
        fileSystemType: String
    ) {
        self.name = name
        self.mountPath = mountPath
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
        self.isEjectable = isEjectable
        self.fileSystemType = fileSystemType
    }
}

/// Inspects local and network mounted volumes under `/` and `/Volumes`.
public enum VolumeInspector {
    public static func inspect(path: String) -> MountedVolumeInfo? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeURLKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeIsEjectableKey,
            .volumeLocalizedFormatDescriptionKey
        ]

        guard let values = try? url.resourceValues(forKeys: keys) else {
            return nil
        }

        let mountURL = values.volume ?? url
        let total = Int64(values.volumeTotalCapacity ?? 0)
        let available: Int64 = {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            return Int64(values.volumeAvailableCapacity ?? 0)
        }()

        return MountedVolumeInfo(
            name: values.volumeName ?? mountURL.lastPathComponent,
            mountPath: mountURL.path,
            totalBytes: total,
            availableBytes: available,
            isLocal: values.volumeIsLocal ?? true,
            isReadOnly: values.volumeIsReadOnly ?? false,
            isEjectable: values.volumeIsEjectable ?? false,
            fileSystemType: values.volumeLocalizedFormatDescription ?? "Unknown"
        )
    }

    public static func listMountedVolumes() -> [MountedVolumeInfo] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeURLKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeIsEjectableKey,
            .volumeLocalizedFormatDescriptionKey
        ]

        guard let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }

        var volumes: [MountedVolumeInfo] = []
        for url in urls {
            if let info = inspect(path: url.path) {
                volumes.append(info)
            }
        }
        return volumes
    }

    public static func listNetworkAndExternalVolumes() -> [MountedVolumeInfo] {
        listMountedVolumes().filter { $0.mountPath != "/" }
    }
}
