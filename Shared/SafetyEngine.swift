import Foundation

enum ThermalLevel: Int, Comparable, Codable {
    case nominal = 0, fair = 1, serious = 2, critical = 3
    static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Why a safety guard ended every session on this Mac.
///
/// ## `CaseIterable` — sanctioned now, having been declined once, and for a
/// different job
///
/// Plan 7's review contemplated this conformance (Task 12, item 13: *"plus
/// `SafetyReason: CaseIterable` if Task 6 chose to sanction it"*) and Plan 7
/// Task 6 **declined** it. That refusal was right for the job it was offered:
/// the conformance was wanted so a test could assert that no notification
/// string contains a `SafetyReason`, and `Sources/SessionNotifications.swift`
/// records at length why that test is vacuous — the raw values below
/// (`thermal`, `lowBattery`, `maxDuration`) are tokens no user-facing sentence
/// contains, so it passes today *and* would pass on copy reading "Your Mac was
/// overheating".
///
/// It earns its place here doing a **different job**, and the earlier refusal
/// should read as superseded rather than reversed by accident. Two callers need
/// to enumerate reasons, and neither is a string search:
///
/// 1. `Tests/SessionTests.swift` sends one `SafetyStopRecord` per reason over a
///    real XPC round trip, written over `allCases`, so a fourth reason cannot
///    escape the wire proof by nobody remembering to add it.
/// 2. `Sources/SessionNotifications.swift` welds this enum to the
///    reason-carrying notification events as a **bijection** checked over
///    `allCases` in both directions — the same weld `SessionKind.Family` has
///    with the CLI's flags and `TriggerConditionKind` has with its own pair. A
///    fourth reason then fails a test instead of quietly having no banner.
///
/// Both are "every case must be accounted for somewhere else", which is exactly
/// what `CaseIterable` is for and what a hand-written list of three is not.
enum SafetyReason: String, Equatable, Codable, CaseIterable {
    case thermal, lowBattery, maxDuration
}

enum SafetyOutcome: Equatable {
    case none
    case warn(reason: SafetyReason, actAt: Date)
    case stopAll(reason: SafetyReason)
}

/// A named cutoff rather than a raw `ThermalLevel`, because thermal states are
/// jargon in a Settings UI — "cautious/balanced/permissive" is a real choice a
/// user can make; "serious vs. critical" is not.
enum ThermalSensitivity: String, Codable, CaseIterable {
    case off, cautious, balanced, permissive

    /// nil means the guard is disabled.
    func limit(lidClosed: Bool) -> ThermalLevel? {
        switch self {
        case .off: return nil
        case .cautious: return lidClosed ? .fair : .serious
        case .balanced: return lidClosed ? .serious : .critical
        case .permissive: return .critical
        }
    }
}

struct SafetyConfig: Codable, Equatable {
    // `.balanced` is the deliberate default. `.fair` only means fans are
    // audible, so a sustained build with the lid shut reaches it within
    // minutes — defaulting there would stop the very sessions this product
    // exists to sustain, reading as "the feature is broken" rather than "the
    // guard worked". `.serious` (lid closed) means the machine is actually
    // throttling, a real signal; users wanting maximum caution can opt into
    // `.cautious` explicitly.
    var thermalSensitivity: ThermalSensitivity
    /// nil disables the guard.
    var batteryCutoff: Int?
    /// nil disables the backstop.
    var maxSessionDuration: TimeInterval?
    /// Still governs the battery cutoff: tighter while the lid is genuinely
    /// shut and the machine cannot breathe.
    var lidClosedStricter: Bool

    /// Percentage points added to `batteryCutoff` while the lid is shut.
    /// Named once here because both `breach(_:)` and the Settings pane need
    /// it: the pane tells the user the effective threshold, and a literal
    /// duplicated across that boundary would keep printing the old number
    /// after the engine changed, with no compile error and no failing test.
    static let lidClosedMargin = 5

