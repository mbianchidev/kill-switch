import Darwin
import Foundation
import InferenceCore
import SystemMetricsCore
import TableQueryCore

@main
struct InferenceCoreChecks {
    private static var failures: [String] = []
    private static var count = 0
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()
    /// 2030-03-02 12:00:00 UTC
    private static let now = Date(timeIntervalSince1970: 1_898_683_200)

    static func main() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("InferenceCoreChecks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        checkCommands()
        checkDS4()
        checkLlama()
        checkTranscriptBounds()
        checkMetrics()
        checkTable()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try checkTail(root: root)
            try checkCollector(root: root)
            try checkDescriptors(root: root)
        } catch { check(false, "file fixture: \(error.localizedDescription)") }
        if failures.isEmpty {
            print("InferenceCoreChecks: \(count) checks passed")
        } else {
            failures.forEach { fputs("FAIL: \($0)\n", stderr) }
            fputs("InferenceCoreChecks: \(failures.count) of \(count) checks failed\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func check(_ value: Bool, _ message: String) {
        count += 1
        if !value { failures.append(message) }
    }

    private static func close(_ value: Double?, _ expected: Double) -> Bool {
        value.map { abs($0 - expected) < 0.01 } ?? false
    }

    private static func transcript(_ text: String, observedAt: Date? = nil) -> InferenceTranscript {
        let parser = InferenceLogParser(now: now, calendar: calendar)
        var transcript = InferenceTranscript()
        for line in text.split(separator: "\n") {
            if let entry = parser.parse(String(line)) { transcript.apply(entry, observedAt: observedAt) }
        }
        return transcript
    }

    private static func checkCommands() {
        func command(_ arguments: String...) -> InferenceCommand? { InferenceCommand(arguments: arguments) }
        let ds4 = command("./ds4-server", "-m", "/synthetic/model.gguf", "--port", "1")
        check(ds4?.engine == .ds4 && ds4?.model == "/synthetic/model.gguf" && ds4?.exposesMetrics == false, "recognizes ds4-server")
        let llama = command("/opt/synthetic/llama-server", "--model=/synthetic/a.gguf", "--metrics")
        check(llama?.engine == .llamaCpp && llama?.model == "/synthetic/a.gguf" && llama?.exposesMetrics == true, "recognizes llama-server and --metrics")
        check(command("llama", "serve", "-hf", "synthetic/tiny-GGUF")?.model == "synthetic/tiny-GGUF", "recognizes the unified llama command")
        check(command("python3", "-m", "server", "--model", "/synthetic/b.GGUF")?.engine == .other, "recognizes other runtimes that load a gguf")
        check(command("tail", "-f", "/synthetic/model.gguf") == nil && command("curl", "-m", "5", "https://example.com/x.gguf") == nil
              && command("llama-quantize", "a.gguf", "b.gguf") == nil && command("llama", "download") == nil
              && InferenceCommand(arguments: []) == nil, "ignores tools that do not run a model")
    }

    private static let ds4Log = """
    ds4: Metal device Synthetic
    0301 10:00:00 ds4-server: listening on http://127.0.0.1:1
    0301 10:00:01 ds4-server: chat ctx=10..54:44 TOOLS prompt start
    0301 10:00:03 ds4-server: chat ctx=10..54:44 TOOLS prefill chunk 22/44 (50.0%) chunk=12.00 t/s avg=11.00 t/s 2.000s
    0301 10:00:05 ds4-server: chat ctx=10..54:44 TOOLS prompt done 4.000s
    0301 10:00:07 ds4-server: chat ctx=54..104:50 gen=50 TOOLS THINKING decoding chunk=25.00 t/s avg=25.00 t/s 2.000s
    0301 10:00:12 ds4-server: chat ctx=104..154:50 gen=100 decoding chunk=10.00 t/s avg=14.29 t/s 7.000s
    """

    private static func checkDS4() {
        let running = transcript(ds4Log)
        let active = running.requests.first
        check(running.requests.count == 1 && active?.phase == .generating, "ds4 progress lines belong to one running request")
        check(active?.promptTokens == 54 && active?.cachedTokens == 10 && active?.processedTokens == 44 && close(active?.promptRate, 11),
              "ds4 prompt speed excludes cached tokens")
        check(running.readings.map(\.tokensPerSecond) == [25, 10], "each ds4 decoding line is one reading of its interval")
        check(running.readings.first?.date == Date(timeIntervalSince1970: 1_898_589_607), "ds4 timestamps use the current year")
        let latest = Date(timeIntervalSince1970: 1_898_589_612)
        check(running.currentRate(now: latest) == 10, "the current speed is the newest interval, not the average")
        check(running.currentRate(now: latest.addingTimeInterval(61)) == nil, "a silent server has no current speed")

        let finished = transcript(ds4Log + "\n0301 10:00:12 ds4-server: chat ctx=10..54:44 gen=100 TOOLS finish=tool_calls 11.500s")
        let request = finished.requests.first
        check(finished.requests.count == 1 && request?.phase == .finished && request?.finishReason == "tool_calls"
              && request?.duration == 11.5 && request?.generatedTokens == 100 && close(request?.generationRate, 14.29), "a ds4 finish closes its request")
        check(finished.currentRate(now: latest) == nil && close(finished.averageGenerationRate, 100.0 / 7), "finished requests count toward the average only")

        let failed = transcript("0301 10:00:12 ds4-server: completion ctx=0..8:8 gen=3 finish=error error=\"synthetic gen=9 failure\" 1.000s")
        check(failed.requests.first?.finishReason == "error" && failed.requests.first?.generatedTokens == 3, "a finish without earlier lines is still a request")
        check(transcript("0301 10:00:12 ds4-server: chat ctx=0..8:8 invalid tool call returned as assistant text finish=stop [text_snippet: gen=5 decoding]").requests.isEmpty
              && transcript("ds4-server: thinking not closed\n0301 10:00:12 ds4-server: chat ctx=broken gen=5 finish=stop 1.000s").requests.isEmpty,
              "quoted text and malformed lines are ignored")
        check(transcript(ds4Log + "\n0301 11:00:00 ds4-server: listening on http://127.0.0.1:1").requests.first?.phase == .interrupted,
              "a restart interrupts unfinished requests")

        let parallel = transcript("""
        0301 10:00:07 ds4-server: chat ctx=100..150:50 gen=50 decoding chunk=20.00 t/s avg=20.00 t/s 2.500s
        0301 10:00:08 ds4-server: chat ctx=30..80:50 gen=50 decoding chunk=15.00 t/s avg=15.00 t/s 3.333s
        """)
        check(parallel.requests.count == 2 && parallel.currentRate(now: latest) == 35, "simultaneous requests stay separate and their speeds add up")
        let december = InferenceLogParser(now: now, calendar: calendar).parse("1231 23:59:59 ds4-server: chat ctx=0..8:8 prompt start")
        check(december?.date.map { calendar.component(.year, from: $0) } == 2029, "a future ds4 date belongs to last year")
    }

    private static let llamaLog = """
    0.01.000.000 I srv  server_on_li: listening on http://127.0.0.1:1
    0.02.000.000 I slot launch_slot_: id  0 | task 7 | processing task, is_child = 0
    0.02.500.000 I slot print_timing: id  0 | task 7 | prompt processing, n_tokens =    512, progress = 0.50, t =   1.00 s / 512.00 tokens per second
    0.05.000.000 I slot print_timing: id  0 | task 7 | n_gen =     90, tg =  30.00 t/s, tg_3s =  28.00 t/s
    """

    private static func checkLlama() {
        let running = transcript(llamaLog, observedAt: now)
        check(running.requests.count == 1 && running.requests.first?.phase == .generating && running.currentRate(now: now) == 28
              && running.requests.first?.promptRate == 512, "llama.cpp live lines give the three-second speed")
        let done = """
        slot print_timing: id  0 | task 7 | prompt eval time =    2000.00 ms /  1024 tokens (    1.95 ms per token,   512.00 tokens per second)
        slot print_timing: id  0 | task 7 |        eval time =    4000.00 ms /   120 tokens (   33.33 ms per token,    30.00 tokens per second)
        slot print_timing: id  0 | task 7 |       total time =    6000.00 ms /  1144 tokens
        slot      release: id  0 | task 7 | stop processing: n_tokens = 1143, truncated = 0
        """
        let finished = transcript(llamaLog + "\n" + done, observedAt: now)
        let request = finished.requests.first
        check(finished.requests.count == 1 && request?.phase == .finished && request?.generatedTokens == 120 && request?.generationRate == 30
              && request?.processedTokens == 1_024 && request?.duration == 6 && request?.generationSeconds == 4, "llama.cpp closing timings complete the request once")
        check(finished.readings.count == 1, "closing averages do not repeat a request's live readings")

        let older = transcript(done)
        check(older.requests.count == 1 && older.requests.first?.startedAt == nil && older.readings.isEmpty,
              "undated lines from before monitoring are kept without an invented time")
        let short = transcript("llama_perf_context_print:        eval time =       0.00 ms /     1 runs   (    0.00 ms per token,      inf tokens per second)", observedAt: now)
        check(short.requests.first?.generatedTokens == 1 && short.requests.first?.generationRate == nil && short.readings.isEmpty,
              "an infinite speed is unavailable, not a value")
        check(transcript(llamaLog + "\nsrv  cancel_tasks: cancel task, id_task = 7", observedAt: now).requests.first?.finishReason == "cancelled",
              "cancelled llama.cpp tasks finish")
        check(transcript("the user asked about tokens per second and eval time", observedAt: now).requests.isEmpty, "ordinary text is ignored")
    }

    private static func checkTranscriptBounds() {
        let parser = InferenceLogParser(now: now, calendar: calendar)
        var transcript = InferenceTranscript()
        for index in 0..<(InferenceTranscript.maximumReadings + 50) {
            let line = "0301 10:00:07 ds4-server: chat ctx=0..\(index + 1):1 gen=1 decoding chunk=20.00 t/s avg=20.00 t/s 0.050s"
            if let entry = parser.parse(line) { transcript.apply(entry, observedAt: nil) }
        }
        check(transcript.requests.count == InferenceTranscript.maximumRequests && transcript.readings.count == InferenceTranscript.maximumReadings
              && Set(transcript.readings.map(\.id)).count == transcript.readings.count, "history is bounded and identifiers stay unique")
    }

    private static func metrics(prompt: Int, generated: Int, seconds: Double, active: Int) -> String {
        """
        # HELP llamacpp:prompt_tokens_total Synthetic
        llamacpp:prompt_tokens_total \(prompt)
        llamacpp:prompt_seconds_total 2
        llamacpp:tokens_predicted_total \(generated)
        llamacpp:tokens_predicted_seconds_total \(seconds)
        llamacpp:requests_processing \(active)
        """
    }

    private static func checkMetrics() {
        let sample = InferenceMetricsSample(prometheus: metrics(prompt: 100, generated: 200, seconds: 10, active: 1))
        check(sample?.generatedTokens == 200 && sample?.generationSeconds == 10 && sample?.activeRequests == 1, "parses llama.cpp counters")
        check(InferenceMetricsSample(prometheus: "llamacpp:tokens_predicted_total nan") == nil, "missing counters are an error, not zero")
        func url(_ host: String) -> String? { InferenceMetricsReader.url(for: InferenceListener(host: host, port: 81))?.absoluteString }
        check(url("127.0.0.1") == "http://127.0.0.1:81/metrics" && url("0.0.0.0") == "http://127.0.0.1:81/metrics"
              && url("::1") == "http://[::1]:81/metrics" && url("192.0.2.1") == nil, "metrics are read only over loopback")
    }

    private static func checkTable() {
        let rows = transcript(ds4Log + "\n0301 10:00:12 ds4-server: chat ctx=0..8:8 gen=3 finish=stop 1.000s").requests
        check(TableQuery(search: "tok/s > 10", fields: InferenceRequestFields.all).filter(rows).count == 1
              && TableQuery(search: "stop", fields: InferenceRequestFields.all).filter(rows).count == 1, "requests can be filtered by speed and result")
    }

    private static func logFile(_ url: URL) throws -> InferenceLogFile {
        var status = stat()
        guard stat(url.path, &status) == 0 else { throw CocoaError(.fileReadUnknown) }
        return InferenceLogFile(path: url.path, device: UInt64(UInt32(bitPattern: status.st_dev)), inode: status.st_ino)
    }

    private static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private static func checkTail(root: URL) throws {
        let url = root.appendingPathComponent("tail.log")
        try Data("one\ntwo\npart".utf8).write(to: url)
        var tail = InferenceLogTail(file: try logFile(url))
        check(try tail.readLines() == ["one", "two"] && tail.readLines().isEmpty, "reads complete lines once")
        try append("ial\n", to: url)
        check(try tail.readLines() == ["partial"], "joins a line written in two parts")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("new\n".utf8))
        try handle.close()
        check(try tail.readLines() == ["new"], "starts over after truncation")

        try Data("0123456789\nabc\ndef\n".utf8).write(to: url)
        var limited = InferenceLogTail(file: try logFile(url), limit: 10)
        check(try limited.readLines() == ["abc", "def"], "a long log is read from the end without its cut line")
        try FileManager.default.removeItem(at: url)
        try Data("replacement\n".utf8).write(to: url)
        try Data().write(to: root.appendingPathComponent("other.log"))
        var replaced = InferenceLogTail(file: InferenceLogFile(path: url.path, device: limited.file.device, inode: 1))
        check((try? replaced.readLines()) == nil, "a different file at the same path is rejected")
        var missing = InferenceLogTail(file: InferenceLogFile(path: root.appendingPathComponent("missing").path, device: 0, inode: 0))
        check((try? missing.readLines()) == nil, "a missing log is an error")
    }

