import XCTest
@testable import KeepyUppy

final class SSHSessionObserverTests: XCTestCase {
    private final class FakeReader: LoginRecordReader {
        var result: LoginRecordReading
        var reads = 0
        init(_ result: LoginRecordReading) { self.result = result }
        func read() -> LoginRecordReading { reads += 1; return result }
    }

    private func reading(_ result: LoginRecordReading, alive: Bool = true) -> ConditionReading {
        SystemSSHSessionObserver(reader: FakeReader(result), isAlive: { _ in alive }).hasIncomingSession()
    }

    func testOnlyALoginFromAnotherMachineCounts() {
        XCTAssertEqual(reading(.logins([LoginRecord(host: "", pid: 1), LoginRecord(host: "10.0.0.4", pid: 2)])),
                       .present)
        XCTAssertEqual(reading(.logins([LoginRecord(host: "", pid: 1)])), .absent,
                       "a Terminal window is a login with no host")
        XCTAssertEqual(reading(.logins([LoginRecord(host: ":0", pid: 1)])), .absent)
        XCTAssertEqual(reading(.logins([])), .absent)
    }

    func testUnreadableRecordsAreUndetermined() {
        XCTAssertEqual(reading(.unavailable), .undetermined)
    }

    /// A killed `sshd` leaves its record behind, and that record must not hold
    /// this Mac awake until the next restart.
    func testARecordWhoseProcessIsGoneDoesNotCount() {
        XCTAssertEqual(reading(.logins([LoginRecord(host: "10.0.0.4", pid: 2)]), alive: false), .absent)
    }

    func testTheRecordsAreReadOncePerTick() {
        let reader = FakeReader(.logins([]))
        let observer = SystemSSHSessionObserver(reader: reader, isAlive: { _ in true })
        _ = observer.hasIncomingSession()
        _ = observer.hasIncomingSession()
        XCTAssertEqual(reader.reads, 1)
    }

    func testProcessExistenceIncludesProcessesOwnedByOthers() {
        XCTAssertTrue(SystemSSHSessionObserver.processExists(getpid()))
        XCTAssertTrue(SystemSSHSessionObserver.processExists(1), "launchd is there, and not ours")
    }
}

final class ThroughputObserverTests: XCTestCase {
    private final class FakeSampler: ByteCounterSampling {
        var samples: [ByteCounterSample?]
        init(_ samples: [ByteCounterSample?]) { self.samples = samples }
        func sample() -> ByteCounterSample? { samples.removeFirst() }
    }

    private func at(_ uptime: TimeInterval, _ counters: [String: UInt64]) -> ByteCounterSample {
        ByteCounterSample(counters: counters, uptime: uptime)
    }

    private func readings(_ samples: [ByteCounterSample?]) -> [ThroughputReading] {
        let observer = SystemThroughputObserver(sampler: FakeSampler(samples))
        return samples.map { _ in observer.currentRate() }
    }

    func testTheRateIsTheSumOfEverySourceOverTheElapsedTime() {
        XCTAssertEqual(readings([at(10, ["en0/in": 1_000, "en0/out": 0]),
                                 at(15, ["en0/in": 6_000, "en0/out": 5_000])]),
                       [.undetermined, .rate(bytesPerSecond: 2_000)])
    }

    func testAFailedReadIsUndeterminedAndTheNextOneMeasuresAcrossTheGap() {
        XCTAssertEqual(readings([at(0, ["a": 0]), nil, at(10, ["a": 1_000])]),
                       [.undetermined, .undetermined, .rate(bytesPerSecond: 100)])
    }

    /// Hidden in a total, because the other source moved further than the wrap.
    func testAWrappedCounterIsUndeterminedEvenWhenTheTotalWentUp() {
        XCTAssertEqual(readings([at(0, ["a": 4_000_000_000, "b": 0]),
                                 at(5, ["a": 100, "b": 9_000_000_000]),
                                 at(10, ["a": 600, "b": 9_000_000_000])]),
                       [.undetermined, .undetermined, .rate(bytesPerSecond: 100)])
    }

    func testNoElapsedTimeIsUndetermined() {
        XCTAssertEqual(readings([at(5, ["a": 0]), at(5, ["a": 10])]), [.undetermined, .undetermined])
    }