    /// The cutoff actually applied for a given lid state, or nil when the
    /// guard is off entirely.
    func effectiveBatteryCutoff(lidClosed: Bool) -> Int? {
        guard let batteryCutoff else { return nil }
        return (lidClosed && lidClosedStricter) ? batteryCutoff + Self.lidClosedMargin : batteryCutoff
    }
    var gracePeriod: TimeInterval
    var cooldown: TimeInterval
    /// Percentage points above the cutoff the battery must recover before
    /// triggers are released again.
    var batteryHysteresis: Int
    /// Whether sessions stopped by the low-battery guard should automatically
    /// resume once this Mac is back on AC power and charged to at least
    /// `batteryResumeThreshold` (or reported `Is Charged` by IOKit).
    /// Off by default: Keepy Uppy never starts keeping a Mac awake unasked.
    var resumeWhenBatteryCharged: Bool
    /// Minimum charge percentage required on AC power before auto-resume
    /// restores stopped sessions (`80...100`, default `100`). Lowering to `80`
    /// accommodates macOS Optimized Battery Charging ("Charging on Hold").
    var batteryResumeThreshold: Int
    /// Whether the app plays a sound when the lid closes on battery with a
    /// session that will keep this Mac awake regardless. The engine ignores it;
    /// it is here because this is where Settings → Safety & Guards is saved.
    var chimeOnBatteryLidClose: Bool

    init(thermalSensitivity: ThermalSensitivity,
         batteryCutoff: Int?,
         maxSessionDuration: TimeInterval?,
         lidClosedStricter: Bool,
         gracePeriod: TimeInterval,
         cooldown: TimeInterval,
         batteryHysteresis: Int,
         resumeWhenBatteryCharged: Bool = false,
         batteryResumeThreshold: Int = BatteryState.defaultChargedThreshold,
         chimeOnBatteryLidClose: Bool = false) {
        self.thermalSensitivity = thermalSensitivity
        self.batteryCutoff = batteryCutoff
        self.maxSessionDuration = maxSessionDuration
        self.lidClosedStricter = lidClosedStricter
        self.gracePeriod = gracePeriod
        self.cooldown = cooldown
        self.batteryHysteresis = batteryHysteresis
        self.resumeWhenBatteryCharged = resumeWhenBatteryCharged
        self.batteryResumeThreshold = batteryResumeThreshold
        self.chimeOnBatteryLidClose = chimeOnBatteryLidClose
    }

    /// Hand-written so a `SafetyConfig` saved by an earlier build — before the
    /// last three fields existed — still decodes cleanly instead of failing and
    /// discarding the user's saved safety thresholds.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        thermalSensitivity = try container.decode(ThermalSensitivity.self, forKey: .thermalSensitivity)
        batteryCutoff = try container.decodeIfPresent(Int.self, forKey: .batteryCutoff)
        maxSessionDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .maxSessionDuration)
        lidClosedStricter = try container.decode(Bool.self, forKey: .lidClosedStricter)
        gracePeriod = try container.decode(TimeInterval.self, forKey: .gracePeriod)
        cooldown = try container.decode(TimeInterval.self, forKey: .cooldown)
        batteryHysteresis = try container.decode(Int.self, forKey: .batteryHysteresis)
        resumeWhenBatteryCharged = try container.decodeIfPresent(Bool.self, forKey: .resumeWhenBatteryCharged) ?? false
        batteryResumeThreshold = try container.decodeIfPresent(Int.self, forKey: .batteryResumeThreshold)
            ?? BatteryState.defaultChargedThreshold
        chimeOnBatteryLidClose = try container.decodeIfPresent(Bool.self, forKey: .chimeOnBatteryLidClose) ?? false
    }

    static let `default` = SafetyConfig(
        thermalSensitivity: .balanced,
        batteryCutoff: 10,
        maxSessionDuration: 8 * 3600,
        lidClosedStricter: true,
        gracePeriod: 60,
        cooldown: 300,
        batteryHysteresis: 5,
        resumeWhenBatteryCharged: false,
        batteryResumeThreshold: BatteryState.defaultChargedThreshold
    )
}

struct SafetyInputs {
    let thermal: ThermalLevel
    let batteryPercentage: Int?
    let onBattery: Bool
    let lidClosed: Bool
    let oldestSessionAge: TimeInterval?
    let now: Date
}

