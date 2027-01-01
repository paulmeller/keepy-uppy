import XCTest
@testable import KeepyUppy

final class OnboardingFlowTests: XCTestCase {
    func testItIsShownOnlyWhenThereIsSomethingToSetUp() {
        for service in [OnboardingService.State.notEnabled, .needsApproval] {
            XCTAssertTrue(OnboardingFlow.shouldShow(service: service, isRunningTests: false, isFinished: false))
        }
        XCTAssertFalse(OnboardingFlow.shouldShow(service: .running, isRunningTests: false, isFinished: false),
                       "somebody already set up must not be greeted after an update")
    }

    func testItIsNeverShownTwiceOrUnderTest() {
        for service in [OnboardingService.State.notEnabled, .needsApproval, .running] {
            XCTAssertFalse(OnboardingFlow.shouldShow(service: service, isRunningTests: false, isFinished: true))
            XCTAssertFalse(OnboardingFlow.shouldShow(service: service, isRunningTests: true, isFinished: false))
        }
    }

    @MainActor
    func testTheControllerOpensNoWindowInThisProcess() {
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
        let controller = OnboardingWindowController()
        controller.showIfNeeded()
        XCTAssertNil(controller.window)
        XCTAssertFalse(OnboardingPreference.isFinished, "not showing it is not finishing it")
    }

    @MainActor
    func testClosingTheWindowCountsAsFinished() {
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
        OnboardingWindowController().windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertTrue(OnboardingPreference.isFinished)
    }

    func testTheStepsRunInOrderAndStop() {
        XCTAssertEqual(OnboardingStep.backgroundService.next, .smartSetup)
        XCTAssertEqual(OnboardingStep.smartSetup.next, .ready)
        XCTAssertNil(OnboardingStep.ready.next)
    }

    func testEachStepLeadsBackToTheOneBefore() {
        XCTAssertNil(OnboardingStep.backgroundService.previous)
        XCTAssertEqual(OnboardingStep.smartSetup.previous, .backgroundService)
        XCTAssertEqual(OnboardingStep.ready.previous, .smartSetup)
    }

    func testOnlyTheFirstStepWaitsForTheService() {
        for service in [OnboardingService.State.notEnabled, .needsApproval] {
            XCTAssertFalse(OnboardingStep.backgroundService.canContinue(service))
            XCTAssertTrue(OnboardingStep.smartSetup.canContinue(service))
            XCTAssertTrue(OnboardingStep.ready.canContinue(service))
        }
        XCTAssertTrue(OnboardingStep.backgroundService.canContinue(.running))
    }

    func testEveryStepHasATitle() {
        XCTAssertEqual(Set(OnboardingStep.allCases.map(onboardingTitle)).count, OnboardingStep.allCases.count)
    }
}

final class OnboardingSetupTests: XCTestCase {
    private var home = ""
    private let files = FileManager.default
    private var installer: AgentHookInstaller {
        AgentHookInstaller(home: home, environment: [:], cliPath: home + "/keepy-uppy")
    }

    override func setUpWithError() throws {
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
        home = NSTemporaryDirectory() + "ku-onboarding-" + UUID().uuidString
        try files.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        XCTAssertTrue(files.createFile(atPath: home + "/keepy-uppy", contents: Data("#!/bin/sh\n".utf8),
                                       attributes: [.posixPermissions: 0o755]))
    }

    override func tearDownWithError() throws { try files.removeItem(atPath: home) }

    func testOnlyToolsOnThisMacThatAreNotSetUpAreOffered() throws {
        XCTAssertEqual(OnboardingOffers(installer: installer, hasBattery: true).tools, [.claudeCode])
        try installer.apply(installer.plan(.install, .claudeCode), now: Date())
        XCTAssertEqual(OnboardingOffers(installer: installer, hasBattery: true).tools, [])
    }

    func testAutoResumeIsOnlyOfferedWithABattery() {
        XCTAssertTrue(OnboardingOffers(installer: installer, hasBattery: true).autoResume)
        XCTAssertFalse(OnboardingOffers(installer: installer, hasBattery: false).autoResume)
    }

    func testNothingIsTickedForANewUser() {
        XCTAssertEqual(OnboardingChoices.current(),
                       OnboardingChoices(tools: [], autoResume: false, notifyOnSafetyStop: false))
    }

    func testChoicesAreCarriedOut() {
        let choices = OnboardingChoices(tools: [.claudeCode], autoResume: true, notifyOnSafetyStop: true)
        XCTAssertEqual(choices.apply(with: installer, now: Date()), [])
        XCTAssertEqual(installer.status(.claudeCode), .installed)
        XCTAssertTrue(SafetyConfigStore.load().resumeWhenBatteryCharged)
        XCTAssertTrue(SessionNotificationPreference.load().onSafetyStop)
    }

    func testTickingNothingChangesNothing() {
        XCTAssertEqual(OnboardingChoices.current().apply(with: installer, now: Date()), [])
        XCTAssertEqual(installer.status(.claudeCode), .notInstalled)
        XCTAssertEqual(SafetyConfigStore.load(), .default)
        XCTAssertFalse(SessionNotificationPreference.load().wantsAnything)
    }

    func testAnUnreadableSettingsFileIsReportedAndTheRestStillHappens() throws {
        try Data("not json".utf8).write(to: URL(fileURLWithPath: home + "/.claude/settings.json"))
        let choices = OnboardingChoices(tools: [.claudeCode, .codex], autoResume: true, notifyOnSafetyStop: false)
        let problems = choices.apply(with: installer, now: Date())
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(problems[0].contains("Claude Code"), problems[0])
        XCTAssertEqual(installer.status(.codex), .installed)
        XCTAssertTrue(SafetyConfigStore.load().resumeWhenBatteryCharged)
    }
}
