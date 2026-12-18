import Foundation
import TableQueryCore

public enum InferenceRequestFields {
    public static let time = TableField<InferenceRequest>.date("time", title: "Time", aliases: ["started"]) { $0.startedAt ?? $0.updatedAt }
    public static let generationRate = TableField<InferenceRequest>.number("speed", title: "Tok/s", aliases: ["tok/s", "generation"]) { $0.generationRate }
    public static let generated = TableField<InferenceRequest>.number("generated", title: "Generated", aliases: ["output"]) { $0.generatedTokens.map(Double.init) }
    public static let promptRate = TableField<InferenceRequest>.number("promptSpeed", title: "Prompt tok/s", aliases: ["prompt tok/s"]) { $0.promptRate }
    public static let promptTokens = TableField<InferenceRequest>.number("prompt", title: "Prompt tokens", aliases: ["input"]) {
        ($0.promptTokens ?? $0.processedTokens).map(Double.init)
    }
    public static let cached = TableField<InferenceRequest>.number("cached", title: "Cached") { $0.cachedTokens.map(Double.init) }
    public static let duration = TableField<InferenceRequest>.number("duration", title: "Duration", unit: .seconds) { $0.duration }
    public static let outcome = TableField<InferenceRequest>.text("result", title: "Result", aliases: ["outcome", "status"]) { $0.outcome }
    public static let all = [time, generationRate, generated, promptRate, promptTokens, cached, duration, outcome]
}
