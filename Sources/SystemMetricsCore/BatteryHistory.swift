import CSQLite
import Foundation

public enum BatteryHistoryRange: String, CaseIterable, Identifiable, Sendable {
    case day = "24h"
    case week = "7d"
    case month = "30d"

    public var id: Self { self }

    public var duration: TimeInterval {
        switch self {
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        }
    }

    /// Hourly buckets for a day, daily buckets otherwise.
    public var bucketDuration: TimeInterval { self == .day ? 3_600 : 86_400 }
}

public struct BatterySample: Equatable, Sendable {
    public let date: Date
    /// Charge from 0 to 100.
    public let level: Double
    public let isCharging: Bool?
    public let isExternalPower: Bool?
    public let temperatureCelsius: Double?

    public init(date: Date, level: Double, isCharging: Bool?, isExternalPower: Bool?, temperatureCelsius: Double?) {
        self.date = date
        self.level = level
        self.isCharging = isCharging
        self.isExternalPower = isExternalPower
        self.temperatureCelsius = temperatureCelsius
    }

    /// Whether the Mac was plugged in; falls back to the charging flag when the connection is not logged.
    var isPluggedIn: Bool? { isExternalPower ?? isCharging }
}

public struct ScreenStateSample: Equatable, Sendable {
    public let date: Date
    public let isOn: Bool

    public init(date: Date, isOn: Bool) {
        self.date = date
        self.isOn = isOn
    }
}

public struct BatteryChargingSession: Identifiable, Equatable, Sendable {
    public var id: Date { start }
    public let start: Date
    public let end: Date
    public let startLevel: Double
    public let endLevel: Double

    public init(start: Date, end: Date, startLevel: Double, endLevel: Double) {
        self.start = start
        self.end = end
        self.startLevel = startLevel
        self.endLevel = endLevel
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

public struct BatteryChartPoint: Identifiable, Equatable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let level: Double
    /// Points in the same segment are connected; a new segment starts after a logging gap.
    public let segment: Int
    public let isPluggedIn: Bool?
}

public struct BatteryHistoryBucket: Identifiable, Equatable, Sendable {
    public var id: Date { start }
    public let start: Date
    public let duration: TimeInterval
    /// Hours with logged data in this bucket. Measurements are nil when nothing was logged.
    public let coveredHours: Double
    public let nearFullHours: Double?
    public let onBatteryHours: Double?
    /// Charge lost per hour on battery, in percentage points. Nil without battery time.
    public let drainPerHour: Double?
    public let screenOnHours: Double?
    public let averageTemperatureCelsius: Double?
}

public struct BatteryHistorySummary: Equatable, Sendable {
    public let averageLevel: Double?
    public let lowestLevel: Double?
    public let onBatteryHours: Double
    public let onPowerHours: Double
    public let sessionCount: Int
    public let typicalPlugInLevel: Double?
    public let typicalUnplugLevel: Double?
    public let averageDrainPerHour: Double?
    public let screenOnHours: Double?
}

public struct BatteryHistory: Equatable, Sendable {
    public let range: BatteryHistoryRange
    public let start: Date
    public let end: Date
    public let points: [BatteryChartPoint]
    public let sessions: [BatteryChargingSession]
    public let buckets: [BatteryHistoryBucket]
    public let summary: BatteryHistorySummary
    public let hasScreenData: Bool
    public let hasTemperatureData: Bool
}

/// Turns PowerLog samples into charts and summaries. Time across a logging gap is not attributed to any state.
public enum BatteryHistoryAnalyzer {
    /// Longer gaps usually mean the Mac was asleep or off and nothing was logged.
    public static let maximumGap: TimeInterval = 90 * 60
    public static let nearFullLevel = 95.0
    public static let maximumChartPoints = 1_500

