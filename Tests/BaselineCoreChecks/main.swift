import BaselineCore
import Darwin
import Foundation

@main
struct BaselineCoreChecks {
    private static var failures: [String] = []
    private static var count = 0

    static func main() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BaselineCoreChecks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        checkComparison()
        checkCodecAndMarkdown()
        checkSchedule()
        do { try checkLibrary(root: root) } catch { check(false, "library fixture: \(error.localizedDescription)") }
        if failures.isEmpty {
            print("BaselineCoreChecks: \(count) checks passed")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            fputs("BaselineCoreChecks: \(failures.count) of \(count) checks failed\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    static let machine = BaselineMachine(computerName: "Synthetic Mac", model: "Synthetic1,1", operatingSystem: "99.0")

    static func baseline(_ name: String, at seconds: TimeInterval, _ sections: [BaselineSection]) -> Baseline {
        Baseline(name: name, createdAt: Date(timeIntervalSince1970: seconds), machine: machine, sections: sections)
    }

    static func checkComparison() {
        let base = baseline("Golden", at: 1_000, [
            BaselineSection(section: .startup, items: [
                BaselineItem(key: "agent/com.example.kept", value: "Enabled"),
                BaselineItem(key: "agent/com.example.removed", value: "Enabled"),
                BaselineItem(key: "agent/com.example.toggled", value: "Enabled"),
                BaselineItem(key: "agent/com.example.kept", value: "Duplicate ignored")
            ]),
            BaselineSection(section: .security, items: [BaselineItem(key: "fileVault", value: "Passed")]),
            BaselineSection(section: .homebrew, items: [], error: "Homebrew could not be listed.")
        ])
        let current = baseline("This Mac, now", at: 2_000, [
            BaselineSection(section: .startup, items: [
                BaselineItem(key: "agent/com.example.kept", value: "Enabled"),
                BaselineItem(key: "agent/com.example.toggled", value: "Disabled"),
                BaselineItem(key: "agent/com.example.added", value: "Enabled")
            ]),
            BaselineSection(section: .security, items: [BaselineItem(key: "fileVault", value: "Passed")]),
            BaselineSection(section: .homebrew, items: [BaselineItem(key: "formula/synthetic", value: "1.0")]),
            BaselineSection(section: .applications, items: [BaselineItem(key: "com.example.app", value: "1.0")])
        ])
        check(base.section(.startup)?.items.count == 3 && base.section(.startup)?.items.first?.value == "Enabled",
              "duplicate keys keep their first value")
        let report = BaselineComparator.compare(base, against: current, date: Date(timeIntervalSince1970: 3_000))
        let startup = report.sections.first { $0.section == .startup }
        check(startup?.count(.added) == 1 && startup?.count(.removed) == 1 && startup?.count(.changed) == 1 && startup?.unchanged == 1,
              "reports added, removed, changed, and unchanged items")
        let toggled = startup?.drift.first { $0.kind == .changed }
        check(toggled?.key == "agent/com.example.toggled" && toggled?.baselineValue == "Enabled" && toggled?.currentValue == "Disabled",
              "changed items keep both values")
        check(report.sections.first { $0.section == .security }?.drift.isEmpty == true, "identical sections have no drift")
        let homebrew = report.sections.first { $0.section == .homebrew }
        check(homebrew?.compared == false && homebrew?.reason == "Homebrew could not be listed.",
              "an incomplete capture is not compared rather than reported as drift")
        let applications = report.sections.first { $0.section == .applications }
        check(applications?.compared == false && applications?.reason?.contains("Golden") == true,
              "a section missing from either side is not compared")
        check(report.sections.count == BaselineSectionID.allCases.count && report.notCompared == BaselineSectionID.allCases.count - 2,
              "every section appears in the report")
        check(report.count(.added) == 1 && report.hasDrift && report.base.name == "Golden" && report.against.name == "This Mac, now",
              "totals drift and identifies both sides")
    }

    static func checkCodecAndMarkdown() {
        let original = baseline("Imported | <Mac>", at: 1_700_000_000, [
            BaselineSection(section: .system, items: [BaselineItem(key: "macOS", value: "99.0 (99A001)")], note: "Synthetic note")
        ])
        do {
            let data = try BaselineCodec.encode(original)
            let decoded = try BaselineCodec.decode(data)
            check(decoded == original, "baselines round-trip through JSON for import on another Mac")
            check(String(decoding: data, as: UTF8.self).contains("\"createdAt\" : \"2023-11-14T22:13:20Z\""),
                  "exports dates as ISO 8601")
        } catch {
            check(false, "baseline JSON round trip: \(error.localizedDescription)")
        }
        func rejects(_ text: String, _ message: String) {
            do {
                _ = try BaselineCodec.decode(Data(text.utf8))
                check(false, message)
            } catch { check(error is BaselineFormatError, message) }
        }
        rejects("{}", "rejects files that are not baselines")
        rejects(#"{"format":2,"id":"00000000-0000-0000-0000-000000000001","name":"x","createdAt":"2023-11-14T22:13:20Z","machine":{},"sections":[]}"#,
                "rejects unsupported baseline formats")
        rejects(#"{"format":1,"id":"00000000-0000-0000-0000-000000000001","name":"  ","createdAt":"2023-11-14T22:13:20Z","machine":{},"sections":[]}"#,
                "rejects unnamed baselines")
        do {
            let unsorted = #"{"format":1,"id":"00000000-0000-0000-0000-000000000001","name":"x","createdAt":"2023-11-14T22:13:20Z","machine":{},"sections":[{"section":"startup","items":[{"key":"b","value":"1"},{"key":"a","value":"2"},{"key":"b","value":"3"}]}]}"#
            let imported = try BaselineCodec.decode(Data(unsorted.utf8))
            check(imported.section(.startup)?.items.map(\.key) == ["a", "b"] && imported.section(.startup)?.items.last?.value == "1",
                  "imported sections are normalized")
        } catch {
            check(false, "imports a minimal baseline: \(error.localizedDescription)")
        }

        let current = baseline("Now", at: 1_700_000_100, [
            BaselineSection(section: .system, items: [BaselineItem(key: "macOS", value: "99.1 | patched\nbuild")])
        ])
        let report = BaselineComparator.compare(original, against: current, date: Date(timeIntervalSince1970: 1_700_000_200))
        let markdown = BaselineCodec.markdown(report)
        check(markdown.hasPrefix("# Baseline drift report") && markdown.contains("| 0 | 0 | 1 | \(BaselineSectionID.allCases.count - 1) |"),
              "the Markdown report starts with totals")
        check(markdown.contains("| Changed | macOS | 99.0 (99A001) | 99.1 \\| patched build |"),
              "Markdown table cells escape pipes and newlines")
        check(markdown.contains("Imported \\| &lt;Mac&gt;") == false && markdown.contains("**Imported | &lt;Mac&gt;**"),
              "Markdown escapes HTML in names")
        check(markdown.contains("## Homebrew\n\nNot compared:"), "Markdown explains sections that were not compared")
        do {
            let json = try BaselineCodec.encode(report)
            check(try BaselineCodec.decodeReport(json) == report, "JSON drift reports round-trip")
        } catch {
            check(false, "JSON drift report: \(error.localizedDescription)")
        }
    }

    static func checkSchedule() {
        let now = Date(timeIntervalSince1970: 100_000)
        let golden = UUID()
        check(!BaselineSettings(goldenID: golden, dailyComparison: false).isDailyComparisonDue(now: now),
              "daily comparison is off by default")
        check(!BaselineSettings(goldenID: nil, dailyComparison: true).isDailyComparisonDue(now: now),
              "daily comparison needs a golden baseline")
        check(BaselineSettings(goldenID: golden, dailyComparison: true).isDailyComparisonDue(now: now),
              "the first daily comparison runs immediately")
        check(!BaselineSettings(goldenID: golden, dailyComparison: true, lastDailyRun: now.addingTimeInterval(-3_600))
            .isDailyComparisonDue(now: now), "daily comparison waits a day")
        check(BaselineSettings(goldenID: golden, dailyComparison: true, lastDailyRun: now.addingTimeInterval(-86_400))
            .isDailyComparisonDue(now: now)
              && BaselineSettings(goldenID: golden, dailyComparison: true, lastDailyRun: now.addingTimeInterval(3_600))
            .isDailyComparisonDue(now: now),
              "daily comparison runs after a day or when the clock moved backwards")
    }

    static func checkLibrary(root: URL) throws {
        let library = BaselineLibrary(directory: root.appendingPathComponent("Library", isDirectory: true))
        check(try library.list().baselines.isEmpty, "an empty library lists nothing")
        let older = baseline("Older", at: 1_000, [BaselineSection(section: .system, items: [BaselineItem(key: "k", value: "v")])])
        let newer = baseline("Newer", at: 2_000, [])
        try library.save(older)
        try library.save(newer)
        try Data("not json".utf8).write(to: root.appendingPathComponent("Library/Baselines/corrupt.json"))
        let listed = try library.list()
        check(listed.baselines.map(\.name) == ["Newer", "Older"] && listed.failures.count == 1,
              "lists baselines newest first and reports unreadable files")
        let file = root.appendingPathComponent("Library/Baselines/\(older.id.uuidString).json").path
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "baselines are stored privately")
        try library.delete(older.id)
        check(try library.list().baselines.map(\.name) == ["Newer"], "deletes a baseline by ID")
        var settings = try library.loadSettings()
        check(settings == BaselineSettings(), "settings default to no golden baseline and no daily comparison")
        settings.goldenID = newer.id
        settings.dailyComparison = true
        settings.lastDailyRun = Date(timeIntervalSince1970: 5_000)
        try library.save(settings)
        check(try library.loadSettings() == settings, "saves golden baseline settings")
        let report = BaselineComparator.compare(older, against: newer, date: Date(timeIntervalSince1970: 6_000))
        try library.saveDailyReport(report)
        check(try library.loadDailyReport() == report, "keeps the latest daily report")
        check(older.renamed("Copy").name == "Copy" && older.renamed("Copy").id != older.id, "imported copies get a new identity")
    }

    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        count += 1
        do {
            if try !condition() { failures.append(message) }
        } catch { failures.append("\(message): \(error.localizedDescription)") }
    }
}
