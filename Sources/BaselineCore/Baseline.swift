import Foundation

public enum BaselineSectionID: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case security
    case startup
    case persistence
    case systemExtensions
    case listeningPorts
    case applications
    case homebrew

    public var id: Self { self }

    public var title: String {
        switch self {
        case .system: return "System"
        case .security: return "Security posture"
        case .startup: return "Startup items"
        case .persistence: return "Persistence files"
        case .systemExtensions: return "System extensions"
        case .listeningPorts: return "Listening ports"
        case .applications: return "Applications"
        case .homebrew: return "Homebrew"
        }
    }
}

/// One inventoried fact. Keys are unique within a section; values are compared exactly.
public struct BaselineItem: Codable, Equatable, Sendable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct BaselineSection: Codable, Equatable, Identifiable, Sendable {
    public var id: BaselineSectionID { section }
    public let section: BaselineSectionID
    public let items: [BaselineItem]
    /// Set when the section could not be captured completely; such sections are not compared.
    public let error: String?
    /// A limitation that does not prevent comparison, such as only seeing the current user's processes.
    public let note: String?

    public init(section: BaselineSectionID, items: [BaselineItem], error: String? = nil, note: String? = nil) {
        self.section = section
        // Duplicate keys keep their first value so comparisons stay deterministic.
        var seen = Set<String>()
        self.items = items.filter { seen.insert($0.key).inserted }.sorted { $0.key < $1.key }
        self.error = error
        self.note = note
    }
}

public struct BaselineMachine: Codable, Equatable, Sendable {
    public let computerName: String?
    public let model: String?
    public let operatingSystem: String?

    public init(computerName: String?, model: String?, operatingSystem: String?) {
        self.computerName = computerName
        self.model = model
        self.operatingSystem = operatingSystem
    }

    public var summary: String {
        [computerName, model, operatingSystem.map { "macOS \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }
}

public struct Baseline: Codable, Equatable, Identifiable, Sendable {
    public static let currentFormat = 1
    public let format: Int
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let machine: BaselineMachine
    public let sections: [BaselineSection]

    public init(id: UUID = UUID(), name: String, createdAt: Date, machine: BaselineMachine, sections: [BaselineSection]) {
        format = Self.currentFormat
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.machine = machine
        self.sections = sections
    }

    public func section(_ id: BaselineSectionID) -> BaselineSection? { sections.first { $0.section == id } }

    public var itemCount: Int { sections.reduce(0) { $0 + $1.items.count } }

    public func renamed(_ name: String, id: UUID = UUID()) -> Baseline {
        Baseline(id: id, name: name, createdAt: createdAt, machine: machine, sections: sections)
    }
}

public enum BaselineDriftKind: String, Codable, CaseIterable, Sendable {
    case added = "Added"
    case removed = "Removed"
    case changed = "Changed"
}

public struct BaselineDrift: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(section.rawValue)/\(kind.rawValue)/\(key)" }
    public let section: BaselineSectionID
    public let kind: BaselineDriftKind
    public let key: String
    public let baselineValue: String?
    public let currentValue: String?
}

public struct BaselineSectionReport: Codable, Equatable, Identifiable, Sendable {
    public var id: BaselineSectionID { section }
    public let section: BaselineSectionID
    public let compared: Bool
    /// Why the section was not compared.
    public let reason: String?
    public let drift: [BaselineDrift]
    public let unchanged: Int

    public func count(_ kind: BaselineDriftKind) -> Int { drift.filter { $0.kind == kind }.count }
}

public struct BaselineReference: Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let machine: BaselineMachine

    public init(_ baseline: Baseline) {
        id = baseline.id
        name = baseline.name
        createdAt = baseline.createdAt
        machine = baseline.machine
    }
}

public struct BaselineDriftReport: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let base: BaselineReference
    public let against: BaselineReference
    public let sections: [BaselineSectionReport]

    public var drift: [BaselineDrift] { sections.flatMap(\.drift) }
    public func count(_ kind: BaselineDriftKind) -> Int { sections.reduce(0) { $0 + $1.count(kind) } }
    public var notCompared: Int { sections.filter { !$0.compared }.count }
    public var hasDrift: Bool { !drift.isEmpty }
}

