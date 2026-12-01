import Darwin
import Foundation
import IOKit
import SystemConfiguration

public struct SystemDisplay: Identifiable, Equatable, Sendable {
    public var id: String { "\(name)/\(index)" }

    public let index: Int
    public let name: String
    /// Point resolution and refresh rate, for example `1728 x 1117 @ 120.00Hz`.
    public let resolution: String?
    public let pixels: String?
    public let isMain: Bool
    public let isBuiltIn: Bool

    public init(index: Int, name: String, resolution: String?, pixels: String?, isMain: Bool, isBuiltIn: Bool) {
        self.index = index
        self.name = name
        self.resolution = resolution
        self.pixels = pixels
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
    }
}

public struct SystemVolume: Identifiable, Equatable, Sendable {
    public var id: String { path }

    public let name: String
    public let path: String
    public let format: String?
    public let totalBytes: UInt64?
    public let availableBytes: UInt64?
    public let isInternal: Bool?
    public let isRemovable: Bool?

    public init(
        name: String, path: String, format: String?, totalBytes: UInt64?,
        availableBytes: UInt64?, isInternal: Bool?, isRemovable: Bool?
    ) {
        self.name = name
        self.path = path
        self.format = format
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.isInternal = isInternal
        self.isRemovable = isRemovable
    }

    public var usedBytes: UInt64? {
        guard let totalBytes, let availableBytes, totalBytes >= availableBytes else { return nil }
        return totalBytes - availableBytes
    }

    /// The used share of the volume from 0 to 1, or nil when the capacity is unknown.
    public var usedFraction: Double? {
        guard let usedBytes, let totalBytes, totalBytes > 0 else { return nil }
        return Double(usedBytes) / Double(totalBytes)
    }
}

public struct SystemProfilerHardware: Equatable, Sendable {
    public let modelName: String?
    public let modelIdentifier: String?
    public let modelNumber: String?
    public let displays: [SystemDisplay]
    public let chip: String?
    /// System firmware (boot ROM) version.
    public let firmwareVersion: String?
    public let osLoaderVersion: String?
    /// For example `proc 8:4:4`: total, performance, and efficiency cores.
    public let processorSummary: String?
    public let graphics: [String]

    public init(
        modelName: String?, modelIdentifier: String?, modelNumber: String?, displays: [SystemDisplay],
        chip: String? = nil, firmwareVersion: String? = nil, osLoaderVersion: String? = nil,
        processorSummary: String? = nil, graphics: [String] = []
    ) {
        self.modelName = modelName
        self.modelIdentifier = modelIdentifier
        self.modelNumber = modelNumber
        self.displays = displays
        self.chip = chip
        self.firmwareVersion = firmwareVersion
        self.osLoaderVersion = osLoaderVersion
        self.processorSummary = processorSummary
        self.graphics = graphics
    }
}

/// One CPU cluster (performance level) with its caches, in bytes.
public struct SystemCPUCluster: Identifiable, Equatable, Sendable {
    public var id: Int { level }
    public let level: Int
    public let name: String
    public let physicalCores: Int?
    public let logicalCores: Int?
    public let l1InstructionCache: Int?
    public let l1DataCache: Int?
    public let l2Cache: Int?
    public let coresPerL2: Int?

    public init(
        level: Int, name: String, physicalCores: Int?, logicalCores: Int?, l1InstructionCache: Int?,
        l1DataCache: Int?, l2Cache: Int?, coresPerL2: Int?
    ) {
        self.level = level
        self.name = name
        self.physicalCores = physicalCores
        self.logicalCores = logicalCores
        self.l1InstructionCache = l1InstructionCache
        self.l1DataCache = l1DataCache
        self.l2Cache = l2Cache
        self.coresPerL2 = coresPerL2
    }
}

public struct SystemProcessorDetails: Equatable, Sendable {
    public let clusters: [SystemCPUCluster]
    public let l3Cache: Int?
    public let cacheLineSize: Int?
    public let pageSize: Int?
    public let physicalMemory: UInt64?

    public init(clusters: [SystemCPUCluster], l3Cache: Int?, cacheLineSize: Int?, pageSize: Int?, physicalMemory: UInt64?) {
        self.clusters = clusters
        self.l3Cache = l3Cache
        self.cacheLineSize = cacheLineSize
        self.pageSize = pageSize
        self.physicalMemory = physicalMemory
    }
}

public struct SystemKernelDetails: Equatable, Sendable {
    public let productVersion: String
    public let build: String?
    public let kernelVersion: String?
    public let maximumProcesses: Int?
    public let maximumProcessesPerUser: Int?
    public let maximumFiles: Int?
    public let maximumFilesPerProcess: Int?
    public let maximumVnodes: Int?
    public let maximumArgumentBytes: Int?

