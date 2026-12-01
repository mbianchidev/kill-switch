import CryptoKit
import Darwin
import Foundation
import Security

public enum PersistenceLocationKind: String, CaseIterable, Codable, Sendable {
    case launchAgent = "Launch agent"
    case launchDaemon = "Launch daemon"
    case privilegedHelper = "Privileged helper"
    case startupItem = "Legacy startup item"
    case authorizationPlugin = "Authorization plug-in"
    case scriptingAddition = "Scripting addition"
    case kernelExtension = "Kernel extension"
    case periodicScript = "Periodic script"
}

public struct PersistenceLocation: Codable, Equatable, Sendable {
    public let path: String
    public let kind: PersistenceLocationKind
    public let isUserScope: Bool

    public init(path: String, kind: PersistenceLocationKind, isUserScope: Bool) {
        self.path = path
        self.kind = kind
        self.isUserScope = isUserScope
    }

    /// Folders where software commonly installs things that start automatically or run with privileges.
    public static func defaults(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [PersistenceLocation] {
        [
            PersistenceLocation(path: home.appendingPathComponent("Library/LaunchAgents").path, kind: .launchAgent, isUserScope: true),
            PersistenceLocation(path: "/Library/LaunchAgents", kind: .launchAgent, isUserScope: false),
            PersistenceLocation(path: "/Library/LaunchDaemons", kind: .launchDaemon, isUserScope: false),
            PersistenceLocation(path: "/Library/PrivilegedHelperTools", kind: .privilegedHelper, isUserScope: false),
            PersistenceLocation(path: "/Library/StartupItems", kind: .startupItem, isUserScope: false),
            PersistenceLocation(path: "/Library/Security/SecurityAgentPlugins", kind: .authorizationPlugin, isUserScope: false),
            PersistenceLocation(path: "/Library/ScriptingAdditions", kind: .scriptingAddition, isUserScope: false),
            PersistenceLocation(path: home.appendingPathComponent("Library/ScriptingAdditions").path, kind: .scriptingAddition, isUserScope: true),
            PersistenceLocation(path: "/Library/Extensions", kind: .kernelExtension, isUserScope: false),
            PersistenceLocation(path: "/etc/periodic/daily", kind: .periodicScript, isUserScope: false),
            PersistenceLocation(path: "/etc/periodic/weekly", kind: .periodicScript, isUserScope: false),
            PersistenceLocation(path: "/etc/periodic/monthly", kind: .periodicScript, isUserScope: false)
        ]
    }
}

/// A persistence file or bundle as last seen. Content is fingerprinted so in-place edits are detected.
public struct PersistenceFileRecord: Codable, Equatable, Sendable {
    public let path: String
    public let kind: PersistenceLocationKind
    public let isDirectory: Bool
    public let isSymbolicLink: Bool
    public let size: UInt64?
    public let modified: Date?
    public let owner: UInt32?
    public let permissions: Int?
    /// SHA-256 of the file, or of a bundle's file listing; nil when unreadable.
    public let fingerprint: String?
    /// The program a launch definition starts, when it names one.
    public let program: String?
    public let arguments: [String]
    public let label: String?

    public init(
        path: String, kind: PersistenceLocationKind, isDirectory: Bool, isSymbolicLink: Bool, size: UInt64?,
        modified: Date?, owner: UInt32?, permissions: Int?, fingerprint: String?, program: String?,
        arguments: [String], label: String?
    ) {
        self.path = path
        self.kind = kind
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.size = size
        self.modified = modified
        self.owner = owner
        self.permissions = permissions
        self.fingerprint = fingerprint
        self.program = program
        self.arguments = arguments
        self.label = label
    }

    public var name: String { label ?? URL(fileURLWithPath: path).lastPathComponent }

    /// The executable worth assessing: the launched program, or the file or bundle itself.
    public var assessedPath: String {
        if let program, let script = PersistenceEnricher.scriptArgument(program: program, arguments: arguments) { return script }
        return program ?? path
    }
}

public struct PersistenceInventory: Codable, Equatable, Sendable {
    public let date: Date
    public let records: [String: PersistenceFileRecord]
    /// Locations that exist but could not be listed, with the reason.
    public let unreadable: [String: String]

