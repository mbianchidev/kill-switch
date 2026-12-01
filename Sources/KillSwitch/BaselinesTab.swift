import AppKit
import BaselineCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import os

/// Captures, stores, imports, exports, and compares machine baselines, plus an optional daily golden comparison.
@MainActor
final class BaselineMonitor: ObservableObject {
    static let shared = BaselineMonitor()
    nonisolated static let freshName = "This Mac, now"

    @Published private(set) var baselines: [Baseline] = []
    @Published private(set) var settings = BaselineSettings()
    @Published private(set) var report: BaselineDriftReport?
    @Published private(set) var dailyReport: BaselineDriftReport?
    /// The latest unsaved capture used for a fresh comparison.
    @Published private(set) var fresh: Baseline?
    @Published private(set) var isWorking = false
    @Published private(set) var workDescription: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var libraryWarnings: [String] = []
    @Published private(set) var dailyDriftAcknowledged = true
    @Published var baseID: UUID?
    /// Nil compares with a fresh capture of this Mac.
    @Published var againstID: UUID?

    private let library: BaselineLibrary
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "killswitch.baselines", qos: .utility)
    private let logger = Logger(subsystem: "com.killswitch.app", category: "baselines")
    private var timer: Timer?
    private var loaded = false
    private static let acknowledgedKey = "BaselineDailyDriftAcknowledged"

    init(
        library: BaselineLibrary = BaselineLibrary(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/KillSwitch/Baselines", isDirectory: true)),
        defaults: UserDefaults = .standard
    ) {
        self.library = library
        self.defaults = defaults
    }

    var golden: Baseline? { settings.goldenID.flatMap { id in baselines.first { $0.id == id } } }

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        reload()
    }

    func reload(then completion: (@MainActor () -> Void)? = nil) {
        let library = library
        queue.async { [weak self] in
            let listed = Result { try library.list() }
            let settings = Result { try library.loadSettings() }
            let daily = Result { try library.loadDailyReport() }
            DispatchQueue.main.async {
                guard let self else { return }
                var warnings: [String] = []
                switch listed {
                case .success(let value):
                    self.baselines = value.baselines
                    warnings += value.failures.map { "A saved baseline could not be read: \($0)" }
                case .failure(let error): warnings.append("Saved baselines could not be listed: \(error.localizedDescription)")
                }
                switch settings {
                case .success(let value): self.settings = value
                case .failure(let error): warnings.append("Baseline settings could not be read: \(error.localizedDescription)")
                }
                if case .success(let value) = daily {
                    self.dailyReport = value
                    let acknowledged = self.defaults.object(forKey: Self.acknowledgedKey) as? Date
                    if let report = value {
                        self.dailyDriftAcknowledged = !report.hasDrift || (acknowledged.map { $0 >= report.generatedAt } ?? false)
                    } else {
                        self.dailyDriftAcknowledged = true
                    }
                }
                self.libraryWarnings = warnings
                if self.baseID == nil || !self.baselines.contains(where: { $0.id == self.baseID }) {
                    self.baseID = self.golden?.id ?? self.baselines.first?.id
                }
                if let againstID = self.againstID, !self.baselines.contains(where: { $0.id == againstID }) { self.againstID = nil }
                completion?()
            }
        }
    }

    func capture(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        run("Capturing \(trimmed.isEmpty ? "baseline" : trimmed)…") { library in
            let baseline = BaselineCollector.capture(name: trimmed.isEmpty ? BaselineMonitor.defaultName() : trimmed)
            try library.save(baseline)
            return { monitor in
                monitor.statusMessage = "Saved baseline \(baseline.name) with \(baseline.itemCount) items."
                monitor.reload { if monitor.baseID == nil { monitor.baseID = baseline.id } }
            }
        }
    }

    /// Saves the last fresh capture as a named baseline.
    func saveFresh(name: String) {
        guard let fresh else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseline = fresh.renamed(trimmed.isEmpty ? BaselineMonitor.defaultName() : trimmed)
        run("Saving \(baseline.name)…") { library in
            try library.save(baseline)
            return { monitor in
                monitor.statusMessage = "Saved baseline \(baseline.name)."
                monitor.reload()
            }
        }
    }

    func compare() {
        guard let baseID, let base = baselines.first(where: { $0.id == baseID }) else {
            errorMessage = "Choose a baseline to compare."
            return
        }
        let against = againstID.flatMap { id in baselines.first { $0.id == id } }
        run(against == nil ? "Capturing this Mac for comparison…" : "Comparing…") { _ in
            let current = against ?? BaselineCollector.capture(name: BaselineMonitor.freshName)
            let report = BaselineComparator.compare(base, against: current)
            return { monitor in
                if against == nil { monitor.fresh = current }
                monitor.report = report
                monitor.statusMessage = nil
            }
        }
    }

    func setGolden(_ id: UUID?) {
        var updated = settings
        updated.goldenID = id
        if id == nil { updated.dailyComparison = false }
        saveSettings(updated)
    }

    func setDailyComparison(_ enabled: Bool) {
        var updated = settings
        updated.dailyComparison = enabled && updated.goldenID != nil
        saveSettings(updated) { monitor in monitor.runDailyIfDue() }
    }

    private func saveSettings(_ updated: BaselineSettings, then completion: (@MainActor (BaselineMonitor) -> Void)? = nil) {
        run(nil) { library in
            try library.save(updated)
            return { monitor in
                monitor.settings = updated
                completion?(monitor)
            }
        }
    }

    func delete(_ id: UUID) {
        run("Deleting…") { library in
            try library.delete(id)
            return { monitor in
                if monitor.settings.goldenID == id { monitor.setGolden(nil) }
                if monitor.report?.base.id == id || monitor.report?.against.id == id { monitor.report = nil }
                monitor.reload()
            }
        }
    }

    func acknowledgeDailyDrift() {
        defaults.set(Date(), forKey: Self.acknowledgedKey)
        dailyDriftAcknowledged = true
    }

    // MARK: Files

    func importBaseline() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a baseline exported from KillSwitch on this or another Mac."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let existing = Set(baselines.map(\.id))
        run("Importing…") { library in
            let data = try Data(contentsOf: url)
            guard data.count <= BaselineCodec.maximumImportBytes else {
                throw BaselineFormatError(message: "The file is too large to be a baseline.")
            }
            let decoded = try BaselineCodec.decode(data)
            let baseline = existing.contains(decoded.id) ? decoded.renamed("\(decoded.name) (imported)") : decoded
            try library.save(baseline)
            return { monitor in
                monitor.statusMessage = "Imported \(baseline.name) from \(baseline.machine.summary.isEmpty ? url.lastPathComponent : baseline.machine.summary)."
                monitor.reload { monitor.againstID = monitor.againstID ?? baseline.id }
            }
        }
    }

    func exportBaseline(_ baseline: Baseline) {
        save(name: "\(Self.fileName(baseline.name)).json", type: .json) { try BaselineCodec.encode(baseline) }
    }

    func exportReport(markdown: Bool) {
        guard let report else { return }
        let name = "KillSwitch drift \(Self.fileName(report.base.name)) vs \(Self.fileName(report.against.name))"
        if markdown {
            save(name: name + ".md", type: UTType(filenameExtension: "md") ?? .plainText) { Data(BaselineCodec.markdown(report).utf8) }
        } else {
            save(name: name + ".json", type: .json) { try BaselineCodec.encode(report) }
        }
    }

    private func save(name: String, type: UTType, data: () throws -> Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data().write(to: url, options: [.atomic])
            statusMessage = "Exported \(url.lastPathComponent)."
            errorMessage = nil
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    // MARK: Schedule

    func startSchedule() {
        loadIfNeeded()
        timer?.invalidate()
        let timer = Timer(timeInterval: 3_600, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.runDailyIfDue() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Give launch-time work a head start before the first capture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.runDailyIfDue() }
    }

    func stopSchedule() {
        timer?.invalidate()
        timer = nil
    }

    func runDailyIfDue() {
        guard !isWorking, settings.isDailyComparisonDue(now: Date()), let golden else { return }
        let previous = settings
        run("Running the daily golden comparison…") { library in
            let current = BaselineCollector.capture(name: BaselineMonitor.freshName)
            let report = BaselineComparator.compare(golden, against: current)
            try library.saveDailyReport(report)
            var updated = previous
            updated.lastDailyRun = report.generatedAt
            try library.save(updated)
            return { monitor in
                monitor.settings = updated
                monitor.dailyReport = report
                monitor.dailyDriftAcknowledged = !report.hasDrift
                if report.hasDrift {
                    monitor.logger.notice("Daily baseline comparison found \(report.drift.count) difference(s) from \(golden.name, privacy: .public).")
                }
            }
        }
    }

    func showDailyReport() {
        guard let dailyReport else { return }
        report = dailyReport
        baseID = dailyReport.base.id
        againstID = nil
    }

    // MARK: Work queue

    private func run(
        _ description: String?,
        _ work: @escaping @Sendable (BaselineLibrary) throws -> (@MainActor (BaselineMonitor) -> Void)
    ) {
        guard !isWorking else { return }
        isWorking = true
        workDescription = description
        errorMessage = nil
        let library = library
        queue.async { [weak self] in
            let result = Result { try work(library) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isWorking = false
                self.workDescription = nil
                switch result {
                case .success(let apply): apply(self)
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                    self.logger.error("Baselines: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    nonisolated static func defaultName(date: Date = Date()) -> String {
        "Baseline \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    nonisolated static func fileName(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\\\0")).joined(separator: "-")
        return cleaned.isEmpty ? "baseline" : cleaned
    }

#if KILLSWITCH_PERFORMANCE_PROBE
    func publishPerformanceFixture() {
        let machine = BaselineMachine(computerName: "Synthetic Mac", model: "Synthetic1,1", operatingSystem: "99.0")
        let base = Baseline(name: "Synthetic golden", createdAt: Date(timeIntervalSinceNow: -86_400), machine: machine, sections: [
            BaselineSection(section: .startup, items: [BaselineItem(key: "Launch agents · My account · com.example.synthetic", value: "Enabled")])
        ])
        let current = Baseline(name: BaselineMonitor.freshName, createdAt: Date(), machine: machine, sections: [
            BaselineSection(section: .startup, items: [BaselineItem(key: "Launch agents · My account · com.example.synthetic", value: "Disabled")])
        ])
        baselines = [base]
        baseID = base.id
        settings = BaselineSettings(goldenID: base.id, dailyComparison: true, lastDailyRun: Date())
        report = BaselineComparator.compare(base, against: current)
        loaded = true
    }
#endif
}

struct BaselinesTab: View {
    @ObservedObject var monitor: BaselineMonitor
    @Environment(\.isKillSwitchPageVisible) private var pageVisible
    @Environment(\.allowsLiveOperations) private var allowsOperations
    @State private var newName = ""
    @State private var pendingDeletion: Baseline?
    @State private var expanded: Set<BaselineSectionID> = []

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(page: .baselines, subtitle: "Capture this Mac's configuration, compare stored or fresh state, and export drift reports.") {
                if monitor.isWorking {
                    ProgressView().controlSize(.small)
                    Text(monitor.workDescription ?? "").font(.system(size: 11)).foregroundColor(.secondary)
                }
                Button("Import…") { monitor.importBaseline() }
                    .disabled(monitor.isWorking || !allowsOperations)
                    .help("Import a baseline JSON exported from another Mac")
            }
            Divider()
            if pageVisible {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let error = monitor.errorMessage { NoticeBanner(message: error) }
                        if let status = monitor.statusMessage {
                            NoticeBanner(message: status, systemImage: "checkmark.circle.fill", color: .green)
                        }
                        ForEach(monitor.libraryWarnings, id: \.self) { NoticeBanner(message: $0) }
                        compareCard
                        if let report = monitor.report { reportCard(report) }
                        goldenCard
                        libraryCard
                        Text("Baselines include the security posture, startup items, persistence files, system extensions, listening ports, applications, Homebrew packages, and macOS and firmware versions. Home folder paths are written as ~; serial numbers and hardware UUIDs are never captured. Baselines are stored privately in ~/Library/Application Support/KillSwitch/Baselines and leave this Mac only when you export them.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(16)
                }
            }
        }
        .background(Theme.background)
        .onAppear { monitor.loadIfNeeded() }
        .alert("Delete baseline?", isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
               presenting: pendingDeletion) { baseline in
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
            Button("Delete", role: .destructive) {
                monitor.delete(baseline.id)
                pendingDeletion = nil
            }
        } message: { baseline in
            Text("\(baseline.name) will be permanently deleted from this Mac. Exported copies are not affected.")
        }
    }

    private var compareCard: some View {
        card("Compare", icon: "arrow.left.arrow.right") {
            if monitor.baselines.isEmpty {
                Text("Capture a baseline first. Later, compare it with this Mac's current state or with a baseline imported from another Mac.")
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 12) {
                Picker("Baseline", selection: $monitor.baseID) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(monitor.baselines) { baseline in
                        Text(label(baseline)).tag(UUID?.some(baseline.id))
                    }
                }
                .frame(maxWidth: 320)
                Image(systemName: "arrow.right").foregroundColor(.secondary).accessibilityHidden(true)
                Picker("Against", selection: $monitor.againstID) {
                    Text("This Mac, now (fresh)").tag(UUID?.none)
                    ForEach(monitor.baselines.filter { $0.id != monitor.baseID }) { baseline in
                        Text(label(baseline)).tag(UUID?.some(baseline.id))
                    }
                }
                .frame(maxWidth: 320)
                Button("Compare") { monitor.compare() }
                    .buttonStyle(.borderedProminent)
                    .disabled(monitor.baseID == nil || monitor.isWorking || !allowsOperations)
            }
            HStack(spacing: 8) {
                TextField("Baseline name (optional)", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Button("Capture baseline") {
                    monitor.capture(name: newName)
                    newName = ""
                }
                .disabled(monitor.isWorking || !allowsOperations)
                .help("Inventory this Mac now and save it as a baseline")
                if monitor.fresh != nil {
                    Button("Save last fresh capture") {
                        monitor.saveFresh(name: newName)
                        newName = ""
                    }
                    .disabled(monitor.isWorking)
                }
            }
            .controlSize(.small)
        }
    }

    private func reportCard(_ report: BaselineDriftReport) -> some View {
        card("Drift report", icon: "doc.text.magnifyingglass") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(report.base.name) → \(report.against.name)").font(.system(size: 12, weight: .semibold))
                    Text("\(report.base.createdAt.formatted(date: .abbreviated, time: .shortened)) → \(report.against.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
                Spacer()
                Button("JSON report") { monitor.exportReport(markdown: false) }
                Button("Markdown report") { monitor.exportReport(markdown: true) }
            }
            .controlSize(.small)
            HStack(spacing: 10) {
                tile("Added", report.count(.added), .green)
                tile("Removed", report.count(.removed), .red)
                tile("Changed", report.count(.changed), .orange)
                tile("Not compared", report.notCompared, .secondary)
            }
            if !report.hasDrift {
                Label("No drift in the compared sections.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundColor(.green)
            }
            ForEach(report.sections) { section in sectionRow(section) }
        }
    }

    private func sectionRow(_ section: BaselineSectionReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if expanded.contains(section.section) { expanded.remove(section.section) } else { expanded.insert(section.section) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded.contains(section.section) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9)).frame(width: 10)
                    Text(section.section.title).font(.system(size: 12, weight: .medium))
                    Spacer()
                    if section.compared {
                        if section.drift.isEmpty {
                            StatusBadge(title: "No drift", color: .green)
                        } else {
                            ForEach(BaselineDriftKind.allCases, id: \.self) { kind in
                                if section.count(kind) > 0 {
                                    StatusBadge(title: "\(section.count(kind)) \(kind.rawValue.lowercased())", color: color(kind))
                                }
                            }
                        }
                        Text("\(section.unchanged) unchanged").font(.system(size: 10)).foregroundColor(.secondary)
                    } else {
                        StatusBadge(title: "Not compared", color: .secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(section.section.title) details")
            if expanded.contains(section.section) {
                if let reason = section.reason {
                    Text(reason).font(.system(size: 11)).foregroundColor(.secondary).textSelection(.enabled)
                }
                ForEach(section.drift) { drift in
                    HStack(alignment: .top, spacing: 8) {
                        StatusBadge(title: drift.kind.rawValue, color: color(drift.kind))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(drift.key).font(.system(size: 11, weight: .medium)).textSelection(.enabled)
                            Text(change(drift)).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.leading, 18)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var goldenCard: some View {
        card("Golden baseline", icon: "star") {
            HStack(spacing: 12) {
                Picker("Golden baseline", selection: Binding(get: { monitor.settings.goldenID }, set: { monitor.setGolden($0) })) {
                    Text("None").tag(UUID?.none)
                    ForEach(monitor.baselines) { Text(label($0)).tag(UUID?.some($0.id)) }
                }
                .frame(maxWidth: 360)
                Toggle("Compare daily", isOn: Binding(get: { monitor.settings.dailyComparison }, set: { monitor.setDailyComparison($0) }))
                    .disabled(monitor.settings.goldenID == nil || monitor.isWorking || !allowsOperations)
                    .help("While KillSwitch is open, capture this Mac once a day and compare it with the golden baseline")
            }
            if let daily = monitor.dailyReport {
                HStack {
                    Text("Last daily comparison \(daily.generatedAt.formatted(date: .abbreviated, time: .shortened)): "
                         + (daily.hasDrift ? "\(daily.drift.count) difference(s) from \(daily.base.name)" : "no drift"))
                        .font(.system(size: 11))
                        .foregroundColor(daily.hasDrift ? .orange : .green)
                    Spacer()
                    Button("Show report") {
                        monitor.showDailyReport()
                        monitor.acknowledgeDailyDrift()
                    }
                    .controlSize(.small)
                }
            } else if monitor.settings.dailyComparison {
                Text("The first daily comparison runs shortly; results appear here.").font(.system(size: 11)).foregroundColor(.secondary)
            }
        }
    }

    private var libraryCard: some View {
        card("Saved baselines", icon: "square.stack.3d.up") {
            if monitor.baselines.isEmpty {
                Text("No baselines saved yet.").foregroundColor(.secondary)
            }
            ForEach(monitor.baselines) { baseline in
                HStack(spacing: 10) {
                    if monitor.settings.goldenID == baseline.id {
                        Image(systemName: "star.fill").foregroundColor(Theme.energy).help("Golden baseline")
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(baseline.name).font(.system(size: 12, weight: .medium))
                        Text("\(baseline.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(baseline.itemCount) items · \(baseline.machine.summary)")
                            .font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("Export JSON") { monitor.exportBaseline(baseline) }
                    Button { pendingDeletion = baseline } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Delete this baseline")
                        .accessibilityLabel("Delete \(baseline.name)")
                }
                .controlSize(.small)
                Divider()
            }
        }
    }

    private func label(_ baseline: Baseline) -> String {
        "\(baseline.name) (\(baseline.createdAt.formatted(date: .abbreviated, time: .shortened)))"
    }

    private func change(_ drift: BaselineDrift) -> String {
        switch drift.kind {
        case .added: return "now: \(drift.currentValue ?? "")"
        case .removed: return "was: \(drift.baselineValue ?? "")"
        case .changed: return "\(drift.baselineValue ?? "") → \(drift.currentValue ?? "")"
        }
    }

    private func color(_ kind: BaselineDriftKind) -> Color {
        switch kind {
        case .added: return .green
        case .removed: return .red
        case .changed: return .orange
        }
    }

    private func tile(_ title: String, _ value: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundColor(color)
            Text("\(value)").font(.system(size: 20, weight: .semibold, design: .rounded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.1)))
        .accessibilityElement(children: .combine)
    }

    private func card<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
    }
}

struct BaselineDriftBanner: View {
    @ObservedObject var monitor: BaselineMonitor
    let review: () -> Void

    var body: some View {
        if let daily = monitor.dailyReport, daily.hasDrift, !monitor.dailyDriftAcknowledged {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill").foregroundColor(.orange).accessibilityHidden(true)
                Text("Daily baseline check: \(daily.drift.count) difference(s) from \(daily.base.name)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer()
                Button("Review") {
                    monitor.showDailyReport()
                    monitor.acknowledgeDailyDrift()
                    review()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button { monitor.acknowledgeDailyDrift() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundColor(.white.opacity(0.6))
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss baseline drift alert")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.18))
        }
    }
}
