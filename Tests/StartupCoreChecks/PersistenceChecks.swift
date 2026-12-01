import Foundation
import StartupCore

private struct SyntheticInspector: CodeSignatureInspecting {
    func inspect(_ path: String) -> CodeSignatureSummary {
        CodeSignatureSummary(
            status: path.hasSuffix("unsigned-tool") ? .unsigned : .valid, identifier: "com.example.synthetic",
            teamID: path.hasSuffix("unsigned-tool") ? nil : "SYNTH12345", authority: nil, isApple: false,
            notarization: path.hasSuffix("unsigned-tool") ? .notNotarized : .notarized, message: nil
        )
    }
}

extension StartupCoreChecks {
    static func checkPersistenceWatch() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PersistenceChecks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try runPersistenceChecks(root: root)
        } catch {
            check(false, "persistence fixture: \(error.localizedDescription)")
        }
    }

    private static func runPersistenceChecks(root: URL) throws {
        let manager = FileManager.default
        let agents = root.appendingPathComponent("LaunchAgents", isDirectory: true)
        let helpers = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
        let tools = root.appendingPathComponent("tools", isDirectory: true)
        for directory in [agents, helpers, tools] { try manager.createDirectory(at: directory, withIntermediateDirectories: true) }
        let tool = tools.appendingPathComponent("unsigned-tool")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        func writeAgent(_ name: String, program: String, arguments: [String]? = nil) throws {
            var plist: [String: Any] = ["Label": name, "Program": program]
            if let arguments { plist["ProgramArguments"] = arguments }
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: agents.appendingPathComponent("\(name).plist"))
        }
        try writeAgent("com.example.stable", program: tool.path)
        try writeAgent("com.example.edited", program: tool.path)
        try writeAgent("com.example.removed", program: tool.path)
        try Data("helper".utf8).write(to: helpers.appendingPathComponent("com.example.helper"))

        let scanner = PersistenceScanner(locations: [
            PersistenceLocation(path: agents.path, kind: .launchAgent, isUserScope: true),
            PersistenceLocation(path: helpers.path, kind: .privilegedHelper, isUserScope: false),
            PersistenceLocation(path: root.appendingPathComponent("missing").path, kind: .startupItem, isUserScope: false)
        ])
        let first = scanner.scan(date: Date(timeIntervalSince1970: 1_000))
        check(first.records.count == 4 && first.unreadable.isEmpty, "inventories every persistence file and skips missing folders")
        let stable = first.records[agents.appendingPathComponent("com.example.stable.plist").path]
        check(stable?.label == "com.example.stable" && stable?.program == tool.path && stable?.fingerprint?.count == 64,
              "records the launch label, program, and SHA-256 fingerprint")

        // Touching a file without changing content is not a modification.
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 5_000)],
                                  ofItemAtPath: agents.appendingPathComponent("com.example.stable.plist").path)
        try writeAgent("com.example.edited", program: "/bin/sh", arguments: ["/bin/sh", tool.path])
        try manager.removeItem(at: agents.appendingPathComponent("com.example.removed.plist"))
        try writeAgent("com.example.added", program: tool.path)
        let second = scanner.scan(date: Date(timeIntervalSince1970: 2_000))
        let changes = PersistenceDiff.changes(from: first, to: second)
        let byName = Dictionary(uniqueKeysWithValues: changes.map { (URL(fileURLWithPath: $0.path).lastPathComponent, $0.kind) })
        check(byName == ["com.example.added.plist": .added, "com.example.edited.plist": .modified, "com.example.removed.plist": .removed],
              "detects additions, removals, and content changes but ignores touched timestamps")
        let unreadable = PersistenceInventory(date: Date(), records: [:], unreadable: [agents.path: "synthetic denial"])
        check(PersistenceDiff.changes(from: first, to: unreadable).allSatisfy { !$0.path.hasPrefix(agents.path) },
              "items in a folder that became unreadable are not reported as removed")

        let edited = second.records[agents.appendingPathComponent("com.example.edited.plist").path]
        check(edited?.assessedPath == tool.path, "a script run through an interpreter is assessed instead of the interpreter")
        let event = PersistenceEvent(date: Date(), change: .modified, path: edited?.path ?? "", kind: .launchAgent,
                                     previous: first.records[edited?.path ?? ""], current: edited, enrichment: nil)
        check(event.differences.contains("content") && event.differences.contains("launched program"),
              "describes what changed in a modified item")

        let enricher = PersistenceEnricher(inspector: SyntheticInspector(), home: "/Users/synthetic",
                                           quarantine: { $0.hasSuffix("unsigned-tool") ? "0083;65a1b2c3;Synthetic Browser;ABC" : nil })
        if let edited {
            let enrichment = enricher.enrich(edited)
            check(enrichment.exists && enrichment.signature?.status == .unsigned && enrichment.interpreter == "sh"
                  && enrichment.quarantine?.agent == "Synthetic Browser",
                  "enriches with signing, quarantine, and interpreter details")
            check(enrichment.concerns.contains("The program is not code signed.")
                  && enrichment.concerns.contains { $0.contains("quarantined") },
                  "summarizes concerns for review")
        } else {
            check(false, "the edited agent is inventoried")
        }
        let missingProgram = PersistenceFileRecord(
            path: "/synthetic/agent.plist", kind: .launchAgent, isDirectory: false, isSymbolicLink: false, size: 1, modified: nil,
            owner: nil, permissions: nil, fingerprint: nil, program: "/synthetic/missing-program", arguments: [], label: nil
        )
        let missing = enricher.enrich(missingProgram)
        check(!missing.exists && missing.signature == nil && missing.concerns.first == "The program it starts does not exist.",
              "a missing program is flagged without inventing a signature")

        check(LocationAssessment.assess("/Users/synthetic/.cache/agent", home: "/Users/synthetic").isUnusual
              && LocationAssessment.assess("/private/tmp/agent", home: "/Users/synthetic").category == "Temporary folder"
              && LocationAssessment.assess("/Users/synthetic/Downloads/agent", home: "/Users/synthetic").isUnusual
              && !LocationAssessment.assess("/Applications/Example.app/Contents/MacOS/Example", home: "/Users/synthetic").isUnusual
              && LocationAssessment.assess("/opt/homebrew/bin/tool", home: "/Users/synthetic").category == "Homebrew or local tools",
              "classifies program locations and flags unusual ones")
        let quarantine = QuarantineInfo.parse("0083;65a1b2c3;Synthetic Browser;UUID")
        check(quarantine.agent == "Synthetic Browser" && quarantine.date == Date(timeIntervalSince1970: 0x65a1b2c3),
              "parses the quarantine agent and date")
        check(PersistenceEnricher.scriptArgument(program: "/usr/bin/python3", arguments: ["/usr/bin/python3", "-u", "/opt/x.py"]) == "/opt/x.py"
              && PersistenceEnricher.scriptArgument(program: "/Applications/X.app/Contents/MacOS/X", arguments: []) == nil,
              "finds scripts passed to interpreters only")

        let store = PersistenceStore(directory: root.appendingPathComponent("Store", isDirectory: true))
        try store.save(inventory: second)
        let old = PersistenceEvent(date: Date(timeIntervalSince1970: 0), change: .added, path: "/old", kind: .launchAgent,
                                   previous: nil, current: nil, enrichment: nil)
        try store.save(events: [event, old], now: Date())
        check(try store.loadInventory() == second, "saves and reloads the inventory")
        check(try store.loadEvents().map(\.path) == [event.path], "drops events older than the retention window")
        let attributes = try manager.attributesOfItem(atPath: root.appendingPathComponent("Store/inventory.json").path)
        check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "stores the inventory privately")
        let many = (0..<600).map { index in
            PersistenceEvent(date: Date().addingTimeInterval(Double(-index)), change: .added, path: "/\(index)", kind: .launchAgent,
                             previous: nil, current: nil, enrichment: nil)
        }
        check(PersistenceStore.trimmed(many, now: Date()).count == PersistenceStore.maximumEvents
              && PersistenceStore.trimmed(many, now: Date()).first?.path == "/0",
              "keeps only the newest events")
    }
}
