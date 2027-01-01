import XCTest
@testable import KeepyUppy

/// Stands in for the Keychain.
private final class InMemorySecrets: AlertSecretStoring {
    private var stored: [AlertProvider: AlertSecret] = [:]
    func secret(for provider: AlertProvider) throws -> AlertSecret? { stored[provider] }
    func save(_ secret: AlertSecret, for provider: AlertProvider) throws {
        stored[provider] = secret.isEmpty ? nil : secret
    }
}

final class AlertPresetsTests: XCTestCase {
    private let stop = AlertEvent.safetyStop(.thermal)
    private let slackURL = "https://hooks.slack.com/services/T0/B0/abc"
    private let discordURL = "https://discord.com/api/webhooks/123/abc"

    override func setUp() {
        super.setUp()
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
    }

    private func config(_ provider: AlertProvider) -> AlertConfig {
        var config = AlertConfig()
        config.isEnabled = true
        config.provider = provider
        config.ntfyTopic = "my-mac_1"
        config.telegramChatID = "-100123"
        return config
    }

    private func secret(_ provider: AlertProvider) -> AlertSecret {
        switch provider {
        case .ntfy: return AlertSecret(token: "tk_abc")
        case .pushover: return AlertSecret(token: "app", userKey: "user")
        case .slack: return AlertSecret(token: slackURL)
        case .discord: return AlertSecret(token: discordURL)
        case .telegram: return AlertSecret(token: "123:AB-c_d")
        }
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func assertProblem(_ expected: AlertConfigProblem, _ config: AlertConfig, _ secret: AlertSecret,
                               line: UInt = #line) {
        XCTAssertThrowsError(try AlertPayloadBuilder.request(for: stop, config: config, secret: secret), line: line) {
            XCTAssertEqual($0 as? AlertConfigProblem, expected, line: line)
        }
    }

    // MARK: Requests

    func testEveryProviderPostsJSONOverHTTPSForEveryEvent() throws {
        let events: [AlertEvent] = [.sessionEnded(name: "make", duration: 90, exitCode: 0),
                                    .agentWaiting(tool: "claude-code"), .safetyWarning(.lowBattery, secondsLeft: 55),
                                    stop, .autoResumed]
        XCTAssertEqual(Set(events.map(\.kind)), Set(AlertEvent.Kind.allCases))
        for provider in AlertProvider.allCases {
            for event in events {
                let request = try AlertPayloadBuilder.request(for: event, config: config(provider), secret: secret(provider))
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.scheme, "https")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
                XCTAssertFalse(try body(request).isEmpty)
            }
        }
    }

    func testNtfy() throws {
        let request = try AlertPayloadBuilder.request(for: stop, config: config(.ntfy), secret: secret(.ntfy))
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy.sh")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tk_abc")
        let body = try body(request)
        XCTAssertEqual(body["topic"] as? String, "my-mac_1")
        XCTAssertEqual(body["title"] as? String, "Stopped: this Mac is too hot")
        XCTAssertEqual(body["priority"] as? Int, 5)
        XCTAssertEqual(body["tags"] as? [String], ["octagonal_sign"])

        let ordinary = try AlertPayloadBuilder.request(for: .autoResumed, config: config(.ntfy), secret: AlertSecret())
        XCTAssertNil(ordinary.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(try self.body(ordinary)["priority"] as? Int, 3)
    }

    func testPushover() throws {
        let request = try AlertPayloadBuilder.request(for: stop, config: config(.pushover), secret: secret(.pushover))
        XCTAssertEqual(request.url?.absoluteString, "https://api.pushover.net/1/messages.json")
        let body = try body(request)
        XCTAssertEqual(body["token"] as? String, "app")
        XCTAssertEqual(body["user"] as? String, "user")
        XCTAssertEqual(body["priority"] as? Int, 1)
    }

