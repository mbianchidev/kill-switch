import Foundation

public enum InferenceLogEvent: Equatable, Sendable {
    case serverStarted
    case requestStarted(promptTokens: Int?, cachedTokens: Int?)
    /// `rate` is the average prompt speed so far; `processedTokens` excludes cached tokens.
    case prompt(processedTokens: Int?, rate: Double?, totalTokens: Int?, cachedTokens: Int?)
    /// `rate` covers the newest interval, `average` the whole generation.
    case generation(tokens: Int, rate: Double?, average: Double?, seconds: Double?)
    case finished(tokens: Int?, seconds: Double?, reason: String?)
}

public struct InferenceLogEntry: Equatable, Sendable {
    /// Distinguishes requests a server runs at the same time.
    public let request: String
    /// Nil when the server does not write wall-clock timestamps.
    public let date: Date?
    public let event: InferenceLogEvent
}

/// Reads the speed lines written by ds4 and llama.cpp. Every other line, including any that
/// quotes prompt or response text, is ignored and never kept.
public struct InferenceLogParser: Sendable {
    private let now: Date
    private let calendar: Calendar

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    public func parse(_ line: String) -> InferenceLogEntry? {
        if line.contains("ds4-server: ") { return parseDS4(line) }
        return Self.parseLlama(line)
    }

    // MARK: ds4

    /// `1218 18:43:30 ds4-server: chat ctx=44..94:50 gen=50 THINKING decoding chunk=19.37 t/s avg=19.37 t/s 2.581s`
    private func parseDS4(_ line: String) -> InferenceLogEntry? {
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 5, words[2] == "ds4-server:" else { return nil }
        let date = timestamp(day: words[0], time: words[1])
        if words[3] == "listening" { return InferenceLogEntry(request: "", date: date, event: .serverStarted) }
        guard words[3] == "chat" || words[3] == "completion", let span = ContextSpan(words[4]), words.count >= 7 else { return nil }
        let seconds = words.last.flatMap { $0.hasSuffix("s") ? Self.measurement($0.dropLast()) : nil }

        if let generated = Self.value("gen=", in: words[5]).flatMap({ Int($0) }) {
            if words.contains("decoding") {
                return InferenceLogEntry(request: String(span.end - generated), date: date, event: .generation(
                    tokens: generated, rate: Self.value("chunk=", in: words).flatMap { Self.measurement($0) },
                    average: Self.value("avg=", in: words).flatMap { Self.measurement($0) }, seconds: seconds
                ))
            }
            guard let reason = Self.value("finish=", in: words) else { return nil }
            return InferenceLogEntry(request: String(span.end), date: date,
                                     event: .finished(tokens: generated, seconds: seconds, reason: String(reason)))
        }
        let request = String(span.end)
        if words.suffix(2) == ["prompt", "start"] {
            return InferenceLogEntry(request: request, date: date,
                                     event: .requestStarted(promptTokens: span.end, cachedTokens: span.start))
        }
        if words.suffix(3).starts(with: ["prompt", "done"]) {
            let processed = span.end - span.start
            let rate = seconds.flatMap { $0 > 0 && processed > 0 ? Double(processed) / $0 : nil }
            return InferenceLogEntry(request: request, date: date, event: .prompt(
                processedTokens: processed, rate: rate, totalTokens: span.end, cachedTokens: span.start
            ))
        }
        if let chunk = words.firstIndex(of: "chunk"), chunk + 1 < words.count,
           let processed = words[chunk + 1].split(separator: "/").first.flatMap({ Int($0) }) {
            return InferenceLogEntry(request: request, date: date, event: .prompt(
                processedTokens: processed, rate: Self.value("avg=", in: words).flatMap { Self.measurement($0) },
                totalTokens: span.end, cachedTokens: span.start
            ))
        }
        return nil
    }

    /// `start..end:length`, in context tokens.
    private struct ContextSpan {
        let start: Int
        let end: Int

        init?(_ word: Substring) {
            guard let value = InferenceLogParser.value("ctx=", in: word), let dots = value.range(of: ".."),
                  let start = Int(value[..<dots.lowerBound]),
                  let end = value[dots.upperBound...].split(separator: ":").first.flatMap({ Int($0) }),
                  start >= 0, end >= start else { return nil }
            self.start = start
            self.end = end
        }
    }

