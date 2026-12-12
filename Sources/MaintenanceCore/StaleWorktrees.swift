import Darwin
import Foundation
import SoftwareInventoryCore

// MARK: - git worktree list

/// One record of `git worktree list --porcelain -z`.
public struct WorktreeListEntry: Equatable, Sendable {
    public let path: String
    public let head: String?
    /// The short branch name, or nil for a detached or bare worktree.
    public let branch: String?
    public let isBare: Bool
    public let isDetached: Bool
    /// Present when locked; empty when Git recorded no reason.
    public let lockedReason: String?
    /// Present when Git can prune the entry because its folder is gone.
    public let prunableReason: String?

    public init(path: String, head: String? = nil, branch: String? = nil, isBare: Bool = false, isDetached: Bool = false,
                lockedReason: String? = nil, prunableReason: String? = nil) {
        self.path = path
        self.head = head
        self.branch = branch
        self.isBare = isBare
        self.isDetached = isDetached
        self.lockedReason = lockedReason
        self.prunableReason = prunableReason
    }

    public var isLocked: Bool { lockedReason != nil }
    public var isPrunable: Bool { prunableReason != nil }
}

public enum WorktreeListParser {
    /// Parses NUL-terminated attributes; an empty attribute ends a record. NUL separation keeps
    /// paths and lock reasons with newlines intact.
    public static func parse(_ output: String) -> [WorktreeListEntry] {
        var entries: [WorktreeListEntry] = []
        var fields: [String] = []
        func flush() {
            defer { fields.removeAll() }
            var path: String?
            var head: String?
            var branch: String?
            var bare = false
            var detached = false
            var locked: String?
            var prunable: String?
            for field in fields {
                let (key, value) = split(field)
                switch key {
                case "worktree": path = URL(fileURLWithPath: value).standardizedFileURL.path
                case "HEAD": head = value
                case "branch": branch = value.hasPrefix("refs/heads/") ? String(value.dropFirst("refs/heads/".count)) : value
                case "bare": bare = true
                case "detached": detached = true
                case "locked": locked = value
                case "prunable": prunable = value
                default: continue
                }
            }
            guard let path else { return }
            entries.append(WorktreeListEntry(path: path, head: head, branch: branch, isBare: bare, isDetached: detached,
                                             lockedReason: locked, prunableReason: prunable))
        }
        for field in output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init) {
            if field.isEmpty {
                if !fields.isEmpty { flush() }
            } else {
                fields.append(field)
            }
        }
        if !fields.isEmpty { flush() }
        return entries
    }

    private static func split(_ field: String) -> (String, String) {
        guard let space = field.firstIndex(of: " ") else { return (field, "") }
        return (String(field[..<space]), String(field[field.index(after: space)...]))
    }
}

public struct LocalBranch: Equatable, Sendable {
    public let name: String
    public let head: String
    public let upstream: String?
    public let upstreamGone: Bool

    public init(name: String, head: String, upstream: String?, upstreamGone: Bool) {
        self.name = name
        self.head = head
        self.upstream = upstream
        self.upstreamGone = upstreamGone
    }
}

// MARK: - Models

public enum StaleWorktreeReason: Codable, Equatable, Hashable, Sendable {
    case mergedPullRequest(Int)
    case closedPullRequest(Int)
    case upstreamGone(String)
    case idle(days: Int)

    public var title: String {
        switch self {
        case .mergedPullRequest(let number): return "PR #\(number) merged"
        case .closedPullRequest(let number): return "PR #\(number) closed unmerged"
        case .upstreamGone(let upstream): return "\(upstream) deleted"
        case .idle(let days): return "unused \(days) days"
        }
    }
}

