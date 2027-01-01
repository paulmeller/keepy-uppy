import Foundation

/// Whether the running daemon should make way for a newer one on disk.
///
/// An update replaces the app bundle and restarts nothing: the root daemon goes
/// on running the code it was launched with. It cannot replace itself, but it
/// does not have to. launchd starts it on demand, so exiting cleanly is enough —
/// the next message any client sends launches whatever is on disk by then.
///
/// The decision is here, and pure, because `Helper/` is out of the tests' reach.
/// `DaemonRuntime` supplies the facts and does the exiting.
enum DaemonReload {
    enum Decision: Equatable {
        /// The disk has this build, or an older one.
        case upToDate
        /// One of the two build numbers could not be read. Possibly the middle
        /// of a copy; nothing to act on, and worth asking again.
        case unknown
        /// A newer build is there, and leaving now would cost somebody something.
        case deferred
        /// A newer build is there and is not provably ours.
        case rejected
        case reload
    }

    /// - Parameters:
    ///   - runningVersionText: `bundleVersionText` **as read at launch**. Read
    ///     any later, it could be describing the replacement.
    ///   - holdsUnfinishedBusiness: whether something besides a session would be
    ///     lost with this process — see `DaemonRuntime.checkForNewerBuildLocked`.
    ///   - isValidlySigned: asked last, and only when the answer matters. It
    ///     hashes a binary, and the usual answer to all of this is `upToDate`.
    ///
    /// **Strictly newer, never merely different.** An older build on disk is
    /// somebody going back a version, and a daemon that restarted into that
    /// would be taking a downgrade nobody asked root to make.
    static func decide(runningVersionText: String, buildOnDisk: String?,
                       activeSessionCount: Int, holdsUnfinishedBusiness: Bool,
                       isValidlySigned: () -> Bool) -> Decision {
        guard let running = DaemonCapability.buildNumber(inVersionText: runningVersionText),
              let onDisk = buildOnDisk.flatMap({ Int($0) })
        else { return .unknown }
        guard onDisk > running else { return .upToDate }
        guard activeSessionCount == 0, !holdsUnfinishedBusiness else { return .deferred }
        return isValidlySigned() ? .reload : .rejected
    }

    /// `CFBundleVersion` from the bundle at `path`, read from the file each time.
    ///
    /// Not `Bundle(path:)`, which hands back the same cached object — and the
    /// same cached dictionary — it made when this process launched.
    static func buildNumber(inBundleAt path: String) -> String? {
        let url = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else { return nil }
        return (info as? [String: Any])?["CFBundleVersion"] as? String
    }

    /// How often to look.
    ///
    /// Once a minute, until an update is found waiting for a session to end;
    /// from then on, every tick, so it is picked up within seconds of the Mac
    /// going idle. That is also why the check lives on the tick and not in
    /// `stopSession`: exiting there would take the caller's reply with it.
    struct Cadence: Equatable {
        static let interval: TimeInterval = 60
        private var lastCheck: Date?
        private var isWaiting = false

        /// A clock that has gone backwards counts as due, rather than leaving
        /// the next check as far away as the clock moved.
        func isDue(at now: Date) -> Bool {
            guard !isWaiting, let lastCheck else { return true }
            let elapsed = now.timeIntervalSince(lastCheck)
            return elapsed < 0 || elapsed >= Self.interval
        }

        mutating func record(_ decision: Decision, at now: Date) {
            lastCheck = now
            isWaiting = decision == .deferred
        }
    }
}
