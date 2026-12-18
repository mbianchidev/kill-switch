import Foundation
import InferenceCore
import SwiftUI
import os

/// Samples local inference servers while the Local models page is visible. Logs keep earlier
/// requests, so nothing needs to run in the background.
@MainActor
final class InferenceMonitor: ObservableObject {
    static let shared = InferenceMonitor()
    static let interval: TimeInterval = 2

    @Published private(set) var servers: [InferenceServer] = []
    @Published private(set) var updatedAt: Date?
    @Published private(set) var errorMessage: String?
    private var clients: Set<UUID> = []
    private var timer: DispatchSourceTimer?
    private var isCollecting = false
    private let worker: Worker
    private let logger = Logger(subsystem: "com.killswitch.app", category: "inference")

    /// Confines the collector's log positions to one serial queue.
    private final class Worker: @unchecked Sendable {
        private let queue = DispatchQueue(label: "killswitch.inference", qos: .utility, autoreleaseFrequency: .workItem)
        private let collector: InferenceCollector

        init(collector: InferenceCollector) { self.collector = collector }

        func collect(_ completion: @escaping @Sendable (Result<[InferenceServer], Error>) -> Void) {
            queue.async { completion(Result { try self.collector.collect() }) }
        }
    }

    init(collector: InferenceCollector = InferenceCollector()) {
        worker = Worker(collector: collector)
    }

    func setActive(_ active: Bool, client: UUID) {
        if active { clients.insert(client) } else { clients.remove(client) }
        if clients.isEmpty {
            timer?.cancel()
            timer = nil
        } else if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            timer.resume()
            self.timer = timer
        }
    }

    private func refresh() {
        guard !isCollecting else { return }
        isCollecting = true
        worker.collect { [weak self] result in
            DispatchQueue.main.async { self?.finish(result) }
        }
    }

    private func finish(_ result: Result<[InferenceServer], Error>) {
        isCollecting = false
        // Results that arrive after the page was hidden are still valid measurements.
        switch result {
        case .success(let servers):
            for server in servers {
                let previous = self.servers.first { $0.id == server.id }?.error
                if let error = server.error, error != previous {
                    logger.error("Inference server \(server.process.identity.pid): \(error)")
                }
            }
            self.servers = servers
            updatedAt = Date()
            errorMessage = nil
        case .failure(let error):
            if errorMessage != error.localizedDescription { logger.error("Inference discovery: \(error.localizedDescription)") }
            errorMessage = error.localizedDescription
        }
    }

#if KILLSWITCH_PERFORMANCE_PROBE
    var performanceIsSampling: Bool { timer != nil }

    /// Publishes fictional servers in memory only; no process or log is read.
    func publishPerformanceFixture(now: Date = Date()) {
        servers = InferenceFixture.servers(now: now)
        updatedAt = now
    }
#endif
}

private struct InferenceSampling: ViewModifier {
    let monitor: InferenceMonitor
    @State private var client = UUID()
    @Environment(\.isKillSwitchWindowVisible) private var windowVisible
    @Environment(\.isKillSwitchPageVisible) private var pageVisible
    @Environment(\.allowsLiveOperations) private var allowsOperations

    private var active: Bool { windowVisible && pageVisible && allowsOperations }

    func body(content: Content) -> some View {
        content
            .onAppear { monitor.setActive(active, client: client) }
            .onChange(of: active) { monitor.setActive($0, client: client) }
            .onDisappear { monitor.setActive(false, client: client) }
    }
}

extension View {
    func inferenceSampling(_ monitor: InferenceMonitor) -> some View {
        modifier(InferenceSampling(monitor: monitor))
    }
}

#if KILLSWITCH_PERFORMANCE_PROBE
private enum InferenceFixture {
    static func servers(now: Date) -> [InferenceServer] {
        guard let logged = InferenceCommand(arguments: ["ds4-server", "-m", "/synthetic/Synthetic-Flash-IQ2.gguf"]),
              let silent = InferenceCommand(arguments: ["llama-cli", "-m", "/synthetic/Synthetic-Tiny-Q4.gguf"]) else { return [] }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMdd HH:mm:ss"
        let parser = InferenceLogParser(now: now)
        var transcript = InferenceTranscript()
        func log(_ secondsAgo: Double, _ text: String) {
            let line = "\(formatter.string(from: now.addingTimeInterval(-secondsAgo))) ds4-server: chat \(text)"
            if let entry = parser.parse(line) { transcript.apply(entry, observedAt: nil) }
        }
        for request in 0..<8 {
            let prompt = 400 + request * 350
            let start = Double(8 - request) * 380
            log(start, "ctx=0..\(prompt):\(prompt) prompt start")
            log(start - 5, "ctx=0..\(prompt):\(prompt) prompt done \(5 + request).000s")
            let steps = request == 7 ? 12 : 60
            var elapsed = 0.0
            for step in 1...steps {
                let rate = 21 + 3 * sin(Double(step + request * 7) / 6)
                elapsed += 50 / rate
                let ago = request == 7 ? Double(steps - step) * 2.4 : start - 5 - elapsed
                log(ago, "ctx=\(prompt + step * 50 - 50)..\(prompt + step * 50):50 gen=\(step * 50) decoding "
                    + String(format: "chunk=%.2f t/s avg=%.2f t/s %.3fs", rate, Double(step * 50) / elapsed, elapsed))
            }
            if request < 7 {
                log(start - 5 - elapsed, "ctx=0..\(prompt):\(prompt) gen=\(steps * 50) finish=stop \(String(format: "%.3f", elapsed + 5))s")
            }
        }
        func process(_ pid: Int32, _ name: String, _ command: InferenceCommand, _ port: UInt16?) -> InferenceProcess {
            InferenceProcess(
                identity: .init(bootSession: "synthetic", pid: pid, startTime: 1), name: name, command: command,
                descriptors: InferenceDescriptors(listener: port.map { InferenceListener(host: "127.0.0.1", port: $0) })
            )
        }
        return [
            InferenceServer(
                process: process(100_001, "ds4-server", logged, 8_080), source: .log(path: "/synthetic/logs/ds4-server.log"),
                activity: .generating, currentRate: transcript.currentRate(now: now), transcript: transcript
            ),
            InferenceServer(
                process: process(100_002, "llama-cli", silent, nil),
                source: .unavailable(reason: "This process reports its speed only in its own terminal. Start it with --metrics, or send its output to a file."),
                activity: .unknown, currentRate: nil, transcript: InferenceTranscript()
            )
        ]
    }
}
#endif
