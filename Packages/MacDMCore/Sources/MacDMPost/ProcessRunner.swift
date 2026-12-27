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
        /// Regular files sent to standard input one after another, in place of `input`, as fast as the
        /// program reads them. They are never copied.
        var inputFiles: [String] = []
        /// Told how many bytes of `inputFiles` the program has taken so far.
        var onInput: (@Sendable (Int64) -> Void)?
        /// Ends a program that has stopped getting anywhere.
        var watch: Watch?
    }

    /// Progress is bytes taken from `inputFiles` and bytes read from or written to files. Waiting is
    /// counted in ticks, so that neither a busy Mac nor one that slept looks like a stuck program.
    struct Watch: Sendable {
        var tick = Duration.seconds(5)
        /// Without progress for this long, and having used `processorTime` meanwhile: going in circles.
        var stalled = Duration.seconds(60)
        var processorTime = Duration.seconds(10)
        /// Without progress for this long, whatever it does.
        var blocked = Duration.seconds(600)
        /// Bytes it may write to files, or print, before it is stopped.
        var writeLimit = Int64.max
        /// Where it writes. What is found there counts as well, whichever program put it there.
        var folder: String?
        /// Printing counts as progress. Otherwise it does not: a program going in circles may
        /// complain each time round.
        var printsData = false

        /// For a program that shows less of its progress.
        var patient: Watch {
            var watch = self
            watch.stalled *= 10
            watch.processorTime *= 6
            watch.blocked *= 3
            watch.printsData = true
            return watch
        }
    }

    struct Result: Sendable {
        /// The exit status, or 128 plus the signal that ended it.
        var status: Int32
        /// The last bytes of standard output and standard error together.
        var output: Data
        /// Earlier output was dropped.
        var truncated: Bool
        /// It was stopped by `timeout` or by its `watch`.
        var timedOut: Bool
        /// One of `inputFiles` could not be read to its end.
        var inputFailed: Bool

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
        let watcher = request.watch.map { limits in Task { await watch(child, limits, clock) } }
        defer { watcher?.cancel() }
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

    private static func watch(_ child: Child, _ limits: Watch, _ clock: any Clock<Duration>) async {
        guard var last = child.usage() else { return }
        var progress = last
        var idle = Duration.zero
        while true {
            do { try await clock.sleep(for: limits.tick) } catch { return }
            guard let now = child.usage() else { return }
            if max(now.written, now.printed) > limits.writeLimit { break }
            if let folder = limits.folder, ExtractedTree.size(folder) > limits.writeLimit { break }
            let hasMoved = now.written != last.written || now.read != last.read || now.taken != last.taken
                || (limits.printsData && now.printed != last.printed)
            if !hasMoved {
                idle += limits.tick
                if idle >= limits.blocked { break }
                if idle >= limits.stalled, now.processorTime - progress.processorTime >= limits.processorTime { break }
            } else {
                idle = .zero
                progress = now
            }
            last = now
        }
        child.stop(timedOut: true, clock: clock)
    }

    private struct Usage {
        var processorTime: Duration
        var written: Int64
        var read: Int64
        var taken: Int64
        var printed: Int64
    }

    /// What this process sees itself of the program's work.
    private struct Traffic {
        var taken: Int64 = 0
        var printed: Int64 = 0
        var inputFailed = false
    }

    private final class Child: Sendable {
        private struct State {
            var exited = false
            var stopping = false
            var timedOut = false
        }

        let traffic = Mutex(Traffic())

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

        /// nil once it has ended.
        func usage() -> Usage? {
            var info = rusage_info_v4()
            let isKnown = state.withLock { state in
                guard !state.exited else { return false }
                return withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) == 0
                    }
                }
            }
            guard isKnown else { return nil }
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            let ticks = Double(info.ri_user_time) + Double(info.ri_system_time)
            let nanoseconds = ticks * Double(base.numer) / Double(max(1, base.denom))
            let traffic = traffic.withLock { $0 }
            return Usage(processorTime: .seconds(nanoseconds / 1e9), written: Int64(clamping: info.ri_logical_writes),
                         read: Int64(clamping: info.ri_diskio_bytesread), taken: traffic.taken, printed: traffic.printed)
        }

        /// Sends the files until all are sent or the program stops reading. Blocks its thread, which
        /// ends with the program: the pipe then has no reader.
        func feed(_ files: [String], to pipe: Int32, onInput: (@Sendable (Int64) -> Void)?) {
            defer { close(pipe) }
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            for file in files {
                let descriptor = open(file, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else { return traffic.withLock { $0.inputFailed = true } }
                defer { close(descriptor) }
                var info = stat()
                guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    return traffic.withLock { $0.inputFailed = true }
                }
                while true {
                    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                    if count == 0 { break }
                    guard count > 0 else {
                        if errno == EINTR { continue }
                        return traffic.withLock { $0.inputFailed = true }
                    }
                    var sent = 0
                    while sent < count {
                        let step = buffer.withUnsafeBytes { write(pipe, $0.baseAddress! + sent, count - sent) }
                        guard step > 0 else {
                            if step < 0, errno == EINTR { continue }
                            return
                        }
                        sent += step
                        let taken = traffic.withLock { traffic in
                            traffic.taken += Int64(step)
                            return traffic.taken
                        }
                        onInput?(taken)
                    }
                }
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
                        traffic.withLock { $0.printed += Int64(count) }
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
                timedOut: state.withLock { $0.timedOut }, inputFailed: traffic.withLock { $0.inputFailed })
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
        let child = Child(pid: pid, output: output[0])
        if !request.inputFiles.isEmpty {
            let pipe = input[1], files = request.inputFiles, onInput = request.onInput
            Thread.detachNewThread { child.feed(files, to: pipe, onInput: onInput) }
            return child
        }
        // Small (a password line), so it fits in the pipe without waiting for the child.
        request.input.prefix(4_096).withUnsafeBytes { bytes in
            _ = write(input[1], bytes.baseAddress, bytes.count)
        }
        close(input[1])
        return child
    }
}