public struct StaleWorktreeCandidate: Identifiable, Codable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let mainCheckout: String
    public let branch: String?
    public let head: String
    public let repository: String?
    public let reasons: [StaleWorktreeReason]
    public let pullRequest: Int?
    public let pullRequestURL: String?
    public let lastUsed: Date
    /// GitHub confirmed a merged pull request whose head is this worktree's HEAD.
    public let mergedHeadVerified: Bool

    public init(path: String, mainCheckout: String, branch: String?, head: String, repository: String?, reasons: [StaleWorktreeReason],
                pullRequest: Int?, pullRequestURL: String?, lastUsed: Date, mergedHeadVerified: Bool) {
        self.path = path
        self.mainCheckout = mainCheckout
        self.branch = branch
        self.head = head
        self.repository = repository
        self.reasons = reasons
        self.pullRequest = pullRequest
        self.pullRequestURL = pullRequestURL
        self.lastUsed = lastUsed
        self.mergedHeadVerified = mergedHeadVerified
    }

    public var reasonSummary: String { reasons.map(\.title).joined(separator: ", ") }
}

/// A worktree whose folder is gone; only its administrative files in the repository remain.
public struct PrunableWorktree: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(mainCheckout)|\(path)" }
    public let path: String
    public let mainCheckout: String
    public let reason: String

    public init(path: String, mainCheckout: String, reason: String) {
        self.path = path
        self.mainCheckout = mainCheckout
        self.reason = reason
    }
}

/// A local branch without a worktree whose remote branch was deleted.
public struct StaleBranchCandidate: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(mainCheckout)|\(branch)" }
    public let mainCheckout: String
    public let branch: String
    public let head: String
    public let upstream: String
    public let repository: String?
    public let pullRequest: Int?
    public let mergedHeadVerified: Bool

    public init(mainCheckout: String, branch: String, head: String, upstream: String, repository: String?, pullRequest: Int?, mergedHeadVerified: Bool) {
        self.mainCheckout = mainCheckout
        self.branch = branch
        self.head = head
        self.upstream = upstream
        self.repository = repository
        self.pullRequest = pullRequest
        self.mergedHeadVerified = mergedHeadVerified
    }
}

public struct StaleWorktreePlan: Codable, Equatable, Sendable {
    public var createdAt: Date
    public var repositories: [String] = []
    public var worktrees: [StaleWorktreeCandidate] = []
    public var prunable: [PrunableWorktree] = []
    public var branches: [StaleBranchCandidate] = []
    public var protected: [MaintenanceFinding] = []
    public var skipped: [MaintenanceFinding] = []
    public var errors: [String] = []
    /// False when an inspection failed, so some worktrees were not judged.
    public var isComplete = true

    public init(createdAt: Date) {
        self.createdAt = createdAt
    }

    public var isEmpty: Bool { worktrees.isEmpty && prunable.isEmpty && branches.isEmpty }
}

public struct StaleWorktreeRemoval: Equatable, Sendable {
    public let message: String
    public let branchDeleted: Bool
}

// MARK: - Planner

/// Finds whole worktrees that are stale by the enabled rules, metadata of worktrees whose
/// folder is gone, and local branches whose remote branch was deleted. Nothing changes until
/// an approved action, which rechecks first. Every step fails closed.
public final class StaleWorktreePlanner {
    public struct Environment {
        public var step: MaintenanceStepEnvironment
        public var ghExecutable: String?
        public var ownExecutable: String
        public var sessionQuietPeriod: TimeInterval

        public init(
            step: MaintenanceStepEnvironment = MaintenanceStepEnvironment(),
            ghExecutable: String? = PullRequestVerifier.locate(),
            ownExecutable: String = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "",
            sessionQuietPeriod: TimeInterval = 15 * 60
        ) {
            self.step = step
            self.ghExecutable = ghExecutable
            self.ownExecutable = ownExecutable
            self.sessionQuietPeriod = sessionQuietPeriod
        }
    }

    private enum Judgement {
        case candidate(StaleWorktreeCandidate)
        case protected(String)
        case skipped(String)
    }

    private let artifactRoots: [String]
    private let repositoryRoots: [String]
    private let rules: StaleWorktreeRules
    private let idleDays: Int
    private let environment: Environment
    private let git: GitInspector
    private let github: PullRequestVerifier
    private var pullRequestCache: [String: [PullRequestRecord]] = [:]
    private var githubFailure: String?

