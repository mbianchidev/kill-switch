import CSQLite
import Foundation

public enum SecurityCheckState: String, Equatable, Sendable {
    case enabled = "On"
    case disabled = "Off"
    case unknown = "Unknown"
}

public enum SecurityCheckID: String, CaseIterable, Codable, Sendable {
    case fileVault, firewall, stealthMode, gatekeeper, systemIntegrity, xprotect, securityResponses
    case authenticatedRoot, mdmEnrollment, systemExtensions, guestAccount, automaticLogin
    case remoteLogin, screenSharing, remoteAppleEvents, internetSharing, privacyPermissions
    case automaticUpdateCheck, thirdPartyLaunchItems, loginHooks

    public var category: SecurityCheckCategory {
        switch self {
        case .systemIntegrity, .authenticatedRoot, .gatekeeper, .xprotect: return .integrity
        case .fileVault: return .encryption
        case .firewall, .stealthMode, .remoteLogin, .screenSharing, .remoteAppleEvents, .internetSharing: return .network
        case .mdmEnrollment, .systemExtensions: return .management
        case .guestAccount, .automaticLogin: return .accounts
        case .privacyPermissions: return .privacy
        case .thirdPartyLaunchItems, .loginHooks: return .persistence
        case .securityResponses, .automaticUpdateCheck: return .updates
        }
    }

    public var remediation: SecurityRemediation? {
        let privacy = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        let legacyPrivacy = "x-apple.systempreferences:com.apple.preference.security"
        let sharing = ["x-apple.systempreferences:com.apple.Sharing-Settings.extension",
                       "x-apple.systempreferences:com.apple.preferences.sharing"]
        let users = ["x-apple.systempreferences:com.apple.Users-Groups-Settings.extension",
                     "x-apple.systempreferences:com.apple.preferences.users"]
        let updates = ["x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
                       "x-apple.systempreferences:com.apple.preferences.softwareupdate"]
        switch self {
        case .fileVault:
            return SecurityRemediation("Turn on FileVault in System Settings > Privacy & Security.",
                                       urls: [privacy + "?FileVault", legacyPrivacy + "?FDE"])
        case .firewall, .stealthMode:
            return SecurityRemediation("Review the firewall in System Settings > Network > Firewall.",
                                       urls: ["x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall",
                                              legacyPrivacy + "?Firewall"])
        case .gatekeeper:
            return SecurityRemediation("Allow apps from the App Store and identified developers in System Settings > Privacy & Security.",
                                       urls: [privacy, legacyPrivacy + "?General"])
        case .systemIntegrity, .authenticatedRoot:
            return SecurityRemediation("This can only be changed from macOS Recovery with csrutil. Re-enable it unless you need it off.", urls: [])
        case .xprotect, .securityResponses, .automaticUpdateCheck:
            return SecurityRemediation("Review automatic updates in System Settings > General > Software Update.", urls: updates)
        case .mdmEnrollment:
            return SecurityRemediation("Device management profiles are listed in System Settings > General > Device Management.",
                                       urls: ["x-apple.systempreferences:com.apple.Profiles-Settings.extension"])
        case .systemExtensions:
            return SecurityRemediation("Review extensions in System Settings > General > Login Items & Extensions.",
                                       urls: ["x-apple.systempreferences:com.apple.LoginItems-Settings.extension"])
        case .guestAccount, .automaticLogin:
            return SecurityRemediation("Review the guest user and automatic login in System Settings > Users & Groups.", urls: users)
        case .remoteLogin, .screenSharing, .remoteAppleEvents, .internetSharing:
            return SecurityRemediation("Turn off sharing services you do not use in System Settings > General > Sharing.", urls: sharing)
        case .privacyPermissions:
            return SecurityRemediation("Review granted access in System Settings > Privacy & Security.",
                                       urls: [privacy + "?Privacy_AllFiles", legacyPrivacy + "?Privacy_AllFiles"])
        case .thirdPartyLaunchItems:
            return SecurityRemediation("Review these items on the Startup page or in System Settings > General > Login Items & Extensions.",
                                       urls: ["x-apple.systempreferences:com.apple.LoginItems-Settings.extension"])
        case .loginHooks:
            return SecurityRemediation("Login and logout hooks are deprecated. Remove them with sudo defaults delete com.apple.loginwindow LoginHook (or LogoutHook) if you do not recognize them.", urls: [])
        }
    }
}