    public init(
        productVersion: String, build: String?, kernelVersion: String?, maximumProcesses: Int?,
        maximumProcessesPerUser: Int?, maximumFiles: Int?, maximumFilesPerProcess: Int?,
        maximumVnodes: Int?, maximumArgumentBytes: Int?
    ) {
        self.productVersion = productVersion
        self.build = build
        self.kernelVersion = kernelVersion
        self.maximumProcesses = maximumProcesses
        self.maximumProcessesPerUser = maximumProcessesPerUser
        self.maximumFiles = maximumFiles
        self.maximumFilesPerProcess = maximumFilesPerProcess
        self.maximumVnodes = maximumVnodes
        self.maximumArgumentBytes = maximumArgumentBytes
    }
}

public struct SystemIdentity: Equatable, Sendable {
    public let computerName: String?
    public let localHostName: String?
    public let bootTime: Date?
    public let serialNumber: String?
    public let hardwareUUID: String?
    public let warnings: [String]

    public init(
        computerName: String?, localHostName: String?, bootTime: Date?,
        serialNumber: String?, hardwareUUID: String?, warnings: [String]
    ) {
        self.computerName = computerName
        self.localHostName = localHostName
        self.bootTime = bootTime
        self.serialNumber = serialNumber
        self.hardwareUUID = hardwareUUID
        self.warnings = warnings
    }
}

public enum SystemDetailsParser {
    public static let profilerArguments = ["-json", "-detailLevel", "mini", "SPHardwareDataType", "SPDisplaysDataType"]

    /// Parses `system_profiler -json` output. Missing sections or fields stay nil.
    public static func parseProfiler(_ data: Data) throws -> SystemProfilerHardware {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SystemHealthError(message: "system_profiler did not return a JSON object.")
        }
        let hardware = (root["SPHardwareDataType"] as? [[String: Any]])?.first ?? [:]
        func value(_ key: String) -> String? {
            (hardware[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        var displays: [SystemDisplay] = []
        for adapter in root["SPDisplaysDataType"] as? [[String: Any]] ?? [] {
            for screen in adapter["spdisplays_ndrvs"] as? [[String: Any]] ?? [] {
                guard (screen["spdisplays_online"] as? String) != "spdisplays_no" else { continue }
                displays.append(SystemDisplay(
                    index: displays.count,
                    name: screen["_name"] as? String ?? "Display",
                    resolution: screen["_spdisplays_resolution"] as? String,
                    pixels: screen["_spdisplays_pixels"] as? String,
                    isMain: (screen["spdisplays_main"] as? String) == "spdisplays_yes",
                    isBuiltIn: (screen["spdisplays_connection_type"] as? String) == "spdisplays_internal"
                ))
            }
        }
        let graphics = (root["SPDisplaysDataType"] as? [[String: Any]] ?? []).compactMap { adapter -> String? in
            guard let name = adapter["sppci_model"] as? String ?? adapter["_name"] as? String else { return nil }
            let cores = adapter["sppci_cores"] as? String
            return cores.map { "\(name), \($0) cores" } ?? name
        }
        return SystemProfilerHardware(
            modelName: value("machine_name"), modelIdentifier: value("machine_model"),
            modelNumber: value("model_number"), displays: displays, chip: value("chip_type") ?? value("cpu_type"),
            firmwareVersion: value("boot_rom_version"), osLoaderVersion: value("os_loader_version"),
            processorSummary: value("number_processors"), graphics: graphics
        )
    }

    /// Builds CPU clusters from `hw.perflevel*` sysctls; Intel Macs without them fall back to global caches.
    public static func processor(integer: (String) -> Int?, string: (String) -> String?) -> SystemProcessorDetails {
        var clusters: [SystemCPUCluster] = []
        let levels = integer("hw.nperflevels") ?? 0
        if (1...8).contains(levels) {
            for level in 0..<levels {
                let prefix = "hw.perflevel\(level)."
                clusters.append(SystemCPUCluster(
                    level: level, name: string(prefix + "name") ?? (level == 0 ? "Performance" : "Efficiency"),
                    physicalCores: integer(prefix + "physicalcpu"), logicalCores: integer(prefix + "logicalcpu"),
                    l1InstructionCache: integer(prefix + "l1icachesize"), l1DataCache: integer(prefix + "l1dcachesize"),
                    l2Cache: integer(prefix + "l2cachesize"), coresPerL2: integer(prefix + "cpusperl2")
                ))
            }
        } else {
            clusters.append(SystemCPUCluster(
                level: 0, name: "All cores", physicalCores: integer("hw.physicalcpu"), logicalCores: integer("hw.logicalcpu"),
                l1InstructionCache: integer("hw.l1icachesize"), l1DataCache: integer("hw.l1dcachesize"),
                l2Cache: integer("hw.l2cachesize"), coresPerL2: nil
            ))
        }
        return SystemProcessorDetails(
            clusters: clusters, l3Cache: integer("hw.l3cachesize"), cacheLineSize: integer("hw.cachelinesize"),
            pageSize: integer("hw.pagesize"), physicalMemory: integer("hw.memsize").map { UInt64($0) }
        )
    }

    public static func kernel(productVersion: String, integer: (String) -> Int?, string: (String) -> String?) -> SystemKernelDetails {
        SystemKernelDetails(
            productVersion: productVersion, build: string("kern.osversion"),
            kernelVersion: string("kern.version")?.trimmingCharacters(in: .whitespacesAndNewlines),
            maximumProcesses: integer("kern.maxproc"), maximumProcessesPerUser: integer("kern.maxprocperuid"),
            maximumFiles: integer("kern.maxfiles"), maximumFilesPerProcess: integer("kern.maxfilesperproc"),
            maximumVnodes: integer("kern.maxvnodes"), maximumArgumentBytes: integer("kern.argmax")
        )
    }

    /// Converts `kern.boottime` to a date; a zero or negative time is unavailable.
    public static func bootTime(seconds: Int, microseconds: Int32) -> Date? {
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(microseconds) / 1_000_000)
    }
}

public enum SystemDetailsReader {
    /// Reads names, boot time, and hardware identifiers with public, unprivileged interfaces.
    public static func identity() -> SystemIdentity {
        var warnings: [String] = []
        let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let localHostName = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
        if computerName == nil { warnings.append("The computer name could not be read.") }

        var bootTime: Date?
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, size == MemoryLayout<timeval>.size {
            bootTime = SystemDetailsParser.bootTime(seconds: value.tv_sec, microseconds: value.tv_usec)
        }
        if bootTime == nil { warnings.append("The boot time could not be read.") }

        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { if platform != 0 { IOObjectRelease(platform) } }
        func property(_ key: String) -> String? {
            guard platform != 0 else { return nil }
            return IORegistryEntryCreateCFProperty(platform, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
        }
        let serial = property(kIOPlatformSerialNumberKey)
        let uuid = property(kIOPlatformUUIDKey)
        if serial == nil || uuid == nil { warnings.append("Hardware identifiers could not be read from IOKit.") }
        return SystemIdentity(
            computerName: computerName, localHostName: localHostName, bootTime: bootTime,
            serialNumber: serial, hardwareUUID: uuid, warnings: warnings
        )
    }

    public static func processor() -> SystemProcessorDetails {
        SystemDetailsParser.processor(integer: sysctlInteger, string: sysctlString)
    }

    public static func kernel() -> SystemKernelDetails {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return SystemDetailsParser.kernel(
            productVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            integer: sysctlInteger, string: sysctlString
        )
    }

    /// Reads a 32- or 64-bit integer sysctl; unavailable or non-positive values are nil.
    public static func sysctlInteger(_ name: String) -> Int? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
        switch size {
        case MemoryLayout<Int32>.size:
            var value: Int32 = 0
            guard sysctlbyname(name, &value, &size, nil, 0) == 0, value > 0 else { return nil }
            return Int(value)
        case MemoryLayout<Int64>.size:
            var value: Int64 = 0
            guard sysctlbyname(name, &value, &size, nil, 0) == 0, value > 0 else { return nil }
            return Int(value)
        default:
            return nil
        }
    }

