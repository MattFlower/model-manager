import Foundation
import ModelVaultCore

/// What the app asks macOS about volumes, and what it does to a vault on one without a `TransferEngine`. Each of these can take
/// seconds, such as if a network share is slow to answer or if macOS is still working out how much space it can free up, so
/// none may be called on the main thread.
struct VolumeQueries: Sendable {
    var localDisk: @Sendable () -> MountedVolumeInfo?
    var externalVolumes: @Sendable () -> [MountedVolumeInfo]
    var isAccessible: @Sendable (VaultStore) -> Bool
    /// The volume that the vault is on, or will be on once its folder is created.
    var vaultVolume: @Sendable (VaultStore) -> MountedVolumeInfo?
    /// The path of the vault to use if the user chooses this folder.
    var vaultPath: @Sendable (URL) -> String
    var mountPoint: @Sendable (VaultStore) -> String?
    var setUpVault: @Sendable (VaultStore) throws -> Void
    var removeStagingEntry: @Sendable (VaultStore, StaleStagingEntry) throws -> Void
    var problemRevealingInFinder: @Sendable (_ path: String) -> String?

    static let live = VolumeQueries(
        localDisk: { VolumeInspector.inspect(path: PathHelpers.homeDirectory) },
        externalVolumes: { VolumeInspector.listNetworkAndExternalVolumes() },
        isAccessible: { $0.isAccessible },
        vaultVolume: {
            let folder = $0.rootURL
            // Not its parent if the folder is there but can't be read, because that can be on another volume.
            let exists = FileManager.default.fileExists(atPath: folder.path)
            return VolumeInspector.inspect(path: exists ? folder.path : folder.deletingLastPathComponent().path)
        },
        vaultPath: { folder in
            // If the user selected a volume root like /Volumes/NAS, automatically place the vault in /Volumes/NAS/ModelVault.
            let isVault = folder.lastPathComponent == "ModelVault" || VaultStore(rootURL: folder).isExistingVault
            return (isVault ? folder : folder.appendingPathComponent("ModelVault", isDirectory: true)).path
        },
        mountPoint: { $0.mountPoint },
        setUpVault: { try $0.ensureInitialized() },
        removeStagingEntry: { try $0.removeStagingEntry($1) },
        problemRevealingInFinder: { PathHelpers.problemRevealingInFinder($0) }
    )
}

/// Runs `work` on a thread that it may block for long. `Task.detached` has only about one thread for each CPU core, so a few
/// reads of a share that doesn't answer could hold up everything else there.
func offMainThread<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
    }
}

/// Reads something again each time it may have changed, but never twice at once. So an older answer can't replace a newer one,
/// and no reads pile up while macOS is slow to answer.
@MainActor
final class RepeatedRead<Value: Sendable> {
    private var isReading = false
    /// What to read once the current read is done.
    private var next: (@Sendable () -> Value)?
    private var isStopped = false

    /// Reads now, or once the current read is done. `show` gets each answer.
    func refresh(_ read: @escaping @Sendable () -> Value, show: @escaping @MainActor (Value) -> Void) {
        next = read
        guard !isReading else { return }
        isReading = true
        Task {
            while let read = next, !isStopped {
                next = nil
                let value = await offMainThread(read)
                if !isStopped { show(value) }
            }
            isReading = false
        }
    }

    /// Ignores the answer of a read that is still running.
    func stop() { isStopped = true }
}
