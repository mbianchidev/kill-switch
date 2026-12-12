import Foundation

public enum MaintenanceCLICommand: Equatable, Sendable {
    /// Read-only preview of stale worktrees with the saved settings.
    case listWorktrees
    case removeWorktree(path: String, deleteBranch: Bool)
    case pruneWorktrees(repository: String)
}

public enum MaintenanceCLIParseError: LocalizedError, Equatable {
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        }
    }
}

public enum MaintenanceCLIParser {
    public static let usage = "Usage: killswitchctl maintenance worktrees --json; "
        + "killswitchctl maintenance worktrees remove --path <worktree> --yes [--keep-branch] --json; "
        + "killswitchctl maintenance worktrees prune --repository <main checkout> --yes --json."

    public static func parse(_ arguments: [String]) throws -> MaintenanceCLICommand {
        guard arguments.count >= 2, arguments[0] == "maintenance", arguments[1] == "worktrees" else {
            throw invalid("Expected a maintenance worktrees command.")
        }
        var rest = Array(arguments.dropFirst(2))
        let action = rest.first.flatMap { $0.hasPrefix("--") ? nil : $0 }
        if action != nil { rest.removeFirst() }
        var options: [String: String] = [:]
        var flags = Set<String>()
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if ["--json", "--yes", "--keep-branch"].contains(argument) {
                guard flags.insert(argument).inserted else { throw invalid("Duplicate \(argument) flag.") }
            } else if ["--path", "--repository"].contains(argument) {
                guard options[argument] == nil else { throw invalid("Duplicate \(argument) option.") }
                index += 1
                guard index < rest.count, !rest[index].isEmpty else { throw invalid("\(argument) requires a value.") }
                options[argument] = rest[index]
            } else {
                throw invalid("Unknown option '\(argument)'.")
            }
            index += 1
        }
        guard flags.contains("--json") else { throw invalid("Missing required --json flag.") }
        switch action {
        case nil:
            guard flags == ["--json"], options.isEmpty else { throw invalid("Listing takes only --json.") }
            return .listWorktrees
        case "remove":
            guard let path = options["--path"], options.count == 1 else { throw invalid("remove requires --path and no other option.") }
            guard flags.contains("--yes") else { throw invalid("remove changes your disk; confirm with --yes.") }
            return .removeWorktree(path: path, deleteBranch: !flags.contains("--keep-branch"))
        case "prune":
            guard let repository = options["--repository"], options.count == 1, !flags.contains("--keep-branch") else {
                throw invalid("prune requires --repository and no other option.")
            }
            guard flags.contains("--yes") else { throw invalid("prune changes Git metadata; confirm with --yes.") }
            return .pruneWorktrees(repository: repository)
        default:
            throw invalid("Unknown maintenance worktrees action '\(action ?? "")'.")
        }
    }

    private static func invalid(_ message: String) -> MaintenanceCLIParseError {
        .invalidArguments("\(message) \(usage)")
    }
}
