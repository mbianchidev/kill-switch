import AppKit
import Charts
import SwiftUI
import SystemMetricsCore
import os

/// Reads up to 30 days of PowerLog battery history when the Battery page opens or on request.
@MainActor
final class BatteryHistoryMonitor: ObservableObject {
    static let shared = BatteryHistoryMonitor()
    /// Automatic reads are at least this far apart; Refresh always reads.
    static let minimumAutomaticInterval: TimeInterval = 300

    @Published var range: BatteryHistoryRange = .day {
        didSet { recompute() }
    }
    @Published private(set) var history: BatteryHistory?
    @Published private(set) var data: PowerLogData?
    @Published private(set) var error: PowerLogError?
    @Published private(set) var isLoading = false
    @Published private(set) var loadedAt: Date?
    private let reader: PowerLogReader
    private let queue = DispatchQueue(label: "killswitch.battery-history", qos: .utility)
    private let logger = Logger(subsystem: "com.killswitch.app", category: "battery-history")

    init(reader: PowerLogReader = PowerLogReader()) {
        self.reader = reader
    }

    func loadIfStale() {
        if let loadedAt, Date().timeIntervalSince(loadedAt) < Self.minimumAutomaticInterval { return }
        refresh()
    }

    func refresh() {
        guard !isLoading else { return }
        isLoading = true
        let reader = reader
        let since = Date().addingTimeInterval(-BatteryHistoryRange.month.duration - BatteryHistoryAnalyzer.maximumGap)
        queue.async { [weak self] in
            let result = Result { try reader.read(since: since) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isLoading = false
                self.loadedAt = Date()
                switch result {
                case .success(let data):
                    self.data = data
                    self.error = nil
                    for warning in data.warnings { self.logger.notice("\(warning, privacy: .public)") }
                case .failure(let error):
                    let powerLogError = error as? PowerLogError ?? .unreadable(error.localizedDescription)
                    self.error = powerLogError
                    self.logger.error("\(powerLogError.localizedDescription, privacy: .public)")
                }
                self.recompute()
            }
        }
    }

    private func recompute() {
        guard let data else {
            history = nil
            return
        }
        history = BatteryHistoryAnalyzer.analyze(samples: data.samples, screen: data.screen, range: range, now: loadedAt ?? Date())
    }

    func openFullDiskAccessSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        ]
        if !candidates.compactMap(URL.init(string:)).contains(where: { NSWorkspace.shared.open($0) }) {
            logger.error("Could not open Full Disk Access settings.")
        }
    }

#if KILLSWITCH_PERFORMANCE_PROBE
    func publishPerformanceFixture(now: Date = Date()) {
        let samples = (0..<288).map { step -> BatterySample in
            let date = now.addingTimeInterval(Double(step - 288) * 300)
            let plugged = step < 120 || step > 200
            return BatterySample(date: date, level: plugged ? min(100, 40 + Double(step) * 0.5) : max(20, 100 - Double(step - 120)),
                                 isCharging: plugged, isExternalPower: plugged, temperatureCelsius: 30)
        }
        data = PowerLogData(samples: samples, screen: [ScreenStateSample(date: now.addingTimeInterval(-7_200), isOn: true)],
                            source: "Synthetic PowerLog", warnings: [])
        loadedAt = now
        recompute()
    }
#endif
}

private struct BucketValue: Identifiable {
    var id: Date { start }
    let start: Date
    let value: Double
}

