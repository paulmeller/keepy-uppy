import Darwin
import Foundation

/// Launching one child the way a wrapper has to: in *this* process group, on
/// this terminal, with this process's stdin, stdout and stderr.
///
/// **Not `Foundation.Process`**, which starts its child in a process group of
/// its own. A background group that reads the terminal is stopped with SIGTTIN,
/// so `keepy-uppy run -- vim` (or a REPL, or anything asking for a password)
/// would hang. `posix_spawnp` changes the group only when asked to.
///
/// Self-contained on purpose: `project.yml` also compiles this one file into the
/// test bundle, which is what lets the signal and exit-status behaviour be
/// tested against real processes.
final class ChildProcess {
    enum LaunchError: Error, Equatable {
        case notFound
        case cannotRun(errno: Int32)

        /// The statuses `env`, `nohup` and every shell use for the same two
        /// failures, so a script can tell them from the command's own status.
        var exitStatus: Int32 {
            switch self {
            case .notFound: return 127
            case .cannotRun: return 126
            }
        }
    }

    /// What is passed on. SIGKILL and SIGSTOP cannot be caught, and SIGTSTP and
    /// SIGCONT are left alone: the terminal stops and continues the whole group,
    /// wrapper and child together, which is exactly right.
    static let forwardedSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]

    /// Whether a signal this process received has to be passed on.
    ///
    /// Ctrl-C and Ctrl-\ are sent by the terminal to every process in the
    /// foreground group, so the child already has its own copy. Passing ours on
    /// as well would deliver two, and a second Ctrl-C means "give up cleaning up
    /// and die" to a great many tools. When the group is *not* in the foreground
    /// there is no terminal involved — somebody signalled this process alone —
    /// and the child would otherwise never hear of it.
    ///
    /// SIGTERM and SIGHUP do not come from a keystroke, so they always go on.
    static func shouldForward(_ signal: Int32, inForegroundGroup: Bool) -> Bool {
        switch signal {
        case SIGINT, SIGQUIT: return !inForegroundGroup
        default: return true
        }
    }

    /// A `waitpid` status as the exit status to leave with: the child's own, or
    /// 128 + the signal that killed it, which is what a shell reports.
    static func exitStatus(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// Serialises signal delivery against launching and reaping, so a signal
    /// can neither arrive before there is a pid nor be sent to one that has been
    /// reaped and handed to somebody else's process.
    private let queue = DispatchQueue(label: "au.com.workwireless.keepy-uppy.cli.child")
    private var sources: [DispatchSourceSignal] = []
    private var savedHandlers: [(signal: Int32, handler: sig_t?)] = []
    /// Only touched on `queue`.
    private var livePID: pid_t?

    private init() {}

    /// Runs `arguments` to completion and returns its exit status.
    ///
    /// - Parameter onLaunch: called with the child's pid once it is running.
    static func run(_ arguments: [String],
                    onLaunch: (pid_t) -> Void = { _ in }) -> Result<Int32, LaunchError> {
        let child = ChildProcess()
        child.takeOverSignals()
        defer { child.restoreSignals() }
        switch child.launch(arguments) {
        case .failure(let error):
            return .failure(error)
        case .success(let pid):
            onLaunch(pid)
            return .success(child.waitForExit(pid))
        }
    }

    /// Installed **before** the launch: kqueue records a signal even while its
    /// disposition is "ignore", and the handlers run on `queue`, which the launch
    /// holds — so one arriving mid-launch is delivered as soon as there is a pid.
    private func takeOverSignals() {
        for number in Self.forwardedSignals {
            let previous = signal(number, SIG_IGN)
            savedHandlers.append((number, previous))
            // Already ignored when we started (`nohup` does this to SIGHUP).
            // That was somebody's decision about this whole command line, so the
            // child inherits it and nothing is forwarded.
            if Self.isIgnore(previous) { continue }
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [unowned self] in
                guard let pid = livePID,
                      Self.shouldForward(number, inForegroundGroup: Self.isInForegroundGroup())
                else { return }
                kill(pid, number)
            }
            source.resume()
            sources.append(source)
        }
    }

    private func restoreSignals() {
        sources.forEach { $0.cancel() }
        // Lets a handler already running finish before the dispositions go back.
        queue.sync {}
        for (number, handler) in savedHandlers { signal(number, handler) }
    }

    private func launch(_ arguments: [String]) -> Result<pid_t, LaunchError> {
        queue.sync {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }

            // An ignored signal stays ignored across exec, so without this the
            // child would inherit the SIG_IGN set above and be impossible to
            // interrupt.
            var toDefault = sigset_t()
            sigemptyset(&toDefault)
            for (number, handler) in savedHandlers where !Self.isIgnore(handler) {
                sigaddset(&toDefault, number)
            }
            posix_spawnattr_setsigdefault(&attributes, &toDefault)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))

            var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
            argv.append(nil)
            defer { argv.forEach { free($0) } }

            var pid: pid_t = 0
            let status = posix_spawnp(&pid, arguments[0], nil, &attributes, argv, environ)
            guard status == 0 else {
                return .failure(status == ENOENT ? .notFound : .cannotRun(errno: status))
            }
            livePID = pid
            return .success(pid)
        }
    }

    private func waitForExit(_ pid: pid_t) -> Int32 {
        // Wait without reaping, so the pid stays ours until `livePID` is cleared.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
        return queue.sync {
            livePID = nil
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 {
                guard errno == EINTR else { return 1 }
            }
            return Self.exitStatus(fromWaitStatus: status)
        }
    }

    private static func isIgnore(_ handler: sig_t?) -> Bool {
        unsafeBitCast(handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }

    /// Asked of the controlling terminal rather than of stdin, which may well be
    /// a pipe in a command that is nonetheless in the foreground.
    private static func isInForegroundGroup() -> Bool {
        let terminal = open("/dev/tty", O_RDONLY | O_NOCTTY | O_CLOEXEC)
        guard terminal >= 0 else { return false }
        defer { close(terminal) }
        return tcgetpgrp(terminal) == getpgrp()
    }
}
