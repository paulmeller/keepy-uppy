import AppKit
import SwiftUI

/// Shows the guided setup once, on the first launch that needs it. What decides
/// that is `OnboardingFlow.shouldShow`.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?

    func showIfNeeded() {
        let service = OnboardingService()
        service.refresh()
        guard OnboardingFlow.shouldShow(service: service.state,
                                        isRunningTests: PreferencesSuite.isRunningTests,
                                        isFinished: OnboardingPreference.isFinished) else { return }

        let window = NSWindow(contentViewController: NSHostingController(
            rootView: OnboardingView(service: service) { [weak self] in self?.window?.close() }))
        window.title = "Welcome to Keepy Uppy"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window

        // A menu bar app is never frontmost by itself, so without this the window
        // opens behind whatever the user was doing.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Finishing and closing both come through here, and either one means done.
    func windowWillClose(_ notification: Notification) {
        OnboardingPreference.isFinished = true
        window = nil
    }
}

/// Repeats the "Step 2 of 3" beside it, so VoiceOver skips it.
private struct OnboardingStepDots: View {
    let current: OnboardingStep

    var body: some View {
        HStack(spacing: 4) {
            ForEach(OnboardingStep.allCases, id: \.self) { step in
                Circle()
                    .fill(step == current ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct OnboardingView: View {
    @ObservedObject var service: OnboardingService
    let close: () -> Void

    private let installer = AgentHookInstaller.forThisUser(
        cliPath: Bundle.main.bundlePath + "/Contents/MacOS/" + CLIInstallPaths.linkName)

    @State private var step = OnboardingStep.backgroundService
    @State private var offers: OnboardingOffers?
    @State private var choices = OnboardingChoices.current()
    /// What could not be set up, shown on the last step.
    @State private var problems: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    OnboardingStepDots(current: step)
                }
                Text(onboardingTitle(step))
                    .font(.title2.weight(.semibold))
            }

            Group {
                switch step {
                case .backgroundService: backgroundService
                case .smartSetup: smartSetup
                case .ready: ready
                }
            }
            .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)

            HStack {
                if step != .ready {
                    Button("Set Up Later", action: close)
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                // Not on the last step: the choices have been carried out by
                // then.
                if step == .smartSetup, let previous = step.previous {
                    Button("Back") { step = previous }
                }
                primaryButton
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear {
            offers = OnboardingOffers(installer: installer,
                                      hasBattery: PowerControl.batteryState().percentage != nil)
        }
        // Approving the services happens in System Settings, and coming back here
        // is the only sign that it has.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in service.refresh() }
    }

    @ViewBuilder
    private var primaryButton: some View {
        if !step.canContinue(service.state) {
            Button(service.state == .needsApproval ? "Open System Settings…" : "Enable Keepy Uppy…") {
                service.enable()
            }
        } else if let next = step.next {
            Button("Continue") {
                if step == .smartSetup { applyChoices() }
                step = next
            }
        } else {
            Button("Done", action: close)
        }
    }

    private var backgroundService: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(privilegeBoundaryExplanation())
                .fixedSize(horizontal: false, vertical: true)
            ServiceStatusBadge(state: service.state)
            Text(backgroundServicesFootnote(service.state))
                .settingsFootnote()
        }
    }

    private var smartSetup: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let offers, !offers.tools.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(offers.tools) { tool in
                        Toggle(onboardingToolTitle(tool), isOn: binding(for: tool))
                    }
                    Text(onboardingToolsFootnote).settingsFootnote()
                }
            }
            if offers?.autoResume == true {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(onboardingAutoResumeTitle, isOn: $choices.autoResume)
                    Text(onboardingAutoResumeFootnote).settingsFootnote()
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle(onboardingNotifyTitle, isOn: $choices.notifyOnSafetyStop)
                Text(onboardingNotifyFootnote).settingsFootnote()
            }
        }
        .toggleStyle(.checkbox)
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .overlay {
                        Image(systemName: MenuBarIconStylePreference.fallback.symbol(active: true))
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)
                Text(onboardingReadyText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(onboardingReadyFootnote).settingsFootnote()
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func binding(for tool: AgentHookTool) -> Binding<Bool> {
        Binding(
            get: { choices.tools.contains(tool) },
            set: { isOn in
                if isOn { choices.tools.insert(tool) } else { choices.tools.remove(tool) }
            })
    }

    private func applyChoices() {
        problems = choices.apply(with: installer, now: Date())
        if choices.notifyOnSafetyStop {
            Task { _ = await UserNotificationService().requestAuthorization() }
        }
    }
}
