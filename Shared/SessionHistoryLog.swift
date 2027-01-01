import Foundation

/// Why a session ended, as far as the app watching it can tell.
enum SessionEndCause: Codable, Equatable {
    /// Somebody stopped it: from the menu, a shortcut, a terminal, or because
    /// the client that started it went away.
    case manual
    case expired
    /// What it was waiting on finished. Also what a `keepy-uppy off` of such a
    /// session looks like from here, since both just make it disappear.
    case conditionEnded
    case safetyStop(SafetyReason)
}

/// One stretch of this Mac being kept awake, after the fact.
struct SessionHistoryEntry: Codable, Equatable, Identifiable {
    /// This entry's own, because one session can have two: auto-resume brings a
    /// session back under the id it had before.
    let id: UUID
    let sessionID: UUID
    let kindDescription: String
    let origin: SessionOrigin
    let startedAt: Date
    var endedAt: Date
    var endCause: SessionEndCause
    /// Nil when the app was not there to see it start, or had no reading.
    let startBatteryPercentage: Int?
    let endBatteryPercentage: Int?
    let peakThermal: ThermalLevel?

    var duration: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
}

/// The last few dozen of this user's sessions to end, oldest first.
///
/// Kept by the app, in this user's own preferences. It never leaves the Mac,
/// and the background service never sees it.
struct SessionHistoryLog: Codable, Equatable {
    static let maxEntries = 50
    /// Shorter ones are somebody trying a button, not something to report back.
    static let shortestWorthAReceipt: TimeInterval = 5 * 60

    private(set) var entries: [SessionHistoryEntry] = []
    private var dismissedThrough: Date?

    init() {}

    mutating func record(_ ended: [SessionHistoryEntry]) {
        entries.append(contentsOf: ended)
        let excess = entries.count - Self.maxEntries
        if excess > 0 { entries.removeFirst(excess) }
    }

    /// Corrects an entry once it is known that a guard ended the session, which
    /// the service only says when asked, a moment after it has disappeared.
    ///
    /// A guard that fired before the entry began explains an earlier stretch of
    /// the same session, not this one.
    mutating func attribute(sessionID: UUID, to reason: SafetyReason, at: Date) {
        guard let index = entries.lastIndex(where: { $0.sessionID == sessionID }),
              at >= entries[index].startedAt else { return }
        entries[index].endedAt = at
        entries[index].endCause = .safetyStop(reason)
    }

    /// The last session, if it ran long enough to be worth mentioning and has
    /// not been dismissed.
    var receipt: SessionHistoryEntry? {
        guard let last = entries.last, last.duration >= Self.shortestWorthAReceipt else { return nil }
        if let dismissedThrough, last.endedAt <= dismissedThrough { return nil }
        return last
    }

    /// Hides the receipt and keeps the history.
    mutating func dismissReceipt() { dismissedThrough = entries.last?.endedAt }
}
