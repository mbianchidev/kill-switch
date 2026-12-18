import Foundation

public struct InferenceRequest: Identifiable, Equatable, Sendable {
    public enum Phase: String, Sendable {
        case prompt = "Reading prompt"
        case generating = "Generating"
        case finished = "Finished"
        /// The server restarted, or reused the request, before reporting an end.
        case interrupted = "Interrupted"
    }

    public let id: Int
    public internal(set) var phase = Phase.prompt
    /// Nil when the server's log has no timestamps and the request predates monitoring.
    public internal(set) var startedAt: Date?
    public internal(set) var updatedAt: Date?
    public internal(set) var promptTokens: Int?
    public internal(set) var cachedTokens: Int?
    public internal(set) var processedTokens: Int?
    public internal(set) var promptRate: Double?
    public internal(set) var generatedTokens: Int?
    /// Tokens covered by `generationSeconds`, which excludes prompt processing.
    public internal(set) var generationSeconds: Double?
    public internal(set) var generationRate: Double?
    public internal(set) var latestRate: Double?
    public internal(set) var duration: Double?
    public internal(set) var finishReason: String?

    public var isActive: Bool { phase == .prompt || phase == .generating }
    public var outcome: String { finishReason ?? phase.rawValue }
}

/// One generation-speed measurement, for charts.
public struct InferenceReading: Identifiable, Equatable, Sendable {
    public let id: Int
    public let request: Int
    public let date: Date
    public let tokensPerSecond: Double
}

/// Turns log entries into bounded request history. Speeds come from the server, never estimated.
public struct InferenceTranscript: Sendable {
    public static let maximumRequests = 200
    public static let maximumReadings = 4_000
    /// A server that has logged nothing for this long no longer has a current speed.
    public static let currentRateLifetime: TimeInterval = 60

    public private(set) var requests: [InferenceRequest] = []
    public private(set) var readings: [InferenceReading] = []
    private var active: [String: Int] = [:]
    private var nextRequest = 0
    private var nextReading = 0

    public init() {}

    /// `observedAt` is when a live line was read; pass nil for lines written before monitoring began.
    public mutating func apply(_ entry: InferenceLogEntry, observedAt: Date?) {
        let date = entry.date ?? observedAt
        switch entry.event {
        case .serverStarted:
            for key in Array(active.keys) { interrupt(key) }
        case let .requestStarted(promptTokens, cachedTokens):
            interrupt(entry.request)
            update(entry.request, at: date) {
                $0.promptTokens = promptTokens
                $0.cachedTokens = cachedTokens
            }
        case let .prompt(processed, rate, total, cached):
            update(entry.request, at: date) {
                $0.processedTokens = processed ?? $0.processedTokens
                $0.promptRate = rate ?? $0.promptRate
                $0.promptTokens = total ?? $0.promptTokens
                $0.cachedTokens = cached ?? $0.cachedTokens
            }
        case let .generation(tokens, rate, average, seconds):
            var isFirstSpeed = true
            let request = update(entry.request, at: date) {
                isFirstSpeed = $0.latestRate == nil
                $0.phase = .generating
                $0.generatedTokens = tokens
                $0.latestRate = rate ?? average ?? $0.latestRate
                $0.generationRate = average ?? $0.generationRate
                $0.generationSeconds = seconds ?? $0.generationSeconds
            }
            // A closing average adds a point only when the request had no live measurement.
            if let date, let speed = rate ?? (isFirstSpeed ? average : nil) {
                appendReading(speed, request: request, at: date)
            }
        case let .finished(tokens, seconds, reason):
            // Servers can report an end twice, or for a request older than the part of the log that was read.
            guard active[entry.request] != nil || tokens != nil else { return }
            update(entry.request, at: date) {
                $0.phase = .finished
                $0.generatedTokens = tokens ?? $0.generatedTokens
                $0.duration = seconds
                $0.finishReason = reason
            }
            active[entry.request] = nil
        }
    }

    public var activeRequests: [InferenceRequest] { requests.filter(\.isActive) }

    /// Combined speed of the requests generating now.
    public func currentRate(now: Date) -> Double? {
        let rates = requests.compactMap { request -> Double? in
            guard request.phase == .generating, let updated = request.updatedAt,
                  now.timeIntervalSince(updated) <= Self.currentRateLifetime else { return nil }
            return request.latestRate
        }
        return rates.isEmpty ? nil : rates.reduce(0, +)
    }

    /// Generated tokens divided by generation time, so long requests weigh more than short ones.
    public var averageGenerationRate: Double? {
        Self.rate(requests.map { ($0.generatedTokens, $0.generationSeconds) })
    }

    public var averagePromptRate: Double? {
        Self.rate(requests.map { request in
            (request.processedTokens, request.processedTokens.flatMap { tokens in
                request.promptRate.flatMap { $0 > 0 ? Double(tokens) / $0 : nil }
            })
        })
    }

    private static func rate(_ measurements: [(tokens: Int?, seconds: Double?)]) -> Double? {
        var tokens = 0
        var seconds = 0.0
        for case let (count?, time?) in measurements where time > 0 {
            tokens += count
            seconds += time
        }
        return seconds > 0 ? Double(tokens) / seconds : nil
    }

    /// Records work a metrics endpoint reports only as finished totals.
    mutating func appendFinished(
        at date: Date, promptTokens: Int, promptSeconds: Double, generatedTokens: Int, generationSeconds: Double
    ) {
        var request = InferenceRequest(id: nextRequest)
        nextRequest += 1
        request.phase = .finished
        request.updatedAt = date
        request.processedTokens = promptTokens
        request.promptRate = promptSeconds > 0 ? Double(promptTokens) / promptSeconds : nil
        request.generatedTokens = generatedTokens
        request.generationSeconds = generationSeconds
        request.generationRate = generationSeconds > 0 ? Double(generatedTokens) / generationSeconds : nil
        append(request)
        if let rate = request.generationRate { appendReading(rate, request: request.id, at: date) }
    }

    private mutating func appendReading(_ rate: Double, request: Int, at date: Date) {
        readings.append(InferenceReading(id: nextReading, request: request, date: date, tokensPerSecond: rate))
        nextReading += 1
        if readings.count > Self.maximumReadings { readings.removeFirst(readings.count - Self.maximumReadings) }
    }

    private mutating func interrupt(_ key: String) {
        guard let id = active.removeValue(forKey: key), let index = requests.lastIndex(where: { $0.id == id }) else { return }
        requests[index].phase = .interrupted
    }

    @discardableResult
    private mutating func update(_ key: String, at date: Date?, _ change: (inout InferenceRequest) -> Void) -> Int {
        if let id = active[key], let index = requests.lastIndex(where: { $0.id == id }) {
            change(&requests[index])
            requests[index].updatedAt = date ?? requests[index].updatedAt
            return id
        }
        var request = InferenceRequest(id: nextRequest)
        nextRequest += 1
        request.startedAt = date
        request.updatedAt = date
        change(&request)
        active[key] = request.id
        append(request)
        return request.id
    }

    private mutating func append(_ request: InferenceRequest) {
        requests.append(request)
        if requests.count > Self.maximumRequests { requests.removeFirst(requests.count - Self.maximumRequests) }
    }
}
