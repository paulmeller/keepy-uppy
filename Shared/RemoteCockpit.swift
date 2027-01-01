import Foundation

// A small web page, served by the agent, for checking on this Mac from a phone.
// Everything that decides anything is here, where tests can reach it; opening
// the port is `Agent/RemoteCockpitServer.swift`. The root helper compiles this
// file, as it does all of `Shared/`, and never uses it.

// MARK: - Settings

/// An IPv4 address this Mac has, and the interface it is on.
struct InterfaceAddress: Equatable {
    let interface: String
    let address: String
}

struct RemoteCockpitConfig: Codable, Equatable {
    enum BindMode: String, Codable, CaseIterable, Identifiable {
        case loopback, tailscale
        var id: String { rawValue }
    }

    static let defaultPort: UInt16 = 47_831
    /// Ports below 1024 need root, which the agent is not.
    static let allowedPorts: ClosedRange<UInt16> = 1_024...65_535
    /// The block Tailscale hands out addresses from.
    private static let tailscaleBlock = IPv4Subnet(cidr: "100.64.0.0/10")!
    private static let loopbackBlock = IPv4Subnet(cidr: "127.0.0.0/8")!

    var enabled = false
    var bindMode = BindMode.loopback
    var port = RemoteCockpitConfig.defaultPort
    /// Goes up when the token is replaced, which is how the agent learns to
    /// read the Keychain again. Not secret.
    var tokenVersion = 0

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        bindMode = (try container.decodeIfPresent(String.self, forKey: .bindMode))
            .flatMap(BindMode.init(rawValue:)) ?? .loopback
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? Self.defaultPort
        tokenVersion = try container.decodeIfPresent(Int.self, forKey: .tokenVersion) ?? 0
    }

    /// The one address to listen on. Never `0.0.0.0`: nil when there is no
    /// address that fits, and then nothing listens.
    ///
    /// A carrier can hand out the same block, so the address has to be on a
    /// tunnel. Another VPN using the block on a tunnel cannot be told apart.
    func bindAddress(among interfaces: [InterfaceAddress]) -> String? {
        switch bindMode {
        case .loopback:
            return "127.0.0.1"
        case .tailscale:
            return interfaces.first {
                $0.interface.hasPrefix("utun") && Self.contains(Self.tailscaleBlock, $0.address)
            }?.address
        }
    }

    /// Checked as well as the binding, in case something forwards to it.
    func accepts(peer: String) -> Bool {
        switch bindMode {
        case .loopback: return Self.contains(Self.loopbackBlock, peer)
        case .tailscale: return Self.contains(Self.tailscaleBlock, peer)
        }
    }

    /// What `Host` may say. A page elsewhere can point its own name at this
    /// address, but the browser then sends that name.
    func allowedHosts(boundTo address: String) -> Set<String> {
        let names = bindMode == .loopback ? [address, "localhost"] : [address]
        return Set(names.map { "\($0):\(port)" })
    }

    /// The token goes after the `#`, which browsers keep to themselves.
    static func url(address: String, port: UInt16, token: String) -> String {
        "http://\(address):\(port)/#token=\(token)"
    }

    private static func contains(_ block: IPv4Subnet, _ address: String) -> Bool {
        guard let single = IPv4Subnet(cidr: address), single.prefixLength == 32 else { return false }
        return block.contains(single.network)
    }
}

enum RemoteCockpitStore {
    private static let key = "remoteCockpitConfig"

    static func load() -> RemoteCockpitConfig {
        PreferencesSuite.defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(RemoteCockpitConfig.self, from: $0) } ?? RemoteCockpitConfig()
    }

    static func save(_ config: RemoteCockpitConfig) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        PreferencesSuite.defaults.set(data, forKey: key)
    }
}

/// The Keychain, or a variable in a test.
protocol RemoteCockpitTokenStoring {
    func cockpitToken() throws -> String?
    func saveCockpitToken(_ token: String) throws
}

enum RemoteCockpitToken {
    /// 256 bits, from the system's secure generator.
    static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    /// Takes as long for a near miss as for a wild guess.
    static func matches(_ offered: String, _ expected: String) -> Bool {
        let offered = Array(offered.utf8), expected = Array(expected.utf8)
        guard !expected.isEmpty else { return false }
        var difference = offered.count ^ expected.count
        for index in expected.indices {
            difference |= Int(expected[index] ^ (index < offered.count ? offered[index] : 0))
        }
        return difference == 0
    }
}

/// At most `limit` events per `window` for each key.
struct SlidingWindowLimiter {
    let limit: Int
    let window: TimeInterval
    private var events: [String: [Date]] = [:]

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    func isExhausted(_ key: String, now: Date) -> Bool {
        (events[key] ?? []).filter { now.timeIntervalSince($0) < window }.count >= limit
    }

