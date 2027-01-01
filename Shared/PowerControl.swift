import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os

/// `Shared/` is compiled into all four targets, so it cannot reach the
/// daemon's `helperLogger` (which lives in `Helper/`). Assertion transitions
/// are the one part of this file worth a log line of their own — they are the
/// mechanism a user can independently check with `pmset -g assertions`, and a
/// create that silently failed is otherwise invisible.
let powerLogger = Logger(subsystem: "au.com.workwireless.keepy-uppy", category: "power")

enum SleepState: Equatable {
    case disabled
    case enabled
    case unknown
}

/// The raw values are a wire format: `DaemonTelemetry` carries one.
enum PowerSource: String, Equatable, Codable {
    case battery
    case acPower
    case unknown
}

extension PowerSource {
    /// "Is AC power present?" as a tri-state, so that `.unknown` — IOKit
    /// declining to answer, which `PowerControl.batteryState()` returns
    /// whenever `IOPSCopyPowerSourcesInfo` or `IOPSCopyPowerSourcesList`
    /// fails — cannot collapse into "on battery."
    ///
    /// The agent already had this mapping written out inline for evaluating
    /// `.acPowerConnected` triggers. The daemon did not, and that was a real
    /// defect with real consequences: `DaemonRuntime.tickLocked` tested
    /// `battery.source != .acPower` and, on a match, applied
    /// `.acPowerDisconnected`, which **ends every `.whileOnACPower`
    /// session**. So a single failed power read ended sessions and let the
    /// Mac sleep, with the machine still plugged in — precisely the bug the
    /// tri-state observer contract exists to prevent, in the one component
    /// that had never been converted. Both now go through this one property,
    /// so they cannot drift apart again.
    ///
    /// See `ConditionReading` for the rule this feeds: only `.absent` may
    /// end a session, only `.present` may start one, `.undetermined` does
    /// neither.
    var acPowerReading: ConditionReading {
        switch self {
        case .acPower: return .present
        case .battery: return .absent
        case .unknown: return .undetermined
        }
    }
}

struct BatteryState: Equatable {
    /// Allowed percentage thresholds for "battery is charged" (both the
    /// `.batteryCharged` trigger / `.whileBatteryCharged` session kind and
    /// low-battery auto-resume). 80% accommodates macOS Optimized Battery
    /// Charging ("Charging on Hold"); 100% requires a full charge.
    static let chargedThresholdRange = 80...100
    static let defaultChargedThreshold = 100

    let percentage: Int?
    let source: PowerSource
    /// Whether IOKit explicitly reports `kIOPSIsChargedKey` (`"Is Charged"`).
    /// Useful when macOS considers a plugged-in battery full even if the
    /// reported percentage is rounded (e.g. 99%) or temporarily absent.
    let isCharged: Bool

    init(percentage: Int?, source: PowerSource, isCharged: Bool) {
        self.percentage = percentage
        self.source = source
        self.isCharged = isCharged
    }

    /// "Is this Mac on AC power and charged to at least `minimumPercentage`
    /// (or reported fully charged by IOKit)?" as a tri-state `ConditionReading`.
    ///
    /// Follows `ConditionReading`'s safety rule:
    /// * `.unknown` source (failed IOKit read) -> `.undetermined`, so a hiccup
    ///   neither fires a trigger nor ends a live `.whileBatteryCharged` session.
    /// * `.battery` (unplugged) -> `.absent`, even at 100%.
    /// * `.acPower` with `isCharged == true` -> `.present`.
    /// * `.acPower` with a known `percentage` -> `.present` iff `percentage >= minimumPercentage`.
    /// * `.acPower` with neither `isCharged` nor a percentage (e.g., a desktop
    ///   Mac with no battery, or a partial IOKit read) -> `.undetermined`, so
    ///   it never fires a trigger or admits a session, and a partial read on a
    ///   laptop never falsely ends a live one.
    func chargedReading(minimumPercentage: Int = Self.defaultChargedThreshold) -> ConditionReading {
        switch source {
        case .unknown:
            return .undetermined
        case .battery:
            return .absent
        case .acPower:
            if isCharged { return .present }
            guard let percentage else { return .undetermined }
            return ConditionReading(percentage >= minimumPercentage)
        }
    }
}

