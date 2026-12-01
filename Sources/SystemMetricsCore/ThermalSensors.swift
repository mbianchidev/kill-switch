import Darwin
import Foundation
import IOKit

/// One hardware temperature sensor as reported by macOS.
public struct ThermalSensorReading: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let celsius: Double

    public init(name: String, celsius: Double) {
        self.name = name
        self.celsius = celsius
    }
}

/// One fan as reported by the System Management Controller.
public struct FanReading: Identifiable, Equatable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let rpm: Double?
    public let minimumRPM: Double?
    public let maximumRPM: Double?

    public init(index: Int, rpm: Double?, minimumRPM: Double?, maximumRPM: Double?) {
        self.index = index
        self.rpm = rpm
        self.minimumRPM = minimumRPM
        self.maximumRPM = maximumRPM
    }

    public var name: String { "Fan \(index + 1)" }

    /// Speed as a share of the reported maximum, or nil without a usable maximum.
    public var fraction: Double? {
        guard let rpm, let maximumRPM, maximumRPM > 0 else { return nil }
        return min(1, max(0, rpm / maximumRPM))
    }
}

public struct ThermalSensorSnapshot: Equatable, Sendable {
    public let date: Date
    public let sensors: [ThermalSensorReading]
    public let fans: [FanReading]
    /// Nil when the sensor read succeeded, otherwise why no temperatures are shown.
    public let sensorError: String?
    /// Nil when the fan read succeeded, otherwise why no fan speeds are shown.
    public let fanError: String?

    public init(date: Date, sensors: [ThermalSensorReading], fans: [FanReading], sensorError: String?, fanError: String?) {
        self.date = date
        self.sensors = sensors
        self.fans = fans
        self.sensorError = sensorError
        self.fanError = fanError
    }

    public var hottest: ThermalSensorReading? { sensors.max { $0.celsius < $1.celsius } }

    public var averageCelsius: Double? {
        guard !sensors.isEmpty else { return nil }
        return sensors.map(\.celsius).reduce(0, +) / Double(sensors.count)
    }
}

/// Pure decoding rules for sensor and SMC values, kept separate from the hardware reads so they can be checked.
public enum ThermalSensorDecoding {
    /// The scale used for temperature bars; readings above it fill the bar.
    public static let barMaximumCelsius = 110.0

    /// Sensors that are not populated report zero, negative, or absurd values; those are dropped, not shown.
    public static func validCelsius(_ value: Double) -> Double? {
        guard value.isFinite, value >= 1, value <= 150 else { return nil }
        return value
    }

