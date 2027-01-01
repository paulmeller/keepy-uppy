import Foundation

/// Polls the daemon every 5s for its current session list and: (1) reports
/// back any agent-evaluated session whose condition has ended
/// (`sessionsToEnd`, in EvidenceLoop.swift), and (2) evaluates
/// `TriggerStore`'s rules against fresh observer readings and originates a
/// new session (`triggersToFire`, in Shared/TriggerRule.swift) for any that
/// fired. Talks to the daemon over `DaemonConnection` (Task 2's agent-only
/// XPC client), so this type is agent-executable-only — it must never be
/// compiled into the GUI app bundle, unlike the pure `sessionsToEnd` and
/// `triggersToFire` functions it wraps.
@MainActor
final class EvidenceLoopRunner {
    private let connection: DaemonConnection
    private let appRunning: AppRunningObserving
    private let display: DisplayObserving
    /// A *factory*, not an observer: enumerating the process table is the
    /// expensive read in this loop, and one observer per tick is what lets it
    /// be memoized safely. See `SystemProcessRunningObserver` — its cache has
    /// no invalidation logic because its lifetime is the tick.
    private let makeProcessRunning: () -> ProcessRunningObserving
    /// An observer, not a factory — the exact contrast with
    /// `makeProcessRunning` above, and for the mirror-image reason. CPU busy
    /// is a rate, so `SystemCPUBusyObserver` reports the difference between
    /// consecutive samples and its previous sample MUST outlive the tick that
    /// took it; rebuilding it per tick would leave it permanently on its first
    /// call, which by contract is `.undetermined` forever. One instance, held
    /// for this runner's whole life, sampled exactly once per tick below.
    private let cpuObserver: CPUBusyObserving
    /// A plain observer rather than a factory: it holds no state and caches
    /// nothing, because `NSWorkspace.frontmostApplication` is a cheap
    /// property read rather than a table enumeration. There is nothing whose
    /// lifetime has to be the tick.
    private let frontmostApp: FrontmostAppObserving
    /// A factory, like `makeProcessRunning` and for its reason: one volume
    /// enumeration answers every rule and session on a tick, and the cache
    /// that makes that true must not outlive the tick that filled it.
    private let makeMountedVolume: () -> MountedVolumeObserving
    /// A factory too, for `makeMountedVolume`'s reason: one `getifaddrs` pass
    /// answers every rule and session on the tick that took it.
    private let makeNetworkAddress: () -> NetworkAddressObserving
    /// A factory too, for `makeNetworkAddress`'s reason: one look at the
    /// network-service list answers every rule and session on the tick that
    /// took it.
    private let makeVPN: () -> VPNObserving
    /// A factory too: one USB enumeration answers every rule and session on
    /// the tick that took it.
    private let makeUSBDevice: () -> USBDeviceObserving
    /// A factory too: one pass over the login records per tick.
    private let makeSSHSession: () -> SSHSessionObserving
    /// Held for this runner's whole life and sampled once per tick, exactly
    /// like `cpuObserver` and for its reason: each is a rate between two reads.
    private let networkThroughput: ThroughputObserving
    private let diskThroughput: ThroughputObserving
    private var evidence = SessionEvidence()
    private var timer: Timer?
    /// Snapshot bookkeeping for the session-completion action, including the
    /// filter to this agent's own uid. See `SessionCompletionTracker` for
    /// both defects it exists to close.
    private var completionTracker = SessionCompletionTracker(ownerUID: getuid())
    private let completionNotifier = SessionCompletionNotifier()
    private var alertTracker = AlertTracker(ownerUID: getuid())
    private lazy var cockpit = RemoteCockpitServer(actions: self)
    /// Non-reentrancy guard for `tick()`. See `start()`.
    private var isTicking = false

    init(connection: DaemonConnection,
         appRunning: AppRunningObserving = SystemAppRunningObserver(),
         display: DisplayObserving = SystemDisplayObserver(),
         processRunning: @escaping () -> ProcessRunningObserving = { SystemProcessRunningObserver() },
         cpuObserver: CPUBusyObserving = SystemCPUBusyObserver(),
         frontmostApp: FrontmostAppObserving = SystemFrontmostAppObserver(),
         mountedVolume: @escaping () -> MountedVolumeObserving = { SystemMountedVolumeObserver() },
         networkAddress: @escaping () -> NetworkAddressObserving = { SystemNetworkAddressObserver() },
         vpn: @escaping () -> VPNObserving = { SystemVPNObserver() },
         usbDevice: @escaping () -> USBDeviceObserving = { SystemUSBDeviceObserver() },
         sshSession: @escaping () -> SSHSessionObserving = { SystemSSHSessionObserver() },
         networkThroughput: ThroughputObserving = SystemThroughputObserver(sampler: InterfaceByteSampler()),
         diskThroughput: ThroughputObserving = SystemThroughputObserver(sampler: BlockStorageByteSampler())) {
        self.connection = connection
        self.appRunning = appRunning
        self.display = display
        self.makeProcessRunning = processRunning
        self.cpuObserver = cpuObserver
        self.frontmostApp = frontmostApp
        self.makeMountedVolume = mountedVolume
        self.makeNetworkAddress = networkAddress
        self.makeVPN = vpn
        self.makeUSBDevice = usbDevice
        self.makeSSHSession = sshSession
        self.networkThroughput = networkThroughput
        self.diskThroughput = diskThroughput
    }

