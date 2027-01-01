import Foundation

/// The guided setup's three steps, in order.
enum OnboardingStep: Int, CaseIterable {
    case backgroundService, smartSetup, ready

    var next: OnboardingStep? { OnboardingStep(rawValue: rawValue + 1) }
    var previous: OnboardingStep? { OnboardingStep(rawValue: rawValue - 1) }

    /// Nothing later works until the background service does, so the first step
    /// waits for it. Leaving altogether is always possible.
    func canContinue(_ service: OnboardingService.State) -> Bool {
        switch self {
        case .backgroundService: return service == .running
        case .smartSetup, .ready: return true
        }
    }
}

enum OnboardingFlow {
    /// Once, and only for somebody who has something to set up.
    ///
    /// `isRunningTests` is a parameter rather than read here so that both answers
    /// can be tested. The suite is hosted by this app, so getting it wrong puts a
    /// window on the developer's screen on every run.
    static func shouldShow(service: OnboardingService.State, isRunningTests: Bool,
                           isFinished: Bool) -> Bool {
        !isRunningTests && !isFinished && service != .running
    }
}

/// Whether the guided setup has been completed or closed. Closing it counts:
/// Settings → General has the same button, and asking twice is nagging.
enum OnboardingPreference {
    static let key = "onboardingFinished"

    static var isFinished: Bool {
        get { PreferencesSuite.defaults.bool(forKey: key) }
        set { PreferencesSuite.defaults.set(newValue, forKey: key) }
    }
}

/// What the second step has to offer on this Mac.
struct OnboardingOffers: Equatable {
    /// Found here and not yet set up.
    let tools: [AgentHookTool]
    /// A desktop Mac has no battery to recover.
    let autoResume: Bool

    init(installer: AgentHookInstaller, hasBattery: Bool) {
        tools = AgentHookTool.allCases.filter { tool in
            guard installer.isDetected(tool) else { return false }
            switch installer.status(tool) {
            case .notInstalled, .outdated: return true
            case .installed, .unreadable: return false
            }
        }
        autoResume = hasBattery
    }
}

/// What the user ticked.
struct OnboardingChoices: Equatable {
    var tools: Set<AgentHookTool> = []
    var autoResume: Bool
    var notifyOnSafetyStop: Bool

    /// Everything off, except what is already on.
    static func current() -> OnboardingChoices {
        OnboardingChoices(autoResume: SafetyConfigStore.load().resumeWhenBatteryCharged,
                          notifyOnSafetyStop: SessionNotificationPreference.load().onSafetyStop)
    }

    /// Carries the choices out, and returns a sentence for each thing that could
    /// not be done. One tool's unreadable settings file does not stop the rest.
    ///
    /// Asking macOS for the notification grant is left to the caller, because it
    /// raises a dialog.
    func apply(with installer: AgentHookInstaller, now: Date) -> [String] {
        var config = SafetyConfigStore.load()
        if config.resumeWhenBatteryCharged != autoResume {
            config.resumeWhenBatteryCharged = autoResume
            SafetyConfigStore.save(config)
        }
        PreferencesSuite.defaults.set(notifyOnSafetyStop, forKey: SessionNotificationPreference.safetyStopKey)

        return AgentHookTool.allCases.filter(tools.contains).compactMap { tool in
            do {
                try installer.apply(installer.plan(.install, tool), now: now)
                return nil
            } catch {
                let reason = (error as? AgentHookError)?.message ?? error.localizedDescription
                return "\(tool.displayName) wasn't set up: \(reason)"
            }
        }
    }
}

// MARK: - The words

func onboardingTitle(_ step: OnboardingStep) -> String {
    switch step {
    case .backgroundService: return "Turn on Keepy Uppy"
    case .smartSetup: return "Choose what it does for you"
    case .ready: return "You're ready"
    }
}

func onboardingToolTitle(_ tool: AgentHookTool) -> String {
    "Keep this Mac awake while \(tool.displayName) works"
}

let onboardingToolsFootnote = "Adds hooks to the tool's own settings file, and saves a copy of the file first. It lets this Mac sleep about two minutes after the tool stops to wait for you."

let onboardingAutoResumeTitle = "Resume automatically when charged"
let onboardingAutoResumeFootnote = "If low battery stops your sessions, start them again once this Mac is plugged in and charged."

let onboardingNotifyTitle = "Tell me when a safety guard stops my sessions"
let onboardingNotifyFootnote = "macOS will ask whether Keepy Uppy may send notifications."

let onboardingReadyText = "Keepy Uppy lives in the menu bar, at the top right of your screen. Click its icon to start or stop a session. It's filled in while something is keeping this Mac awake."
let onboardingReadyFootnote = "Everything here can be changed in Settings, from the same menu."
