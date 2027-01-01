import Foundation

// Alerts to a phone or a chat: which service, what to say, and the exact request
// that says it. Nothing here opens a connection or touches the Keychain. This
// directory compiles into the root helper, so those live in
// `Agent/AlertSender.swift` and `Agent/KeychainSecretStore.swift`.

enum AlertProvider: String, CaseIterable, Codable, Identifiable {
    case ntfy, pushover, slack, discord, telegram

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ntfy: return "ntfy"
        case .pushover: return "Pushover"
        case .slack: return "Slack"
        case .discord: return "Discord"
        case .telegram: return "Telegram"
        }
    }
}

// MARK: - What can be announced

enum AlertEvent: Equatable {
    /// `name` is what was being waited on, when that is worth saying.
    case sessionEnded(name: String?, duration: TimeInterval?, exitCode: Int?)
    case agentWaiting(tool: String)
    /// A guard is about to act. Only ever sent with the lid open: shut, the
    /// guard acts at once.
    case safetyWarning(SafetyReason, secondsLeft: Int)
    case safetyStop(SafetyReason)
    case autoResumed

    enum Kind: String, CaseIterable, Codable, Identifiable {
        case sessionEnded, agentWaiting, safetyWarning, safetyStop, autoResumed
        var id: String { rawValue }
    }

    var kind: Kind {
        switch self {
        case .sessionEnded: return .sessionEnded
        case .agentWaiting: return .agentWaiting
        case .safetyWarning: return .safetyWarning
        case .safetyStop: return .safetyStop
        case .autoResumed: return .autoResumed
        }
    }
}

extension AlertEvent {
    /// For a session the agent watched disappear. Only a process name is worth
    /// naming; anything else would be an identifier rather than a name.
    static func ended(_ session: Session, now: Date) -> AlertEvent {
        var name: String?
        if case .whileProcessRunning(let process) = session.kind { name = process }
        return .sessionEnded(name: name, duration: max(0, now.timeIntervalSince(session.startedAt)), exitCode: nil)
    }

    static func ended(_ event: SessionCompletionEvent) -> AlertEvent {
        .sessionEnded(name: event.tool, duration: event.durationSeconds, exitCode: event.exitCode)
    }
}

/// One alert in plain words, before any service's formatting.
struct AlertMessage: Equatable {
    enum Urgency: Equatable { case normal, high }

    let title: String
    let body: String
    let urgency: Urgency
    /// An ntfy tag, which its apps draw as an emoji.
    let tag: String

    static let test = AlertMessage(title: "Keepy Uppy test alert",
                                   body: "Alerts from this Mac will look like this.",
                                   urgency: .normal, tag: "balloon")

    init(title: String, body: String, urgency: Urgency, tag: String) {
        self.title = title
        self.body = body
        self.urgency = urgency
        self.tag = tag
    }

    init(_ event: AlertEvent) {
        switch event {
        case .sessionEnded(let name, let duration, let exitCode):
            let failed = (exitCode ?? 0) != 0
            var sentences: [String] = []
            if let duration, duration.isFinite { sentences.append("It ran for \(compactDurationText(duration)).") }
            if let exitCode { sentences.append("Exit code \(exitCode).") }
            if sentences.isEmpty { sentences.append("Keepy Uppy is no longer keeping this Mac awake for it.") }
            self.init(title: name.map { "\($0) \(failed ? "failed" : "finished")" } ?? "A keep-awake session ended",
                      body: sentences.joined(separator: " "),
                      urgency: failed ? .high : .normal, tag: failed ? "x" : "white_check_mark")
        case .agentWaiting(let tool):
            self.init(title: "\(AgentHookTool(rawValue: tool)?.displayName ?? tool) is waiting for you",
                      body: "It has stopped working, and this Mac may sleep soon.",
                      urgency: .normal, tag: "hourglass")
        case .safetyWarning(let reason, let secondsLeft):
            self.init(title: "About to stop: \(Self.phrase(reason))",
                      body: "Keepy Uppy will end your sessions in about \(compactDurationText(TimeInterval(secondsLeft))) unless that changes.",
                      urgency: .high, tag: "warning")
        case .safetyStop(let reason):
            self.init(title: "Stopped: \(Self.phrase(reason))",
                      body: "A safety guard ended your sessions, and nothing you started is keeping this Mac awake any more.",
                      urgency: .high, tag: "octagonal_sign")
        case .autoResumed:
            self.init(title: "Charged and running again",
                      body: "Keepy Uppy restarted the sessions that low battery had stopped.",
                      urgency: .normal, tag: "battery")
        }
    }

    private static func phrase(_ reason: SafetyReason) -> String {
        switch reason {
        case .thermal: return "this Mac is too hot"
        case .lowBattery: return "the battery is low"
        case .maxDuration: return "the time limit was reached"
        }
    }
}