public enum SecurityCheckCategory: String, CaseIterable, Codable, Sendable {
    case integrity = "System integrity"
    case encryption = "Encryption"
    case network = "Network exposure"
    case management = "Device management"
    case accounts = "Accounts"
    case privacy = "Privacy grants"
    case persistence = "Persistence"
    case updates = "Updates"
}

/// What a secure configuration looks like for a check.
public enum SecurityExpectation: String, Codable, Sendable {
    /// The protection should be on.
    case on
    /// The feature widens exposure and should be off unless needed.
    case off
    /// Context only; neither state is a problem.
    case informational
}

public enum SecurityCheckStatus: String, CaseIterable, Codable, Sendable {
    case passed = "Passed"
    case failed = "Failed"
    case warning = "Warning"
    case info = "Info"
    case unknown = "Unknown"
}

public struct SecurityRemediation: Equatable, Sendable {
    public let summary: String
    /// Settings deep links, tried in order; newer macOS versions come first.
    public let settingsURLs: [String]

    public init(_ summary: String, urls: [String]) {
        self.summary = summary
        settingsURLs = urls
    }
}

public struct SecurityCheck: Identifiable, Equatable, Sendable {
    public let id: SecurityCheckID
    public let title: String
    public let state: SecurityCheckState
    /// One-line result, or the reason a check could not be verified.
    public let detail: String
    /// The raw output or values the result was derived from.
    public let evidence: String
    public let expectation: SecurityExpectation
    public let category: SecurityCheckCategory
    public let remediation: SecurityRemediation?

    /// Whether this protection being off weakens the Mac's default security.
    public var recommendedOn: Bool { expectation == .on }

    public init(
        id: SecurityCheckID, title: String, state: SecurityCheckState, detail: String, recommendedOn: Bool = true,
        expectation: SecurityExpectation? = nil, evidence: String? = nil, remediation: SecurityRemediation?? = nil
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.expectation = expectation ?? (recommendedOn ? .on : .informational)
        self.evidence = evidence ?? detail
        self.category = id.category
        self.remediation = remediation ?? id.remediation
    }

    public var status: SecurityCheckStatus {
        guard state != .unknown else { return .unknown }
        switch expectation {
        case .on: return state == .enabled ? .passed : .failed
        case .off: return state == .enabled ? .warning : .passed
        case .informational: return .info
        }
    }

    public var needsAttention: Bool { status == .failed || status == .warning }
}

/// A check whose status differs from the previous completed run.
public struct SecurityCheckChange: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(checkID.rawValue)/\(date.timeIntervalSince1970)" }
    public let checkID: SecurityCheckID
    public let title: String
    public let from: SecurityCheckStatus
    public let to: SecurityCheckStatus
    public let date: Date

    public init(checkID: SecurityCheckID, title: String, from: SecurityCheckStatus, to: SecurityCheckStatus, date: Date) {
        self.checkID = checkID
        self.title = title
        self.from = from
        self.to = to
        self.date = date
    }

    /// Whether the change moved toward a problem.
    public var isRegression: Bool {
        let rank: [SecurityCheckStatus: Int] = [.passed: 0, .info: 0, .unknown: 1, .warning: 2, .failed: 3]
        return (rank[to] ?? 0) > (rank[from] ?? 0)
    }

    /// Compares saved statuses by check ID with a new run. A first run, with nothing saved, reports no changes.
    public static func changes(previous: [String: String], current: [SecurityCheck], date: Date) -> [SecurityCheckChange] {
        current.compactMap { check in
            guard let saved = previous[check.id.rawValue].flatMap(SecurityCheckStatus.init(rawValue:)),
                  saved != check.status else { return nil }
            return SecurityCheckChange(checkID: check.id, title: check.title, from: saved, to: check.status, date: date)
        }
    }
}

public struct SystemExtensionRecord: Equatable, Sendable {
    public let teamID: String
    public let bundleID: String
    public let version: String?
    public let name: String
    public let state: String
    public let category: String?
}

public struct PrivacyGrant: Equatable, Sendable {
    public let service: String
    public let client: String

    public init(service: String, client: String) {
        self.service = service
        self.client = client
    }
}