    public static func analyze(
        samples unsorted: [BatterySample], screen: [ScreenStateSample]?, range: BatteryHistoryRange, now: Date
    ) -> BatteryHistory {
        let end = now
        let start = end.addingTimeInterval(-range.duration)
        let samples = unsorted.filter { $0.level.isFinite && (0...100).contains($0.level) }
            .sorted { $0.date < $1.date }
        let bucketCount = Int((range.duration / range.bucketDuration).rounded())
        var covered = [Double](repeating: 0, count: bucketCount)
        var nearFull = [Double](repeating: 0, count: bucketCount)
        var onBattery = [Double](repeating: 0, count: bucketCount)
        var drained = [Double](repeating: 0, count: bucketCount)
        var screenOn = [Double](repeating: 0, count: bucketCount)
        var temperatureSums = [Double](repeating: 0, count: bucketCount)
        var temperatureCounts = [Int](repeating: 0, count: bucketCount)
        var weightedLevel = 0.0
        var totalCovered = 0.0
        var totalBattery = 0.0
        var totalPower = 0.0
        var totalDrain = 0.0

        func distribute(_ from: Date, _ to: Date, _ apply: (Int, Double) -> Void) {
            let lower = max(from, start)
            let upper = min(to, end)
            guard upper > lower else { return }
            var cursor = lower
            while cursor < upper {
                let index = min(bucketCount - 1, max(0, Int(cursor.timeIntervalSince(start) / range.bucketDuration)))
                let bucketEnd = start.addingTimeInterval(Double(index + 1) * range.bucketDuration)
                let segmentEnd = min(upper, bucketEnd)
                guard segmentEnd > cursor else { break }
                apply(index, segmentEnd.timeIntervalSince(cursor) / 3_600)
                cursor = segmentEnd
            }
        }

        for (current, next) in zip(samples, samples.dropFirst()) {
            let interval = next.date.timeIntervalSince(current.date)
            guard interval > 0, interval <= maximumGap else { continue }
            let hours = interval / 3_600
            let drop = max(0, current.level - next.level)
            distribute(current.date, next.date) { index, overlap in
                covered[index] += overlap
                totalCovered += overlap
                weightedLevel += current.level * overlap
                if current.level >= nearFullLevel { nearFull[index] += overlap }
                switch current.isPluggedIn {
                case false?:
                    onBattery[index] += overlap
                    totalBattery += overlap
                    let share = drop * overlap / hours
                    drained[index] += share
                    totalDrain += share
                case true?:
                    totalPower += overlap
                case nil:
                    break
                }
            }
        }
        for sample in samples where sample.date >= start && sample.date <= end {
            guard let temperature = sample.temperatureCelsius, temperature.isFinite else { continue }
            let index = min(bucketCount - 1, max(0, Int(sample.date.timeIntervalSince(start) / range.bucketDuration)))
            temperatureSums[index] += temperature
            temperatureCounts[index] += 1
        }
        var totalScreen = 0.0
        let screenSamples = (screen ?? []).sorted { $0.date < $1.date }
        for (offset, sample) in screenSamples.enumerated() where sample.isOn {
            let until = offset + 1 < screenSamples.count ? screenSamples[offset + 1].date : end
            distribute(sample.date, until) { index, overlap in
                screenOn[index] += overlap
                totalScreen += overlap
            }
        }

        let buckets = (0..<bucketCount).map { index -> BatteryHistoryBucket in
            let hasData = covered[index] > 0
            return BatteryHistoryBucket(
                start: start.addingTimeInterval(Double(index) * range.bucketDuration),
                duration: range.bucketDuration, coveredHours: covered[index],
                nearFullHours: hasData ? nearFull[index] : nil,
                onBatteryHours: hasData ? onBattery[index] : nil,
                drainPerHour: onBattery[index] >= 0.05 ? drained[index] / onBattery[index] : nil,
                screenOnHours: screen == nil ? nil : screenOn[index],
                averageTemperatureCelsius: temperatureCounts[index] > 0
                    ? temperatureSums[index] / Double(temperatureCounts[index]) : nil
            )
        }
        let sessions = chargingSessions(samples, start: start, end: end)
        let inRange = samples.filter { $0.date >= start && $0.date <= end }
        let summary = BatteryHistorySummary(
            averageLevel: totalCovered > 0 ? weightedLevel / totalCovered : nil,
            lowestLevel: inRange.map(\.level).min(),
            onBatteryHours: totalBattery, onPowerHours: totalPower, sessionCount: sessions.count,
            typicalPlugInLevel: median(sessions.map(\.startLevel)),
            typicalUnplugLevel: median(sessions.map(\.endLevel)),
            averageDrainPerHour: totalBattery >= 0.05 ? totalDrain / totalBattery : nil,
            screenOnHours: screen == nil ? nil : totalScreen
        )
        return BatteryHistory(
            range: range, start: start, end: end, points: chartPoints(samples, start: start, end: end),
            sessions: sessions, buckets: buckets, summary: summary, hasScreenData: screen != nil,
            hasTemperatureData: temperatureCounts.contains { $0 > 0 }
        )
    }

