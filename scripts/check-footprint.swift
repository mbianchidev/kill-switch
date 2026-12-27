#!/usr/bin/env swift
// Compares measure-footprint reports with the reviewed baseline and paired references. See docs/performance.md.
import Foundation

struct Report: Decodable {
    struct Environment: Decodable { let key: String; let operatingSystem: String; let toolchain: String? }
    struct Settings: Decodable {
        let suite: String?
        let seconds: Double
        let processes: Int
        let historyProcesses: Int
        let scenarios: [String]
        let injectedRegression: String?
    }
    struct Probe: Decodable { let name: String; let revision: String }
    struct Run: Decodable {
        let probe: String
        let scenario: String
        let status: String
        let error: String?
        let metrics: [String: Double]?
    }
    let schemaVersion: Int
    let environment: Environment
    let settings: Settings
    let probes: [Probe]
    let runs: [Run]
}

struct Budget: Codable {
    let baseline: Double
    let budget: Double
}

struct Baseline: Codable {
    struct Paired: Codable {
        let relativeTolerance: Double
        let absoluteTolerance: [String: Double]
    }
    struct Suite: Codable {
        let seconds: Double
        let processes: Int
        let historyProcesses: Int?
        let source: String
        let scenarios: [String: [String: Budget]]
    }
    struct Environment: Codable {
        let key: String
        let description: String
        let suites: [String: Suite]
    }
    let schemaVersion: Int
    let procedure: String
    let rationale: String
    let paired: Paired
    var environments: [Environment]
}

enum CheckError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

/// Exit status when only paired regressions were found and `--pending` asks to measure them again.
let needsConfirmation: Int32 = 3

let byteMetrics: Set<String> = ["steadyFootprintBytes", "peakFootprintBytes", "steadyResidentBytes", "peakResidentBytes",
                                "collectorPeakResidentBytes"]

func format(_ metric: String, _ value: Double?) -> String {
    guard let value else { return "n/a" }
    if metric == "footprintGrowthBytesPerHour" { return String(format: "%.1f MiB/h", value / 1_048_576) }
    if byteMetrics.contains(metric) { return String(format: "%.1f MiB", value / 1_048_576) }
    if metric.hasSuffix("Percent") { return String(format: "%.2f%%", value) }
    return String(format: "%.3f", value)
}

func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

func mean(_ values: [Double]) -> Double? {
    values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
}

func load<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
    do { return try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: path))) }
    catch { throw CheckError.message("Cannot read \(path): \(error.localizedDescription)") }
}

func values(_ report: Report, probe: String, scenario: String, metric: String) -> [Double] {
    report.runs.filter { $0.probe == probe && $0.scenario == scenario && $0.status == "measured" }
        .compactMap { $0.metrics?[metric] }
}

/// Suggests budgets from repeated runs: the larger of +25% and four standard deviations above the median, plus a
/// per-metric floor that absorbs sub-noise differences. Output must be reviewed before it replaces a baseline.
func derive(reports: [Report], key: String, suite: String, source: String) throws -> Baseline.Suite {
    let floors: [String: Double] = [
        "appAverageCPUPercent": 0.3, "appP95CPUPercent": 1.5, "collectorAverageCPUPercent": 0.3,
        "combinedLifetimeCPUPercent": 0.5, "steadyFootprintBytes": 8 * 1_048_576, "peakFootprintBytes": 16 * 1_048_576,
        "footprintGrowthBytesPerHour": 16 * 1_048_576
    ]
    guard let first = reports.first else { throw CheckError.message("Derivation needs at least one report") }
    for report in reports where report.environment.key != key || report.settings.suite != suite
        || report.settings.seconds != first.settings.seconds || report.settings.processes != first.settings.processes {
        throw CheckError.message("Derivation reports must share environment, suite, duration, and process count")
    }
    var scenarios: [String: [String: Budget]] = [:]
    for scenario in first.settings.scenarios {
        var budgets: [String: Budget] = [:]
        for (metric, floor) in floors {
            let samples = reports.flatMap { values($0, probe: $0.probes[0].name, scenario: scenario, metric: metric) }
            guard samples.count >= 3, let center = median(samples) else { continue }
            if metric == "footprintGrowthBytesPerHour" && suite != "extended" { continue }
            let mean = samples.reduce(0, +) / Double(samples.count)
            let deviation = (samples.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(samples.count - 1)).squareRoot()
            let budget = max(center * 1.25, center + 4 * deviation) + floor
            budgets[metric] = Budget(baseline: center, budget: (budget * 1_000).rounded(.up) / 1_000)
        }
        if !budgets.isEmpty { scenarios[scenario] = budgets }
    }
    return Baseline.Suite(
        seconds: first.settings.seconds, processes: first.settings.processes,
        historyProcesses: first.settings.scenarios.contains("live-history") ? first.settings.historyProcesses : nil,
        source: source, scenarios: scenarios
    )
}

