import SoftwareInventoryCore
import SwiftUI
import TableQueryCore

private enum ProtectionFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case attention = "Needs attention"
    case unknown = "Unknown"
    case passed = "Passed"
    var id: Self { self }

    func includes(_ check: SecurityCheck) -> Bool {
        switch self {
        case .all: return true
        case .attention: return check.needsAttention
        case .unknown: return check.status == .unknown
        case .passed: return check.status == .passed || check.status == .info
        }
    }
}

/// One protection with its status, result, evidence, and remediation.
struct SecurityCheckCard: View {
    let check: SecurityCheck
    let open: (SecurityRemediation) -> Void
    @State private var showEvidence = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: Self.icon(for: check.status))
                    .foregroundColor(Self.color(for: check.status))
                    .accessibilityHidden(true)
                Text(check.title).font(.system(size: 12, weight: .semibold))
                Spacer()
                StatusBadge(title: check.status.rawValue, color: Self.color(for: check.status))
            }
            Text(check.detail)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.8))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(isExpanded: $showEvidence) {
                Text(check.evidence)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                Text("Evidence").font(.system(size: 10)).foregroundColor(.secondary)
            }
            if let remediation = check.remediation, check.status != .passed {
                Text(remediation.summary)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !remediation.settingsURLs.isEmpty {
                    Button("Open settings") { open(remediation) }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.raisedPanel))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(check.needsAttention ? Self.color(for: check.status).opacity(0.6) : Theme.border))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(check.title): \(check.status.rawValue)")
    }

    static func color(for status: SecurityCheckStatus) -> Color {
        switch status {
        case .passed: return .green
        case .failed: return .red
        case .warning: return .orange
        case .info: return Theme.cpuUser
        case .unknown: return .secondary
        }
    }

    static func icon(for status: SecurityCheckStatus) -> String {
        switch status {
        case .passed: return "checkmark.shield.fill"
        case .failed: return "xmark.shield.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .unknown: return "questionmark.circle"
        }
    }
}

private enum SoftwareUpdateFields {
    static let title = TableField<SoftwareUpdateItem>.text("update", title: "Update", aliases: ["title", "name"]) {
        SecurityTab.displayTitle($0)
    }
    static let label = TableField<SoftwareUpdateItem>.text("label", title: "Label") { $0.label }
    static let category = TableField<SoftwareUpdateItem>.text(
        "category", title: "Category", aliases: ["type"],
        values: ["Security response", "macOS update", "macOS upgrade", "Safari update", "Other update"], searchable: false
    ) { $0.category.rawValue }
    static let security = TableField<SoftwareUpdateItem>.boolean("security", title: "Security relevant") {
        $0.category.isSecurityRelevant
    }
    static let size = TableField<SoftwareUpdateItem>.number("size", title: "Size", unit: .bytes) {
        (item: SoftwareUpdateItem) -> Decimal? in item.sizeBytes.map { Decimal($0) }
    }
    static let restart = TableField<SoftwareUpdateItem>.boolean("restart", title: "Restart required") { $0.requiresRestart }
    static let recommended = TableField<SoftwareUpdateItem>.boolean("recommended", title: "Recommended") { $0.recommended }
    static let all = [title, category, size, restart, recommended, security, label]
}

/// An outdated package with whether KillSwitch may upgrade it, read when the table is built.
private struct OutdatedPackageRow: Identifiable {
    let package: HomebrewPackage
    let restriction: String?
    var id: String { package.id }
    var upgradeState: String { restriction == nil ? "Upgradable" : package.autoUpdates ? "Updates itself" : "Skipped" }
}

private enum OutdatedPackageFields {
    static let name = TableField<OutdatedPackageRow>.text("name", title: "Package", aliases: ["token", "formula", "cask"]) {
        $0.package.displayName
    }
    static let fullName = TableField<OutdatedPackageRow>.text("fullName", title: "Homebrew name") { $0.package.fullName }
    static let kind = TableField<OutdatedPackageRow>.text(
        "type", title: "Type", aliases: ["kind"], values: ["Formula", "Cask"], searchable: false
    ) { $0.package.kind.title }
    static let installed = TableField<OutdatedPackageRow>.text("installed", title: "Installed", searchable: false) {
        $0.package.installedVersion
    }
    static let latest = TableField<OutdatedPackageRow>.text("latest", title: "Latest", searchable: false) { $0.package.latestVersion }
    static let upgrade = TableField<OutdatedPackageRow>.text(
        "upgrade", title: "Upgrade", aliases: ["status"], values: ["Upgradable", "Updates itself", "Skipped"], searchable: false
    ) { $0.upgradeState }
    static let all = [name, kind, installed, latest, upgrade, fullName]
}

