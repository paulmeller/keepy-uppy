import Foundation

/// Notices a session somebody started by hand, with no end, and forgot about.
///
/// It only ever says so. Guessing that a session is unwanted and ending it is
/// the one mistake this app exists to prevent: a Mac waiting quietly for
/// something looks exactly like a forgotten one.
struct IdleSessionNudge: Equatable {
    /// What this Mac was doing since the previous sample.
    enum Activity: Equatable { case quiet, busy, unknown }

    static let idleNudgeAfter: TimeInterval = 4 * 3_600
    /// Each reading is an average since the one before, so a minute smooths out
    /// the bursts every idle Mac has.
    static let sampleInterval: TimeInterval = 60
    /// Nobody was watching for this long: this Mac slept, or the readings
    /// failed. What happened meanwhile is unknown, so the count starts again.
    static let longestGap: TimeInterval = 5 * 60

    static let quietCPU = 0.05
    /// Above the sync and logging traffic of a Mac that is doing nothing.
    static let quietNetwork = ThroughputThreshold.bytesPerSecond(kilobytes: 50)
    static let quietDisk = ThroughputThreshold.bytesPerSecond(megabytes: 1)

    /// Any one of them busy is busy. Quiet needs all three, because a reading
    /// that failed is no evidence of anything.
    static func activity(cpu: CPUBusyReading, network: ThroughputReading, disk: ThroughputReading) -> Activity {
        var isQuiet: [Bool?] = [network.isBelow(quietNetwork), disk.isBelow(quietDisk)]
        if case .busy(let fraction) = cpu { isQuiet.append(fraction < quietCPU) } else { isQuiet.append(nil) }
        if isQuiet.contains(false) { return .busy }
        return isQuiet.contains(nil) ? .unknown : .quiet
    }

    /// Started by a person, to run until they say otherwise.
    ///
    /// `keepy-uppy run` looks the same but ends with its command, so nobody has
    /// to remember it.
    static func isCandidate(_ session: Session, userID: UInt32) -> Bool {
        let belongsToACommand = session.persistence == .clientBound
            && session.owner == ClientRole.cli.clientID(forUserID: userID)
        return session.ownerUID == userID && session.origin == .manual
            && session.kind == .indefinite && !belongsToACommand
    }

    private var quietSince: Date?
    private var lastQuiet: Date?
    private var nudged: Set<UUID> = []

    /// - Returns: the sessions to mention now. Each is returned once, ever.
    mutating func record(sessions: [Session], userID: UInt32, activity: Activity, now: Date,
                         after threshold: TimeInterval = IdleSessionNudge.idleNudgeAfter) -> [UUID] {
        switch activity {
        case .busy:
            quietSince = nil
            lastQuiet = nil
            return []
        case .unknown:
            return []
        case .quiet:
            let gap = lastQuiet.map { now.timeIntervalSince($0) } ?? .infinity
            if gap > Self.longestGap || gap < 0 { quietSince = now }
            lastQuiet = now
        }
        guard let quietSince else { return [] }
        let forgotten = sessions.filter {
            Self.isCandidate($0, userID: userID) && !nudged.contains($0.id)
                // Quiet before it started says nothing about the session.
                && now.timeIntervalSince(max(quietSince, $0.startedAt)) >= threshold
        }.map(\.id)
        nudged.formUnion(forgotten)
        return forgotten
    }
}

private extension ThroughputReading {
    /// Nil when there was no reading.
    func isBelow(_ limit: Double) -> Bool? {
        guard case .rate(let bytesPerSecond) = self else { return nil }
        return bytesPerSecond < limit
    }
}
