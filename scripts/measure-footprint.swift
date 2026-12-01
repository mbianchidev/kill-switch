#!/usr/bin/env swift
// External CPU/RAM harness for the isolated KILLSWITCH_PERFORMANCE_PROBE build. See docs/performance.md.
import Darwin
import Foundation

struct FootprintReading: Codable {
    let elapsed: Double
    let cpuSeconds: Double
    let residentBytes: UInt64
    let footprintBytes: UInt64
}

struct FootprintMetrics: Codable {
    let measuredSeconds: Double
    let lifetimeSeconds: Double
    let appCPUSeconds: Double
    let appAverageCPUPercent: Double
    let appP95CPUPercent: Double
    let steadyResidentBytes: UInt64
    let peakResidentBytes: UInt64
    let steadyFootprintBytes: UInt64
    let peakFootprintBytes: UInt64
    let footprintGrowthBytesPerHour: Double
    let collectorCPUSeconds: Double?
    let collectorAverageCPUPercent: Double?
    let collectorPeakResidentBytes: UInt64?
    let combinedLifetimeCPUPercent: Double?
    let waitedCPUSecondsIncludingChildren: Double
}

struct FootprintRun: Codable {
    let probe: String
    let scenario: String
    let repetition: Int
    let order: Int
    let status: String
    let error: String?
    let injectedRegression: String?
    let metrics: FootprintMetrics?
    let readings: [FootprintReading]
}

struct ProbeDescription: Codable {
    let name: String
    let revision: String
    let listsScenarios: Bool
    let scenarios: [String]
    let historySeedSeconds: Double?
}

struct FootprintEnvironment: Codable {
    let key: String
    let operatingSystem: String
    let operatingSystemMajor: Int
    let hardwareModel: String
    let architecture: String
    let logicalCPUs: Int
    let physicalMemoryBytes: UInt64
    let toolchain: String?
    let machTimebaseNumerator: UInt32
    let machTimebaseDenominator: UInt32
}

struct FootprintSettings: Codable {
    let suite: String?
    let seconds: Double
    let warmupSeconds: Double
    let repetitions: Int
    let processes: Int
    let historyProcesses: Int
    let readingIntervalSeconds: Double
    let cpuWindowSeconds: Double
    let scenarios: [String]
    let injectedRegression: String?
}

struct FootprintReport: Codable {
    let schemaVersion: Int
    let generatedAt: String
    let configuration: String
    let environment: FootprintEnvironment
    let settings: FootprintSettings
    let probes: [ProbeDescription]
    let definitions: [String: String]
    let coverage: String
    let runs: [FootprintRun]
}

enum MeasurementError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

struct CPUCounterClock {
    let numerator: UInt32
    let denominator: UInt32

    static func current() throws -> CPUCounterClock {
        var info = mach_timebase_info_data_t()
        let status = mach_timebase_info(&info)
        guard status == KERN_SUCCESS, info.numer > 0, info.denom > 0 else {
            throw MeasurementError.message("Cannot determine the native CPU-counter timebase (status \(status))")
        }
        return CPUCounterClock(numerator: info.numer, denominator: info.denom)
    }

    func seconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(numerator) / Double(denominator) / 1_000_000_000
    }
}

let legacyScenarios = [
    "background", "dashboard", "cpu", "memory", "energy", "navigation", "system", "battery", "thermal",
    "connections", "files", "servers", "inspector"
]
let readingInterval = 0.1
let cpuWindow = 1.0
let probeIdentity = Data("KILLSWITCH_SYNTHETIC_PERFORMANCE_PROBE_PROTOCOL_1".utf8)
let historyPrefix = "killswitch-footprint-history-"

func failure(_ message: String) -> MeasurementError {
    .message("\(message): \(String(cString: strerror(errno)))")
}

func elapsedSeconds(since start: ContinuousClock.Instant) -> Double {
    let elapsed = start.duration(to: .now).components
    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
}

func median(_ values: [UInt64]) -> UInt64 {
    values.sorted()[values.count / 2]
}

func makePrivateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
}

