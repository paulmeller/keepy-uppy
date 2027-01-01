import XCTest
@testable import KeepyUppy

final class DaemonReloadTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func decide(running: String = "0.1.9 (19)", onDisk: String? = "20", sessions: Int = 0,
                        unfinished: Bool = false, signed: Bool = true) -> DaemonReload.Decision {
        DaemonReload.decide(runningVersionText: running, buildOnDisk: onDisk,
                            activeSessionCount: sessions, holdsUnfinishedBusiness: unfinished,
                            isValidlySigned: { signed })
    }

    func testANewerSignedBuildOnAnIdleMacReloads() {
        XCTAssertEqual(decide(), .reload)
        XCTAssertEqual(decide(running: "0.1.9 (99)", onDisk: "100"), .reload, "compared as numbers, not text")
    }

    func testTheSameOrAnOlderBuildDoesNot() {
        XCTAssertEqual(decide(onDisk: "19"), .upToDate)
        XCTAssertEqual(decide(onDisk: "18"), .upToDate)
    }

    /// The one that matters most: an update must never let a held Mac sleep.
    func testALiveSessionOrUnfinishedBusinessDefersIt() {
        XCTAssertEqual(decide(sessions: 1), .deferred)
        XCTAssertEqual(decide(unfinished: true), .deferred)
        XCTAssertEqual(decide(sessions: 1, signed: false), .deferred)
    }

    func testABuildThatIsNotOursIsRejected() {
        XCTAssertEqual(decide(signed: false), .rejected)
    }

    func testAnUnreadableNumberOnEitherSideIsNotAReasonToExit() {
        XCTAssertEqual(decide(onDisk: nil), .unknown)
        XCTAssertEqual(decide(onDisk: "1.2"), .unknown)
        XCTAssertEqual(decide(onDisk: ""), .unknown)
        XCTAssertEqual(decide(running: "0.1.9"), .unknown)
    }

    func testTheSignatureIsCheckedOnlyWhenItDecidesSomething() {
        var checks = 0
        for (onDisk, sessions) in [("19", 0), ("20", 1), (nil, 0)] as [(String?, Int)] {
            _ = DaemonReload.decide(runningVersionText: "0.1.9 (19)", buildOnDisk: onDisk,
                                    activeSessionCount: sessions, holdsUnfinishedBusiness: false,
                                    isValidlySigned: { checks += 1; return true })
        }
        XCTAssertEqual(checks, 0)
    }

    // MARK: Reading the disk

    /// `Bundle` would pass the first half of this and fail the second.
    func testTheBuildNumberIsReadAgainAfterTheBundleIsReplaced() throws {
        let bundle = NSTemporaryDirectory() + "ku-reload-\(UUID().uuidString).app"
        defer { try? FileManager.default.removeItem(atPath: bundle) }
        try FileManager.default.createDirectory(atPath: bundle + "/Contents", withIntermediateDirectories: true)
        let plist = URL(fileURLWithPath: bundle + "/Contents/Info.plist")

        XCTAssertNil(DaemonReload.buildNumber(inBundleAt: bundle))
        for build in ["19", "20"] {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": build],
                                               format: .binary, options: 0).write(to: plist)
            XCTAssertEqual(DaemonReload.buildNumber(inBundleAt: bundle), build)
        }
        try Data("<plist><dict>".utf8).write(to: plist)
        XCTAssertNil(DaemonReload.buildNumber(inBundleAt: bundle), "half written")
    }

    /// The two numbers come from different places; this pins that a real build
    /// produces both in a form `decide` can compare.
    func testThisVeryBuildIsUpToDateWithItself() {
        XCTAssertEqual(decide(running: bundleVersionText(of: .main),
                              onDisk: DaemonReload.buildNumber(inBundleAt: Bundle.main.bundlePath)), .upToDate)
    }

    // MARK: Cadence

    func testItLooksOnceAMinuteUntilAnUpdateIsWaiting() {
        var cadence = DaemonReload.Cadence()
        XCTAssertTrue(cadence.isDue(at: t0))
        for settled in [DaemonReload.Decision.upToDate, .unknown, .rejected] {
            cadence.record(settled, at: t0)
            XCTAssertFalse(cadence.isDue(at: t0.addingTimeInterval(55)), "\(settled)")
            XCTAssertTrue(cadence.isDue(at: t0.addingTimeInterval(60)), "\(settled)")
        }
        cadence.record(.deferred, at: t0)
        XCTAssertTrue(cadence.isDue(at: t0.addingTimeInterval(5)), "the next tick after the session ends")
        cadence.record(.upToDate, at: t0)
        XCTAssertFalse(cadence.isDue(at: t0.addingTimeInterval(5)))
    }

    func testAClockSetBackDoesNotPostponeTheNextLook() {
        var cadence = DaemonReload.Cadence()
        cadence.record(.upToDate, at: t0)
        XCTAssertTrue(cadence.isDue(at: t0.addingTimeInterval(-3600)))
    }
}
