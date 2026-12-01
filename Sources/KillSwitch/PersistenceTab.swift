import AppKit
import Foundation
import StartupCore
import SwiftUI
import os

/// Watches persistence locations while KillSwitch runs and records what was added, removed, or modified.
@MainActor
final class PersistenceMonitor: ObservableObject {
    static let shared = PersistenceMonitor()
    static let scanInterval: TimeInterval = 15 * 60
    static let debounce: TimeInterval = 3

    @Published private(set) var events: [PersistenceEvent] = []
    @Published private(set) var inventory: PersistenceInventory?
    @Published private(set) var enrichments: [String: PersistenceEnrichment] = [:]
    @Published private(set) var isScanning = false
    @Published private(set) var isVerifying = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage: String?

    var unacknowledged: [PersistenceEvent] { events.filter { !$0.acknowledged } }
    var watchedLocations: [PersistenceLocation] { scanner.locations }

    private let scanner: PersistenceScanner
    private let enricher: PersistenceEnricher
    private let engine: PersistenceEngine
    private let queue = DispatchQueue(label: "killswitch.persistence", qos: .utility)
    private let logger = Logger(subsystem: "com.killswitch.app", category: "persistence")
    private var sources: [DispatchSourceFileSystemObject] = []
    private var timer: Timer?
    private var pendingScan: DispatchWorkItem?
    private var started = false

    init(
        scanner: PersistenceScanner = PersistenceScanner(),
        enricher: PersistenceEnricher = PersistenceEnricher(),
        store: PersistenceStore = PersistenceStore(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/KillSwitch/Persistence", isDirectory: true))
    ) {
        self.scanner = scanner
        self.enricher = enricher
        engine = PersistenceEngine(scanner: scanner, enricher: enricher, store: store)
    }

    func start() {
        guard !started else { return }
        started = true
        scan()
        installWatchers()
        let timer = Timer(timeInterval: Self.scanInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.scan() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        started = false
        timer?.invalidate()
        timer = nil
        pendingScan?.cancel()
        pendingScan = nil
        sources.forEach { $0.cancel() }
        sources = []
    }

    /// Loads saved state on first use, then compares a fresh inventory with the saved one.
    func scan() {
        guard !isScanning else { return }
        isScanning = true
        let engine = engine
        queue.async { [weak self] in
            let result = engine.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isScanning = false
                self.publish(result)
            }
        }
    }

    private func publish(_ result: PersistenceScanResult) {
        inventory = result.inventory
        events = result.events
        errorMessage = result.error
        if let error = result.error { logger.error("\(error, privacy: .public)") }
        if result.initial {
            statusMessage = "Recorded the first inventory of \(result.inventory?.records.count ?? 0) items. Later changes will be listed here."
        } else if result.newEvents > 0 {
            statusMessage = "\(result.newEvents) new change(s) detected."
            logger.notice("Persistence watch detected \(result.newEvents) change(s).")
        } else {
            statusMessage = nil
        }
    }

    func acknowledgeAll() {
        updateEvents { events in for index in events.indices { events[index].acknowledged = true } }
    }

    func acknowledge(_ id: UUID) {
        updateEvents { events in
            if let index = events.firstIndex(where: { $0.id == id }) { events[index].acknowledged = true }
        }
    }

    func clearHistory() {
        updateEvents { $0.removeAll() }
    }

    private func updateEvents(_ change: @escaping @Sendable (inout [PersistenceEvent]) -> Void) {
        let engine = engine
        queue.async { [weak self] in
            let (events, error) = engine.mutateEvents(change)
            DispatchQueue.main.async {
                guard let self else { return }
                self.events = events
                if let error { self.errorMessage = error }
            }
        }
    }

    /// Checks code signatures, notarization, quarantine, and location for every current item.
    func verifyAll() {
        guard !isVerifying, let records = inventory?.records.values else { return }
        isVerifying = true
        let enricher = enricher
        let list = Array(records)
        queue.async { [weak self] in
            var collected: [String: PersistenceEnrichment] = [:]
            for record in list { collected[record.path] = enricher.enrich(record) }
            let result = collected
            DispatchQueue.main.async {
                self?.enrichments = result
                self?.isVerifying = false
            }
        }
    }

    private func installWatchers() {
        for location in scanner.locations {
            let descriptor = open(location.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link], queue: .main
            )
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.scheduleScan() }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources.append(source)
        }
    }

    private func scheduleScan() {
        pendingScan?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.scan() }
        }
        pendingScan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce, execute: work)
    }