/// Launches one probe command with output captured to a private log; kills and reaps it on every exit path.
func spawnProbe(
    executable: String, arguments: [String], environment: [String: String], log: URL, deadline: Double,
    observe: (pid_t, ContinuousClock.Instant) throws -> Void
) throws -> (status: Int32, usage: rusage, lifetime: Double) {
    let descriptor = Darwin.open(log.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw failure("Cannot create benchmark log") }
    defer { Darwin.close(descriptor) }
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure("Cannot initialize benchmark launch") }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawn_file_actions_adddup2(&actions, descriptor, STDOUT_FILENO) == 0,
          posix_spawn_file_actions_adddup2(&actions, descriptor, STDERR_FILENO) == 0,
          posix_spawn_file_actions_addclose(&actions, descriptor) == 0 else {
        throw MeasurementError.message("Cannot configure benchmark output")
    }
    var argv = ([executable, "--performance-probe"] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    let merged = ProcessInfo.processInfo.environment.merging(environment) { _, replacement in replacement }
    var envp = merged.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { envp.forEach { free($0) } }
    guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
        throw MeasurementError.message("Cannot allocate benchmark arguments")
    }
    var pid: pid_t = 0
    let spawn = posix_spawn(&pid, executable, &actions, nil, &argv, &envp)
    guard spawn == 0 else {
        throw MeasurementError.message("Cannot launch benchmark: \(String(cString: strerror(spawn)))")
    }
    var reaped = false
    defer {
        if !reaped {
            Darwin.kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
    }
    let start = ContinuousClock.now
    var usage = rusage()
    var status: Int32 = 0
    while true {
        let waited = wait4(pid, &status, WNOHANG, &usage)
        if waited == pid { reaped = true; break }
        guard waited >= 0 else { throw failure("Cannot wait for benchmark") }
        guard elapsedSeconds(since: start) <= deadline else {
            throw MeasurementError.message("Probe exceeded its \(Int(deadline))-second deadline")
        }
        try observe(pid, start)
        usleep(useconds_t(readingInterval * 1_000_000))
    }
    return (status, usage, elapsedSeconds(since: start))
}

func reading(pid: Int32, start: ContinuousClock.Instant, clock: CPUCounterClock) throws -> FootprintReading? {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard status == 0 else {
        if errno == ESRCH { return nil }
        throw failure("Cannot read benchmark process \(pid)")
    }
    return FootprintReading(
        elapsed: elapsedSeconds(since: start),
        cpuSeconds: clock.seconds(info.ri_user_time + info.ri_system_time),
        residentBytes: info.ri_resident_size, footprintBytes: info.ri_phys_footprint
    )
}

/// Parses `KILLSWITCH_PROBE_COLLECTORS cpu_seconds=... max_rss_bytes=...` from the probe log.
func collectorUsage(log: URL) throws -> (cpuSeconds: Double, peakResidentBytes: UInt64)? {
    let text = try String(contentsOf: log, encoding: .utf8)
    guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("KILLSWITCH_PROBE_COLLECTORS ") }) else {
        return nil
    }
    var fields: [String: String] = [:]
    for pair in line.split(separator: " ").dropFirst() {
        let parts = pair.split(separator: "=", maxSplits: 1)
        if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
    }
    guard let cpu = fields["cpu_seconds"].flatMap(Double.init), cpu.isFinite, cpu >= 0,
          let rss = fields["max_rss_bytes"].flatMap(UInt64.init) else {
        throw MeasurementError.message("The probe reported unreadable collector usage: \(line)")
    }
    return (cpu, rss)
}

