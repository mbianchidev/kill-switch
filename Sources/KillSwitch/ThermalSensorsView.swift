import SwiftUI
import SystemMetricsCore
import os

/// Reads temperature sensors and fan speeds every few seconds, only while the Thermal page is visible.
@MainActor
final class ThermalSensorMonitor: ObservableObject {
    static let shared = ThermalSensorMonitor()
    static let interval: TimeInterval = 5

    @Published private(set) var snapshot: ThermalSensorSnapshot?
    @Published private(set) var isReading = false
    private var clients: Set<UUID> = []
    private var timer: Timer?
    private let read: @Sendable () -> ThermalSensorSnapshot
    private let queue = DispatchQueue(label: "killswitch.thermal-sensors", qos: .utility)
    private let logger = Logger(subsystem: "com.killswitch.app", category: "thermal-sensors")

    init(read: @escaping @Sendable () -> ThermalSensorSnapshot = { ThermalSensorReader.read() }) {
        self.read = read
    }

    func setActive(_ active: Bool, client: UUID) {
        if active { clients.insert(client) } else { clients.remove(client) }
        if clients.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            refresh()
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.refresh() }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func refresh() {
        guard !clients.isEmpty, !isReading else { return }
        isReading = true
        let read = read
        queue.async { [weak self] in
            let snapshot = read()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isReading = false
                // A read finishing after the page closed is still accurate for its timestamp.
                if let error = snapshot.sensorError, self.snapshot?.sensorError != error {
                    self.logger.error("Thermal sensors: \(error, privacy: .public)")
                }
                if let error = snapshot.fanError, self.snapshot?.fanError != error {
                    self.logger.error("Fans: \(error, privacy: .public)")
                }
                self.snapshot = snapshot
            }
        }
    }

#if KILLSWITCH_PERFORMANCE_PROBE
    func publishPerformanceFixture() {
        snapshot = ThermalSensorSnapshot(
            date: Date(),
            sensors: ThermalSensorDecoding.normalized([("Synthetic die 1", 41.5), ("Synthetic die 2", 38), ("Synthetic NAND", 29)]),
            fans: [FanReading(index: 0, rpm: 1_700, minimumRPM: 1_000, maximumRPM: 4_900)],
            sensorError: nil, fanError: nil
        )
    }
#endif
}

private struct ThermalSensorSampling: ViewModifier {
    let monitor: ThermalSensorMonitor
    @State private var client = UUID()
    @Environment(\.isKillSwitchWindowVisible) private var visible
    @Environment(\.allowsLiveOperations) private var allowsOperations

    private var active: Bool { visible && allowsOperations }

    func body(content: Content) -> some View {
        content
            .onAppear { monitor.setActive(active, client: client) }
            .onChange(of: active) { active in monitor.setActive(active, client: client) }
            .onDisappear { monitor.setActive(false, client: client) }
    }
}

/// Headline temperatures, fan speeds, and every sensor as a horizontal bar.
struct ThermalSensorsSection: View {
    @ObservedObject var monitor: ThermalSensorMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            summary
            fansCard
            sensorsCard
        }
        .modifier(ThermalSensorSampling(monitor: monitor))
    }

    private var summary: some View {
        let snapshot = monitor.snapshot
        return HStack(alignment: .top, spacing: 12) {
            metric("Hottest", value: snapshot?.hottest.map { celsius($0.celsius) }, detail: snapshot?.hottest?.name,
                   icon: "flame", color: snapshot?.hottest.map { color(for: $0.celsius) } ?? .secondary)
            metric("Average", value: snapshot?.averageCelsius.map(celsius),
                   detail: snapshot.map { "\($0.sensors.count) sensors" }, icon: "thermometer.medium", color: Theme.accent)
            metric("Fans", value: fanSummary(snapshot), detail: snapshot.map { $0.fans.isEmpty ? "None reported" : "\($0.fans.count) fan(s)" },
                   icon: "fanblades", color: Theme.cpuUser)
        }
    }

    private func fanSummary(_ snapshot: ThermalSensorSnapshot?) -> String? {
        guard let snapshot else { return nil }
        let speeds = snapshot.fans.compactMap(\.rpm)
        guard !speeds.isEmpty else { return snapshot.fans.isEmpty && snapshot.fanError == nil ? "No fans" : nil }
        return speeds.map(rpm).joined(separator: " / ")
    }

    private func metric(_ title: String, value: String?, detail: String?, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
                .font(.system(size: 11))
                .foregroundColor(color)
            Text(value ?? (monitor.snapshot == nil ? "Reading…" : "Unavailable"))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(detail ?? " ")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
        .accessibilityElement(children: .combine)
    }

    private var fansCard: some View {
        card("Fans", icon: "fanblades") {
            if let snapshot = monitor.snapshot {
                if let error = snapshot.fanError {
                    Label("Fan speeds are unavailable: \(error)", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .textSelection(.enabled)
                } else if snapshot.fans.isEmpty {
                    Text("This Mac does not report any fans.").foregroundColor(.secondary)
                }
                ForEach(snapshot.fans) { fan in
                    HStack(spacing: 10) {
                        Text(fan.name).font(.system(size: 12)).frame(width: 110, alignment: .leading)
                        bar(fan.fraction ?? 0, color: Theme.cpuUser)
                        Text(fan.rpm.map(rpm) ?? "Unavailable")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 90, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(fan.name)
                    .accessibilityValue(fan.rpm.map(rpm) ?? "Unavailable")
                    .help(fan.maximumRPM.map { "Reported range \(fan.minimumRPM.map(rpm) ?? "?")–\(rpm($0))" } ?? "No maximum speed reported")
                }
                Text("Read from the System Management Controller. Bars are relative to each fan's reported maximum speed.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                Text("Reading fan speeds…").foregroundColor(.secondary)
            }
        }
    }

    private var sensorsCard: some View {
        card("Sensors", icon: "thermometer.variable.and.figure") {
            if let snapshot = monitor.snapshot {
                if let error = snapshot.sensorError {
                    Label("Temperatures are unavailable: \(error)", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .textSelection(.enabled)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible(), spacing: 24)], alignment: .leading, spacing: 6) {
                    ForEach(snapshot.sensors) { sensor in
                        HStack(spacing: 8) {
                            Text(sensor.name)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(width: 150, alignment: .leading)
                                .help(sensor.name)
                            bar(ThermalSensorDecoding.barFraction(sensor.celsius), color: color(for: sensor.celsius))
                            Text(celsius(sensor.celsius))
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 64, alignment: .trailing)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(sensor.name)
                        .accessibilityValue(celsius(sensor.celsius))
                    }
                }
                Text("Updated \(snapshot.date.formatted(date: .omitted, time: .standard)) and every \(Int(ThermalSensorMonitor.interval)) seconds while this page is open. Sensor names are macOS's own labels; bars span 0–\(Int(ThermalSensorDecoding.barMaximumCelsius)) °C. Unpopulated sensors are omitted rather than shown as zero.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                Text("Reading temperature sensors…").foregroundColor(.secondary)
            }
        }
    }

    private func bar(_ fraction: Double, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raisedPanel)
                Capsule().fill(color).frame(width: max(4, proxy.size.width * fraction))
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private func card<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
    }

    private func color(for celsius: Double) -> Color {
        switch celsius {
        case ..<60: return Theme.memory
        case ..<80: return Theme.energy
        default: return Theme.cpuSystem
        }
    }
}

private func celsius(_ value: Double) -> String { String(format: "%.1f °C", value) }
private func rpm(_ value: Double) -> String { "\(Int(value.rounded())) rpm" }
