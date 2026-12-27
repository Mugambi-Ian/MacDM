import Darwin
import Foundation
import Synchronization

/// Runs one program with an argument array, never through a shell of its own, in a process group of
/// its own so that stopping it stops what it started. Nothing is inherited but the three standard
/// descriptors.
enum ProcessRunner {
    struct Request: Sendable {
        var executable: String
        var arguments: [String]
        var environment: [String: String]
        var directory: String?
        /// Written to standard input, which is then closed. Secrets go here, not into arguments.
        var input = Data()
        /// For output that is data: nothing of standard error is mixed into it.
        var discardsErrors = false
    }

    struct Result: Sendable {
        /// The exit status, or 128 plus the signal that ended it.
        var status: Int32
        /// The last bytes of standard output and standard error together.
        var output: Data
        /// Earlier output was dropped.
        var truncated: Bool
        var timedOut: Bool

        var text: String { String(decoding: output, as: UTF8.self) }
    }

    struct LaunchError: Error {
        var code: Int32
    }

    /// Time between `SIGTERM` and `SIGKILL`.
    static let grace = Duration.seconds(5)

    /// Throws `CancellationError` once a cancelled program has ended.
    static func run(
        _ request: Request, outputLimit: Int = 64 * 1024, timeout: Duration? = nil,
        clock: any Clock<Duration> = ContinuousClock(), onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> Result {
        try Task.checkCancellation()
        let child = try spawn(request)
        let timer = timeout.map { limit in
            Task {
                do { try await clock.sleep(for: limit) } catch { return }
                child.stop(timedOut: true, clock: clock)
            }
        }
        defer { timer?.cancel() }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: child.collect(limit: outputLimit, onOutput: onOutput))
                }
            }
        } onCancel: {
            child.stop(timedOut: false, clock: clock)
        }
        try Task.checkCancellation()
        return result
    }

    private final class Child: Sendable {
        private struct State {
            var exited = false
            var stopping = false
            var timedOut = false
        }

        let pid: pid_t
        let output: Int32
        private let state = Mutex(State())

        init(pid: pid_t, output: Int32) {
            self.pid = pid
            self.output = output
        }

        /// The whole group is signalled, and only while the leader has not been reaped, so that the
        /// number cannot have passed to another process.
        private func signalGroup(_ signal: Int32) {
            state.withLock { state in
                if !state.exited { _ = kill(-pid, signal) }
            }
        }

        func stop(timedOut: Bool, clock: any Clock<Duration>) {
            let first = state.withLock { state in
                guard !state.exited, !state.stopping else { return false }
                state.stopping = true
                state.timedOut = timedOut
                return true
            }
            guard first else { return }
            signalGroup(SIGTERM)
            Task {
                try? await clock.sleep(for: ProcessRunner.grace)
                self.signalGroup(SIGKILL)
            }
        }

        /// Reads until the program has ended and its output is drained. Blocks its thread.
        func collect(limit: Int, onOutput: (@Sendable (Data) -> Void)?) -> Result {
            var kept = Data()
            var truncated = false
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var isOpen = true
            var exited = false
            var idle = 0
            var drained = 0
            while true {
                var descriptor = pollfd(fd: isOpen ? output : -1, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 20)
                if ready > 0 {
                    let count = buffer.withUnsafeMutableBytes { read(output, $0.baseAddress, $0.count) }
                    if count > 0 {
                        let chunk = Data(buffer[0..<count])
                        onOutput?(chunk)
                        kept.append(chunk)
                        if kept.count > 2 * limit {
                            kept = Data(kept.suffix(limit))
                            truncated = true
                        }
                        idle = 0
                        // Something left behind that keeps writing may not hold up the result.
                        if exited { drained += 1 }
                        if drained < 256 { continue }
                    } else if count == 0 || errno != EINTR {
                        isOpen = false
                    }
                }
                if exited {
                    idle += 1
                    if !isOpen || idle > 10 || drained >= 256 { break }
                    continue
                }
                var info = siginfo_t()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid {
                    state.withLock { state in
                        // Still a zombie, so the group number is still ours: end any stragglers.
                        if state.stopping { _ = kill(-pid, SIGKILL) }
                        state.exited = true
                    }
                    exited = true
                } else if !isOpen {
                    usleep(20_000)
                }
            }
            close(output)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            if kept.count > limit {
                kept = Data(kept.suffix(limit))
                truncated = true
            }
            let signal = status & 0x7f
            return Result(
                status: signal == 0 ? (status >> 8) & 0xff : 128 + signal, output: kept, truncated: truncated,
                timedOut: state.withLock { $0.timedOut })
        }
    }

    private static func spawn(_ request: Request) throws -> Child {
        var input: [Int32] = [-1, -1]
        var output: [Int32] = [-1, -1]
        guard pipe(&input) == 0 else { throw LaunchError(code: errno) }
        guard pipe(&output) == 0 else {
            let code = errno
            close(input[0])
            close(input[1])
            throw LaunchError(code: code)
        }
        for descriptor in input + output { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(input[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input[0], 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        if request.discardsErrors {
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        } else {
            posix_spawn_file_actions_adddup2(&actions, output[1], 2)
        }
        if let directory = request.directory { posix_spawn_file_actions_addchdir(&actions, directory) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t()
        sigfillset(&all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let arguments = ([request.executable] + request.arguments).map { strdup($0) } + [nil]
        let environment = request.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in arguments + environment { free(pointer) } }

        var pid: pid_t = 0
        let code = posix_spawn(&pid, request.executable, &actions, &attributes, arguments, environment)
        close(input[0])
        close(output[1])
        guard code == 0 else {
            close(input[1])
            close(output[0])
            throw LaunchError(code: code)
        }
        // Small (a password line), so it fits in the pipe without waiting for the child.
        request.input.prefix(4_096).withUnsafeBytes { bytes in
            _ = write(input[1], bytes.baseAddress, bytes.count)
        }
        close(input[1])
        return Child(pid: pid, output: output[0])
    }
}