func metrics(
    readings: [FootprintReading], usage: rusage, lifetime: Double, warmup: Double,
    collectors: (cpuSeconds: Double, peakResidentBytes: UInt64)?
) throws -> FootprintMetrics {
    let steady = readings.filter { $0.elapsed >= warmup }
    guard let first = steady.first, let last = steady.last, steady.count >= 10, last.elapsed - first.elapsed >= cpuWindow else {
        throw MeasurementError.message("The probe did not expose enough steady-state readings")
    }
    var windows: [Double] = []
    var windowStart = first
    for current in steady.dropFirst() where current.elapsed - windowStart.elapsed >= cpuWindow {
        windows.append(100 * (current.cpuSeconds - windowStart.cpuSeconds) / (current.elapsed - windowStart.elapsed))
        windowStart = current
    }
    windows.sort()
    guard !windows.isEmpty, windows.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
        throw MeasurementError.message("The probe returned invalid CPU counters")
    }
    // Least-squares slope of physical footprint over the steady window.
    let meanTime = steady.reduce(0) { $0 + $1.elapsed } / Double(steady.count)
    let meanBytes = steady.reduce(0) { $0 + Double($1.footprintBytes) } / Double(steady.count)
    let covariance = steady.reduce(0) { $0 + ($1.elapsed - meanTime) * (Double($1.footprintBytes) - meanBytes) }
    let variance = steady.reduce(0) { $0 + ($1.elapsed - meanTime) * ($1.elapsed - meanTime) }
    let tail = steady.suffix(max(1, steady.count / 3))
    let waited = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    let duration = last.elapsed - first.elapsed
    return FootprintMetrics(
        measuredSeconds: duration, lifetimeSeconds: lifetime,
        appCPUSeconds: last.cpuSeconds,
        appAverageCPUPercent: 100 * (last.cpuSeconds - first.cpuSeconds) / duration,
        appP95CPUPercent: windows[min(windows.count - 1, Int(Double(windows.count) * 0.95))],
        steadyResidentBytes: median(tail.map(\.residentBytes)),
        peakResidentBytes: max(UInt64(usage.ru_maxrss), readings.map(\.residentBytes).max() ?? 0),
        steadyFootprintBytes: median(tail.map(\.footprintBytes)),
        peakFootprintBytes: readings.map(\.footprintBytes).max() ?? 0,
        footprintGrowthBytesPerHour: variance > 0 ? covariance / variance * 3_600 : 0,
        collectorCPUSeconds: collectors?.cpuSeconds,
        collectorAverageCPUPercent: collectors.map { 100 * $0.cpuSeconds / lifetime },
        collectorPeakResidentBytes: collectors?.peakResidentBytes,
        combinedLifetimeCPUPercent: collectors.map { 100 * (last.cpuSeconds + $0.cpuSeconds) / lifetime },
        waitedCPUSecondsIncludingChildren: waited
    )
}

func sysctlString(_ name: String) throws -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { throw failure("Cannot read \(name)") }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { throw failure("Cannot read \(name)") }
    return String(cString: bytes)
}

func toolchainVersion() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    process.arguments = ["swift", "--version"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)
}

/// Reads the probe's footprint scenarios; probes that predate `--list-scenarios` support the legacy set.
func describe(name: String, revision: String, executable: String, directory: URL) throws -> ProbeDescription {
    let log = directory.appendingPathComponent("\(name)-scenarios.log")
    let result = try spawnProbe(
        executable: executable, arguments: ["--list-scenarios"], environment: [:], log: log, deadline: 30
    ) { _, _ in }
    let output = try String(contentsOf: log, encoding: .utf8)
    if result.status == 0 {
        let scenarios = output.split(separator: "\n").map(String.init)
        guard !scenarios.isEmpty else { throw MeasurementError.message("Probe \(name) listed no scenarios") }
        return ProbeDescription(name: name, revision: revision, listsScenarios: true, scenarios: scenarios, historySeedSeconds: nil)
    }
    return ProbeDescription(name: name, revision: revision, listsScenarios: false, scenarios: legacyScenarios, historySeedSeconds: nil)
}

struct Options {
    var probes: [(name: String, path: String)] = []
    var revisions: [String: String] = [:]
    var output: String?
    var seconds = 30.0
    var warmup = 3.0
    var repetitions = 3
    var processes = 1_000
    var historyProcesses = 500
    var scenarios = ["background", "hidden", "dashboard", "cpu", "memory", "energy"]
    var suite: String?
    var injectedRegression: String?

