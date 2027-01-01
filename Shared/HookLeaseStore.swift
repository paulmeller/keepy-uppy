import Foundation

/// Which keep-awake lease belongs to which AI coding session.
///
/// A coding tool's hooks are separate short-lived processes: one says "working
/// now", another, minutes later, says "waiting for you". They share nothing but
/// the tool's own session id, so the daemon's session id has to be written down
/// somewhere between them. This is that somewhere.
///
/// Two properties matter more than the bookkeeping itself:
///
/// 1. **Losing the file is harmless.** Every session recorded here is a lease,
///    so one that is forgotten expires on its own. That is why it lives in
///    Caches, and why an unreadable file is treated as an empty one.
/// 2. **The lock is held across the daemon call**, not just across the write.
///    Tools run several tool calls at once, and two `active` hooks that both
///    read "no lease yet" would otherwise each start a session, one of which
///    nothing would ever end early.
///
/// Nothing here launches a process or opens a connection: the daemon is a
/// protocol, supplied by the CLI and faked by the tests.
struct HookLease: Codable, Equatable {
    let tool: String
    let key: String
    let sessionID: String
    let startedAt: Date
    let expiresAt: Date

    fileprivate func expiring(at date: Date) -> HookLease {
        HookLease(tool: tool, key: key, sessionID: sessionID, startedAt: startedAt, expiresAt: date)
    }
}

/// The mapping itself. At most one lease per `(tool, key)`.
struct HookLeaseMap: Codable, Equatable {
    private(set) var leases: [HookLease] = []

    func lease(tool: String, key: String) -> HookLease? {
        leases.first { $0.tool == tool && $0.key == key }
    }

    mutating func set(_ lease: HookLease) {
        remove(tool: lease.tool, key: lease.key)
        leases.append(lease)
    }

    mutating func remove(tool: String, key: String) {
        leases.removeAll { $0.tool == tool && $0.key == key }
    }

    /// The daemon has already ended these. Tools with no "session over" hook
    /// leave every one of theirs to be collected here.
    mutating func removeExpired(at now: Date) {
        leases.removeAll { $0.expiresAt <= now }
    }
}

/// Why a daemon call did not do what was asked.
enum DaemonCallError: Error, Equatable {
    /// The daemon answered, and said no.
    case refused(String)
    /// Nothing usable came back: no daemon, a broken connection, a timeout.
    case unreachable(String)

    var message: String {
        switch self {
        case .refused(let message), .unreachable(let message): return message
        }
    }
}

/// The three things a hook can ask of the daemon.
protocol HookLeaseDaemon {
    /// Starts a lease session and returns its id.
    func startLease(until: Date) throws -> String
    func renewLease(_ sessionID: String, until: Date) throws
    func stopSession(_ sessionID: String) throws
}

enum HookLeaseStoreError: Error, Equatable {
    case locked
    case cannotWrite(String)

    var message: String {
        switch self {
        case .locked: return "another keepy-uppy hook is still running; gave up waiting for it"
        case .cannotWrite(let why): return "could not save the hook lease file: \(why)"
        }
    }
}

/// The file. The path is always passed in, so a test cannot reach the real one
/// by forgetting to say otherwise.
struct HookLeaseStore {
    let path: String

    /// `~/Library/Caches/KeepyUppy/hook-leases.json`, except under test.
    static var defaultPath: String {
        let caches = PreferencesSuite.isRunningTests
            ? NSTemporaryDirectory()
            : (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches")
        return (caches as NSString).appendingPathComponent("KeepyUppy/hook-leases.json")
    }

    func load() -> HookLeaseMap {
        guard let data = FileManager.default.contents(atPath: path),
              let map = try? JSONDecoder().decode(HookLeaseMap.self, from: data)
        else { return HookLeaseMap() }
        return map
    }

    /// Read, change and write back with nobody else in between. A `body` that
    /// throws leaves the file as it was.
    func update<T>(now: Date, lockTimeout: TimeInterval,
                   _ body: (inout HookLeaseMap) throws -> T) throws -> T {
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw HookLeaseStoreError.cannotWrite(error.localizedDescription)
        }

        let lock = try acquireLock(timeout: lockTimeout)
        // Closing releases it — as does dying, which is why this is `flock` and
        // not a marker file somebody would have to clean up.
        defer { close(lock) }

        let original = load()
        var map = original
        map.removeExpired(at: now)
        let result = try body(&map)
        if map != original {
            do {
                try JSONEncoder().encode(map).write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch {
                throw HookLeaseStoreError.cannotWrite(error.localizedDescription)
            }
        }
        return result
    }

    /// A separate file, because the atomic write above replaces the data file:
    /// a lock on that would be a lock on something no longer there.
    private func acquireLock(timeout: TimeInterval) throws -> Int32 {
        let descriptor = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw HookLeaseStoreError.cannotWrite(String(cString: strerror(errno)))
        }
        // Polled rather than a blocking `flock`, which has no timeout: a hook
        // that waits forever is a coding tool that waits forever.
        let deadline = DispatchTime.now() + timeout
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard DispatchTime.now() < deadline else {
                close(descriptor)
                throw HookLeaseStoreError.locked
            }
            usleep(10_000)
        }
        return descriptor
    }
}