public enum SecurityPostureParser {
    public static func fileVault(_ output: String) -> SecurityCheckState {
        let text = output.lowercased()
        if text.contains("filevault is on") || text.contains("encryption in progress") { return .enabled }
        if text.contains("filevault is off") || text.contains("decryption in progress") { return .disabled }
        return .unknown
    }

    public static func firewall(_ output: String) -> SecurityCheckState {
        let text = output.lowercased()
        if text.contains("state = 1") || text.contains("state = 2") || text.contains("firewall is enabled") {
            return .enabled
        }
        if text.contains("state = 0") || text.contains("firewall is disabled") { return .disabled }
        return .unknown
    }

    public static func stealthMode(_ output: String) -> SecurityCheckState {
        let text = output.lowercased()
        if text.contains("stealth mode is on") || text.contains("stealth mode enabled") { return .enabled }
        if text.contains("stealth mode is off") || text.contains("stealth mode disabled") { return .disabled }
        return .unknown
    }

    public static func gatekeeper(_ output: String) -> SecurityCheckState {
        let text = output.lowercased()
        if text.contains("assessments enabled") { return .enabled }
        if text.contains("assessments disabled") { return .disabled }
        return .unknown
    }

    public static func systemIntegrity(_ output: String) -> SecurityCheckState {
        status(after: "protection status:", in: output)
    }

    /// Reads `csrutil authenticated-root status`, for example `Authenticated Root status: enabled`.
    public static func authenticatedRoot(_ output: String) -> SecurityCheckState {
        status(after: "authenticated root status:", in: output)
    }

    private static func status(after label: String, in output: String) -> SecurityCheckState {
        let text = output.lowercased()
        guard let range = text.range(of: label) else { return .unknown }
        let status = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
        if status.hasPrefix("enabled") { return .enabled }
        if status.hasPrefix("disabled") { return .disabled }
        return .unknown
    }