    static let usage = """
        Usage: measure-footprint --probe NAME=PROBE --revision NAME=REVISION [--probe NAME=PROBE --revision NAME=REVISION]
          --output REPORT.json [--seconds 30] [--warmup 3] [--repetitions 3] [--processes 1000]
          [--history-processes 500] [--scenarios a,b] [--suite NAME] [--inject-regression cpu|memory]
        The first probe is the candidate. Others are references, measured in alternating order.
        """

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw MeasurementError.message("Missing value for \(arguments[index - 1])\n\(usage)") }
            return arguments[index]
        }
        func pair(_ text: String) throws -> (String, String) {
            let parts = text.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                  parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                throw MeasurementError.message("Expected NAME=VALUE, got \(text)\n\(usage)")
            }
            return (parts[0], parts[1])
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--probe": let (name, path) = try pair(try value()); options.probes.append((name, path))
            case "--revision": let (name, revision) = try pair(try value()); options.revisions[name] = revision
            case "--output": options.output = try value()
            case "--seconds": options.seconds = Double(try value()) ?? -1
            case "--warmup": options.warmup = Double(try value()) ?? -1
            case "--repetitions": options.repetitions = Int(try value()) ?? -1
            case "--processes": options.processes = Int(try value()) ?? -1
            case "--history-processes": options.historyProcesses = Int(try value()) ?? -1
            case "--scenarios": options.scenarios = try value().split(separator: ",").map(String.init)
            case "--suite": options.suite = try value()
            case "--inject-regression": options.injectedRegression = try value()
            default: throw MeasurementError.message("Unknown argument \(arguments[index])\n\(usage)")
            }
            index += 1
        }
        guard !options.probes.isEmpty, Set(options.probes.map({ $0.name })).count == options.probes.count,
              options.probes.allSatisfy({ options.revisions[$0.name] != nil }),
              Set(options.revisions.keys) == Set(options.probes.map({ $0.name })), options.output != nil,
              (3...7_200).contains(options.seconds), (1...30).contains(options.warmup),
              options.seconds + options.warmup <= 7_200, (1...20).contains(options.repetitions),
              (1...5_000).contains(options.processes), (1...5_000).contains(options.historyProcesses),
              !options.scenarios.isEmpty, Set(options.scenarios).count == options.scenarios.count,
              options.injectedRegression == nil || ["cpu", "memory"].contains(options.injectedRegression!) else {
            throw MeasurementError.message("Invalid or incomplete options.\n\(usage)")
        }
        return options
    }
}

