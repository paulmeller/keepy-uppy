import Foundation

// MARK: - Watching sessions come and go

/// Turns successive `listSessions` snapshots into history entries.
///
/// `SessionNotifier` owns the one instance and feeds it every poll, beside the
/// tracker that decides what to announce. It is separate because it has to
/// remember more: what the battery read when a session began, and how hot the
/// Mac got before it ended.
struct SessionHistoryTracker {
    /// Polls are three seconds apart. A gap longer than this means the Mac was
    /// asleep or the app was not running, so nothing seen afterwards can be
    /// dated to now.
    static let longestPollGap: TimeInterval = 30

    private struct Observation {
        var session: Session
        let startedAt: Date
        let startBattery: Int?
        var peakThermal: ThermalLevel?
    }

    /// An ending a guard may turn out to be behind, and when it would have been.
    struct Ending: Equatable {
        let sessionID: UUID
        let at: Date
    }

    struct Outcome: Equatable {
        var ended: [SessionHistoryEntry] = []
        /// Sessions recorded by the previous call that `reason` turns out to
        /// have ended.
        var explained: [Ending] = []
        var reason: SafetyReason?
    }

    let ownerUID: UInt32
    private var live: [UUID: Observation] = [:]
    /// Nil until there is a snapshot to compare against.
    private var lastLook: Date?
    private var unexplained: [Ending] = []
    private var guardsWereQuiet = false

    init(ownerUID: UInt32) { self.ownerUID = ownerUID }

    /// The connection broke. What disappears meanwhile goes unrecorded, for the
    /// reason `SessionNotificationTracker.forgetSnapshot` gives. What was seen
    /// of sessions that are still there afterwards remains true.
    mutating func forgetSnapshot() {
        lastLook = nil
        unexplained = []
        guardsWereQuiet = false
    }

    /// - Parameter endedUnrequested: which endings this app did not ask for,
    ///   from the notification tracker, which is what gets told.
    mutating func record(current: [Session], endedUnrequested: [UUID],
                         telemetry: DaemonTelemetry?, now: Date) -> Outcome {
        let mine = current.filter { $0.ownerUID == ownerUID }
        let currentIDs = Set(mine.map(\.id))
        let sinceLastLook = lastLook.map { now.timeIntervalSince($0) }
        var outcome = Outcome()

        // A guard that has just started suppressing triggers has just stopped
        // every session there was. The service will usually say so itself, by
        // session, but it forgets after five minutes, and a battery stop is
        // often followed straight away by hours of sleep.
        let firedReason = guardsWereQuiet ? telemetry?.suppressionReason : nil
        if let firedReason, !unexplained.isEmpty {
            outcome.explained = unexplained
            outcome.reason = firedReason
        }
        unexplained = []

        if let lastLook, let sinceLastLook {
            let gone = live.values.filter { !currentIDs.contains($0.session.id) }
                .sorted { $0.startedAt < $1.startedAt }
            for observation in gone {
                let session = observation.session
                let requested = !endedUnrequested.contains(session.id)
                let cause = Self.cause(of: session, requested: requested, firedReason: firedReason, now: now)
                let lastPossible = sinceLastLook > Self.longestPollGap ? lastLook : now
                let endedAt = cause == .expired ? (session.kind.deadline ?? lastPossible) : lastPossible
                outcome.ended.append(SessionHistoryEntry(
                    id: UUID(), sessionID: session.id,
                    kindDescription: sessionHistoryKindText(session), origin: session.origin,
                    startedAt: observation.startedAt, endedAt: endedAt, endCause: cause,
                    startBatteryPercentage: observation.startBattery,
                    endBatteryPercentage: telemetry?.batteryPercentage,
                    peakThermal: [observation.peakThermal, telemetry?.thermalLevel].compactMap { $0 }.max()))
                if !requested, firedReason == nil {
                    unexplained.append(Ending(sessionID: session.id, at: lastPossible))
                }
            }
        }
        live = live.filter { currentIDs.contains($0.key) }

        for session in mine {
            if var known = live[session.id] {
                known.session = session
                known.peakThermal = [known.peakThermal, telemetry?.thermalLevel].compactMap { $0 }.max()
                live[session.id] = known
                continue
            }
            let isOld = now.timeIntervalSince(session.startedAt) > Self.longestPollGap
            // It was not there three seconds ago, yet it began long before: a
            // session auto-resume has just brought back. This stretch began now.
            let resumed = isOld && (sinceLastLook.map { $0 <= Self.longestPollGap } ?? false)
            live[session.id] = Observation(
                session: session,
                startedAt: resumed ? now : session.startedAt,
                startBattery: isOld && !resumed ? nil : telemetry?.batteryPercentage,
                peakThermal: telemetry?.thermalLevel)
        }

        lastLook = now
        guardsWereQuiet = telemetry != nil && telemetry?.suppressionReason == nil
        return outcome
    }