    /// ds4 writes `MMdd HH:mm:ss` in local time without a year; a future date means last year.
    private func timestamp(day: Substring, time: Substring) -> Date? {
        let clock = time.split(separator: ":").compactMap { Int($0) }
        guard day.count == 4, let monthDay = Int(day), clock.count == 3 else { return nil }
        var components = DateComponents(
            year: calendar.component(.year, from: now), month: monthDay / 100, day: monthDay % 100,
            hour: clock[0], minute: clock[1], second: clock[2]
        )
        guard let date = calendar.date(from: components) else { return nil }
        guard date > now.addingTimeInterval(86_400), let year = components.year else { return date }
        components.year = year - 1
        return calendar.date(from: components)
    }

    // MARK: llama.cpp

    private static func parseLlama(_ line: String) -> InferenceLogEntry? {
        func entry(_ event: InferenceLogEvent) -> InferenceLogEntry {
            InferenceLogEntry(request: task(in: line) ?? "", date: nil, event: event)
        }
        if let timing = Timing(line, label: "prompt eval time =") {
            return entry(.prompt(processedTokens: timing.tokens, rate: timing.rate, totalTokens: nil, cachedTokens: nil))
        }
        if let timing = Timing(line, label: " eval time =") {
            return entry(.generation(tokens: timing.tokens, rate: nil, average: timing.rate, seconds: timing.milliseconds / 1_000))
        }
        if let timing = Timing(line, label: "total time =") {
            return entry(.finished(tokens: nil, seconds: timing.milliseconds / 1_000, reason: nil))
        }
        if let average = number(after: ", tg = ", in: line),
           let tokens = number(after: "n_gen = ", in: line) ?? number(after: "n_decoded = ", in: line) {
            return entry(.generation(tokens: Int(tokens), rate: number(after: "tg_3s = ", in: line) ?? average,
                                     average: average, seconds: average > 0 ? tokens / average : nil))
        }
        if line.contains("prompt processing"), line.contains("tokens per second"),
           let rate = number(after: " s / ", in: line) {
            return entry(.prompt(processedTokens: nil, rate: rate, totalTokens: nil, cachedTokens: nil))
        }
        if line.contains("| processing task") { return entry(.requestStarted(promptTokens: nil, cachedTokens: nil)) }
        if line.contains("| stop processing") { return entry(.finished(tokens: nil, seconds: nil, reason: nil)) }
        if line.contains("cancel task, id_task = "), let id = number(after: "id_task = ", in: line) {
            return InferenceLogEntry(request: String(Int(id)), date: nil, event: .finished(tokens: nil, seconds: nil, reason: "cancelled"))
        }
        if line.contains("listening on http") { return InferenceLogEntry(request: "", date: nil, event: .serverStarted) }
        return nil
    }

    /// `eval time = 1234.50 ms / 100 tokens ( 12.35 ms per token, 81.00 tokens per second)`
    private struct Timing {
        let milliseconds: Double
        let tokens: Int
        let rate: Double?

        init?(_ line: String, label: String) {
            guard let start = line.range(of: label) else { return nil }
            let text = line[start.upperBound...]
            guard let milliseconds = InferenceLogParser.leadingNumber(in: text), text.contains(" ms / "),
                  let tokens = InferenceLogParser.number(after: " ms / ", in: text), tokens <= 1e12 else { return nil }
            self.milliseconds = milliseconds
            self.tokens = Int(tokens)
            rate = InferenceLogParser.number(after: "ms per token,", in: text)
        }
    }

    private static func task(in line: String) -> String? {
        number(after: "| task ", in: line).map { String(Int($0)) }
    }

    // MARK: Values

    private static func value(_ name: String, in word: Substring) -> Substring? {
        word.hasPrefix(name) ? word.dropFirst(name.count) : nil
    }

    private static func value(_ name: String, in words: [Substring]) -> Substring? {
        words.lazy.compactMap { value(name, in: $0) }.first
    }

    private static func number<Text: StringProtocol>(after label: String, in text: Text) -> Double? {
        text.range(of: label).flatMap { leadingNumber(in: text[$0.upperBound...]) }
    }

    private static func leadingNumber<Text: StringProtocol>(in text: Text) -> Double? {
        measurement(text.drop { $0 == " " }.prefix { $0.isASCII && ($0.isNumber || $0 == ".") })
    }

    /// Rejects `inf` and `nan`, which servers print for runs too short to measure.
    private static func measurement<Text: StringProtocol>(_ text: Text) -> Double? {
        Double(text).flatMap { $0.isFinite && $0 >= 0 && $0 < 1e12 ? $0 : nil }
    }
}