struct BatteryHistorySection: View {
    @ObservedObject var monitor: BatteryHistoryMonitor
    @Environment(\.allowsLiveOperations) private var allowsOperations

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Battery history", systemImage: "chart.xyaxis.line")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.accent)
                Spacer()
                if monitor.isLoading { ProgressView().controlSize(.small) }
                Picker("Range", selection: $monitor.range) {
                    ForEach(BatteryHistoryRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(monitor.isLoading || !allowsOperations)
                    .accessibilityLabel("Read battery history again")
            }
            if let error = monitor.error {
                NoticeBanner(message: error.localizedDescription)
                if error.needsFullDiskAccess {
                    Button("Open Full Disk Access settings") { monitor.openFullDiskAccessSettings() }
                        .controlSize(.small)
                }
            }
            if let history = monitor.history {
                content(history)
            } else if monitor.error == nil {
                Text(monitor.isLoading ? "Reading PowerLog…" : "Battery history has not been read yet.")
                    .foregroundColor(.secondary)
            }
        }
        .onAppear { if allowsOperations { monitor.loadIfStale() } }
    }

    @ViewBuilder
    private func content(_ history: BatteryHistory) -> some View {
        if history.points.isEmpty {
            Text("PowerLog has no battery samples for the last \(history.range.rawValue). Macs without an internal battery usually log none.")
                .foregroundColor(.secondary)
        } else {
            chargeCard(history)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                barCard("Time near full", icon: "battery.100", unit: "hours", color: Theme.energy, history: history,
                        caption: "Hours at or above \(Int(BatteryHistoryAnalyzer.nearFullLevel))% charge. Optimized charging can shorten this.") {
                    $0.nearFullHours
                }
                barCard("Drain on battery", icon: "battery.25", unit: "% per hour", color: Theme.cpuSystem, history: history,
                        caption: history.summary.averageDrainPerHour.map {
                            String(format: "Average %.1f%% per hour over %@ on battery.", $0, hours(history.summary.onBatteryHours))
                        } ?? "No time on battery was logged in this range.") {
                    $0.drainPerHour
                }
                sessionsCard(history)
                if history.hasScreenData {
                    barCard("Screen on", icon: "display", unit: "hours", color: Theme.cpuUser, history: history,
                            caption: history.summary.screenOnHours.map { "\(hours($0)) with the display on." } ?? " ") {
                        $0.screenOnHours
                    }
                }
                if history.hasTemperatureData {
                    barCard("Battery temperature", icon: "thermometer.medium", unit: "°C", color: Theme.memory, history: history,
                            caption: "Average battery temperature logged in each period.") {
                        $0.averageTemperatureCelsius
                    }
                }
            }
        }
        if let data = monitor.data {
            ForEach(data.warnings, id: \.self) { warning in
                Label(warning, systemImage: "info.circle").font(.system(size: 11)).foregroundColor(.secondary)
            }
            Text("Read \(monitor.loadedAt?.formatted(date: .omitted, time: .shortened) ?? "") from \(data.source). KillSwitch copies PowerLog to a private temporary folder, reads it there, and deletes the copy; nothing is changed or stored. Gaps are periods when the Mac was asleep or off and macOS logged nothing.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func chargeCard(_ history: BatteryHistory) -> some View {
        let summary = history.summary
        return card("Charge level", icon: "battery.75") {
            Chart(history.points) { point in
                LineMark(
                    x: .value("Time", point.date), y: .value("Charge", point.level),
                    series: .value("Segment", point.segment)
                )
                .foregroundStyle(Theme.memory)
                .interpolationMethod(.linear)
            }
            .chartXScale(domain: history.start...history.end)
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                AxisGridLine()
                AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
            } }
            .frame(height: 160)
            .accessibilityLabel("Battery charge over the last \(history.range.rawValue)")
            HStack(spacing: 18) {
                stat("Average", summary.averageLevel.map { String(format: "%.0f%%", $0) })
                stat("Lowest", summary.lowestLevel.map { String(format: "%.0f%%", $0) })
                stat("On battery", hours(summary.onBatteryHours))
                stat("On power", hours(summary.onPowerHours))
                stat("Charging sessions", "\(summary.sessionCount)")
            }
        }
    }

    private func sessionsCard(_ history: BatteryHistory) -> some View {
        let summary = history.summary
        return card("Charging sessions", icon: "powerplug") {
            if history.sessions.isEmpty {
                Text("No plugged-in sessions were logged in this range.").foregroundColor(.secondary)
            } else {
                Text("\(history.sessions.count) session(s)" + (summary.typicalPlugInLevel.map { level in
                    String(format: ", typically plugged in at %.0f%%", level)
                        + (summary.typicalUnplugLevel.map { String(format: " and unplugged at %.0f%%", $0) } ?? "")
                } ?? ""))
                .font(.system(size: 12))
                ForEach(history.sessions.suffix(5).reversed()) { session in
                    HStack {
                        Text(session.start.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 11, design: .monospaced))
                        Spacer()
                        Text(String(format: "%.0f%% → %.0f%%", session.startLevel, session.endLevel))
                            .font(.system(size: 11, design: .monospaced))
                        Text(hours(session.duration / 3_600)).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private func barCard(
        _ title: String, icon: String, unit: String, color: Color, history: BatteryHistory, caption: String,
        value: @escaping (BatteryHistoryBucket) -> Double?
    ) -> some View {
        let unitComponent: Calendar.Component = history.range == .day ? .hour : .day
        let bars = history.buckets.compactMap { bucket in value(bucket).map { BucketValue(start: bucket.start, value: $0) } }
        return card(title, icon: icon) {
            if bars.isEmpty {
                Text("Nothing was logged in this range.").foregroundColor(.secondary).frame(height: 110)
            } else {
                Chart(bars) { bar in
                    BarMark(x: .value("Period", bar.start, unit: unitComponent), y: .value(unit, bar.value))
                        .foregroundStyle(color)
                }
                .chartXScale(domain: history.start...history.end)
                .frame(height: 110)
                .accessibilityLabel("\(title) in \(unit)")
            }
            Text(caption).font(.system(size: 10)).foregroundColor(.secondary)
        }
    }

    private func stat(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundColor(.secondary)
            Text(value ?? "N/A").font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func card<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
    }

    private func hours(_ value: Double) -> String {
        let minutes = Int((value * 60).rounded())
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }
}