enum PowerControl {
    // MARK: - Sleep setting (privileged write, unprivileged read)

    private static let sleepDisabledKey = "SleepDisabled" as CFString

    static func sleepDisabled() -> Bool {
        guard let settings = IOPMCopySystemPowerSettings()?.takeRetainedValue() as? [String: Any]
        else { return false }
        return (settings["SleepDisabled"] as? Bool) ?? false
    }

    /// Requires root. Returns true on success.
    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> Bool {
        let value = (disabled ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef
        return IOPMSetSystemPowerSetting(sleepDisabledKey, value) == kIOReturnSuccess
    }

    // MARK: - Battery (public API)

    static func batteryState() -> BatteryState {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else {
            return BatteryState(percentage: nil, source: .unknown, isCharged: false)
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(blob, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            return parseBattery(from: description)
        }
        // No battery (desktop Mac): report AC without a percentage.
        return BatteryState(percentage: nil, source: .acPower, isCharged: false)
    }

    /// macOS's estimate of how long until the battery is empty, in seconds.
    static func secondsUntilBatteryEmpty() -> TimeInterval? {
        knownTimeRemaining(IOPSGetTimeRemainingEstimate())
    }

    /// IOKit answers "still working it out" and "plugged in" with negative
    /// numbers, which must not reach anything that does arithmetic.
    static func knownTimeRemaining(_ estimate: CFTimeInterval) -> TimeInterval? {
        estimate >= 0 ? estimate : nil
    }

    /// Pure half, split out so battery logic is testable without hardware.
    static func parseBattery(from description: [String: Any]) -> BatteryState {
        let source: PowerSource
        switch description[kIOPSPowerSourceStateKey as String] as? String {
        case kIOPSBatteryPowerValue: source = .battery
        case kIOPSACPowerValue: source = .acPower
        default: source = .unknown
        }

        var percentage: Int?
        if let current = description[kIOPSCurrentCapacityKey as String] as? Int,
           let max = description[kIOPSMaxCapacityKey as String] as? Int,
           max > 0 {
            percentage = Int((Double(current) / Double(max) * 100).rounded())
        }

        let isCharged = (description[kIOPSIsChargedKey as String] as? Bool) ?? false

        return BatteryState(percentage: percentage, source: source, isCharged: isCharged)
    }
}

// MARK: - Power assertions
//
// The second of the two mechanisms. Read `.superpowers/sdd/power-assertion-
// research.md` before changing anything here; the short version is:
//
//   `SleepDisabled` (above)          `IOPMAssertion` (below)
//   survives lid close: YES          survives lid close: NO (15/15 observed
//                                      clamshell sleeps happened with
//                                      sleep-preventing assertions live)
//   scope: one global boolean        scope: per-process, refcounted by the OS
//   privilege: root                  privilege: none
//   on holder death: PERSISTS        on holder death: auto-released
//     (across reboot, too)             (`powerd` logs it as `ClientDied`)
//   display sleep separately: no     display sleep separately: yes
//   API: undeclared SPI              API: public, headered
//
// They are complementary, not alternatives, and they are kept deliberately
// separate here rather than unified behind one abstraction: `setSleepDisabled`
// needs converge-to-safe-at-launch reconciliation *because* it persists, and
// assertions do not. Unifying would force the safer mechanism to inherit the
// more dangerous one's ceremony, and would hide exactly the asymmetry that has
// to stay visible.

/// The **only** three assertion types this project may use.
///
/// `kIOPMAssertionTypePreventSystemSleep` is deliberately absent and must stay
/// absent. Its own header says "Deprecated in 10.9. This assertion is not
/// supported in any OS X releases", and it was observed returning
/// `kIOReturnSuccess`, appearing in `pmset`'s per-process listing, and moving
/// **no** system-wide counter — it fails silently, which is the worst failure
/// mode available to a thing whose job is keeping a Mac awake.
/// `PowerAssertionTypeTests` pins that absence.
enum PowerAssertionType: String, CaseIterable, Equatable, Hashable {
    /// `PreventUserIdleSystemSleep`. "The display may dim and idle sleep …
    /// but the system may not idle sleep." The mode most long-running
    /// headless work actually wants.
    case preventIdleSystemSleep
    /// `PreventUserIdleDisplaySleep`. Note the header's own aside: "While the
    /// display is prevented from dimming, the system cannot go into idle
    /// sleep" — so this one *implies* the other rather than being orthogonal
    /// to it. `PowerPlan.reduce` still holds both explicitly; see there.
    case preventIdleDisplaySleep
    /// `PreventDiskIdle`. "Prevent attached disks from idling into lower power
    /// states." Real, undeprecated, and shipped as `caffeinate -m` — unlike
    /// `kIOPMAssertionTypePreventSystemSleep`, which is four hundred lines
    /// further down the same header carrying "not supported in any OS X
    /// releases". Measured moving the system-wide level 0 → 1 → 0 on this
    /// machine; see `.superpowers/sdd/plan6-drive-alive-research.md`.
    ///
    /// Two things this does NOT do, both from Apple's own doc comment, and both
    /// of which have to reach the user in `Sources/SessionDisplay.swift`: it is
    /// **system-wide, never per-device** (no public assertion takes a device —
    /// the same research grepped four `pwr_mgt` headers for one and found
    /// nothing but a decade-dead notification API), and it "doesn't increase a
    /// disk's power state" — it suspends macOS's `disksleep` timer and has no
    /// authority over an external enclosure's own firmware.
    case preventDiskIdle

    /// The IOKit type string.
    ///
    /// These constants are `#define … CFSTR("…")` macros, which Clang imports
    /// into Swift as plain `String` — *not* `CFString`, which is why the
    /// `as CFString` bridge lives at the call site rather than here. Verified
    /// by compiling `type(of: kIOPMAssertPreventUserIdleSystemSleep)`, which
    /// prints `String`.
    var ioKitType: String {
        switch self {
        case .preventIdleSystemSleep: return kIOPMAssertPreventUserIdleSystemSleep
        case .preventIdleDisplaySleep: return kIOPMAssertPreventUserIdleDisplaySleep
        case .preventDiskIdle: return kIOPMAssertPreventDiskIdle
        }
    }

    /// The `AssertionName` handed to `IOPMAssertionCreateWithName`. This is
    /// free external observability — it is what a user (or the manual test
    /// checklist) sees in `pmset -g assertions`, so it is written to be read
    /// by a human looking for why their Mac will not sleep. Max 128 chars per
    /// the header.
    ///
    /// **ASCII only, deliberately.** The first version of these strings used
    /// an em dash and `pmset -g assertions` printed it as a replacement
    /// character:
    ///
    ///     pid 83699(probe): […] named: "Keepy Uppy <?> keeping the system awake"
    ///
    /// The name exists to be read in exactly that output, so it has to survive
    /// exactly that output.
    /// `PowerAssertionTypeTests.testAssertionNamesIdentifyTheAppAndSurvivePmsetOutput`
    /// pins the constraint.
    var assertionName: String {
        switch self {
        case .preventIdleSystemSleep: return "Keepy Uppy: keeping the system awake"
        case .preventIdleDisplaySleep: return "Keepy Uppy: keeping the display awake"
        // "disks", plural and unqualified, because the assertion is
        // system-wide: there is no public way to scope one to a drive, and a
        // name reading "keeping this disk awake" in `pmset -g assertions` would
        // be the first place a user learned otherwise.
        case .preventDiskIdle: return "Keepy Uppy: keeping attached disks awake"
        }
    }
}

/// What one session asks of the machine: how it keeps it awake, and whether it
/// also holds disks out of idle. The input to `PowerPlan.reduce`.
///
/// A struct rather than two parameters for the reason `PowerPlanHolder.apply`
/// takes a whole `PowerPlan` rather than a bare `Set<PowerAssertionType>`: an
/// entry point that accepts one axis is an entry point somebody calls with one
/// axis, and the omission is silent. Under-applying now requires *fabricating a
/// different request*, which is a visible false statement at the call site.
///
/// **No member has a default**, following `ObserverSet` and now `Session`. A
/// fourth axis must be answered for at every construction site rather than
/// substituted.
///
/// ## `Codable`, and why its decoder is stricter than `Session`'s
///
/// It crosses the wire on its own as of Plan 8 Task 8
/// (`HelperProtocol.changeSessionPower`), encoded exactly the way `Session` is
/// and for the same reason — whitelisting Swift types for `NSSecureCoding` is
/// far more ceremony than encoding a `Codable` struct.
///
/// Synthesized, so **every key is required**: an absent `wakeMode` or
/// `keepsDisksAwake` throws rather than defaulting. That is the deliberate
/// opposite of `Session.init(from:)`, whose hand-written decoder defaults both
/// axes, and the difference is not an inconsistency — it is which problem each
/// decoder is for:
///
/// * `Session` decodes payloads written by **other vintages**: a stored session
///   from before a field existed, and a start request from a client of a
///   different build. Defaulting is what keeps those talking at all, and
///   `SessionPowerSkew` exists to detect what it costs.
/// * This type only ever decodes a payload from a client that has already
///   established, before sending, that the daemon is new enough to have this
///   verb at all (`DaemonCapability`). There is no older vintage on either end
///   of that wire, so a missing axis is not an old client — it is half a
///   request, which is the exact thing every doc comment above refuses to
///   accept.
struct PowerRequest: Equatable, Codable {
    let wakeMode: WakeMode
    let keepsDisksAwake: Bool
}

/// What the machine's power state should be, given the sessions that are
/// currently live: the pure reduction, and the piece that carries the safety
/// semantics.
///
/// ## The two axes
///
/// The spec frames clamshell as "a second axis, not a third enum value", while
/// `WakeMode` is a flat three-case enum. Both are right, at different layers,
/// and this type is where they meet:
///
/// - `WakeMode` is a **user-facing choice** — one radio button, one CLI flag,
///   one value on the wire. Three named points, not a 2×2 grid to fill in.
/// - `PowerPlan` is the **mechanism**, and there the two axes are real and
///   must not be conflated, because they are backed by different APIs with
///   different privilege, lifetime, and failure semantics:
///     - `assertions` — *how much idle sleep to prevent* (system only, or
///       system and display). Unprivileged, refcounted, auto-released.
///     - `sleepDisabled` — *may the lid be shut?* Root-only, global,
///       persistent across process death and reboot.
///
/// The three `WakeMode` cases are the three *reachable* points of that grid
/// for a single session; the fourth cell (display held awake **and** lid may
/// be shut) is a contradiction to ask for, because a shut lid sleeps the
/// display in hardware regardless. It is still reachable here, and correctly
/// so, as the *union* of two live sessions wanting different things — which is
/// precisely why the reduction, and not the enum, is where the axes have to
/// live.
struct PowerPlan: Equatable {
    /// Axis 1. At most one assertion of each type is ever held, no matter how
    /// many sessions want it — the OS refcounts per creation, so one
    /// assertion per session would only leak `IOPMAssertionID`s.
    let assertions: Set<PowerAssertionType>
    /// Axis 2. One global boolean with no refcount of its own, so it must be
    /// cleared exactly when the *last* clamshell session ends.
    let sleepDisabled: Bool

    /// No sessions: nothing held, and the Mac may sleep normally again.
    static let sleepAllowed = PowerPlan(assertions: [], sleepDisabled: false)

    /// The reduction: what every live session asks of the machine
    /// (`PowerRequest`) becomes the assertions to hold and whether the global
    /// setting is on.
    ///
    /// It is a **union**, so the strongest request wins on each axis
    /// independently and no session can weaken another's. Order-independent
    /// and duplicate-insensitive by construction.
    ///
    /// It takes whole `PowerRequest`s rather than `WakeMode`s and `Bool`s
    /// because a reduction that accepted one axis is a reduction somebody calls
    /// with one axis — the argument `PowerPlanHolder.apply` already makes about
    /// `PowerPlan`, one layer up. A session's request comes from `Session.power`
    /// as a single value, so no caller ever assembles it field by field.
    ///
    /// Two decisions worth stating outright, because neither is forced:
    ///
    /// 1. **Every live mode takes the system assertion**, including
    ///    `.clamshell` and including `.systemAndDisplay` (whose display
    ///    assertion already implies it). Holding it unconditionally makes the
    ///    system assertion's lifetime exactly "some session is live", which
    ///    removes a whole class of transition bug: shrinking from
    ///    `{.systemAndDisplay}` to `{.system}` can never open a window with
    ///    nothing held. It is also defence in depth for `.clamshell`, whose
    ///    real mechanism is root-only undeclared SPI that can fail — if
    ///    `setSleepDisabled` returns false, idle sleep is still prevented,
    ///    and `pmset -g assertions` still shows a user why. The redundancy
    ///    costs one assertion.
    /// 2. **`.clamshell` does not take the display assertion.** The lid is
    ///    shut; there is no display to hold awake, and asking would be a
    ///    contradiction rather than a harmless no-op.
    ///
    /// The disk axis is the one that is genuinely independent of the other two:
    /// every combination is legal, `keepsDisksAwake` is read on its own, and no
    /// `WakeMode` implies it either way. "Let the screen sleep, keep the backup
    /// drive spun up" is a coherent request, and so is its opposite.
    static func reduce<Requests: Sequence>(_ requests: Requests) -> PowerPlan
    where Requests.Element == PowerRequest {
        var assertions: Set<PowerAssertionType> = []
        var sleepDisabled = false
        for request in requests {
            assertions.insert(.preventIdleSystemSleep)
            if request.wakeMode.holdsDisplayAwake { assertions.insert(.preventIdleDisplaySleep) }
            if request.keepsDisksAwake { assertions.insert(.preventDiskIdle) }
            if request.wakeMode.requiresSleepDisabled { sleepDisabled = true }
        }
        return PowerPlan(assertions: assertions, sleepDisabled: sleepDisabled)
    }
}

/// The IOKit calls `PowerPlanHolder` makes for the assertion axis, behind a
/// seam.
///
/// The seam exists so the create/release *bookkeeping* — the part that leaks
/// `IOPMAssertionID`s when it is wrong — can be tested without a test ever
/// creating a real system assertion. A unit test that fails between create and
/// release would leave the machine awake after the run.
protocol PowerAssertionBackend {
    /// Returns the new assertion's id, or `nil` if the create failed.
    func create(type: PowerAssertionType, name: String) -> IOPMAssertionID?
    /// Returns whether the release succeeded.
    func release(_ id: IOPMAssertionID) -> Bool
}

struct IOKitPowerAssertionBackend: PowerAssertionBackend {
    func create(type: PowerAssertionType, name: String) -> IOPMAssertionID? {
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            type.ioKitType as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name as CFString,
            &id)
        guard result == kIOReturnSuccess else {
            powerLogger.error("IOPMAssertionCreateWithName(\(type.ioKitType)) failed: \(result)")
            return nil
        }
        return id
    }

    func release(_ id: IOPMAssertionID) -> Bool {
        let result = IOPMAssertionRelease(id)
        if result != kIOReturnSuccess {
            powerLogger.error("IOPMAssertionRelease(\(id)) failed: \(result)")
        }
        return result == kIOReturnSuccess
    }
}

/// The clamshell axis's one write, behind a seam of its own.
///
/// It exists for the same reason `PowerAssertionBackend` does, and it became
/// *necessary* the moment both axes started travelling together through
/// `PowerPlanHolder.apply`: a test of the holder now touches this axis on every
/// call, and `SleepDisabled` is a global, root-only, reboot-surviving setting
/// that a test host must never write. The seam is what keeps "apply both axes
/// in one call" from meaning "unit tests write the real system setting".
///
/// The seam is *only* a seam. `PowerControl.setSleepDisabled` — whose
/// converge-to-safe-at-launch use in `DaemonRuntime.start` predates all of
/// this and is depended on elsewhere — is untouched, and
/// `SystemSleepSettingBackend` does nothing but forward to it.
protocol SleepSettingBackend {
    /// Returns whether the write succeeded. Requires root, so it returns
    /// `false` — harmlessly — in the unprivileged targets and in tests.
    func setSleepDisabled(_ disabled: Bool) -> Bool
}

struct SystemSleepSettingBackend: SleepSettingBackend {
    func setSleepDisabled(_ disabled: Bool) -> Bool {
        PowerControl.setSleepDisabled(disabled)
    }
}

/// Applies a whole `PowerPlan` to the machine: holds at most one assertion of
/// each type, and writes the clamshell setting, converging both on demand.
///
/// ## Why one type owns both axes
///
/// The two mechanisms stay deliberately separate as *mechanisms* (see the long
/// comment above), but they must not be separable as an *action*. The earlier
/// shape took a bare `Set<PowerAssertionType>`, which let a caller write
///
///     holder.apply(plan.assertions)     // and forget plan.sleepDisabled
///
/// That compiles, passes, and silently drops clamshell support — and since
/// assertions demonstrably do not survive a lid close, that one omission is
/// exactly the failure the two-axis design exists to prevent. Nothing in the
/// type system objected, because "the assertions" was a value you could hold
/// on its own.
///
/// So there is no longer an entry point that accepts one axis. `apply` takes
/// the `PowerPlan` that `PowerPlan.reduce` produced, and applies both halves
/// itself. Under-applying now requires *fabricating a different plan* —
/// `PowerPlan(assertions: plan.assertions, sleepDisabled: false)` — which is a
/// visible false statement at the call site rather than a silent omission.
///
/// Stateful on purpose: the live `IOPMAssertionID`s *are* the state, which is
/// why this is an owned instance rather than another static namespace like
/// `PowerControl`. The daemon owns one for its whole lifetime.
///
/// **Not thread-safe.** It is confined to `DaemonRuntime`'s serial queue, the
/// same confinement `applyLocked`'s name already advertises for the session
/// engines.
///
/// Explicit release is the plan, not a nicety. Assertions are reaped when the
/// holding process dies (verified by SIGKILL — the assertion vanished with no
/// chance to run cleanup), but that only fires on *process* death. A session
/// that ends while the daemon keeps running still needs a real
/// `IOPMAssertionRelease`, or assertions accumulate for the daemon's lifetime.
final class PowerPlanHolder {
    private let assertionBackend: PowerAssertionBackend
    private let sleepSetting: SleepSettingBackend
    private var held: [PowerAssertionType: IOPMAssertionID] = [:]