    /// The timer fires every 5s and spawns a `Task` per fire, but `tick()` is
    /// `async` and has no bound on how long it takes: every XPC call inside
    /// it is capped at `DaemonConnection.callTimeout`, which is *also* 5s, so
    /// a single hung call is enough to make one tick outlive its own period
    /// and overlap the next. Overlapping ticks are not merely wasteful, they
    /// were incorrect — the reviewer reproduced a stalled tick writing its
    /// stale session snapshot over a newer one, after which the next tick
    /// re-diffed an already-reported session as newly ended and ran the
    /// user's completion script a second time for the same session.
    ///
    /// The guard makes a slow tick degrade to "this tick was skipped" rather
    /// than "this action fired twice", which is the right direction: a
    /// skipped tick costs at most five seconds of latency on ending a
    /// session, and the next tick sees the same world. Re-reading the
    /// snapshot after the awaits would fix the write-back specifically, but
    /// would still leave two ticks concurrently reporting conditions ended
    /// and firing triggers against the same daemon state; refusing to
    /// overlap at all is both simpler and strictly stronger.
    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isTicking else { return }
                self.isTicking = true
                defer { self.isTicking = false }
                await self.tick()
            }
        }
    }

    private func tick() async {
        // Before anything that can return early: turning it off has to work
        // while the background service is away.
        await cockpit.update(to: RemoteCockpitStore.load(), now: Date())
        guard let sessions = await connection.listSessions() else {
            // The connection is unusable (`listSessions` returning nil is
            // also what tears it down, in `DaemonConnection.call`). Drop the
            // completion baseline: when the daemon comes back its table is
            // empty, and diffing the pre-restart snapshot against it would
            // report every session as having ended in the same tick — N
            // script spawns and N webhook POSTs at once, bounded only by how
            // many sessions happened to be running. Same reasoning, and same
            // deliberate trade, as skipping the very first tick.
            completionTracker.forgetSnapshot()
            alertTracker.forgetSnapshot()
            return
        }
        // One process-table read serves both `sessionsToEnd` and
        // `triggersToFire` below, however many sessions and rules each has to
        // answer for. Before this, the ~530-entry table was enumerated once
        // per session AND once per rule, every 5 seconds.
        let processRunning = makeProcessRunning()
        let mountedVolume = makeMountedVolume()
        let networkAddress = makeNetworkAddress()
        let vpn = makeVPN()
        let usbDevice = makeUSBDevice()
        // One bundle, built once, passed to both — which is what keeps that
        // guarantee true: a second `ObserverSet` here would be a second
        // process-table enumeration, and a second CPU sample, whose delta
        // would be measured from the wrong instant.
        //
        // `acPower`: IOKit declining to say is not "on battery" — see
        // `PowerSource.acPowerReading`, where this mapping now lives so the
        // daemon's `.whileOnACPower` handling shares it rather than
        // re-deriving it (it re-derived it wrongly).
        // One reading for the whole tick: `triggersToFire` and `sessionsToEnd`
        // must agree about the instant, or a schedule could start a session on
        // one clock and be ended by the other in the same pass.
        let now = Date()
        let battery = PowerControl.batteryState()
        let observers = ObserverSet(appRunning: appRunning,
                                    display: display,
                                    processRunning: processRunning,
                                    frontmostApp: frontmostApp,
                                    mountedVolume: mountedVolume,
                                    networkAddress: networkAddress,
                                    vpn: vpn,
                                    usbDevice: usbDevice,
                                    acPower: battery.source.acPowerReading,
                                    battery: battery,
                                    cpuBusy: cpuObserver.currentBusy(),
                                    sshSession: makeSSHSession(),
                                    networkThroughput: networkThroughput.currentRate(),
                                    diskThroughput: diskThroughput.currentRate())

        let ended = sessionsToEnd(sessions, observers: observers,
                                  evidence: &evidence, now: now)
        for id in ended {
            _ = await connection.reportConditionEnded(id.uuidString)
        }

        let rules = TriggerStore.load()
        let fired = triggersToFire(rules, activeSessions: sessions, observers: observers, now: now)
        for rule in fired {
            // The rule stores relative intent; the absolute deadline is
            // computed HERE, at the instant the rule actually fires. A rule
            // written weeks ago must still buy a full hour of wakefulness
            // now — see `TriggerRule.defaultKind` for what going the other
            // way costs (a permanent 5s refire loop against the daemon).
            // Named rather than `now` because the tick's own clock is already
            // in scope: this is deliberately a *fresh* reading taken at the
            // instant this rule fires, and shadowing the outer one would hide
            // that difference behind an identical name.
            let firedAt = Date()
            // Both power axes come from the rule. They used to be two literals
            // here — `.clamshell` and `false` — and the comment that argued for
            // them, in opposite directions, is now the doc comment on
            // `TriggerEffect.defaultPower`, because that constant is what a rule
            // that has never been told otherwise still gets. This is the line
            // that comment predicted: "If a rule ever gains its own power
            // request, this is the line that reads it."
            //
            // No parameter of `Session.init` has a default, so leaving one off
            // is a compile error here as everywhere else. What is still true of
            // this site alone is that it is the only `Session` construction
            // outside `Shared/` that no test can reach: this file is not in the
            // app target's `sources:` list, so it is verified by reading plus a
            // green build of the agent, and nothing else.
            let session = Session(id: UUID(), kind: sessionKind(firing: rule, now: firedAt),
                                  owner: ClientID(rawValue: "agent"), ownerUID: 0,
                                  persistence: .detached, origin: .trigger, startedAt: firedAt,
                                  triggerID: rule.id, wakeMode: rule.effect.power.wakeMode,
                                  keepsDisksAwake: rule.effect.power.keepsDisksAwake)
            let (sessionID, error) = await connection.startSession(session)
            if sessionID == nil {
                // A `.triggerSuppressed` ("cooldown") rejection here is
                // expected, ordinary behavior during a safety episode, not
                // an error worth alarming on — the daemon's admission path
                // (Shared/SessionEngine.swift) already made the real
                // decision; the agent just logs and moves on to the next
                // tick rather than crashing or retry-looping.
                agentLogger.log("Trigger \(rule.id) did not start a session: \(error ?? "unknown")")
            }
        }

        // One call does the uid filtering, the diff, and the write-back —
        // see `SessionCompletionTracker`. It reports nothing on the very
        // first tick (no baseline yet) so an agent restart doesn't
        // retroactively fire completion actions for sessions that ended
        // while it was down, and nothing for another logged-in user's
        // sessions, which this agent must never run scripts or POST payloads
        // for.
        //
        // The tracker is updated whether or not anything is configured, so
        // that turning a script on mid-session doesn't hand it a baseline
        // from whenever the agent last happened to look.
        let endedSessions = completionTracker.recordAndReportEnded(current: sessions)
        let config = SessionCompletionStore.load()
        if config.scriptPath != nil || config.webhookURL != nil {
            // Minus any the CLI announces itself: `run --notify` knows an exit
            // code this poll never could. See `SessionCompletionClaims`.
            for endedSession in endedSessions
                where !SessionCompletionClaims.isClaimed(endedSession.id.uuidString) {
                completionNotifier.notify(config: config, event: SessionCompletionEvent(
                    tool: nil, sessionID: endedSession.id.uuidString,
                    kind: endedSession.kind.wireDescription, endedAt: Date(),
                    exitCode: nil, durationSeconds: nil))
            }
        }
        await sendAlerts(sessions: sessions, ended: endedSessions, now: now)
    }

    /// Asks the service for the rest only when somebody wants to hear about it.
    private func sendAlerts(sessions: [Session], ended: [Session], now: Date) async {
        let config = AlertConfigStore.load()
        guard config.isEnabled else { return alertTracker.forgetSnapshot() }
        let telemetry = await connection.telemetry()
        let stops = !ended.isEmpty && config.wants(.safetyStop) ? await connection.recentSafetyStops() : []
        let announced = ended.map(\.id).filter {
            SessionCompletionClaims.isClaimed($0.uuidString)
                || SessionCompletionClaims.isClaimed(alertClaimID($0.uuidString))
        }
        for event in alertTracker.record(sessions: sessions, ended: ended, announcedElsewhere: Set(announced),
                                         stops: stops, telemetry: telemetry, config: config, now: now) {
            completionNotifier.send(event, config: config)
        }
    }
}

/// What the remote cockpit's buttons do.
extension EvidenceLoopRunner: RemoteCockpitActions {
    func cockpitStatus() async -> RemoteCockpitStatus? {
        guard let sessions = await connection.listSessions() else { return nil }
        let userID = UInt32(getuid())
        return RemoteCockpitStatus(sessions: sessions, telemetry: await connection.telemetry(),
                                   owner: ClientRole.agent.clientID(forUserID: userID), userID: userID)
    }

    func cockpitStart(_ length: RemoteCockpitLength) async -> String? {
        let now = Date()
        // `.manual`, because a person pressed a button: a safety cooldown holds
        // back triggers and not them.
        let session = Session(id: UUID(), kind: length.sessionKind(now: now),
                              owner: ClientID(rawValue: "agent"), ownerUID: 0,
                              persistence: .detached, origin: .manual, startedAt: now,
                              triggerID: nil, wakeMode: .clamshell, keepsDisksAwake: false)
        return await connection.startSession(session).error
    }

    func cockpitStop(_ id: UUID) async -> String? { await connection.stopSession(id) }

    func cockpitSleepNow() async -> Int? { await connection.stopEverySession() }
}