/// Pure reducer. No I/O, no clock of its own — every input including `now`
/// arrives in `SafetyInputs`, so all of this is testable instantly.
struct SafetyEngine {
    var config: SafetyConfig
    /// The guard that is about to act, and when, while its grace period runs.
    private(set) var pendingWarning: (reason: SafetyReason, actAt: Date)?
    private(set) var suppressionReason: SafetyReason?
    private var thermalHistory = ThermalHistory()
    /// When the triggering condition most recently began looking recovered.
    /// Reset to nil whenever conditions breach again, so a still-active (or
    /// flapping-just-below-recovery) condition can never accumulate a stale
    /// head start on the cooldown clock.
    private var recoveredSince: Date?

    /// Battery time the current run of sessions has spent, and the reading it
    /// was last measured from.
    ///
    /// The backstop is a budget of *battery* time rather than wall clock,
    /// because the risk it guards against is a forgotten session flattening a
    /// battery or cooking a closed laptop in a bag — neither of which a
    /// mains-powered Mac is doing. Timing wall clock instead ended the exact
    /// session `keepy-uppy on` exists to hold open.
    ///
    /// It has to be *accrued* rather than measured from an unplug instant, for
    /// the failure either alternative produces:
    ///
    /// - Gating a wall-clock check on `onBattery` stops everything the moment
    ///   the charger leaves a Mac that has been plugged in all day, since
    ///   `age >= maximum` is already true. A guard that fires on unplugging is
    ///   worse than no guard, because it fires exactly when the user is leaving.
    /// - Restarting the clock on each unplug means a laptop that touches a
    ///   charger occasionally never reaches the backstop at all.
    ///
    /// Like `pendingWarning` and `recoveredSince`, this is engine-local and so
    /// starts fresh if the daemon restarts under a live session. That is the
    /// existing behaviour of every other clock here, not a new gap.
    private var batteryTimeAccrued: TimeInterval = 0
    private var batteryClockLastRead: Date?

    init(config: SafetyConfig) { self.config = config }

    /// True while a trigger-driven start must not be honoured. Manual starts
    /// are always allowed; this only gates automation (spec §7).
    var triggersSuppressed: Bool { suppressionReason != nil }

    /// When the cooldown runs out, if nothing breaches again first. Nil while
    /// the condition that caused it persists: the clock has not started.
    var triggersSuppressedUntil: Date? {
        guard suppressionReason != nil else { return nil }
        return recoveredSince?.addingTimeInterval(config.cooldown)
    }

    var thermalTrend: ThermalTrend { thermalHistory.trend }

    mutating func evaluate(_ inputs: SafetyInputs) -> SafetyOutcome {
        thermalHistory.record(inputs.thermal, at: inputs.now)
        advanceBatteryClock(inputs)
        releaseSuppressionIfClear(inputs)

        guard let reason = breach(inputs) else {
            pendingWarning = nil
            return .none
        }

        // The lid being shut means nobody can see a warning, so acting late
        // to display one is exactly backwards.
        let warningIsPointless = inputs.lidClosed
        if warningIsPointless || reason == .maxDuration {
            return stop(reason: reason, at: inputs.now)
        }

        if let pending = pendingWarning, pending.reason == reason {
            return inputs.now >= pending.actAt
                ? stop(reason: reason, at: inputs.now)
                : .warn(reason: reason, actAt: pending.actAt)
        }

        let actAt = inputs.now.addingTimeInterval(config.gracePeriod)
        pendingWarning = (reason, actAt)
        return .warn(reason: reason, actAt: actAt)
    }

    private mutating func stop(reason: SafetyReason, at now: Date) -> SafetyOutcome {
        pendingWarning = nil
        suppressionReason = reason
        // A breach just happened, so by definition recovery isn't in
        // progress right now.
        recoveredSince = nil
        return .stopAll(reason: reason)
    }