    /// A disk plugged in mid-session arrives with a lifetime counter, which is
    /// not traffic in this interval.
    func testANewSourceIsLeftOutUntilItHasAPredecessor() {
        XCTAssertEqual(readings([at(0, ["a": 0]),
                                 at(1, ["a": 100, "new": 5_000_000]),
                                 at(2, ["a": 200, "new": 5_000_300])]),
                       [.undetermined, .rate(bytesPerSecond: 100), .rate(bytesPerSecond: 400)])
    }

    func testNoSourcesAtAllIsQuietButEntirelyNewOnesAreUndetermined() {
        XCTAssertEqual(readings([at(0, ["a": 0]), at(1, [:]), at(2, ["b": 7])]),
                       [.undetermined, .rate(bytesPerSecond: 0), .undetermined])
    }

    // MARK: - The live samplers

    func testTheLiveInterfaceSamplerLeavesOutLoopback() throws {
        let sample = try XCTUnwrap(InterfaceByteSampler().sample())
        XCTAssertFalse(sample.counters.keys.contains { $0.hasPrefix("lo0/") })
        XCTAssertGreaterThan(sample.uptime, 0)
    }

    func testTheLiveDiskSamplerFindsTheDiskThisMacStartedFrom() throws {
        guard let sample = BlockStorageByteSampler().sample() else {
            throw XCTSkip("no block storage statistics here (some virtual machines)")
        }
        XCTAssertTrue(sample.counters.contains { $0.key.hasSuffix("/read") && $0.value > 0 })
    }
}

final class SmartTriggerPresetTests: XCTestCase {
    func testThePresetsAreTheseFourRules() {
        XCTAssertEqual(SmartTriggerPreset.allCases.map(\.condition),
                       [.sshSessionActive, .networkBusy(minKBps: 500), .diskBusy(minMBps: 5),
                        .processRunning(processName: "xcodebuild")])
        XCTAssertEqual(SmartTriggerPreset.allCases.map(\.title),
                       ["Incoming SSH connections", "Large uploads & downloads",
                        "Disk backups & builds", "Xcode builds"])
    }

    func testEveryPresetMakesAnEnabledRuleThatEndsWithItsCondition() {
        for preset in SmartTriggerPreset.allCases {
            let rule = preset.makeRule()
            XCTAssertTrue(rule.enabled)
            XCTAssertEqual(rule.effect, TriggerEffect.default(for: rule.condition))
            XCTAssertEqual(rule.effect.lifetime, .whileConditionHolds)
            XCTAssertNotEqual(preset.makeRule().id, rule.id)
        }
    }

    func testAPresetIsCoveredByItsOwnRuleEvenSwitchedOffAndByNoOther() {
        for preset in SmartTriggerPreset.allCases {
            var rule = preset.makeRule()
            rule.enabled = false
            XCTAssertTrue(preset.isCovered(by: [rule]))
            XCTAssertFalse(preset.isCovered(by: SmartTriggerPreset.allCases
                .filter { $0 != preset }.map { $0.makeRule() }))
        }
        XCTAssertFalse(SmartTriggerPreset.largeTransfers.isCovered(by: [
            TriggerRule(id: UUID(), condition: .networkBusy(minKBps: 900), defaultKind: .indefinite,
                        enabled: true, effect: TriggerEffect.default(for: .networkBusy(minKBps: 900))),
        ]), "a different threshold is a different rule")
    }

    func testAddingAPresetTwiceAddsItOnce() {
        var rules: [TriggerRule] = []
        SmartTriggerPreset.incomingSSH.add(to: &rules)
        SmartTriggerPreset.incomingSSH.add(to: &rules)
        SmartTriggerPreset.diskActivity.add(to: &rules)
        XCTAssertEqual(rules.map(\.condition), [SmartTriggerPreset.incomingSSH, .diskActivity].map(\.condition))
    }

    func testTheDefaultThresholdsAreInsideTheirRanges() {
        XCTAssertTrue(ThroughputThreshold.networkKBps.contains(ThroughputThreshold.defaultNetworkKBps))
        XCTAssertTrue(ThroughputThreshold.diskMBps.contains(ThroughputThreshold.defaultDiskMBps))
    }
}
