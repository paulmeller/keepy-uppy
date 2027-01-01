import AppKit

/// Spots the lid being shut on a Mac that is about to stay awake on battery:
/// the moment before it goes into a bag by mistake.
struct LidCloseWatcher {
    private var lidWasClosed: Bool?

    /// True once per closing. Anything unknown counts as unknown rather than
    /// open, so reconnecting to the service with the lid already shut is not
    /// mistaken for somebody shutting it.
    mutating func lidJustClosed(_ telemetry: DaemonTelemetry?, sessions: [Session]) -> Bool {
        defer { lidWasClosed = telemetry?.lidClosed }
        guard let telemetry, telemetry.lidClosed, lidWasClosed == false else { return false }
        // The service's own reduction, so this is "will it stay awake shut?"
        // whoever's session the answer comes from.
        return telemetry.powerSource == .battery
            && PowerPlan.reduce(sessions.map(\.power)).sleepDisabled
    }
}

@MainActor
final class LidCloseChime {
    private var watcher = LidCloseWatcher()
    private let isEnabled: () -> Bool
    private let play: () -> Void

    init(isEnabled: @escaping () -> Bool = { SafetyConfigStore.load().chimeOnBatteryLidClose },
         play: @escaping () -> Void = LidCloseChime.playSound) {
        self.isEnabled = isEnabled
        self.play = play
    }

    func observe(_ telemetry: DaemonTelemetry?, sessions: [Session]) {
        if watcher.lidJustClosed(telemetry, sessions: sessions), isEnabled() { play() }
    }

    /// Silent under XCTest, whatever a test has saved: the suite runs inside
    /// this app.
    nonisolated static func playSound() {
        guard !PreferencesSuite.isRunningTests else { return }
        NSSound(named: "Submarine")?.play()
    }
}

let lidCloseChimeTitle = "Play a sound when the lid closes on battery"
let lidCloseChimeFootnote = "A reminder that this Mac is staying awake, before it goes in a bag. It plays within a few seconds, only when a session is holding this Mac awake with the lid closed, and only while Keepy Uppy is in the menu bar."