// MARK: - Configuration

/// Everything that is not a credential, which is why a Slack or Discord webhook
/// address is missing: anybody who has one can post with it, so it is kept with
/// the tokens.
struct AlertConfig: Codable, Equatable {
    static let defaultNtfyServer = "https://ntfy.sh"

    var isEnabled = false
    var provider = AlertProvider.ntfy
    var ntfyServer = AlertConfig.defaultNtfyServer
    var ntfyTopic = ""
    var telegramChatID = ""
    var events = Set(AlertEvent.Kind.allCases)

    init() {}

    private enum CodingKeys: String, CodingKey {
        case isEnabled, provider, ntfyServer, ntfyTopic, telegramChatID, events
    }

    /// Tolerant of what another build wrote: an unknown event is dropped, and an
    /// unknown provider turns alerts off rather than sending them elsewhere.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        if let name = try container.decodeIfPresent(String.self, forKey: .provider) {
            if let known = AlertProvider(rawValue: name) { provider = known } else { isEnabled = false }
        }
        ntfyServer = try container.decodeIfPresent(String.self, forKey: .ntfyServer) ?? Self.defaultNtfyServer
        ntfyTopic = try container.decodeIfPresent(String.self, forKey: .ntfyTopic) ?? ""
        telegramChatID = try container.decodeIfPresent(String.self, forKey: .telegramChatID) ?? ""
        if let names = try container.decodeIfPresent([String].self, forKey: .events) {
            events = Set(names.compactMap(AlertEvent.Kind.init(rawValue:)))
        }
    }

    func wants(_ kind: AlertEvent.Kind) -> Bool { isEnabled && events.contains(kind) }
}

enum AlertConfigStore {
    private static let key = "alertConfig"

    static func load() -> AlertConfig {
        PreferencesSuite.defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(AlertConfig.self, from: $0) } ?? AlertConfig()
    }

    static func save(_ config: AlertConfig) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        PreferencesSuite.defaults.set(data, forKey: key)
    }
}

/// One provider's credentials.
struct AlertSecret: Codable, Equatable {
    /// An access token, an app token, a bot token or a webhook address.
    var token = ""
    /// Pushover only, which wants to know who as well as what.
    var userKey = ""

    var isEmpty: Bool { token.isEmpty && userKey.isEmpty }
}

/// Where credentials are kept. The Keychain, or a dictionary in a test.
protocol AlertSecretStoring {
    func secret(for provider: AlertProvider) throws -> AlertSecret?
    /// An empty secret removes what was there.
    func save(_ secret: AlertSecret, for provider: AlertProvider) throws
}

// MARK: - The request

/// Why nothing can be sent. Shown beside the fields and logged, so it never
/// repeats what was typed: half of these fields are credentials.
enum AlertConfigProblem: Error, Equatable, CaseIterable {
    case insecureURL, badNtfyServer, badNtfyTopic, badPushoverKeys, badSlackURL, badDiscordURL
    case badTelegramToken, badTelegramChat

    var message: String {
        switch self {
        case .insecureURL: return "The address has to start with https://."
        case .badNtfyServer: return "Enter your ntfy server's address, such as https://ntfy.sh."
        case .badNtfyTopic: return "Enter a topic: up to 64 letters, numbers, dashes and underscores."
        case .badPushoverKeys: return "Enter both your Pushover user key and an application token."
        case .badSlackURL: return "Enter a Slack incoming webhook address, which starts with https://hooks.slack.com/."
        case .badDiscordURL: return "Enter a Discord webhook address, which starts with https://discord.com/api/webhooks/."
        case .badTelegramToken: return "Enter the bot token BotFather gave you."
        case .badTelegramChat: return "Enter a chat ID, or a channel's @name."
        }
    }
}

enum AlertPayloadBuilder {
    static func request(for event: AlertEvent, config: AlertConfig, secret: AlertSecret) throws -> URLRequest {
        try request(for: AlertMessage(event), config: config, secret: secret)
    }

