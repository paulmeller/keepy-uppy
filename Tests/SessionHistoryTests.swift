import XCTest
@testable import KeepyUppy

private let t0 = Date(timeIntervalSince1970: 1_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

private func telemetry(battery: Int? = 90, source: PowerSource = .battery,
                       thermal: ThermalLevel = .nominal, lidClosed: Bool = false,
                       suppressed: SafetyReason? = nil) -> DaemonTelemetry {
    DaemonTelemetry(batteryPercentage: battery, powerSource: source, isCharged: false,
                    effectiveBatteryCutoff: 10, estimatedMinutesUntilBatteryCutoff: nil,
                    thermalLevel: thermal, thermalTrend: .steady, lidClosed: lidClosed,
                    triggersSuppressedUntil: nil, suppressionReason: suppressed,
                    pendingResumeCount: 0, pendingResumeThreshold: nil)
}

private func session(_ kind: SessionKind = .indefinite, id: UUID = UUID(), uid: UInt32 = 501,
                     origin: SessionOrigin = .manual, startedAt: Date = t0,
                     wakeMode: WakeMode = .clamshell) -> Session {
    Session(id: id, kind: kind, owner: ClientID(rawValue: "cli-\(uid)"), ownerUID: uid,
            persistence: .detached, origin: origin, startedAt: startedAt, triggerID: nil,
            wakeMode: wakeMode, keepsDisksAwake: false)
}

private func entry(_ kind: String = "While claude is running", sessionID: UUID = UUID(),
                   origin: SessionOrigin = .manual, from start: TimeInterval = 0,
                   to end: TimeInterval = 13_320, cause: SessionEndCause = .conditionEnded,
                   startBattery: Int? = 92, endBattery: Int? = 68,
                   peak: ThermalLevel? = .fair) -> SessionHistoryEntry {
    SessionHistoryEntry(id: UUID(), sessionID: sessionID, kindDescription: kind, origin: origin,
                        startedAt: at(start), endedAt: at(end), endCause: cause,
                        startBatteryPercentage: startBattery, endBatteryPercentage: endBattery,
                        peakThermal: peak)
}

final class SessionHistoryLogTests: XCTestCase {
    func testOnlyTheLastFiftyAreKeptOldestFirst() {
        var log = SessionHistoryLog()
        let all = (0..<53).map { entry("\($0)") }
        log.record(Array(all.prefix(20)))
        log.record(Array(all.dropFirst(20)))
        XCTAssertEqual(log.entries, Array(all.suffix(50)))
    }

    func testEveryCauseSurvivesEncoding() throws {
        var log = SessionHistoryLog()
        let causes: [SessionEndCause] = [.manual, .expired, .conditionEnded]
            + SafetyReason.allCases.map { .safetyStop($0) }
        log.record(causes.map { entry(cause: $0) })
        log.record([entry(startBattery: nil, endBattery: nil, peak: nil)])
        log.dismissReceipt()
        let decoded = try JSONDecoder().decode(SessionHistoryLog.self, from: JSONEncoder().encode(log))
        XCTAssertEqual(decoded, log)
    }

    func testTheReceiptIsForTheLastSessionIfItLastedFiveMinutes() {
        var log = SessionHistoryLog()
        XCTAssertNil(log.receipt)
        let long = entry(from: 0, to: 300)
        log.record([long])
        XCTAssertEqual(log.receipt, long)
        log.record([entry(from: 400, to: 699)])
        XCTAssertNil(log.receipt, "an older session is not the last one")
    }

    func testDismissingHidesTheReceiptUntilAnotherSessionEnds() {
        var log = SessionHistoryLog()
        log.record([entry(from: 0, to: 600)])
        log.dismissReceipt()
        XCTAssertNil(log.receipt)
        XCTAssertEqual(log.entries.count, 1)
        let next = entry(from: 700, to: 1400)
        log.record([next])
        XCTAssertEqual(log.receipt, next)
    }

    func testAGuardsReasonCorrectsTheEntryItExplains() {
        var log = SessionHistoryLog()
        let id = UUID()
        log.record([entry(sessionID: id, to: 603, cause: .manual), entry(to: 603, cause: .expired)])
        log.attribute(sessionID: id, to: .thermal, at: at(600))
        XCTAssertEqual(log.entries[0].endCause, .safetyStop(.thermal))
        XCTAssertEqual(log.entries[0].endedAt, at(600))
        XCTAssertEqual(log.entries[1].endCause, .expired)
    }

    /// Auto-resume reuses the id, and the service goes on reporting the first
    /// stop for five minutes.
    func testAnEarlierStopDoesNotExplainTheStretchAfterIt() {
        var log = SessionHistoryLog()
        let id = UUID()
        log.record([entry(sessionID: id, from: 0, to: 600, cause: .safetyStop(.lowBattery))])
        log.record([entry(sessionID: id, from: 700, to: 800, cause: .manual)])
        log.attribute(sessionID: id, to: .lowBattery, at: at(600))
        XCTAssertEqual(log.entries[1].endCause, .manual)
        XCTAssertEqual(log.entries[1].endedAt, at(800))
    }
}

final class SessionHistoryTrackerTests: XCTestCase {
    private var tracker = SessionHistoryTracker(ownerUID: 501)

    private func record(_ sessions: [Session], _ seconds: TimeInterval, unrequested: [Session] = [],
                        telemetry reading: DaemonTelemetry? = telemetry()) -> SessionHistoryTracker.Outcome {
        tracker.record(current: sessions, endedUnrequested: unrequested.map(\.id),
                       telemetry: reading, now: at(seconds))
    }

    /// Watches one session start and, a poll later, disappear unasked.
    private func cause(of kind: SessionKind, endedAt seconds: TimeInterval = 3) -> SessionEndCause? {
        tracker = SessionHistoryTracker(ownerUID: 501)
        let live = session(kind)
        _ = record([live], 0)
        return record([], seconds, unrequested: [live]).ended.first?.endCause
    }

    func testAWholeSessionIsRecorded() throws {
        _ = record([], -3)
        let live = session(.whileProcessRunning(processName: "claude"), origin: .trigger)
        _ = record([live], 0, telemetry: telemetry(battery: 92))
        _ = record([live], 3, telemetry: telemetry(battery: 80, thermal: .serious))
        _ = record([live], 6, telemetry: telemetry(battery: 69, thermal: .fair))
        let ended = try XCTUnwrap(record([], 9, unrequested: [live], telemetry: telemetry(battery: 68)).ended.first)
        XCTAssertEqual(ended.sessionID, live.id)
        XCTAssertEqual(ended.kindDescription, "While claude is running")
        XCTAssertEqual(ended.origin, .trigger)
        XCTAssertEqual(ended.startedAt, t0)
        XCTAssertEqual(ended.endedAt, at(9))
        XCTAssertEqual(ended.endCause, .conditionEnded)
        XCTAssertEqual(ended.startBatteryPercentage, 92)
        XCTAssertEqual(ended.endBatteryPercentage, 68)
        XCTAssertEqual(ended.peakThermal, .serious)
        XCTAssertEqual(record([], 12), .init(), "and only once")
    }

    func testAnotherUsersSessionsAreNotRecorded() {
        let theirs = session(uid: 502)
        _ = record([theirs], 0)
        XCTAssertEqual(record([], 3), .init())
    }

    func testTheCauseFollowsFromTheKindAndWhoAsked() {
        XCTAssertEqual(cause(of: .indefinite), .manual)
        XCTAssertEqual(cause(of: .duration(until: at(3))), .expired)
        XCTAssertEqual(cause(of: .lease(expires: at(2))), .expired)
        XCTAssertEqual(cause(of: .untilTime(at(60))), .manual, "gone before its time")
        XCTAssertEqual(cause(of: .whileVPNActive), .conditionEnded)

        let live = session(.whileVPNActive)
        _ = record([live], 10)
        XCTAssertEqual(record([], 13).ended.first?.endCause, .manual, "the user clicked Stop")
    }

    func testAnExpiryIsDatedToItsDeadline() {
        let live = session(.duration(until: at(600)))
        _ = record([live], 599)
        XCTAssertEqual(record([], 602, unrequested: [live]).ended.first?.endedAt, at(600))
    }

    func testEndingsDuringAnOutageAreMissedButTheStartIsRemembered() {
        let survivor = session(), lost = session()
        _ = record([survivor, lost], 0, telemetry: telemetry(battery: 92))
        tracker.forgetSnapshot()
        XCTAssertEqual(record([survivor], 20), .init())
        let ended = record([], 23, unrequested: [survivor]).ended
        XCTAssertEqual(ended.map(\.sessionID), [survivor.id])
        XCTAssertEqual(ended.first?.startBatteryPercentage, 92)
    }

    /// The app was opened with the session already hours old.
    func testTheStartingBatteryIsNotGuessed() {
        let live = session()
        _ = record([live], 7200)
        let ended = record([], 7203, unrequested: [live]).ended.first
        XCTAssertNil(ended?.startBatteryPercentage)
        XCTAssertEqual(ended?.startedAt, t0)
    }

    func testAResumedSessionStartsANewStretch() {
        let live = session()
        _ = record([live], 0)
        _ = record([], 3, unrequested: [live])
        _ = record([], 3600)
        _ = record([live], 3603, telemetry: telemetry(battery: 100))
        let second = record([], 3900, unrequested: [live], telemetry: telemetry(battery: 97)).ended.first
        XCTAssertEqual(second?.startedAt, at(3603))
        XCTAssertEqual(second?.startBatteryPercentage, 100)
    }

    /// The reading that says so can arrive with the ending, or a poll later.
    func testAGuardIsRecognisedByTheCooldownItStarts() {
        let live = session()
        _ = record([live], 0)
        let together = record([], 3, unrequested: [live], telemetry: telemetry(suppressed: .thermal))
        XCTAssertEqual(together.ended.first?.endCause, .safetyStop(.thermal))

        tracker = SessionHistoryTracker(ownerUID: 501)
        _ = record([live], 0)
        XCTAssertEqual(record([], 3, unrequested: [live]).ended.first?.endCause, .manual)
        let later = record([], 6, telemetry: telemetry(suppressed: .lowBattery))
        XCTAssertEqual(later.explained, [.init(sessionID: live.id, at: at(3))])
        XCTAssertEqual(later.reason, .lowBattery)
        XCTAssertEqual(record([], 9, telemetry: telemetry(suppressed: .lowBattery)), .init())
    }

    /// The battery guard stops a four-hour session after one, the Mac sleeps at
    /// once, and nobody looks until morning.
    func testABatteryStopFollowedByANightAsleepIsNotCalledAnExpiry() {
        let live = session(.duration(until: at(4 * 3600)))
        _ = record([live], 3600)
        _ = record([], 10 * 3600, unrequested: [live])
        let later = record([], 10 * 3600 + 3, telemetry: telemetry(suppressed: .lowBattery))
        XCTAssertEqual(later.explained, [.init(sessionID: live.id, at: at(3600))])
    }

    func testACooldownAlreadyRunningExplainsNothingNew() {
        let live = session()
        _ = record([live], 0, telemetry: telemetry(suppressed: .thermal))
        let ended = record([], 3, unrequested: [live], telemetry: telemetry(suppressed: .thermal))
        XCTAssertEqual(ended.ended.first?.endCause, .manual)
    }

    func testAnOlderServiceWithNoTelemetryStillLeavesARecord() {
        let live = session()
        _ = record([live], 0, telemetry: nil)
        let ended = record([], 3, unrequested: [live], telemetry: nil).ended.first
        XCTAssertEqual(ended?.endCause, .manual)
        XCTAssertNil(ended?.endBatteryPercentage)
        XCTAssertNil(ended?.peakThermal)
    }
}

final class SessionHistoryCopyTests: XCTestCase {
    func testTheReceipt() {
        XCTAssertEqual(sessionReceiptText(entry(), endedText: "02:14"),
                       "Last: While claude is running · 3h 42m · ended 02:14 · 68% battery")
        XCTAssertEqual(sessionReceiptText(entry(to: 359, endBattery: nil), endedText: "02:14"),
                       "Last: While claude is running · 5m · ended 02:14")
    }

    func testTheEndTimeGainsADateOnceItWouldBeMisread() {
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: t0)!
        let time = noon.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(sessionEndTimeText(noon, now: noon.addingTimeInterval(3600)), time)
        let nextDay = sessionEndTimeText(noon, now: noon.addingTimeInterval(24 * 3600))
        XCTAssertNotEqual(nextDay, time)
        XCTAssertTrue(nextDay.contains(time))
    }

    /// Nothing may count down: the session is over.
    func testKindsReadAsFinished() {
        XCTAssertEqual(sessionHistoryKindText(session()), "Indefinite session")
        XCTAssertEqual(sessionHistoryKindText(session(.duration(until: at(4 * 3600 - 1)))), "For 4h")
        XCTAssertEqual(sessionHistoryKindText(session(.duration(until: at(20)))), "Timed session")
        XCTAssertEqual(sessionHistoryKindText(session(.lease(expires: at(20)))), "Timed session")
        XCTAssertEqual(sessionHistoryKindText(session(.untilTime(at(0)))),
                       "Until \(t0.formatted(date: .omitted, time: .shortened))")
        XCTAssertEqual(sessionHistoryKindText(session(.whileVPNActive)), "While a VPN is connected")
    }

    func testTheSettingsRow() {
        XCTAssertEqual(sessionHistoryDetailText(entry()), "3h 42m · condition ended · battery 92% → 68%")
        XCTAssertEqual(
            sessionHistoryDetailText(entry(origin: .trigger, to: 40, cause: .safetyStop(.thermal),
                                           startBattery: nil, peak: .critical)),
            "40s · stopped because this Mac was too hot · battery 68% · ran hot · started by a trigger")
        XCTAssertEqual(
            sessionHistoryDetailText(entry(cause: .expired, startBattery: 100, endBattery: 100, peak: nil)),
            "3h 42m · time was up · battery 100%")
        XCTAssertEqual(sessionHistoryDetailText(entry(cause: .manual, endBattery: nil, peak: nil)),
                       "3h 42m · stopped")
    }
}

