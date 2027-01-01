import Foundation

/// What `run` exits with when Keepy Uppy itself failed and the command was never
/// started. 125 is what `env` and `docker run` use for the same thing, chosen so
/// it cannot be mistaken for an ordinary failure of the command.
private let runWrapperFailureStatus: Int32 = 125

/// The session behind one `keepy-uppy run`.
///
/// It is re-established if the daemon goes away underneath it. The daemon keeps
/// sessions in memory, so one that crashes and is relaunched comes back knowing
/// nothing about a build that is still running — and the whole promise of this
/// verb is that the Mac stays awake until the command is done.
private final class RunSession {
    private let daemon = DaemonCaller(timeout: 10)
    private let power: PowerRequest
    private let queue = DispatchQueue(label: "au.com.workwireless.keepy-uppy.cli.run")
    /// Both only touched on `queue`.
    private var sessionID: String?
    private var isOver = false

    init(power: PowerRequest) { self.power = power }

    func start() -> Result<Void, DaemonCaller.CallError> {
        let result = queue.sync { startLocked() }
        guard case .success = result else { return result }
        daemon.connection.interruptionHandler = { [weak self] in self?.reestablish(attemptsLeft: 5) }
        return result
    }

    private func startLocked() -> Result<Void, DaemonCaller.CallError> {
        // `.clientBound`, unlike every other session this binary starts: the
        // daemon ends it when this process's connection closes, so even a
        // SIGKILL cannot leave the Mac awake on behalf of a wrapper that is gone.
        let session = Session(id: UUID(), kind: .indefinite, owner: ownerID, ownerUID: 0,
                              persistence: .clientBound, origin: .manual, startedAt: Date(),
                              triggerID: nil, wakeMode: power.wakeMode,
                              keepsDisksAwake: power.keepsDisksAwake)
        return daemon.startSession(session).map { sessionID = $0 }
    }

    /// Spaced out, because launchd waits a few seconds before relaunching a job
    /// that has just died.
    private func reestablish(attemptsLeft: Int) {
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !isOver else { return }
            guard case .failure(let error) = startLocked() else { return }
            if attemptsLeft > 1 {
                reestablish(attemptsLeft: attemptsLeft - 1)
            } else {
                warn("the daemon went away and this Mac may sleep before the command finishes: \(error.message)")
            }
        }
    }

    /// Ends the session and returns the id it had. `claiming` marks it as
    /// announced first — see `SessionCompletionClaims` for why first.
    func end(claiming: Bool) -> String? {
        queue.sync {
            isOver = true
            guard let sessionID else { return nil }
            if claiming { SessionCompletionClaims.claim(sessionID, now: Date()) }
            // Explicit rather than left to the disconnect: the daemon ends
            // client-bound sessions when this *user's* last CLI connection
            // closes, so a second `run` would hold this one open. A refusal is
            // ignored because it means the session has already gone — a safety
            // guard, or `keepy-uppy off` — which is where this was heading.
            if case .failure(.unreachable(let message)) = daemon.stopSession(sessionID) {
                warn(message)
            }
            return sessionID
        }
    }
}

private func warn(_ message: String) {
    FileHandle.standardError.write("keepy-uppy: \(message)\n".data(using: .utf8)!)
}

/// `keepy-uppy run`. Everything it has to say goes to stderr: stdout belongs to
/// the command, and somebody is probably piping it.
func runCommand(_ arguments: [String], power: PowerRequest, notify: Bool) -> Never {
    let session = RunSession(power: power)
    // Before the command, and fatal. Nothing has happened yet, so refusing costs
    // one retry, while carrying on would run an eight-hour job on a Mac that is
    // going to sleep, which is the one thing this verb was asked to prevent.
    if case .failure(let error) = session.start() {
        warn("\(error.message); '\(arguments[0])' was not run")
        exit(runWrapperFailureStatus)
    }
    if let caveat = power.wakeMode.lidCloseCaveat { warn("note: \(caveat)") }

    let startedAt = Date()
    // Uptime, not the wall clock, so a clock correction mid-build cannot report
    // a negative duration.
    let started = DispatchTime.now().uptimeNanoseconds
    let outcome = ChildProcess.run(arguments)
    let duration = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000

    switch outcome {
    case .failure(let error):
        _ = session.end(claiming: false)
        switch error {
        case .notFound: warn("\(arguments[0]): command not found")
        case .cannotRun(let code): warn("\(arguments[0]): \(String(cString: strerror(code)))")
        }
        exit(error.exitStatus)
    case .success(let status):
        let sessionID = session.end(claiming: notify)
        if notify {
            SessionCompletionNotifier().notifyAndWait(
                config: SessionCompletionStore.load(),
                event: SessionCompletionEvent(
                    tool: (arguments[0] as NSString).lastPathComponent,
                    sessionID: sessionID,
                    kind: SessionKind.indefinite.wireDescription,
                    endedAt: startedAt.addingTimeInterval(duration),
                    exitCode: Int(status),
                    durationSeconds: duration))
        }
        exit(status)
    }
}
