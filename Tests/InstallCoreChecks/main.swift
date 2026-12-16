import Foundation
import Darwin
import InstallCore

struct InstallCoreCheckRunner {
    private var failures = 0

    mutating func run() -> Int32 {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallCoreChecks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try checkDirectoryPreservation(root: root)
            try checkRegularBinaryReplacement(root: root)
            try checkSymlinkReplacement(root: root)
            try checkDanglingSymlinkReplacement(root: root)
            try checkManagedPathProtection(root: root)
            try checkManagedSymlinkRemovalResults(root: root)
            checkAppDistributions()
            try checkAppIconRefresh(root: root)
            try checkLegacyEncodedCommandOutput()
            try checkCommandTimeouts(root: root)
            var bundleChecks = BundleUpdateChecks()
            for message in try bundleChecks.run(root: root) {
                fail(message)
            }
            var startupChecks = BundleStartupChecks()
            for message in try startupChecks.run(root: root) {
                fail(message)
            }
        } catch {
            fail("unexpected setup error: \(error.localizedDescription)")
        }

        if failures == 0 {
            print("InstallCoreChecks: all checks passed")
            return 0
        }
        fputs("\(failures) InstallCore check(s) failed.\n", stderr)
        return 1
    }

    private mutating func checkDirectoryPreservation(root: URL) throws {
        let path = root.appendingPathComponent("KillSwitch-directory")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)

        do {
            try InstallPathSafety.removeReplaceableBinaryIfPresent(at: path.path)
            fail("replaceable binary accepted a real directory")
        } catch {
            check(
                error.localizedDescription ==
                    "Refusing to modify directory at \(path.path). Move it before installing, updating, or uninstalling KillSwitch.",
                "directory error text is clear and unwrapped"
            )
        }
        var isDirectory: ObjCBool = false
        check(
            FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory)
                && isDirectory.boolValue,
            "real install directory is preserved"
        )
    }

    private mutating func checkRegularBinaryReplacement(root: URL) throws {
        let path = root.appendingPathComponent("KillSwitch-file")
        try Data("old".utf8).write(to: path)
        try InstallPathSafety.removeReplaceableBinaryIfPresent(at: path.path)
        check(!FileManager.default.fileExists(atPath: path.path), "regular binary is removable")
    }

    private mutating func checkSymlinkReplacement(root: URL) throws {
        let target = root.appendingPathComponent("symlink-target")
        let link = root.appendingPathComponent("KillSwitch-symlink")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try InstallPathSafety.removeReplaceableBinaryIfPresent(at: link.path)
        check(
            FileManager.default.fileExists(atPath: target.path),
            "removing install symlink preserves its directory target"
        )
        check(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil,
            "install symlink is removed"
        )
    }

    private mutating func checkDanglingSymlinkReplacement(root: URL) throws {
        let link = root.appendingPathComponent("KillSwitch-dangling")
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: root.appendingPathComponent("missing").path
        )
        try InstallPathSafety.removeReplaceableBinaryIfPresent(at: link.path)
        check(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil,
            "dangling install symlink is removed"
        )
    }

    private mutating func checkManagedPathProtection(root: URL) throws {
        let path = root.appendingPathComponent("killswitchctl")
        try Data("user-owned".utf8).write(to: path)
        do {
            try InstallPathSafety.removeManagedSymbolicLinkIfPresent(at: path.path)
            fail("managed path removed a regular file")
        } catch {
            check(
                error.localizedDescription ==
                    "Refusing to modify non-symlink at \(path.path). Move it before installing, updating, or uninstalling KillSwitch.",
                "managed-path error text is clear"
            )
        }

        check(
            FileManager.default.fileExists(atPath: path.path),
            "managed path preserves a regular file"
        )
    }

    private mutating func checkManagedSymlinkRemovalResults(root: URL) throws {
        let target = root.appendingPathComponent("managed-target")
        let link = root.appendingPathComponent("killswitchctl-existing")
        try Data("binary".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let removed = try InstallPathSafety.removeManagedSymbolicLinkIfPresent(at: link.path)
        check(removed == .removed, "existing managed symlink reports removal")
        check(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil,
            "existing managed symlink is removed"
        )

        let absent = try InstallPathSafety.removeManagedSymbolicLinkIfPresent(at: link.path)
        check(absent == .absent, "absent managed symlink reports a no-op")

        let dangling = root.appendingPathComponent("killswitchctl-dangling")
        try FileManager.default.createSymbolicLink(
            atPath: dangling.path,
            withDestinationPath: root.appendingPathComponent("missing-managed-target").path
        )
        let danglingRemoved = try InstallPathSafety.removeManagedSymbolicLinkIfPresent(
            at: dangling.path
        )
        check(danglingRemoved == .removed, "dangling managed symlink reports removal")
        check(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: dangling.path)) == nil,
            "dangling managed symlink is removed"
        )
    }

    private mutating func checkAppDistributions() {
        let app = AppDistribution(bundleURL: URL(fileURLWithPath: "/Applications/KillSwitch.app"))
        check(app == .appBundle, "Applications install is recognized as an app bundle")
        check(app.assetName == "KillSwitch.dmg", "app updates select the disk image")
        check(app.checksumAssetName == "KillSwitch.dmg.sha256", "disk image has its own checksum")
        check(!app.usesStandaloneBinary, "app bundles cannot use the standalone binary installer")

        let mountedApp = AppDistribution(
            bundleURL: URL(fileURLWithPath: "/Volumes/KillSwitch/KillSwitch.app")
        )
        check(mountedApp == .appBundle, "read-only disk image installs use the app update flow")

        let standalone = AppDistribution(bundleURL: URL(fileURLWithPath: "/mock-home/bin"))
        check(standalone == .standalone, "legacy installs keep the standalone distribution")
        check(standalone.assetName == "KillSwitch", "legacy updates still select the raw binary")
        check(standalone.checksumAssetName == "KillSwitch.sha256", "legacy checksum is unchanged")
        check(standalone.usesStandaloneBinary, "legacy binary updates remain available")
    }

    private mutating func checkLegacyEncodedCommandOutput() throws {
        // 0xD1 is a MacRoman dash, as pmset writes it under LC_ALL=C; it is not valid UTF-8.
        let arguments = ["-c", #"printf 'pid 42(mock): app \321 named\n'; printf 'err \321 text' >&2"#]
        let lossy = try CommandRunner.run("/bin/sh", arguments: arguments, outputDecoding: .lossyUTF8)
        check(lossy.succeeded, "legacy-encoded output mock command succeeds")
        check(
            lossy.standardOutput == "pid 42(mock): app \u{FFFD} named\n",
            "lossy decoding keeps readable stdout instead of becoming empty"
        )
        check(lossy.standardError == "err \u{FFFD} text", "lossy decoding keeps readable stderr")

        let strict = try CommandRunner.run("/bin/sh", arguments: arguments)
        check(
            strict.standardOutput.isEmpty && strict.standardError.isEmpty,
            "default decoding never returns byte-altered text to callers that write output back"
        )
    }

    private mutating func checkCommandTimeouts(root: URL) throws {
        let finished = try CommandRunner.run(
            "/bin/sh", arguments: ["-c", "/usr/bin/head -c 200000 /dev/zero | /usr/bin/tr '\\0' x; exit 3"], timeout: 10
        )
        check(
            finished.status == 3 && finished.standardOutput.utf8.count == 200_000,
            "a command that finishes in time keeps its status and its whole output"
        )

        let pidFile = root.appendingPathComponent("mock-hung-pid")
        let writePID = "printf '%s' \"$$\" > \(CommandRunner.shellQuote(pidFile.path))"
        for (name, setup) in [("hung", ""), ("SIGTERM-ignoring", "trap '' TERM; ")] {
            try checkTimesOut(script: "\(setup)\(writePID); exec /bin/sleep 30", name: "a \(name) command")
            let pid = try Int32(String(contentsOf: pidFile, encoding: .utf8))
            check(pid.map { kill($0, 0) != 0 && errno == ESRCH } == true, "a \(name) command is stopped after its timeout")
        }
        // The shell exits at once, but its child keeps the output pipe open.
        try checkTimesOut(script: "/bin/sleep 4 & exit 0", name: "a command whose output never closes")
    }

    private mutating func checkTimesOut(script: String, name: String) throws {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try CommandRunner.run("/bin/sh", arguments: ["-c", script], timeout: 0.5)
            fail("\(name) was not timed out")
        } catch CommandRunnerError.timedOut(let executable, let seconds) {
            check(executable == "/bin/sh" && seconds == 0.5, "\(name) reports what timed out")
            check(
                CommandRunnerError.timedOut(executable: executable, seconds: seconds).localizedDescription ==
                    "/bin/sh did not finish within 0.5 seconds.",
                "the timeout error text is clear"
            )
        }
        check(ProcessInfo.processInfo.systemUptime - start < 3, "\(name) returns soon after its timeout")
    }

    private mutating func checkAppIconRefresh(root: URL) throws {
        let fileManager = FileManager.default
        let bundle = root.appendingPathComponent("IconRefresh/KillSwitch.app", isDirectory: true)
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fileManager.createDirectory(at: resources, withIntermediateDirectories: true)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try fileManager.setAttributes([.modificationDate: old], ofItemAtPath: bundle.path)
        var registered: [URL] = []
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let refresher = AppIconRefresh(bundleURL: bundle, register: { registered.append($0); return noErr }, now: { now })

        check(refresher.fingerprint(version: "v1.0.0") == nil, "a bundle without an icon is not refreshed")
        try Data("synthetic-icon".utf8).write(to: resources.appendingPathComponent("AppIcon.icns"))
        let first = refresher.fingerprint(version: "v1.0.0")
        check(AppIconRefresh.needsRefresh(fingerprint: first, refreshed: nil), "an icon not refreshed before needs a refresh")
        check(!AppIconRefresh.needsRefresh(fingerprint: first, refreshed: first), "the same icon and version refresh only once")
        check(AppIconRefresh.needsRefresh(fingerprint: refresher.fingerprint(version: "v1.0.1"), refreshed: first),
              "a new version refreshes again")
        check(AppIconRefresh(bundleURL: root.appendingPathComponent("KillSwitch")).fingerprint(version: "v1.0.0") == nil,
              "a standalone binary never refreshes app icons")

        let warning = try refresher.refresh()
        let modified = try fileManager.attributesOfItem(atPath: bundle.path)[.modificationDate] as? Date
        check(warning == nil && modified == now && registered == [bundle], "refreshing marks the bundle changed and registers it with Launch Services")
        let missing = AppIconRefresh(bundleURL: root.appendingPathComponent("IconRefresh/Missing.app"), register: { _ in noErr })
        if case .touchFailed = try missing.refresh() {} else {
            fail("a bundle that cannot be marked changed is still registered, with a warning")
        }
        let failing = AppIconRefresh(bundleURL: bundle, register: { _ in OSStatus(-10_814) })
        do {
            try failing.refresh()
            fail("a Launch Services failure is reported")
        } catch {
            check(error as? AppIconRefreshError == .registrationFailed(-10_814), "reports the Launch Services status")
        }
    }

    private mutating func check(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    private mutating func fail(_ message: String) {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

var runner = InstallCoreCheckRunner()
exit(runner.run())
