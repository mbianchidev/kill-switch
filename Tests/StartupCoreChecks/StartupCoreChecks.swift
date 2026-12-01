import Darwin
import Foundation
import InstallCore
import StartupCore
import TableQueryCore

@main
struct StartupCoreChecks {
    private static var failures: [String] = []
    private static var count = 0

    static func main() {
        checkCronDocuments()
        checkLaunchServiceSafety()
        checkBackgroundItems()
        checkLaunchServiceInventory()
        checkDuplicateLaunchServices()
        checkServiceOperations()
        checkCronAndLoginOperations()
        checkPersistenceWatch()
        if failures.isEmpty {
            print("StartupCoreChecks: \(count) checks passed")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            fputs("StartupCoreChecks: \(failures.count) of \(count) checks failed\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func checkCronDocuments() {
        let text = """
        # Example only
        SHELL=/bin/sh
        PATH = /usr/bin:/bin

        */5 * * * * /usr/bin/printf '%s\\n' 'example job'
        @reboot /usr/bin/true
        """
        let document = CronDocument(text: text)
        check(document.jobs.count == 2, "cron ignores comments, environment, and blank lines")
        check(document.jobs.first?.schedule == "*/5 * * * *", "cron keeps the complete schedule")
        check(document.jobs.last?.schedule == "@reboot", "cron supports macro schedules")
        do {
            guard let job = document.jobs.first else { check(false, "cron job exists"); return }
            let disabled = try document.setting(job: job, enabled: false)
            check(disabled.contains("# KillSwitch disabled: */5"), "cron disabling comments only the selected job")
            check(disabled.contains("PATH = /usr/bin:/bin"), "cron disabling preserves environment exactly")
            check(!disabled.hasSuffix("\n"), "cron edits preserve the original trailing newline")
            let disabledDocument = CronDocument(text: disabled)
            check(disabledDocument.jobs.first?.enabled == false, "disabled cron jobs remain visible")
            let restored = try disabledDocument.setting(job: disabledDocument.jobs[0], enabled: true)
            check(restored == text, "enabling a cron job restores the exact original document")
            do {
                _ = try CronDocument(text: text + "\n@hourly /usr/bin/true").setting(job: job, enabled: false)
                check(false, "stale cron documents are refused")
            } catch { check(true, "stale cron documents are refused") }
        } catch { check(false, "cron edit: \(error.localizedDescription)") }
        check(CronDocument(text: "@unknown /usr/bin/true\nnot a cron entry").jobs.isEmpty, "malformed cron rows are not editable")
        let duplicate = CronDocument(text: "@reboot /usr/bin/true\n@reboot /usr/bin/true\n")
        check(Set(duplicate.jobs.map(\.id)).count == 2, "duplicate cron commands keep distinct identities")
        check(NativeStartupCommandRunner.administratorOutput("line\n\n\n") == "line\n\n", "administrator transport removes exactly the osascript result terminator")
        check(NativeStartupCommandRunner.administratorOutput("line\r\n\n") == "line\r\n", "administrator transport preserves the command's original line endings")
        check(NativeStartupCommandRunner.administratorOutput("") == "", "empty administrator output remains empty")
    }

    private static func checkLaunchServiceSafety() {
        let user = LaunchService(
            label: "org.example.worker", url: URL(fileURLWithPath: "/tmp/example.plist"),
            domain: .gui(501), program: "/Applications/Example.app/Contents/MacOS/worker"
        )
        do {
            let disable = try StartupCommandPlanner.launchService(user, enabled: false, currentUID: 501)
            check(disable.executable == "/bin/launchctl", "launch services use launchctl")
            check(disable.arguments == ["disable", "gui/501/org.example.worker"], "user service targets the current GUI domain")
            check(!disable.administrator, "user service does not request administrator privileges")
            var daemon = user
            daemon.domain = .system
            let root = try StartupCommandPlanner.launchService(daemon, enabled: false, currentUID: 501)
            check(root.arguments == ["disable", "system/org.example.worker"] && root.administrator, "system services require authorization")
            let enable = try StartupCommandPlanner.launchService(user, enabled: true, currentUID: 501)
            check(enable.arguments.first == "enable", "service disabling is reversible")
            check(!disable.arguments.contains("bootout"), "disabling startup never terminates a running service")
            check(!StartupCommandPlanner.serviceOverrides(.system).administrator, "system override verification never requests another authorization")
        } catch { check(false, "launchctl planning: \(error.localizedDescription)") }

        for label in ["com.apple.example", "../other", "example/other", "-option", "example\ninjection"] {
            var item = user
            item.label = label
            do {
                _ = try StartupCommandPlanner.launchService(item, enabled: false, currentUID: 501)
                check(false, "protected or malformed label refused: \(label.debugDescription)")
            } catch { check(true, "protected or malformed label refused") }
        }
        var foreign = user
        foreign.domain = .gui(502)
        do {
            _ = try StartupCommandPlanner.launchService(foreign, enabled: false, currentUID: 501)
            check(false, "other accounts' GUI domains are refused")
        } catch { check(true, "other accounts' GUI domains are refused") }
        let apple = LaunchService(
            label: user.label, url: URL(fileURLWithPath: "/System/Library/LaunchAgents/org.example.worker.plist"),
            domain: user.domain, program: user.program
        )
        do {
            _ = try StartupCommandPlanner.launchService(apple, enabled: false, currentUID: 501)
            check(false, "system-protected plists are refused regardless of label")
        } catch { check(true, "system-protected plists are refused regardless of label") }

        do {
            let parsed = try StartupParsers.disabledServices("""
            disabled services = {
                "org.example.enabled" => false
                "org.example.disabled" => true
            }
            """)
            check(parsed["org.example.disabled"] == true, "launchctl disabled overrides are parsed")
            check(parsed["org.example.enabled"] == false, "explicit enabled overrides are parsed")
            let ventura = try StartupParsers.disabledServices("""
            system = {
                services = {
                    "ignored" => malformed
                }
                disabled services = {
                    "org.example.enabled" => enabled
                    "org.example.disabled" => disabled
                }
                unrelated section = {
                    "ignored" => malformed
                }
            }
            """)
            check(ventura["org.example.disabled"] == true, "Ventura disabled values are parsed")
            check(ventura["org.example.enabled"] == false && ventura.count == 2, "Ventura parser reads only the disabled-services block")
        } catch { check(false, "disabled services parser: \(error.localizedDescription)") }
        do {
            _ = try StartupParsers.disabledServices("authorization denied")
            check(false, "unreadable launchctl state does not become an enabled default")
        } catch { check(true, "unreadable launchctl state does not become an enabled default") }
    }

    private static func checkBackgroundItems() {
        let text = """
        Records for UID 501:
        UUID: sample-one
        Name: Example helper
        Type: login item (0x4)
        Disposition: [enabled, allowed, visible] (0x7)
        Identifier: org.example.helper
        URL: file:///Applications/Example.app
        UUID: sample-two
        Name: Disabled helper
        Type: app (0x2)
        Disposition: [allowed, visible] (0x6)
        Identifier: org.example.disabled
        URL: file:///Applications/Disabled.app
        Records for UID 502:
        UUID: foreign-item
        Name: Other account item
        Type: login item
        Disposition: [enabled, allowed]
        """
        let items = StartupParsers.backgroundItems(text, currentUID: 501)
        check(items.count == 2, "background items do not mix other user accounts")
        check(items.first?.state == .enabled, "enabled background item disposition is explicit")
        check(items.last?.state == .disabled, "disabled background item disposition is explicit")
        check(items.allSatisfy { $0.restriction != nil }, "modern background items stay managed by macOS settings")
        let foreignInventory = StartupParsers.backgroundInventory("""
        Records for UID 502:
        UUID: other-user
        Name: Example helper
        """, currentUID: 501)
        check(foreignInventory.recognized && foreignInventory.items.isEmpty, "a valid inventory can contain no entries in the selected scope")
        check(StartupParsers.backgroundInventory("Records for UID 501:\n", currentUID: 501).recognized, "a recognized empty section is a valid inventory")
        check(!StartupParsers.backgroundInventory("unrecognized output", currentUID: 501).recognized, "unreadable inventory output is distinct from an empty result")
        let saved = LegacyLoginItem(name: "Example", path: "/Applications/Example.app", hidden: true)
        let unknown = StartupParsers.loginItems(saved: [saved], live: nil, currentUID: 501)
        check(unknown.first?.state == .unknown && unknown.first?.restriction != nil, "saved login metadata is not proof of a disabled registration")
        let disabled = StartupParsers.loginItems(saved: [saved], live: [], currentUID: 501)
        check(disabled.first?.state == .disabled && disabled.first?.restriction == nil, "a live inventory confirms a saved login registration is absent")
        let changed = LegacyLoginItem(name: saved.name, path: saved.path, hidden: false)
        let enabled = StartupParsers.loginItems(saved: [saved, changed], live: [changed], currentUID: 501)
        check(enabled.count == 1 && enabled[0].state == .enabled, "login inventory deduplicates backups by registration identity")
        check(enabled.first?.source == .loginItem(changed), "live login metadata supersedes old hidden-state backups")
    }

    private static func checkLaunchServiceInventory() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("killswitch-startup-inventory-\(UUID().uuidString)", isDirectory: true)
        do {
            let home = directory.appendingPathComponent("home")
            let agents = home.appendingPathComponent("Library/LaunchAgents")
            try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            defer {
                do { try FileManager.default.removeItem(at: directory) }
                catch { check(false, "remove temporary startup inventory: \(error.localizedDescription)") }
            }
            let fixtures: [(String, [String: Any])] = [
                ("empty-placeholder", [:]),
                ("disabled-placeholder", ["Disabled": true]),
                ("memory-properties", ["Version": 1, "MemoryLimits": ["Example": 32]]),
                ("missing-label", ["ProgramArguments": ["/usr/bin/true"]]),
                ("missing-program-label", ["Program": "/usr/bin/true"]),
                ("missing-bundle-label", ["BundleProgram": "Contents/MacOS/Example"]),
                ("missing-mach-label", ["MachServices": ["org.example.worker": true]]),
                ("missing-socket-label", ["Sockets": ["Example": ["SockServiceName": "1234"]]]),
                ("missing-event-label", ["LaunchEvents": ["org.example.event": [:]]]),
                ("invalid-label", ["Label": 42, "Program": "/usr/bin/true"]),
                ("blank-label", ["Label": " \n", "Program": "/usr/bin/true"])
            ]
            for (name, plist) in fixtures {
                try writePlist(plist, to: agents.appendingPathComponent("\(name).plist"))
            }
            try Data("not a property list".utf8).write(to: agents.appendingPathComponent("malformed.plist"))
            let service = StartupService(
                home: home, currentUID: getuid(), stateDirectory: directory.appendingPathComponent("state"),
                runner: MockStartupRunner(), launchServiceDirectories: [(agents, .gui(getuid()))]
            )
            let snapshot = service.scan()
            let invalid = [
                "missing-label", "missing-program-label", "missing-bundle-label", "missing-mach-label",
                "missing-socket-label", "missing-event-label", "invalid-label", "blank-label", "malformed"
            ]
            check(
                snapshot.items.isEmpty && snapshot.warnings.count == invalid.count
                    && invalid.allSatisfy { name in snapshot.warnings.contains { $0.hasPrefix("\(name).plist:") } },
                "non-service plists are skipped while malformed launch definitions remain scan warnings"
            )
        } catch { check(false, "startup inventory: \(error.localizedDescription)") }
    }

    private static func writePlist(_ plist: [String: Any], to url: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
    }

    private static func checkDuplicateLaunchServices() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("killswitch-startup-duplicates-\(UUID().uuidString)", isDirectory: true)
        do {
            let home = directory.appendingPathComponent("home")
            let agents = home.appendingPathComponent("Library/LaunchAgents")
            let sharedAgents = directory.appendingPathComponent("LaunchAgents")
            let daemons = directory.appendingPathComponent("LaunchDaemons")
            for root in [agents, sharedAgents, daemons] {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            }
            defer {
                do { try FileManager.default.removeItem(at: directory) }
                catch { check(false, "remove duplicate service fixtures: \(error.localizedDescription)") }
            }
            let fixtures: [(URL, String)] = [
                (agents.appendingPathComponent("first.plist"), "org.example.worker"),
                (agents.appendingPathComponent("second.plist"), "org.example.worker"),
                (sharedAgents.appendingPathComponent("third.plist"), "org.example.worker"),
                (daemons.appendingPathComponent("system.plist"), "org.example.worker"),
                (agents.appendingPathComponent("protected-first.plist"), "com.apple.example.shared"),
                (agents.appendingPathComponent("protected-second.plist"), "com.apple.example.shared"),
                (agents.appendingPathComponent("unique.plist"), "org.example.unique")
            ]
            for (url, label) in fixtures {
                try writePlist(["Label": label, "Program": "/usr/bin/true"], to: url)
            }
            let runner = MockStartupRunner()
            let service = StartupService(
                home: home, currentUID: getuid(), stateDirectory: directory.appendingPathComponent("state"),
                runner: runner,
                launchServiceDirectories: [(agents, .gui(getuid())), (sharedAgents, .gui(getuid())), (daemons, .system)]
            )
            let snapshot = service.scan()
            check(snapshot.warnings.isEmpty, "duplicate service definitions are not failed reads: \(snapshot.warnings)")
            check(snapshot.items.count == fixtures.count, "every duplicate service source remains visible")
            check(Set(snapshot.items.map(\.id)).count == fixtures.count, "duplicate service sources have distinct row identities")
            let duplicate = snapshot.items.filter { $0.name == "org.example.worker" && $0.domain == .gui(getuid()) }
            check(
                duplicate.count == 3 && duplicate.allSatisfy { $0.restriction?.contains("Multiple startup files") == true },
                "all files sharing a label in one domain are read-only, including three or more definitions"
            )
            for item in duplicate {
                let calls = runner.commands.count
                do {
                    try service.setEnabled(false, item: item)
                    check(false, "ambiguous service sources cannot change startup")
                } catch { check(runner.commands.count == calls, "ambiguous service sources are refused before executing commands") }
            }
            check(
                snapshot.items.filter { $0.name == "com.apple.example.shared" }.count == 2,
                "protected macOS definitions sharing a label remain separate read-only entries"
            )
            check(
                snapshot.items.first { $0.domain == .system }?.restriction?.contains("Multiple startup files") != true,
                "the same label in different launchd domains is not a duplicate"
            )
            check(snapshot.items.first { $0.name == "org.example.unique" }?.restriction == nil, "unrelated user services remain editable")
            check(
                TableQuery(search: "readOnly = no", fields: StartupTableFields.all).filter(snapshot.items).count == 1,
                "startup read-only filters reflect duplicate and protected-service restrictions"
            )
        } catch { check(false, "duplicate launch service inventory: \(error.localizedDescription)") }
    }