    func testSlackEscapesItsMarkup() throws {
        let event = AlertEvent.sessionEnded(name: "<!channel> & co", duration: nil, exitCode: nil)
        let request = try AlertPayloadBuilder.request(for: event, config: config(.slack), secret: secret(.slack))
        XCTAssertEqual(request.url?.absoluteString, slackURL)
        let body = try body(request)
        let text = try XCTUnwrap(body["text"] as? String)
        XCTAssertTrue(text.hasPrefix("&lt;!channel&gt; &amp; co finished"), text)
        let blocks = try XCTUnwrap(body["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["header", "section"])
        XCTAssertEqual((blocks[1]["text"] as? [String: String])?["type"], "mrkdwn")
    }

    func testDiscordCannotPingAnyone() throws {
        let event = AlertEvent.sessionEnded(name: "**@everyone**", duration: nil, exitCode: nil)
        let request = try AlertPayloadBuilder.request(for: event, config: config(.discord), secret: secret(.discord))
        XCTAssertEqual(request.url?.absoluteString, discordURL)
        let body = try body(request)
        XCTAssertEqual((body["allowed_mentions"] as? [String: [String]]), ["parse": []])
        let embed = try XCTUnwrap((body["embeds"] as? [[String: Any]])?.first)
        XCTAssertEqual(embed["title"] as? String, #"\*\*@everyone\*\* finished"#)
    }

    func testTelegram() throws {
        let event = AlertEvent.sessionEnded(name: "a<b", duration: 3_600, exitCode: 2)
        let request = try AlertPayloadBuilder.request(for: event, config: config(.telegram), secret: secret(.telegram))
        XCTAssertEqual(request.url?.absoluteString, "https://api.telegram.org/bot123:AB-c_d/sendMessage")
        let body = try body(request)
        XCTAssertEqual(body["chat_id"] as? String, "-100123")
        XCTAssertEqual(body["parse_mode"] as? String, "HTML")
        XCTAssertEqual(body["text"] as? String, "<b>a&lt;b failed</b>\nIt ran for 1h. Exit code 2.")
    }

    // MARK: What is refused

    func testPlainHTTPIsOnlyForAServerOnThisMac() throws {
        for address in ["http://localhost:8080", "http://127.0.0.1", "http://[::1]:80", "https://ntfy.example.com/"] {
            XCTAssertNoThrow(try AlertPayloadBuilder.ntfyURL(address), address)
        }
        for address in ["http://ntfy.sh", "http://localhost.example.com", "http://127.0.0.1.nip.io",
                        "http://192.168.1.2", "ftp://ntfy.sh", "file:///etc/passwd"] {
            XCTAssertThrowsError(try AlertPayloadBuilder.ntfyURL(address), address)
        }
        for address in ["", "ntfy.sh", "https://", "https://me:pw@ntfy.sh", "https://ntfy.sh/topic", "https://ntfy.sh?a=b"] {
            XCTAssertThrowsError(try AlertPayloadBuilder.ntfyURL(address), address) {
                XCTAssertEqual($0 as? AlertConfigProblem, .badNtfyServer, address)
            }
        }
    }

    func testWebhooksMustBelongToTheirService() {
        for address in ["", "https://example.com/services/a", "https://hooks.slack.com", "https://hooks.slack.com/",
                        "https://hooks.slack.com.example.com/services/a", "https://hooks.slack.com@example.com/a",
                        "https://a@hooks.slack.com/services/a", "https://hooks.slack.com:8443/services/a"] {
            assertProblem(.badSlackURL, config(.slack), AlertSecret(token: address))
        }
        assertProblem(.insecureURL, config(.slack), AlertSecret(token: "http://hooks.slack.com/services/a"))
        assertProblem(.badDiscordURL, config(.discord), AlertSecret(token: "https://discord.com/channels/1"))
        assertProblem(.badDiscordURL, config(.discord), AlertSecret(token: slackURL))
        assertProblem(.insecureURL, config(.discord), AlertSecret(token: "http://discord.com/api/webhooks/1/a"))
    }

    func testBadNamesAndTokens() {
        for topic in ["", "a b", "a/b", "é", String(repeating: "a", count: 65)] {
            var config = config(.ntfy)
            config.ntfyTopic = topic
            assertProblem(.badNtfyTopic, config, AlertSecret())
        }
        assertProblem(.badPushoverKeys, config(.pushover), AlertSecret(token: "app"))
        assertProblem(.badPushoverKeys, config(.pushover), AlertSecret(userKey: "user"))
        for token in ["", "123", "123:", ":abc", "123:a/../b", "123:a?b", "12:3:4", "a:b"] {
            assertProblem(.badTelegramToken, config(.telegram), AlertSecret(token: token))
        }
        for chat in ["", "-", "@", "name", "12 3"] {
            var config = config(.telegram)
            config.telegramChatID = chat
            assertProblem(.badTelegramChat, config, secret(.telegram))
        }
    }

    func testNoProblemRepeatsACredential() {
        for problem in AlertConfigProblem.allCases {
            XCTAssertFalse(problem.message.isEmpty)
        }
        XCTAssertThrowsError(try AlertPayloadBuilder.request(
            for: stop, config: config(.slack), secret: AlertSecret(token: "https://example.com/hunter2"))) {
            XCTAssertFalse(($0 as? AlertConfigProblem)?.message.contains("hunter2") ?? true)
        }
    }

    // MARK: Words

    func testAFailedCommandSaysSo() {
        let failed = AlertMessage(.sessionEnded(name: "make", duration: 90, exitCode: 2))
        XCTAssertEqual(failed.title, "make failed")
        XCTAssertEqual(failed.body, "It ran for 1m 30s. Exit code 2.")
        XCTAssertEqual(failed.urgency, .high)
        XCTAssertEqual(AlertMessage(.sessionEnded(name: nil, duration: nil, exitCode: nil)).title,
                       "A keep-awake session ended")
    }

    func testAToolIsCalledByItsName() {
        XCTAssertEqual(AlertMessage(.agentWaiting(tool: "claude-code")).title, "Claude Code is waiting for you")
        XCTAssertEqual(AlertMessage(.agentWaiting(tool: "my-bot")).title, "my-bot is waiting for you")
    }

    func testTheTestAlertSaysItIsATest() {
        XCTAssertTrue(AlertMessage.test.title.contains("test"))
    }

    // MARK: Settings

    func testAlertsAreOffUntilTurnedOn() {
        XCTAssertFalse(AlertConfigStore.load().isEnabled)
        for kind in AlertEvent.Kind.allCases { XCTAssertFalse(AlertConfig().wants(kind)) }
    }

    func testTheConfigurationSurvivesBeingSaved() {
        var saved = config(.telegram)
        saved.events = [.safetyStop]
        AlertConfigStore.save(saved)
        XCTAssertEqual(AlertConfigStore.load(), saved)
        XCTAssertTrue(saved.wants(.safetyStop))
        XCTAssertFalse(saved.wants(.sessionEnded))
    }

    func testAnotherBuildsConfigurationIsReadAsFarAsPossible() throws {
        func decode(_ json: String) throws -> AlertConfig {
            try JSONDecoder().decode(AlertConfig.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"isEnabled":true,"provider":"slack","events":["safetyStop","moonrise"]}"#).events,
                       [.safetyStop])
        XCTAssertFalse(try decode(#"{"isEnabled":true,"provider":"pigeon"}"#).isEnabled)
        XCTAssertEqual(try decode("{}"), AlertConfig())
    }

    func testEachProviderKeepsItsOwnSecret() throws {
        let secrets = InMemorySecrets()
        try secrets.save(secret(.pushover), for: .pushover)
        XCTAssertEqual(try secrets.secret(for: .pushover), secret(.pushover))
        XCTAssertNil(try secrets.secret(for: .slack))
        try secrets.save(AlertSecret(), for: .pushover)
        XCTAssertNil(try secrets.secret(for: .pushover))
    }

    func testTheRealKeychainAndNetworkAreOutOfReachOfTests() {
        XCTAssertThrowsError(try KeychainSecretStore().secret(for: .ntfy)) {
            XCTAssertEqual($0 as? KeychainSecretStore.Failure, .refusedUnderTest)
        }
        XCTAssertThrowsError(try KeychainSecretStore().save(secret(.ntfy), for: .ntfy))
        let refused = expectation(description: "refused")
        AlertSender(secrets: InMemorySecrets()).send(.test, config: config(.ntfy)) {
            XCTAssertNotNil($0)
            refused.fulfill()
        }
        wait(for: [refused], timeout: 1)
    }

    func testEveryEventAndCredentialHasALabel() {
        XCTAssertEqual(Set(AlertEvent.Kind.allCases.map(alertEventTitle)).count, AlertEvent.Kind.allCases.count)
        for provider in AlertProvider.allCases { XCTAssertFalse(alertTokenTitle(provider).isEmpty) }
        XCTAssertEqual(searchSettings("pushover").first?.title, alertPresetsTitle)
    }

    func testATestCanBeSentOnceEverythingTheServiceNeedsIsFilledIn() {
        func canSend(_ provider: AlertProvider, token: String = "", userKey: String = "",
                     _ change: (inout AlertConfig) -> Void = { _ in }) -> Bool {
            var config = AlertConfig()
            config.isEnabled = true
            config.provider = provider
            change(&config)
            return alertCanSendTest(config: config, secret: AlertSecret(token: token, userKey: userKey))
        }
        XCTAssertFalse(canSend(.ntfy))
        XCTAssertTrue(canSend(.ntfy) { $0.ntfyTopic = "topic" }, "its token is optional")
        XCTAssertFalse(canSend(.ntfy) { $0.ntfyTopic = "topic"; $0.ntfyServer = " " })
        XCTAssertFalse(canSend(.pushover, token: "token"))
        XCTAssertFalse(canSend(.pushover, userKey: "user"))
        XCTAssertTrue(canSend(.pushover, token: "token", userKey: "user"))
        XCTAssertFalse(canSend(.telegram, token: "1:a"))
        XCTAssertTrue(canSend(.telegram, token: "1:a") { $0.telegramChatID = "42" })
        for provider in [AlertProvider.slack, .discord] {
            XCTAssertFalse(canSend(provider, token: " \n"))
            XCTAssertTrue(canSend(provider, token: "https://example.com"),
                          "a wrong address is explained by sending, not by a dead button")
            XCTAssertFalse(canSend(provider, token: "https://example.com") { $0.isEnabled = false })
        }
    }
}

final class AlertTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var tracker = AlertTracker(ownerUID: 501)
    private var config = AlertConfig()

    override func setUp() {
        super.setUp()
        tracker = AlertTracker(ownerUID: 501)
        config = AlertConfig()
        config.isEnabled = true
    }

    private func session(_ kind: SessionKind = .indefinite, uid: UInt32 = 501, startedAt: Date? = nil) -> Session {
        Session(id: UUID(), kind: kind, owner: ClientID(rawValue: "app"), ownerUID: uid,
                persistence: .detached, origin: .manual, startedAt: startedAt ?? t0.addingTimeInterval(-3_600),
                triggerID: nil, wakeMode: .clamshell, keepsDisksAwake: false)
    }

    private func telemetry(waiting: Int = 0, stopping: SafetyReason? = nil, at: Date? = nil) -> DaemonTelemetry {
        DaemonTelemetry(batteryPercentage: 50, powerSource: .battery, isCharged: false,
                        effectiveBatteryCutoff: 10, estimatedMinutesUntilBatteryCutoff: nil,
                        thermalLevel: .nominal, thermalTrend: .steady, lidClosed: false,
                        triggersSuppressedUntil: nil, suppressionReason: nil,
                        pendingResumeCount: waiting, pendingResumeThreshold: nil,
                        pendingStopReason: stopping, pendingStopAt: at)
    }

    private func record(_ sessions: [Session] = [], ended: [Session] = [], claimed: Set<UUID> = [],
                        stops: [SafetyStopRecord] = [], _ telemetry: DaemonTelemetry? = nil,
                        after seconds: TimeInterval = 0) -> [AlertEvent] {
        tracker.record(sessions: sessions, ended: ended, announcedElsewhere: claimed, stops: stops,
                       telemetry: telemetry, config: config, now: t0.addingTimeInterval(seconds))
    }

    private func stopped(_ session: Session, _ reason: SafetyReason = .thermal) -> SafetyStopRecord {
        SafetyStopRecord(sessionID: session.id, ownerUID: session.ownerUID, reason: reason, endedAt: t0)
    }

    func testAnEndedSessionIsNamedAndTimed() {
        let build = session(.whileProcessRunning(processName: "make"))
        XCTAssertEqual(record(ended: [build]), [.sessionEnded(name: "make", duration: 3_600, exitCode: nil)])
    }

    func testASafetyStopReplacesTheSessionsItEnded() {
        let gone = [session(), session()]
        XCTAssertEqual(record(ended: gone, stops: gone.map { stopped($0) }), [.safetyStop(.thermal)])
    }

    func testWithSafetyStopsTurnedOffTheSessionsStillEnded() {
        config.events.remove(.safetyStop)
        let gone = session()
        XCTAssertEqual(record(ended: [gone], stops: [stopped(gone)]).map(\.kind), [.sessionEnded])
    }

    func testAClaimedSessionIsLeftToTheCommandLineUnlessAGuardEndedIt() {
        let gone = session()
        XCTAssertEqual(record(ended: [gone], claimed: [gone.id]), [])
        XCTAssertEqual(record(ended: [gone], claimed: [gone.id], stops: [stopped(gone)]), [.safetyStop(.thermal)])
    }

    func testAWarningIsGivenOnceAndOnlyToSomebodyWithASession() {
        let mine = session(), actAt = t0.addingTimeInterval(60)
        XCTAssertEqual(record([session(uid: 502)], telemetry(stopping: .lowBattery, at: actAt)), [])
        XCTAssertEqual(record([mine], telemetry(stopping: .lowBattery, at: actAt)),
                       [.safetyWarning(.lowBattery, secondsLeft: 60)])
        XCTAssertEqual(record([mine], telemetry(stopping: .lowBattery, at: actAt), after: 5), [])
        XCTAssertEqual(record([mine], telemetry(stopping: .thermal, at: actAt), after: 10).map(\.kind), [.safetyWarning])
        XCTAssertEqual(record([mine], telemetry(stopping: .lowBattery, at: actAt), after: 601).map(\.kind), [.safetyWarning])
    }

    func testTurningAlertsOffSilencesEverything() {
        config.isEnabled = false
        XCTAssertEqual(record([session()], ended: [session()], telemetry(stopping: .thermal, at: t0)), [])
    }

    // MARK: Auto-resume

    func testAResumeIsAnnouncedOnceInWhicheverOrderItShows() {
        let old = session()
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        XCTAssertEqual(record([old], telemetry(waiting: 0), after: 5), [.autoResumed])
        XCTAssertEqual(record([old], telemetry(waiting: 0), after: 10), [])

        tracker.forgetSnapshot()
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        XCTAssertEqual(record([old], telemetry(waiting: 1), after: 5), [])
        XCTAssertEqual(record([old], telemetry(waiting: 0), after: 10), [.autoResumed])

        tracker.forgetSnapshot()
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        XCTAssertEqual(record([], telemetry(waiting: 0), after: 5), [])
        XCTAssertEqual(record([old], telemetry(waiting: 0), after: 10), [.autoResumed])
    }

    func testStartingSomethingByHandOrCancellingIsNotAResume() {
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        XCTAssertEqual(record([session(startedAt: t0.addingTimeInterval(-1))], telemetry(waiting: 0), after: 5), [])

        tracker.forgetSnapshot()
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        XCTAssertEqual(record([], telemetry(waiting: 0), after: 5), [])
        // Much later: unrelated to the cancellation.
        XCTAssertEqual(record([session()], telemetry(waiting: 0), after: 60), [])
    }

    func testAReconnectIsNotAResume() {
        XCTAssertEqual(record([], telemetry(waiting: 1)), [])
        tracker.forgetSnapshot()
        XCTAssertEqual(record([session()], telemetry(waiting: 0), after: 5), [])
    }
}