    private static func cause(of session: Session, requested: Bool,
                              firedReason: SafetyReason?, now: Date) -> SessionEndCause {
        if requested { return .manual }
        if let firedReason { return .safetyStop(firedReason) }
        if let deadline = session.kind.deadline, deadline <= now { return .expired }
        switch session.kind {
        // Nothing but a person, or the client that held it, ends one of these
        // early.
        case .indefinite, .duration, .untilTime, .lease:
            return .manual
        case .whileAppRunning, .whileExternalDisplay, .whileOnACPower, .whileBatteryCharged,
             .whileCPUBusy, .whileProcessRunning, .whileVolumeMounted, .whileOnSubnet,
             .whileVPNActive, .whileUSBDevicePresent, .whileOnSchedule, .whileSSHActive,
             .whileNetworkBusy, .whileDiskBusy:
            return .conditionEnded
        }
    }
}

// MARK: - The words

/// What a session was for, in words that still make sense once it is over:
/// "For 4h" where the menu would have counted down.
func sessionHistoryKindText(_ session: Session) -> String {
    switch session.kind {
    case .indefinite:
        return "Indefinite session"
    case .duration(let until):
        let minutes = (until.timeIntervalSince(session.startedAt) / 60).rounded()
        return minutes >= 1 ? "For \(compactDurationText(minutes * 60))" : "Timed session"
    case .untilTime(let until):
        return "Until \(until.formatted(date: .omitted, time: .shortened))"
    case .lease:
        return "Timed session"
    case .whileAppRunning, .whileExternalDisplay, .whileOnACPower, .whileBatteryCharged,
         .whileCPUBusy, .whileProcessRunning, .whileVolumeMounted, .whileOnSubnet,
         .whileVPNActive, .whileUSBDevicePresent, .whileOnSchedule, .whileSSHActive,
         .whileNetworkBusy, .whileDiskBusy:
        return remainingTimeText(for: session, now: session.startedAt)
    }
}

private func sessionLengthText(_ duration: TimeInterval) -> String {
    // No seconds once there is a minute to show instead.
    compactDurationText(duration >= 60 ? (duration / 60).rounded(.down) * 60 : duration)
}

/// "02:14" today, and with the date once "02:14" alone would be misread.
func sessionEndTimeText(_ endedAt: Date, now: Date) -> String {
    let isToday = Calendar.current.isDate(endedAt, inSameDayAs: now)
    return endedAt.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened)
}

func sessionReceiptText(_ entry: SessionHistoryEntry, endedText: String) -> String {
    var parts = [entry.kindDescription, sessionLengthText(entry.duration), "ended \(endedText)"]
    if let battery = entry.endBatteryPercentage { parts.append("\(battery)% battery") }
    return "Last: " + parts.joined(separator: " · ")
}

func sessionEndCauseText(_ cause: SessionEndCause) -> String {
    switch cause {
    case .manual: return "stopped"
    case .expired: return "time was up"
    case .conditionEnded: return "condition ended"
    case .safetyStop(let reason): return "stopped because \(safetyStopReasonPhrase(reason))"
    }
}

/// The second line of a row in Settings.
func sessionHistoryDetailText(_ entry: SessionHistoryEntry) -> String {
    var parts = [sessionLengthText(entry.duration), sessionEndCauseText(entry.endCause)]
    switch (entry.startBatteryPercentage, entry.endBatteryPercentage) {
    case (let start?, let end?) where start != end: parts.append("battery \(start)% → \(end)%")
    case (_, let end?): parts.append("battery \(end)%")
    case (_, nil): break
    }
    if let peak = entry.peakThermal, peak >= .serious { parts.append("ran hot") }
    if entry.origin == .trigger { parts.append("started by a trigger") }
    return parts.joined(separator: " · ")
}

let recentSessionsTitle = "Recent Sessions"

// MARK: - Where it is kept

/// The same shape as `SafetyStopHistoryStore`, and in `Sources/` for the same
/// reason: nothing but this user's own app has any business reading it.
enum SessionHistoryStore {
    /// Read by `@AppStorage` in the two views that show it, so that both keep up
    /// with a session ending while they are open.
    static let key = "sessionHistory"

    private static var defaults: UserDefaults { PreferencesSuite.defaults }

    static func decode(_ data: Data?) -> SessionHistoryLog {
        data.flatMap { try? JSONDecoder().decode(SessionHistoryLog.self, from: $0) } ?? SessionHistoryLog()
    }

    static func load() -> SessionHistoryLog { decode(defaults.data(forKey: key)) }

    static func update(_ change: (inout SessionHistoryLog) -> Void) {
        var log = load()
        change(&log)
        guard let data = try? JSONEncoder().encode(log) else { return }
        defaults.set(data, forKey: key)
    }

    static func clear() { defaults.removeObject(forKey: key) }
}
