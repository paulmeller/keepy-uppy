import XCTest
@testable import KeepyUppy

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let uid: UInt32 = 501
private let minute: TimeInterval = 60
private let hour: TimeInterval = 3_600

private func session(_ kind: SessionKind = .indefinite, role: ClientRole = .app, ownerUID: UInt32 = uid,
                     persistence: SessionPersistence = .detached, origin: SessionOrigin = .manual,
                     startedAt: Date = t0) -> Session {
    Session(id: UUID(), kind: kind, owner: role.clientID(forUserID: ownerUID), ownerUID: ownerUID,
            persistence: persistence, origin: origin, startedAt: startedAt, triggerID: nil,
            wakeMode: .clamshell, keepsDisksAwake: false)
}

final class IdleSessionNudgeTests: XCTestCase {
    private var nudge = IdleSessionNudge()

    override func setUp() { nudge = IdleSessionNudge() }

    /// One sample a minute from `start` to `end`, returning when each nudge came.
    private func run(_ sessions: [Session], from start: TimeInterval = 0, to end: TimeInterval,
                     _ activity: (TimeInterval) -> IdleSessionNudge.Activity = { _ in .quiet })
        -> [(at: TimeInterval, ids: [UUID])] {
        stride(from: start, through: end, by: minute).compactMap { offset in
            let ids = nudge.record(sessions: sessions, userID: uid, activity: activity(offset),
                                   now: t0.addingTimeInterval(offset))
            return ids.isEmpty ? nil : (offset, ids)
        }
    }

    func testAForgottenSessionIsMentionedOnceAfterFourHours() {
        let forgotten = session()
        let nudges = run([forgotten], to: 12 * hour)
        XCTAssertEqual(nudges.map(\.at), [4 * hour])
        XCTAssertEqual(nudges.map(\.ids), [[forgotten.id]])
    }

    func testOneBusyMinuteStartsTheCountAgain() {
        let nudges = run([session()], to: 8 * hour) { $0 == 3 * hour ? .busy : .quiet }
        XCTAssertEqual(nudges.map(\.at), [7 * hour + minute])
    }

    func testQuietBeforeItStartedDoesNotCount() {
        let late = session(startedAt: t0.addingTimeInterval(3 * hour))
        XCTAssertEqual(run([late], to: 8 * hour).map(\.at), [7 * hour])
    }

    func testAMissedReadingIsForgivenButALongGapIsNot() {
        XCTAssertEqual(run([session()], to: 5 * hour) { $0 == hour ? .unknown : .quiet }.map(\.at), [4 * hour])
        nudge = IdleSessionNudge()
        let blind = hour...(hour + 10 * minute)
        XCTAssertEqual(run([session()], to: 6 * hour) { blind.contains($0) ? .unknown : .quiet }.map(\.at),
                       [5 * hour + 11 * minute])
    }

    /// This Mac slept in between, or the app was closed.
    func testTimeNobodyWatchedDoesNotCount() {
        let live = session()
        XCTAssertTrue(run([live], to: hour).isEmpty)
        XCTAssertEqual(run([live], from: 10 * hour, to: 15 * hour).map(\.at), [14 * hour])
    }

    func testReadingsThatNeverWorkNeverNudge() {
        XCTAssertTrue(run([session()], to: 10 * hour) { _ in .unknown }.isEmpty)
    }

    func testTheClockGoingBackStartsAgain() {
        let live = session()
        XCTAssertTrue(run([live], from: 3 * hour, to: 6 * hour).isEmpty)
        XCTAssertEqual(run([live], from: 2 * hour, to: 7 * hour).map(\.at), [6 * hour])
    }

    func testEachSessionGetsItsOwnNudge() {
        let first = session(), second = session(startedAt: t0.addingTimeInterval(hour))
        XCTAssertEqual(run([first, second], to: 9 * hour).map(\.ids), [[first.id], [second.id]])
    }

    func testOnlySessionsAPersonLeftOpenEndedAreCandidates() {
        XCTAssertTrue(IdleSessionNudge.isCandidate(session(), userID: uid))
        XCTAssertTrue(IdleSessionNudge.isCandidate(session(persistence: .clientBound), userID: uid), "the menu's")
        XCTAssertTrue(IdleSessionNudge.isCandidate(session(role: .cli), userID: uid), "keepy-uppy on")
        for other in [session(.duration(until: t0)), session(.whileVPNActive), session(origin: .trigger),
                      session(ownerUID: 502), session(role: .cli, persistence: .clientBound)] {
            XCTAssertFalse(IdleSessionNudge.isCandidate(other, userID: uid), "\(other)")
        }
    }