    /// False when there was no room for it.
    mutating func admit(_ key: String, now: Date) -> Bool {
        // Every key, so that callers who leave are forgotten.
        events = events.compactMapValues { times in
            let recent = times.filter { now.timeIntervalSince($0) < window }
            return recent.isEmpty ? nil : recent
        }
        guard !isExhausted(key, now: now) else { return false }
        events[key, default: []].append(now)
        return true
    }
}

// MARK: - HTTP

struct RemoteCockpitRequest: Equatable {
    enum Parsed: Equatable {
        case incomplete
        case complete(RemoteCockpitRequest)
        case invalid(status: Int)
    }

    static let maxHeaderBytes = 8_192
    static let maxBodyBytes = 1_024

    let method: String
    let path: String
    /// Names in lower case.
    let headers: [String: String]
    let body: Data

    /// Only as much of HTTP/1.1 as a browser's `fetch` needs. Anything that
    /// could be read two ways is refused.
    static func parse(_ data: Data) -> Parsed {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maxHeaderBytes ? .invalid(status: 431) : .incomplete
        }
        guard end.lowerBound - data.startIndex <= maxHeaderBytes else { return .invalid(status: 431) }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .invalid(status: 400)
        }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().components(separatedBy: " ")
        guard start.count == 3, start[2] == "HTTP/1.1" || start[2] == "HTTP/1.0",
              start[1].hasPrefix("/") else { return .invalid(status: 400) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(status: 400) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, !name.contains(where: \.isWhitespace), headers[name] == nil else {
                return .invalid(status: 400)
            }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { return .invalid(status: 411) }

        var length = 0
        if let text = headers["content-length"] {
            guard !text.isEmpty, text.allSatisfy({ ("0"..."9").contains($0) }) else { return .invalid(status: 400) }
            guard let value = Int(text), value <= maxBodyBytes else { return .invalid(status: 413) }
            length = value
        }
        let body = data[end.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .complete(RemoteCockpitRequest(
            method: start[0], path: String(start[1].prefix { $0 != "?" }),
            headers: headers, body: Data(body.prefix(length))))
    }
}

struct RemoteCockpitResponse: Equatable {
    let status: Int
    let contentType: String
    let body: Data

    static func json<T: Encodable>(_ status: Int, _ value: T) -> RemoteCockpitResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return RemoteCockpitResponse(status: status, contentType: "application/json; charset=utf-8",
                                     body: (try? encoder.encode(value)) ?? Data("{}".utf8))
    }

    static func message(_ status: Int, _ text: String) -> RemoteCockpitResponse {
        json(status, [status < 400 ? "message" : "error": text])
    }

    /// The whole reply. One request per connection, and nothing is cached.
    var serialized: Data {
        let reasons = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                       405: "Method Not Allowed", 409: "Conflict", 411: "Length Required",
                       413: "Content Too Large", 429: "Too Many Requests",
                       431: "Request Header Fields Too Large", 503: "Service Unavailable"]
        var lines = [
            "HTTP/1.1 \(status) \(reasons[status] ?? "Error")",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                + "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        ]
        if status == 401 { lines.append("WWW-Authenticate: Bearer") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }
}

// MARK: - What it can see and do

struct RemoteCockpitStatus: Codable, Equatable {
    struct Row: Codable, Equatable {
        let id: UUID
        let title: String
        let startedAt: Date
        let endsAt: Date?
        /// Whether the Stop button would work. The service lets a client end
        /// its own sessions, so the agent cannot end the menu's or a terminal's.
        let canStop: Bool
        /// Its rule starts another while the condition holds.
        let isTrigger: Bool
    }

    let sessions: [Row]
    /// Nil from a service too old to say.
    let telemetry: DaemonTelemetry?

    init(sessions: [Session], telemetry: DaemonTelemetry?, owner: ClientID, userID: UInt32) {
        self.telemetry = telemetry
        self.sessions = sessions.map { session in
            let isMine = session.ownerUID == userID
            return Row(id: session.id,
                       // What somebody else on this Mac is running is theirs.
                       title: isMine ? Self.title(session.kind) : "Another user's session",
                       startedAt: session.startedAt, endsAt: session.kind.deadline,
                       canStop: session.owner == owner, isTrigger: session.triggerID != nil)
        }
    }

    private static func title(_ kind: SessionKind) -> String {
        switch kind {
        case .indefinite: return "Until stopped"
        case .duration, .untilTime: return "Timed session"
        case .lease: return "Coding assistant or script"
        case .whileAppRunning(let bundleID): return "While \(bundleID) is open"
        case .whileExternalDisplay: return "While a display is connected"
        case .whileOnACPower: return "While plugged in"
        case .whileBatteryCharged(let percentage): return "While charged to \(percentage)%"
        case .whileCPUBusy: return "While the processor is busy"
        case .whileProcessRunning(let name): return "While \(name) is running"
        case .whileOnSchedule: return "On a schedule"
        case .whileVolumeMounted(let name): return "While \(name) is mounted"
        case .whileOnSubnet(let cidr): return "While on \(cidr)"
        case .whileVPNActive: return "While a VPN is connected"
        case .whileUSBDevicePresent: return "While a USB device is attached"
        case .whileSSHActive: return "While someone is connected over SSH"
        case .whileNetworkBusy: return "While the network is busy"
        case .whileDiskBusy: return "While the disks are busy"
        }
    }
}