#if KILLSWITCH_PERFORMANCE_PROBE
    func publishPerformanceFixture() {
        let record = PersistenceFileRecord(
            path: "/Library/LaunchAgents/com.example.synthetic.plist", kind: .launchAgent, isDirectory: false,
            isSymbolicLink: false, size: 512, modified: Date(), owner: 0, permissions: 0o644, fingerprint: "synthetic",
            program: "/Users/Shared/.synthetic/agent", arguments: [], label: "com.example.synthetic"
        )
        let enrichment = PersistenceEnrichment(
            assessedPath: "/Users/Shared/.synthetic/agent", exists: true,
            signature: CodeSignatureSummary(status: .unsigned, identifier: nil, teamID: nil, authority: nil, isApple: false,
                                            notarization: .notNotarized, message: nil),
            quarantine: QuarantineInfo.parse("0083;65a1b2c3;Synthetic Browser;"),
            location: LocationAssessment.assess("/Users/Shared/.synthetic/agent", home: "/Users/synthetic"), interpreter: nil
        )
        inventory = PersistenceInventory(date: Date(), records: [record.path: record], unreadable: [:])
        events = [PersistenceEvent(date: Date(), change: .added, path: record.path, kind: .launchAgent,
                                   previous: nil, current: record, enrichment: enrichment)]
    }
#endif
}

struct PersistenceScanResult: Sendable {
    let inventory: PersistenceInventory?
    let events: [PersistenceEvent]
    let newEvents: Int
    let error: String?
    let initial: Bool
}

/// Owns the saved inventory and change log; used only on the monitor's serial queue.
final class PersistenceEngine: @unchecked Sendable {
    private let scanner: PersistenceScanner
    private let enricher: PersistenceEnricher
    private let store: PersistenceStore
    private var inventory: PersistenceInventory?
    private var events: [PersistenceEvent] = []
    private var loaded = false

    init(scanner: PersistenceScanner, enricher: PersistenceEnricher, store: PersistenceStore) {
        self.scanner = scanner
        self.enricher = enricher
        self.store = store
    }

    func scan() -> PersistenceScanResult {
        var errors: [String] = []
        if !loaded {
            loaded = true
            do { inventory = try store.loadInventory() } catch { errors.append("Saved inventory could not be read: \(error.localizedDescription)") }
            do { events = try store.loadEvents() } catch { errors.append("Saved changes could not be read: \(error.localizedDescription)") }
        }
        let current = scanner.scan()
        let initial = inventory == nil
        var created: [PersistenceEvent] = []
        if let previous = inventory {
            for change in PersistenceDiff.changes(from: previous, to: current) {
                created.append(PersistenceEvent(
                    date: current.date, change: change.kind, path: change.path,
                    kind: (change.current ?? change.previous)?.kind ?? .launchAgent,
                    previous: change.previous, current: change.current,
                    enrichment: change.current.map { enricher.enrich($0) }
                ))
            }
        }
        inventory = current
        events = PersistenceStore.trimmed(created + events, now: current.date)
        do {
            try store.save(inventory: current)
            if !created.isEmpty || initial { try store.save(events: events, now: current.date) }
        } catch {
            errors.append("Persistence state could not be saved: \(error.localizedDescription)")
        }
        return PersistenceScanResult(inventory: current, events: events, newEvents: created.count,
                                     error: errors.isEmpty ? nil : errors.joined(separator: "\n"), initial: initial)
    }

