import Darwin
import DevCleanupCore
import Foundation
import SystemMetricsCore

public enum InferenceEngine: String, Sendable {
    case ds4 = "ds4"
    case llamaCpp = "llama.cpp"
    case other = "Other"
}

/// What a command line says about the model it runs.
public struct InferenceCommand: Equatable, Sendable {
    public let engine: InferenceEngine
    /// A model file, or a repository name such as `owner/model-GGUF`.
    public let model: String?
    public let exposesMetrics: Bool

    private static let ds4Names: Set<String> = ["ds4", "ds4-server", "ds4-agent"]
    private static let llamaNames: Set<String> = ["llama-server", "llama-cli", "llama-completion"]
    private static let llamaCommands: Set<String> = ["serve", "server", "cli", "completion"]

    /// Nil unless the arguments belong to a known runtime or load a `.gguf` with a model option.
    public init?(arguments: [String]) {
        guard let executable = arguments.first else { return nil }
        let name = (executable as NSString).lastPathComponent
        let files = Self.options(["-m", "--model"], in: arguments)
        // `python -m module --model file.gguf` also uses `-m`.
        let file = files.first { $0.lowercased().hasSuffix(".gguf") } ?? files.first
        if Self.ds4Names.contains(name) {
            engine = .ds4
        } else if Self.llamaNames.contains(name)
                    || (name == "llama" && arguments.count > 1 && Self.llamaCommands.contains(arguments[1])) {
            engine = .llamaCpp
        } else if let file, file.lowercased().hasSuffix(".gguf") {
            engine = .other
        } else {
            return nil
        }
        model = file ?? Self.options(["-hf", "-hfr", "--hf-repo"], in: arguments).first
        exposesMetrics = engine == .llamaCpp && arguments.contains("--metrics")
    }

    private static func options(_ names: Set<String>, in arguments: [String]) -> [String] {
        arguments.enumerated().dropFirst().compactMap { index, argument in
            if names.contains(argument) { return index + 1 < arguments.count ? arguments[index + 1] : nil }
            let parts = argument.split(separator: "=", maxSplits: 1)
            return parts.count == 2 && names.contains(String(parts[0])) ? String(parts[1]) : nil
        }
    }
}

public struct InferenceLogFile: Hashable, Sendable {
    public let path: String
    public let device: UInt64
    public let inode: UInt64

    public init(path: String, device: UInt64, inode: UInt64) {
        self.path = path
        self.device = device
        self.inode = inode
    }
}

public struct InferenceListener: Hashable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// Open files and sockets that matter for one inference process.
public struct InferenceDescriptors: Equatable, Sendable {
    public var log: InferenceLogFile?
    public var listener: InferenceListener?
    public var modelPath: String?

    public init(log: InferenceLogFile? = nil, listener: InferenceListener? = nil, modelPath: String? = nil) {
        self.log = log
        self.listener = listener
        self.modelPath = modelPath
    }
}

public struct InferenceProcess: Equatable, Sendable {
    public let identity: ActivityProcessIdentity
    public let name: String
    public let command: InferenceCommand
    public let descriptors: InferenceDescriptors

    public init(
        identity: ActivityProcessIdentity, name: String, command: InferenceCommand, descriptors: InferenceDescriptors
    ) {
        self.identity = identity
        self.name = name
        self.command = command
        self.descriptors = descriptors
    }

    public var modelPath: String? { descriptors.modelPath ?? command.model }

    public var modelName: String {
        guard let model = modelPath else { return "Unknown model" }
        let name = model.hasPrefix("/") || model.lowercased().hasSuffix(".gguf") ? (model as NSString).lastPathComponent : model
        return name.lowercased().hasSuffix(".gguf") ? String(name.dropLast(5)) : name
    }
}

/// Finds this account's inference processes with `sysctl` and `libproc`; it runs no commands.
public final class InferenceProcessFinder {
    private struct Candidate: Hashable {
        let identity: ActivityProcessIdentity
        /// A launcher such as `nohup` becomes the server without changing its process ID or start time.
        let name: String
    }

    private var commands: [Candidate: InferenceCommand?] = [:]

    public init() {}

    public func find() throws -> [InferenceProcess] {
        var known: [Candidate: InferenceCommand?] = [:]
        var processes: [InferenceProcess] = []
        for identity in try ProcessLifetimeReader.snapshot().values {
            guard let name = Self.name(pid: identity.pid) else { continue }
            let candidate = Candidate(identity: identity, name: name)
            let command = commands[candidate]
                ?? ProcessArguments.read(pid: identity.pid).flatMap(InferenceCommand.init(arguments:))
            known[candidate] = .some(command)
            guard let command else { continue }
            processes.append(InferenceProcess(
                identity: identity, name: name, command: command, descriptors: Self.descriptors(pid: identity.pid)
            ))
        }
        commands = known
        return processes.sorted { $0.identity.startTime < $1.identity.startTime }
    }

    private static func name(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Standard error wins over standard output, then any other file open for writing that is named `.log`.
    public static func descriptors(pid: Int32) -> InferenceDescriptors {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return InferenceDescriptors() }
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &entries, Int32(entries.count * stride))
        guard used > 0 else { return InferenceDescriptors() }

        var result = InferenceDescriptors()
        var logPriority = Int.max
        for entry in entries.prefix(Int(used) / stride) {
            if entry.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                if result.listener == nil { result.listener = listener(pid: pid, descriptor: entry.proc_fd) }
            } else if entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                guard let file = file(pid: pid, descriptor: entry.proc_fd) else { continue }
                if file.log.path.lowercased().hasSuffix(".gguf") {
                    result.modelPath = result.modelPath ?? file.log.path
                }
                let priority: Int
                switch entry.proc_fd {
                case STDERR_FILENO: priority = 0
                case STDOUT_FILENO: priority = 1
                default: priority = file.log.path.hasSuffix(".log") ? 2 : Int.max
                }
                if file.isWritable, priority < logPriority {
                    logPriority = priority
                    result.log = file.log
                }
            }
        }
        return result
    }

    private static func file(pid: Int32, descriptor: Int32) -> (log: InferenceLogFile, isWritable: Bool)? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        let status = info.pvip.vip_vi.vi_stat
        guard status.vst_mode & S_IFMT == S_IFREG else { return nil }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard !path.isEmpty else { return nil }
        return (
            InferenceLogFile(path: path, device: UInt64(status.vst_dev), inode: status.vst_ino),
            info.pfi.fi_openflags & UInt32(FWRITE) != 0
        )
    }

    private static func listener(pid: Int32, descriptor: Int32) -> InferenceListener? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size,
              info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return nil }
        let tcp = info.psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { return nil }
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var local = tcp.tcpsi_ini.insi_laddr
        let isIPv4 = tcp.tcpsi_ini.insi_vflag & UInt8(INI_IPV4) != 0
        let converted = isIPv4
            ? inet_ntop(AF_INET, &local.ina_46.i46a_addr4, &text, socklen_t(text.count))
            : inet_ntop(AF_INET6, &local.ina_6, &text, socklen_t(text.count))
        guard port > 0, converted != nil else { return nil }
        return InferenceListener(host: String(cString: text), port: port)
    }
}