    /// A session is a run of plugged-in samples without a logging gap.
    public static func chargingSessions(_ samples: [BatterySample], start: Date, end: Date) -> [BatteryChargingSession] {
        var sessions: [BatteryChargingSession] = []
        var first: BatterySample?
        var last: BatterySample?
        func close() {
            if let first, let last, last.date >= start, first.date <= end {
                sessions.append(BatteryChargingSession(
                    start: first.date, end: last.date, startLevel: first.level, endLevel: last.level
                ))
            }
            first = nil
            last = nil
        }
        for sample in samples {
            if let previous = last, sample.date.timeIntervalSince(previous.date) > maximumGap { close() }
            if sample.isPluggedIn == true {
                if first == nil { first = sample }
                last = sample
            } else {
                // The unplug sample is the session's final charge.
                if first != nil, sample.isPluggedIn == false { last = sample }
                close()
            }
        }
        close()
        return sessions
    }

    static func chartPoints(_ samples: [BatterySample], start: Date, end: Date) -> [BatteryChartPoint] {
        var points: [BatteryChartPoint] = []
        var segment = 0
        var previous: Date?
        for sample in samples where sample.date >= start && sample.date <= end {
            if let previous, sample.date.timeIntervalSince(previous) > maximumGap { segment += 1 }
            points.append(BatteryChartPoint(
                date: sample.date, level: sample.level, segment: segment, isPluggedIn: sample.isPluggedIn
            ))
            previous = sample.date
        }
        guard points.count > maximumChartPoints else { return points }
        // Thin evenly while keeping each segment's first and last point so gaps stay visible.
        let stride = Int((Double(points.count) / Double(maximumChartPoints)).rounded(.up))
        return points.enumerated().compactMap { offset, point in
            let boundary = offset == 0 || offset == points.count - 1
                || points[offset - 1].segment != point.segment || points[offset + 1].segment != point.segment
            return boundary || offset % stride == 0 ? point : nil
        }
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

public struct PowerLogData: Equatable, Sendable {
    public let samples: [BatterySample]
    /// Nil when PowerLog has no recognizable screen-state table.
    public let screen: [ScreenStateSample]?
    public let source: String
    public let warnings: [String]

    public init(samples: [BatterySample], screen: [ScreenStateSample]?, source: String, warnings: [String]) {
        self.samples = samples
        self.screen = screen
        self.source = source
        self.warnings = warnings
    }
}

public enum PowerLogError: LocalizedError, Equatable {
    case notFound([String])
    case accessDenied(String)
    case unreadable(String)
    case noBatteryTable

    public var errorDescription: String? {
        switch self {
        case let .notFound(paths):
            return "No PowerLog database was found at \(paths.joined(separator: " or ")). This macOS version may not keep battery history there."
        case let .accessDenied(path):
            return "macOS denied access to PowerLog at \(path). Grant KillSwitch Full Disk Access in System Settings > Privacy & Security to read battery history."
        case let .unreadable(message):
            return "PowerLog could not be read: \(message)"
        case .noBatteryTable:
            return "PowerLog does not contain a recognizable battery table. This Mac may not have logged battery history."
        }
    }

    /// Whether Full Disk Access is the likely fix.
    public var needsFullDiskAccess: Bool {
        if case .accessDenied = self { return true }
        return false
    }
}

/// Reads macOS PowerLog without modifying it: the database and its write-ahead log are copied to a private
/// temporary folder, queried there, and deleted.
public struct PowerLogReader: Sendable {
    public static let defaultLocations = [
        "/private/var/db/powerlog/Library/BatteryUI/CurrentPowerlog.PLSQL",
        "/private/var/db/powerlog/Library/CurrentPowerlog.PLSQL"
    ]
    static let batteryTables = ["PLBatteryAgent_EventBackward_Battery", "PLBatteryAgent_EventBackward_BatteryUI"]
    static let levelColumns = ["Level", "UISoc", "RawLevel"]
    static let chargingColumns = ["IsCharging"]
    static let externalColumns = ["ExternalConnected"]
    static let temperatureColumns = ["Temperature"]
    static let screenTables: [(table: String, columns: [String])] = [
        ("PLScreenStateAgent_EventForward_ScreenState", ["ScreenOn", "State"]),
        ("PLDisplayAgent_EventForward_Display", ["Active", "DisplayOn", "Brightness"]),
        ("PLDisplayAgent_EventPoint_Display", ["Active", "DisplayOn", "Brightness"])
    ]
    public static let maximumRows = 500_000

    public let locations: [String]

    public init(locations: [String] = PowerLogReader.defaultLocations) {
        self.locations = locations
    }

    public func read(since: Date) throws -> PowerLogData {
        let manager = FileManager.default
        var denied: String?
        for path in locations {
            do {
                _ = try manager.attributesOfItem(atPath: path)
            } catch let error as NSError where Self.isPermissionError(error) {
                denied = denied ?? path
                continue
            } catch {
                continue
            }
            return try readDatabase(at: path, since: since)
        }
        if let denied { throw PowerLogError.accessDenied(denied) }
        throw PowerLogError.notFound(locations)
    }

    static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(underlying.code)
        }
        return error.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(error.code)
    }

