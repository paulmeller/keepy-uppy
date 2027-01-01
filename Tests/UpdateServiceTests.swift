import XCTest
@testable import KeepyUppy

final class UpdateServiceTests: XCTestCase {
    func testAppInfoPlistConfiguresSparkleFeedAndValidPublicKey() {
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["SUFeedURL"] as? String, UpdateFeed.appcastURL)
        XCTAssertEqual(info["SUEnableAutomaticChecks"] as? Bool, true)

        let key = info["SUPublicEDKey"] as? String ?? ""
        XCTAssertFalse(key.isEmpty, "SUPublicEDKey must be set in Info.plist")
        let decoded = Data(base64Encoded: key)
        XCTAssertEqual(decoded?.count, 32, "Ed25519 public key must decode to 32 bytes")
    }

    /// Both, because Sparkle will not start with the first and not the second, so
    /// dropping either one ends updates for everybody.
    func testTheFeedItselfHasToBeSigned() {
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
    }

    func testUpdatesFootnoteDisclosesGitHubAndThatTheDaemonReloadsItself() {
        let note = UpdateFeed.updatesFootnote.lowercased()
        XCTAssertTrue(note.contains("github"), note)
        XCTAssertTrue(note.contains("background service"), note)
        XCTAssertTrue(note.contains("no restart needed"), note)
        // The daemon being replaced is the one that has to know how, and the
        // ones up to 0.1.9 do not.
        XCTAssertTrue(note.contains("0.1.9"), note)
    }

    @MainActor
    func testUpdateServiceDoesNotStartLiveSchedulerUnderTests() {
        XCTAssertTrue(PreferencesSuite.isRunningTests)
        // Constructing with default startingUpdater (!isRunningTests == false)
        // must not start Sparkle or touch the network.
        let service = UpdateService()
        XCTAssertFalse(service.canCheckForUpdates,
                       "an unstarted updater under XCTest must stay inert")
    }
}