    public init(artifactRoots: [String], repositoryRoots: [String], rules: StaleWorktreeRules, idleDays: Int, environment: Environment = Environment()) {
        self.artifactRoots = artifactRoots
        self.repositoryRoots = repositoryRoots
        self.rules = rules
        self.idleDays = max(1, idleDays)
        self.environment = environment
        git = GitInspector(runner: environment.step.runner, executable: environment.step.gitExecutable)
        github = PullRequestVerifier(runner: environment.step.runner, executable: environment.ghExecutable)
    }

    public convenience init(settings: MaintenanceSettings, environment: Environment = Environment()) {
        self.init(artifactRoots: settings.artifactRoots, repositoryRoots: settings.repositoryRoots, rules: settings.staleWorktreeRules,
                  idleDays: settings.staleWorktreeIdleDays, environment: environment)
    }

    private var home: URL { environment.step.home }
    private var fileManager: FileManager { environment.step.fileManager }
    private var now: Date { environment.step.now() }

    // MARK: Plan

    public func plan() -> StaleWorktreePlan {
        var plan = StaleWorktreePlan(createdAt: now)
        pullRequestCache.removeAll()
        githubFailure = nil
        let agent = MaintenanceSettings.validRoots(artifactRoots, home: home, fileManager: fileManager)
        let repository = MaintenanceSettings.validRoots(repositoryRoots, home: home, fileManager: fileManager)
        plan.skipped += agent.rejected + repository.rejected
        let usage: ProcessUsageSnapshot
        do {
            usage = try ProcessUsageReader.read(runner: environment.step.runner)
        } catch {
            plan.errors.append(error.localizedDescription)
            plan.isComplete = false
            return plan
        }
        let loaded = AgentSessionRegistry.loadAll(roots: agent.roots, home: home, isProcessAlive: environment.step.isProcessAlive, fileManager: fileManager)
        plan.errors += loaded.warnings
        let mains = mainCheckouts(agentRoots: agent.roots, repositoryRoots: repository.roots, plan: &plan)
        plan.repositories = mains
        for main in mains {
            inspectRepository(main, sessions: loaded.sessions, usage: usage, plan: &plan)
        }
        if let githubFailure {
            plan.errors.append(githubFailure)
            plan.isComplete = false
        }
        plan.worktrees.sort { $0.lastUsed < $1.lastUsed }
        return plan
    }