/// What each hook means.
struct HookLeaseManager {
    let store: HookLeaseStore
    let daemon: HookLeaseDaemon
    let lockTimeout: TimeInterval

    static let defaultTTL: TimeInterval = 15 * 60
    static let defaultGrace: TimeInterval = 2 * 60

    /// The tool is working. Extends its lease, or starts one.
    @discardableResult
    func active(tool: String, key: String, ttl: TimeInterval, now: Date) throws -> HookLease {
        try store.update(now: now, lockTimeout: lockTimeout) { map in
            let until = now.addingTimeInterval(ttl)
            var superseded: String?
            if let existing = map.lease(tool: tool, key: key) {
                do {
                    try daemon.renewLease(existing.sessionID, until: until)
                    let renewed = existing.expiring(at: until)
                    map.set(renewed)
                    return renewed
                } catch DaemonCallError.refused {
                    // Any refusal, not only "no such session". The other one
                    // that happens in practice is a lease reaching the 8 hours
                    // `SessionEngine.maxSessionDuration` allows, and an agent
                    // that is still working then needs a new lease just as much.
                    superseded = existing.sessionID
                }
            }
            let started = HookLease(tool: tool, key: key, sessionID: try daemon.startLease(until: until),
                                    startedAt: now, expiresAt: until)
            map.set(started)
            // After the new one exists, so the Mac is never without either.
            // Usually it is long gone, and a refusal says so.
            if let superseded { try? daemon.stopSession(superseded) }
            return started
        }
    }

    /// The tool has stopped and is waiting. Brings its lease forward to
    /// `now + grace`, so a quick follow-up prompt finds the Mac still awake.
    ///
    /// Only ever *shortens*: a second `idle` must not push the first one back.
    /// Returns the lease, or `nil` if there was none.
    @discardableResult
    func idle(tool: String, key: String, grace: TimeInterval, now: Date) throws -> HookLease? {
        try store.update(now: now, lockTimeout: lockTimeout) { map in
            guard let existing = map.lease(tool: tool, key: key) else { return nil }
            let until = min(existing.expiresAt, now.addingTimeInterval(grace))
            guard until < existing.expiresAt else { return existing }
            do {
                try daemon.renewLease(existing.sessionID, until: until)
            } catch DaemonCallError.refused {
                // Gone already — `keepy-uppy off`, or a safety guard. Going
                // quiet is no reason to start another.
                map.remove(tool: tool, key: key)
                return nil
            }
            let shortened = existing.expiring(at: until)
            map.set(shortened)
            return shortened
        }
    }

    /// The tool's session is over. Ends the lease now.
    ///
    /// - Parameter beforeStopping: runs while the session is still live, which
    ///   is when a completion has to be claimed (`SessionCompletionClaims`).
    @discardableResult
    func end(tool: String, key: String, now: Date,
             beforeStopping: (HookLease) -> Void = { _ in }) throws -> HookLease? {
        try store.update(now: now, lockTimeout: lockTimeout) { map in
            guard let existing = map.lease(tool: tool, key: key) else { return nil }
            beforeStopping(existing)
            do {
                try daemon.stopSession(existing.sessionID)
            } catch DaemonCallError.refused {
                // Already ended, which is what was wanted.
            }
            map.remove(tool: tool, key: key)
            return existing
        }
    }
}

// MARK: - Finding the session id

/// `--key @stdin`: take the key from the JSON a coding tool pipes to its hooks.
///
/// Every tool here puts its session id there and nowhere else, and the
/// alternative is a hook command that depends on `jq` being installed.
let hookKeyFromStandardInput = "@stdin"

/// The session id in a hook's stdin payload, or `"default"`.
///
/// Falling back rather than failing is the right direction: one lease shared by
/// a tool's sessions keeps the Mac awake a little too long, and an error keeps
/// it awake not at all, from inside a hook whose output nobody reads.
func hookSessionKey(fromStandardInput data: Data) -> String {
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    for field in ["session_id", "sessionId", "conversation_id", "conversationId"] {
        if let value = object?[field] as? String, !value.isEmpty { return value }
    }
    return "default"
}