    /// Reads `profiles status -type enrollment`; `enabled` means the Mac is enrolled in MDM.
    public static func mdmEnrollment(_ output: String) -> SecurityCheckState {
        var mdm: Bool?
        var dep: Bool?
        for line in output.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.count == 2 else { continue }
            let value: Bool? = parts[1].hasPrefix("yes") ? true : parts[1].hasPrefix("no") ? false : nil
            if parts[0] == "mdm enrollment" { mdm = value }
            if parts[0] == "enrolled via dep" { dep = value }
        }
        guard let mdm else { return .unknown }
        return mdm || dep == true ? .enabled : .disabled
    }

    /// Parses `systemextensionsctl list`. Returns nil when the output is not recognized.
    public static func systemExtensions(_ output: String) -> [SystemExtensionRecord]? {
        let lines = output.components(separatedBy: .newlines)
        guard lines.contains(where: { $0.range(of: #"^\d+ extension\(s\)"#, options: .regularExpression) != nil }) else {
            return nil
        }
        var category: String?
        var records: [SystemExtensionRecord] = []
        for line in lines {
            if line.hasPrefix("--- ") {
                category = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                continue
            }
            let columns = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 5, let state = columns.last, state.hasPrefix("["), state.hasSuffix("]"),
                  columns[0] != "enabled" else { continue }
            let bundle = columns[3]
            var bundleID = bundle
            var version: String?
            if let open = bundle.firstIndex(of: "("), bundle.hasSuffix(")") {
                bundleID = bundle[..<open].trimmingCharacters(in: .whitespaces)
                version = String(bundle[bundle.index(after: open)..<bundle.index(before: bundle.endIndex)])
            }
            records.append(SystemExtensionRecord(
                teamID: columns[2], bundleID: bundleID, version: version,
                name: columns.count >= 6 ? columns[4] : bundleID,
                state: String(state.dropFirst().dropLast()), category: category
            ))
        }
        return records
    }

    /// Reads `launchctl print-disabled` output into label → disabled.
    public static func launchdOverrides(_ output: String) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for line in output.components(separatedBy: .newlines) {
            guard let arrow = line.range(of: "=>") else { continue }
            let label = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            switch value {
            case "disabled", "true": result[label] = true
            case "enabled", "false": result[label] = false
            default: continue
            }
        }
        return result
    }

    /// A launchd service runs when it has an enable override, or no override and its definition is not disabled.
    public static func serviceState(label: String, overrides: [String: Bool]?, definition: [String: Any]?) -> (SecurityCheckState, String) {
        guard let overrides else { return (.unknown, "launchd service overrides could not be read.") }
        if let disabled = overrides[label] {
            return disabled
                ? (.disabled, "launchd override for \(label): disabled")
                : (.enabled, "launchd override for \(label): enabled")
        }
        guard let definition else {
            return (.unknown, "No launchd override for \(label), and its service definition could not be read.")
        }
        return definition["Disabled"] as? Bool == true
            ? (.disabled, "No launchd override for \(label); its definition is disabled by default.")
            : (.enabled, "No launchd override for \(label); its definition is enabled by default.")
    }

    /// `CriticalUpdateInstall` controls "Install Security Responses and system files".
    public static func securityResponses(_ preferences: [String: Any]?) -> (SecurityCheckState, String) {
        boolPreference(preferences, key: "CriticalUpdateInstall",
                       on: "Security Responses and system files install automatically.",
                       off: "Security Responses and system files do not install automatically.")
    }

    public static func automaticUpdateCheck(_ preferences: [String: Any]?) -> (SecurityCheckState, String) {
        boolPreference(preferences, key: "AutomaticCheckEnabled",
                       on: "macOS checks for updates automatically.", off: "Automatic update checks are turned off.")
    }

    private static func boolPreference(_ preferences: [String: Any]?, key: String, on: String, off: String) -> (SecurityCheckState, String) {
        guard let preferences else {
            return (.unknown, "Software Update preferences could not be read.")
        }
        guard let value = preferences[key] as? Bool else {
            return (.unknown, "Not set explicitly; the macOS default applies.")
        }
        return value ? (.enabled, on) : (.disabled, off)
    }

    public static func xprotectVersion(_ info: [String: Any]?) -> String? {
        (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String)
    }

    /// Reads `xprotect version` output such as `Version: 5372 Installed: 2026-01-01 ...`.
    public static func xprotectCommandVersion(_ output: String) -> String? {
        let words = output.split(whereSeparator: \.isWhitespace)
        guard let index = words.firstIndex(of: "Version:"), words.indices.contains(index + 1) else { return nil }
        let version = words[index + 1]
        return version.allSatisfy { $0.isNumber || $0 == "." } ? String(version) : nil
    }

    /// Human names for the privacy services worth reviewing.
    public static let reviewedPrivacyServices: [String: String] = [
        "kTCCServiceSystemPolicyAllFiles": "Full Disk Access",
        "kTCCServiceScreenCapture": "Screen Recording",
        "kTCCServiceAccessibility": "Accessibility",
        "kTCCServiceListenEvent": "Input Monitoring",
        "kTCCServiceEndpointSecurityClient": "Endpoint Security",
        "kTCCServiceDeveloperTool": "Developer Tools"
    ]

    /// Summarizes allowed grants by service, for example `Full Disk Access: com.example.app`.
    public static func privacySummary(_ grants: [PrivacyGrant]) -> String {
        let grouped = Dictionary(grouping: grants.filter { reviewedPrivacyServices[$0.service] != nil }, by: \.service)
        guard !grouped.isEmpty else { return "No apps hold Full Disk Access, Screen Recording, Accessibility, or Input Monitoring." }
        return grouped.keys.sorted { (reviewedPrivacyServices[$0] ?? $0) < (reviewedPrivacyServices[$1] ?? $1) }.map { service in
            let clients = Set(grouped[service]?.map(\.client) ?? []).sorted()
            return "\(reviewedPrivacyServices[service] ?? service) (\(clients.count)): \(clients.joined(separator: ", "))"
        }.joined(separator: "\n")
    }
}

public struct SecurityPostureService: Sendable {
    public static let xprotectInfo = URL(fileURLWithPath: "/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist")
    /// On macOS 15 and later the active rules live outside the CoreServices bundle, which can lag;
    /// this command reports the active version. Older systems lack it and use the bundle.
    public static let xprotectExecutable = "/usr/bin/xprotect"
    public static let softwareUpdatePreferences = URL(fileURLWithPath: "/Library/Preferences/com.apple.SoftwareUpdate.plist")
    public static let loginWindowPreferences = URL(fileURLWithPath: "/Library/Preferences/com.apple.loginwindow.plist")
    public static let natPreferences = URL(fileURLWithPath: "/Library/Preferences/SystemConfiguration/com.apple.nat.plist")
    public static let systemPrivacyDatabase = URL(fileURLWithPath: "/Library/Application Support/com.apple.TCC/TCC.db")
    public static let serviceDefinitions = URL(fileURLWithPath: "/System/Library/LaunchDaemons", isDirectory: true)

