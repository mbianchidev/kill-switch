import Foundation

public enum ResourceMetricKind: String, CaseIterable, Identifiable, Sendable {
    case cpu = "CPU"
    case memory = "Memory"
    case energy = "Energy"
    case disk = "Disk"
    case network = "Network"

    public var id: Self { self }
}

public struct ResourceSamplingPolicy: Equatable, Sendable {
    public static let continuousIntervalSeconds = 6
    /// Counters further apart than this are not turned into a rate.
    public static let maximumRateGapSeconds: TimeInterval = 30
    /// Limit for each command a sample runs, so one hung command cannot push samples past the rate gap.
    public static let collectorTimeoutSeconds: TimeInterval = 5
    public let intervalSeconds: Int
    public let usesTop: Bool
    public let collectsMemoryPressure: Bool
    public let collectsEnergyDetails: Bool
    public let collectsNetwork: Bool

    public static func forMetric(_ metric: ResourceMetricKind) -> ResourceSamplingPolicy {
        ResourceSamplingPolicy(
            intervalSeconds: metric == .energy ? 15 : continuousIntervalSeconds,
            usesTop: metric == .energy,
            collectsMemoryPressure: metric == .memory,
            collectsEnergyDetails: metric == .energy,
            collectsNetwork: true
        )
    }
}

public struct DiskCapacity: Equatable, Sendable {
    public let totalBytes: UInt64
    public let freeBytes: UInt64

    public var occupiedBytes: UInt64 {
        totalBytes - freeBytes
    }

    public var occupiedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(occupiedBytes) / Double(totalBytes)
    }

    public init(totalBytes: UInt64, freeBytes: UInt64) {
        self.totalBytes = totalBytes
        self.freeBytes = min(freeBytes, totalBytes)
    }
}

public struct SystemCPUTicks: Equatable, Sendable {
    public let user: UInt64
    public let nice: UInt64
    public let system: UInt64
    public let idle: UInt64

    public init(user: UInt64, nice: UInt64, system: UInt64, idle: UInt64) {
        self.user = user
        self.nice = nice
        self.system = system
        self.idle = idle
    }
}

public struct SystemCPUUsage: Equatable, Sendable {
    public let userPercent: Double
    public let systemPercent: Double
    public let idlePercent: Double
}

public enum SystemMetricsCalculator {
    public static func systemCPUUsage(
        current: SystemCPUTicks,
        previous: SystemCPUTicks?
    ) -> SystemCPUUsage {
        guard let previous else {
            return SystemCPUUsage(userPercent: 0, systemPercent: 0, idlePercent: 0)
        }

        let user = tickDelta(current: current.user, previous: previous.user)
            + tickDelta(current: current.nice, previous: previous.nice)
        let system = tickDelta(current: current.system, previous: previous.system)
        let idle = tickDelta(current: current.idle, previous: previous.idle)
        let total = user + system + idle

        guard total > 0 else {
            return SystemCPUUsage(userPercent: 0, systemPercent: 0, idlePercent: 0)
        }

        return SystemCPUUsage(
            userPercent: Double(user) * 100 / Double(total),
            systemPercent: Double(system) * 100 / Double(total),
            idlePercent: Double(idle) * 100 / Double(total)
        )
    }

    public static func processCPUPercent(
        currentNanoseconds: UInt64,
        previousNanoseconds: UInt64,
        elapsedSeconds: TimeInterval
    ) -> Double? {
        guard elapsedSeconds >= 0.1, currentNanoseconds >= previousNanoseconds else {
            return nil
        }

        let usedSeconds = Double(currentNanoseconds - previousNanoseconds) / 1_000_000_000
        return usedSeconds * 100 / elapsedSeconds
    }

    public static func processCPUPercent(
        currentTicks: UInt64, previousTicks: UInt64, elapsedSeconds: TimeInterval, timebase: MachTimebase
    ) -> Double? {
        guard elapsedSeconds >= 0.1, currentTicks >= previousTicks else { return nil }
        return timebase.seconds(ticks: currentTicks - previousTicks) * 100 / elapsedSeconds
    }

    private static func tickDelta(current: UInt64, previous: UInt64) -> UInt64 {
        guard current < previous else { return current - previous }

        let modulus = UInt64(UInt32.max) + 1
        return current + modulus - previous
    }
}