    func mutateEvents(_ change: (inout [PersistenceEvent]) -> Void) -> ([PersistenceEvent], String?) {
        change(&events)
        do {
            try store.save(events: events)
            return (events, nil)
        } catch {
            return (events, "Persistence changes could not be saved: \(error.localizedDescription)")
        }
    }
}

struct PersistenceTab: View {
    @ObservedObject var monitor: PersistenceMonitor
    @Environment(\.isKillSwitchPageVisible) private var pageVisible
    @Environment(\.allowsLiveOperations) private var allowsOperations
    @Environment(\.navigatePage) private var navigate
    @State private var showAcknowledged = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(page: .persistence, subtitle: "Detects new, removed, and changed startup and persistence files, with signing, notarization, quarantine, and location.") {
                if monitor.isScanning || monitor.isVerifying { ProgressView().controlSize(.small) }
                Button("Verify signatures") { monitor.verifyAll() }
                    .disabled(monitor.isVerifying || monitor.inventory == nil || !allowsOperations)
                    .help("Check code signatures, notarization, and quarantine for every current item")
                Button { monitor.scan() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(monitor.isScanning || !allowsOperations)
                    .help("Scan persistence locations now")
                    .accessibilityLabel("Scan persistence locations now")
            }
            Divider()
            if pageVisible {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let error = monitor.errorMessage { NoticeBanner(message: error) }
                        if let status = monitor.statusMessage {
                            NoticeBanner(message: status, systemImage: "info.circle.fill", color: Theme.accent)
                        }
                        ForEach((monitor.inventory?.unreadable ?? [:]).sorted(by: { $0.key < $1.key }), id: \.key) { entry in
                            NoticeBanner(message: "\(entry.key) could not be listed: \(entry.value). Changes there are not detected.")
                        }
                        changesCard
                        inventoryCard
                        Text("Watched while KillSwitch is open: folders are monitored for changes and rescanned every \(Int(PersistenceMonitor.scanInterval / 60)) minutes. Files are fingerprinted with SHA-256; nothing is changed, moved, or uploaded. The inventory and change log are stored privately in ~/Library/Application Support/KillSwitch/Persistence. Manage what starts automatically on the Startup page.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(16)
                }
            }
        }
        .background(Theme.background)
    }

    private var changesCard: some View {
        let visible = monitor.events.filter { showAcknowledged || !$0.acknowledged }
        return card("Changes", icon: "clock.arrow.circlepath") {
            HStack {
                Text(monitor.unacknowledged.isEmpty ? "No new changes." : "\(monitor.unacknowledged.count) new change(s)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(monitor.unacknowledged.isEmpty ? .green : .orange)
                Spacer()
                Toggle("Show reviewed", isOn: $showAcknowledged).toggleStyle(.checkbox)
                Button("Mark all reviewed") { monitor.acknowledgeAll() }.disabled(monitor.unacknowledged.isEmpty)
                Button("Clear history") { monitor.clearHistory() }.disabled(monitor.events.isEmpty)
            }
            .controlSize(.small)
            if visible.isEmpty {
                Text(monitor.events.isEmpty ? "No changes have been detected since the first inventory." : "All changes have been reviewed.")
                    .foregroundColor(.secondary)
            }
            ForEach(visible) { event in eventRow(event) }
        }
    }

    private func eventRow(_ event: PersistenceEvent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusBadge(title: event.change.rawValue, color: color(for: event.change))
                Text(event.name).font(.system(size: 12, weight: .semibold)).copyOnClick(event.name, label: "name")
                Text(event.kind.rawValue).font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Text(event.date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 10)).foregroundColor(.secondary)
                if !event.acknowledged {
                    Button("Reviewed") { monitor.acknowledge(event.id) }.controlSize(.small)
                }
                if event.change != .removed {
                    Button { _ = revealPathInFinder(event.path) } label: { Image(systemName: "folder") }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                        .accessibilityLabel("Reveal \(event.name) in Finder")
                }
            }
            Text(event.path).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary).textSelection(.enabled)
            if !event.differences.isEmpty {
                Text("Changed: \(event.differences.joined(separator: ", "))").font(.system(size: 11))
            }
            if let enrichment = event.enrichment { enrichmentView(enrichment) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.raisedPanel))
        .opacity(event.acknowledged ? 0.65 : 1)
    }

    @ViewBuilder
    private func enrichmentView(_ enrichment: PersistenceEnrichment) -> some View {
        HStack(spacing: 6) {
            if let signature = enrichment.signature {
                StatusBadge(title: signature.status.rawValue, color: signature.status == .valid ? .green : .orange)
                if signature.status == .valid {
                    StatusBadge(title: signature.notarization.rawValue,
                                color: signature.notarization == .notNotarized ? .orange : .secondary)
                }
            }
            if enrichment.quarantine != nil { StatusBadge(title: "Quarantined", color: .orange) }
            StatusBadge(title: enrichment.location.category, color: enrichment.location.isUnusual ? .orange : .secondary)
        }
        if let signature = enrichment.signature, signature.status == .valid {
            Text([signature.authority, signature.teamID.map { "Team \($0)" }, signature.identifier].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
        if enrichment.assessedPath != "" {
            Text("Program: \(enrichment.assessedPath)")
                .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary).textSelection(.enabled)
        }
        ForEach(enrichment.concerns, id: \.self) { concern in
            Label(concern, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundColor(.orange)
        }
    }

    private var inventoryCard: some View {
        let records = (monitor.inventory?.records.values.map { $0 } ?? [])
            .sorted { ($0.kind.rawValue, $0.name.lowercased()) < ($1.kind.rawValue, $1.name.lowercased()) }
        return card("Current inventory", icon: "list.bullet.rectangle") {
            HStack {
                Text("\(records.count) item(s) in \(monitor.watchedLocations.count) watched locations")
                    .font(.system(size: 12))
                Spacer()
                if let date = monitor.inventory?.date {
                    Text("Scanned \(date.formatted(date: .omitted, time: .shortened))").font(.system(size: 10)).foregroundColor(.secondary)
                }
                Button("Startup page") { navigate?(.startup) }.controlSize(.small)
            }
            if monitor.enrichments.isEmpty {
                Text("Choose Verify signatures to check every item's code signature, notarization, quarantine, and location.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(records, id: \.path) { record in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(record.name).font(.system(size: 12, weight: .medium))
                            Text(record.kind.rawValue).font(.system(size: 10)).foregroundColor(.secondary)
                            Spacer()
                            if let modified = record.modified {
                                Text(modified.formatted(date: .abbreviated, time: .omitted)).font(.system(size: 10)).foregroundColor(.secondary)
                            }
                        }
                        Text(record.program ?? record.path)
                            .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(record.path)
                        if let enrichment = monitor.enrichments[record.path] { enrichmentView(enrichment) }
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }

    private func color(for change: PersistenceChangeKind) -> Color {
        switch change {
        case .added: return .orange
        case .removed: return .secondary
        case .modified: return Theme.energy
        }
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

struct PersistenceAlertBanner: View {
    @ObservedObject var monitor: PersistenceMonitor
    let review: () -> Void

    var body: some View {
        let pending = monitor.unacknowledged
        if let first = pending.first {
            HStack(spacing: 12) {
                Image(systemName: "eye.fill").foregroundColor(.orange).accessibilityHidden(true)
                Text("Persistence change: \(first.name) was \(first.change.rawValue.lowercased())")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                if pending.count > 1 {
                    Text("(+\(pending.count - 1) more)").font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                }
                Spacer()
                Button("Review", action: review).buttonStyle(.borderedProminent).controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.18))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Persistence change")
        }
    }
}