final class SessionHistoryStoreTests: XCTestCase {
    override func setUp() {
        super.setUp()
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
    }

    func testUpdatesAreSavedAndClearRemovesThem() {
        let ended = entry()
        SessionHistoryStore.update { $0.record([ended]) }
        XCTAssertEqual(SessionHistoryStore.load().entries, [ended])
        SessionHistoryStore.clear()
        XCTAssertEqual(SessionHistoryStore.load(), SessionHistoryLog())
    }

    func testUnreadableStorageReadsAsEmpty() {
        PreferencesSuite.defaults.set(Data([0, 1]), forKey: SessionHistoryStore.key)
        XCTAssertEqual(SessionHistoryStore.load(), SessionHistoryLog())
    }
}

@MainActor
final class SessionNotifierHistoryTests: XCTestCase {
    private let silent = SessionNotificationPreferences(onStop: false, onTriggerStart: false, onSafetyStop: false, onAutoResume: false, onIdleNudge: false)

    private final class Box {
        var log = SessionHistoryLog()
        var writes = 0
    }

    private func notifier(_ box: Box, stops: [SafetyStopRecord] = []) -> SessionNotifier {
        SessionNotifier(ownerUID: 501, preferences: { [silent] in silent },
                        makeService: { XCTFail("nothing should be posted"); return UserNotificationService() },
                        safetyStops: { stops }, telemetry: { telemetry(battery: 50) },
                        rememberStops: { _, _ in },
                        updateHistory: { change in box.writes += 1; change(&box.log) })
    }