struct SecurityTab: View {
    @ObservedObject var monitor: SecurityMonitor
    @ObservedObject var homebrew: HomebrewMonitor
    @Environment(\.isKillSwitchPageVisible) private var pageVisible
    @Environment(\.allowsLiveOperations) private var allowsOperations
    @Environment(\.navigatePage) private var navigate
    // Retained without observing; only the tables observe it.
    @State private var tableStates = TableStateStore()
    @State private var protectionFilter = ProtectionFilter.all

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(page: .security, subtitle: "Offline checks of macOS protections with evidence, available security updates, and outdated Homebrew packages.") {
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(monitor.isCheckingPosture || monitor.isListingUpdates || !allowsOperations)
                    .help("Check protections and list updates again")
                    .accessibilityLabel("Refresh security status")
            }
            Divider()
            if pageVisible {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let error = monitor.errorMessage {
                            NoticeBanner(message: error, dismiss: monitor.clearError)
                        }
                        protectionsCard
                        updatesCard
                        packagesCard
                        Text("KillSwitch reads these settings without administrator access and never changes them. Install macOS updates from Software Update; upgrade Homebrew packages from the Homebrew page.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(16)
                }
            }
        }
        .background(Theme.background)
        .onAppear { if pageVisible { load() } }
        .onChange(of: pageVisible) { visible in
            if visible { load() }
        }
    }

    private func load() {
        guard allowsOperations else { return }
        monitor.loadIfNeeded()
        homebrew.loadIfNeeded()
    }

    private func refresh() {
        monitor.refreshPosture()
        monitor.listUpdates(scan: false)
        homebrew.reload()
    }

    private var protectionsCard: some View {
        let checks = monitor.checks
        let passed = checks.filter { $0.status == .passed }.count
        let scored = checks.filter { $0.status != .info }.count
        return securityCard("Protections", icon: "shield.lefthalf.filled", trailing: monitor.isCheckingPosture ? "Checking…" : nil) {
            if checks.isEmpty {
                Text(monitor.isCheckingPosture ? "Reading macOS protections…" : "Protections have not been checked yet.")
                    .foregroundColor(.secondary)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 18) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(passed)").font(.system(size: 30, weight: .semibold, design: .rounded))
                        Text("of \(scored) passed").font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    countBadge(.warning, checks)
                    countBadge(.failed, checks)
                    countBadge(.unknown, checks)
                    countBadge(.info, checks)
                    Spacer()
                }
                HStack(spacing: 10) {
                    Picker("Show", selection: $protectionFilter) {
                        ForEach(ProtectionFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    Spacer()
                    Picker("Check every", selection: $monitor.scheduleHours) {
                        ForEach(SecurityMonitor.scheduleOptions, id: \.self) { hours in
                            Text(hours == 0 ? "Manually only" : hours == 1 ? "Every hour" : "Every \(hours) hours").tag(hours)
                        }
                    }
                    .frame(maxWidth: 220)
                    .help("Run these read-only checks in the background while KillSwitch is open")
                }
                .controlSize(.small)
                if !monitor.changes.isEmpty { changesList }
                ForEach(SecurityCheckCategory.allCases, id: \.self) { category in
                    let rows = checks.filter { $0.category == category && protectionFilter.includes($0) }
                    if !rows.isEmpty {
                        Text(category.rawValue)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10, alignment: .top)], spacing: 10) {
                            ForEach(rows) { check in SecurityCheckCard(check: check, open: monitor.openSettings) }
                        }
                    }
                }
                if let checked = monitor.postureCheckedAt {
                    Text("Last checked \(checked.formatted(date: .abbreviated, time: .shortened)). Unknown means KillSwitch could not verify the setting; the card explains why.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var changesList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Changed since the previous check", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Clear") { monitor.clearChanges() }.controlSize(.small)
            }
            ForEach(monitor.changes.prefix(8)) { change in
                HStack(spacing: 8) {
                    Image(systemName: change.isRegression ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .foregroundColor(change.isRegression ? .orange : .green)
                        .accessibilityHidden(true)
                    Text("\(change.title): \(change.from.rawValue) → \(change.to.rawValue)").font(.system(size: 11))
                    Spacer()
                    Text(change.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
    }

    private func countBadge(_ status: SecurityCheckStatus, _ checks: [SecurityCheck]) -> some View {
        let count = checks.filter { $0.status == status }.count
        return VStack(alignment: .leading, spacing: 1) {
            Label(status.rawValue, systemImage: SecurityCheckCard.icon(for: status))
                .font(.system(size: 10))
                .foregroundColor(SecurityCheckCard.color(for: status))
            Text("\(count)").font(.system(size: 15, weight: .semibold, design: .rounded))
        }
        .accessibilityElement(children: .combine)
    }

    private var updatesCard: some View {
        let items = monitor.updates?.items ?? []
        let security = items.filter(\.category.isSecurityRelevant)
        return securityCard("macOS updates", icon: "applelogo", trailing: nil) {
            HStack(spacing: 8) {
                if monitor.isListingUpdates {
                    ProgressView().controlSize(.small)
                    Text(monitor.isFullScan ? "Scanning with Apple. This can take a few minutes…" : "Reading the last update scan…")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                } else {
                    Text(scanDescription)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Scan now") { monitor.listUpdates(scan: true) }
                    .controlSize(.small)
                    .disabled(monitor.isListingUpdates || !allowsOperations)
                    .help("Run softwareupdate --list to contact Apple for new updates")
                Button("Open Software Update") { monitor.openSoftwareUpdate() }
                    .controlSize(.small)
            }
            if let error = monitor.updatesError {
                NoticeBanner(message: error)
            }
            ForEach(monitor.updates?.warnings ?? [], id: \.self) { warning in
                NoticeBanner(message: "softwareupdate reported: \(warning)")
            }
            let listingIsClean = monitor.updatesError == nil && (monitor.updates?.warnings.isEmpty ?? false)
            if monitor.updates != nil, items.isEmpty, listingIsClean {
                Label("macOS and Apple software are up to date.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.green)
            } else if monitor.updates != nil, items.isEmpty {
                Text("The update status is unavailable until a listing completes without errors.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else if !items.isEmpty {
                if monitor.updatesError != nil {
                    Text("Showing the previous listing; it may be out of date.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Text("\(security.count) security-relevant update(s) of \(items.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(security.isEmpty ? .white.opacity(0.7) : .orange)
            }
            if !items.isEmpty {
                EmbeddedDataTable(
                    items, fields: SoftwareUpdateFields.all,
                    sortedBy: TableComparator(field: SoftwareUpdateFields.security, order: .reverse),
                    state: tableStates, key: "updates",
                    identity: \.id, prompt: "Search updates, or security = yes"
                ) {
                    TableColumn("Update", sortUsing: TableComparator(field: SoftwareUpdateFields.title)) { item in
                        Label {
                            Text(Self.displayTitle(item)).font(.system(size: 12, weight: .medium))
                                .copyOnClick(item.label, label: "update label")
                        } icon: {
                            Image(systemName: item.category.isSecurityRelevant ? "exclamationmark.shield.fill" : "arrow.down.circle")
                                .foregroundColor(item.category.isSecurityRelevant ? .orange : .secondary)
                        }
                    }
                    .width(min: 180, ideal: 300)
                    TableColumn("Category", sortUsing: TableComparator(field: SoftwareUpdateFields.category)) { item in
                        StatusBadge(title: item.category.rawValue, color: item.category.isSecurityRelevant ? .orange : .secondary)
                    }
                    .width(min: 90, ideal: 130)
                    TableColumn("Size", sortUsing: TableComparator(field: SoftwareUpdateFields.size)) { item in
                        Text(item.sizeBytes.map(formatBytes) ?? "—").font(.system(size: 11, design: .monospaced))
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Restart", sortUsing: TableComparator(field: SoftwareUpdateFields.restart)) { item in
                        Text(item.requiresRestart ? "Required" : "No")
                    }
                    .width(min: 50, ideal: 70)
                    TableColumn("Recommended", sortUsing: TableComparator(field: SoftwareUpdateFields.recommended)) { item in
                        Text(item.recommended ? "Yes" : "No")
                    }
                    .width(min: 60, ideal: 95)
                }
            }
            Text("Security responses, updates within your installed macOS version, and Safari updates are highlighted because Apple ships security fixes in them. Major upgrades and other software are listed without highlighting.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private var packagesCard: some View {
        securityCard("Homebrew packages", icon: "mug.fill", trailing: nil) {
            switch homebrew.availability {
            case .notInstalled:
                Text("Homebrew is not installed.").foregroundColor(.secondary)
            case .unknown:
                Text("Listing Homebrew packages…").foregroundColor(.secondary)
            case .installed where !homebrew.inventoryLoaded:
                Text(homebrew.isLoading ? "Listing Homebrew packages…" : "Homebrew packages could not be listed, so their update status is unknown.")
                    .foregroundColor(.secondary)
                if let error = homebrew.errorMessage {
                    NoticeBanner(message: error)
                }
            case .installed:
                let outdated = homebrew.outdated
                let upgradable = homebrew.upgradable
                HStack {
                    Text(outdated.isEmpty
                         ? "All Homebrew packages are up to date."
                         : "\(outdated.count) outdated package(s); \(upgradable.count) can be upgraded from KillSwitch.")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(outdated.isEmpty ? .green : .orange)
                    Spacer()
                    Button("Review in Homebrew") { navigate?(.homebrew) }
                        .controlSize(.small)
                }
                if let error = homebrew.errorMessage {
                    NoticeBanner(message: error)
                }
                if !outdated.isEmpty {
                    EmbeddedDataTable(
                        outdated.map { OutdatedPackageRow(package: $0, restriction: homebrew.restriction(for: $0)) },
                        fields: OutdatedPackageFields.all, sortedBy: TableComparator(field: OutdatedPackageFields.name),
                        state: tableStates, key: "packages",
                        identity: \.id, prompt: "Search packages, or upgrade = Upgradable"
                    ) {
                        TableColumn("Package", sortUsing: TableComparator(field: OutdatedPackageFields.name)) { row in
                            Text(row.package.displayName).font(.system(size: 12))
                                .copyOnClick(row.package.fullName, label: "Homebrew name")
                        }
                        .width(min: 120, ideal: 200)
                        TableColumn("Type", sortUsing: TableComparator(field: OutdatedPackageFields.kind)) { row in
                            Text(row.package.kind.title)
                        }
                        .width(min: 44, ideal: 60)
                        TableColumn("Version", sortUsing: TableComparator(field: OutdatedPackageFields.installed)) { row in
                            Text("\(row.package.installedVersion ?? "?") → \(row.package.latestVersion ?? "?")")
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help("Installed \(row.package.installedVersion ?? "unknown"), latest \(row.package.latestVersion ?? "unknown")")
                        }
                        .width(min: 120, ideal: 210)
                        TableColumn("Upgrade", sortUsing: TableComparator(field: OutdatedPackageFields.upgrade)) { row in
                            StatusBadge(title: row.upgradeState, color: row.restriction == nil ? .orange : .secondary)
                                .help(row.restriction ?? "KillSwitch can upgrade this package from the Homebrew page.")
                        }
                        .width(min: 80, ideal: 110)
                    }
                }
                Text("Homebrew does not label which upgrades fix vulnerabilities, so every outdated package is listed. The list uses Homebrew's local definitions; Check for updates on the Homebrew page refreshes them.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
    }

    private var scanDescription: String {
        var parts: [String] = []
        if let date = monitor.lastSystemUpdateCheck {
            parts.append("macOS last checked \(date.formatted(date: .abbreviated, time: .shortened))")
        }
        if let date = monitor.updatesListedAt {
            parts.append("listed \(date.formatted(date: .omitted, time: .shortened))")
        }
        return parts.isEmpty ? "Updates have not been listed yet." : parts.joined(separator: " · ")
    }

    /// The update's title with its version, unless the title already includes it.
    static func displayTitle(_ item: SoftwareUpdateItem) -> String {
        item.version.map { item.title.contains($0) ? item.title : "\(item.title) \($0)" } ?? item.title
    }

    private func securityCard<Content: View>(
        _ title: String, icon: String, trailing: String?, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.accent)
                Spacer()
                if let trailing {
                    Text(trailing).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border))
    }
}
