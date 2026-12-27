#!/usr/bin/env swift
// Runs a compiled check-footprint on fictional reports. Usage: test-check-footprint CHECKER
import Foundation

let cpu = "appAverageCPUPercent"
let memory = "steadyFootprintBytes"
let mib = 1_048_576.0

struct Failure: Error { let message: String }

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: test-check-footprint CHECKER\n", stderr)
    exit(2)
}
let checker = URL(fileURLWithPath: CommandLine.arguments[1])
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("test-check-footprint-\(UUID().uuidString)")

func run(_ probe: String, _ metric: String, _ value: Double?) -> [String: Any] {
    guard let value else { return ["probe": probe, "scenario": "hidden", "status": "failed", "error": "fictional failure"] }
    var metrics = [cpu: 5.0, memory: 50 * mib]
    metrics[metric] = value
    return ["probe": probe, "scenario": "hidden", "status": "measured", "metrics": metrics]
}

func report(_ metric: String, _ candidate: [Double?], _ reference: [Double?], revision: String = "new") -> [String: Any] {
    [
        "schemaVersion": 3,
        "environment": ["key": "fictional", "operatingSystem": "fictional"],
        "settings": ["suite": "pull-request", "seconds": 30, "processes": 1000, "historyProcesses": 500, "scenarios": ["hidden"]],
        "probes": [["name": "candidate", "revision": revision], ["name": "reference", "revision": "old"]],
        "runs": candidate.map { run("candidate", metric, $0) } + reference.map { run("reference", metric, $0) }
    ]
}

let baseline: [String: Any] = [
    "schemaVersion": 1, "procedure": "fictional", "rationale": "fictional",
    "paired": ["relativeTolerance": 0.25, "absoluteTolerance": [cpu: 2, memory: 8 * mib]],
    "environments": [["key": "fictional", "description": "fictional", "suites": ["pull-request": [
        "seconds": 30, "processes": 1000, "source": "fictional",
        "scenarios": ["hidden": [cpu: ["baseline": 5, "budget": 20]]]
    ]]]]
]

func write(_ value: [String: Any], _ name: String) throws -> String {
    let url = directory.appendingPathComponent(name)
    try JSONSerialization.data(withJSONObject: value).write(to: url)
    return url.path
}

func expect(_ status: Int32, _ name: String, _ first: [String: Any], confirmation: [String: Any]? = nil, pending: Bool = false) throws {
    let pendingFile = directory.appendingPathComponent("pending")
    try? FileManager.default.removeItem(at: pendingFile)
    var arguments = ["--baseline", try write(baseline, "baseline.json"), "--report", try write(first, "report.json")]
    if let confirmation { arguments += ["--confirmation", try write(confirmation, "confirmation.json")] }
    if pending { arguments += ["--pending", pendingFile.path] }
    let process = Process()
    let output = Pipe()
    process.executableURL = checker
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == status else {
        throw Failure(message: "\(name): expected exit \(status), got \(process.terminationStatus)\n\(text)")
    }
    let scenarios = try? String(contentsOf: pendingFile, encoding: .utf8)
    guard scenarios == (status == 3 ? "hidden" : nil) else {
        throw Failure(message: "\(name): unexpected scenarios to confirm: \(scenarios ?? "none")")
    }
    print("ok: \(name)")
}

let six = { (value: Double) in [Double?](repeating: value, count: 6) }
let slower = report(cpu, [9, 9, 9], [5, 5, 5])

do {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    try expect(0, "equal revisions pass", report(cpu, [5, 5, 5], [5, 5, 5]), pending: true)
    try expect(3, "a paired regression asks for confirmation", slower, pending: true)
    try expect(1, "a paired regression fails without confirmation", slower)
    try expect(1, "a regression that persists fails", slower, confirmation: report(cpu, six(9), six(5)))
    try expect(0, "a difference that disappears passes", slower, confirmation: report(cpu, six(5), six(5)))

    let low = 52 * mib, high = 66 * mib
    try expect(0, "memory that settles at one of two levels passes", report(memory, [high, high, low], [low, low, high]),
               confirmation: report(memory, [high, low, high, high, low, high], [low, high, low, high, high, low]))
    try expect(1, "memory that grows in every run fails", report(memory, [high, high, high], [low, low, low]),
               confirmation: report(memory, six(high), six(low)))

    try expect(1, "a budget violation is never measured again", report(cpu, [30, 30, 30], [5, 5, 5]), pending: true)
    try expect(1, "a budget violation is not excused by a confirmation", report(cpu, [30, 30, 30], [5, 5, 5]),
               confirmation: report(cpu, six(5), six(5)))
    try expect(1, "a failed measurement is never measured again", report(cpu, [9, 9, nil], [5, 5, 5]), pending: true)
    try expect(1, "a failed confirmation run fails", slower, confirmation: report(cpu, [5, 5, 5, 5, 5, nil], six(5)))
    try expect(1, "an empty confirmation fails", slower, confirmation: report(cpu, [], []))
    try expect(1, "a confirmation of another revision fails", slower,
               confirmation: report(cpu, six(5), six(5), revision: "other"))
} catch let failure as Failure {
    fputs("FAILED: \(failure.message)\n", stderr)
    exit(EXIT_FAILURE)
} catch {
    fputs("FAILED: \(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}
