import XCTest
@testable import KeepyUppy

/// Every test has its own directory and its own daemon. None can reach the real
/// lease file: `HookLeaseStore` has no default path to fall back on.
final class HookLeaseStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var directory = ""
    private var store: HookLeaseStore { HookLeaseStore(path: directory + "/nested/leases.json") }
    private let daemon = FakeDaemon()
    private var manager: HookLeaseManager {
        HookLeaseManager(store: store, daemon: daemon, lockTimeout: 10)
    }

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "ku-leases-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: directory)
    }

    private final class FakeDaemon: HookLeaseDaemon {
        enum Call: Equatable {
            case start(Date)
            case renew(String, Date)
            case stop(String)
        }
        private let lock = NSLock()
        private var recorded: [Call] = []
        private var starts = 0
        var renewError: DaemonCallError?
        var startError: DaemonCallError?
        var stopError: DaemonCallError?

        var calls: [Call] { lock.withLock { recorded } }

        func startLease(until: Date) throws -> String {
            try lock.withLock {
                recorded.append(.start(until))
                if let startError { throw startError }
                starts += 1
                return "session-\(starts)"
            }
        }
        func renewLease(_ sessionID: String, until: Date) throws {
            try lock.withLock {
                recorded.append(.renew(sessionID, until))
                if let renewError { throw renewError }
            }
        }
        func stopSession(_ sessionID: String) throws {
            try lock.withLock {
                recorded.append(.stop(sessionID))
                if let stopError { throw stopError }
            }
        }
    }

    private func active(_ key: String = "k", at now: Date) throws {
        try manager.active(tool: "claude-code", key: key, ttl: 900, now: now)
    }

    // MARK: active

    func testTheFirstActiveStartsALeaseAndTheNextRenewsIt() throws {
        try active(at: t0)
        try active(at: t0.addingTimeInterval(60))
        XCTAssertEqual(daemon.calls, [.start(t0.addingTimeInterval(900)),
                                      .renew("session-1", t0.addingTimeInterval(960))])
        let lease = try XCTUnwrap(store.load().lease(tool: "claude-code", key: "k"))
        XCTAssertEqual(lease.sessionID, "session-1")
        XCTAssertEqual(lease.startedAt, t0, "a renewal is the same piece of work")
        XCTAssertEqual(lease.expiresAt, t0.addingTimeInterval(960))
    }

    func testSessionsAndToolsDoNotShareALease() throws {
        try active("one", at: t0)
        try active("two", at: t0)
        try manager.active(tool: "codex", key: "one", ttl: 900, now: t0)
        XCTAssertEqual(store.load().leases.map(\.sessionID), ["session-1", "session-2", "session-3"])
    }

    /// `keepy-uppy off`, a safety guard, or the 8-hour cap. The old session is
    /// stopped last, so there is never a moment with neither.
    func testARefusedRenewalStartsAgainAndThenStopsTheOldOne() throws {
        try active(at: t0)
        daemon.renewError = .refused("no such session")
        daemon.stopError = .refused("no such session")
        try active(at: t0.addingTimeInterval(60))
        XCTAssertEqual(Array(daemon.calls.suffix(2)), [.start(t0.addingTimeInterval(960)), .stop("session-1")])
        XCTAssertEqual(store.load().leases.map(\.sessionID), ["session-2"])
    }

    func testAnUnreachableDaemonIsAnErrorAndForgetsNothing() throws {
        try active(at: t0)
        let before = store.load()
        daemon.renewError = .unreachable("timed out")
        XCTAssertThrowsError(try active(at: t0.addingTimeInterval(60))) {
            XCTAssertEqual($0 as? DaemonCallError, .unreachable("timed out"))
        }
        XCTAssertEqual(store.load(), before)
    }

    func testARefusedStartRecordsNothing() {
        daemon.startError = .refused("too hot")
        XCTAssertThrowsError(try active(at: t0))
        XCTAssertTrue(store.load().leases.isEmpty)
    }

    /// An expired lease is not worth a renewal that can only be refused.
    func testAnExpiredLeaseIsForgottenRatherThanRenewed() throws {
        try active(at: t0)
        let later = t0.addingTimeInterval(901)
        try active(at: later)
        XCTAssertEqual(daemon.calls.last, .start(later.addingTimeInterval(900)))
        XCTAssertEqual(store.load().leases.count, 1)
    }

    /// What the lock is for. Tools run several tool calls at once, and without
    /// it each would find no lease and start one.
    func testSimultaneousHooksStartOneSession() {
        let manager = self.manager, now = t0
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            _ = try? manager.active(tool: "claude-code", key: "k", ttl: 900, now: now)
        }
        XCTAssertEqual(daemon.calls.filter { $0 == .start(now.addingTimeInterval(900)) }.count, 1)
        XCTAssertEqual(daemon.calls.count, 16)
    }

    // MARK: idle

    func testIdleShortensTheLeaseAndASecondOneDoesNotExtendIt() throws {
        try active(at: t0)
        let first = try manager.idle(tool: "claude-code", key: "k", grace: 120, now: t0)
        XCTAssertEqual(first?.expiresAt, t0.addingTimeInterval(120))
        let second = try manager.idle(tool: "claude-code", key: "k", grace: 120, now: t0.addingTimeInterval(60))
        XCTAssertEqual(second?.expiresAt, t0.addingTimeInterval(120))
        XCTAssertEqual(daemon.calls.count, 2, "nothing to ask the daemon the second time")
    }

    func testActiveAfterIdleLengthensTheSameSession() throws {
        try active(at: t0)
        try manager.idle(tool: "claude-code", key: "k", grace: 120, now: t0)
        try active(at: t0.addingTimeInterval(60))
        XCTAssertEqual(daemon.calls.last, .renew("session-1", t0.addingTimeInterval(960)))
    }

    func testIdleNeverStartsAnything() throws {
        XCTAssertNil(try manager.idle(tool: "claude-code", key: "k", grace: 120, now: t0))
        XCTAssertEqual(daemon.calls, [])

        try active(at: t0)
        daemon.renewError = .refused("no such session")
        XCTAssertNil(try manager.idle(tool: "claude-code", key: "k", grace: 120, now: t0))
        XCTAssertTrue(store.load().leases.isEmpty)
    }

    // MARK: end

    func testEndStopsTheSessionAndForgetsIt() throws {
        try active(at: t0)
        var claimedBeforeStop = false
        let ended = try manager.end(tool: "claude-code", key: "k", now: t0) { _ in
            claimedBeforeStop = !self.daemon.calls.contains(.stop("session-1"))
        }
        XCTAssertEqual(ended?.sessionID, "session-1")
        XCTAssertTrue(claimedBeforeStop)
        XCTAssertEqual(daemon.calls.last, .stop("session-1"))
        XCTAssertTrue(store.load().leases.isEmpty)
        XCTAssertNil(try manager.end(tool: "claude-code", key: "k", now: t0), "ending twice is fine")
    }

    func testEndForgetsASessionTheDaemonNoLongerHasButNotOneItCouldNotAskAbout() throws {
        try active(at: t0)
        daemon.stopError = .unreachable("timed out")
        XCTAssertThrowsError(try manager.end(tool: "claude-code", key: "k", now: t0))
        XCTAssertEqual(store.load().leases.count, 1)
        daemon.stopError = .refused("no such session")
        XCTAssertNoThrow(try manager.end(tool: "claude-code", key: "k", now: t0))
        XCTAssertTrue(store.load().leases.isEmpty)
    }

    // MARK: the file

    func testADamagedFileIsAnEmptyOne() throws {
        try active(at: t0)
        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: store.path))
        XCTAssertTrue(store.load().leases.isEmpty)
        XCTAssertNoThrow(try active(at: t0))
        XCTAssertEqual(store.load().leases.count, 1)
    }

    func testAHookGivesUpOnALockThatIsNeverReleased() throws {
        try active(at: t0)
        let held = open(store.path + ".lock", O_RDWR)
        XCTAssertGreaterThanOrEqual(held, 0)
        XCTAssertEqual(flock(held, LOCK_EX), 0)
        defer { close(held) }
        XCTAssertThrowsError(try store.update(now: t0, lockTimeout: 0.05) { _ in }) {
            XCTAssertEqual($0 as? HookLeaseStoreError, .locked)
        }
    }

    func testTheDefaultPathIsNotTheRealOneUnderTest() {
        XCTAssertTrue(HookLeaseStore.defaultPath.hasPrefix(NSTemporaryDirectory()))
    }

    // MARK: the key

    func testTheSessionIDIsFoundInWhicheverFieldTheToolUses() {
        func key(_ json: String) -> String { hookSessionKey(fromStandardInput: Data(json.utf8)) }
        XCTAssertEqual(key(#"{"session_id":"a","hook_event_name":"Stop"}"#), "a")
        XCTAssertEqual(key(#"{"sessionId":"b"}"#), "b")
        XCTAssertEqual(key(#"{"conversationId":"c"}"#), "c")
        for useless in ["", "nonsense", "[]", "{}", #"{"session_id":""}"#, #"{"session_id":4}"#] {
            XCTAssertEqual(key(useless), "default", useless)
        }
    }
}