    public static func defaultLaunchDirectories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            URL(fileURLWithPath: "/Library/LaunchDaemons", isDirectory: true),
            URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true),
            home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        ]
    }

    static let networkServices: [(id: SecurityCheckID, title: String, label: String, plist: String)] = [
        (.remoteLogin, "Remote Login (SSH)", "com.openssh.sshd", "ssh.plist"),
        (.screenSharing, "Screen Sharing", "com.apple.screensharing", "com.apple.screensharing.plist"),
        (.remoteAppleEvents, "Remote Apple Events", "com.apple.AEServer", "com.apple.AEServer.plist")
    ]

    private let runner: SoftwareCommandRunning
    private let xprotectInfo: URL
    private let softwareUpdatePreferences: URL
    private let loginWindowPreferences: URL
    private let natPreferences: URL
    private let privacyDatabases: [URL]
    private let serviceDefinitions: URL
    private let launchDirectories: [URL]

    public init(
        runner: SoftwareCommandRunning = NativeSoftwareCommandRunner(),
        xprotectInfo: URL = SecurityPostureService.xprotectInfo,
        softwareUpdatePreferences: URL = SecurityPostureService.softwareUpdatePreferences,
        loginWindowPreferences: URL = SecurityPostureService.loginWindowPreferences,
        natPreferences: URL = SecurityPostureService.natPreferences,
        privacyDatabases: [URL] = [
            SecurityPostureService.systemPrivacyDatabase,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
        ],
        serviceDefinitions: URL = SecurityPostureService.serviceDefinitions,
        launchDirectories: [URL] = SecurityPostureService.defaultLaunchDirectories()
    ) {
        self.runner = runner
        self.xprotectInfo = xprotectInfo
        self.softwareUpdatePreferences = softwareUpdatePreferences
        self.loginWindowPreferences = loginWindowPreferences
        self.natPreferences = natPreferences
        self.privacyDatabases = privacyDatabases
        self.serviceDefinitions = serviceDefinitions
        self.launchDirectories = launchDirectories
    }

    /// Reads each protection with unprivileged commands and files; a failed read is reported as unknown with its reason.
    public func checks() -> [SecurityCheck] {
        let firewall = "/usr/libexec/ApplicationFirewall/socketfilterfw"
        var checks = [
            check(.fileVault, "FileVault disk encryption", SoftwareCommand("/usr/bin/fdesetup", arguments: ["status"]),
                  parse: SecurityPostureParser.fileVault),
            check(.firewall, "Firewall", SoftwareCommand(firewall, arguments: ["--getglobalstate"]),
                  parse: SecurityPostureParser.firewall),
            check(.stealthMode, "Firewall stealth mode", SoftwareCommand(firewall, arguments: ["--getstealthmode"]),
                  parse: SecurityPostureParser.stealthMode, recommendedOn: false),
            check(.gatekeeper, "Gatekeeper", SoftwareCommand("/usr/sbin/spctl", arguments: ["--status"]),
                  parse: SecurityPostureParser.gatekeeper),
            check(.systemIntegrity, "System Integrity Protection", SoftwareCommand("/usr/bin/csrutil", arguments: ["status"]),
                  parse: SecurityPostureParser.systemIntegrity),
            check(.authenticatedRoot, "Authenticated Root Volume",
                  SoftwareCommand("/usr/bin/csrutil", arguments: ["authenticated-root", "status"]),
                  parse: SecurityPostureParser.authenticatedRoot),
            check(.mdmEnrollment, "MDM enrollment", SoftwareCommand("/usr/bin/profiles", arguments: ["status", "-type", "enrollment"]),
                  parse: SecurityPostureParser.mdmEnrollment, expectation: .informational, fullDetail: true)
        ]
        checks.append(xprotectCheck())
        let responses = SecurityPostureParser.securityResponses(Self.plist(at: softwareUpdatePreferences))
        checks.append(SecurityCheck(id: .securityResponses, title: "Automatic security responses",
                                    state: responses.0, detail: responses.1))
        let automaticCheck = SecurityPostureParser.automaticUpdateCheck(Self.plist(at: softwareUpdatePreferences))
        checks.append(SecurityCheck(id: .automaticUpdateCheck, title: "Automatic update checks",
                                    state: automaticCheck.0, detail: automaticCheck.1))
        checks.append(systemExtensionsCheck())
        checks += accountChecks()
        checks += networkServiceChecks()
        checks.append(internetSharingCheck())
        checks.append(privacyCheck())
        checks.append(launchItemsCheck())
        return checks
    }

    /// Lists installed system extensions, or nil when they could not be read.
    public func systemExtensions() -> [SystemExtensionRecord]? {
        guard let result = try? runner.run(SoftwareCommand("/usr/bin/systemextensionsctl", arguments: ["list"])),
              result.succeeded else { return nil }
        return SecurityPostureParser.systemExtensions(result.output)
    }

    /// The last time macOS completed a Software Update check, when recorded.
    public func lastSuccessfulUpdateCheck() -> Date? {
        Self.plist(at: softwareUpdatePreferences)?["LastSuccessfulDate"] as? Date
    }

    private func xprotectCheck() -> SecurityCheck {
        let title = "XProtect malware definitions"
        if let result = try? runner.run(SoftwareCommand(Self.xprotectExecutable, arguments: ["version"])), result.succeeded,
           let version = SecurityPostureParser.xprotectCommandVersion(result.output + "\n" + result.error) {
            return SecurityCheck(id: .xprotect, title: title, state: .enabled, detail: "Version \(version)",
                                 evidence: (result.output + result.error).trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let version = SecurityPostureParser.xprotectVersion(Self.plist(at: xprotectInfo)) {
            return SecurityCheck(id: .xprotect, title: title, state: .enabled,
                                 detail: "Version \(version), from the XProtect bundle",
                                 evidence: "CFBundleShortVersionString \(version) in \(xprotectInfo.path)")
        }
        return SecurityCheck(id: .xprotect, title: title, state: .unknown,
                             detail: "The XProtect bundle version could not be read.")
    }

    private func systemExtensionsCheck() -> SecurityCheck {
        let title = "System extensions"
        let command = SoftwareCommand("/usr/bin/systemextensionsctl", arguments: ["list"])
        do {
            let result = try runner.run(command)
            guard result.succeeded, let records = SecurityPostureParser.systemExtensions(result.output) else {
                return SecurityCheck(id: .systemExtensions, title: title, state: .unknown,
                                     detail: "Unrecognized \(command.displayString) output (status \(result.status)).",
                                     expectation: .informational,
                                     evidence: (result.output + result.error).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let thirdParty = records.filter { !$0.bundleID.hasPrefix("com.apple.") }
            let detail = records.isEmpty
                ? "No system extensions are installed."
                : "\(records.count) extension(s), \(thirdParty.count) from other developers"
            return SecurityCheck(
                id: .systemExtensions, title: title, state: records.isEmpty ? .disabled : .enabled, detail: detail,
                expectation: .informational,
                evidence: records.map { "\($0.name) — \($0.bundleID) [\($0.state)] team \($0.teamID)" }.joined(separator: "\n")
            )
        } catch {
            return SecurityCheck(id: .systemExtensions, title: title, state: .unknown, detail: error.localizedDescription,
                                 expectation: .informational)
        }
    }

    private func accountChecks() -> [SecurityCheck] {
        guard let preferences = Self.plist(at: loginWindowPreferences) else {
            let reason = "Login window preferences could not be read from \(loginWindowPreferences.path)."
            return [
                SecurityCheck(id: .guestAccount, title: "Guest account", state: .unknown, detail: reason, expectation: .off),
                SecurityCheck(id: .automaticLogin, title: "Automatic login", state: .unknown, detail: reason, expectation: .off),
                SecurityCheck(id: .loginHooks, title: "Login and logout hooks", state: .unknown, detail: reason, expectation: .off)
            ]
        }
        let guest = preferences["GuestEnabled"] as? Bool
        let autoLogin = (preferences["autoLoginUser"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let hooks = ["LoginHook", "LogoutHook"].compactMap { key in (preferences[key] as? String).map { "\(key)=\($0)" } }
        return [
            SecurityCheck(id: .guestAccount, title: "Guest account",
                          state: guest == true ? .enabled : .disabled,
                          detail: guest == true ? "The guest user can log in." : "The guest user is off.",
                          expectation: .off, evidence: "GuestEnabled=\(guest.map(String.init) ?? "not set (off)")"),
            SecurityCheck(id: .automaticLogin, title: "Automatic login",
                          state: autoLogin == nil ? .disabled : .enabled,
                          detail: autoLogin.map { "\($0) logs in automatically without a password." } ?? "Automatic login is off.",
                          expectation: .off, evidence: "autoLoginUser=\(autoLogin ?? "not set")"),
            SecurityCheck(id: .loginHooks, title: "Login and logout hooks",
                          state: hooks.isEmpty ? .disabled : .enabled,
                          detail: hooks.isEmpty ? "No login or logout hook scripts are configured." : "A deprecated hook script runs as root at login or logout.",
                          expectation: .off, evidence: hooks.isEmpty ? "LoginHook and LogoutHook are not set." : hooks.joined(separator: "\n"))
        ]
    }

    private func networkServiceChecks() -> [SecurityCheck] {
        let command = SoftwareCommand("/bin/launchctl", arguments: ["print-disabled", "system"])
        var overrides: [String: Bool]?
        var raw = ""
        if let result = try? runner.run(command), result.succeeded {
            raw = result.output
            let parsed = SecurityPostureParser.launchdOverrides(result.output)
            overrides = parsed.isEmpty && !result.output.contains("disabled services") ? nil : parsed
        }
        return Self.networkServices.map { service in
            let definition = Self.plist(at: serviceDefinitions.appendingPathComponent(service.plist))
            let (state, detail) = SecurityPostureParser.serviceState(label: service.label, overrides: overrides, definition: definition)
            let line = raw.components(separatedBy: .newlines).first { $0.contains("\"\(service.label)\"") }
            return SecurityCheck(
                id: service.id, title: service.title, state: state,
                detail: state == .enabled ? "\(service.title) is turned on. \(detail)" : detail,
                expectation: .off,
                evidence: [line?.trimmingCharacters(in: .whitespaces), definition.map { "Disabled=\($0["Disabled"] as? Bool ?? false) in \(service.plist)" }]
                    .compactMap { $0 }.joined(separator: "\n").nonEmpty ?? detail
            )
        }
    }

    private func internetSharingCheck() -> SecurityCheck {
        let title = "Internet Sharing"
        guard FileManager.default.fileExists(atPath: natPreferences.path) else {
            return SecurityCheck(id: .internetSharing, title: title, state: .disabled,
                                 detail: "Internet Sharing has never been configured.", expectation: .off,
                                 evidence: "\(natPreferences.path) does not exist.")
        }
        guard let preferences = Self.plist(at: natPreferences) else {
            return SecurityCheck(id: .internetSharing, title: title, state: .unknown,
                                 detail: "The Internet Sharing configuration could not be read.", expectation: .off)
        }
        let nat = preferences["NAT"] as? [String: Any]
        let enabled = (nat?["Enabled"] as? NSNumber)?.boolValue ?? false
        return SecurityCheck(id: .internetSharing, title: title, state: enabled ? .enabled : .disabled,
                             detail: enabled ? "This Mac shares its internet connection." : "Internet Sharing is off.",
                             expectation: .off, evidence: "NAT.Enabled=\(enabled ? 1 : 0)")
    }

    private func privacyCheck() -> SecurityCheck {
        let title = "Privacy permissions"
        var grants: [PrivacyGrant] = []
        var failures: [String] = []
        for database in privacyDatabases {
            do { grants += try PrivacyDatabaseReader.allowedGrants(at: database) }
            catch { failures.append("\(database.path): \(error.localizedDescription)") }
        }
        guard failures.count < privacyDatabases.count else {
            return SecurityCheck(
                id: .privacyPermissions, title: title, state: .unknown,
                detail: "Full Disk Access is not granted to KillSwitch, or the TCC database is unavailable. KillSwitch never changes privacy settings.",
                expectation: .informational, evidence: failures.joined(separator: "\n")
            )
        }
        let reviewed = grants.filter { SecurityPostureParser.reviewedPrivacyServices[$0.service] != nil }
        let summary = SecurityPostureParser.privacySummary(grants)
        return SecurityCheck(
            id: .privacyPermissions, title: title, state: reviewed.isEmpty ? .disabled : .enabled,
            detail: reviewed.isEmpty ? "No sensitive privacy grants were found." : "\(Set(reviewed.map(\.client)).count) app(s) hold sensitive privacy grants.",
            expectation: .informational,
            evidence: summary + (failures.isEmpty ? "" : "\nNot read: " + failures.joined(separator: "; "))
        )
    }

    private func launchItemsCheck() -> SecurityCheck {
        let manager = FileManager.default
        var items: [String] = []
        var failures: [String] = []
        for directory in launchDirectories where manager.fileExists(atPath: directory.path) {
            do {
                for name in try manager.contentsOfDirectory(atPath: directory.path).sorted()
                where name.hasSuffix(".plist") && !name.hasPrefix("com.apple.") {
                    items.append(directory.appendingPathComponent(name).path)
                }
            } catch { failures.append("\(directory.path): \(error.localizedDescription)") }
        }
        if !failures.isEmpty && items.isEmpty {
            return SecurityCheck(id: .thirdPartyLaunchItems, title: "Third-party launch agents and daemons", state: .unknown,
                                 detail: "Launch folders could not be listed.", expectation: .informational,
                                 evidence: failures.joined(separator: "\n"))
        }
        return SecurityCheck(
            id: .thirdPartyLaunchItems, title: "Third-party launch agents and daemons",
            state: items.isEmpty ? .disabled : .enabled,
            detail: items.isEmpty ? "No third-party launch agents or daemons are installed." : "\(items.count) launch item(s) from other developers start automatically.",
            expectation: .informational,
            evidence: (items + failures.map { "Not listed: \($0)" }).joined(separator: "\n").nonEmpty ?? "No items."
        )
    }

    private func check(
        _ id: SecurityCheckID, _ title: String, _ command: SoftwareCommand,
        parse: (String) -> SecurityCheckState, recommendedOn: Bool = true,
        expectation: SecurityExpectation? = nil, fullDetail: Bool = false
    ) -> SecurityCheck {
        do {
            let result = try runner.run(command)
            let text = (result.output + "\n" + result.error).trimmingCharacters(in: .whitespacesAndNewlines)
            let state = parse(text)
            let detail = state == .unknown
                ? "Unrecognized \(command.displayString) output (status \(result.status)): \(text.isEmpty ? "no output" : text)"
                : fullDetail ? text.components(separatedBy: .newlines).joined(separator: ", ")
                : text.components(separatedBy: .newlines).first ?? text
            return SecurityCheck(id: id, title: title, state: state, detail: detail, recommendedOn: recommendedOn,
                                 expectation: expectation, evidence: "$ \(command.displayString)\n\(text)")
        } catch {
            return SecurityCheck(id: id, title: title, state: .unknown, detail: error.localizedDescription,
                                 recommendedOn: recommendedOn, expectation: expectation)
        }
    }

    static func plist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}

/// Reads allowed grants from a TCC database copy; macOS requires Full Disk Access for the original.
public enum PrivacyDatabaseReader {
    public struct ReadError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static func allowedGrants(at url: URL) throws -> [PrivacyGrant] {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("KillSwitch-TCC-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("TCC.db")
        try manager.copyItem(at: url, to: copy)
        for suffix in ["-wal", "-shm"] where manager.fileExists(atPath: url.path + suffix) {
            try manager.copyItem(atPath: url.path + suffix, toPath: copy.path + suffix)
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2(copy.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw ReadError(message: "The privacy database could not be opened.")
        }
        defer { sqlite3_close(database) }
        // macOS 11 and later use auth_value (2 = allowed); older versions use allowed = 1.
        let queries = ["SELECT service, client FROM access WHERE auth_value = 2",
                       "SELECT service, client FROM access WHERE allowed = 1"]
        for sql in queries {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { continue }
            defer { sqlite3_finalize(statement) }
            var grants: [PrivacyGrant] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let service = sqlite3_column_text(statement, 0), let client = sqlite3_column_text(statement, 1) {
                    grants.append(PrivacyGrant(service: String(cString: service), client: String(cString: client)))
                }
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else {
                throw ReadError(message: String(cString: sqlite3_errmsg(database)))
            }
            return grants
        }
        throw ReadError(message: "The privacy database has an unrecognized layout.")
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