struct Options {
    var reports: [String] = []
    var baseline: String?
    var summary: String?
    var expectViolation = false
    var confirmation: String?
    var pending: String?
    var derive: String?
    var source: String?

    static let usage = """
        Usage: check-footprint --report REPORT.json --baseline BASELINE.json [--summary SUMMARY.md] [--expect-violation]
                               [--pending SCENARIOS.txt | --confirmation REPORT.json]
               check-footprint --report REPORT.json [--report ...] --baseline BASELINE.json --derive OUTPUT.json --source TEXT
        """

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < arguments.count else { throw CheckError.message(usage) }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--report": options.reports.append(try value())
            case "--baseline": options.baseline = try value()
            case "--summary": options.summary = try value()
            case "--expect-violation": options.expectViolation = true
            case "--pending": options.pending = try value()
            case "--confirmation": options.confirmation = try value()
            case "--derive": options.derive = try value()
            case "--source": options.source = try value()
            default: throw CheckError.message("Unknown argument \(arguments[index])\n\(usage)")
            }
            index += 1
        }
        guard !options.reports.isEmpty, options.baseline != nil,
              options.pending == nil || options.confirmation == nil,
              options.derive == nil || (options.pending == nil && options.confirmation == nil),
              options.derive == nil ? options.reports.count == 1 && options.source == nil : options.source != nil else {
            throw CheckError.message(usage)
        }
        return options
    }
}

