import Foundation
import MaintenanceCore
import SoftwareInventoryCore

extension CheckRunner {
    mutating func checkWorktreeParsingAndSettings() {
        let listing = [
            "worktree /work/demo", "HEAD aaa", "branch refs/heads/main", "",
            "worktree /work/demo-feature", "HEAD bbb", "branch refs/heads/feature/x", "",
            "worktree /work/demo detached", "HEAD ccc", "detached", "locked synthetic\nreason", "",
            "worktree /work/gone", "HEAD ddd", "branch refs/heads/gone", "prunable gitdir file points to non-existent location", ""
        ].joined(separator: "\0") + "\0"
        let entries = WorktreeListParser.parse(listing)
        check(entries.count == 4 && entries[0].branch == "main" && entries[1].branch == "feature/x", "parses worktree branches: \(entries)")
        check(entries[2].path == "/work/demo detached" && entries[2].isDetached && entries[2].branch == nil
              && entries[2].lockedReason == "synthetic\nreason", "keeps paths with spaces and multi-line lock reasons")
        check(entries[3].isPrunable && !entries[3].isLocked && !entries[1].isPrunable, "reads prunable entries")
        check(WorktreeListParser.parse("worktree /work/bare.git\0bare\0\0").first?.isBare == true, "reads bare repositories")

        let legacy = #"{"artifactRoots":["/a"],"repositoryRoots":["/b"],"scheduleEnabled":false,"scheduleIntervalHours":24,"archiveIdleHours":24,"buildIdleDays":14}"#
        let decoded = try? JSONDecoder().decode(MaintenanceSettings.self, from: Data(legacy.utf8))
        check(decoded?.staleWorktreeRules == StaleWorktreeRules() && decoded?.staleWorktreeIdleDays == 30 && decoded?.deleteBranchWithWorktree == true,
              "settings saved before stale worktrees decode with its defaults")
        let rules = StaleWorktreeRules()
        check(rules.mergedPullRequest && rules.idle && rules.upstreamGone && !rules.closedPullRequest, "closed-unmerged is off by default")
        let home = URL(fileURLWithPath: "/Users/synthetic")
        check(MaintenanceSettings.defaultArtifactRoots(home: home) == ["/Users/synthetic/.copilot/session-state", "/Users/synthetic/workspace/copilot-worktrees"],
              "the default agent roots stay the Copilot preset")
        let presets = Dictionary(uniqueKeysWithValues: AgentRootPreset.all.map { ($0.id, $0.paths(home: home)) })
        check(presets["codex"] == ["/Users/synthetic/.codex/worktrees"] && presets["cursor"] == ["/Users/synthetic/.cursor/worktrees"]
              && presets["claude"]?.contains("/Users/synthetic/.claude-worktrees") == true && presets["conductor"] != nil,
              "offers Claude, Codex, Cursor, and Conductor presets")
        let caches = ToolCache.definitions(home: home)
        check(caches.contains { $0.id == "simulators" && $0.clearing == .command(tool: "xcrun", arguments: ["simctl", "delete", "unavailable"], whileRunning: nil) }
              && caches.contains { $0.id == "docker" && !$0.measuresSize
                  && $0.clearing == .command(tool: "docker", arguments: ["system", "prune", "--force", "--filter", "until=720h"], whileRunning: nil) },
              "simulator and Docker cleanups use each tool's own command and never prune volumes")
        func parsed(_ arguments: String) -> MaintenanceCLICommand? {
            try? MaintenanceCLIParser.parse(arguments.split(separator: " ").map(String.init))
        }
        check(parsed("maintenance worktrees --json") == .listWorktrees
              && parsed("maintenance worktrees remove --path ~/w --yes --json") == .removeWorktree(path: "~/w", deleteBranch: true)
              && parsed("maintenance worktrees remove --json --keep-branch --yes --path /w") == .removeWorktree(path: "/w", deleteBranch: false)
              && parsed("maintenance worktrees prune --repository /r --yes --json") == .pruneWorktrees(repository: "/r"),
              "parses the maintenance worktrees commands")
        check(parsed("maintenance worktrees remove --path /w --json") == nil && parsed("maintenance worktrees prune --repository /r --json") == nil
              && parsed("maintenance worktrees") == nil && parsed("maintenance worktrees --json --yes") == nil
              && parsed("maintenance worktrees remove --path /w --path /x --yes --json") == nil && parsed("maintenance worktrees delete --json") == nil,
              "changes require --yes and malformed commands are refused")
    }