    public init(date: Date, records: [String: PersistenceFileRecord], unreadable: [String: String]) {
        self.date = date
        self.records = records
        self.unreadable = unreadable
    }
}

public enum PersistenceChangeKind: String, Codable, Sendable {
    case added = "Added"
    case removed = "Removed"
    case modified = "Modified"
}

public enum SignatureStatus: String, Codable, Sendable {
    case valid = "Signed"
    case unsigned = "Unsigned"
    case invalid = "Invalid signature"
    case unavailable = "Unavailable"
}

public enum NotarizationStatus: String, Codable, Sendable {
    case notarized = "Notarized"
    case notNotarized = "Not notarized"
    case apple = "Apple software"
    case unknown = "Unknown"
}

public struct CodeSignatureSummary: Codable, Equatable, Sendable {
    public let status: SignatureStatus
    public let identifier: String?
    public let teamID: String?
    public let authority: String?
    public let isApple: Bool
    public let notarization: NotarizationStatus
    public let message: String?

    public init(
        status: SignatureStatus, identifier: String?, teamID: String?, authority: String?, isApple: Bool,
        notarization: NotarizationStatus, message: String?
    ) {
        self.status = status
        self.identifier = identifier
        self.teamID = teamID
        self.authority = authority
        self.isApple = isApple
        self.notarization = notarization
        self.message = message
    }
}

public struct QuarantineInfo: Codable, Equatable, Sendable {
    public let raw: String
    public let agent: String?
    public let date: Date?

    /// Parses `com.apple.quarantine` values such as `0083;65a1b2c3;Safari;UUID`.
    public static func parse(_ raw: String) -> QuarantineInfo {
        let fields = raw.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        let date = fields.count > 1 ? UInt32(fields[1], radix: 16).map { Date(timeIntervalSince1970: TimeInterval($0)) } : nil
        let agent = fields.count > 2 && !fields[2].isEmpty ? fields[2] : nil
        return QuarantineInfo(raw: raw, agent: agent, date: date)
    }
}

public struct LocationAssessment: Codable, Equatable, Sendable {
    public let category: String
    public let isUnusual: Bool
    public let reason: String?

    public static func assess(_ path: String, home: String) -> LocationAssessment {
        let lower = path.lowercased()
        let components = URL(fileURLWithPath: path).pathComponents
        if let hidden = components.dropFirst().dropLast().first(where: { $0.hasPrefix(".") }) {
            return LocationAssessment(category: "Hidden folder", isUnusual: true, reason: "Inside the hidden folder \(hidden).")
        }
        for prefix in ["/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/private/var/folders/", "/var/folders/"]
        where lower.hasPrefix(prefix) {
            return LocationAssessment(category: "Temporary folder", isUnusual: true, reason: "Temporary folders are cleared and rarely hold startup programs.")
        }
        if lower.hasPrefix("/users/shared/") {
            return LocationAssessment(category: "Shared folder", isUnusual: true, reason: "Every account can write to /Users/Shared.")
        }
        for folder in ["Downloads", "Desktop", "Documents"] where path.hasPrefix(home + "/" + folder + "/") {
            return LocationAssessment(category: folder, isUnusual: true, reason: "Programs rarely start from the \(folder) folder.")
        }
        for prefix in ["/System/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/usr/lib/", "/bin/", "/sbin/"] where path.hasPrefix(prefix) {
            return LocationAssessment(category: "macOS system", isUnusual: false, reason: nil)
        }
        if path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") {
            return LocationAssessment(category: "Applications", isUnusual: false, reason: nil)
        }
        if path.hasPrefix("/opt/homebrew/") || path.hasPrefix("/usr/local/") {
            return LocationAssessment(category: "Homebrew or local tools", isUnusual: false, reason: nil)
        }
        if path.hasPrefix("/Library/") { return LocationAssessment(category: "System library", isUnusual: false, reason: nil) }
        if path.hasPrefix(home + "/Library/") { return LocationAssessment(category: "User library", isUnusual: false, reason: nil) }
        if path.hasPrefix(home + "/") { return LocationAssessment(category: "Home folder", isUnusual: false, reason: nil) }
        return LocationAssessment(category: "Other", isUnusual: false, reason: nil)
    }
}