    /// Accrues battery time between readings, and only between readings: a
    /// stretch the engine never saw is a stretch nobody can vouch for.
    private mutating func advanceBatteryClock(_ inputs: SafetyInputs) {
        // Nothing to time, and the next run must start from zero rather than
        // inherit a spent budget.
        guard inputs.oldestSessionAge != nil else {
            batteryTimeAccrued = 0
            batteryClockLastRead = nil
            return
        }
        guard inputs.onBattery else {
            // Pause, keeping what has been spent.
            batteryClockLastRead = nil
            return
        }
        if let last = batteryClockLastRead {
            batteryTimeAccrued += inputs.now.timeIntervalSince(last)
        }
        batteryClockLastRead = inputs.now
    }

    private func breach(_ inputs: SafetyInputs) -> SafetyReason? {
        if let limit = config.thermalSensitivity.limit(lidClosed: inputs.lidClosed),
           inputs.thermal >= limit {
            return .thermal
        }
        if isHeatingUpShut(inputs) { return .thermal }
        if inputs.onBattery, let level = inputs.batteryPercentage,
           let effective = config.effectiveBatteryCutoff(lidClosed: inputs.lidClosed) {
            if level <= effective { return .lowBattery }
        }
        if let maximum = config.maxSessionDuration, inputs.onBattery,
           batteryTimeAccrued >= maximum {
            return .maxDuration
        }
        return nil
    }

    /// A Mac in a bag: shut, on battery, and gone from cool to throttling inside
    /// three minutes without once cooling on the way. Waiting for the level the
    /// user chose would mean waiting for it to get worse, with no air to stop it.
    ///
    /// This only ever adds a stop under `.permissive`. The two stricter settings
    /// already stop a shut Mac at `.serious` or sooner, climb or no climb, and a
    /// shut Mac never waits out the grace period.
    private func isHeatingUpShut(_ inputs: SafetyInputs) -> Bool {
        guard inputs.lidClosed, inputs.onBattery else { return false }
        switch config.thermalSensitivity {
        case .off, .cautious, .balanced:
            return false
        case .permissive:
            return inputs.thermal >= .serious
                && thermalHistory.earliest == .nominal && thermalHistory.trend == .rising
        }
    }

    /// Cooldown release must be anchored to when conditions *recovered*, not
    /// to when the episode began. Anchoring to episode start inverts the risk
    /// profile: a long, severe episode would already have outlived the
    /// cooldown by the time it finally cooled, so triggers would re-arm on
    /// the very first good reading with no settling time, while a brief
    /// episode waits the full period regardless of how mild it was.
    private mutating func releaseSuppressionIfClear(_ inputs: SafetyInputs) {
        guard let reason = suppressionReason else { return }

        guard recovered(reason, inputs) else {
            recoveredSince = nil
            return
        }

        let since = recoveredSince ?? inputs.now
        recoveredSince = since
        if inputs.now.timeIntervalSince(since) >= config.cooldown {
            suppressionReason = nil
            recoveredSince = nil
        }
    }

    private func recovered(_ reason: SafetyReason, _ inputs: SafetyInputs) -> Bool {
        switch reason {
        case .thermal:
            return inputs.thermal == .nominal
        case .lowBattery:
            guard let cutoff = config.batteryCutoff else { return true }
            // Plugging in removes the danger outright, regardless of what
            // the percentage happens to read.
            if !inputs.onBattery { return true }
            // Must strictly clear the threshold. With defaults the
            // lid-closed breach threshold (cutoff + 5 = 15) and this
            // recovery threshold (cutoff + hysteresis = 15) coincide at
            // exactly 15%; `>=` would let the engine consider itself
            // recovered while still breaching, releasing and immediately
            // re-breaching in the same evaluation.
            return (inputs.batteryPercentage ?? 100) > cutoff + config.batteryHysteresis
        case .maxDuration:
            // Mirrors `breach`: plugging in removes the danger outright, and
            // otherwise the budget has to have actually come back — which it
            // does when the stopped sessions leave and `advanceBatteryClock`
            // resets the accrual.
            if !inputs.onBattery { return true }
            return batteryTimeAccrued < (config.maxSessionDuration ?? .infinity)
        }
    }
}