    private static func process(
        _ pid: Int32, _ arguments: [String], log: InferenceLogFile? = nil, listener: InferenceListener? = nil
    ) throws -> InferenceProcess {
        guard let command = InferenceCommand(arguments: arguments) else { throw CocoaError(.featureUnsupported) }
        return InferenceProcess(
            identity: ActivityProcessIdentity(bootSession: "synthetic", pid: pid, startTime: UInt64(pid)), name: arguments[0],
            command: command, descriptors: InferenceDescriptors(log: log, listener: listener)
        )
    }

    private static func checkCollector(root: URL) throws {
        let url = root.appendingPathComponent("server.log")
        try Data((llamaLog + "\n").utf8).write(to: url)
        let logged = try process(10, ["llama-server", "-m", "/synthetic/Tiny-Q4.gguf", "--metrics"], log: try logFile(url),
                                 listener: InferenceListener(host: "127.0.0.1", port: 1))
        let counted = try process(11, ["llama-server", "-hf", "synthetic/tiny-GGUF", "--metrics"],
                                  listener: InferenceListener(host: "127.0.0.1", port: 2))
        let silent = try process(12, ["llama-server", "-m", "a.gguf"])
        check(logged.modelName == "Tiny-Q4" && counted.modelName == "synthetic/tiny-GGUF", "names models by file or repository")

        var processes = [logged, counted, silent]
        var discoveries = 0
        var requested: [URL] = []
        var reply = metrics(prompt: 100, generated: 200, seconds: 10, active: 0)
        let collector = InferenceCollector(find: { discoveries += 1; return processes }, readMetrics: { url in
            requested.append(url)
            guard let sample = InferenceMetricsSample(prometheus: reply) else { throw InferenceFixtureError.unavailable }
            return sample
        })
        var servers = try collector.collect(now: now)
        check(servers.count == 3 && servers[0].activity == .generating && servers[0].currentRate == nil && servers[0].transcript.readings.isEmpty,
              "undated history is not presented as current")
        check(servers[1].activity == .idle && close(servers[1].transcript.averageGenerationRate, 20), "the first metrics sample covers the server's lifetime")
        if case .unavailable(let reason) = servers[2].source {
            check(reason.contains("--metrics") && servers[2].currentRate == nil, "a server without a source explains how to add one")
        } else { check(false, "a terminal-only server must be unavailable") }

        let loading = try process(13, ["llama-server", "-m", "a.gguf", "--metrics"])
        if case .unavailable(let reason)? = try InferenceCollector(find: { [loading] }).collect(now: now).first?.source {
            check(reason.contains("not listening yet"), "a loading server is not told to add a flag it already has")
        } else { check(false, "a loading server has no source yet") }

        try append("slot print_timing: id  0 | task 7 | n_gen =    180, tg =  30.00 t/s, tg_3s =  31.00 t/s\n", to: url)
        reply = metrics(prompt: 110, generated: 260, seconds: 12, active: 1)
        servers = try collector.collect(now: now.addingTimeInterval(2))
        check(servers[0].currentRate == 31 && servers[0].transcript.readings.count == 1, "new lines become current speeds")
        check(servers[1].activity == .busy && servers[1].currentRate == nil && close(servers[1].transcript.requests.last?.generationRate, 30),
              "later metrics samples measure only the work since the previous one")
        check(discoveries == 1 && Set(requested.map(\.port)) == [2], "discovery is throttled and logged servers are not polled over HTTP")

        reply = "synthetic failure"
        processes = [counted]
        servers = try collector.collect(now: now.addingTimeInterval(20))
        check(servers.count == 1 && servers[0].error != nil && servers[0].activity == .unknown && servers[0].transcript.requests.count == 2,
              "exited servers disappear and failures keep earlier history")
    }