    /// Main checkouts of the repositories that own worktrees under the agent roots, and of
    /// repositories directly inside the repository roots.
    func mainCheckouts(agentRoots: [String], repositoryRoots: [String], plan: inout StaleWorktreePlan) -> [String] {
        var checkouts = CheckoutDiscovery.find(roots: agentRoots, fileManager: fileManager)
        for root in repositoryRoots {
            for child in (try? fileManager.contentsOfDirectory(atPath: root)) ?? [] where !child.hasPrefix(".") {
                let path = (root as NSString).appendingPathComponent(child)
                if fileManager.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) { checkouts.append(path) }
            }
        }
        var mains = Set<String>()
        for checkout in Set(checkouts) {
            do {
                let common = try git.commonDirectory(at: checkout)
                // A bare repository's common directory is the repository itself.
                let main = (common as NSString).lastPathComponent == ".git" ? (common as NSString).deletingLastPathComponent : common
                mains.insert(MaintenancePath.resolved(main))
            } catch {
                plan.skipped.append(MaintenanceFinding(path: checkout, reason: error.localizedDescription))
            }
        }
        return mains.sorted()
    }

    private func inspectRepository(_ main: String, sessions: [AgentSession], usage: ProcessUsageSnapshot, plan: inout StaleWorktreePlan) {
        let entries: [WorktreeListEntry]
        do {
            entries = try git.worktreeList(of: main)
        } catch {
            plan.skipped.append(MaintenanceFinding(path: main, reason: error.localizedDescription))
            return
        }
        var prunable: [PrunableWorktree] = []
        var keptPrunable = false
        for entry in entries.dropFirst() where !entry.isBare {
            if entry.isPrunable {
                if entry.isLocked {
                    plan.protected.append(MaintenanceFinding(path: entry.path, reason: "its folder is missing but it is locked\(lockText(entry))"))
                    keptPrunable = true
                } else if let reason = MaintenancePath.protectedReason(entry.path, home: home) {
                    // A worktree on an unmounted volume also looks missing; pruning would orphan it.
                    plan.protected.append(MaintenanceFinding(path: entry.path, reason: "its folder is missing, but \(reason) and may be on an unmounted volume"))
                    keptPrunable = true
                } else {
                    prunable.append(PrunableWorktree(path: MaintenancePath.resolved(entry.path), mainCheckout: main, reason: entry.prunableReason ?? ""))
                }
                continue
            }
            if entry.isLocked {
                plan.protected.append(MaintenanceFinding(path: entry.path, reason: "it is locked\(lockText(entry))"))
                continue
            }
            switch judge(entry.path, mainCheckout: main, sessions: sessions, usage: usage) {
            case .candidate(let candidate): plan.worktrees.append(candidate)
            case .protected(let reason): plan.protected.append(MaintenanceFinding(path: entry.path, reason: reason))
            case .skipped(let reason): plan.skipped.append(MaintenanceFinding(path: entry.path, reason: reason))
            }
        }
        if keptPrunable {
            // git worktree prune cannot prune only some entries.
            plan.protected += prunable.map { MaintenanceFinding(path: $0.path, reason: "its folder is missing, but another missing worktree of this repository is kept, so nothing is pruned") }
        } else {
            plan.prunable += prunable
        }
        inspectBranches(main, checkedOut: Set(entries.compactMap(\.branch)), plan: &plan)
    }

    private func lockText(_ entry: WorktreeListEntry) -> String {
        guard let reason = entry.lockedReason, !reason.isEmpty else { return "" }
        return " (\(reason))"
    }

    /// Branches whose remote branch is gone, not checked out anywhere, and fully on a remote or
    /// shipped in a verified merged pull request.
    private func inspectBranches(_ main: String, checkedOut: Set<String>, plan: inout StaleWorktreePlan) {
        guard rules.upstreamGone else { return }
        let branches: [LocalBranch]
        do {
            branches = try git.localBranches(at: main)
        } catch {
            plan.skipped.append(MaintenanceFinding(path: main, reason: error.localizedDescription))
            return
        }
        let repository = git.originRepository(at: main)
        for branch in branches where branch.upstreamGone && !checkedOut.contains(branch.name) {
            let label = "\(main) branch \(branch.name)"
            var verdict: PullRequestVerdict?
            if let repository, rules.needsGitHub { verdict = lookup(repository: repository, branch: branch.name, head: branch.head) }
            if case .open(let number) = verdict {
                plan.skipped.append(MaintenanceFinding(path: label, reason: "PR #\(number) is still open"))
                continue
            }
            let merged = verdict?.mergedRecord
            if merged == nil {
                guard let unpushed = try? git.commitsNotOnAnyRemote(branch.head, at: main) else {
                    plan.protected.append(MaintenanceFinding(path: label, reason: "whether its commits are on a remote could not be checked"))
                    continue
                }
                if unpushed > 0 {
                    plan.protected.append(MaintenanceFinding(path: label, reason: "\(unpushed) commit(s) are not on any remote"))
                    continue
                }
            }
            plan.branches.append(StaleBranchCandidate(
                mainCheckout: main, branch: branch.name, head: branch.head, upstream: branch.upstream ?? "upstream",
                repository: repository?.description, pullRequest: merged?.number, mergedHeadVerified: merged != nil
            ))
        }
    }

    /// Looks up PRs once per repository and branch; after a GitHub failure later lookups are skipped.
    private func lookup(repository: GitHubRepository, branch: String, head: String) -> PullRequestVerdict? {
        guard githubFailure == nil else { return nil }
        let key = "\(repository)|\(branch)"
        if let cached = pullRequestCache[key] { return PullRequestVerdict.evaluate(cached, headSHA: head) }
        do {
            let records = try github.pullRequests(repository: repository, branch: branch)
            pullRequestCache[key] = records
            return PullRequestVerdict.evaluate(records, headSHA: head)
        } catch {
            githubFailure = "\(error.localizedDescription) Merged and closed pull request rules were not checked."
            return nil
        }
    }

    /// The newest of Git activity, the folder itself, and its top-level entries. macOS does not
    /// reliably record reads, so this measures changes, not access; running processes protect separately.
    func lastUsed(_ state: GitCheckoutState) -> Date {
        var times = [state.lastGitActivity, FileIdentity.read(state.topLevel)?.modified].compactMap { $0 }
        for child in (try? fileManager.contentsOfDirectory(atPath: state.topLevel)) ?? [] where !MaintenancePath.isGitMetadata(child) {
            if let modified = FileIdentity.read((state.topLevel as NSString).appendingPathComponent(child))?.modified { times.append(modified) }
        }
        return Date(timeIntervalSince1970: times.max() ?? 0)
    }

    private func judge(_ path: String, mainCheckout: String, sessions: [AgentSession], usage: ProcessUsageSnapshot) -> Judgement {
        let name = (path as NSString).lastPathComponent.lowercased()
        if MergedArtifactPlanner.preservedNamePatterns.contains(where: name.contains) { return .protected("reserved pre-warmed worktree") }
        if let reason = MaintenancePath.protectedReason(path, home: home) { return .protected(reason) }
        if let reason = WorkspaceActivity.reason(path, sessions: WorkspaceActivity.sessions(for: path, in: sessions), usage: usage, now: now,
                                                 quietPeriod: environment.sessionQuietPeriod, ownExecutable: environment.ownExecutable) {
            return .protected(reason)
        }
        let state: GitCheckoutState
        do {
            state = try git.state(at: path)
        } catch {
            return .skipped(error.localizedDescription)
        }
        guard state.isLinkedWorktree else { return .skipped("it is not a linked worktree") }
        if let operation = state.operationInProgress { return .protected("\(operation) is in progress") }
        guard state.isClean else { return .protected("it has uncommitted or untracked changes") }

        let used = lastUsed(state)
        let idleFor = Int(now.timeIntervalSince(used) / 86_400)
        var reasons: [StaleWorktreeReason] = []
        var notes: [String] = []
        var merged: PullRequestRecord?
        var closedNumber: Int?
        if rules.needsGitHub, let branch = state.branch, let repository = state.repository,
           let verdict = lookup(repository: repository, branch: branch, head: state.head) {
            switch verdict {
            case .open(let number): return .protected("PR #\(number) is still open")
            case .merged(let record):
                merged = record
                if rules.mergedPullRequest { reasons.append(.mergedPullRequest(record.number)) }
            case .closedUnmerged(let number):
                closedNumber = number
                if rules.closedPullRequest { reasons.append(.closedPullRequest(number)) } else { notes.append(verdict.explanation) }
            case .headMismatch, .notFound:
                notes.append(verdict.explanation)
            }
        }
        if rules.upstreamGone, let branch = state.branch,
           let local = try? git.localBranches(at: path).first(where: { $0.name == branch }), local.upstreamGone {
            reasons.append(.upstreamGone(local.upstream ?? "its upstream"))
        }
        if rules.idle {
            if idleFor >= idleDays { reasons.append(.idle(days: idleFor)) } else { notes.append("used \(idleFor) day(s) ago") }
        }
        guard !reasons.isEmpty else {
            return .skipped(notes.isEmpty ? "no enabled rule applies" : "not stale: " + notes.joined(separator: "; "))
        }
        // A verified merged PR proves its commits are on GitHub even after its branch was deleted.
        if merged == nil {
            guard let unpushed = try? git.commitsNotOnAnyRemote("HEAD", at: path) else {
                return .protected("whether its commits are on a remote could not be checked")
            }
            if unpushed > 0 { return .protected("\(unpushed) commit(s) are not on any remote") }
        }
        return .candidate(StaleWorktreeCandidate(
            path: state.topLevel, mainCheckout: mainCheckout, branch: state.branch, head: state.head,
            repository: state.repository?.description, reasons: reasons, pullRequest: merged?.number ?? closedNumber,
            pullRequestURL: merged?.htmlURL, lastUsed: used, mergedHeadVerified: merged != nil
        ))
    }

    // MARK: Approved actions

    private func freshContext() throws -> (ProcessUsageSnapshot, [AgentSession]) {
        let usage = try ProcessUsageReader.read(runner: environment.step.runner)
        let roots = artifactRoots.map { MaintenancePath.expand($0, home: home) }
        return (usage, AgentSessionRegistry.loadAll(roots: roots, home: home, isProcessAlive: environment.step.isProcessAlive, fileManager: fileManager).sessions)
    }

    private func run(_ command: SoftwareCommand) throws -> SoftwareCommandResult {
        try environment.step.runner.run(command)
    }

    /// Removes one approved worktree with `git worktree remove`, never forced, after judging it
    /// again; then optionally deletes its branch with `git branch -d`.
    public func removeWorktree(_ candidate: StaleWorktreeCandidate, deleteBranch: Bool) -> Result<StaleWorktreeRemoval, MaintenanceError> {
        do {
            pullRequestCache.removeAll()
            githubFailure = nil
            let (usage, sessions) = try freshContext()
            let entries = try git.worktreeList(of: candidate.mainCheckout)
            guard let entry = entries.dropFirst().first(where: { MaintenancePath.resolved($0.path) == MaintenancePath.resolved(candidate.path) }) else {
                return .failure(.changedSinceInspection("\(candidate.path) (it is no longer a worktree of \(candidate.mainCheckout))"))
            }
            if entry.isLocked { return .failure(.changedSinceInspection("\(candidate.path) (it is locked)")) }
            let fresh: StaleWorktreeCandidate
            switch judge(candidate.path, mainCheckout: candidate.mainCheckout, sessions: sessions, usage: usage) {
            case .candidate(let value): fresh = value
            case .protected(let reason), .skipped(let reason):
                return .failure(.changedSinceInspection("\(candidate.path) (\(githubFailure ?? reason))"))
            }
            guard fresh.head == candidate.head, fresh.branch == candidate.branch else {
                return .failure(.changedSinceInspection("\(candidate.path) (its HEAD or branch changed)"))
            }
            let removal = try run(git.removeWorktreeCommand(candidate.path, mainCheckout: candidate.mainCheckout))
            guard removal.succeeded else { return .failure(.gitFailed(removal.error.trimmingCharacters(in: .whitespacesAndNewlines))) }
            guard !fileManager.fileExists(atPath: candidate.path) else {
                return .failure(.gitFailed("\(candidate.path) still exists after git worktree remove"))
            }
            var message = "Removed \(candidate.path) (\(fresh.reasonSummary))."
            var deleted = false
            if deleteBranch, let branch = fresh.branch {
                switch deleteBranchSafely(branch, head: fresh.head, mainCheckout: candidate.mainCheckout, mergedHeadVerified: fresh.mergedHeadVerified) {
                case .success: deleted = true; message += " Deleted branch \(branch)."
                case .failure(let error): message += " Kept branch \(branch): \(error.localizedDescription)"
                }
            }
            return .success(StaleWorktreeRemoval(message: message, branchDeleted: deleted))
        } catch let error as MaintenanceError {
            return .failure(error)
        } catch {
            return .failure(.inspectionFailed(error.localizedDescription))
        }
    }

    /// `git branch -d` first. Squash merges leave a branch Git calls unmerged; when GitHub
    /// confirmed a merged PR with exactly this head, the branch is deleted only while it still
    /// points at that commit, which GitHub keeps with the pull request.
    func deleteBranchSafely(_ branch: String, head: String, mainCheckout: String, mergedHeadVerified: Bool) -> Result<Void, MaintenanceError> {
        do {
            let entries = try git.worktreeList(of: mainCheckout)
            if entries.contains(where: { $0.branch == branch }) { return .failure(.changedSinceInspection("it is checked out in a worktree")) }
            let result = try run(git.deleteBranchCommand(branch, mainCheckout: mainCheckout))
            if result.succeeded { return .success(()) }
            guard mergedHeadVerified else { return .failure(.gitFailed(result.error.trimmingCharacters(in: .whitespacesAndNewlines))) }
            let verified = try run(git.deleteVerifiedBranchCommand(branch, head: head, mainCheckout: mainCheckout))
            guard verified.succeeded else { return .failure(.gitFailed(verified.error.trimmingCharacters(in: .whitespacesAndNewlines))) }
            return .success(())
        } catch let error as MaintenanceError {
            return .failure(error)
        } catch {
            return .failure(.inspectionFailed(error.localizedDescription))
        }
    }

    /// Deletes an approved branch after checking it again.
    public func deleteBranch(_ candidate: StaleBranchCandidate) -> Result<String, MaintenanceError> {
        pullRequestCache.removeAll()
        githubFailure = nil
        var plan = StaleWorktreePlan(createdAt: now)
        do {
            let entries = try git.worktreeList(of: candidate.mainCheckout)
            inspectBranches(candidate.mainCheckout, checkedOut: Set(entries.compactMap(\.branch)), plan: &plan)
        } catch {
            return .failure(.inspectionFailed(error.localizedDescription))
        }
        guard let fresh = plan.branches.first(where: { $0.branch == candidate.branch }), fresh.head == candidate.head else {
            let reason = (plan.protected + plan.skipped).first { $0.path.hasSuffix(" branch \(candidate.branch)") }?.reason
            return .failure(.changedSinceInspection("branch \(candidate.branch) (\(githubFailure ?? reason ?? "it changed or is no longer stale"))"))
        }
        switch deleteBranchSafely(fresh.branch, head: fresh.head, mainCheckout: fresh.mainCheckout, mergedHeadVerified: fresh.mergedHeadVerified) {
        case .success: return .success("Deleted branch \(fresh.branch) in \(fresh.mainCheckout).")
        case .failure(let error): return .failure(error)
        }
    }

    /// Runs `git worktree prune` for one repository when every missing worktree it lists is one
    /// that was approved and is still missing.
    public func prune(mainCheckout: String, approved: [PrunableWorktree]) -> Result<String, MaintenanceError> {
        do {
            let entries = try git.worktreeList(of: mainCheckout).dropFirst().filter(\.isPrunable)
            let approvedPaths = Set(approved.map { MaintenancePath.resolved($0.path) })
            for entry in entries {
                guard approvedPaths.contains(MaintenancePath.resolved(entry.path)), !entry.isLocked,
                      MaintenancePath.protectedReason(entry.path, home: home) == nil else {
                    return .failure(.changedSinceInspection("\(entry.path) (another missing worktree appeared; preview again)"))
                }
            }
            for item in approved where fileManager.fileExists(atPath: item.path) {
                return .failure(.changedSinceInspection("\(item.path) (its folder exists again)"))
            }
            let result = try run(git.pruneWorktreesCommand(mainCheckout: mainCheckout))
            guard result.succeeded else { return .failure(.gitFailed(result.error.trimmingCharacters(in: .whitespacesAndNewlines))) }
            let remaining = try git.worktreeList(of: mainCheckout).filter(\.isPrunable).count
            guard remaining == 0 else { return .failure(.gitFailed("\(remaining) missing worktree(s) remain after git worktree prune")) }
            return .success("Pruned \(entries.count) missing worktree(s) from \(mainCheckout).")
        } catch let error as MaintenanceError {
            return .failure(error)
        } catch {
            return .failure(.inspectionFailed(error.localizedDescription))
        }
    }
}

// MARK: - Audit record

public struct StaleWorktreeAuditRecord: Encodable {
    public let timestamp: Date
    public let task: String
    public let path: String
    public let branch: String?
    public let reasons: [String]
    public let result: String

    public init(timestamp: Date, task: String, path: String, branch: String?, reasons: [String], result: String) {
        self.timestamp = timestamp
        self.task = task
        self.path = path
        self.branch = branch
        self.reasons = reasons
        self.result = result
    }
}
