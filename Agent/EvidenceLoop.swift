import Foundation

/// Per-session evidence the loop carries between ticks, because no single
/// sample is allowed to decide anything on its own.
///
/// This started as a bare `[UUID: CPUBusyWindow]` for the one condition that
/// already knew a single sample was not enough (`.whileCPUBusy`, spec §5).
/// The same reasoning applies to the other three, so the state they need
/// lives here beside it.
struct SessionEvidence {
    /// How many consecutive *confident negatives* end a session.
    ///
    /// One is not enough. `ConditionReading.undetermined` already removes the
    /// failures the agent can recognise, but the remaining reads still go
    /// through system components with their own transients that report
    /// success: `CGGetActiveDisplayList` legitimately reports one display
    /// while a monitor renegotiates its link (a KVM switch, a display waking
    /// from its own sleep), and `NSWorkspace.runningApplications` is fed by
    /// asynchronous Launch Services notifications that a relaunching app can
    /// briefly fall out of. Two consecutive negatives costs at most one extra
    /// 5s tick of wakefulness; one wrong negative sleeps a Mac mid-build.
    /// The asymmetry is the whole argument.
    ///
    /// This is the same shape as `CPUBusyWindow`'s sustained-quiet window,
    /// which is why `.whileCPUBusy` does not additionally go through here:
    /// it already debounces, over 120s rather than two samples, because CPU
    /// load genuinely oscillates around a threshold while the job it belongs
    /// to is still running. A process either is in the process table or is
    /// not; it does not flicker. So the process/app/display debounce is a
    /// guard against *observation* transients, and is deliberately short.
    static let negativesBeforeEnding = 2

    /// How long a busy-rate session (CPU, network or disk) must be quiet
    /// before it ends. All three are noisy while the work they belong to is
    /// still going, so two samples would not do.
    static let sustainedQuiet: TimeInterval = 120

    private var quietWindows: [UUID: CPUBusyWindow] = [:]
    private var consecutiveNegatives: [UUID: Int] = [:]

    init() {}

    /// Number of sessions currently carrying any state. Only the tests care;
    /// it exists so `prune(toLive:)` is observable without exposing the
    /// dictionaries themselves.
    var trackedSessionCount: Int {
        Set(quietWindows.keys).union(consecutiveNegatives.keys).count
    }

    /// Forgets sessions that are no longer live. Without this, every session
    /// that ended by some route other than this loop — a user pressing stop,
    /// a deadline expiring, a safety guard firing — left its entry behind for
    /// as long as the agent ran.
    mutating func prune(toLive ids: Set<UUID>) {
        quietWindows = quietWindows.filter { ids.contains($0.key) }
        consecutiveNegatives = consecutiveNegatives.filter { ids.contains($0.key) }
    }

    /// Folds one reading into a session's run of confident negatives, and
    /// answers whether that run is now long enough to end it.
    ///
    /// `.undetermined` leaves the run exactly as it was: it is neither
    /// evidence for ending nor evidence against, so it must not advance the
    /// count (a stream of failed reads could then end a session, which is the
    /// bug this whole change exists to fix) and must not reset it either
    /// (a flaky observer could then hold a session open forever). Only
    /// `.present` — real evidence the condition still holds — resets it.
    mutating func recordAndCheckEnd(_ id: UUID, _ reading: ConditionReading) -> Bool {
        switch reading {
        case .present:
            consecutiveNegatives[id] = 0
            return false
        case .undetermined:
            return false
        case .absent:
            let run = (consecutiveNegatives[id] ?? 0) + 1
            consecutiveNegatives[id] = run
            return run >= Self.negativesBeforeEnding
        }
    }

    /// The `.whileCPUBusy` path, unchanged in substance: each such session
    /// needs its own sustained-quiet window, keyed by session id, surviving
    /// across calls.
    mutating func recordAndCheckCPUEnd(_ id: UUID, threshold: Double,
                                       busy: CPUBusyReading, now: Date) -> Bool {
        // A sample that could not be taken is not a quiet CPU. Leaving the
        // window untouched means the 120s clock neither starts nor advances
        // on a failed read.
        guard case .busy(let fraction) = busy else { return false }
        return recordAndCheckQuiet(id, value: fraction, threshold: threshold, now: now)
    }

    /// The same rule for a transfer rate, failed reads included.
    mutating func recordAndCheckThroughputEnd(_ id: UUID, minimum: Double,
                                              reading: ThroughputReading, now: Date) -> Bool {
        guard case .rate(let bytesPerSecond) = reading else { return false }
        return recordAndCheckQuiet(id, value: bytesPerSecond, threshold: minimum, now: now)
    }