    /// Drops invalid readings, names duplicates distinctly, and sorts by name in natural order.
    public static func normalized(_ readings: [(name: String, celsius: Double)]) -> [ThermalSensorReading] {
        var counts: [String: Int] = [:]
        var result: [ThermalSensorReading] = []
        for reading in readings {
            guard let celsius = validCelsius(reading.celsius) else { continue }
            let trimmed = reading.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = trimmed.isEmpty ? "Unnamed sensor" : trimmed
            counts[base, default: 0] += 1
            let count = counts[base] ?? 1
            result.append(ThermalSensorReading(name: count == 1 ? base : "\(base) (\(count))", celsius: celsius))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func barFraction(_ celsius: Double) -> Double {
        min(1, max(0, celsius / barMaximumCelsius))
    }

    /// Encodes a four-character SMC key or type such as `F0Ac` into its 32-bit code.
    public static func fourCharacterCode(_ text: String) -> UInt32? {
        let bytes = Array(text.utf8)
        guard bytes.count == 4 else { return nil }
        return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    public static func fourCharacterString(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xff) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Decodes an SMC value. Unsupported types return nil rather than a guessed number.
    public static func decodeSMC(type: String, bytes: [UInt8]) -> Double? {
        func bigEndian16() -> UInt16? {
            guard bytes.count >= 2 else { return nil }
            return UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        }
        let value: Double?
        switch type {
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let raw = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            value = Double(Float(bitPattern: raw))
        case "fpe2": value = bigEndian16().map { Double($0) / 4 }
        case "sp78": value = bigEndian16().map { Double(Int16(bitPattern: $0)) / 256 }
        case "ui8 ": value = bytes.first.map(Double.init)
        case "ui16": value = bigEndian16().map(Double.init)
        case "ui32":
            guard bytes.count >= 4 else { return nil }
            value = Double(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        default: value = nil
        }
        guard let value, value.isFinite else { return nil }
        return value
    }

    /// A fan speed is usable when it is finite and non-negative; a stopped fan reports zero.
    public static func validRPM(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0, value < 100_000 else { return nil }
        return value
    }
}

/// Reads temperatures from the IOKit HID event system and fan speeds from the SMC. Both interfaces are
/// undocumented, so they are read only, resolved at run time, and reported unavailable when they fail.
public enum ThermalSensorReader {
    public static func read() -> ThermalSensorSnapshot {
        var sensors: [ThermalSensorReading] = []
        var sensorError: String?
        do {
            sensors = ThermalSensorDecoding.normalized(try HIDTemperatureReader.read())
        } catch {
            sensorError = error.localizedDescription
        }
        var fans: [FanReading] = []
        var fanError: String?
        do {
            let smc = try SMCConnection()
            defer { smc.close() }
            fans = try smc.fans()
            if sensors.isEmpty {
                // Intel Macs expose temperatures through SMC keys instead of HID services.
                let intel = ThermalSensorDecoding.normalized(smc.intelTemperatures())
                if !intel.isEmpty {
                    sensors = intel
                    sensorError = nil
                }
            }
        } catch {
            fanError = error.localizedDescription
        }
        if sensors.isEmpty && sensorError == nil {
            sensorError = "macOS did not report any readable temperature sensors."
        }
        return ThermalSensorSnapshot(date: Date(), sensors: sensors, fans: fans, sensorError: sensorError, fanError: fanError)
    }
}

private enum HIDTemperatureReader {
    private typealias CreateClient = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyProperty = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CopyEvent = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias FloatValue = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Double

    private static let temperatureEventType: Int64 = 15
    private static let temperatureField = UInt32(15 << 16)

    static func read() throws -> [(name: String, celsius: Double)] {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            throw SystemHealthError(message: "The IOKit framework could not be loaded.")
        }
        defer { dlclose(handle) }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let pointer = dlsym(handle, name) else {
                throw SystemHealthError(message: "This macOS version does not expose \(name) for temperature sensors.")
            }
            return unsafeBitCast(pointer, to: type)
        }
        let create = try symbol("IOHIDEventSystemClientCreate", as: CreateClient.self)
        let setMatching = try symbol("IOHIDEventSystemClientSetMatching", as: SetMatching.self)
        let copyServices = try symbol("IOHIDEventSystemClientCopyServices", as: CopyServices.self)
        let copyProperty = try symbol("IOHIDServiceClientCopyProperty", as: CopyProperty.self)
        let copyEvent = try symbol("IOHIDServiceClientCopyEvent", as: CopyEvent.self)
        let floatValue = try symbol("IOHIDEventGetFloatValue", as: FloatValue.self)

        guard let client = create(kCFAllocatorDefault) else {
            throw SystemHealthError(message: "The HID event system client could not be created.")
        }
        defer { Unmanaged<AnyObject>.fromOpaque(client).release() }
        let matching = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as NSDictionary
        _ = setMatching(client, Unmanaged.passUnretained(matching).toOpaque())
        guard let servicesPointer = copyServices(client) else { return [] }
        let services = Unmanaged<CFArray>.fromOpaque(servicesPointer).takeRetainedValue()
        let productKey = "Product" as NSString
        var readings: [(name: String, celsius: Double)] = []
        for index in 0..<CFArrayGetCount(services) {
            guard let value = CFArrayGetValueAtIndex(services, index) else { continue }
            let service = UnsafeMutableRawPointer(mutating: value)
            let name = copyProperty(service, Unmanaged.passUnretained(productKey).toOpaque())
                .flatMap { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() as? String }
            guard let event = copyEvent(service, temperatureEventType, 0, 0) else { continue }
            let celsius = floatValue(event, temperatureField)
            Unmanaged<AnyObject>.fromOpaque(event).release()
            readings.append((name ?? "Unnamed sensor", celsius))
        }
        return readings
    }
}

/// A read-only connection to the AppleSMC user client.
final class SMCConnection {
    // SMCKeyData_t is 80 bytes; these offsets follow its C layout.
    private static let structSize = 80
    private static let keyOffset = 0
    private static let dataSizeOffset = 28
    private static let dataTypeOffset = 32
    private static let resultOffset = 40
    private static let commandOffset = 42
    private static let bytesOffset = 48
    private static let handleEvent: UInt32 = 2
    private static let readKeyCommand: UInt8 = 5
    private static let keyInfoCommand: UInt8 = 9

    private var connection: io_connect_t = 0

    init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SystemHealthError(message: "The System Management Controller was not found.") }
        defer { IOObjectRelease(service) }
        let status = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard status == KERN_SUCCESS else {
            throw SystemHealthError(message: "The System Management Controller could not be opened (IOKit error \(status)).")
        }
    }

