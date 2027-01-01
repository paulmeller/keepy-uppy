import Foundation

/// What the background service can see right now: how much headroom is left
/// before a guard acts, and what it is waiting for.
///
/// Read-only, and about the machine rather than any session. The one exception
/// is `pendingResumeCount`, which covers only the user who asked, because it is
/// what `HelperProtocol.cancelPendingResume` would cancel for them.
struct DaemonTelemetry: Codable, Equatable {
    let batteryPercentage: Int?
    let powerSource: PowerSource
    let isCharged: Bool
    /// The charge at which the battery guard acts, with the lid as it is now.
    /// Nil when the guard is off. Sent rather than worked out by the client:
    /// with two people logged in, the service may be following the other one's
    /// settings.
    let effectiveBatteryCutoff: Int?
    /// Nil on AC power, with the guard off, or while macOS has no estimate,
    /// which is usual for the first minutes after unplugging.
    let estimatedMinutesUntilBatteryCutoff: Int?

    let thermalLevel: ThermalLevel
    let thermalTrend: ThermalTrend
    let lidClosed: Bool

    /// When triggers may start sessions again. Nil when they already may, and
    /// also while whatever tripped the guard is still going on, since the
    /// cooldown only starts once it clears. `suppressionReason` tells the two
    /// apart.
    let triggersSuppressedUntil: Date?
    let suppressionReason: SafetyReason?

    /// The asking user's sessions waiting for the battery to recover.
    let pendingResumeCount: Int
    /// The charge they are waiting for. Nil when none are waiting.
    let pendingResumeThreshold: Int?

    /// The guard about to end everything, and when. Nil when none is, and from
    /// a service too old to say. Never set with the lid shut, when a guard acts
    /// at once.
    var pendingStopReason: SafetyReason? = nil
    var pendingStopAt: Date? = nil
}

extension DaemonTelemetry {
    /// Assembles a snapshot from what the service already holds. Here rather
    /// than in `DaemonRuntime`, which no test can reach.
    init(battery: BatteryState, secondsUntilEmpty: TimeInterval?,
         thermalLevel: ThermalLevel, lidClosed: Bool,
         safety: SafetyEngine, pendingResume: LowBatteryResumeQueue, userID: UInt32) {
        let cutoff = safety.config.effectiveBatteryCutoff(lidClosed: lidClosed)
        let waiting = pendingResume.pending.filter { $0.ownerUID == userID }.count
        self.init(
            batteryPercentage: battery.percentage,
            powerSource: battery.source,
            isCharged: battery.isCharged,
            effectiveBatteryCutoff: cutoff,
            estimatedMinutesUntilBatteryCutoff: Self.minutesUntilCutoff(
                battery: battery, cutoff: cutoff, secondsUntilEmpty: secondsUntilEmpty),
            thermalLevel: thermalLevel,
            thermalTrend: safety.thermalTrend,
            lidClosed: lidClosed,
            triggersSuppressedUntil: safety.triggersSuppressedUntil,
            suppressionReason: safety.suppressionReason,
            pendingResumeCount: waiting,
            pendingResumeThreshold: waiting > 0 ? safety.config.batteryResumeThreshold : nil,
            pendingStopReason: safety.pendingWarning?.reason,
            pendingStopAt: safety.pendingWarning?.actAt)
    }

    /// macOS estimates the time until the battery is *empty*. The guard acts
    /// sooner, so only the share of the charge above the cutoff counts.
    static func minutesUntilCutoff(battery: BatteryState, cutoff: Int?,
                                   secondsUntilEmpty: TimeInterval?) -> Int? {
        guard battery.source == .battery, let cutoff,
              let current = battery.percentage, current > 0,
              let secondsUntilEmpty, secondsUntilEmpty.isFinite, secondsUntilEmpty >= 0
        else { return nil }
        let share = Double(max(0, current - cutoff)) / Double(current)
        return Int(secondsUntilEmpty * share / 60)
    }
}