    init(assertions: PowerAssertionBackend = IOKitPowerAssertionBackend(),
         sleepSetting: SleepSettingBackend = SystemSleepSettingBackend()) {
        self.assertionBackend = assertions
        self.sleepSetting = sleepSetting
    }

    /// Releases the assertion axis only, and deliberately so.
    ///
    /// `deinit` runs on whichever thread happens to drop the last reference,
    /// which is *not* the serial queue this class is otherwise confined to.
    /// That is safe here only because of how the daemon owns it: one instance,
    /// created at startup, never handed out, never replaced, so the last
    /// reference goes away only as the process itself does and no queue work
    /// can still be in flight. Anything that starts creating short-lived
    /// holders, or sharing one across queues, breaks that assumption and needs
    /// real synchronisation rather than this comment.
    ///
    /// It is also why the clamshell axis is left alone here. `SleepDisabled`
    /// is global, root-only and survives both process death and reboot; a
    /// privileged write to it from an arbitrary thread at an arbitrary moment
    /// is worse than the reconciliation that already exists, which is
    /// `DaemonRuntime.start`'s converge-to-safe at launch. That reconciliation
    /// is precisely why the persistent mechanism is safe to use at all.
    deinit { releaseAllAssertions() }

    /// What is actually held right now, for the daemon's own logging and for
    /// tests. Deliberately not a status source for users: assertions are
    /// advisory ("IOKit power assertions are suggestions and OS X may not
    /// honor them"), so `pmset -g assertions` is the truth about the machine
    /// and this is only the truth about what we asked for.
    var heldTypes: Set<PowerAssertionType> { Set(held.keys) }

