import Foundation
import MaintenanceCore

/// `killswitchctl maintenance worktrees …`: the Stale worktrees card without the GUI, using the
/// saved maintenance settings. Removal and pruning require `--yes` and recheck like the GUI.
enum MaintenanceCLI {
    private struct Finding: Encodable {
        let path: String
        let reason: String
    }

    private struct Worktree: Encodable {
        let path: String
        let repository: String
        let branch: String?
        let head: String
        let reasons: [String]
        let pullRequest: Int?
        let lastChanged: Date
    }

    private struct Missing: Encodable {
        let path: String
        let repository: String
    }

    private struct Branch: Encodable {
        let branch: String
        let repository: String
        let deletedUpstream: String
    }

    private struct ListResponse: Encodable {
        let version: String
        let complete: Bool
        let repositories: [String]
        let worktrees: [Worktree]
        let missingWorktrees: [Missing]
        let goneBranches: [Branch]
        let protected: [Finding]
        let skipped: [Finding]
        let errors: [String]
    }

    private struct ActionResponse: Encodable {
        let version: String
        let message: String
        let branchDeleted: Bool?
    }

    struct Failure: Error {
        let code: String
        let message: String
        let status: Int32
    }

    static func run(arguments: [String]) -> Int32 {
        do {
            try perform(arguments: arguments)
            return 0
        } catch let failure as Failure {
            KillSwitchCLI.writeError(code: failure.code, message: failure.message)
            return failure.status
        } catch {
            KillSwitchCLI.writeError(code: "runtime_failure", message: error.localizedDescription)
            return 1
        }
    }

    private static func write<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        FileHandle.standardOutput.write(try encoder.encode(value))
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    private static func perform(arguments: [String]) throws {
        let command: MaintenanceCLICommand
        do {
            command = try MaintenanceCLIParser.parse(arguments)
        } catch {
            throw Failure(code: "invalid_arguments", message: error.localizedDescription, status: 2)
        }
        let loaded = MaintenanceSettingsStore().load()
        if let warning = loaded.warning { fputs("\(warning)\n", stderr) }
        let settings = loaded.settings
        let planner = StaleWorktreePlanner(settings: settings)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let auditURL = MaintenanceAuditLog.defaultURL(home: home)
        switch command {
        case .listWorktrees:
            let plan = planner.plan()
            try write(ListResponse(
                version: AppVersion.current, complete: plan.isComplete, repositories: plan.repositories,
                worktrees: plan.worktrees.map {
                    Worktree(path: $0.path, repository: $0.mainCheckout, branch: $0.branch, head: $0.head,
                             reasons: $0.reasons.map(\.title), pullRequest: $0.pullRequest, lastChanged: $0.lastUsed)
                },
                missingWorktrees: plan.prunable.map { Missing(path: $0.path, repository: $0.mainCheckout) },
                goneBranches: plan.branches.map { Branch(branch: $0.branch, repository: $0.mainCheckout, deletedUpstream: $0.upstream) },
                protected: plan.protected.map { Finding(path: $0.path, reason: $0.reason) },
                skipped: plan.skipped.map { Finding(path: $0.path, reason: $0.reason) },
                errors: plan.errors
            ))
        case let .removeWorktree(path, deleteBranch):
            let plan = planner.plan()
            let target = MaintenancePath.resolved(MaintenancePath.expand(path, home: home))
            guard let candidate = plan.worktrees.first(where: { MaintenancePath.resolved($0.path) == target }) else {
                let reason = (plan.protected + plan.skipped).first { MaintenancePath.resolved($0.path) == target }?.reason
                    ?? (plan.isComplete ? "it is not a stale worktree under the maintenance roots" : plan.errors.joined(separator: " "))
                throw Failure(code: "not_eligible", message: "\(target) was kept: \(reason)", status: 1)
            }
            let outcome = planner.removeWorktree(candidate, deleteBranch: deleteBranch)
            let result: String
            switch outcome {
            case .success(let removal): result = removal.message
            case .failure(let error): result = "kept: \(error.localizedDescription)"
            }
            audit(StaleWorktreeAuditRecord(timestamp: Date(), task: "stale-worktree-removal-cli", path: candidate.path, branch: candidate.branch,
                                           reasons: candidate.reasons.map(\.title), result: result), to: auditURL)
            switch outcome {
            case .success(let removal):
                try write(ActionResponse(version: AppVersion.current, message: removal.message, branchDeleted: removal.branchDeleted))
            case .failure(let error):
                throw Failure(code: "kept", message: error.localizedDescription, status: 1)
            }
        case .pruneWorktrees(let repository):
            let plan = planner.plan()
            let main = MaintenancePath.resolved(MaintenancePath.expand(repository, home: home))
            let approved = plan.prunable.filter { $0.mainCheckout == main }
            guard !approved.isEmpty else {
                throw Failure(code: "not_eligible", message: "\(main) has no missing worktrees that can be pruned.", status: 1)
            }
            let outcome = planner.prune(mainCheckout: main, approved: approved)
            let result: String
            switch outcome {
            case .success(let text): result = text
            case .failure(let error): result = "kept: \(error.localizedDescription)"
            }
            audit(StaleWorktreeAuditRecord(timestamp: Date(), task: "missing-worktree-prune-cli", path: main, branch: nil,
                                           reasons: approved.map(\.path), result: result), to: auditURL)
            switch outcome {
            case .success(let text): try write(ActionResponse(version: AppVersion.current, message: text, branchDeleted: nil))
            case .failure(let error): throw Failure(code: "kept", message: error.localizedDescription, status: 1)
            }
        }
    }

    private static func audit(_ record: StaleWorktreeAuditRecord, to url: URL) {
        do {
            try MaintenanceAuditLog(url: url).append(record)
        } catch {
            fputs("The audit record could not be written: \(error.localizedDescription)\n", stderr)
        }
    }
}