func check() throws -> Int32 {
    let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    var baseline = try load(Baseline.self, options.baseline!)
    let reports = try options.reports.map { try load(Report.self, $0) }
    for report in reports where report.schemaVersion != 3 {
        throw CheckError.message("Unsupported report schema \(report.schemaVersion); rerun scripts/measure-footprint.swift")
    }
    if let output = options.derive {
        let report = reports[0]
        guard let suite = report.settings.suite else { throw CheckError.message("Derivation needs reports with --suite") }
        let derived = try derive(reports: reports, key: report.environment.key, suite: suite, source: options.source!)
        if let index = baseline.environments.firstIndex(where: { $0.key == report.environment.key }) {
            var suites = baseline.environments[index].suites
            suites[suite] = derived
            baseline.environments[index] = Baseline.Environment(
                key: report.environment.key, description: baseline.environments[index].description, suites: suites
            )
        } else {
            baseline.environments.append(Baseline.Environment(
                key: report.environment.key, description: "Describe this controlled environment before review.",
                suites: [suite: derived]
            ))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(baseline).write(to: URL(fileURLWithPath: output), options: .atomic)
        print("Wrote a proposed baseline to \(output). Review it before committing; budgets never update automatically.")
        return 0
    }

    let report = reports[0]
    let candidate = report.probes[0]
    var errors: [String] = []
    var violations: [String] = []
    var notes: [String] = []
    var rows: [String] = []
    for run in report.runs where run.status == "failed" {
        errors.append("\(run.probe) \(run.scenario): \(run.error ?? "failed without detail")")
    }
    for scenario in report.settings.scenarios
    where values(report, probe: candidate.name, scenario: scenario, metric: "appAverageCPUPercent").isEmpty {
        errors.append("No measured \(candidate.name) run for \(scenario).")
    }

    // Absolute budgets from the reviewed, versioned baseline. A run outside a reviewed environment never passes silently.
    let suiteName = report.settings.suite ?? "unnamed"
    if let environment = baseline.environments.first(where: { $0.key == report.environment.key }),
       let suite = environment.suites[suiteName] {
        if suite.seconds != report.settings.seconds || suite.processes != report.settings.processes
            || (suite.historyProcesses.map { $0 != report.settings.historyProcesses } ?? false) {
            errors.append("Suite \(suiteName) settings differ from the reviewed baseline; measurements are not comparable.")
        }
        for (scenario, budgets) in suite.scenarios.sorted(by: { $0.key < $1.key }) {
            guard report.settings.scenarios.contains(scenario) else {
                // Canaries measure a subset of the suite they borrow budgets from.
                if report.settings.injectedRegression == nil {
                    errors.append("Reviewed scenario \(scenario) was not measured.")
                }
                continue
            }
            for (metric, limit) in budgets.sorted(by: { $0.key < $1.key }) {
                let measured = median(values(report, probe: candidate.name, scenario: scenario, metric: metric))
                let state: String
                if let measured {
                    state = measured > limit.budget ? "**over budget**" : "ok"
                    if measured > limit.budget {
                        violations.append("\(scenario) \(metric) \(format(metric, measured)) exceeds budget \(format(metric, limit.budget))")
                    }
                } else {
                    state = "**missing**"
                    errors.append("\(scenario) \(metric) has no measured value.")
                }
                rows.append("| \(scenario) | \(metric) | \(format(metric, measured)) | \(format(metric, limit.baseline)) | \(format(metric, limit.budget)) | \(state) |")
            }
        }
        for scenario in report.settings.scenarios where suite.scenarios[scenario] == nil {
            notes.append("\(scenario) has no reviewed budget in \(suiteName); it is reported but not enforced.")
        }
    } else {
        errors.append("Unsupported environment or suite: no reviewed baseline for \(report.environment.key) / \(suiteName). Measure and review one before enforcing budgets.")
    }

    let confirmation = try options.confirmation.map { try load(Report.self, $0) }
    if let confirmation {
        if confirmation.schemaVersion != report.schemaVersion || confirmation.environment.key != report.environment.key
            || confirmation.settings.suite != report.settings.suite || confirmation.settings.seconds != report.settings.seconds
            || confirmation.settings.processes != report.settings.processes
            || confirmation.probes.map({ [$0.name, $0.revision] }) != report.probes.map({ [$0.name, $0.revision] }) {
            errors.append("The confirmation runs differ from the first report in environment, settings or revisions.")
        }
        for run in confirmation.runs where run.status == "failed" {
            errors.append("Confirmation \(run.probe) \(run.scenario): \(run.error ?? "failed without detail")")
        }
    }

    let budgetViolations = violations.count

    // Paired comparison with references measured in alternating order on the same runner.
    var pairedRows: [String] = []
    var pending: Set<String> = []
    func exceeds(_ current: Double, _ previous: Double, _ absolute: Double) -> Bool {
        current > previous * (1 + baseline.paired.relativeTolerance) && current - previous > absolute
    }
    for reference in report.probes.dropFirst() {
        for scenario in report.settings.scenarios {
            for (metric, absolute) in baseline.paired.absoluteTolerance.sorted(by: { $0.key < $1.key }) {
                guard let current = median(values(report, probe: candidate.name, scenario: scenario, metric: metric)) else { continue }
                guard let previous = median(values(report, probe: reference.name, scenario: scenario, metric: metric)) else {
                    if metric == "appAverageCPUPercent" {
                        notes.append("\(reference.name) has no comparable \(scenario) measurement; only the absolute budget applies.")
                    }
                    continue
                }
                var state = "ok"
                if exceeds(current, previous, absolute) {
                    let finding = "\(scenario) \(metric) \(format(metric, current)) regressed from \(reference.name) \(format(metric, previous))"
                    if let confirmation {
                        // Means, because memory of some scenarios settles at one of two levels and a median flips between them.
                        let extra = [candidate.name, reference.name].map { values(confirmation, probe: $0, scenario: scenario, metric: metric) }
                        let all = [candidate.name, reference.name].map { values(report, probe: $0, scenario: scenario, metric: metric) }
                        if extra[0].isEmpty || extra[0].count != extra[1].count {
                            state = "**unconfirmed**"
                            errors.append("\(finding), and the confirmation has no complete pairs for it.")
                        } else if let currentMean = mean(all[0] + extra[0]), let previousMean = mean(all[1] + extra[1]) {
                            let result = "\(format(metric, currentMean)) against \(format(metric, previousMean)) on average over \(all[0].count + extra[0].count) runs"
                            if exceeds(currentMean, previousMean, absolute) {
                                state = "**regressed**"
                                violations.append("\(finding); confirmed: \(result)")
                            } else {
                                state = "not confirmed"
                                notes.append("\(finding); not confirmed: \(result).")
                            }
                        }
                    } else {
                        state = "**regressed**"
                        pending.insert(scenario)
                        violations.append(finding)
                    }
                }
                let change = previous > 0 ? String(format: "%+.1f%%", 100 * (current - previous) / previous) : "n/a"
                pairedRows.append("| \(scenario) | \(metric) | \(format(metric, current)) | \(format(metric, previous)) | \(change) | \(state) |")
            }
        }
    }

    var summary = ["## KillSwitch footprint: \(suiteName)", "",
                   "Environment `\(report.environment.key)` · \(report.environment.operatingSystem) · \(report.environment.toolchain ?? "toolchain unavailable")",
                   "Candidate `\(candidate.revision)` · \(Int(report.settings.seconds)) s × \(report.settings.processes) processes · medians of measured repetitions",
                   ""]
    if let injected = report.settings.injectedRegression {
        summary += ["Canary: a deliberate `\(injected)` regression was injected into the candidate.", ""]
    }
    if !rows.isEmpty {
        summary += ["| Scenario | Metric | Measured | Baseline | Budget | Status |", "| --- | --- | --- | --- | --- | --- |"] + rows + [""]
    }
    if !pairedRows.isEmpty {
        let references = report.probes.dropFirst().map { "`" + $0.name + "` " + $0.revision }.joined(separator: ", ")
        summary += ["Paired with \(references) (relative tolerance \(Int(baseline.paired.relativeTolerance * 100))% and an absolute floor):", "",
                    "| Scenario | Metric | Candidate | Reference | Change | Status |", "| --- | --- | --- | --- | --- | --- |"] + pairedRows + [""]
    }
    for (title, items) in [("Measurement errors", errors), ("Budget violations", violations), ("Notes", notes)] where !items.isEmpty {
        summary += ["**\(title)**", ""] + items.map { "- \($0)" } + [""]
    }
    let verdict: String
    let status: Int32
    if options.expectViolation {
        let detected = errors.isEmpty && !violations.isEmpty
        verdict = detected ? "Canary passed: the injected regression was detected." : "Canary FAILED: the injected regression was not detected cleanly."
        status = detected ? 0 : 1
    } else if !errors.isEmpty {
        verdict = "FAILED: measurement errors or an unsupported environment."
        status = 1
    } else if let path = options.pending, !pending.isEmpty, budgetViolations == 0 {
        try report.settings.scenarios.filter(pending.contains).joined(separator: ",")
            .write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        verdict = "Unconfirmed: a paired regression must be measured again."
        status = needsConfirmation
    } else if !violations.isEmpty {
        verdict = "FAILED: CPU/RAM budget violations."
        status = 1
    } else {
        verdict = "Passed: within reviewed budgets and paired tolerances."
        status = 0
    }
    summary += ["**\(verdict)**", ""]
    let text = summary.joined(separator: "\n")
    print(text)
    if let path = options.summary {
        try text.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
    }
    return status
}

do {
    exit(try check())
} catch {
    fputs("Footprint check failed: \(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}
