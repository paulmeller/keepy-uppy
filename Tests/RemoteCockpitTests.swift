import JavaScriptCore
import XCTest
@testable import KeepyUppy

@MainActor
private final class FakeActions: RemoteCockpitActions {
    var status: RemoteCockpitStatus?
    var problem: String?
    var sleepCount: Int? = 2
    private(set) var calls: [String] = []

    func cockpitStatus() async -> RemoteCockpitStatus? { calls.append("status"); return status }
    func cockpitStart(_ length: RemoteCockpitLength) async -> String? { calls.append("start \(length.rawValue)"); return problem }
    func cockpitStop(_ id: UUID) async -> String? { calls.append("stop \(id)"); return problem }
    func cockpitSleepNow() async -> Int? { calls.append("sleep"); return sleepCount }
}

private final class InMemoryToken: RemoteCockpitTokenStoring {
    var token: String?
    func cockpitToken() throws -> String? { token }
    func saveCockpitToken(_ token: String) throws { self.token = token }
}

@MainActor
final class RemoteCockpitRouterTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let token = "correct-token"
    private var actions = FakeActions()
    private var router: RemoteCockpitRouter!

    override func setUp() async throws {
        actions = FakeActions()
        router = RemoteCockpitRouter(allowedHosts: ["100.64.1.2:47831"], token: token, actions: actions)
    }

    private func send(_ method: String, _ path: String, token: String? = "correct-token", host: String? = "100.64.1.2:47831",
                      origin: String? = nil, body: String = "", peer: String = "100.64.9.9",
                      after seconds: TimeInterval = 0) async -> RemoteCockpitResponse {
        var headers: [String: String] = [:]
        headers["host"] = host
        headers["origin"] = origin
        if let token { headers["authorization"] = "Bearer \(token)" }
        return await router.response(
            to: RemoteCockpitRequest(method: method, path: path, headers: headers, body: Data(body.utf8)),
            from: peer, now: t0.addingTimeInterval(seconds))
    }

    private func text(_ response: RemoteCockpitResponse) -> String { String(decoding: response.body, as: UTF8.self) }

    private let session = Session(id: UUID(), kind: .indefinite, owner: ClientID(rawValue: "agent-501"), ownerUID: 501,
                                  persistence: .detached, origin: .manual, startedAt: Date(timeIntervalSinceReferenceDate: 0),
                                  triggerID: nil, wakeMode: .clamshell, keepsDisksAwake: false)

    // MARK: Who gets in

    func testThePageNeedsNoTokenAndHoldsNoSecret() async {
        let page = await send("GET", "/", token: nil)
        XCTAssertEqual(page.status, 200)
        XCTAssertTrue(page.contentType.hasPrefix("text/html"))
        XCTAssertFalse(text(page).contains(token))
        XCTAssertEqual(actions.calls, [])
    }

    func testEveryRouteRefusesAMissingOrWrongToken() async {
        let routes = [("GET", "/api/status"), ("POST", "/api/sessions/start"),
                      ("POST", "/api/sessions/\(UUID())/stop"), ("POST", "/api/sleep-now"), ("GET", "/api/anything")]
        for (method, path) in routes {
            for (index, wrong) in [nil, "", "wrong", "correct-toke", "correct-token2"].enumerated() {
                let response = await send(method, path, token: wrong, body: #"{"length":"1h"}"#, peer: "\(path)\(index)")
                XCTAssertEqual(response.status, 401, "\(path) with \(wrong ?? "none")")
            }
        }
        XCTAssertEqual(actions.calls, [], "something ran before the token was checked")
    }

    func testAnotherNameForThisAddressIsRefused() async {
        for host in [nil, "", "evil.example.com", "evil.example.com:47831", "100.64.1.2", "100.64.1.2:80",
                     "100.64.1.2:47831.evil.example.com", "localhost:47831"] {
            let page = await send("GET", "/", host: host), api = await send("POST", "/api/sleep-now", host: host)
            XCTAssertEqual(page.status, 403, host ?? "none")
            XCTAssertEqual(api.status, 403, host ?? "none")
        }
        XCTAssertEqual(actions.calls, [])
    }

    func testARequestFromAnotherSiteIsRefused() async {
        let foreign = await send("POST", "/api/sleep-now", origin: "http://evil.example.com")
        XCTAssertEqual(foreign.status, 403)
        let own = await send("POST", "/api/sleep-now", origin: "http://100.64.1.2:47831")
        XCTAssertEqual(own.status, 200)
    }

    func testGuessingIsCutOffForThatCallerOnly() async {
        for attempt in 0..<10 {
            let guess = await send("GET", "/api/status", token: "guess\(attempt)")
            XCTAssertEqual(guess.status, 401)
        }
        actions.status = RemoteCockpitStatus(sessions: [], telemetry: nil, owner: session.owner, userID: 501)
        let locked = await send("GET", "/api/status")
        let somebodyElse = await send("GET", "/api/status", peer: "100.64.3.3")
        let later = await send("GET", "/api/status", after: 61)
        XCTAssertEqual([locked.status, somebodyElse.status, later.status], [429, 200, 200])
    }

    func testAskingWithoutATokenIsNotAGuess() async {
        for _ in 0..<20 { _ = await send("GET", "/favicon.ico", token: nil) }
        let response = await send("POST", "/api/sleep-now")
        XCTAssertEqual(response.status, 200)
    }

    func testTooManyRequestsAreTurnedAway() async {
        for _ in 0..<120 { _ = await send("GET", "/", token: nil) }
        let refused = await send("GET", "/"), later = await send("GET", "/", after: 61)
        XCTAssertEqual([refused.status, later.status], [429, 200])
    }

    // MARK: Routes

    func testStatus() async throws {
        actions.status = RemoteCockpitStatus(sessions: [session], telemetry: nil, owner: session.owner, userID: 501)
        let response = await send("GET", "/api/status")
        XCTAssertEqual(response.status, 200)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(RemoteCockpitStatus.self, from: response.body), actions.status)
    }

    func testStartTakesOneOfThreeLengths() async {
        for length in ["1h", "4h", "indefinite"] {
            let response = await send("POST", "/api/sessions/start", body: #"{"length":"\#(length)"}"#)
            XCTAssertEqual(response.status, 200)
        }
        XCTAssertEqual(actions.calls, ["start 1h", "start 4h", "start indefinite"])
        for body in ["", "{}", #"{"length":"99h"}"#, "[]"] {
            let response = await send("POST", "/api/sessions/start", body: body)
            XCTAssertEqual(response.status, 400, body)
        }
        XCTAssertEqual(actions.calls.count, 3)
        XCTAssertEqual(RemoteCockpitLength.oneHour.sessionKind(now: t0), .duration(until: t0.addingTimeInterval(3_600)))
        XCTAssertEqual(RemoteCockpitLength.fourHours.sessionKind(now: t0), .duration(until: t0.addingTimeInterval(14_400)))
        XCTAssertEqual(RemoteCockpitLength.indefinite.sessionKind(now: t0), .indefinite)
    }

    func testStop() async {
        let id = UUID()
        let stopped = await send("POST", "/api/sessions/\(id)/stop")
        XCTAssertEqual(stopped.status, 200)
        XCTAssertEqual(actions.calls, ["stop \(id)"])
        let bad = await send("POST", "/api/sessions/nope/stop")
        XCTAssertEqual(bad.status, 400)
    }

    func testARefusalIsPassedOn() async {
        actions.problem = "not authorised"
        let stop = await send("POST", "/api/sessions/\(UUID())/stop")
        let start = await send("POST", "/api/sessions/start", body: #"{"length":"1h"}"#)
        XCTAssertEqual([stop.status, start.status], [409, 409])
        XCTAssertTrue(text(stop).contains("not authorised"))
    }

    func testSleepNow() async {
        let several = await send("POST", "/api/sleep-now")
        XCTAssertTrue(text(several).contains("Ended 2 sessions."))
        actions.sleepCount = 1
        let one = await send("POST", "/api/sleep-now")
        XCTAssertTrue(text(one).contains("Ended 1 session."))
    }

    func testAMissingServiceIsSaidOutLoud() async {
        actions.status = nil
        actions.sleepCount = nil
        let status = await send("GET", "/api/status"), sleep = await send("POST", "/api/sleep-now")
        XCTAssertEqual([status.status, sleep.status], [503, 503])
    }

    func testOnlyTheRightMethodOnARealPath() async {
        for (method, path, expected) in [("POST", "/", 405), ("POST", "/api/status", 405), ("GET", "/api/sleep-now", 405),
                                         ("GET", "/api/sessions/start", 405), ("GET", "/api/sessions/\(UUID())/stop", 405),
                                         ("GET", "/api", 404), ("GET", "/api/status/", 404), ("GET", "//api/status", 404)] {
            let response = await send(method, path)
            XCTAssertEqual(response.status, expected, "\(method) \(path)")
        }
        XCTAssertEqual(actions.calls, [])
    }

    func testOnlyItsOwnSessionsCanBeStoppedAndOtherPeoplesStayPrivate() {
        func make(_ owner: String, _ uid: UInt32, _ kind: SessionKind, trigger: UUID? = nil) -> Session {
            Session(id: UUID(), kind: kind, owner: ClientID(rawValue: owner), ownerUID: uid, persistence: .detached,
                    origin: .manual, startedAt: t0, triggerID: trigger, wakeMode: .clamshell, keepsDisksAwake: false)
        }
        let status = RemoteCockpitStatus(
            sessions: [make("agent-501", 501, .duration(until: t0), trigger: UUID()),
                       make("app-501", 501, .whileProcessRunning(processName: "make")),
                       make("app-502", 502, .whileProcessRunning(processName: "secret"))],
            telemetry: nil, owner: ClientRole.agent.clientID(forUserID: 501), userID: 501)
        XCTAssertEqual(status.sessions.map(\.canStop), [true, false, false])
        XCTAssertEqual(status.sessions.map(\.isTrigger), [true, false, false])
        XCTAssertEqual(status.sessions.map(\.title), ["Timed session", "While make is running", "Another user's session"])
        XCTAssertEqual(status.sessions[0].endsAt, t0)
    }
}

final class RemoteCockpitTests: XCTestCase {
    override func setUp() {
        super.setUp()
        XCTAssertTrue(PreferencesSuite.removeAllValuesForTesting())
    }

    // MARK: Reading a request

    private func parse(_ text: String) -> RemoteCockpitRequest.Parsed { RemoteCockpitRequest.parse(Data(text.utf8)) }

    func testAWholeRequest() {
        let text = "POST /api/sleep-now?x=1 HTTP/1.1\r\nHost: a:1\r\nContent-Length: 2\r\n\r\n{}extra"
        XCTAssertEqual(parse(text), .complete(RemoteCockpitRequest(
            method: "POST", path: "/api/sleep-now", headers: ["host": "a:1", "content-length": "2"], body: Data("{}".utf8))))
    }

    func testARequestStillArriving() {
        for text in ["", "GET / HT", "GET / HTTP/1.1\r\nHost: a\r\n", "POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}"] {
            XCTAssertEqual(parse(text), .incomplete, text)
        }
    }

    func testAnythingAmbiguousOrOversizedIsRefused() {
        let long = String(repeating: "a", count: 9_000)
        let cases: [(String, Int)] = [
            ("nonsense\r\n\r\n", 400), ("GET / HTTP/2\r\n\r\n", 400), ("GET http://x/ HTTP/1.1\r\n\r\n", 400),
            ("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", 400), ("GET / HTTP/1.1\r\nHost : a\r\n\r\n", 400),
            ("GET / HTTP/1.1\r\nno colon\r\n\r\n", 400), ("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", 400),
            ("POST / HTTP/1.1\r\nContent-Length: 1025\r\n\r\n", 413),
            ("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n", 413),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", 411),
            ("GET / HTTP/1.1\r\nX: \(long)", 431), ("GET / HTTP/1.1\r\nX: \(long)\r\n\r\n", 431),
        ]
        for (text, status) in cases { XCTAssertEqual(parse(text), .invalid(status: status), String(text.prefix(60))) }
    }

    func testAReplyIsWellFormedAndNeverCached() {
        let text = String(decoding: RemoteCockpitResponse.message(401, "No.").serialized, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        XCTAssertTrue(text.contains("\r\nContent-Length: 15\r\n"))
        XCTAssertTrue(text.contains("\r\nCache-Control: no-store\r\n"))
        XCTAssertTrue(text.contains("frame-ancestors 'none'"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n{\"error\":\"No.\"}"))
    }

    // MARK: Where it listens

    private func config(_ mode: RemoteCockpitConfig.BindMode) -> RemoteCockpitConfig {
        var config = RemoteCockpitConfig()
        config.bindMode = mode
        return config
    }

    func testItOnlyEverBindsLoopbackOrATailscaleAddress() {
        let here = [InterfaceAddress(interface: "lo0", address: "127.0.0.1"),
                    InterfaceAddress(interface: "en0", address: "192.168.1.5"),
                    InterfaceAddress(interface: "utun2", address: "10.0.0.2"),
                    InterfaceAddress(interface: "utun4", address: "100.101.102.103")]
        XCTAssertEqual(config(.loopback).bindAddress(among: here), "127.0.0.1")
        XCTAssertEqual(config(.tailscale).bindAddress(among: here), "100.101.102.103")
        XCTAssertNil(config(.tailscale).bindAddress(among: []))
        for (interface, address) in [("en0", "100.101.102.103"), ("utun4", "100.63.255.255"), ("utun4", "100.128.0.0"),
                                     ("utun4", "0.0.0.0"), ("utun4", "")] {
            XCTAssertNil(config(.tailscale).bindAddress(among: [InterfaceAddress(interface: interface, address: address)]),
                         "\(interface) \(address)")
        }
    }

    func testCallersMustComeFromTheSamePlace() {
        XCTAssertTrue(config(.loopback).accepts(peer: "127.0.0.1"))
        XCTAssertFalse(config(.loopback).accepts(peer: "100.64.0.1"))
        XCTAssertTrue(config(.tailscale).accepts(peer: "100.127.255.255"))
        for peer in ["127.0.0.1", "192.168.1.5", "100.128.0.1", "100.64.0.0/10", "", "::1"] {
            XCTAssertFalse(config(.tailscale).accepts(peer: peer), peer)
        }
    }

    func testAllowedHosts() {
        XCTAssertEqual(config(.loopback).allowedHosts(boundTo: "127.0.0.1"), ["127.0.0.1:47831", "localhost:47831"])
        XCTAssertEqual(config(.tailscale).allowedHosts(boundTo: "100.64.0.1"), ["100.64.0.1:47831"])
    }

    // MARK: Settings

    func testItIsOffUntilTurnedOn() throws {
        XCTAssertEqual(RemoteCockpitStore.load(), RemoteCockpitConfig())
        XCTAssertFalse(RemoteCockpitConfig().enabled)
        XCTAssertEqual(RemoteCockpitConfig().bindMode, .loopback)
        XCTAssertEqual(RemoteCockpitConfig().port, 47_831)
        XCTAssertEqual(try JSONDecoder().decode(RemoteCockpitConfig.self, from: Data("{}".utf8)), RemoteCockpitConfig())
        let unknown = Data(#"{"enabled":true,"bindMode":"everywhere"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(RemoteCockpitConfig.self, from: unknown).bindMode, .loopback)
    }

    func testItSurvivesBeingSavedWithoutTheToken() throws {
        var saved = config(.tailscale)
        saved.enabled = true
        saved.port = 50_000
        saved.tokenVersion = 3
        RemoteCockpitStore.save(saved)
        XCTAssertEqual(RemoteCockpitStore.load(), saved)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["enabled", "bindMode", "port", "tokenVersion"])
    }

    func testPorts() {
        for port in ["1024", "47831", "65535"] { XCTAssertNil(remoteCockpitPortProblem(port), port) }
        for port in ["", "80", "1023", "65536", "-1", "web"] { XCTAssertNotNil(remoteCockpitPortProblem(port), port) }
    }

    func testTokens() throws {
        let token = RemoteCockpitToken.generate()
        XCTAssertEqual(token.count, 64)
        XCTAssertNotEqual(token, RemoteCockpitToken.generate())
        XCTAssertTrue(RemoteCockpitToken.matches(token, token))
        for wrong in ["", String(token.dropLast()), token + "0", token.uppercased() + "x"] {
            XCTAssertFalse(RemoteCockpitToken.matches(wrong, token))
        }
        XCTAssertFalse(RemoteCockpitToken.matches("", ""), "no token must not mean no lock")

        let store = InMemoryToken()
        try store.saveCockpitToken(token)
        XCTAssertEqual(try store.cockpitToken(), token)
        XCTAssertThrowsError(try KeychainSecretStore().cockpitToken())
        XCTAssertThrowsError(try KeychainSecretStore().saveCockpitToken(token))
    }

    func testTheLimiterSlides() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var limiter = SlidingWindowLimiter(limit: 2, window: 10)
        XCTAssertTrue(limiter.admit("a", now: t0))
        XCTAssertTrue(limiter.admit("a", now: t0.addingTimeInterval(5)))
        XCTAssertFalse(limiter.admit("a", now: t0.addingTimeInterval(9)))
        XCTAssertTrue(limiter.admit("b", now: t0.addingTimeInterval(9)))
        XCTAssertTrue(limiter.admit("a", now: t0.addingTimeInterval(10)))
        XCTAssertFalse(limiter.admit("a", now: t0.addingTimeInterval(11)))
    }

    // MARK: The page

    func testThePageLoadsNothingFromElsewhereAndNeverWritesMarkup() {
        for forbidden in ["http://", "https://", "src=", "innerHTML", "@import", "url("] {
            XCTAssertFalse(remoteCockpitPage.contains(forbidden), forbidden)
        }
        for path in ["/api/status", "/api/sessions/start", "/api/sleep-now"] {
            XCTAssertTrue(remoteCockpitPage.contains(path), path)
        }
        for length in RemoteCockpitLength.allCases {
            XCTAssertTrue(remoteCockpitPage.contains("data-length=\"\(length.rawValue)\""))
        }
    }

    /// Parses the script without running it: a typo would otherwise be a page
    /// that loads and does nothing.
    func testThePagesScriptParses() throws {
        let afterOpening = try XCTUnwrap(remoteCockpitPage.components(separatedBy: "<script>").last)
        let script = try XCTUnwrap(afterOpening.components(separatedBy: "</script>").first)
        let context = try XCTUnwrap(JSContext())
        context.setObject(script, forKeyedSubscript: "source" as NSString)
        context.evaluateScript("new Function(source)")
        XCTAssertNil(context.exception, context.exception?.toString() ?? "")
    }

    func testTheLinkCarriesTheTokenAfterTheHashAndFitsAQRCode() {
        let url = RemoteCockpitConfig.url(address: "100.64.0.1", port: 47_831, token: RemoteCockpitToken.generate())
        XCTAssertTrue(url.hasPrefix("http://100.64.0.1:47831/#token="))
        XCTAssertNotNil(qrCodeImage(for: url))
    }

    func testSettingsSearchFindsIt() {
        XCTAssertEqual(searchSettings("qr code").first?.title, remoteCockpitTitle)
    }
}
