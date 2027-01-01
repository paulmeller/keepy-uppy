import XCTest
@testable import KeepyUppy

private let t0 = Date(timeIntervalSince1970: 1_000_000)

private func battery(_ percentage: Int?, _ source: PowerSource = .battery) -> BatteryState {
    BatteryState(percentage: percentage, source: source, isCharged: false)
}

final class BatteryHeadroomTests: XCTestCase {
    private func minutes(_ state: BatteryState, cutoff: Int?, secondsUntilEmpty: TimeInterval?) -> Int? {
        DaemonTelemetry.minutesUntilCutoff(battery: state, cutoff: cutoff,
                                           secondsUntilEmpty: secondsUntilEmpty)
    }

    /// macOS counts down to empty; the guard acts at the cutoff. At 60% with a
    /// 15% cutoff, three quarters of the estimate is usable.
    func testOnlyTheChargeAboveTheCutoffCounts() {
        XCTAssertEqual(minutes(battery(60), cutoff: 15, secondsUntilEmpty: 4 * 3600), 180)
        XCTAssertEqual(minutes(battery(100), cutoff: 10, secondsUntilEmpty: 10 * 3600), 540)
        XCTAssertEqual(minutes(battery(50), cutoff: 0, secondsUntilEmpty: 3600), 60)
    }

    func testNothingIsLeftAtOrBelowTheCutoff() {
        XCTAssertEqual(minutes(battery(15), cutoff: 15, secondsUntilEmpty: 3600), 0)
        XCTAssertEqual(minutes(battery(9), cutoff: 15, secondsUntilEmpty: 3600), 0)
    }

    func testThereIsNoEstimateWithoutEverythingItNeeds() {
        XCTAssertNil(minutes(battery(60), cutoff: nil, secondsUntilEmpty: 3600), "guard off")
        XCTAssertNil(minutes(battery(60), cutoff: 15, secondsUntilEmpty: nil), "macOS has none yet")
        XCTAssertNil(minutes(battery(nil), cutoff: 15, secondsUntilEmpty: 3600))
        XCTAssertNil(minutes(battery(0), cutoff: 15, secondsUntilEmpty: 3600))
        XCTAssertNil(minutes(battery(60, .acPower), cutoff: 15, secondsUntilEmpty: 3600))
        XCTAssertNil(minutes(battery(60, .unknown), cutoff: 15, secondsUntilEmpty: 3600))
        XCTAssertNil(minutes(battery(60), cutoff: 15, secondsUntilEmpty: .infinity))
    }

    /// IOKit's -1 (unknown) and -2 (unlimited).
    func testTheNegativeAnswersFromIOKitAreNotTimes() {
        XCTAssertNil(PowerControl.knownTimeRemaining(-1))
        XCTAssertNil(PowerControl.knownTimeRemaining(-2))
        XCTAssertEqual(PowerControl.knownTimeRemaining(0), 0)
        XCTAssertEqual(PowerControl.knownTimeRemaining(5400), 5400)
    }
}

final class ThermalHistoryTests: XCTestCase {
    private func trend(_ levels: [ThermalLevel], every step: TimeInterval = 5) -> ThermalTrend {
        var history = ThermalHistory()
        for (index, level) in levels.enumerated() {
            history.record(level, at: t0.addingTimeInterval(Double(index) * step))
        }
        return history.trend
    }

    func testTheDirectionOfTravel() {
        XCTAssertEqual(trend([]), .steady)
        XCTAssertEqual(trend([.serious]), .steady)
        XCTAssertEqual(trend([.fair, .fair, .fair]), .steady)
        XCTAssertEqual(trend([.nominal, .nominal, .fair, .serious]), .rising)
        XCTAssertEqual(trend([.nominal, .serious]), .rising)
        XCTAssertEqual(trend([.critical, .serious, .serious, .nominal]), .cooling)
    }

    func testHoveringIsSteadyWhereverItWasLastSeen() {
        XCTAssertEqual(trend([.nominal, .fair, .nominal, .fair]), .steady)
        XCTAssertEqual(trend([.fair, .nominal, .fair, .nominal]), .steady)
    }