    private enum InferenceFixtureError: Error { case unavailable }

    /// Inspects this process, which holds a synthetic model, log, and loopback listener open.
    private static func checkDescriptors(root: URL) throws {
        let model = root.appendingPathComponent("synthetic.gguf")
        let log = root.appendingPathComponent("synthetic.log")
        try Data().write(to: model)
        try Data().write(to: log)
        let reading = try FileHandle(forReadingFrom: model)
        let writing = try FileHandle(forWritingTo: log)
        defer { try? reading.close(); try? writing.close() }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && listen(socket, 1) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        check(ready, "opens a loopback listener fixture")
        let found = InferenceProcessFinder.descriptors(pid: getpid())
        check(found.modelPath?.hasSuffix("/synthetic.gguf") == true, "finds the open model file")
        check(found.listener == InferenceListener(host: "127.0.0.1", port: UInt16(bigEndian: address.sin_port)), "finds the listening address")
        // Checks may themselves run with output redirected to a file, which takes priority over a `.log` file.
        var status = stat()
        if fstat(STDERR_FILENO, &status) == 0, status.st_mode & S_IFMT != S_IFREG,
           fstat(STDOUT_FILENO, &status) == 0, status.st_mode & S_IFMT != S_IFREG {
            let expected = try logFile(log)
            check(found.log?.inode == expected.inode && found.log?.device == expected.device, "finds the open log file")
        }
        check(try InferenceProcessFinder().find().allSatisfy { $0.identity.pid != getpid() }, "the check process is not an inference server")
    }
}