    private static func checkServiceOperations() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("killswitch-startup-check-\(UUID().uuidString)", isDirectory: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { check(false, "remove temporary startup files: \(error.localizedDescription)") }
        }
        do {
            let home = directory.appendingPathComponent("home")
            let agents = home.appendingPathComponent("Library/LaunchAgents")
            try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            let url = agents.appendingPathComponent("org.example.worker.plist")
            let plist: [String: Any] = [
                "Label": "org.example.worker", "ProgramArguments": ["/usr/bin/true"],
                "RunAtLoad": true
            ]
            try writePlist(plist, to: url)
            let runner = MockStartupRunner()
            let service = StartupService(
                home: home, currentUID: getuid(), stateDirectory: directory.appendingPathComponent("state"),
                runner: runner, launchServiceDirectories: [(agents, .gui(getuid()))]
            )
            let snapshot = service.scan()
            check(snapshot.items.count == 1 && snapshot.warnings.isEmpty, "synthetic launch-directory scans stay isolated and readable")
            let item = try service.readLaunchService(at: url, domain: .gui(getuid()), overrides: [:])
            check(item.state == .enabled, "user launch agents are discoverable from synthetic plists")
            let query = TableQuery(search: "state = Enabled type = \"Launch agents\"", fields: StartupTableFields.all)
            check(query.error == nil && query.filter([item]).count == 1, "startup search accepts predefined state and type values")
            check(
                TableQuery(search: "Enabled", fields: StartupTableFields.all).filter([item]).isEmpty,
                "free text searches startup identifiers rather than every row's enabled-state label"
            )
            let unknown = try service.readLaunchService(at: url, domain: .gui(getuid()), overrides: nil)
            check(unknown.state == .unknown && unknown.restriction != nil, "unverified startup state remains unknown and read-only")
            check(
                TableQuery(search: "enabled != no", fields: StartupTableFields.all).filter([unknown]).isEmpty,
                "unknown startup state is not invented as an enabled boolean filter value"
            )
            let unknownCalls = runner.commands.count
            do {
                try service.setEnabled(false, item: unknown)
                check(false, "unknown startup state cannot be changed")
            } catch { check(runner.commands.count == unknownCalls, "unknown startup state is refused before executing commands") }
            try service.setEnabled(false, item: item)
            check(runner.commands.contains {
                $0.arguments == ["disable", "gui/\(getuid())/org.example.worker"]
            }, "service operation executes the exact validated target")
            let untouched = try Data(contentsOf: url)
            check(try PropertyListSerialization.propertyList(from: untouched, format: nil) as? NSDictionary == plist as NSDictionary, "service operation never rewrites launch plists")

            var changed = plist
            changed["Label"] = "org.example.replaced"
            try writePlist(changed, to: url)
            let calls = runner.commands.count
            do {
                try service.setEnabled(false, item: item)
                check(false, "changed launch service is refused")
            } catch { check(runner.commands.count == calls, "changed launch service is refused before executing commands") }

            let linkedTarget = directory.appendingPathComponent("linked-service-target.plist")
            try writePlist(["Label": "org.example.linked", "Program": "/usr/bin/true"], to: linkedTarget)
            let link = agents.appendingPathComponent("linked.plist")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linkedTarget)
            let linkedItem = try service.readLaunchService(at: link, domain: .gui(getuid()), overrides: [:])
            check(
                linkedItem.restriction == "Linked startup entries are read-only." && linkedItem.origin == link.path,
                "linked launch plists retain their source and explicit read-only restriction"
            )
            for enabled in [false, true] {
                let calls = runner.commands.count
                do {
                    try service.setEnabled(enabled, item: linkedItem)
                    check(false, "linked launch plists cannot change startup")
                } catch { check(runner.commands.count == calls, "linked launch plists are refused before executing commands") }
            }
            let linkedSnapshot = service.scan()
            check(linkedSnapshot.warnings.isEmpty, "readable linked launch plists are not scan failures: \(linkedSnapshot.warnings)")
            check(
                linkedSnapshot.items.contains {
                    URL(fileURLWithPath: $0.origin).standardizedFileURL == link.standardizedFileURL && $0.restriction != nil
                },
                "readable linked launch plists remain visible and read-only in the inventory"
            )
            let directoryLink = agents.appendingPathComponent("directory.plist")
            try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
            do {
                _ = try service.readLaunchService(at: directoryLink, domain: .gui(getuid()), overrides: [:])
                check(false, "links to non-file startup entries are refused")
            } catch { check(true, "links to non-file startup entries are refused") }
            check(service.scan().warnings.contains { $0.hasPrefix("directory.plist:") }, "non-file link targets remain scan warnings")
            try FileManager.default.removeItem(at: directoryLink)
            let danglingLink = agents.appendingPathComponent("missing.plist")
            try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: directory.appendingPathComponent("absent.plist"))
            check(service.scan().warnings.contains { $0.hasPrefix("missing.plist:") }, "broken startup links remain scan warnings")
            try FileManager.default.removeItem(at: danglingLink)
            do {
                _ = try service.readLaunchService(at: linkedTarget, domain: .gui(getuid()), overrides: [:])
                check(false, "direct reads outside supported startup directories are refused")
            } catch { check(true, "direct reads outside supported startup directories are refused") }

            runner.fail = true
            let current = try service.readLaunchService(at: url, domain: .gui(getuid()), overrides: [:])
            do {
                try service.setEnabled(false, item: current)
                check(false, "launchctl failure must propagate")
            } catch { check(error.localizedDescription.contains("synthetic failure"), "launchctl failure is actionable") }
            runner.fail = false
            try Data(contentsOf: url).write(to: linkedTarget)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: linkedTarget)
            let replaced = try service.readLaunchService(at: url, domain: .gui(getuid()), overrides: [:])
            check(replaced.source == current.source && replaced.restriction != nil, "identical plist contents do not make a replacement symlink editable")
            let linkedCalls = runner.commands.count
            do {
                try service.setEnabled(false, item: current)
                check(false, "a startup file replaced by a link after scanning is refused")
            } catch { check(runner.commands.count == linkedCalls, "source revalidation refuses a new symlink before executing commands") }
        } catch { check(false, "startup operations: \(error.localizedDescription)") }
    }

    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        count += 1
        do {
            if try !condition() { failures.append(message) }
        } catch { failures.append("\(message): \(error.localizedDescription)") }
    }

    private static func checkCronAndLoginOperations() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("killswitch-startup-mock-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                do { try FileManager.default.removeItem(at: directory) }
                catch { check(false, "remove startup mock state: \(error.localizedDescription)") }
            }
            let runner = MockStartupRunner()
            let service = StartupService(home: directory, currentUID: getuid(), stateDirectory: directory, runner: runner)
            let original = "# Synthetic fixture\nEXAMPLE_CRON_SECRET=synthetic-secret\n@reboot /usr/bin/printf '%s' 'example job'\n"
            let fakeState = directory.appendingPathComponent("fake-crontab.txt")
            try Data(original.utf8).write(to: fakeState)
            let fakeTool = directory.appendingPathComponent("fake-crontab")
            let privateCopies = directory.appendingPathComponent("authorized-copies", isDirectory: true)
            try FileManager.default.createDirectory(at: privateCopies, withIntermediateDirectories: true)
            let fakeScript = """
            #!/bin/sh
            set -eu
            if [ "$1" = "-u" ]; then shift 2; fi
            if [ "$1" = "-l" ]; then
                /bin/cat \(CommandRunner.shellQuote(fakeState.path))
            else
                /bin/cp "$1" \(CommandRunner.shellQuote(fakeState.path))
            fi
            """
            try Data(fakeScript.utf8).write(to: fakeTool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeTool.path)
            runner.fakeCronTool = fakeTool
            runner.fakeCronState = fakeState
            runner.fakeCronPrivateDirectory = privateCopies
            let document = CronDocument(text: original)
            guard let job = document.jobs.first else { check(false, "synthetic cron job exists"); return }
            let item = StartupItem(
                id: "synthetic-cron", name: job.schedule, kind: .cron, domain: .system,
                command: job.command, origin: "root crontab", state: .enabled, source: .cron(job, .system)
            )
            runner.cronText = original
            runner.installedCron = try document.setting(job: job, enabled: false)
            try service.setEnabled(false, item: item)
            let change = runner.commands.first { $0.executable == "/bin/sh" }
            check(change?.administrator == true, "root cron updates require administrator approval")
            check(change?.arguments[1].contains("/usr/bin/crontab -u root ") == true, "root cron updates target root explicitly")
            check(change?.arguments[1].contains("The crontab changed") == true, "cron installation rechecks concurrent changes")
            check(runner.commands.allSatisfy { !$0.arguments.joined().contains("synthetic-secret") && !$0.arguments.joined().contains(job.command) }, "no cron contents enter shell or osascript arguments")
            check(runner.stagedInputModes == [0o600], "cron staging input is private before the command runs")
            check(runner.stagedInputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "caller-owned cron staging input is cleaned up")
            check(try FileManager.default.contentsOfDirectory(at: privateCopies, includingPropertiesForKeys: nil).isEmpty, "authorized immutable staging copy is cleaned up")
            check(try String(contentsOf: fakeState, encoding: .utf8) == runner.installedCron, "the safe fake-crontab harness installs the expected replacement")
            let backup = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("cron-system-") }
            check(try backup.map { try String(contentsOf: $0, encoding: .utf8) } == original, "cron updates preserve a complete backup")
            if let backup {
                let attributes = try FileManager.default.attributesOfItem(atPath: backup.path)
                check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "cron backups are private")
            }
            let count = runner.commands.filter { $0.executable == "/bin/sh" }.count
            do {
                try service.setEnabled(false, item: item)
                check(false, "stale cron operations must fail")
            } catch {
                check(runner.commands.filter { $0.executable == "/bin/sh" }.count == count, "stale cron entries do not execute an update")
            }
            let installedText = try String(contentsOf: fakeState, encoding: .utf8)
            let installedJob = CronDocument(text: installedText).jobs[0]
            let enableCron = StartupItem(
                id: "synthetic-cron-enable", name: installedJob.schedule, kind: .cron, domain: .system,
                command: installedJob.command, origin: "root crontab", state: .disabled, source: .cron(installedJob, .system)
            )
            runner.tamperCronInput = true
            do {
                try service.setEnabled(true, item: enableCron)
                check(false, "changed private cron staging input must be rejected")
            } catch {
                check(error.localizedDescription.contains("staging input changed"), "changed cron staging is reported before installation")
            }
            check(try String(contentsOf: fakeState, encoding: .utf8) == installedText, "a changed staging file never overwrites the current crontab")
            check(runner.stagedInputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "failed cron staging input is cleaned up")
            check(try FileManager.default.contentsOfDirectory(at: privateCopies, includingPropertiesForKeys: nil).isEmpty, "failed authorized staging copy is cleaned up")
            runner.tamperCronInput = false
            try service.setEnabled(true, item: enableCron)
            check(try String(contentsOf: fakeState, encoding: .utf8) == original, "a second root cron edit immediately restores the exact original document")

            let login = LegacyLoginItem(name: "Example \"quoted\" app", path: "/Applications/Example's app.app", hidden: true)
            runner.loginItems = [login]
            runner.loginToRestore = login
            let loginItem = StartupItem(
                id: login.id, name: login.name, kind: .loginApp, domain: .gui(getuid()),
                command: login.path, origin: "Synthetic login item", state: .enabled, source: .loginItem(login)
            )
            try service.setEnabled(false, item: loginItem)
            check(runner.loginItems?.isEmpty == true, "login disabling removes only the selected legacy registration")
            let saved = try JSONDecoder().decode(
                [LegacyLoginItem].self, from: Data(contentsOf: directory.appendingPathComponent("disabled-login-apps.json"))
            )
            check(saved == [login], "login backups preserve path, name, and hidden state")
            let disabled = StartupItem(
                id: login.id, name: login.name, kind: .loginApp, domain: .gui(getuid()),
                command: login.path, origin: "Synthetic login item", state: .disabled, source: .loginItem(login)
            )
            try service.setEnabled(true, item: disabled)
            check(runner.loginItems == [login], "login app disabling is reversible")
            runner.failLoginDeletion = true
            do {
                try service.setEnabled(false, item: loginItem)
                check(false, "failed login deletion must report failure")
            } catch {
                check(runner.loginItems == [login], "failed login deletion does not change the live registration")
            }
            let failedBackup = try JSONDecoder().decode(
                [LegacyLoginItem].self, from: Data(contentsOf: directory.appendingPathComponent("disabled-login-apps.json"))
            )
            check(StartupParsers.loginItems(saved: failedBackup, live: nil, currentUID: getuid()).first?.state == .unknown, "failed deletion backups cannot be advertised as disabled")
            runner.failLoginDeletion = false
            let changed = LegacyLoginItem(name: login.name, path: login.path, hidden: false)
            runner.loginItems = [changed]
            runner.loginToRestore = changed
            let changedItem = StartupItem(
                id: changed.id, name: changed.name, kind: .loginApp, domain: .gui(getuid()),
                command: changed.path, origin: "Synthetic login item", state: .enabled, source: .loginItem(changed)
            )
            try service.setEnabled(false, item: changedItem)
            let replaced = try JSONDecoder().decode(
                [LegacyLoginItem].self, from: Data(contentsOf: directory.appendingPathComponent("disabled-login-apps.json"))
            )
            check(replaced == [changed], "re-registering an app replaces the old hidden-state backup instead of duplicating its ID")
            check(runner.commands.filter { $0.executable == "/usr/bin/osascript" }.allSatisfy { !$0.administrator }, "legacy login app changes never escalate privileges")
            runner.backgroundOutput = "Records for UID 0:\nUUID: synthetic-background\nName: Example helper\nDisposition: [enabled, allowed]\n"
            check(try service.readBackgroundItems().count == 1, "authorized background inventory is parsed")
            check(runner.commands.last?.executable == "/usr/bin/sfltool" && runner.commands.last?.administrator == true, "background inventory explicitly requires administrator authorization")
            let otherUID: UInt32 = getuid() == 501 ? 502 : 501
            runner.backgroundOutput = "Records for UID \(otherUID):\nUUID: other-user-only\nName: Example helper\n"
            check(try service.readBackgroundItems().isEmpty, "a valid no-scope background inventory clears results instead of failing")
        } catch { check(false, "mock cron/login operations: \(error.localizedDescription)") }
    }
}