    /// A climb an hour ago is not a climb now.
    func testReadingsOlderThanThreeMinutesAreForgotten() {
        XCTAssertEqual(trend([.nominal, .fair, .fair], every: 90), .rising, "the window includes its edge")
        XCTAssertEqual(trend([.nominal, .fair, .fair], every: 91), .steady)
    }

    func testAClockSetBackDoesNotLeaveReadingsBehind() {
        var history = ThermalHistory()
        history.record(.nominal, at: t0.addingTimeInterval(3600))
        history.record(.serious, at: t0)
        XCTAssertEqual(history.trend, .steady)
        XCTAssertEqual(history.earliest, .serious)
    }
}

final class DaemonTelemetryTests: XCTestCase {
    private func evaluate(_ engine: inout SafetyEngine, thermal: ThermalLevel, after: TimeInterval) {
        _ = engine.evaluate(SafetyInputs(thermal: thermal, batteryPercentage: 80, onBattery: false,
                                         lidClosed: true, oldestSessionAge: 60,
                                         now: t0.addingTimeInterval(after)))
    }

    private func session(ownerUID: UInt32) -> Session {
        Session(id: UUID(), kind: .indefinite, owner: ClientID(rawValue: "cli-\(ownerUID)"),
                ownerUID: ownerUID, persistence: .detached, origin: .manual, startedAt: t0,
                triggerID: nil, wakeMode: .clamshell, keepsDisksAwake: false)
    }

    private func telemetry(_ state: BatteryState = battery(60), lidClosed: Bool = false,
                           safety: SafetyEngine = SafetyEngine(config: .default),
                           pending: [Session] = [], userID: UInt32 = 501) -> DaemonTelemetry {
        var queue = LowBatteryResumeQueue()
        queue.capture(pending)
        return DaemonTelemetry(battery: state, secondsUntilEmpty: 4 * 3600,
                               thermalLevel: .fair, lidClosed: lidClosed,
                               safety: safety, pendingResume: queue, userID: userID)
    }

    func testTheReadingsAreCarriedAcross() {
        let snapshot = telemetry(BatteryState(percentage: 99, source: .acPower, isCharged: true))
        XCTAssertEqual(snapshot.batteryPercentage, 99)
        XCTAssertEqual(snapshot.powerSource, .acPower)
        XCTAssertTrue(snapshot.isCharged)
        XCTAssertEqual(snapshot.thermalLevel, .fair)
        XCTAssertNil(snapshot.estimatedMinutesUntilBatteryCutoff)
    }

    /// Shutting the lid raises the cutoff, so it also shortens the headroom.
    func testTheCutoffIsTheOneInForceWithTheLidAsItIs() {
        let open = telemetry(lidClosed: false), shut = telemetry(lidClosed: true)
        XCTAssertEqual(open.effectiveBatteryCutoff, 10)
        XCTAssertEqual(open.estimatedMinutesUntilBatteryCutoff, 200)
        XCTAssertEqual(shut.effectiveBatteryCutoff, 15)
        XCTAssertEqual(shut.estimatedMinutesUntilBatteryCutoff, 180)
    }

    func testPendingResumesAreCountedForTheUserAskingOnly() {
        let pending = [session(ownerUID: 501), session(ownerUID: 501), session(ownerUID: 502)]
        XCTAssertEqual(telemetry(pending: pending, userID: 501).pendingResumeCount, 2)
        XCTAssertEqual(telemetry(pending: pending, userID: 502).pendingResumeCount, 1)
        let stranger = telemetry(pending: pending, userID: 503)
        XCTAssertEqual(stranger.pendingResumeCount, 0)
        XCTAssertNil(stranger.pendingResumeThreshold)
        XCTAssertEqual(telemetry(pending: pending).pendingResumeThreshold,
                       BatteryState.defaultChargedThreshold)
    }