public struct PersistenceEnrichment: Codable, Equatable, Sendable {
    public let assessedPath: String
    public let exists: Bool
    public let signature: CodeSignatureSummary?
    public let quarantine: QuarantineInfo?
    public let location: LocationAssessment
    /// Set when the launch definition runs a script through an interpreter.
    public let interpreter: String?

    public init(
        assessedPath: String, exists: Bool, signature: CodeSignatureSummary?, quarantine: QuarantineInfo?,
        location: LocationAssessment, interpreter: String?
    ) {
        self.assessedPath = assessedPath
        self.exists = exists
        self.signature = signature
        self.quarantine = quarantine
        self.location = location
        self.interpreter = interpreter
    }

    /// Reasons worth a closer look, most important first.
    public var concerns: [String] {
        var result: [String] = []
        if !exists { result.append("The program it starts does not exist.") }
        if let signature {
            switch signature.status {
            case .unsigned: result.append("The program is not code signed.")
            case .invalid: result.append("The code signature is invalid\(signature.message.map { ": \($0)" } ?? ".")")
            case .valid where signature.notarization == .notNotarized: result.append("The program is signed but not notarized.")
            default: break
            }
        }
        if let reason = location.reason, location.isUnusual { result.append(reason) }
        if let quarantine { result.append("Downloaded\(quarantine.agent.map { " by \($0)" } ?? "") and still quarantined.") }
        if let interpreter { result.append("Runs a script through \(interpreter).") }
        return result
    }
}

public struct PersistenceEvent: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let change: PersistenceChangeKind
    public let path: String
    public let kind: PersistenceLocationKind
    public let previous: PersistenceFileRecord?
    public let current: PersistenceFileRecord?
    public let enrichment: PersistenceEnrichment?
    public var acknowledged: Bool

    public init(
        id: UUID = UUID(), date: Date, change: PersistenceChangeKind, path: String, kind: PersistenceLocationKind,
        previous: PersistenceFileRecord?, current: PersistenceFileRecord?, enrichment: PersistenceEnrichment?,
        acknowledged: Bool = false
    ) {
        self.id = id
        self.date = date
        self.change = change
        self.path = path
        self.kind = kind
        self.previous = previous
        self.current = current
        self.enrichment = enrichment
        self.acknowledged = acknowledged
    }

    public var name: String { current?.name ?? previous?.name ?? URL(fileURLWithPath: path).lastPathComponent }

    /// What changed in a modified record.
    public var differences: [String] {
        guard let previous, let current else { return [] }
        var result: [String] = []
        if previous.fingerprint != current.fingerprint { result.append("content") }
        if previous.program != current.program || previous.arguments != current.arguments { result.append("launched program") }
        if previous.owner != current.owner { result.append("owner") }
        if previous.permissions != current.permissions { result.append("permissions") }
        if previous.isSymbolicLink != current.isSymbolicLink { result.append("link") }
        return result
    }
}

public enum PersistenceDiff {
    public struct Change: Equatable, Sendable {
        public let kind: PersistenceChangeKind
        public let path: String
        public let previous: PersistenceFileRecord?
        public let current: PersistenceFileRecord?
    }

    /// Compares inventories. Only content, program, owner, permission, and link changes count as modifications;
    /// a touched timestamp alone does not. Paths in now-unreadable locations are not reported as removed.
    public static func changes(from old: PersistenceInventory, to new: PersistenceInventory) -> [Change] {
        var result: [Change] = []
        for (path, record) in new.records.sorted(by: { $0.key < $1.key }) {
            guard let previous = old.records[path] else {
                result.append(Change(kind: .added, path: path, previous: nil, current: record))
                continue
            }
            if previous.fingerprint != record.fingerprint || previous.program != record.program
                || previous.arguments != record.arguments || previous.owner != record.owner
                || previous.permissions != record.permissions || previous.isSymbolicLink != record.isSymbolicLink {
                result.append(Change(kind: .modified, path: path, previous: previous, current: record))
            }
        }
        for (path, record) in old.records.sorted(by: { $0.key < $1.key }) where new.records[path] == nil {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            guard new.unreadable[parent] == nil else { continue }
            result.append(Change(kind: .removed, path: path, previous: record, current: nil))
        }
        return result
    }
}

