import Foundation

public struct LMStudioProvider: ModelProvider {
    public let id: ProviderID = .lmStudio
    public let displayName = "LM Studio"
    public let runningProcessNames = ["LM Studio", "lms"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/.lmstudio/models"), "LM Studio Models", "default"),
            (env.expand("~/.cache/lm-studio/models"), "LM Studio Cache Models", "default:legacy")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasAppBundle(named: ["LM Studio.app"]) || env.hasExecutable(named: ["lms"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .lmStudio,
            defaultCategory: "LM Studio Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 2
        )
    }
}

public struct LlamaCppProvider: ModelProvider {
    public let id: ProviderID = .llamaCpp
    public let displayName = "llama.cpp"
    public let runningProcessNames = ["llama-server", "llama-cli"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/Library/Caches/llama.cpp"), "llama.cpp Cache", "default")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        if env.hasExecutable(named: ["llama-cli", "llama-server"]) {
            return .installed
        }
        return .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .llamaCpp,
            defaultCategory: "llama.cpp GGUF",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}

public struct WhisperProvider: ModelProvider {
    public let id: ProviderID = .whisper
    public let displayName = "Whisper"
    public let runningProcessNames = ["whisper"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/.cache/whisper"), "Whisper Cache", "default")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        env.hasExecutable(named: ["whisper"]) ? .installed : .unknown
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .whisper,
            defaultCategory: "Speech Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}

public struct PyTorchProvider: ModelProvider {
    public let id: ProviderID = .pytorch
    public let displayName = "PyTorch"
    public let runningProcessNames: [String] = []

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        var candidates: [(String, String, String)] = []
        if let torchHome = env.envVars["TORCH_HOME"], !torchHome.isEmpty {
            let checkpoints = PathHelpers.url(ofItemAt: env.expand(torchHome)).appendingPathComponent("hub/checkpoints").path
            candidates.append((checkpoints, "PyTorch Checkpoints (TORCH_HOME)", "env:TORCH_HOME"))
        }
        candidates.append((env.expand("~/.cache/torch/hub/checkpoints"), "PyTorch Checkpoints", "default"))
        return dedupeExistingDirectories(candidates, providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        .unknown
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .pytorch,
            defaultCategory: "PyTorch Checkpoint",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}

public struct JanProvider: ModelProvider {
    public let id: ProviderID = .jan
    public let displayName = "Jan"
    public let runningProcessNames = ["Jan"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/jan/models"), "Jan Models", "default"),
            (env.expand("~/Library/Application Support/Jan/data/models"), "Jan Data Models", "default:app-support")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        env.hasAppBundle(named: ["Jan.app"]) ? .installed : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .jan,
            defaultCategory: "Jan Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 2
        )
    }
}

public struct GPT4AllProvider: ModelProvider {
    public let id: ProviderID = .gpt4All
    public let displayName = "GPT4All"
    public let runningProcessNames = ["gpt4all"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/Library/Application Support/nomic.ai/GPT4All"), "GPT4All Models", "default")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        env.hasAppBundle(named: ["gpt4all.app", "GPT4All.app"]) ? .installed : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .gpt4All,
            defaultCategory: "GPT4All Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}

public struct DrawThingsProvider: ModelProvider {
    public let id: ProviderID = .drawThings
    public let displayName = "Draw Things"
    public let runningProcessNames = ["Draw Things"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/Library/Containers/com.liuliu.draw-things/Data/Documents/Models"), "Draw Things Models", "default")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        env.hasAppBundle(named: ["Draw Things.app"]) ? .installed : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .drawThings,
            defaultCategory: "Image Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}

public struct DiffusionBeeProvider: ModelProvider {
    public let id: ProviderID = .diffusionBee
    public let displayName = "DiffusionBee"
    public let runningProcessNames = ["DiffusionBee"]

    public init() {}

    public func discoverRoots(env: ProviderEnvironment) async -> [DiscoveredRoot] {
        dedupeExistingDirectories([
            (env.expand("~/.diffusionbee/images_models"), "DiffusionBee Models", "default"),
            (env.expand("~/.diffusionbee/custom_models"), "DiffusionBee Custom Models", "default")
        ], providerId: id)
    }

    public func detectInstallStatus(env: ProviderEnvironment) async -> AppInstallStatus {
        env.hasAppBundle(named: ["DiffusionBee.app"]) ? .installed : .notInstalled
    }

    public func scan(root: DiscoveredRoot, env: ProviderEnvironment, installStatus: AppInstallStatus) async throws -> [LocalModel] {
        try scanDirectoryPerModel(
            root: root,
            providerId: .diffusionBee,
            defaultCategory: "Diffusion Model",
            env: env,
            installStatus: installStatus,
            maxOrgDepth: 1
        )
    }
}
