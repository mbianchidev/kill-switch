import Darwin
import Foundation

public struct InferenceLogError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Reads complete new lines from a growing log without holding it open.
public struct InferenceLogTail: Sendable {
    public let file: InferenceLogFile
    /// The most that is read at once: recent history at first, then new output.
    private let limit: Int
    private var offset: Int64?
    private var partial = Data()
    /// The read starts inside a line, so text up to the next line break is incomplete.
    private var skipsPartialLine = false

    public init(file: InferenceLogFile, limit: Int = 1_048_576) {
        self.file = file
        self.limit = max(1, limit)
    }

    public mutating func readLines() throws -> [String] {
        // Non-blocking, so a path replaced by a pipe cannot stall sampling.
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw InferenceLogError(message: "The server's log could not be opened: \(String(cString: strerror(errno))).")
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              UInt64(UInt32(bitPattern: status.st_dev)) == file.device, status.st_ino == file.inode else {
            throw InferenceLogError(message: "The server's log was moved or replaced while the server kept writing to it.")
        }

        if let offset, status.st_size < offset {
            self.offset = 0
            partial.removeAll()
            skipsPartialLine = false
        }
        var start = offset ?? 0
        if status.st_size - start > Int64(limit) {
            start = status.st_size - Int64(limit)
            partial.removeAll()
            skipsPartialLine = true
        }
        var data = Data(count: Int(status.st_size - start))
        let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, start) }
        guard count >= 0 else {
            throw InferenceLogError(message: "The server's log could not be read: \(String(cString: strerror(errno))).")
        }
        offset = start + Int64(count)
        partial.append(data.prefix(count))

        guard let end = partial.lastIndex(of: 0x0A) else {
            if partial.count > limit {
                partial.removeAll()
                skipsPartialLine = true
            }
            return []
        }
        var lines = partial[..<end].split(separator: 0x0A, omittingEmptySubsequences: false)
        if skipsPartialLine {
            lines.removeFirst()
            skipsPartialLine = false
        }
        let result = lines.map { String(decoding: $0, as: UTF8.self) }
        partial = Data(partial[(end + 1)...])
        return result
    }
}
