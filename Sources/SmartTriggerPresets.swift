import Foundation

let smartPresetsTitle = "Smart Presets"

/// The rules worth offering as one click in Settings → Triggers.
///
/// Each makes an ordinary rule, exactly the one the Add sheet would save with
/// its other controls untouched, so there is nothing special about it afterwards.
enum SmartTriggerPreset: CaseIterable, Identifiable {
    case incomingSSH, largeTransfers, diskActivity, xcodeBuilds

    var id: Self { self }

    var title: String {
        switch self {
        case .incomingSSH: return "Incoming SSH connections"
        case .largeTransfers: return "Large uploads & downloads"
        case .diskActivity: return "Disk backups & builds"
        case .xcodeBuilds: return "Xcode builds"
        }
    }

    /// The tooltip: what it watches, and the limit worth knowing first.
    var detail: String {
        switch self {
        case .incomingSSH:
            return "Keeps this Mac awake while someone is logged in to it over SSH."
        case .largeTransfers:
            return "Keeps this Mac awake while network traffic is at least \(ThroughputThreshold.defaultNetworkKBps) KB/s, until 2 quiet minutes have passed."
        case .diskActivity:
            return "Keeps this Mac awake while disk activity is at least \(ThroughputThreshold.defaultDiskMBps) MB/s, until 2 quiet minutes have passed."
        case .xcodeBuilds:
            return "Keeps this Mac awake while xcodebuild is running. Builds started inside the Xcode app don't use it."
        }
    }

    var condition: TriggerCondition {
        switch self {
        case .incomingSSH: return .sshSessionActive
        case .largeTransfers: return .networkBusy(minKBps: ThroughputThreshold.defaultNetworkKBps)
        case .diskActivity: return .diskBusy(minMBps: ThroughputThreshold.defaultDiskMBps)
        case .xcodeBuilds: return .processRunning(processName: "xcodebuild")
        }
    }

    func makeRule() -> TriggerRule {
        TriggerRule(id: UUID(), condition: condition, defaultKind: .indefinite, enabled: true,
                    effect: TriggerEffect.default(for: condition))
    }

    /// Whether the list already has this rule. Compared on the condition alone:
    /// one that is switched off, or has a different duration, is still that rule
    /// and is better edited than duplicated.
    func isCovered(by rules: [TriggerRule]) -> Bool {
        rules.contains { $0.condition == condition }
    }

    /// Adds the rule, unless the list already has it.
    func add(to rules: inout [TriggerRule]) {
        if !isCovered(by: rules) { rules.append(makeRule()) }
    }
}
