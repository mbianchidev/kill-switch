import Charts
import InferenceCore
import SwiftUI
import SystemMetricsCore
import TableQueryCore

private enum InferenceChartRange: String, CaseIterable, Identifiable {
    case quarterHour = "15 min"
    case hour = "1 hour"
    case day = "24 hours"

    var id: Self { self }
    var seconds: TimeInterval {
        switch self {
        case .quarterHour: return 900
        case .hour: return 3_600
        case .day: return 86_400
        }
    }
}

struct InferenceTab: View {
    @ObservedObject var monitor: InferenceMonitor
    @State private var range = InferenceChartRange.hour
    @State private var tableStates = TableStateStore()
    @Environment(\.isKillSwitchPageVisible) private var pageVisible

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(page: .inference, subtitle: "Tokens per second from the models running on this Mac, as reported by their own servers.") {
                Picker("Chart range", selection: $range) {
                    ForEach(InferenceChartRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            if pageVisible { content }
        }
        .background(Theme.background)
        .inferenceSampling(monitor)
    }

    @ViewBuilder
    private var content: some View {
        if let error = monitor.errorMessage { NoticeBanner(message: error).padding([.horizontal, .top], 16) }
        if monitor.servers.isEmpty {
            EmptyPageMessage(
                systemImage: MainTab.inference.icon,
                title: monitor.updatedAt == nil ? "Looking for local models" : "No local model is running",
                message: "Start a GGUF model with ds4-server or llama-server and it appears here within 10 seconds."
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(monitor.servers) { server in
                        InferenceServerCard(
                            server: server, range: range, updatedAt: monitor.updatedAt ?? Date(), tableStates: tableStates
                        )
                    }
                    Text("Read-only: KillSwitch reads speed lines from each server's log, or llama.cpp's metrics on this Mac. It never sends prompts and never keeps prompt or response text. N/A means unavailable, not zero.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(16)
            }
        }
    }
}

private struct InferenceServerCard: View {
    let server: InferenceServer
    let range: InferenceChartRange
    let updatedAt: Date
    let tableStates: TableStateStore

    private var requests: [InferenceRequest] { server.transcript.requests }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let error = server.error { NoticeBanner(message: error) }
            if case .unavailable(let reason) = server.source {
                NoticeBanner(message: reason, systemImage: "info.circle", color: Theme.accent)
            } else {
                tiles
                InferenceSpeedChart(readings: server.transcript.readings, range: range, now: updatedAt)
                if requests.isEmpty {
                    Text("No requests yet. Speeds appear when the model answers one.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } else {
                    requestTable
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
    }

    private var header: some View {
        let process = server.process
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(process.modelName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .copyOnClick(process.modelPath ?? "", label: "model path")
                HStack(spacing: 6) {
                    Text(process.name).copyProcessName(process.name)
                    Text(verbatim: "PID \(pidString(process.identity.pid))").copyPID(process.identity.pid)
                    if let address = process.descriptors.listener?.address {
                        Text(address).copyOnClick(address, label: "server address")
                    }
                    switch server.source {
                    case .log(let path):
                        Text("Log: \((path as NSString).lastPathComponent)").lineLimit(1).truncationMode(.middle)
                            .copyOnClick(path, label: "log path")
                    case .metrics: Text("llama.cpp metrics")
                    case .unavailable: EmptyView()
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
            }
            Spacer()
            StatusBadge(title: server.activity.rawValue, color: badge.color, systemImage: badge.icon)
            InspectProcessButton(process: ActivityProcessDescriptor(
                identity: process.identity, name: process.name, user: NSUserName()
            ))
        }
    }

    private var badge: (color: Color, icon: String) {
        switch server.activity {
        case .generating, .busy: return (Theme.memory, "waveform")
        case .readingPrompt: return (Theme.cpuUser, "text.alignleft")
        case .idle: return (.secondary, "moon.zzz")
        case .unknown: return (.secondary, "questionmark.circle")
        }
    }

    private var tiles: some View {
        let last = requests.last { !$0.isActive && $0.generationRate != nil }
        return HStack(alignment: .top, spacing: 28) {
            tile("Now", server.currentRate, size: 30, detail: server.currentRate == nil ? nowDetail : "generating")
            tile("Last request", last?.generationRate, detail: last?.generatedTokens.map { "\($0.formatted()) tokens" })
            tile("Average", server.transcript.averageGenerationRate, detail: "\(requests.count) request(s)")
            tile("Prompt reading", server.transcript.averagePromptRate, detail: "average, without cached tokens")
            Spacer(minLength: 0)
        }
    }

    private var nowDetail: String {
        switch server.activity {
        case .busy: return "reported when the request ends"
        case .readingPrompt: return "reading the prompt"
        case .generating: return "waiting for the next reading"
        case .idle, .unknown: return "not generating"
        }
    }

    private func tile(_ title: String, _ rate: Double?, size: CGFloat = 20, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 11)).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(rate.map(formatTokenRate) ?? "N/A")
                    .font(.system(size: size, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                if rate != nil { Text("tok/s").font(.system(size: 11)).foregroundColor(.secondary) }
            }
            .frame(height: 34, alignment: .bottomLeading)
            Text(detail ?? " ").font(.system(size: 10)).foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var requestTable: some View {
        EmbeddedDataTable(
            requests, fields: InferenceRequestFields.all,
            sortedBy: TableComparator(field: InferenceRequestFields.time, order: .reverse),
            state: tableStates, key: "requests/\(server.id.key)",
            identity: { String(format: "%012d", $0.id) }, prompt: "Search results, or speed > 20", maximumRows: 8
        ) {
            TableColumn("Time", sortUsing: TableComparator(field: InferenceRequestFields.time)) { request in
                Text((request.startedAt ?? request.updatedAt)?.formatted(date: .omitted, time: .standard) ?? "N/A")
                    .monospacedDigit()
                    .help((request.startedAt ?? request.updatedAt)?.formatted(date: .abbreviated, time: .standard)
                          ?? "This server's log has no timestamps, and the request predates monitoring.")
            }
            .width(min: 70, ideal: 90)
            TableColumn("Tok/s", sortUsing: TableComparator(field: InferenceRequestFields.generationRate)) { request in
                Text(request.generationRate.map(formatTokenRate) ?? "N/A").fontWeight(.semibold).monospacedDigit()
            }
            .width(min: 50, ideal: 65)
            TableColumn("Generated", sortUsing: TableComparator(field: InferenceRequestFields.generated)) { count($0.generatedTokens) }
                .width(min: 60, ideal: 75)
            TableColumn("Prompt tok/s", sortUsing: TableComparator(field: InferenceRequestFields.promptRate)) { request in
                Text(request.promptRate.map(formatTokenRate) ?? "N/A").monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn("Prompt tokens", sortUsing: TableComparator(field: InferenceRequestFields.promptTokens)) {
                count($0.promptTokens ?? $0.processedTokens)
            }
            .width(min: 70, ideal: 95)
            TableColumn("Cached", sortUsing: TableComparator(field: InferenceRequestFields.cached)) { count($0.cachedTokens) }
                .width(min: 50, ideal: 65)
            TableColumn("Duration", sortUsing: TableComparator(field: InferenceRequestFields.duration)) { request in
                Text(request.duration.map { "\($0.formatted(.number.precision(.fractionLength(1)))) s" } ?? "N/A").monospacedDigit()
            }
            .width(min: 55, ideal: 75)
            TableColumn("Result", sortUsing: TableComparator(field: InferenceRequestFields.outcome)) { Text($0.outcome) }
                .width(min: 70, ideal: 100)
        }
    }

    private func count(_ value: Int?) -> Text {
        Text(value?.formatted() ?? "N/A").monospacedDigit()
    }
}

/// Generation speed over time: one line per request, so idle time is never drawn as a speed.
private struct InferenceSpeedChart: View {
    let readings: [InferenceReading]
    let range: InferenceChartRange
    let now: Date
    @State private var hovered: InferenceReading?

    var body: some View {
        let start = now.addingTimeInterval(-range.seconds)
        let shown = readings.filter { $0.date >= start && $0.date <= now }
        let selected = hovered.flatMap { reading in shown.first { $0.id == reading.id } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Generation speed (tok/s)").font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(selected.map { "\(formatTokenRate($0.tokensPerSecond)) tok/s at \($0.date.formatted(date: .omitted, time: .standard))" } ?? " ")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.85))
            }
            Chart {
                ForEach(shown) { reading in
                    LineMark(
                        x: .value("Time", reading.date), y: .value("Tokens per second", reading.tokensPerSecond),
                        series: .value("Request", reading.request)
                    )
                    .foregroundStyle(Theme.memory)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.linear)
                }
                // A request with a single reading has no line to draw.
                ForEach(singles(shown)) { reading in
                    PointMark(x: .value("Time", reading.date), y: .value("Tokens per second", reading.tokensPerSecond))
                        .foregroundStyle(Theme.memory)
                        .symbolSize(50)
                }
                if let selected {
                    RuleMark(x: .value("Time", selected.date))
                        .foregroundStyle(Color.white.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("Time", selected.date), y: .value("Tokens per second", selected.tokensPerSecond))
                        .foregroundStyle(.white)
                        .symbolSize(60)
                }
            }
            .chartXScale(domain: start...now, range: .plotDimension(endPadding: 18))
            .chartYScale(domain: .automatic(includesZero: true))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisValueLabel(format: .dateTime.hour().minute()).font(.system(size: 9))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                    AxisGridLine().foregroundStyle(Color.white.opacity(0.1))
                    AxisValueLabel().font(.system(size: 9, design: .monospaced))
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let location) = phase,
                                  let date: Date = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].origin.x) else {
                                hovered = nil
                                return
                            }
                            hovered = shown.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
                        }
                }
            }
            .frame(height: 150)
            .overlay {
                if shown.isEmpty {
                    Text("No generation measured in the last \(range.rawValue)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Generation speed over the last \(range.rawValue)")
            .accessibilityValue(summary(shown))
        }
    }

    private func singles(_ shown: [InferenceReading]) -> [InferenceReading] {
        Dictionary(grouping: shown, by: \.request).values.compactMap { $0.count == 1 ? $0[0] : nil }
    }

    private func summary(_ shown: [InferenceReading]) -> String {
        let speeds = shown.map(\.tokensPerSecond)
        guard let lowest = speeds.min(), let highest = speeds.max() else { return "No measurements" }
        return "\(shown.count) readings from \(formatTokenRate(lowest)) to \(formatTokenRate(highest)) tokens per second"
    }
}

func formatTokenRate(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(value < 100 ? 1 : 0)))
}