    func close() {
        if connection != 0 { IOServiceClose(connection) }
        connection = 0
    }

    deinit { close() }

    func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard let code = ThermalSensorDecoding.fourCharacterCode(key) else { return nil }
        var input = [UInt8](repeating: 0, count: Self.structSize)
        store(code, in: &input, at: Self.keyOffset)
        input[Self.commandOffset] = Self.keyInfoCommand
        guard let info = call(input) else { return nil }
        let size = load(info, at: Self.dataSizeOffset)
        let type = load(info, at: Self.dataTypeOffset)
        guard (1...32).contains(size) else { return nil }
        store(size, in: &input, at: Self.dataSizeOffset)
        input[Self.commandOffset] = Self.readKeyCommand
        guard let output = call(input) else { return nil }
        let start = Self.bytesOffset
        return (ThermalSensorDecoding.fourCharacterString(type), Array(output[start..<(start + Int(size))]))
    }

    func value(_ key: String) -> Double? {
        read(key).flatMap { ThermalSensorDecoding.decodeSMC(type: $0.type, bytes: $0.bytes) }
    }

    func fans() throws -> [FanReading] {
        guard let count = value("FNum") else {
            throw SystemHealthError(message: "The System Management Controller did not report a fan count.")
        }
        guard count >= 0, count <= 10 else {
            throw SystemHealthError(message: "The System Management Controller reported an invalid fan count.")
        }
        return (0..<Int(count)).map { index in
            FanReading(
                index: index,
                rpm: ThermalSensorDecoding.validRPM(value("F\(index)Ac")),
                minimumRPM: ThermalSensorDecoding.validRPM(value("F\(index)Mn")),
                maximumRPM: ThermalSensorDecoding.validRPM(value("F\(index)Mx"))
            )
        }
    }

    static let intelTemperatureKeys: [(key: String, name: String)] = [
        ("TC0P", "CPU proximity"), ("TC0D", "CPU die"), ("TC0E", "CPU die (PECI)"), ("TC0F", "CPU die (filtered)"),
        ("TC1C", "CPU core 1"), ("TC2C", "CPU core 2"), ("TC3C", "CPU core 3"), ("TC4C", "CPU core 4"),
        ("TG0P", "GPU proximity"), ("TG0D", "GPU die"), ("TA0P", "Ambient"), ("TB0T", "Battery"),
        ("TH0P", "Drive bay"), ("Tm0P", "Memory proximity"), ("TPCD", "Platform controller hub"),
        ("TW0P", "Wireless module"), ("Ts0P", "Palm rest")
    ]

    func intelTemperatures() -> [(name: String, celsius: Double)] {
        Self.intelTemperatureKeys.compactMap { entry in value(entry.key).map { (entry.name, $0) } }
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: Self.structSize)
        var outputSize = Self.structSize
        let status = input.withUnsafeBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                IOConnectCallStructMethod(
                    connection, Self.handleEvent, inputBytes.baseAddress, Self.structSize,
                    outputBytes.baseAddress, &outputSize
                )
            }
        }
        guard status == KERN_SUCCESS, outputSize == Self.structSize, output[Self.resultOffset] == 0 else { return nil }
        return output
    }

    private func store(_ value: UInt32, in buffer: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value) { bytes in
            for (index, byte) in bytes.enumerated() { buffer[offset + index] = byte }
        }
    }

    private func load(_ buffer: [UInt8], at offset: Int) -> UInt32 {
        buffer[offset..<(offset + 4)].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }
}
