import Foundation

/// Notices the service bringing back sessions that low battery had stopped.
///
/// It never says so itself. What can be seen is the number of waiting sessions
/// falling to zero while sessions appear that are older than the last look. Both
/// are needed: the count also falls when the user starts something by hand or
/// presses Cancel Auto-Resume, and a session started by hand is new.
///
/// The two are read by separate calls, so they can be a poll apart in either
/// order.
struct AutoResumeWatcher {
    static let longestGapBetweenSigns: TimeInterval = 15

    private var known: Set<UUID>?
    private var lastLook: Date?
    private var wasWaiting = false
    private var reappearedAt: Date?
    private var drainedAt: Date?

    /// Forget everything: the connection broke, and what comes back afterwards
    /// may be another service that remembers nothing.
    mutating func forget() { self = AutoResumeWatcher() }

    /// - Parameters:
    ///   - sessions: this user's only.
    ///   - waiting: `DaemonTelemetry.pendingResumeCount`, nil when unknown.
    /// - Returns: true once per resume.
    mutating func record(sessions: [Session], waiting: Int?, now: Date) -> Bool {
        defer {
            known = Set(sessions.map(\.id))
            lastLook = now
            if let waiting { wasWaiting = waiting > 0 }
        }
        if wasWaiting, waiting == 0 { drainedAt = now }
        if let known, let lastLook,
           // Well before it: a session started by hand just after the list was
           // read can also predate the moment recorded for that look.
           sessions.contains(where: {
               !known.contains($0.id)
                   && $0.startedAt < lastLook.addingTimeInterval(-Self.longestGapBetweenSigns)
           }) {
            reappearedAt = now
        }
        guard let drainedAt, let reappearedAt,
              abs(drainedAt.timeIntervalSince(reappearedAt)) <= Self.longestGapBetweenSigns
        else { return false }
        self.drainedAt = nil
        self.reappearedAt = nil
        return true
    }
}

/// The `SessionCompletionClaims` entry for a session whose quiet spell has
/// already been alerted about. Kept apart from a claim on the session itself,
/// which would silence the user's script and webhook too.
func alertClaimID(_ sessionID: String) -> String { "alert:\(sessionID)" }

/// Turns what the agent sees on each tick into the alerts worth sending.
struct AlertTracker {
    /// A reading hovering at a guard's limit starts a new grace period each time
    /// it crosses. One warning covers them.
    static let quietAfterWarning: TimeInterval = 10 * 60

    let ownerUID: UInt32
    private var autoResume = AutoResumeWatcher()
    private var lastWarned: [SafetyReason: Date] = [:]

    init(ownerUID: UInt32) { self.ownerUID = ownerUID }

    mutating func forgetSnapshot() { autoResume.forget() }

    /// - Parameters:
    ///   - sessions: everything the service listed.
    ///   - ended: this user's sessions that have gone since the last tick.
    ///   - announcedElsewhere: those the command line speaks for. It cannot know
    ///     about a guard, so a safety stop is still announced here.
    ///   - stops: the service's record of what its guards ended.
    mutating func record(sessions: [Session], ended: [Session], announcedElsewhere: Set<UUID>,
                         stops: [SafetyStopRecord], telemetry: DaemonTelemetry?,
                         config: AlertConfig, now: Date) -> [AlertEvent] {
        let mine = sessions.filter { $0.ownerUID == ownerUID }
        var events: [AlertEvent] = []

        if let reason = telemetry?.pendingStopReason, let actAt = telemetry?.pendingStopAt,
           !mine.isEmpty, lastWarned[reason].map({ now.timeIntervalSince($0) >= Self.quietAfterWarning }) ?? true {
            lastWarned[reason] = now
            events.append(.safetyWarning(reason, secondsLeft: max(0, Int(actAt.timeIntervalSince(now)))))
        }

        // A guard ends everything at once, so it is one piece of news however
        // many sessions it ended, and it replaces their own. Unless nobody asked
        // for it: then they ended, which is still true.
        let reasons = Dictionary(stops.filter { $0.ownerUID == ownerUID }.map { ($0.sessionID, $0.reason) },
                                 uniquingKeysWith: { _, latest in latest })
        var announced: Set<SafetyReason> = []
        for session in ended {
            if let reason = reasons[session.id], config.wants(.safetyStop) {
                if announced.insert(reason).inserted { events.append(.safetyStop(reason)) }
            } else if !announcedElsewhere.contains(session.id) {
                events.append(.ended(session, now: now))
            }
        }

        if autoResume.record(sessions: mine, waiting: telemetry?.pendingResumeCount, now: now) {
            events.append(.autoResumed)
        }
        return events.filter { config.wants($0.kind) }
    }
}