    /// Converge the machine to `plan` — **both** axes, in one call. Idempotent
    /// on the assertion axis: calling it twice with the same plan creates
    /// nothing the second time.
    ///
    /// Returns `false` if any wanted assertion could not be created, or if the
    /// clamshell setting could not be *turned on* when the plan wanted it on. A
    /// failed create simply leaves that type unheld, so the next apply retries
    /// it.
    ///
    /// **`false` means under-application, and only ever that** — on both axes,
    /// by construction. Every failure in the weakening direction returns `true`
    /// instead:
    ///
    /// - a failed *release* (the id is dropped regardless — see the release
    ///   loop — so there is nothing left to retry), and
    /// - a failed write of `sleepDisabled: false` (the setting stays on, so the
    ///   next apply rewrites it and `DaemonRuntime.start`'s converge-to-safe
    ///   catches whatever outlives this process).
    ///
    /// Both leave the Mac awake for longer than asked rather than sleeping
    /// sooner — the direction that cannot lose a user's work. That is what
    /// makes `false` safe for `DaemonRuntime.startSession` to destroy a session
    /// over; it cannot mean "too awake". The price is that a caller must not
    /// read `true` as "nothing is held that shouldn't be".
    ///
    /// Ordering: creates, then the setting write, then releases. Every
    /// *strengthening* step therefore precedes every *weakening* one, so no
    /// transition passes through a moment holding strictly less than both the
    /// old plan and the new one.
    ///
    /// The setting is written on every apply, not only when it changes: it is
    /// global state anyone with root can alter behind our back, and rewriting
    /// it each tick is what repairs that. The assertion axis needs no such
    /// repair — those handles are ours alone.
    @discardableResult
    func apply(_ plan: PowerPlan) -> Bool {
        var succeeded = true

        for type in PowerAssertionType.allCases
        where plan.assertions.contains(type) && held[type] == nil {
            if let id = assertionBackend.create(type: type, name: type.assertionName) {
                held[type] = id
                powerLogger.log("Assertion held: \(type.ioKitType) (id \(id))")
            } else {
                succeeded = false
                powerLogger.error("Assertion NOT held: \(type.ioKitType) could not be created")
            }
        }

        if !sleepSetting.setSleepDisabled(plan.sleepDisabled) {
            // Only a refused *set* is a failure; a refused *clear* is not.
            //
            // Same reasoning as the failed release below, on the other axis:
            // when the plan wants `false` and the write does not land, the
            // setting stays on and the Mac stays awake longer than asked —
            // over-application, the direction that cannot lose a user's work.
            // Reporting that as a failed apply would deny a start over a
            // mechanism the plan asked nothing of, which matters the moment a
            // non-clamshell session exists: a `.system` plan wants
            // `sleepDisabled: false`, so on a machine where the undeclared SPI
            // refuses writes outright, failing here would refuse *every*
            // session rather than only the ones that depend on this axis.
            //
            // Both directions are still logged. A refused clear is a real and
            // surprising condition — it means something we cannot see is
            // holding the global setting on — it is just not a broken promise.
            if plan.sleepDisabled { succeeded = false }
            powerLogger.error("SleepDisabled could not be set to \(plan.sleepDisabled)")
        }

        releaseAssertions(notIn: plan.assertions)

        return succeeded
    }

    /// Drop every assertion, leaving the clamshell axis untouched. Only
    /// `deinit` wants this; everything else converges through
    /// `apply(.sleepAllowed)`, which puts *both* axes back.
    func releaseAllAssertions() { releaseAssertions(notIn: []) }

    private func releaseAssertions(notIn wanted: Set<PowerAssertionType>) {
        for type in PowerAssertionType.allCases where !wanted.contains(type) {
            // Remove first, then release. The stored id is cleared whether or
            // not the release succeeds, so nothing can ever release the same
            // id twice: `IOPMAssertionID` is an opaque handle and whether
            // `powerd` recycles them was never established, so a stale id is
            // treated as unsafe to reuse rather than merely useless.
            // `PowerPlanHolderTests.testAFailedReleaseStillDropsTheIDForGood`
            // pins that, because it is a decision and not an accident.
            guard let id = held.removeValue(forKey: type) else { continue }
            let ok = assertionBackend.release(id)
            powerLogger.log("Assertion released: \(type.ioKitType) (id \(id)), success=\(ok)")
        }
    }
}