    /// The cooldown runs from recovery, so there is no end time to give until
    /// the Mac has cooled, and a relapse takes it away again.
    func testTheCooldownHasAnEndOnlyOnceTheCauseHasCleared() {
        var engine = SafetyEngine(config: .default)
        XCTAssertNil(telemetry(safety: engine).suppressionReason)

        evaluate(&engine, thermal: .critical, after: 0)
        XCTAssertEqual(telemetry(safety: engine).suppressionReason, .thermal)
        XCTAssertNil(telemetry(safety: engine).triggersSuppressedUntil)

        evaluate(&engine, thermal: .nominal, after: 100)
        evaluate(&engine, thermal: .nominal, after: 200)
        XCTAssertEqual(telemetry(safety: engine).triggersSuppressedUntil, t0.addingTimeInterval(400))

        evaluate(&engine, thermal: .critical, after: 210)
        XCTAssertNil(telemetry(safety: engine).triggersSuppressedUntil)

        evaluate(&engine, thermal: .nominal, after: 220)
        evaluate(&engine, thermal: .nominal, after: 520)
        XCTAssertNil(telemetry(safety: engine).triggersSuppressedUntil)
        XCTAssertNil(telemetry(safety: engine).suppressionReason)
    }

    func testTheTrendComesFromTheEnginesOwnReadings() {
        var engine = SafetyEngine(config: .default)
        evaluate(&engine, thermal: .nominal, after: 0)
        evaluate(&engine, thermal: .fair, after: 5)
        XCTAssertEqual(telemetry(safety: engine).thermalTrend, .rising)
    }
}

final class GatedVerbTrackerTests: XCTestCase {
    private let new = "0.1.0 (21)", newer = "0.1.0 (22)", old = "0.1.0 (20)"

    func testEveryConnectionIsAskedItsVersionFirst() {
        var tracker = GatedVerbTracker()
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .askTheVersionFirst)
        tracker.connected(toVersion: new)
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .send)
        tracker.record(.telemetrySnapshot, sentTo: new, answered: true)
        tracker.disconnected()
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .askTheVersionFirst,
                       "what answers next may be an older build")
    }

    func testAnOldOrUnreadableVersionIsNeverSentAnything() {
        for version in [old, "0.1.0", "", "unknown"] {
            var tracker = GatedVerbTracker()
            tracker.connected(toVersion: version)
            XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .refuse, version)
            XCTAssertEqual(tracker.nextStep(for: .cancelPendingResume), .refuse, version)
        }
    }

    /// The service replaces itself after an update while the app keeps running.
    func testAnOldServiceReplacedByANewOneStartsBeingAsked() {
        var tracker = GatedVerbTracker()
        tracker.connected(toVersion: old)
        tracker.disconnected()
        tracker.connected(toVersion: new)
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .send)
    }

    /// Without this, a build number that overstates the service would cost a
    /// dropped connection on every reconnect.
    func testABuildItNeverWorkedOnIsNotTriedAgainAfterAFailure() {
        var tracker = GatedVerbTracker()
        for _ in 0..<2 {
            tracker.connected(toVersion: new)
            tracker.record(.telemetrySnapshot, sentTo: new, answered: false)
            tracker.disconnected()
        }
        tracker.connected(toVersion: new)
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .refuse)
        XCTAssertEqual(tracker.nextStep(for: .cancelPendingResume), .send, "one verb says nothing of another")
        tracker.connected(toVersion: newer)
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .send)
    }

    func testAServiceThatWorkedAndThenWentAwayIsAskedAgain() {
        var tracker = GatedVerbTracker()
        tracker.connected(toVersion: new)
        tracker.record(.telemetrySnapshot, sentTo: new, answered: true)
        tracker.record(.telemetrySnapshot, sentTo: new, answered: false)
        tracker.disconnected()
        tracker.connected(toVersion: new)
        XCTAssertEqual(tracker.nextStep(for: .telemetrySnapshot), .send)
    }
}

