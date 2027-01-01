import Foundation

// `keepy-uppy hook` and `keepy-uppy integrate`. Everything that decides anything
// is in `Shared/` (`HookLeaseManager`, `AgentHookInstaller`), where tests can
// reach it; this file connects those to the daemon, stdin and the terminal.

// MARK: - hook

private struct DaemonLeases: HookLeaseDaemon {
    /// Short, because a coding tool is waiting for this to return.
    let daemon = DaemonCaller(timeout: 3)

    func startLease(until: Date) throws -> String {
        // `.detached`, because this process is about to exit and the lease is
        // what bounds the session instead.
        //
        // `.trigger`, and not because a rule started it: `origin` is what the
        // daemon uses to tell a person's request from an automatic one. As
        // `.manual`, an agent's next tool call would restart a session the
        // moment the overheating guard had ended one, straight through the
        // cooldown — and every start would cancel a pending low-battery resume.
        let session = Session(id: UUID(), kind: .lease(expires: until), owner: ownerID, ownerUID: 0,
                              persistence: .detached, origin: .trigger, startedAt: Date(),
                              triggerID: nil, wakeMode: .clamshell, keepsDisksAwake: false)
        return try daemon.startSession(session).get()
    }

    func renewLease(_ sessionID: String, until: Date) throws {
        try daemon.renewLease(sessionID, until: until).get()
    }

    func stopSession(_ sessionID: String) throws {
        try daemon.stopSession(sessionID).get()
    }
}

func hookCommand(_ request: HookRequest) -> Never {
    let key = request.key == hookKeyFromStandardInput
        // A terminal never reaches end-of-file by itself, so reading one would
        // hang; somebody typing this by hand gets the fallback key.
        ? hookSessionKey(fromStandardInput: isatty(STDIN_FILENO) == 1
                         ? Data() : FileHandle.standardInput.readDataToEndOfFile())
        : request.key
    let manager = HookLeaseManager(store: HookLeaseStore(path: HookLeaseStore.defaultPath),
                                   daemon: DaemonLeases(), lockTimeout: 5)
    let now = Date()

    var lease: HookLease?
    var waiting: AlertEvent?
    var failure: String?
    do {
        switch request.event {
        case .active(let ttl):
            let active = try manager.active(tool: request.tool, key: key, ttl: ttl, now: now)
            // It may have been claimed by an `idle --notify`, and is now live
            // again: its eventual ending is news after all.
            SessionCompletionClaims.release(active.sessionID)
            SessionCompletionClaims.release(alertClaimID(active.sessionID))
        case .idle(let grace):
            lease = try manager.idle(tool: request.tool, key: key, grace: grace, now: now)
            if request.notify, let lease { SessionCompletionClaims.claim(lease.sessionID, now: now) }
            // Alerted about even without --notify, which the installed hooks do
            // not pass, but only when the tool has just gone quiet: it may say
            // so again while it waits.
            if let lease, lease.expiresAt == now.addingTimeInterval(grace),
               AlertConfigStore.load().wants(.agentWaiting) {
                SessionCompletionClaims.claim(alertClaimID(lease.sessionID), now: now)
                waiting = .agentWaiting(tool: request.tool)
            }
        case .end:
            lease = try manager.end(tool: request.tool, key: key, now: now) { ending in
                if request.notify { SessionCompletionClaims.claim(ending.sessionID, now: now) }
            }
        }
    } catch let error as DaemonCallError {
        failure = error.message
    } catch let error as HookLeaseStoreError {
        failure = error.message
    } catch {
        failure = error.localizedDescription
    }

    // Even with no lease, and even if the daemon could not be reached: the tool
    // finishing is true either way, which is the position `finished` takes.
    if request.notify {
        if case .idle = request.event { waiting = .agentWaiting(tool: request.tool) }
        SessionCompletionNotifier().notifyAndWait(
            config: SessionCompletionStore.load(),
            event: SessionCompletionEvent(
                tool: request.tool, sessionID: lease?.sessionID,
                kind: lease.map { SessionKind.lease(expires: $0.expiresAt).wireDescription },
                endedAt: now, exitCode: nil,
                durationSeconds: lease.map { now.timeIntervalSince($0.startedAt) }),
            alert: waiting)
    } else if let waiting {
        SessionCompletionNotifier().alertAndWait(waiting)
    }
    if let failure { fail(failure) }
    exit(0)
}

// MARK: - integrate

func integrateCommand(_ action: IntegrateAction, tool: AgentHookTool?, dryRun: Bool) -> Never {
    // Symlinks resolved, so a hook names the binary in the app and goes on
    // working if the link on the PATH is removed.
    let installer = AgentHookInstaller.forThisUser(cliPath: CLIBundleGuard.resolvedExecutablePath())
    let candidates = tool.map { [$0] } ?? AgentHookTool.allCases

    switch action {
    case .status:
        for tool in candidates {
            let status: String
            switch installer.status(tool) {
            case .installed: status = "installed"
            case .outdated: status = "needs updating — run 'keepy-uppy integrate install'"
            case .notInstalled: status = installer.isDetected(tool) ? "not installed" : "tool not found"
            case .unreadable(let why): status = why
            }
            print("\(tool.rawValue): \(status)  (\(installer.configPath(tool)))")
        }
        exit(0)
    case .install:
        // A tool named explicitly is taken at the user's word.
        let chosen = tool == nil ? candidates.filter(installer.isDetected) : candidates
        if chosen.isEmpty { fail("found no supported tool on this Mac; name one with --tool") }
        edit(.install, chosen, installer, dryRun: dryRun)
    case .remove:
        edit(.remove, candidates, installer, dryRun: dryRun)
    }
}

/// Carries on past a failure, so one unreadable file does not stop the others,
/// and reports it in the exit status.
private func edit(_ action: AgentHookInstaller.Action, _ tools: [AgentHookTool],
                  _ installer: AgentHookInstaller, dryRun: Bool) -> Never {
    var failed = false
    for tool in tools {
        do {
            let plan = try installer.plan(action, tool)
            guard plan.isChange else {
                print("\(tool.rawValue): \(action == .install ? "already installed" : "nothing to remove")")
                continue
            }
            if dryRun {
                print("\(tool.rawValue): would change \(plan.path)\n\(plan.preview)")
                continue
            }
            let backup = try installer.apply(plan, now: Date())
            print("\(tool.rawValue): \(action == .install ? "installed in" : "removed from") \(plan.path)")
            if let backup { print("  previous version saved as \(backup)") }
            if action == .install, let note = tool.installNote { print("  \(note)") }
        } catch {
            failed = true
            let message = (error as? AgentHookError)?.message ?? error.localizedDescription
            FileHandle.standardError.write("keepy-uppy: \(tool.rawValue): \(message)\n".data(using: .utf8)!)
        }
    }
    exit(failed ? 1 : 0)
}