    /// The history does not depend on any notification being switched on.
    func testTheServicesOwnReasonReachesTheHistory() async {
        let box = Box(), live = session(), other = UUID()
        let notifier = notifier(box, stops: [
            SafetyStopRecord(sessionID: live.id, ownerUID: 501, reason: .maxDuration, endedAt: at(600)),
            SafetyStopRecord(sessionID: other, ownerUID: 502, reason: .thermal, endedAt: at(600)),
        ])
        notifier.record(sessions: [live], now: at(599))
        notifier.record(sessions: [], now: at(602))
        await notifier.reasonQuery?.value
        XCTAssertEqual(box.log.entries.map(\.endCause), [.safetyStop(.maxDuration)])
        XCTAssertEqual(box.log.entries.first?.endedAt, at(600))
        XCTAssertEqual(box.log.entries.first?.endBatteryPercentage, 50)
    }

    func testAStopFromTheMenuIsRecordedAsOne() {
        let box = Box(), live = session(.whileVPNActive)
        let notifier = notifier(box)
        notifier.record(sessions: [live], now: at(0))
        notifier.appWillStop(sessionIDs: [live.id], now: at(1))
        notifier.record(sessions: [], now: at(3))
        XCTAssertEqual(box.log.entries.map(\.endCause), [.manual])
    }