private final class MockStartupRunner: StartupCommandRunning {
    var commands: [StartupCommand] = []
    var fail = false
    var cronText: String?
    var installedCron: String?
    var loginItems: [LegacyLoginItem]?
    var loginToRestore: LegacyLoginItem?
    var failLoginDeletion = false
    var backgroundOutput = ""
    var fakeCronTool: URL?
    var fakeCronState: URL?
    var fakeCronPrivateDirectory: URL?
    var stagedInputs: [URL] = []
    var stagedInputModes: [Int] = []
    var tamperCronInput = false

    func run(_ command: StartupCommand) throws -> StartupCommandResult {
        commands.append(command)
        if fail { return StartupCommandResult(status: 1, output: "", error: "synthetic failure") }
        if command.executable == "/usr/bin/sfltool" {
            return StartupCommandResult(status: 0, output: backgroundOutput, error: "")
        }
        if command.executable == "/usr/bin/crontab", let fakeCronState {
            let original = try String(contentsOf: fakeCronState, encoding: .utf8)
            let output = command.administrator
                ? NativeStartupCommandRunner.administratorOutput(original + "\n") : original
            return StartupCommandResult(status: 0, output: output, error: "")
        }
        if command.executable == "/usr/bin/crontab", let cronText {
            return StartupCommandResult(status: 0, output: cronText, error: "")
        }
        if command.executable == "/bin/sh" {
            if let fakeCronTool, let fakeCronPrivateDirectory {
                let input = URL(fileURLWithPath: command.arguments[3])
                stagedInputs.append(input)
                let attributes = try FileManager.default.attributesOfItem(atPath: input.path)
                stagedInputModes.append((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0)
                if tamperCronInput {
                    try Data("synthetic changed staging contents\n".utf8).write(to: input, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
                }
                var arguments = command.arguments
                arguments[1] = arguments[1].replacingOccurrences(
                    of: "/usr/bin/crontab", with: CommandRunner.shellQuote(fakeCronTool.path)
                ).replacingOccurrences(
                    of: "/private/tmp/killswitch-cron.XXXXXXXX",
                    with: CommandRunner.shellQuote(fakeCronPrivateDirectory.appendingPathComponent("killswitch-cron.XXXXXXXX").path)
                )
                let result = try CommandRunner.run("/bin/sh", arguments: arguments)
                return StartupCommandResult(status: result.status, output: result.standardOutput, error: result.standardError)
            }
            cronText = installedCron
        }
        if command.executable == "/usr/bin/osascript", let script = command.arguments.last {
            if script.contains("JSON.stringify"), let loginItems {
                return StartupCommandResult(status: 0, output: String(decoding: try JSONEncoder().encode(loginItems), as: UTF8.self), error: "")
            }
            if script.contains("matches[0].delete()") {
                if failLoginDeletion { return StartupCommandResult(status: 1, output: "", error: "synthetic deletion failure") }
                loginItems = []
            }
            if script.contains("app.loginItems.push"), let loginToRestore { loginItems = [loginToRestore] }
        }
        if command.arguments.first == "print-disabled" {
            return StartupCommandResult(
                status: 0, output: "disabled services = {\n\"org.example.worker\" => true\n}", error: ""
            )
        }
        return StartupCommandResult(status: 0, output: "", error: "")
    }
}
