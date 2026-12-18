import Foundation
import SystemMetricsCore

public enum InferenceSource: Equatable, Sendable {
    case log(path: String)
    case metrics(address: String)
    case unavailable(reason: String)
}

public enum InferenceActivity: String, Sendable {
    case idle = "Idle"
    case readingPrompt = "Reading prompt"
    case generating = "Generating"
    /// A metrics endpoint does not say which phase its running requests are in.
    case busy = "Busy"
    case unknown = "Unknown"
}

public struct InferenceServer: Identifiable, Sendable {
    public let process: InferenceProcess
    public let source: InferenceSource
    public let activity: InferenceActivity
    /// Tokens per second now; nil while nothing is generating.
    public let currentRate: Double?
    public let transcript: InferenceTranscript
    public let error: String?
    public var id: ActivityProcessIdentity { process.identity }

    public init(
        process: InferenceProcess, source: InferenceSource, activity: InferenceActivity, currentRate: Double?,
        transcript: InferenceTranscript, error: String? = nil
    ) {
        self.process = process
        self.source = source
        self.activity = activity
        self.currentRate = currentRate
        self.transcript = transcript
        self.error = error
    }
}

/// Follows every local inference process. Keep one instance per serial queue: it holds log positions.
public final class InferenceCollector {
    /// New processes appear within this interval; speeds update on every `collect`.
    public static let discoveryInterval: TimeInterval = 10

    private struct Followed {
        var process: InferenceProcess
        var tail: InferenceLogTail?
        var hasReadLog = false
        var metrics: InferenceMetricsSample?
        var transcript = InferenceTranscript()
    }

    private let find: () throws -> [InferenceProcess]
    private let readMetrics: (URL) throws -> InferenceMetricsSample
    private var followed: [ActivityProcessIdentity: Followed] = [:]
    private var order: [ActivityProcessIdentity] = []
    private var discoveredAt: Date?

    public init(
        find: @escaping () throws -> [InferenceProcess] = InferenceProcessFinder().find,
        readMetrics: @escaping (URL) throws -> InferenceMetricsSample = InferenceMetricsReader.read
    ) {
        self.find = find
        self.readMetrics = readMetrics
    }

    public func collect(now: Date = Date()) throws -> [InferenceServer] {
        if discoveredAt.map({ abs(now.timeIntervalSince($0)) >= Self.discoveryInterval }) ?? true {
            try discover()
            discoveredAt = now
        }
        return order.compactMap { id in
            guard var server = followed[id] else { return nil }
            let snapshot = update(&server, now: now)
            followed[id] = server
            return snapshot
        }
    }

    private func discover() throws {
        let processes = try find()
        var next: [ActivityProcessIdentity: Followed] = [:]
        for process in processes {
            var server = followed[process.identity] ?? Followed(process: process)
            server.process = process
            if server.tail?.file != process.descriptors.log {
                server.tail = process.descriptors.log.map { InferenceLogTail(file: $0) }
                server.hasReadLog = false
            }
            next[process.identity] = server
        }
        followed = next
        order = processes.map(\.identity)
    }

    private func update(_ server: inout Followed, now: Date) -> InferenceServer {
        // A log also reports requests that are still running, so it wins over finished-request counters.
        if server.tail != nil { return updateFromLog(&server, now: now) }
        if server.process.command.exposesMetrics, let listener = server.process.descriptors.listener,
           let url = InferenceMetricsReader.url(for: listener) {
            return updateFromMetrics(&server, url: url, address: listener.address, now: now)
        }
        return InferenceServer(
            process: server.process, source: .unavailable(reason: Self.unavailableReason(server.process)),
            activity: .unknown, currentRate: nil, transcript: server.transcript
        )
    }

    private static func unavailableReason(_ process: InferenceProcess) -> String {
        if process.command.exposesMetrics {
            return process.descriptors.listener == nil
                ? "The server is not listening yet. It may still be loading its model."
                : "The server's metrics are not available on this Mac's loopback address. Send its output to a file instead."
        }
        let terminalOnly = "This process reports its speed only in its own terminal."
        return process.command.engine == .llamaCpp
            ? "\(terminalOnly) Start it with --metrics, or send its output to a file."
            : "\(terminalOnly) Send its output to a file."
    }

    private func updateFromLog(_ server: inout Followed, now: Date) -> InferenceServer {
        let source = InferenceSource.log(path: server.tail?.file.path ?? "")
        do {
            let lines = try server.tail?.readLines() ?? []
            let parser = InferenceLogParser(now: now)
            for line in lines {
                guard let entry = parser.parse(line) else { continue }
                server.transcript.apply(entry, observedAt: server.hasReadLog ? now : nil)
            }
            server.hasReadLog = true
        } catch {
            return InferenceServer(process: server.process, source: source, activity: .unknown, currentRate: nil,
                                   transcript: server.transcript, error: error.localizedDescription)
        }
        let active = server.transcript.activeRequests
        let activity: InferenceActivity = active.contains { $0.phase == .generating } ? .generating
            : active.isEmpty ? .idle : .readingPrompt
        return InferenceServer(process: server.process, source: source, activity: activity,
                               currentRate: server.transcript.currentRate(now: now), transcript: server.transcript)
    }

    private func updateFromMetrics(_ server: inout Followed, url: URL, address: String, now: Date) -> InferenceServer {
        let source = InferenceSource.metrics(address: address)
        do {
            let sample = try readMetrics(url)
            // The first sample holds everything since the server started, as one entry without a start time.
            let previous = server.metrics
            let generated = sample.generatedTokens - (previous?.generatedTokens ?? 0)
            let prompt = sample.promptTokens - (previous?.promptTokens ?? 0)
            if generated > 0 || prompt > 0 {
                server.transcript.appendFinished(
                    at: now, promptTokens: Int(max(0, prompt)),
                    promptSeconds: max(0, sample.promptSeconds - (previous?.promptSeconds ?? 0)),
                    generatedTokens: Int(max(0, generated)),
                    generationSeconds: max(0, sample.generationSeconds - (previous?.generationSeconds ?? 0))
                )
            }
            server.metrics = sample
            return InferenceServer(process: server.process, source: source,
                                   activity: sample.activeRequests > 0 ? .busy : .idle,
                                   currentRate: nil, transcript: server.transcript)
        } catch {
            return InferenceServer(process: server.process, source: source, activity: .unknown, currentRate: nil,
                                   transcript: server.transcript, error: error.localizedDescription)
        }
    }
}