    func testAPollThatChangesNothingWritesNothing() {
        let box = Box(), live = session()
        let notifier = notifier(box)
        for tick in 0..<5 { notifier.record(sessions: [live], now: at(Double(tick) * 3)) }
        XCTAssertEqual(box.writes, 0)
    }
}

final class LidCloseWatcherTests: XCTestCase {
    private func closes(_ readings: [DaemonTelemetry?], sessions: [Session] = [session()]) -> [Bool] {
        var watcher = LidCloseWatcher()
        return readings.map { watcher.lidJustClosed($0, sessions: sessions) }
    }

    private let open = telemetry(lidClosed: false), shut = telemetry(lidClosed: true)

    func testEachClosingCountsOnce() {
        XCTAssertEqual(closes([open, shut, shut, open, shut]), [false, true, false, false, true])
    }

    func testAlreadyShutIsNotClosing() {
        XCTAssertEqual(closes([shut, shut]), [false, false], "the app has just started")
        XCTAssertEqual(closes([open, nil, shut]), [false, false, false], "the connection dropped")
    }

    func testOnlyOnBatteryAndOnlyIfItWillStayAwakeShut() {
        XCTAssertEqual(closes([open, telemetry(source: .acPower, lidClosed: true)]), [false, false])
        XCTAssertEqual(closes([open, shut], sessions: []), [false, false])
        XCTAssertEqual(closes([open, shut], sessions: [session(wakeMode: .system)]), [false, false])
        XCTAssertEqual(closes([open, shut], sessions: [session(wakeMode: .system), session(uid: 502)]),
                       [false, true])
    }

    @MainActor
    func testTheChimeIsHeardOnlyWhenSwitchedOn() {
        for isOn in [false, true] {
            var played = 0
            let chime = LidCloseChime(isEnabled: { isOn }, play: { played += 1 })
            chime.observe(open, sessions: [session()])
            chime.observe(shut, sessions: [session()])
            XCTAssertEqual(played, isOn ? 1 : 0)
        }
    }
}