    public static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, (1...16_384).contains(size) else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        let value = String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return value.isEmpty ? nil : value
    }

    private static let volumeKeys: [URLResourceKey] = [
        .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        .volumeAvailableCapacityKey, .volumeIsInternalKey, .volumeIsRemovableKey,
        .volumeLocalizedFormatDescriptionKey, .volumeIsBrowsableKey
    ]

    /// Lists visible mounted volumes with their capacity and space available for important data.
    public static func volumes(fileManager: FileManager = .default) -> [SystemVolume] {
        let urls = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: volumeKeys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in volume(at: url).flatMap { $0.browsable ? $0.volume : nil } }
            .sorted { $0.path == "/" || ($1.path != "/" && $0.name.localizedStandardCompare($1.name) == .orderedAscending) }
    }

    /// The startup volume's capacity, read without listing every mounted volume. Available space
    /// includes purgeable space, as Finder reports it.
    public static func startupVolume() -> SystemVolume? {
        volume(at: URL(fileURLWithPath: "/"))?.volume
    }

    private static func volume(at url: URL) -> (volume: SystemVolume, browsable: Bool)? {
        guard let values = try? url.resourceValues(forKeys: Set(volumeKeys)) else { return nil }
        let important = values.volumeAvailableCapacityForImportantUsage.flatMap { $0 >= 0 ? UInt64($0) : nil }
        let volume = SystemVolume(
            name: values.volumeName ?? url.lastPathComponent, path: url.path,
            format: values.volumeLocalizedFormatDescription,
            totalBytes: values.volumeTotalCapacity.flatMap { $0 >= 0 ? UInt64($0) : nil },
            availableBytes: important ?? values.volumeAvailableCapacity.flatMap { $0 >= 0 ? UInt64($0) : nil },
            isInternal: values.volumeIsInternal, isRemovable: values.volumeIsRemovable
        )
        return (volume, values.volumeIsBrowsable != false)
    }
}