    private func readDatabase(at path: String, since: Date) throws -> PowerLogData {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("KillSwitch-PowerLog-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("powerlog.sqlite")
        do {
            try manager.copyItem(atPath: path, toPath: copy.path)
            for suffix in ["-wal", "-shm"] where manager.fileExists(atPath: path + suffix) {
                try manager.copyItem(atPath: path + suffix, toPath: copy.path + suffix)
            }
        } catch let error as NSError where Self.isPermissionError(error) {
            throw PowerLogError.accessDenied(path)
        } catch {
            throw PowerLogError.unreadable(error.localizedDescription)
        }
        return try Self.query(databaseAt: copy.path, since: since, source: path)
    }

    /// Queries a PowerLog-shaped SQLite database. Exposed so checks can use a synthetic database.
    public static func query(databaseAt path: String, since: Date, source: String) throws -> PowerLogData {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
            let message = database.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "the database could not be opened"
            sqlite3_close(database)
            throw PowerLogError.unreadable(message)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1_000)
        let tables = Set(try strings(database, "SELECT name FROM sqlite_master WHERE type = 'table'"))
        var warnings: [String] = []

        guard let batteryTable = batteryTables.first(where: tables.contains) ?? tables.sorted().first(where: {
            $0.hasPrefix("PLBatteryAgent_EventBackward_Battery")
        }) else { throw PowerLogError.noBatteryTable }
        let batteryColumns = Set(try columns(database, batteryTable))
        guard batteryColumns.contains("timestamp"), let level = levelColumns.first(where: batteryColumns.contains) else {
            throw PowerLogError.noBatteryTable
        }
        let charging = chargingColumns.first(where: batteryColumns.contains)
        let external = externalColumns.first(where: batteryColumns.contains)
        let temperature = temperatureColumns.first(where: batteryColumns.contains)
        let selected = ["timestamp", level, charging ?? "NULL", external ?? "NULL", temperature ?? "NULL"]
            .map { $0 == "NULL" ? $0 : quoted($0) }.joined(separator: ", ")
        var samples: [BatterySample] = []
        try rows(database, "SELECT \(selected) FROM \(quoted(batteryTable)) WHERE timestamp >= ? ORDER BY timestamp LIMIT \(maximumRows)",
                 since: since) { statement in
            guard let date = date(statement, 0), let value = double(statement, 1) else { return }
            samples.append(BatterySample(
                date: date, level: value, isCharging: double(statement, 2).map { $0 != 0 },
                isExternalPower: double(statement, 3).map { $0 != 0 },
                temperatureCelsius: double(statement, 4).flatMap(temperatureCelsius)
            ))
        }
        if samples.count >= maximumRows { warnings.append("Battery history was truncated to \(maximumRows) PowerLog rows.") }

        var screen: [ScreenStateSample]?
        for candidate in screenTables where tables.contains(candidate.table) {
            let available = Set(try columns(database, candidate.table))
            guard available.contains("timestamp"), let column = candidate.columns.first(where: available.contains) else { continue }
            var states: [ScreenStateSample] = []
            // Include the last state before the range so time at its start is attributed correctly.
            try rows(database, """
                SELECT timestamp, \(quoted(column)) FROM \(quoted(candidate.table))
                WHERE timestamp >= (SELECT COALESCE(MAX(timestamp), 0) FROM \(quoted(candidate.table)) WHERE timestamp < ?1)
                ORDER BY timestamp LIMIT \(maximumRows)
                """, since: since) { statement in
                guard let date = date(statement, 0), let value = double(statement, 1) else { return }
                states.append(ScreenStateSample(date: date, isOn: value > 0))
            }
            screen = states
            break
        }
        if screen == nil { warnings.append("PowerLog did not record screen state, so screen-on time is unavailable.") }
        return PowerLogData(samples: samples, screen: screen, source: source, warnings: warnings)
    }