    private func staleEnvironment(home: SyntheticHome, runner: ScriptedRunner) -> StaleWorktreePlanner.Environment {
        StaleWorktreePlanner.Environment(
            step: MaintenanceStepEnvironment(runner: runner, home: home.home, isProcessAlive: { _ in false }, trash: { _ in }),
            ghExecutable: "/synthetic/gh", ownExecutable: ""
        )
    }

    /// Answers gh per branch; branches without an answer have no pull requests.
    private func staleRunner(lsof: @escaping () -> String = { Fixture.idleLsof }, pulls: @escaping (String) -> String) -> ScriptedRunner {
        ScriptedRunner { command in
            switch command.executable {
            case "/usr/sbin/lsof": return ScriptedRunner.ok(lsof())
            case "/synthetic/gh":
                let branch = command.arguments.first { $0.hasPrefix("head=") }.map { String($0.split(separator: ":").last ?? "") } ?? ""
                return ScriptedRunner.ok(pulls(branch))
            default: return nil
            }
        }
    }

    /// Sets every timestamp the idle rule reads to the given age.
    private func age(_ worktree: String, main: String, days: Double, home: SyntheticHome) throws {
        let date = Date().addingTimeInterval(-days * 86_400)
        let gitDirectory = try home.git(["rev-parse", "--path-format=absolute", "--git-dir"], in: worktree)
        let fileManager = FileManager.default
        for name in ["HEAD", "index", "logs/HEAD"] {
            let path = (gitDirectory as NSString).appendingPathComponent(name)
            if fileManager.fileExists(atPath: path) { try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: path) }
        }
        for child in try fileManager.contentsOfDirectory(atPath: worktree) where child != ".git" {
            try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: (worktree as NSString).appendingPathComponent(child))
        }
        try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: worktree)
    }

    mutating func checkStaleWorktrees() throws {
        let home = try SyntheticHome()
        defer { home.remove() }
        let main = try home.makeRepository()
        let base = try home.git(["rev-parse", "HEAD"], in: main)
        // The initial commit is on the remote; anything newer is not.
        try home.git(["update-ref", "refs/remotes/origin/main", base], in: main)
        func worktree(_ name: String, branch: String) throws -> String {
            let path = home.path("src/\(name)")
            try home.git(["worktree", "add", "-q", "-b", branch, path], in: main)
            return MaintenancePath.resolved(path)
        }
        let merged = try worktree("demo-merged", branch: "feature-merged")
        try home.write("src/demo-merged/feature.txt", "merged work")
        try home.git(["add", "."], in: merged)
        try home.git(["commit", "-q", "-m", "Synthetic merged work"], in: merged)
        let mergedHead = try home.git(["rev-parse", "HEAD"], in: merged)
        let idle = try worktree("demo-idle", branch: "feature-idle")
        let recent = try worktree("demo-recent", branch: "feature-recent")
        let gone = try worktree("demo-gone", branch: "feature-gone")
        try home.git(["config", "branch.feature-gone.remote", "origin"], in: main)
        try home.git(["config", "branch.feature-gone.merge", "refs/heads/feature-gone"], in: main)
        let unpushed = try worktree("demo-unpushed", branch: "feature-unpushed")
        try home.write("src/demo-unpushed/local.txt", "local only")
        try home.git(["add", "."], in: unpushed)
        try home.git(["commit", "-q", "-m", "Synthetic local work"], in: unpushed)
        let dirty = try worktree("demo-dirty", branch: "feature-dirty")
        try home.write("src/demo-dirty/scratch.txt")
        let locked = try worktree("demo-locked", branch: "feature-locked")
        try home.git(["worktree", "lock", "--reason", "synthetic lock", locked], in: main)
        let open = try worktree("demo-open", branch: "feature-open")
        let closed = try worktree("demo-closed", branch: "feature-closed")
        let missing = try worktree("demo-missing", branch: "feature-missing")
        try FileManager.default.removeItem(atPath: missing)
        try home.git(["branch", "old-gone", base], in: main)
        try home.git(["config", "branch.old-gone.remote", "origin"], in: main)
        try home.git(["config", "branch.old-gone.merge", "refs/heads/old-gone"], in: main)
        for path in [idle, unpushed, dirty, locked, open] { try age(path, main: main, days: 40, home: home) }

        let pulls: (String) -> String = { branch in
            switch branch {
            case "feature-merged": return Fixture.pullRequests([(7, "closed", "2026-01-01T00:00:00Z", mergedHead, branch)])
            case "feature-open": return Fixture.pullRequests([(8, "open", nil, base, branch)])
            case "feature-closed": return Fixture.pullRequests([(9, "closed", nil, base, branch)])
            default: return "[]"
            }
        }
        let settings = MaintenanceSettings(artifactRoots: MaintenanceSettings.defaultArtifactRoots(home: home.home), repositoryRoots: [home.path("src")])
        let runner = staleRunner(pulls: pulls)
        let planner = StaleWorktreePlanner(settings: settings, environment: staleEnvironment(home: home, runner: runner))
        let plan = planner.plan()
        let byPath = Dictionary(uniqueKeysWithValues: plan.worktrees.map { ($0.path, $0) })
        func reason(_ path: String) -> String? { (plan.protected + plan.skipped).first { $0.path == path }?.reason }

        check(plan.isComplete && plan.errors.isEmpty, "a stale worktree plan completes: \(plan.errors)")
        check(plan.repositories == [MaintenancePath.resolved(main)], "finds the repository through its worktrees under the repository roots")
        check(byPath[merged]?.reasons == [.mergedPullRequest(7)] && byPath[merged]?.mergedHeadVerified == true,
              "a merged PR at the worktree's head makes it stale even with commits not on a remote")
        check(byPath[idle]?.reasons.contains { if case .idle = $0 { return true } else { return false } } == true, "a worktree unused for 40 days is stale")
        check(byPath[gone]?.reasons.contains(.upstreamGone("origin/feature-gone")) == true, "a deleted remote branch makes it stale: \(byPath.keys.sorted())")
        check(byPath[recent] == nil && reason(recent)?.contains("used 0 day(s) ago") == true, "a recently used worktree is not stale: \(reason(recent) ?? "none")")
        check(reason(unpushed)?.contains("1 commit(s) are not on any remote") == true, "unpushed work is protected")
        check(reason(dirty)?.contains("uncommitted or untracked") == true, "uncommitted work is protected")
        check(reason(locked)?.contains("locked (synthetic lock)") == true, "locked worktrees are protected with their reason")
        check(reason(open)?.contains("PR #8 is still open") == true, "an open PR protects its worktree")
        check(byPath[closed] == nil && reason(closed)?.contains("closed without merging") == true, "closed-unmerged PRs are not stale by default")
        check(plan.prunable.map(\.path) == [missing], "lists the missing worktree for pruning: \(plan.prunable)")
        check(plan.branches.map(\.branch) == ["old-gone"], "lists a branch whose remote branch is gone and that has no worktree: \(plan.branches.map(\.branch))")
        check(!plan.worktrees.contains { $0.path == MaintenancePath.resolved(main) }, "never offers the main checkout")

        var closedRules = StaleWorktreeRules()
        closedRules.closedPullRequest = true
        let closedPlan = StaleWorktreePlanner(artifactRoots: [], repositoryRoots: [home.path("src")], rules: closedRules, idleDays: 30,
                                              environment: staleEnvironment(home: home, runner: staleRunner(pulls: pulls))).plan()
        check(closedPlan.worktrees.first { $0.path == closed }?.reasons == [.closedPullRequest(9)], "the optional closed-unmerged rule applies when enabled")

        let busy = StaleWorktreePlanner(settings: settings, environment: staleEnvironment(home: home, runner: staleRunner(lsof: { Fixture.lsof(cwd: [idle]) }, pulls: pulls))).plan()
        check(!busy.worktrees.contains { $0.path == idle } && busy.protected.contains { $0.path == idle && $0.reason.contains("working in it") },
              "a process working in a worktree protects it")
        let githubDown = ScriptedRunner { command in
            switch command.executable {
            case "/usr/sbin/lsof": return ScriptedRunner.ok(Fixture.idleLsof)
            case "/synthetic/gh": return ScriptedRunner.failed("HTTP 401: Bad credentials")
            default: return nil
            }
        }
        let offline = StaleWorktreePlanner(settings: settings, environment: staleEnvironment(home: home, runner: githubDown)).plan()
        check(!offline.isComplete && offline.errors.contains { $0.contains("401") } && !offline.worktrees.contains { $0.path == merged }
              && offline.worktrees.contains { $0.path == idle }, "a GitHub failure is reported and only offline rules still apply")
        let noLsof = ScriptedRunner { $0.executable == "/usr/sbin/lsof" ? ScriptedRunner.failed("synthetic", status: 2) : nil }
        let blind = StaleWorktreePlanner(settings: settings, environment: staleEnvironment(home: home, runner: noLsof)).plan()
        check(blind.isEmpty && !blind.isComplete, "an lsof failure plans nothing")

        // Approved actions recheck first.
        guard let idleCandidate = byPath[idle], let mergedCandidate = byPath[merged], let branch = plan.branches.first else {
            fail("stale candidates exist")
            return
        }
        try home.write("src/demo-idle/new.txt")
        if case .success = planner.removeWorktree(idleCandidate, deleteBranch: true) { fail("refuses a worktree that gained untracked files") }
        check(FileManager.default.fileExists(atPath: idle), "an untracked file keeps the worktree")
        try FileManager.default.removeItem(atPath: idle + "/new.txt")
        try age(idle, main: main, days: 40, home: home)
        switch planner.removeWorktree(idleCandidate, deleteBranch: true) {
        case .success(let removal):
            check(removal.branchDeleted && !FileManager.default.fileExists(atPath: idle)
                  && (try? home.git(["rev-parse", "--verify", "-q", "refs/heads/feature-idle"], in: main)) == nil,
                  "removes an idle worktree and deletes its merged branch with git branch -d")
        case .failure(let error): fail("removes an approved idle worktree: \(error.localizedDescription)")
        }
        switch planner.removeWorktree(mergedCandidate, deleteBranch: true) {
        case .success(let removal):
            check(removal.branchDeleted && runner.commands.contains { $0.arguments.suffix(4) == ["update-ref", "-d", "refs/heads/feature-merged", mergedHead] },
                  "deletes a squash-merged branch only at the merged PR's verified head: \(removal.message)")
        case .failure(let error): fail("removes an approved merged worktree: \(error.localizedDescription)")
        }
        check(!runner.commands.contains { $0.arguments.contains("--force") || $0.arguments.contains("-D") }, "never forces removal or branch deletion")
        if case .failure(let error) = planner.deleteBranch(branch) { fail("deletes an approved gone branch: \(error.localizedDescription)") }
        check((try? home.git(["rev-parse", "--verify", "-q", "refs/heads/old-gone"], in: main)) == nil, "the gone branch is deleted")
        if case .failure(let error) = planner.prune(mainCheckout: MaintenancePath.resolved(main), approved: plan.prunable) {
            fail("prunes the approved missing worktree: \(error.localizedDescription)")
        }
        check((try? home.git(["worktree", "list", "--porcelain"], in: main))?.contains("demo-missing") == false, "the missing worktree's metadata is pruned")
        check(FileManager.default.fileExists(atPath: unpushed) && FileManager.default.fileExists(atPath: dirty)
              && FileManager.default.fileExists(atPath: locked), "protected worktrees stay")
        let unpushedBranch = StaleBranchCandidate(mainCheckout: MaintenancePath.resolved(main), branch: "feature-unpushed", head: "0",
                                                  upstream: "origin/feature-unpushed", repository: nil, pullRequest: nil, mergedHeadVerified: false)
        if case .success = planner.deleteBranch(unpushedBranch) { fail("refuses a branch that is not stale") }
    }
}