func run() throws -> Bool {
    let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    let clock = try CPUCounterClock.current()
    for probe in options.probes {
        let path = URL(fileURLWithPath: probe.path).standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw MeasurementError.message("Probe \(probe.name) is not executable at \(path); build it first")
        }
        let image = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        guard image.range(of: probeIdentity) != nil else {
            throw MeasurementError.message("\(path) is not an isolated performance probe. Rebuild with KILLSWITCH_PERFORMANCE_PROBE; nothing was launched.")
        }
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("killswitch-footprint-\(UUID().uuidString)")
    try makePrivateDirectory(directory)
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { fputs("Benchmark cleanup failed for \(directory.path): \(error.localizedDescription)\n", stderr) }
    }

    var probes: [ProbeDescription] = []
    var paths: [String: String] = [:]
    for probe in options.probes {
        let path = URL(fileURLWithPath: probe.path).standardizedFileURL.path
        paths[probe.name] = path
        probes.append(try describe(name: probe.name, revision: options.revisions[probe.name]!, executable: path, directory: directory))
    }
    let candidate = probes[0]
    let missing = options.scenarios.filter { !candidate.scenarios.contains($0) }
    guard missing.isEmpty else {
        throw MeasurementError.message("Candidate probe does not support: \(missing.joined(separator: ", "))")
    }

    // Seed one near-retention history per probe; each live-history run receives a private copy.
    var seeds: [String: URL] = [:]
    if options.scenarios.contains("live-history") {
        for (index, probe) in probes.enumerated() where probe.scenarios.contains("live-history") {
            let seed = directory.appendingPathComponent("\(historyPrefix)seed-\(probe.name)")
            try makePrivateDirectory(seed)
            let log = directory.appendingPathComponent("\(probe.name)-seed.log")
            let started = ContinuousClock.now
            let result = try spawnProbe(
                executable: paths[probe.name]!, arguments: ["--seed-history", String(options.historyProcesses)],
                environment: ["KILLSWITCH_PROBE_HISTORY_DIRECTORY": seed.path], log: log, deadline: 1_800
            ) { _, _ in }
            guard result.status == 0 else {
                throw MeasurementError.message("History seeding failed for \(probe.name): \((try? String(contentsOf: log, encoding: .utf8)) ?? "")")
            }
            seeds[probe.name] = seed
            probes[index] = ProbeDescription(
                name: probe.name, revision: probe.revision, listsScenarios: probe.listsScenarios,
                scenarios: probe.scenarios, historySeedSeconds: elapsedSeconds(since: started)
            )
            print(String(format: "Seeded live-history for %@ in %.1f s", probe.name, elapsedSeconds(since: started)))
        }
    }

    var runs: [FootprintRun] = []
    var order = 0
    for repetition in 1...options.repetitions {
        for scenario in options.scenarios {
            // Alternate probe order between repetitions so runner drift affects candidates and references equally.
            let ordered = repetition % 2 == 1 ? probes : Array(probes.reversed())
            for probe in ordered {
                order += 1
                guard probe.scenarios.contains(scenario) else {
                    runs.append(FootprintRun(
                        probe: probe.name, scenario: scenario, repetition: repetition, order: order,
                        status: "unsupported", error: "This probe revision does not provide the scenario.",
                        injectedRegression: nil, metrics: nil, readings: []
                    ))
                    continue
                }
                let history = directory.appendingPathComponent("\(historyPrefix)\(order)")
                var readings: [FootprintReading] = []
                do {
                    try makePrivateDirectory(history)
                    if scenario == "live-history", let seed = seeds[probe.name] {
                        for file in try FileManager.default.contentsOfDirectory(atPath: seed.path) {
                            try FileManager.default.copyItem(
                                at: seed.appendingPathComponent(file), to: history.appendingPathComponent(file)
                            )
                        }
                    }
                    var environment = ["KILLSWITCH_PROBE_HISTORY_DIRECTORY": history.path]
                    if probe.name == candidate.name, let injected = options.injectedRegression {
                        environment["KILLSWITCH_PROBE_INJECT_REGRESSION"] = injected
                    }
                    let log = directory.appendingPathComponent("run-\(order).log")
                    let probeSeconds = options.seconds + options.warmup
                    let result = try spawnProbe(
                        executable: paths[probe.name]!,
                        arguments: [scenario, String(probeSeconds), String(options.processes)],
                        environment: environment, log: log, deadline: probeSeconds + 60
                    ) { pid, start in
                        if let value = try reading(pid: pid, start: start, clock: clock) { readings.append(value) }
                    }
                    guard result.status == 0 else {
                        let detail = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                        throw MeasurementError.message("Probe exited with wait status \(result.status): \(detail)")
                    }
                    let collectors = try collectorUsage(log: log)
                    if probe.listsScenarios && collectors == nil {
                        throw MeasurementError.message("The probe did not report collector usage")
                    }
                    let measured = try metrics(
                        readings: readings, usage: result.usage, lifetime: result.lifetime,
                        warmup: options.warmup, collectors: collectors
                    )
                    runs.append(FootprintRun(
                        probe: probe.name, scenario: scenario, repetition: repetition, order: order,
                        status: "measured", error: nil,
                        injectedRegression: probe.name == candidate.name ? options.injectedRegression : nil,
                        metrics: measured, readings: readings
                    ))
                    print(String(
                        format: "%@ %@ #%d: %.2f%% app CPU (p95 %.2f%%), %@ collector CPU, %.1f MiB steady footprint",
                        probe.name, scenario, repetition, measured.appAverageCPUPercent, measured.appP95CPUPercent,
                        measured.collectorAverageCPUPercent.map { String(format: "%.2f%%", $0) } ?? "unreported",
                        Double(measured.steadyFootprintBytes) / 1_048_576
                    ))
                } catch {
                    runs.append(FootprintRun(
                        probe: probe.name, scenario: scenario, repetition: repetition, order: order,
                        status: "failed", error: error.localizedDescription,
                        injectedRegression: nil, metrics: nil, readings: readings
                    ))
                    fputs("\(probe.name) \(scenario) #\(repetition) failed: \(error.localizedDescription)\n", stderr)
                }
                try? FileManager.default.removeItem(at: history)
            }
        }
    }

