import SwiftUI

/// What one tool's row says and offers. Pure, so the wording and the buttons are
/// checked by a test rather than by opening the window.
struct AgentIntegrationRow: Equatable {
    let status: String
    let isOn: Bool
    /// The install button's title, or `nil` for no such button.
    let installTitle: String?
    let canRemove: Bool

    init(isDetected: Bool, status: AgentHookStatus) {
        switch status {
        case .installed:
            self.init("On", isOn: true, installTitle: nil, canRemove: true)
        case .outdated:
            // Usually the app has moved, in which case the old hooks do nothing.
            self.init("Needs updating", isOn: false, installTitle: "Update", canRemove: true)
        case .notInstalled:
            self.init(isDetected ? "Found on this Mac" : "Not found on this Mac", isOn: false,
                      // Still visible when absent, so it is clear what is
                      // supported, but with nothing to press.
                      installTitle: isDetected ? "Enable" : nil, canRemove: false)
        case .unreadable:
            // The reason goes underneath. No buttons: both would refuse.
            self.init("Can't read its settings", isOn: false, installTitle: nil, canRemove: false)
        }
    }

    private init(_ status: String, isOn: Bool, installTitle: String?, canRemove: Bool) {
        self.status = status
        self.isOn = isOn
        self.installTitle = installTitle
        self.canRemove = canRemove
    }
}

let agentIntegrationsTitle = "Agent Integrations"

let agentIntegrationsFootnote = "Keeps this Mac awake, lid closed included, while the tool is actually working, and lets it sleep about two minutes after it stops to wait for you. Enabling adds hooks to the tool's own settings file and saves a copy of the file first; Remove takes out only what was added."

/// The one way to end up with this switched on and not behaving as described.
let agentIntegrationsTriggerNote = "A trigger for the same tool's process keeps this Mac awake for as long as the tool is open, working or not. Remove that trigger if you want only this."

/// What is said under a tool's row: what to do next, or what went wrong.
private enum AgentIntegrationMessage {
    case note(String)
    case problem(String)
}

/// The section in Settings → Triggers.
struct AgentIntegrationsSection: View {
    private let installer = AgentHookInstaller.forThisUser(
        cliPath: Bundle.main.bundlePath + "/Contents/MacOS/" + CLIInstallPaths.linkName)

    /// Read from the files, never remembered: the tool, the user and
    /// `keepy-uppy integrate` can all change them.
    @State private var rows: [AgentHookTool: AgentIntegrationRow] = [:]
    /// What the last click, or an unreadable file, has to say for itself.
    @State private var messages: [AgentHookTool: AgentIntegrationMessage] = [:]

    var body: some View {
        Section {
            ForEach(AgentHookTool.allCases) { tool in
                if let row = rows[tool] {
                    view(for: tool, row)
                }
            }
        } header: {
            Text(agentIntegrationsTitle)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(agentIntegrationsFootnote).settingsFootnote()
                Text(agentIntegrationsTriggerNote).settingsFootnote()
            }
        }
        .onAppear { AgentHookTool.allCases.forEach(refresh) }
    }

    @ViewBuilder
    private func view(for tool: AgentHookTool, _ row: AgentIntegrationRow) -> some View {
        LabeledContent {
            HStack {
                if let title = row.installTitle {
                    Button(title) { perform(.install, tool) }
                }
                if row.canRemove {
                    Button("Remove", role: .destructive) { perform(.remove, tool) }
                }
            }
        } label: {
            Label {
                Text(tool.displayName)
                Text(row.status)
            } icon: {
                Image(systemName: row.isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(row.isOn ? Color.green : Color.secondary)
            }
        }
        switch messages[tool] {
        case .note(let text): Text(text).settingsFootnote()
        case .problem(let text): SettingsProblemLabel(text)
        case nil: EmptyView()
        }
    }

    private func refresh(_ tool: AgentHookTool) {
        let status = installer.status(tool)
        rows[tool] = AgentIntegrationRow(isDetected: installer.isDetected(tool), status: status)
        if case .unreadable(let reason) = status { messages[tool] = .problem(reason) }
    }

    private func perform(_ action: AgentHookInstaller.Action, _ tool: AgentHookTool) {
        do {
            try installer.apply(installer.plan(action, tool), now: Date())
            messages[tool] = action == .install ? tool.installNote.map { .note($0) } : nil
        } catch {
            messages[tool] = .problem((error as? AgentHookError)?.message ?? error.localizedDescription)
        }
        refresh(tool)
    }
}
