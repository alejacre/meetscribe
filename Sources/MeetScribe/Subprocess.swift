import Darwin
import Foundation

enum SubprocessError: Error, LocalizedError {
    case nonZeroExit(Int32, stderr: String)
    case timeout(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .nonZeroExit(let code, let stderr):
            return "exit \(code): \(Self.failureDetail(stderr))"
        case .timeout(let t):
            return "timed out after \(Int(t))s"
        }
    }

    /// CLI agents print long startup logs before the line that explains the
    /// failure, so keep the end of stderr and drop informational lines.
    static func failureDetail(_ stderr: String, limit: Int = 500) -> String {
        let lines = stderr
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let significant = lines.filter {
            !$0.hasPrefix("[INFO]") && !$0.hasPrefix("[DEBUG]")
        }
        let text = (significant.isEmpty ? lines : significant).joined(separator: "\n")
        return String(text.suffix(limit))
    }
}

/// Accumulates a pipe's output via readabilityHandler so both stdout and stderr
/// drain concurrently  -  sequential readDataToEndOfFile deadlocks when the child
/// fills the other pipe's 64KB kernel buffer.
private final class PipeBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    private let handle: FileHandle
    private var finished = false
    let done = DispatchGroup()

    init(_ handle: FileHandle) {
        self.handle = handle
        done.enter()
        handle.readabilityHandler = { [self] h in
            let chunk = h.availableData
            if chunk.isEmpty {
                finish()
            } else {
                lock.lock(); data.append(chunk); lock.unlock()
            }
        }
    }

    var contents: Data { lock.lock(); defer { lock.unlock() }; return data }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        handle.readabilityHandler = nil
        lock.unlock()
        try? handle.close()
        done.leave()
    }
}

enum Subprocess {
    /// Writing stdin to a child that already exited raises SIGPIPE, which kills the
    /// whole app; ignore it once so the write surfaces as a catchable error instead.
    static let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

    /// Builds a Process with the widened PATH both `run` and `stream` need.
    /// Apps launched from Finder get a minimal PATH; tools like mlx_whisper
    /// shell out to ffmpeg and need Homebrew/user paths visible.
    static func makeProcess(_ executable: String, _ args: [String],
                            environment: [String: String]? = nil,
                            currentDirectory: URL? = nil) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.currentDirectoryURL = currentDirectory
        var env = environment ?? ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
        env["PATH"] = (extra + [(env["PATH"] ?? "/usr/bin:/bin")]).joined(separator: ":")
        p.environment = env
        return p
    }

    static var restrictedEnvironment: [String: String] {
        var env = [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin",
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8",
        ]
        if let user = ProcessInfo.processInfo.environment["USER"] { env["USER"] = user }
        return env
    }

    static var destinationEnvironment: [String: String] {
        var env = restrictedEnvironment
        for key in ["SSH_AUTH_SOCK", "SSH_AGENT_PID", "GIT_CONFIG_GLOBAL", "GIT_SSH_COMMAND"] {
            if let value = ProcessInfo.processInfo.environment[key] {
                env[key] = value
            }
        }
        return env
    }

    static func signalProcessTree(_ process: Process, _ signal: Int32) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        for descendant in descendantProcessIDs(of: pid).reversed() {
            kill(descendant, signal)
        }
        kill(pid, signal)
    }

    private static func descendantProcessIDs(of root: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var pending = childProcessIDs(of: root)
        while let pid = pending.popLast() {
            guard !result.contains(pid) else { continue }
            result.append(pid)
            pending.append(contentsOf: childProcessIDs(of: pid))
        }
        return result
    }

    /// Asks the kernel instead of running `ps`, which costs a process launch per
    /// call and is not available in restricted environments.
    private static func childProcessIDs(of parent: pid_t) -> [pid_t] {
        var capacity = 64
        while true {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let count = Int(proc_listchildpids(
                parent,
                &buffer,
                Int32(capacity * MemoryLayout<pid_t>.stride)))
            guard count > 0 else { return [] }
            if count < capacity { return buffer.prefix(count).filter { $0 > 0 } }
            capacity *= 2
        }
    }

    @discardableResult
    static func run(_ executable: String, _ args: [String], stdin: String? = nil,
                    timeout: TimeInterval = 1800,
                    environment: [String: String]? = nil,
                    currentDirectory: URL? = nil) throws -> String {
        _ = ignoreSigpipe
        let p = makeProcess(
            executable,
            args,
            environment: environment,
            currentDirectory: currentDirectory)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let outBuf = PipeBuffer(out.fileHandleForReading)
        let errBuf = PipeBuffer(err.fileHandleForReading)
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        let inPipe: Pipe? = stdin != nil ? Pipe() : nil
        if let inPipe { p.standardInput = inPipe }
        try p.run()
        if let inPipe, let stdin {
            // try? on purpose: the child may exit before consuming stdin (EPIPE);
            // the nonZeroExit check below reports the real failure. Off this thread:
            // a child that never reads would block the write before the timeout starts.
            let writer = inPipe.fileHandleForWriting
            let input = Data(stdin.utf8)
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            signalProcessTree(p, SIGTERM)
            if exited.wait(timeout: .now() + 5) == .timedOut {
                signalProcessTree(p, SIGKILL)
                exited.wait()
            }
            throw SubprocessError.timeout(timeout)
        }
        // A child can exit after spawning a descendant that still owns stdout/stderr.
        // Never wait forever for EOF: terminate the remaining process group, allow a
        // short drain, then close the read handles ourselves.
        signalProcessTree(p, SIGTERM)
        if outBuf.done.wait(timeout: .now() + 1) == .timedOut { outBuf.finish() }
        if errBuf.done.wait(timeout: .now() + 1) == .timedOut { errBuf.finish() }
        guard p.terminationStatus == 0 else {
            throw SubprocessError.nonZeroExit(p.terminationStatus,
                stderr: String(data: errBuf.contents, encoding: .utf8) ?? "")
        }
        return String(data: outBuf.contents, encoding: .utf8) ?? ""
    }
}