enum RemoteCockpitLength: String, Codable, CaseIterable {
    case oneHour = "1h", fourHours = "4h", indefinite

    func sessionKind(now: Date) -> SessionKind {
        switch self {
        case .oneHour: return .duration(until: now.addingTimeInterval(3_600))
        case .fourHours: return .duration(until: now.addingTimeInterval(4 * 3_600))
        case .indefinite: return .indefinite
        }
    }
}

/// What the router can ask for. Each answer is nil on success, or why not.
@MainActor
protocol RemoteCockpitActions: AnyObject {
    /// Nil when the background service cannot be reached.
    func cockpitStatus() async -> RemoteCockpitStatus?
    func cockpitStart(_ length: RemoteCockpitLength) async -> String?
    func cockpitStop(_ id: UUID) async -> String?
    /// How many sessions ended, or nil when the service cannot be reached.
    func cockpitSleepNow() async -> Int?
}

// MARK: - The router

/// Decides what every request gets. Knows nothing about sockets.
@MainActor
final class RemoteCockpitRouter {
    private struct StartBody: Decodable { let length: RemoteCockpitLength }

    private let allowedHosts: Set<String>
    private let token: String
    private unowned let actions: RemoteCockpitActions
    /// The page asks every five seconds, so this leaves plenty for a person.
    private var requests = SlidingWindowLimiter(limit: 120, window: 60)
    private var failures = SlidingWindowLimiter(limit: 10, window: 60)

    init(allowedHosts: Set<String>, token: String, actions: RemoteCockpitActions) {
        self.allowedHosts = allowedHosts
        self.token = token
        self.actions = actions
    }

    func response(to request: RemoteCockpitRequest, from peer: String, now: Date) async -> RemoteCockpitResponse {
        guard requests.admit(peer, now: now) else { return .message(429, "Too many requests. Wait a minute.") }
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return .message(403, "This address is not one Keepy Uppy answers to.")
        }
        // A browser says which page a request came from. Only this one may.
        if let origin = request.headers["origin"], origin.lowercased() != "http://\(host)" {
            return .message(403, "Requests from other sites are refused.")
        }

        if request.path == "/" {
            guard request.method == "GET" else { return .message(405, "Use GET.") }
            return RemoteCockpitResponse(status: 200, contentType: "text/html; charset=utf-8",
                                         body: Data(remoteCockpitPage.utf8))
        }

        guard !failures.isExhausted(peer, now: now) else {
            return .message(429, "Too many wrong tokens. Wait a minute.")
        }
        guard isAuthorized(request) else {
            // No token at all is a browser asking for an icon, not a guess.
            if request.headers["authorization"] != nil { _ = failures.admit(peer, now: now) }
            return .message(401, "Wrong or missing token.")
        }
        return await authorized(request)
    }

    private func isAuthorized(_ request: RemoteCockpitRequest) -> Bool {
        let scheme = "bearer "
        guard let header = request.headers["authorization"], header.lowercased().hasPrefix(scheme) else { return false }
        return RemoteCockpitToken.matches(String(header.dropFirst(scheme.count)), token)
    }

    private func authorized(_ request: RemoteCockpitRequest) async -> RemoteCockpitResponse {
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        let unreachable = RemoteCockpitResponse.message(503, "The background service isn't answering.")
        let isPost = request.method == "POST"

        if parts == ["api", "status"] {
            guard request.method == "GET" else { return .message(405, "Use GET.") }
            return await actions.cockpitStatus().map { .json(200, $0) } ?? unreachable
        }
        if parts == ["api", "sessions", "start"] {
            guard isPost else { return .message(405, "Use POST.") }
            guard let body = try? JSONDecoder().decode(StartBody.self, from: request.body) else {
                let lengths = RemoteCockpitLength.allCases.map(\.rawValue).joined(separator: ", ")
                return .message(400, "Say how long: {\"length\": …}, one of \(lengths).")
            }
            if let problem = await actions.cockpitStart(body.length) { return .message(409, problem) }
            return .message(200, "Started.")
        }
        if parts.count == 4, parts[0] == "api", parts[1] == "sessions", parts[3] == "stop" {
            guard isPost else { return .message(405, "Use POST.") }
            guard let id = UUID(uuidString: parts[2]) else { return .message(400, "That is not a session ID.") }
            if let problem = await actions.cockpitStop(id) { return .message(409, problem) }
            return .message(200, "Stopped.")
        }
        if parts == ["api", "sleep-now"] {
            guard isPost else { return .message(405, "Use POST.") }
            guard let count = await actions.cockpitSleepNow() else { return unreachable }
            return .message(200, count == 1 ? "Ended 1 session." : "Ended \(count) sessions.")
        }
        return .message(404, "Nothing here.")
    }
}
