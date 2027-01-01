import SwiftUI

let alertPresetsTitle = "Alert Presets"

/// Says what leaves this Mac, because everything else here stays on it.
let alertPresetsFootnote = "Sends a message through the service you choose, which then sees the name of the tool or app involved. Credentials are kept in your Keychain. A warning can only be sent with the lid open: with it shut, a safety guard acts at once."

func alertEventTitle(_ kind: AlertEvent.Kind) -> String {
    switch kind {
    case .sessionEnded: return "A session ends"
    case .agentWaiting: return "A coding assistant is waiting for you"
    case .safetyWarning: return "A safety guard is about to stop everything"
    case .safetyStop: return "A safety guard stopped everything"
    case .autoResumed: return "Sessions start again after charging"
    }
}

/// What the credential field is called. Nil for the ones a provider lacks.
func alertTokenTitle(_ provider: AlertProvider) -> String {
    switch provider {
    case .ntfy: return "Access token (optional)"
    case .pushover: return "Application token"
    case .slack, .discord: return "Webhook address"
    case .telegram: return "Bot token"
    }
}

/// Settings → Triggers → Alert Presets.
///
/// The ordinary fields save as they are typed, like the webhook above them. The
/// credentials save on a button, so that half a token never reaches the
/// Keychain.
struct AlertSettingsSection: View {
    @State private var config = AlertConfigStore.load()
    @State private var secret = AlertSecret()
    @State private var savedSecret = AlertSecret()
    @State private var status: String?
    @State private var isSending = false

    private let secrets: AlertSecretStoring = KeychainSecretStore()
    @State private var sender = AlertSender()

    var body: some View {
        Section {
            Toggle("Send alerts", isOn: $config.isEnabled)
            Picker("Service", selection: $config.provider) {
                ForEach(AlertProvider.allCases) { Text($0.displayName).tag($0) }
            }

            switch config.provider {
            case .ntfy:
                field("Server", AlertConfig.defaultNtfyServer, $config.ntfyServer)
                field("Topic", "a-name-nobody-would-guess", $config.ntfyTopic)
            case .telegram:
                field("Chat ID", "123456789", $config.telegramChatID)
            case .pushover:
                secureField("User key", $secret.userKey)
            case .slack, .discord:
                EmptyView()
            }
            secureField(alertTokenTitle(config.provider), $secret.token)

            ForEach(AlertEvent.Kind.allCases) { kind in
                Toggle(alertEventTitle(kind), isOn: binding(for: kind))
                    .disabled(!config.isEnabled)
            }

            HStack {
                Button("Save Credentials") { if saveSecret() { status = "Saved." } }
                    .disabled(secret == savedSecret)
                Button("Send Test Alert", action: sendTest)
                    .disabled(isSending)
                if isSending { ProgressView().controlSize(.small) }
            }
            if let status { Text(status).settingsFootnote() }
        } header: {
            Text(alertPresetsTitle)
        } footer: {
            Text(alertPresetsFootnote).settingsFootnote()
        }
        .onAppear(perform: loadSecret)
        .onChange(of: config) { AlertConfigStore.save($0) }
        .onChange(of: config.provider) { _ in
            secret = AlertSecret()
            savedSecret = AlertSecret()
            status = nil
            loadSecret()
        }
    }

    private func field(_ title: String, _ prompt: String, _ text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
    }

    private func secureField(_ title: String, _ text: Binding<String>) -> some View {
        LabeledContent(title) {
            SecureField(title, text: text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
        }
    }

    private func binding(for kind: AlertEvent.Kind) -> Binding<Bool> {
        Binding(get: { config.events.contains(kind) },
                set: { isOn in
                    if isOn { config.events.insert(kind) } else { config.events.remove(kind) }
                })
    }

    /// Off the main thread, since macOS may put up a dialog first.
    private func loadSecret() {
        let provider = config.provider
        let secrets = secrets
        Task {
            let result = await Task.detached { Result { try secrets.secret(for: provider) } }.value
            // The picker may have moved on, or the user started typing.
            guard provider == config.provider, secret == savedSecret else { return }
            switch result {
            case .success(let found):
                secret = found ?? AlertSecret()
                savedSecret = secret
            case .failure(let error):
                status = Self.message(error)
            }
        }
    }

    private func saveSecret() -> Bool {
        do {
            try secrets.save(secret, for: config.provider)
            savedSecret = secret
            return true
        } catch {
            status = Self.message(error)
            return false
        }
    }

    private func sendTest() {
        guard secret == savedSecret || saveSecret() else { return }
        isSending = true
        status = nil
        let provider = config.provider
        sender.send(.test, config: config) { problem in
            DispatchQueue.main.async {
                isSending = false
                guard provider == config.provider else { return }
                status = problem ?? "Sent. \(provider.displayName) accepted it."
            }
        }
    }

    private static func message(_ error: Error) -> String {
        (error as? KeychainSecretStore.Failure)?.message ?? error.localizedDescription
    }
}