final class TelemetryMenuCopyTests: XCTestCase {
    private func telemetry(percentage: Int? = 64, source: PowerSource = .battery, cutoff: Int? = 15,
                           minutes: Int? = 135, until: Date? = nil, reason: SafetyReason? = nil,
                           pending: Int = 0, threshold: Int? = nil) -> DaemonTelemetry {
        DaemonTelemetry(batteryPercentage: percentage, powerSource: source, isCharged: false,
                        effectiveBatteryCutoff: cutoff, estimatedMinutesUntilBatteryCutoff: minutes,
                        thermalLevel: .nominal, thermalTrend: .steady, lidClosed: false,
                        triggersSuppressedUntil: until, suppressionReason: reason,
                        pendingResumeCount: pending, pendingResumeThreshold: threshold)
    }

    func testAnIdleHealthyMacAddsNothingToTheMenu() {
        let quiet = telemetry()
        XCTAssertNil(menuBatteryHeadroomLine(quiet, sessionsAreLive: false))
        XCTAssertNil(menuPendingResumeLine(quiet))
        XCTAssertNil(menuTriggersPausedLine(quiet, now: t0))
    }

    func testBatteryHeadroom() {
        XCTAssertEqual(menuBatteryHeadroomLine(telemetry(), sessionsAreLive: true),
                       "Battery 64% · ~2h 15m before 15% stop")
        XCTAssertEqual(menuBatteryHeadroomLine(telemetry(percentage: 15, minutes: 0), sessionsAreLive: true),
                       "Battery 15% · under a minute before 15% stop")
        XCTAssertNil(menuBatteryHeadroomLine(telemetry(source: .acPower), sessionsAreLive: true))
        XCTAssertNil(menuBatteryHeadroomLine(telemetry(minutes: nil), sessionsAreLive: true))
        XCTAssertNil(menuBatteryHeadroomLine(telemetry(cutoff: nil), sessionsAreLive: true))
    }

    /// To the quarter hour until the last hour, then to the minute.
    func testBatteryHeadroomIsNoMorePreciseThanTheEstimate() {
        for (minutes, left) in [(-1, "under a minute"), (0, "under a minute"), (1, "~1m"), (58, "~58m"), (59, "~59m"),
                                (60, "~1h"), (67, "~1h"), (68, "~1h 15m"), (192, "~3h 15m"), (238, "~4h")] {
            XCTAssertEqual(menuBatteryHeadroomLine(telemetry(percentage: 100, cutoff: 10, minutes: minutes),
                                                   sessionsAreLive: true),
                           "Battery 100% · \(left) before 10% stop", "\(minutes) minutes")
        }
    }

    func testPendingResume() {
        XCTAssertEqual(menuPendingResumeLine(telemetry(percentage: 82, pending: 1, threshold: 100)),
                       "Paused for low battery — resumes at 100% on AC (82% now)")
        XCTAssertEqual(menuPendingResumeLine(telemetry(percentage: nil, pending: 2, threshold: 80)),
                       "Paused for low battery — resumes at 80% on AC")
    }

    func testTriggersPaused() {
        func line(_ seconds: TimeInterval, _ reason: SafetyReason) -> String? {
            menuTriggersPausedLine(telemetry(until: t0.addingTimeInterval(seconds), reason: reason), now: t0)
        }
        XCTAssertEqual(line(160, .thermal), "Triggers paused for 2m 40s (overheating cooldown)")
        XCTAssertEqual(line(60, .lowBattery), "Triggers paused for 1m (low battery cooldown)")
        XCTAssertEqual(line(0.4, .maxDuration), "Triggers paused for 1s (time limit cooldown)")
        XCTAssertNil(line(0, .thermal))
        XCTAssertNil(line(-5, .thermal))
        XCTAssertNil(menuTriggersPausedLine(telemetry(reason: .thermal), now: t0), "still overheating")
    }

    func testCompactDurations() {
        for (seconds, text) in [(0, "0s"), (30, "30s"), (60, "1m"), (160, "2m 40s"),
                                (3600, "1h"), (3661, "1h 1m"), (8100, "2h 15m"), (90_000, "25h")] {
            XCTAssertEqual(compactDurationText(TimeInterval(seconds)), text)
        }
        XCTAssertEqual(compactDurationText(-5), "0s")
    }
}