    /// PowerLog stores battery temperature in hundredths of a degree on most Macs; plain degrees are kept.
    static func temperatureCelsius(_ raw: Double) -> Double? {
        let value = abs(raw) > 200 ? raw / 100 : raw
        return value.isFinite && value > -40 && value < 120 ? value : nil
    }

    static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func strings(_ database: OpaquePointer, _ sql: String) throws -> [String] {
        var values: [String] = []
        try rows(database, sql, since: nil) { statement in
            if let text = sqlite3_column_text(statement, 0) { values.append(String(cString: text)) }
        }
        return values
    }

    private static func columns(_ database: OpaquePointer, _ table: String) throws -> [String] {
        var values: [String] = []
        try rows(database, "PRAGMA table_info(\(quoted(table)))", since: nil) { statement in
            if let text = sqlite3_column_text(statement, 1) { values.append(String(cString: text)) }
        }
        return values
    }

    private static func rows(
        _ database: OpaquePointer, _ sql: String, since: Date?, _ row: (OpaquePointer) -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw PowerLogError.unreadable(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        if let since { sqlite3_bind_double(statement, 1, since.timeIntervalSince1970) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            row(statement)
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw PowerLogError.unreadable(String(cString: sqlite3_errmsg(database))) }
    }

    private static func double(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_double(statement, column)
        return value.isFinite ? value : nil
    }

    private static func date(_ statement: OpaquePointer, _ column: Int32) -> Date? {
        // PowerLog timestamps are seconds since 1970; implausible values are skipped.
        guard let seconds = double(statement, column), seconds > 1_000_000_000, seconds < 10_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}