/// Lists persistence locations without following links or changing anything.
public struct PersistenceScanner: Sendable {
    public static let maximumHashedBytes: UInt64 = 64 * 1_048_576
    public static let maximumBundleEntries = 2_000
    public let locations: [PersistenceLocation]

    public init(locations: [PersistenceLocation] = PersistenceLocation.defaults()) {
        self.locations = locations
    }

    public func scan(date: Date = Date()) -> PersistenceInventory {
        let manager = FileManager.default
        var records: [String: PersistenceFileRecord] = [:]
        var unreadable: [String: String] = [:]
        for location in locations {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: location.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            do {
                for name in try manager.contentsOfDirectory(atPath: location.path) where name != ".DS_Store" && name != ".localized" {
                    let path = (location.path as NSString).appendingPathComponent(name)
                    records[path] = record(path: path, kind: location.kind)
                }
            } catch {
                unreadable[location.path] = error.localizedDescription
            }
        }
        return PersistenceInventory(date: date, records: records, unreadable: unreadable)
    }

    func record(path: String, kind: PersistenceLocationKind) -> PersistenceFileRecord {
        let manager = FileManager.default
        let attributes = try? manager.attributesOfItem(atPath: path)
        let type = attributes?[.type] as? FileAttributeType
        let isLink = type == .typeSymbolicLink
        let isDirectory = type == .typeDirectory
        var fingerprint: String?
        var program: String?
        var arguments: [String] = []
        var label: String?
        if isLink {
            fingerprint = (try? manager.destinationOfSymbolicLink(atPath: path)).map { Self.hash(Data(("link:" + $0).utf8)) }
        } else if isDirectory {
            fingerprint = Self.bundleFingerprint(path)
        } else if let size = (attributes?[.size] as? NSNumber)?.uint64Value, size <= Self.maximumHashedBytes,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            fingerprint = Self.hash(data)
            if path.hasSuffix(".plist"),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                label = plist["Label"] as? String
                arguments = plist["ProgramArguments"] as? [String] ?? []
                program = plist["Program"] as? String ?? arguments.first
            }
        }
        return PersistenceFileRecord(
            path: path, kind: kind, isDirectory: isDirectory, isSymbolicLink: isLink,
            size: (attributes?[.size] as? NSNumber)?.uint64Value, modified: attributes?[.modificationDate] as? Date,
            owner: (attributes?[.ownerAccountID] as? NSNumber)?.uint32Value,
            permissions: (attributes?[.posixPermissions] as? NSNumber)?.intValue,
            fingerprint: fingerprint, program: program, arguments: arguments, label: label
        )
    }

    /// Fingerprints a bundle by its files' relative paths, sizes, and modification times.
    static func bundleFingerprint(_ path: String) -> String? {
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [], errorHandler: { _, _ in true }
        ) else { return nil }
        var lines: [String] = []
        while let url = enumerator.nextObject() as? URL, lines.count < maximumBundleEntries {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let relative = String(url.path.dropFirst(path.count))
            lines.append("\(relative)|\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        return hash(Data(lines.sorted().joined(separator: "\n").utf8))
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public protocol CodeSignatureInspecting: Sendable {
    func inspect(_ path: String) -> CodeSignatureSummary
}

/// Uses the Security framework; no process is launched. Notarization may consult Apple's ticket service.
public struct NativeCodeSignatureInspector: CodeSignatureInspecting {
    public init() {}

    public func inspect(_ path: String) -> CodeSignatureSummary {
        var staticCode: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode)
        guard created == errSecSuccess, let code = staticCode else {
            return CodeSignatureSummary(status: .unavailable, identifier: nil, teamID: nil, authority: nil, isApple: false,
                                        notarization: .unknown, message: Self.message(created))
        }
        let validity = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), nil)
        if validity == errSecCSUnsigned {
            return CodeSignatureSummary(status: .unsigned, identifier: nil, teamID: nil, authority: nil, isApple: false,
                                        notarization: .notNotarized, message: nil)
        }
        var information: CFDictionary?
        _ = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        let info = information as? [String: Any] ?? [:]
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let authority = certificates.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        let isApple = Self.satisfies(code, "anchor apple")
        let notarization: NotarizationStatus
        if validity != errSecSuccess {
            notarization = .unknown
        } else if isApple {
            notarization = .apple
        } else {
            notarization = Self.satisfies(code, "notarized") ? .notarized : .notNotarized
        }
        return CodeSignatureSummary(
            status: validity == errSecSuccess ? .valid : .invalid,
            identifier: info[kSecCodeInfoIdentifier as String] as? String,
            teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
            authority: authority, isApple: isApple, notarization: notarization,
            message: validity == errSecSuccess ? nil : Self.message(validity)
        )
    }

    private static func satisfies(_ code: SecStaticCode, _ requirementText: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Security framework error \(status)"
    }
}