#if arch(arm64)
    let architecture = "arm64"
#else
    let architecture = "x86_64"
#endif
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let model = try sysctlString("hw.model")
    let cpus = ProcessInfo.processInfo.processorCount
    let environment = FootprintEnvironment(
        key: "macos\(version.majorVersion)-\(architecture)-\(model)-\(cpus)cpu",
        operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
        operatingSystemMajor: version.majorVersion, hardwareModel: model, architecture: architecture,
        logicalCPUs: cpus, physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory, toolchain: toolchainVersion(),
        machTimebaseNumerator: clock.numerator, machTimebaseDenominator: clock.denominator
    )
    let report = FootprintReport(
        schemaVersion: 3, generatedAt: ISO8601DateFormatter().string(from: Date()),
        configuration: "Swift release (-O), KILLSWITCH_PERFORMANCE_PROBE",
        environment: environment,
        settings: FootprintSettings(
            suite: options.suite, seconds: options.seconds, warmupSeconds: options.warmup,
            repetitions: options.repetitions, processes: options.processes, historyProcesses: options.historyProcesses,
            readingIntervalSeconds: readingInterval, cpuWindowSeconds: cpuWindow, scenarios: options.scenarios,
            injectedRegression: options.injectedRegression
        ),
        probes: probes,
        definitions: [
            "cpu": "100% equals one logical CPU core; not divided by CPU count. Kernel Mach ticks converted with the native timebase.",
            "appAverageCPUPercent": "Probe process only, over the steady window after warmupSeconds.",
            "appP95CPUPercent": "95th percentile of consecutive cpuWindowSeconds windows in the steady window.",
            "collectorCPUSeconds": "Reaped child collectors (ps, nettop, netstat, top, pmset, memory_pressure) from the probe's RUSAGE_CHILDREN over its whole lifetime. Null only for probes that predate collector reporting.",
            "collectorAverageCPUPercent": "collectorCPUSeconds divided by probe lifetime, including warm-up.",
            "collectorPeakResidentBytes": "Largest resident size of any single reaped collector (RUSAGE_CHILDREN ru_maxrss).",
            "combinedLifetimeCPUPercent": "App plus collector CPU seconds over the probe lifetime.",
            "steadyFootprintBytes": "Median physical footprint (ri_phys_footprint, compressed and dirty memory charged to the process) over the final third of the steady window.",
            "steadyResidentBytes": "Median resident set size (ri_resident_size, includes shared clean pages) over the final third.",
            "peakFootprintBytes": "Largest footprint observed at readingIntervalSeconds, not the lifetime kernel peak.",
            "peakResidentBytes": "Largest of observed RSS and wait4 ru_maxrss.",
            "footprintGrowthBytesPerHour": "Least-squares slope of physical footprint over the steady window.",
            "aggregation": "Checks compare the median of measured repetitions per probe and scenario. Failed runs are kept with their error; no zeroes are substituted."
        ],
        coverage: "Synthetic scenarios publish fictional rows and 51-sample history; live-* scenarios run the real sampler and collectors with an isolated, harness-owned history database (live-history seeds a synthetic 24-hour database first). hidden and live-background keep the dashboard view tree alive with the window hidden. Offscreen AppKit drawing only; no desktop interaction, real history, cleanup, updates, startup changes, or privileged diagnostics.",
        runs: runs
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(report).write(to: URL(fileURLWithPath: options.output!), options: .atomic)
    let failed = runs.filter { $0.status == "failed" }
    if !failed.isEmpty { fputs("\(failed.count) measurement run(s) failed; see the report.\n", stderr) }
    return failed.isEmpty
}

do {
    exit(try run() ? EXIT_SUCCESS : EXIT_FAILURE)
} catch {
    fputs("Footprint measurement failed: \(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}
