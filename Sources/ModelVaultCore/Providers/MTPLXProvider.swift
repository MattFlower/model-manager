import Foundation

public struct MTPLXProvider: ModelProvider {
    public let id: ProviderID = .mtplx
    public let displayName = "MTPLX"
    public let runningProcessNames = ["mtplx", "MTPLX"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(path: String, label: String, source: String)] = []
        if let custom = env.envVars["MTPLX_MODEL_DIR"], !custom.isEmpty {
            candidates.append((env.expand(custom), "MTPLX Models (env)", "env:MTPLX_MODEL_DIR"))
        }
        candidates.append((env.expand("~/.mtplx/models"), "MTPLX Models", "default"))
        return dedupeExistingDirectories(candidates, providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["mtplx"]) || env.hasAppBundle(named: ["MTPLX.app"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .mtplx,
            defaultCategory: "MTPLX Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 2
        )
    }
}