public struct PersistenceEnricher: Sendable {
    static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "python", "python3", "perl", "ruby", "osascript", "node", "env"
    ]
    private let inspector: CodeSignatureInspecting
    private let home: String
    private let quarantine: @Sendable (String) -> String?

    public init(
        inspector: CodeSignatureInspecting = NativeCodeSignatureInspector(),
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        quarantine: @escaping @Sendable (String) -> String? = PersistenceEnricher.quarantineAttribute
    ) {
        self.inspector = inspector
        self.home = home
        self.quarantine = quarantine
    }

    /// The script a definition passes to an interpreter, such as `/bin/sh /path/script.sh`, if any.
    public static func scriptArgument(program: String, arguments: [String]) -> String? {
        let name = URL(fileURLWithPath: program).lastPathComponent
        guard interpreters.contains(name) || name.hasPrefix("python") else { return nil }
        let rest = arguments.first == program ? Array(arguments.dropFirst()) : arguments
        return rest.first { $0.hasPrefix("/") && !$0.hasPrefix("-") }
    }

    public func enrich(_ record: PersistenceFileRecord) -> PersistenceEnrichment {
        let path = record.assessedPath
        let exists = FileManager.default.fileExists(atPath: path)
        let interpreter = record.program.flatMap { program in
            Self.scriptArgument(program: program, arguments: record.arguments) != nil ? URL(fileURLWithPath: program).lastPathComponent : nil
        }
        return PersistenceEnrichment(
            assessedPath: path, exists: exists,
            signature: exists ? inspector.inspect(path) : nil,
            quarantine: exists ? quarantine(path).map(QuarantineInfo.parse) : nil,
            location: LocationAssessment.assess(path, home: home), interpreter: interpreter
        )
    }

    public static let quarantineAttribute: @Sendable (String) -> String? = { path in
        let name = "com.apple.quarantine"
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0, size < 4_096 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, name, &buffer, size, 0, 0)
        guard read > 0 else { return nil }
        return String(decoding: buffer.prefix(read), as: UTF8.self)
    }
}

/// Saves the last inventory and the change log as private JSON files.
public struct PersistenceStore: Sendable {
    public static let maximumEvents = 500
    public static let retention: TimeInterval = 90 * 86_400
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var inventoryURL: URL { directory.appendingPathComponent("inventory.json") }
    private var eventsURL: URL { directory.appendingPathComponent("events.json") }

    public func loadInventory() throws -> PersistenceInventory? {
        try load(PersistenceInventory.self, from: inventoryURL)
    }

    public func loadEvents() throws -> [PersistenceEvent] {
        try load([PersistenceEvent].self, from: eventsURL) ?? []
    }

    public func save(inventory: PersistenceInventory) throws {
        try write(inventory, to: inventoryURL)
    }

    /// Keeps the newest events within the retention window and size limit.
    public func save(events: [PersistenceEvent], now: Date = Date()) throws {
        let kept = Self.trimmed(events, now: now)
        try write(kept, to: eventsURL)
    }

    public static func trimmed(_ events: [PersistenceEvent], now: Date) -> [PersistenceEvent] {
        Array(events.filter { now.timeIntervalSince($0.date) <= retention }
            .sorted { $0.date > $1.date }.prefix(maximumEvents))
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Dates use the default exact encoding so saved inventories compare equal after reloading.
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw StartupError("Refusing a linked or non-directory persistence store.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: [.atomic])
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
