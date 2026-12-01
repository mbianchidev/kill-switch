import BaselineCore
import Darwin
import Foundation
import InstallCore
import SoftwareInventoryCore
import StartupCore
import SystemConfiguration
import SystemMetricsCore

/// Captures this Mac's inventory into a baseline with existing read-only services. Home folder paths are
/// written as `~` so baselines from different accounts and Macs compare cleanly. Serial numbers and
/// hardware UUIDs are never captured.
enum BaselineCollector {
    static func capture(name: String, date: Date = Date()) -> Baseline {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func portable(_ text: String) -> String {
            text.replacingOccurrences(of: home + "/", with: "~/").replacingOccurrences(of: home, with: "~")
        }
        let kernel = SystemDetailsReader.kernel()
        let model = SystemDetailsReader.sysctlString("hw.model")
        var sections: [BaselineSection] = []

        var systemItems = [
            BaselineItem(key: "macOS", value: [kernel.productVersion, kernel.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")),
            BaselineItem(key: "Kernel release", value: SystemDetailsReader.sysctlString("kern.osrelease") ?? "Unavailable"),
            BaselineItem(key: "Model", value: model ?? "Unavailable"),
            BaselineItem(key: "Processor", value: SystemDetailsReader.sysctlString("machdep.cpu.brand_string") ?? "Unavailable"),
            BaselineItem(key: "Physical memory", value: SystemDetailsReader.sysctlInteger("hw.memsize").map {
                ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory)
            } ?? "Unavailable")
        ]
        var systemNote: String?
        do {
            let result = try CommandRunner.run("/usr/sbin/system_profiler", arguments: ["-json", "-detailLevel", "mini", "SPHardwareDataType"],
                                               outputDecoding: .lossyUTF8)
            let hardware = try SystemDetailsParser.parseProfiler(Data(result.standardOutput.utf8))
            if let firmware = hardware.firmwareVersion { systemItems.append(BaselineItem(key: "System firmware", value: firmware)) }
            if let loader = hardware.osLoaderVersion { systemItems.append(BaselineItem(key: "OS loader", value: loader)) }
        } catch {
            systemNote = "Firmware versions were unavailable: \(error.localizedDescription)"
        }
        sections.append(BaselineSection(section: .system, items: systemItems, note: systemNote))

        let posture = SecurityPostureService()
        sections.append(BaselineSection(section: .security, items: posture.checks().map {
            BaselineItem(key: $0.title, value: $0.status.rawValue)
        }))

        let startup = StartupService(
            home: URL(fileURLWithPath: home), currentUID: getuid(),
            stateDirectory: URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/KillSwitch/StartupBackups")
        ).scan()
        sections.append(BaselineSection(
            section: .startup,
            items: startup.items.map { item in
                BaselineItem(key: "\(item.kind.rawValue) · \(item.domain.label) · \(portable(item.name))",
                             value: "\(item.state.rawValue) · \(portable(item.command))")
            },
            note: startup.warnings.isEmpty ? nil : startup.warnings.map(portable).joined(separator: "\n")
        ))

        let persistence = PersistenceScanner().scan(date: date)
        sections.append(BaselineSection(
            section: .persistence,
            items: persistence.records.values.map { BaselineItem(key: portable($0.path), value: $0.fingerprint ?? "Unreadable") },
            error: persistence.unreadable.isEmpty ? nil
                : "Unreadable locations: " + persistence.unreadable.keys.sorted().map(portable).joined(separator: ", ")
        ))

        if let extensions = posture.systemExtensions() {
            sections.append(BaselineSection(section: .systemExtensions, items: extensions.map {
                BaselineItem(key: $0.bundleID, value: "\($0.version ?? "unknown version") [\($0.state)] team \($0.teamID)")
            }))
        } else {
            sections.append(BaselineSection(section: .systemExtensions, items: [], error: "systemextensionsctl output could not be read."))
        }

        sections.append(listeningPorts())

        let applications = ApplicationScanner().scan()
        sections.append(BaselineSection(
            section: .applications,
            items: applications.applications.map {
                BaselineItem(key: $0.bundleIdentifier ?? portable($0.path), value: $0.version ?? "unknown version")
            },
            note: applications.failures.isEmpty ? nil : applications.failures.map(portable).joined(separator: "\n")
        ))

        if let installation = HomebrewInstallation.locate() {
            do {
                let packages = try HomebrewService(installation: installation).loadPackages()
                sections.append(BaselineSection(section: .homebrew, items: packages.map {
                    BaselineItem(key: "\($0.kind.title.lowercased()) \($0.fullName)", value: $0.installedVersion ?? "unknown version")
                }))
            } catch {
                sections.append(BaselineSection(section: .homebrew, items: [], error: "Homebrew packages could not be listed: \(error.localizedDescription)"))
            }
        } else {
            sections.append(BaselineSection(section: .homebrew, items: [], note: "Homebrew is not installed."))
        }

        let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?
        return Baseline(
            name: name, createdAt: date,
            machine: BaselineMachine(computerName: computerName, model: model, operatingSystem: kernel.productVersion),
            sections: sections
        )
    }

    /// TCP listeners visible to this account; other users' and root's sockets need administrator access.
    private static func listeningPorts() -> BaselineSection {
        let note = "Lists TCP listeners owned by this account; other accounts' listeners are not visible without administrator access."
        do {
            let arguments = try ProcessInspectionParser.arguments(listenersOnly: true)
            let result = try CommandRunner.run("/usr/sbin/lsof", arguments: arguments, environment: ["LC_ALL": "en_US.UTF-8"])
            let standardError = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            // lsof exits with 1 when nothing matches or some processes are not readable.
            guard result.succeeded || (result.status == 1 && (standardError.isEmpty || !result.standardOutput.isEmpty)) else {
                return BaselineSection(section: .listeningPorts, items: [],
                                       error: "lsof exited with status \(result.status): \(standardError)")
            }
            let snapshot = ProcessInspectionParser.parseLsof(Data(result.standardOutput.utf8))
            let items = snapshot.connections.filter(\.isListening).map {
                BaselineItem(key: "\($0.protocolName) \($0.local)", value: $0.process)
            }
            return BaselineSection(section: .listeningPorts, items: items, note: note)
        } catch {
            return BaselineSection(section: .listeningPorts, items: [], error: "Listening ports could not be read: \(error.localizedDescription)")
        }
    }
}
