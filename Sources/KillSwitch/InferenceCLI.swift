import Foundation
import InferenceCore

/// `killswitchctl inference status --json`: one read-only look at the Local models page's data.
enum InferenceCLI {
    private struct Request: Encodable {
        let startedAt: Date?
        let promptTokens: Int?
        let cachedTokens: Int?
        let promptTokensPerSecond: Double?
        let generatedTokens: Int?
        let tokensPerSecond: Double?
        let durationSeconds: Double?
        let result: String
    }

    private struct Server: Encodable {
        let pid: Int32
        let process: String
        let engine: String
        let model: String
        let address: String?
        let source: String
        let detail: String
        let activity: String
        let currentTokensPerSecond: Double?
        let averageTokensPerSecond: Double?
        let averagePromptTokensPerSecond: Double?
        let recentRequests: [Request]
        let error: String?
    }

    private struct Response: Encodable {
        let version: String
        let servers: [Server]
    }

    static func run(arguments: [String]) -> Int32 {
        guard arguments == ["inference", "status", "--json"] else {
            KillSwitchCLI.writeError(code: "invalid_arguments", message: "Usage: killswitchctl inference status --json")
            return 2
        }
        do {
            let servers = try InferenceCollector().collect()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            FileHandle.standardOutput.write(try encoder.encode(Response(version: AppVersion.current, servers: servers.map(describe))))
            FileHandle.standardOutput.write(Data([0x0A]))
            return 0
        } catch {
            KillSwitchCLI.writeError(code: "runtime_failure", message: error.localizedDescription)
            return 1
        }
    }

    private static func describe(_ server: InferenceServer) -> Server {
        let (source, detail): (String, String)
        switch server.source {
        case .log(let path): (source, detail) = ("log", path)
        case .metrics(let address): (source, detail) = ("metrics", address)
        case .unavailable(let reason): (source, detail) = ("unavailable", reason)
        }
        return Server(
            pid: server.process.identity.pid, process: server.process.name, engine: server.process.command.engine.rawValue,
            model: server.process.modelName, address: server.process.descriptors.listener?.address,
            source: source, detail: detail, activity: server.activity.rawValue,
            currentTokensPerSecond: server.currentRate,
            averageTokensPerSecond: server.transcript.averageGenerationRate,
            averagePromptTokensPerSecond: server.transcript.averagePromptRate,
            recentRequests: server.transcript.requests.suffix(10).reversed().map {
                Request(startedAt: $0.startedAt, promptTokens: $0.promptTokens ?? $0.processedTokens, cachedTokens: $0.cachedTokens,
                        promptTokensPerSecond: $0.promptRate, generatedTokens: $0.generatedTokens,
                        tokensPerSecond: $0.generationRate, durationSeconds: $0.duration, result: $0.outcome)
            },
            error: server.error
        )
    }
}