    static func request(for message: AlertMessage, config: AlertConfig, secret: AlertSecret) throws -> URLRequest {
        let token = secret.token.trimmingCharacters(in: .whitespacesAndNewlines)
        switch config.provider {
        case .ntfy:
            // Published as JSON to the server's root, because the alternative
            // puts the title in an HTTP header, which cannot hold most languages.
            let url = try ntfyURL(config.ntfyServer)
            let topic = config.ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...64).contains(topic.count), topic.allSatisfy(isNameCharacter) else {
                throw AlertConfigProblem.badNtfyTopic
            }
            return try post(url, [
                "topic": topic, "title": message.title, "message": message.body,
                "priority": message.urgency == .high ? 5 : 3, "tags": [message.tag],
            ], headers: token.isEmpty ? [:] : ["Authorization": "Bearer \(token)"])

        case .pushover:
            let user = secret.userKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, !user.isEmpty, (token + user).allSatisfy(isNameCharacter) else {
                throw AlertConfigProblem.badPushoverKeys
            }
            return try post(URL(string: "https://api.pushover.net/1/messages.json")!, [
                "token": token, "user": user, "title": message.title, "message": message.body,
                // 1 gets past quiet hours. 2 would also demand an answer.
                "priority": message.urgency == .high ? 1 : 0,
            ])

        case .slack:
            let url = try webhookURL(token, hosts: ["hooks.slack.com", "hooks.slack-gov.com"],
                                     pathPrefix: "/", otherwise: .badSlackURL)
            return try post(url, [
                // What the phone's notification shows; the blocks are the message.
                "text": "\(slackEscaped(message.title)): \(slackEscaped(message.body))",
                "blocks": [
                    // Slack refuses a longer header.
                    ["type": "header", "text": ["type": "plain_text", "text": String(message.title.prefix(150))]],
                    ["type": "section", "text": ["type": "mrkdwn", "text": slackEscaped(message.body)]],
                ],
            ])

        case .discord:
            let url = try webhookURL(token, hosts: ["discord.com", "discordapp.com", "ptb.discord.com", "canary.discord.com"],
                                     pathPrefix: "/api/webhooks/", otherwise: .badDiscordURL)
            return try post(url, [
                "embeds": [[
                    "title": discordEscaped(String(message.title.prefix(120))),
                    "description": discordEscaped(message.body),
                    "color": message.urgency == .high ? 0xE74C3C : 0x3498DB,
                ]],
                // A process called "@everyone" must not be able to ping a server.
                "allowed_mentions": ["parse": [String]()],
            ])

        case .telegram:
            // The token goes into the path, so its shape is checked exactly.
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[0].allSatisfy(isDigit),
                  !parts[1].isEmpty, parts[1].allSatisfy(isNameCharacter),
                  let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage")
            else { throw AlertConfigProblem.badTelegramToken }
            let chat = config.telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isTelegramChat(chat) else { throw AlertConfigProblem.badTelegramChat }
            return try post(url, [
                "chat_id": chat, "parse_mode": "HTML",
                "text": "<b>\(htmlEscaped(message.title))</b>\n\(htmlEscaped(message.body))",
                "disable_notification": false,
            ])
        }
    }

    private static func post(_ url: URL, _ body: [String: Any], headers: [String: String] = [:]) throws -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    // MARK: Addresses

    /// HTTPS, or plain HTTP to this Mac itself, which is how somebody running
    /// their own ntfy server tries it out.
    static func ntfyURL(_ text: String) throws -> URL {
        guard let parts = components(text), let host = parts.host?.lowercased(), !host.isEmpty else {
            throw AlertConfigProblem.badNtfyServer
        }
        let isThisMac = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard parts.scheme == "https" || (parts.scheme == "http" && isThisMac) else {
            throw AlertConfigProblem.insecureURL
        }
        guard parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/", let url = parts.url
        else { throw AlertConfigProblem.badNtfyServer }
        return url
    }

    private static func webhookURL(_ text: String, hosts: Set<String>, pathPrefix: String,
                                   otherwise problem: AlertConfigProblem) throws -> URL {
        guard let parts = components(text), let host = parts.host?.lowercased() else { throw problem }
        guard parts.scheme == "https" else { throw AlertConfigProblem.insecureURL }
        guard hosts.contains(host), parts.port == nil, parts.user == nil, parts.password == nil,
              parts.path.hasPrefix(pathPrefix), parts.path.count > pathPrefix.count, let url = parts.url
        else { throw problem }
        return url
    }

    private static func components(_ text: String) -> URLComponents? {
        guard var parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased() else { return nil }
        parts.scheme = scheme
        return parts
    }

    // MARK: Characters

    private static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || isDigit(character) || character == "-" || character == "_")
    }

    private static func isTelegramChat(_ text: String) -> Bool {
        if text.hasPrefix("@") { return text.count > 1 && text.dropFirst().allSatisfy(isNameCharacter) }
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        return !digits.isEmpty && digits.allSatisfy(isDigit)
    }

    /// The three characters Slack and Telegram both treat as markup.
    private static func htmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func slackEscaped(_ text: String) -> String { htmlEscaped(text) }

    private static func discordEscaped(_ text: String) -> String {
        text.reduce(into: "") { result, character in
            if "\\*_~`|>[]".contains(character) { result.append("\\") }
            result.append(character)
        }
    }
}