public enum BaselineComparator {
    public static func compare(_ base: Baseline, against current: Baseline, date: Date = Date()) -> BaselineDriftReport {
        let sections = BaselineSectionID.allCases.map { id -> BaselineSectionReport in
            let old = base.section(id)
            let new = current.section(id)
            guard let old, let new else {
                return BaselineSectionReport(section: id, compared: false,
                                             reason: old == nil ? "Not captured in \(base.name)." : "Not captured in \(current.name).",
                                             drift: [], unchanged: 0)
            }
            if let error = old.error ?? new.error {
                return BaselineSectionReport(section: id, compared: false, reason: error, drift: [], unchanged: 0)
            }
            let before = Dictionary(old.items.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            let after = Dictionary(new.items.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
            var drift: [BaselineDrift] = []
            var unchanged = 0
            for key in Set(before.keys).union(after.keys).sorted() {
                switch (before[key], after[key]) {
                case (nil, let value?):
                    drift.append(BaselineDrift(section: id, kind: .added, key: key, baselineValue: nil, currentValue: value))
                case (let value?, nil):
                    drift.append(BaselineDrift(section: id, kind: .removed, key: key, baselineValue: value, currentValue: nil))
                case (let previous?, let next?) where previous != next:
                    drift.append(BaselineDrift(section: id, kind: .changed, key: key, baselineValue: previous, currentValue: next))
                default:
                    unchanged += 1
                }
            }
            return BaselineSectionReport(section: id, compared: true, reason: nil, drift: drift, unchanged: unchanged)
        }
        return BaselineDriftReport(generatedAt: date, base: BaselineReference(base), against: BaselineReference(current), sections: sections)
    }
}

public struct BaselineFormatError: LocalizedError, Equatable {
    public let message: String
    public init(message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum BaselineCodec {
    public static let maximumImportBytes = 32 * 1_048_576

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encode(_ baseline: Baseline) throws -> Data { try encoder().encode(baseline) }

    public static func encode(_ report: BaselineDriftReport) throws -> Data { try encoder().encode(report) }

    /// Decodes a baseline exported from KillSwitch on this or another Mac, rejecting unsupported or oversized files.
    public static func decode(_ data: Data) throws -> Baseline {
        guard data.count <= maximumImportBytes else {
            throw BaselineFormatError(message: "The baseline file is larger than \(maximumImportBytes / 1_048_576) MB.")
        }
        let baseline: Baseline
        do {
            baseline = try decoder().decode(Baseline.self, from: data)
        } catch {
            throw BaselineFormatError(message: "This is not a KillSwitch baseline file: \(error.localizedDescription)")
        }
        guard baseline.format == Baseline.currentFormat else {
            throw BaselineFormatError(message: "Baseline format \(baseline.format) is not supported by this version of KillSwitch.")
        }
        guard !baseline.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BaselineFormatError(message: "The baseline has no name.")
        }
        // Re-normalize sections so imported files obey the same uniqueness and ordering rules.
        return Baseline(id: baseline.id, name: baseline.name, createdAt: baseline.createdAt, machine: baseline.machine,
                        sections: baseline.sections.map {
                            BaselineSection(section: $0.section, items: $0.items, error: $0.error, note: $0.note)
                        })
    }

    public static func decodeReport(_ data: Data) throws -> BaselineDriftReport {
        try decoder().decode(BaselineDriftReport.self, from: data)
    }

    public static func markdown(_ report: BaselineDriftReport) -> String {
        let formatter = ISO8601DateFormatter()
        var lines = [
            "# Baseline drift report",
            "",
            "- Baseline: **\(escape(report.base.name))** (\(formatter.string(from: report.base.createdAt))) \(escape(report.base.machine.summary))",
            "- Compared with: **\(escape(report.against.name))** (\(formatter.string(from: report.against.createdAt))) \(escape(report.against.machine.summary))",
            "- Generated: \(formatter.string(from: report.generatedAt))",
            "",
            "| Added | Removed | Changed | Not compared |",
            "| ---: | ---: | ---: | ---: |",
            "| \(report.count(.added)) | \(report.count(.removed)) | \(report.count(.changed)) | \(report.notCompared) |",
            ""
        ]
        for section in report.sections {
            lines.append("## \(section.section.title)")
            lines.append("")
            guard section.compared else {
                lines.append("Not compared: \(escape(section.reason ?? "unavailable"))")
                lines.append("")
                continue
            }
            if section.drift.isEmpty {
                lines.append("No drift (\(section.unchanged) unchanged).")
                lines.append("")
                continue
            }
            lines.append("| Change | Item | Baseline | Current |")
            lines.append("| --- | --- | --- | --- |")
            for drift in section.drift {
                lines.append("| \(drift.kind.rawValue) | \(cell(drift.key)) | \(cell(drift.baselineValue ?? "")) | \(cell(drift.currentValue ?? "")) |")
            }
            lines.append("")
            lines.append("\(section.unchanged) unchanged.")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func cell(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

public struct BaselineSettings: Codable, Equatable, Sendable {
    public var goldenID: UUID?
    public var dailyComparison: Bool
    public var lastDailyRun: Date?

    public init(goldenID: UUID? = nil, dailyComparison: Bool = false, lastDailyRun: Date? = nil) {
        self.goldenID = goldenID
        self.dailyComparison = dailyComparison
        self.lastDailyRun = lastDailyRun
    }

    public static let dailyInterval: TimeInterval = 86_400

    /// Daily comparison runs when enabled with a golden baseline, at most once per day.
    public func isDailyComparisonDue(now: Date) -> Bool {
        guard dailyComparison, goldenID != nil else { return false }
        guard let lastDailyRun else { return true }
        return now.timeIntervalSince(lastDailyRun) >= Self.dailyInterval || lastDailyRun > now
    }
}

/// Stores baselines, settings, and the latest daily report as private JSON files.
public struct BaselineLibrary: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var baselinesDirectory: URL { directory.appendingPathComponent("Baselines", isDirectory: true) }
    private var settingsURL: URL { directory.appendingPathComponent("settings.json") }
    private var dailyReportURL: URL { directory.appendingPathComponent("daily-report.json") }

    public func list() throws -> (baselines: [Baseline], failures: [String]) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: baselinesDirectory.path) else { return ([], []) }
        var baselines: [Baseline] = []
        var failures: [String] = []
        for name in try manager.contentsOfDirectory(atPath: baselinesDirectory.path).sorted() where name.hasSuffix(".json") {
            let url = baselinesDirectory.appendingPathComponent(name)
            do { baselines.append(try BaselineCodec.decode(Data(contentsOf: url))) }
            catch { failures.append("\(name): \(error.localizedDescription)") }
        }
        return (baselines.sorted { $0.createdAt > $1.createdAt }, failures)
    }

    public func save(_ baseline: Baseline) throws {
        try write(BaselineCodec.encode(baseline), to: baselinesDirectory.appendingPathComponent("\(baseline.id.uuidString).json"))
    }

    public func delete(_ id: UUID) throws {
        let url = baselinesDirectory.appendingPathComponent("\(id.uuidString).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func loadSettings() throws -> BaselineSettings {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return BaselineSettings() }
        return try BaselineCodec.decoder().decode(BaselineSettings.self, from: Data(contentsOf: settingsURL))
    }

    public func save(_ settings: BaselineSettings) throws {
        try write(BaselineCodec.encoder().encode(settings), to: settingsURL)
    }

    public func loadDailyReport() throws -> BaselineDriftReport? {
        guard FileManager.default.fileExists(atPath: dailyReportURL.path) else { return nil }
        return try BaselineCodec.decodeReport(Data(contentsOf: dailyReportURL))
    }

    public func saveDailyReport(_ report: BaselineDriftReport) throws {
        try write(BaselineCodec.encode(report), to: dailyReportURL)
    }

    private func write(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        let parent = url.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for folder in Set([directory.path, parent.path]) {
            let attributes = try manager.attributesOfItem(atPath: folder)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw BaselineFormatError(message: "Refusing a linked or non-directory baseline location: \(folder)")
            }
        }
        try data.write(to: url, options: [.atomic])
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