    func testWhatCountsAsQuiet() {
        func activity(_ cpu: Double?, _ network: Double?, _ disk: Double?) -> IdleSessionNudge.Activity {
            IdleSessionNudge.activity(
                cpu: cpu.map { .busy(fraction: $0) } ?? .undetermined,
                network: network.map { .rate(bytesPerSecond: $0) } ?? .undetermined,
                disk: disk.map { .rate(bytesPerSecond: $0) } ?? .undetermined)
        }
        XCTAssertEqual(activity(0.049, 49_999, 999_999), .quiet)
        XCTAssertEqual(activity(0.05, 0, 0), .busy)
        XCTAssertEqual(activity(0, 50_000, 0), .busy)
        XCTAssertEqual(activity(0, 0, 1_000_000), .busy)
        XCTAssertEqual(activity(nil, 0, 0), .unknown)
        XCTAssertEqual(activity(0, nil, 0), .unknown)
        XCTAssertEqual(activity(0, 0, nil), .unknown)
        XCTAssertEqual(activity(nil, nil, 1_000_000), .busy, "one busy reading is enough")
    }

    func testTheCopyNamesTheRealDelayAndPromisesNotToStopAnything() {
        XCTAssertTrue(idleNudgeFootnote.contains("after 4h of"))
        XCTAssertTrue(idleNudgeFootnote.contains("never stops anything"))
        XCTAssertEqual(searchSettings("forgotten").first?.title, idleNudgeTitle)
    }
}

/// Both new notices, from the notifier down to what is posted.
@MainActor
final class SessionNotifierPowerTests: XCTestCase {
    private final class FakeService: NotificationPosting {
        var posted: [String] = []
        func authorizationState() async -> NotificationAuthorization { .authorized }
        func requestAuthorization() async -> NotificationAuthorization { .authorized }
        func post(title: String, body: String) { posted.append(title) }
    }

    private let service = FakeService()
    private var waiting: Int? = 0
    private var samples = 0
    private var activity = IdleSessionNudge.Activity.quiet
    private let resumed = sessionNotificationCopy(for: .autoResumedFromLowBattery).title
    private let forgotten = sessionNotificationCopy(for: .forgottenIdleSession).title

    private func notifier(resume: Bool = false, idle: Bool = false) -> SessionNotifier {
        SessionNotifier(
            ownerUID: uid,
            preferences: {
                SessionNotificationPreferences(onStop: false, onTriggerStart: false, onSafetyStop: false,
                                               onAutoResume: resume, onIdleNudge: idle)
            },
            makeService: { [service] in service }, safetyStops: { [] },
            telemetry: { [unowned self] in
                DaemonTelemetry(batteryPercentage: 100, powerSource: .acPower, isCharged: true,
                                effectiveBatteryCutoff: 10, estimatedMinutesUntilBatteryCutoff: nil,
                                thermalLevel: .nominal, thermalTrend: .steady, lidClosed: false,
                                triggersSuppressedUntil: nil, suppressionReason: nil,
                                pendingResumeCount: waiting ?? 0, pendingResumeThreshold: nil)
            },
            rememberStops: { _, _ in }, updateHistory: { _ in },
            sampleActivity: { [unowned self] in samples += 1; return activity })
    }

    private func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    func testAResumeIsAnnouncedOnce() {
        let notifier = notifier(resume: true), old = session(startedAt: at(-hour))
        waiting = 1
        notifier.record(sessions: [], now: at(0))
        // The app reads its telemetry just after the sessions, so the count
        // still says one when the session is first back.
        notifier.record(sessions: [old], now: at(3))
        XCTAssertEqual(service.posted, [])
        waiting = 0
        notifier.record(sessions: [old], now: at(6))
        notifier.record(sessions: [old], now: at(9))
        XCTAssertEqual(service.posted, [resumed])
    }

    func testAResumeIsSilentWhenSwitchedOffOrAfterAReconnect() {
        let old = session(startedAt: at(-hour))
        for reconnects in [false, true] {
            let notifier = notifier(resume: reconnects)
            waiting = 1
            notifier.record(sessions: [], now: at(0))
            if reconnects { notifier.forgetSnapshot() }
            waiting = 0
            notifier.record(sessions: [old], now: at(3))
        }
        XCTAssertEqual(service.posted, [])
    }

    func testAForgottenSessionIsAnnouncedOnceFromMinuteSamples() {
        let notifier = notifier(idle: true), live = [session(), session()]
        for offset in stride(from: 0, through: 6 * hour, by: 3) { notifier.record(sessions: live, now: at(offset)) }
        XCTAssertEqual(service.posted, [forgotten], "two sessions at once are still one notice")
        XCTAssertEqual(samples, 361, "one sample a minute, not one a poll")
    }

    func testNothingIsMeasuredUnlessItCouldMatter() {
        notifier(idle: false).record(sessions: [session()], now: at(0))
        notifier(idle: true).record(sessions: [session(.duration(until: at(hour)))], now: at(0))
        notifier(idle: true).record(sessions: [], now: at(0))
        XCTAssertEqual(samples, 0)
    }
}