/// Pure state for restoring sessions ended by the low-battery safety guard once
/// this Mac is plugged in and charged to the configured threshold.
///
/// Lives in `Shared/` (like `SafetyEngine` and `SafetyStopLog`) because
/// `Helper/` is not reachable from the test target: every rule about what is
/// captured, what cancels it, and which stopped sessions are still valid to
/// restore is pure value-type logic pinned by `SafetyEngineTests`.
struct LowBatteryResumeQueue: Equatable {
    private(set) var pending: [Session] = []

    var isEmpty: Bool { pending.isEmpty }

    /// Records the sessions a `.lowBattery` safety stop just ended.
    mutating func capture(_ stopped: [Session]) {
        pending = stopped
    }

    /// Drops every pending session (e.g., `stopAll(all: true)`,
    /// `prepareForRemoval()`, toggling auto-resume off, or a non-battery
    /// safety stop).
    mutating func clear() {
        pending = []
    }

    /// Drops pending sessions belonging to a specific client identity
    /// (e.g., `stopAll(all: false)`).
    mutating func cancel(ownedBy owner: ClientID) {
        pending.removeAll { $0.owner == owner }
    }

    /// Drops pending sessions belonging to a user account (e.g., when that
    /// user manually starts or stops a session, taking over from auto-resume).
    mutating func cancel(ownerUID: UInt32) {
        pending.removeAll { $0.ownerUID == ownerUID }
    }

    /// Drops pending `.clientBound` sessions for a client that disconnected, so
    /// auto-resume can never resurrect a session whose client is gone (spec §5).
    mutating func clientDisconnected(_ owner: ClientID) {
        pending.removeAll { $0.owner == owner && $0.persistence == .clientBound }
    }

    /// Drops pending agent-evaluated sessions for a user whose last agent
    /// disconnected (spec §5: no session outlives its evidence).
    mutating func agentDisappeared(userID: UInt32) {
        pending.removeAll { !$0.kind.isDaemonEvaluable && $0.ownerUID == userID }
    }

    /// Returns the sessions eligible to restore right now, or `nil` if the
    /// queue is not ready to fire yet (empty, not yet charged on AC, or a
    /// safety warning/breach is active).
    ///
    /// Returning `[]` (non-nil empty) means conditions *are* ready to resume,
    /// but every pending session has expired or gone stale — the caller should
    /// clear the queue so nothing lingers.
    ///
    /// Deliberately non-mutating: `DaemonRuntime` clears the queue only after
    /// `applyLocked()` confirms the machine entered the restored power plan, so
    /// a failed apply can retry on the next 5s tick.
    func eligibleToRestore(
        battery: BatteryState,
        threshold: Int,
        safetyOutcome: SafetyOutcome,
        activeSessions: [Session],
        liveConnectionsByClient: [ClientID: Int],
        liveAgentConnectionsByUser: [UInt32: Int],
        now: Date
    ) -> [Session]? {
        guard !pending.isEmpty else { return nil }
        guard safetyOutcome == .none else { return nil }
        guard battery.chargedReading(minimumPercentage: threshold).isConfidentlyPresent else {
            return nil
        }

        let liveIDs = Set(activeSessions.map(\.id))
        let liveTriggerIDs = Set(activeSessions.compactMap(\.triggerID))

        return pending.filter { session in
            if liveIDs.contains(session.id) { return false }
            if let triggerID = session.triggerID, liveTriggerIDs.contains(triggerID) {
                return false
            }
            if let deadline = session.kind.deadline, deadline <= now {
                return false
            }
            if session.persistence == .clientBound,
               liveConnectionsByClient[session.owner, default: 0] <= 0 {
                return false
            }
            if !session.kind.isDaemonEvaluable,
               liveAgentConnectionsByUser[session.ownerUID, default: 0] <= 0 {
                return false
            }

            switch session.kind {
            case .whileOnACPower:
                if !battery.source.acPowerReading.isConfidentlyPresent { return false }
            case .whileBatteryCharged(let minPct):
                if !battery.chargedReading(minimumPercentage: minPct).isConfidentlyPresent {
                    return false
                }
            case .whileOnSchedule(let schedule):
                if !schedule.includes(now) { return false }
            default:
                break
            }

            return true
        }
    }
}
