import Foundation

/// Counters from llama.cpp's optional Prometheus endpoint. They grow when a request finishes.
public struct InferenceMetricsSample: Equatable, Sendable {
    public let promptTokens: Double
    public let promptSeconds: Double
    public let generatedTokens: Double
    public let generationSeconds: Double
    public let activeRequests: Int

    public init?(prometheus text: String) {
        var values: [Substring: Double] = [:]
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("llamacpp:") {
            let parts = line.dropFirst("llamacpp:".count).split(separator: " ")
            if parts.count >= 2, let value = Double(parts[1]), value.isFinite, value >= 0, value < 1e15 { values[parts[0]] = value }
        }
        guard let promptTokens = values["prompt_tokens_total"], let promptSeconds = values["prompt_seconds_total"],
              let generatedTokens = values["tokens_predicted_total"],
              let generationSeconds = values["tokens_predicted_seconds_total"] else { return nil }
        self.promptTokens = promptTokens
        self.promptSeconds = promptSeconds
        self.generatedTokens = generatedTokens
        self.generationSeconds = generationSeconds
        activeRequests = Int(values["requests_processing"] ?? 0)
    }
}

public enum InferenceMetricsReader {
    /// Reads only this Mac's loopback interface, whatever address the server listens on.
    public static func url(for listener: InferenceListener) -> URL? {
        let host: String
        switch listener.host {
        case "0.0.0.0", "127.0.0.1": host = "127.0.0.1"
        case "::", "::1": host = "[::1]"
        default: return nil
        }
        return URL(string: "http://\(host):\(listener.port)/metrics")
    }

    /// Blocks its caller for at most about two seconds; call it from a background queue.
    public static func read(_ url: URL) throws -> InferenceMetricsSample {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 2
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let result = ResultBox()
        let finished = DispatchSemaphore(value: 0)
        session.dataTask(with: url) { data, response, error in
            result.set(data: data, status: (response as? HTTPURLResponse)?.statusCode, error: error)
            finished.signal()
        }.resume()
        guard finished.wait(timeout: .now() + 3) == .success else {
            throw InferenceLogError(message: "The server's metrics did not answer in time.")
        }
        let (data, status, error) = result.get()
        if let error { throw InferenceLogError(message: "The server's metrics could not be read: \(error.localizedDescription)") }
        guard status == 200 else {
            throw InferenceLogError(message: status == 401 || status == 403
                ? "The server's metrics need its API key, which KillSwitch does not read."
                : "The server's metrics answered with HTTP status \(status ?? 0).")
        }
        guard let data, let sample = InferenceMetricsSample(prometheus: String(decoding: data, as: UTF8.self)) else {
            throw InferenceLogError(message: "The server's metrics did not include token counters.")
        }
        return sample
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Data?, Int?, Error?) = (nil, nil, nil)
        func set(data: Data?, status: Int?, error: Error?) { lock.withLock { value = (data, status, error) } }
        func get() -> (Data?, Int?, Error?) { lock.withLock { value } }
    }
}