    private mutating func recordAndCheckQuiet(_ id: UUID, value: Double,
                                              threshold: Double, now: Date) -> Bool {
        var window = quietWindows[id]
            ?? CPUBusyWindow(threshold: threshold, sustainedFor: Self.sustainedQuiet)
        window.record(busy: value, at: now)
        quietWindows[id] = window
        return window.isSustainedQuiet(at: now)
    }
}

/// Pure: given the daemon's current session list and fresh observer
/// readings, which sessions' conditions have ended?
///
/// The one invariant that matters here: a session ends only on a **confident
/// negative**, and only after `SessionEvidence.negativesBeforeEnding` of them
/// in a row. `ConditionReading.undetermined` can never end a session, no
/// matter how many times it is returned — an observer that cannot answer must
/// not be able to put a Mac to sleep in the middle of a build. `evidence` is
/// `inout` because that run, and each `.whileCPUBusy` session's
/// sustained-quiet window, have to survive across calls.
func sessionsToEnd(
    _ sessions: [Session],
    observers: ObserverSet,
    evidence: inout SessionEvidence,
    now: Date
) -> [UUID] {
    evidence.prune(toLive: Set(sessions.map(\.id)))

    var ended: [UUID] = []
    for session in sessions {
        switch session.kind {
        case .whileAppRunning(let bundleID):
            if evidence.recordAndCheckEnd(session.id, observers.appRunning.isRunning(bundleID: bundleID)) {
                ended.append(session.id)
            }
        case .whileExternalDisplay:
            if evidence.recordAndCheckEnd(session.id, observers.display.hasExternalDisplay()) {
                ended.append(session.id)
            }
        case .whileProcessRunning(let processName):
            if evidence.recordAndCheckEnd(session.id, observers.processRunning.isRunning(processName: processName)) {
                ended.append(session.id)
            }
        case .whileVolumeMounted(let name):
            if evidence.recordAndCheckEnd(session.id, observers.mountedVolume.isMounted(volumeName: name)) {
                ended.append(session.id)
            }
        case .whileOnSubnet(let cidr):
            // A block this build cannot parse is **`.undetermined`**, not
            // `.absent`, and the asymmetry with `triggersToFire`'s arm — which
            // refuses to fire on the same value — is deliberate. Failing to
            // understand a rule is not an observation of the world, and this
            // is the half where being wrong sleeps a Mac. It is not reachable
            // from the UI or the CLI, both of which refuse an unparseable
            // block; a hand-crafted XPC request could still get here, and such
            // a session then behaves like `.indefinite`, which that same
            // client could have asked for outright.
            let reading = IPv4Subnet(cidr: cidr)
                .map(observers.networkAddress.isOnSubnet) ?? .undetermined
            if evidence.recordAndCheckEnd(session.id, reading) {
                ended.append(session.id)
            }
        case .whileVPNActive:
            if evidence.recordAndCheckEnd(session.id, observers.vpn.isVPNActive()) {
                ended.append(session.id)
            }
        case .whileOnSchedule(let schedule):
            // Routed through `evidence` like every other kind even though a
            // clock has no flaky reading for the two-negatives rule to absorb.
            // The cost is that the session outlives its window by one tick;
            // the benefit is that this loop has no special case, and a window
            // that closes ten seconds late is not a thing anyone can perceive.
            // `now` is this function's injected clock, the same one
            // `ObserverSet.now` carries into `triggersToFire`.
            if evidence.recordAndCheckEnd(session.id, ConditionReading(schedule.includes(now))) {
                ended.append(session.id)
            }
        case .whileUSBDevicePresent(let vendorID, let productID):
            let reading = observers.usbDevice.isPresent(vendorID: vendorID, productID: productID)
            if evidence.recordAndCheckEnd(session.id, reading) {
                ended.append(session.id)
            }
        case .whileCPUBusy(let threshold):
            if evidence.recordAndCheckCPUEnd(session.id, threshold: threshold,
                                             busy: observers.cpuBusy, now: now) {
                ended.append(session.id)
            }
        case .whileSSHActive:
            if evidence.recordAndCheckEnd(session.id, observers.sshSession.hasIncomingSession()) {
                ended.append(session.id)
            }
        case .whileNetworkBusy(let minKBps):
            if evidence.recordAndCheckThroughputEnd(
                session.id, minimum: ThroughputThreshold.bytesPerSecond(kilobytes: minKBps),
                reading: observers.networkThroughput, now: now) {
                ended.append(session.id)
            }
        case .whileDiskBusy(let minMBps):
            if evidence.recordAndCheckThroughputEnd(
                session.id, minimum: ThroughputThreshold.bytesPerSecond(megabytes: minMBps),
                reading: observers.diskThroughput, now: now) {
                ended.append(session.id)
            }
        case .indefinite, .duration, .untilTime, .lease, .whileOnACPower, .whileBatteryCharged:
            continue // not ours to evaluate
        }
    }
    return ended
}
