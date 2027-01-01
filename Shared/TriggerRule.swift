import Foundation
import os

/// `Shared/` compiles into all four targets and so cannot reach the daemon's
/// `helperLogger`, exactly as `powerLogger` explains. One line, on the one path
/// that rewrites a file holding rules this build cannot read.
let triggerLogger = Logger(subsystem: "au.com.workwireless.keepy-uppy", category: "triggers")

enum TriggerCondition: Codable, Equatable {
    case appLaunched(bundleID: String)
    case externalDisplayConnected
    case acPowerConnected
    /// Plugged into AC power and charged to at least `minimumPercentage` (or
    /// reported `Is Charged` by IOKit). Defaults to a starting-gun rule like
    /// `.acPowerConnected` so brief charger sag (100% -> 99% under heavy load)
    /// doesn't unexpectedly end the session unless the user explicitly chooses
    /// `.whileConditionHolds` in the Add sheet.
    case batteryCharged(minimumPercentage: Int)
    /// Matches a plain executable name (see `ProcessRunningObserving`), for
    /// CLI tools with no bundle ID — coding-assistant CLIs like `claude` or
    /// `codex` are the motivating case. The one condition that currently binds
    /// its session's lifetime (`TriggerConditionKind.bindsSessionLifetime`).
    case processRunning(processName: String)
    /// The app is the one in front — not merely running, which
    /// `.appLaunched` already covers. Deliberately a *start* trigger with no
    /// lifetime binding; see `TriggerConditionKind.bindsSessionLifetime` for
    /// why "while Zoom is frontmost" is not a session anybody would want.
    case appFrontmost(bundleID: String)
    /// A volume of this name is mounted. Matched on the name Finder shows
    /// rather than on a mount path — see `MountedVolumeObserving` for why a
    /// path cannot be used. The second condition that binds its session's
    /// lifetime.
    case volumeMounted(name: String)
    /// This Mac holds an IPv4 address inside the block. "While I am on my
    /// home network", and — since the Wi-Fi SSID condition was cut — the one
    /// way to name a network at all. Needs no permission, and covers Ethernet
    /// as well; see `NetworkAddressObserving`. Binds its session's lifetime.
    case onSubnet(cidr: String)
    /// Some VPN is up. Deliberately unparameterised — see `VPNObserving` for
    /// what counts as a VPN, why "a `utun` exists" is not it, and the one
    /// class of tunnel this cannot see. Binds its session's lifetime.
    case vpnActive
    /// A USB device with these identifiers is attached. Stored as vendor and
    /// product ID rather than as a name — see `USBDeviceID` — and the Add sheet
    /// fills them in from what is plugged in right now, so nobody types hex.
    /// Binds its session's lifetime.
    case usbDevicePresent(vendorID: UInt16, productID: UInt16)
    /// The wall clock is inside a recurring window — "weekdays, 09:00 to 18:00".
    /// Binds its session's lifetime, so the session ends when the window closes
    /// rather than running a duration from the moment it opened.
    ///
    /// **The only condition whose evidence is not a device, a process or a
    /// network.** Everything else here asks an observer, which can answer
    /// `.undetermined` when the framework behind it declines; a clock cannot
    /// fail to be read, so this one is a pure function of `ObserverSet.now` and
    /// is the reason that field exists.
    case onSchedule(TriggerSchedule)
    /// Somebody is logged in to this Mac over SSH. Binds its session's
    /// lifetime. See `SSHSessionObserving` for what it cannot see.
    case sshSessionActive
    /// Network traffic, in and out together, is at least this many KB/s. Binds
    /// its session's lifetime, with two minutes of quiet before it ends.
    case networkBusy(minKBps: Int)
    /// Disk traffic, reads and writes together, is at least this many MB/s.
    /// Binds its session's lifetime the same way.
    case diskBusy(minMBps: Int)

    /// Why a `.processRunning` name can never match anything, or `nil` if it
    /// can. Lives here rather than inside the Add-trigger sheet so it is
    /// testable and so the rule has one statement.
    ///
    /// Note what is deliberately *not* here: a length limit. `p_comm` is a
    /// `MAXCOMLEN` array and truncates at 16 characters, so while the
    /// observer matched only `p_comm` a longer name silently could not match.
    /// It now also matches the executable path and `argv[0]`, neither of
    /// which is truncated — verified empirically against a 31-character
    /// binary name, which matches in full. Adding a limit that no longer
    /// exists would be worse than having none.
    static func processNameProblem(_ name: String) -> String? {
        guard !name.isEmpty else { return nil }
        if name != name.trimmingCharacters(in: .whitespacesAndNewlines) {
            return "Spaces around the name are part of it, and will stop it matching."
        }
        if name.contains("/") {
            return "Enter just the name the tool runs as (\"claude\"), not a path — a path can never match."
        }
        return nil
    }

    /// Why an `.onSubnet` value can never match anything, or `nil` if it can.
    /// The `processNameProblem` of this condition, and it lives here for the
    /// same two reasons: the rule has one statement, and that statement is
    /// testable without a UI.
    ///
    /// The empty field is `nil` — incomplete, not wrong — exactly as it is
    /// there; the Add button is disabled for it separately. A v6 address gets
    /// its own sentence rather than the generic one, because "that isn't an
    /// IPv4 block" is a fact about the value and "IPv6 isn't supported yet" is
    /// a fact about this build, and only the second one tells a user who typed
    /// a perfectly good address what to do next.
    static func subnetProblem(_ cidr: String) -> String? {
        guard !cidr.isEmpty else { return nil }
        guard IPv4Subnet(cidr: cidr) == nil else { return nil }
        if cidr.contains(":") {
            return "This build watches IPv4 addresses only, so an IPv6 address can never match. "
                + "Enter an IPv4 address or block, like 192.168.1.0/24."
        }
        return "Enter an IPv4 address or block, like 192.168.1.0/24 or 192.168.1.50 — "
            + "anything else can never match."
    }

    /// Why a `.usbDevicePresent` value can never match anything, or `nil` if it
    /// can. `subnetProblem`'s sibling, and it exists for the same two reasons:
    /// the rule has one statement, and that statement is testable without a UI.
    ///
    /// The empty field is `nil` — incomplete, not wrong — exactly as it is
    /// there. Everything else gets the same sentence, because unlike an IPv6
    /// address there is no *interesting* way to be wrong here: the value is
    /// four hex digits, a colon, four hex digits, and anything that is not that
    /// shape is a typo rather than a different kind of correct.
    static func usbDeviceProblem(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard USBDeviceID(text: text) == nil else { return nil }
        return "Enter a vendor and product ID in hexadecimal, like 05ac:024f — "
            + "anything else can never match. Use the “Attached…” menu to fill this in from a device that is plugged in."
    }

    /// Why a typed transfer rate cannot be used, or `nil` if it can. The empty
    /// field is `nil`, as in the three above.
    static func throughputProblem(_ text: String, range: ClosedRange<Int>, unit: String) -> String? {
        guard !text.isEmpty else { return nil }
        if let value = Int(text), range.contains(value) { return nil }
        return "Enter a whole number of \(unit) from \(range.lowerBound) to \(range.upperBound)."
    }
}

/// The *kind* of a `TriggerCondition`, without its associated value.
///
/// It exists so that one list drives everything: the Add sheet's picker, the
/// copy tests, and the lifetime-binding rule below. `TriggerCondition` cannot be
/// `CaseIterable` (its cases carry values) and the Settings UI therefore grew a
/// hand-maintained parallel enum, which is a condition-nobody-can-create waiting
/// to happen — the same shape as the `WakeMode` reachability hole Plan 4 closed.
///
/// The two enums are welded together in both directions, by the compiler rather
/// than by a test: a new `TriggerCondition` case makes `TriggerCondition.kind`
/// below non-exhaustive, and a new `TriggerConditionKind` case makes
/// `sampleCondition` non-exhaustive. Neither can be added alone.
///
/// `sampleCondition` is a representative value of each kind — the bridge from
/// "every kind there is" to "a condition to try it with", which is what lets
/// every surface be checked over `allCases` instead of over a hand-written list
/// that a fifth condition would silently not appear in. It is deliberately
/// *not* used to build the rule the Add sheet saves: that comes from what the
/// user actually typed.
enum TriggerConditionKind: String, CaseIterable, Identifiable {
    case appLaunched, externalDisplayConnected, acPowerConnected, batteryCharged, processRunning
    case appFrontmost, volumeMounted, onSubnet, vpnActive, usbDevicePresent
    case onSchedule
    case sshSessionActive, networkBusy, diskBusy

    var id: String { rawValue }

    /// Whether a session started by this condition ends when the condition
    /// does, rather than after `TriggerRule.defaultKind`'s duration.
    ///
    /// **Most of them answer `false`, and that is a decision about existing
    /// users, not an oversight.** `.externalDisplayConnected` and
    /// `.acPowerConnected` both *have* a lifetime `SessionKind`
    /// (`.whileExternalDisplay`, `.whileOnACPower`) and deliberately do not
    /// bind to it: rules people have already saved mean "start a 4-hour session
    /// when the display connects", and quietly turning those into "…and end it
    /// when I unplug" would change behaviour under them. `.processRunning`
    /// binds because a duration was never meaningful for it.
    ///
    /// It is an exhaustive `switch` and not `self == .processRunning` for the
    /// reason `ObserverSet` gives no member a default: a new condition must
    /// *state* its answer, and the ones Plan 5 added are exactly where "while
    /// this holds" is a plausible reading rather than an obvious one. A
    /// one-line expression would hand each of them `false` without their author
    /// ever meeting the question, which is the silent-default trap this project
    /// has been bitten by four times. One line per condition, and the choice is
    /// argued in the task that adds it.
    ///
    /// **This table is now the *default*, not the whole answer.** Plan 8 Task 10
    /// added `TriggerEffect.lifetime`, so a rule may ask for the other reading;
    /// what this property decides is what a rule that has never been told
    /// otherwise does, which is exactly what keeps every rule written before that
    /// change behaving as it always did. `TriggerCondition.
    /// candidateBoundSessionKind` is the other half — "what *could* this
    /// condition bind to?" — and is what the Add sheet offers.
    ///
    /// The two Plan 5 conditions that have met this question so far, and
    /// answered it opposite ways, which is the point of asking:
    ///
    /// * `.appFrontmost` — **no.** "While Zoom is frontmost" sounds coherent
    ///   and is not: frontmost changes every time a window is switched, so
    ///   with a 5s tick and `SessionEvidence.negativesBeforeEnding == 2`,
    ///   glancing at a browser for eleven seconds would end the session the
    ///   user was relying on. The debounce that would fix it is measured in
    ///   minutes and is a different feature ("while I have been using this app
    ///   recently"). The durable version already exists: `.whileAppRunning`.
    /// * `.volumeMounted` — **yes.** "Keep this Mac awake while the backup
    ///   drive is mounted" is a *while* on its face, and unlike a frontmost
    ///   app a mounted volume does not flicker. No user has a saved
    ///   `.volumeMounted` rule to have its meaning changed under them, which
    ///   is the objection that keeps the display and power conditions
    ///   unbound.
    /// * `.onSubnet` — **yes**, for `.volumeMounted`'s reasons. "While I am on
    ///   my home network" is the whole request, and an address is as stable as
    ///   a mount: a Mac does not leave and rejoin a subnet between two ticks
    ///   while sitting on a desk. A brief roam is absorbed by the same two
    ///   consecutive negatives everything else gets.
    /// * `.vpnActive` — **yes**, and for a stronger version of the same
    ///   argument. "Keep this Mac awake while the tunnel is up" is the entire
    ///   request; a VPN going down is a real event, not a flicker; and unlike
    ///   an address, a VPN that reconnects mid-session is *reported* as down
    ///   for at most the reconnection, which the two-consecutive-negatives
    ///   debounce absorbs at 5s a tick.
    /// * `.usbDevicePresent` — **yes.** A device's presence is as stable a fact
    ///   as an external display's, and "keep this Mac awake while the backup
    ///   dongle is plugged in" is the request as people state it. The contrast
    ///   that decided it is the condition that was cut alongside: a Bluetooth
    ///   *connection* flaps by design — headphones idle-disconnect, a mouse
    ///   sleeps, a phone wanders out of range — and nothing cheap tells "powered
    ///   down to save battery" from "left". A lifetime bound on that would end
    ///   sessions for reasons a user experiences as random. A USB cable is
    ///   either in or out.
    /// * `.sshSessionActive` — **yes.** "Don't sleep while I'm logged in" is
    ///   the request, and a login is open or it is not.
    /// * `.networkBusy`, `.diskBusy` — **yes**, and they are the two here that
    ///   *do* flicker. What makes binding right anyway is that they do not go
    ///   through the two-negatives debounce: like `.whileCPUBusy`, they end
    ///   only after two unbroken minutes of quiet.
    var bindsSessionLifetime: Bool {
        switch self {
        case .appLaunched, .externalDisplayConnected, .acPowerConnected, .batteryCharged,
             .appFrontmost: return false
        case .processRunning, .volumeMounted, .onSubnet, .vpnActive, .usbDevicePresent,
             .onSchedule, .sshSessionActive, .networkBusy, .diskBusy: return true
        }
    }

    /// A representative condition of this kind. Associated values are stand-ins
    /// chosen to be recognisable in a failure message, never matched against
    /// anything live.
    var sampleCondition: TriggerCondition {
        switch self {
        case .appLaunched: return .appLaunched(bundleID: "com.apple.dt.Xcode")
        case .externalDisplayConnected: return .externalDisplayConnected
        case .acPowerConnected: return .acPowerConnected
        case .batteryCharged:
            return .batteryCharged(minimumPercentage: BatteryState.defaultChargedThreshold)
        case .processRunning: return .processRunning(processName: "claude")
        case .appFrontmost: return .appFrontmost(bundleID: "com.apple.dt.Xcode")
        case .volumeMounted: return .volumeMounted(name: "Backup")
        case .onSubnet: return .onSubnet(cidr: "192.168.1.0/24")
        case .vpnActive: return .vpnActive
        case .usbDevicePresent: return .usbDevicePresent(vendorID: 0x05ac, productID: 0x024f)
        case .onSchedule:
            return .onSchedule(TriggerSchedule(dayMask: TriggerSchedule.weekdays,
                                               startMinute: 9 * 60, endMinute: 18 * 60))
        case .sshSessionActive: return .sshSessionActive
        case .networkBusy: return .networkBusy(minKBps: ThroughputThreshold.defaultNetworkKBps)
        case .diskBusy: return .diskBusy(minMBps: ThroughputThreshold.defaultDiskMBps)
        }
    }
}

extension TriggerCondition {
    /// This condition's kind, dropping its associated value.
    var kind: TriggerConditionKind {
        switch self {
        case .appLaunched: return .appLaunched
        case .externalDisplayConnected: return .externalDisplayConnected
        case .acPowerConnected: return .acPowerConnected
        case .batteryCharged: return .batteryCharged
        case .processRunning: return .processRunning
        case .appFrontmost: return .appFrontmost
        case .volumeMounted: return .volumeMounted
        case .onSubnet: return .onSubnet
        case .vpnActive: return .vpnActive
        case .usbDevicePresent: return .usbDevicePresent
        case .onSchedule: return .onSchedule
        case .sshSessionActive: return .sshSessionActive
        case .networkBusy: return .networkBusy
        case .diskBusy: return .diskBusy
        }
    }

    /// The `SessionKind` this condition binds its session's lifetime to, or
    /// `nil` when the session it starts is governed by `TriggerRule.defaultKind`
    /// instead.
    ///
    /// Non-nil for exactly the kinds `bindsSessionLifetime` names — the two are
    /// separate statements because only this one can see the associated value a
    /// bound `SessionKind` needs, and `TriggerRuleTests` pins them against each
    /// other over `allCases`.
    ///
    /// **Its job changed in Plan 8 Task 10 and it is worth being exact about
    /// what it is now.** Nothing in the firing path reads it any more —
    /// `sessionKind(firing:now:)` reads the rule's own
    /// `TriggerEffect.lifetime` and `candidateBoundSessionKind` below. What this
    /// property still states, in one place, is *what a rule that carries no
    /// stored effect does*, which is the entire backward-compatibility promise of
    /// that task: `testARuleWithNoStoredEffectBehavesExactlyAsItDidBefore` fires
    /// every condition's rule through the new pipeline and compares the result
    /// against `boundSessionKind ?? defaultKind`, i.e. against the line this file
    /// shipped with. Deleting it would delete the only independent statement that
    /// comparison has to check against.
    var boundSessionKind: SessionKind? {
        switch self {
        case .appLaunched, .externalDisplayConnected, .acPowerConnected, .batteryCharged,
             .appFrontmost:
            return nil
        case .processRunning(let processName):
            return .whileProcessRunning(processName: processName)
        case .volumeMounted(let name):
            return .whileVolumeMounted(name: name)
        case .onSubnet(let cidr):
            return .whileOnSubnet(cidr: cidr)
        case .vpnActive:
            return .whileVPNActive
        case .usbDevicePresent(let vendorID, let productID):
            return .whileUSBDevicePresent(vendorID: vendorID, productID: productID)
        case .onSchedule(let schedule):
            return .whileOnSchedule(schedule)
        case .sshSessionActive:
            return .whileSSHActive
        case .networkBusy(let minKBps):
            return .whileNetworkBusy(minKBps: minKBps)
        case .diskBusy(let minMBps):
            return .whileDiskBusy(minMBps: minMBps)
        }
    }

    /// The `SessionKind` this condition *could* bind its session's lifetime to,
    /// whether or not it does so by default — or `nil` when binding to it is not
    /// something anybody should be offered.
    ///
    /// `boundSessionKind` above answers "what does this condition bind to when
    /// nobody said otherwise", and returns `nil` for `.externalDisplayConnected`
    /// and `.acPowerConnected` **even though `.whileExternalDisplay` and
    /// `.whileOnACPower` exist**, deliberately: rules people saved before those
    /// kinds existed mean "start a 4-hour session when the display connects", and
    /// quietly turning them into "…and end it when I unplug" changes behaviour
    /// under them. That argument is about *existing rules*, and it says nothing
    /// at all about whether somebody writing a new rule should be allowed to ask
    /// for the other thing. This property is that second question.
    ///
    /// An exhaustive `switch`, for `bindsSessionLifetime`'s reason: a new
    /// condition's author must *state* whether "while this holds" is a session
    /// anybody would want, rather than have `nil` answered on their behalf.
    ///
    /// The three that are new here, and are a genuinely new capability rather
    /// than a re-spelling:
    ///
    /// * `.appLaunched` → `.whileAppRunning`. "Keep this Mac awake while Final
    ///   Cut is open" was expressible from the command line
    ///   (`keepy-uppy on --while-app`) and from nowhere else; a rule could start
    ///   a session when the app launched but never end one when it quit.
    /// * `.externalDisplayConnected` → `.whileExternalDisplay`.
    /// * `.acPowerConnected` → `.whileOnACPower`.
    ///
    /// `.appFrontmost` stays **`nil`**, and the argument is already written out
    /// at `TriggerConditionKind.bindsSessionLifetime` — frontmost flickers every
    /// time a window is switched, so with a 5s tick and
    /// `SessionEvidence.negativesBeforeEnding == 2` an eleven-second glance at a
    /// browser would end the session. That is not a default worth changing, it is
    /// a choice not worth offering, so it is absent here as well as there.
    var candidateBoundSessionKind: SessionKind? {
        switch self {
        case .appLaunched(let bundleID):
            return .whileAppRunning(bundleID: bundleID)
        case .externalDisplayConnected:
            return .whileExternalDisplay
        case .acPowerConnected:
            return .whileOnACPower
        case .batteryCharged(let minimumPercentage):
            return .whileBatteryCharged(minimumPercentage: minimumPercentage)
        case .appFrontmost:
            return nil
        case .processRunning(let processName):
            return .whileProcessRunning(processName: processName)
        case .volumeMounted(let name):
            return .whileVolumeMounted(name: name)
        case .onSubnet(let cidr):
            return .whileOnSubnet(cidr: cidr)
        case .vpnActive:
            return .whileVPNActive
        case .usbDevicePresent(let vendorID, let productID):
            return .whileUSBDevicePresent(vendorID: vendorID, productID: productID)
        case .onSchedule(let schedule):
            return .whileOnSchedule(schedule)
        case .sshSessionActive:
            return .whileSSHActive
        case .networkBusy(let minKBps):
            return .whileNetworkBusy(minKBps: minKBps)
        case .diskBusy(let minMBps):
            return .whileDiskBusy(minMBps: minMBps)
        }
    }
}

/// How long a trigger-started session lasts: until the thing that started it
/// stops being true, or for the duration the rule stores.
///
/// The two readings of a trigger, which used to be decided *for* the user by
/// the condition they picked (`TriggerConditionKind.bindsSessionLifetime`) and
/// are now a choice on the rule.
enum TriggerLifetime: String, Codable, CaseIterable, Equatable {
    /// End when `TriggerCondition.candidateBoundSessionKind` says to — "keep
    /// this Mac awake while the backup drive is mounted".
    case whileConditionHolds
    /// Ignore the condition once it has fired and run for `defaultKind` —
    /// "when power is connected, keep this Mac awake for four hours".
    case forDuration
}

/// What a rule's session should be, beyond which condition starts it.
///
/// **Both meanings in one type, and that is the whole reason this field
/// exists.** A per-rule wake mode and a per-rule "for 4 hours vs while it
/// holds" were deferred together, by `TriggerConditionKind.bindsSessionLifetime`
/// and by `TriggerRule`'s downgrade note, with an explicit instruction that they
/// land in one change: each needs a stored field, and each stored field is a
/// wire-format break. Two breaks would need the second to be undecodable to
/// builds carrying the first, which is a compatibility matrix nobody wants.
///
/// **No member has a default**, following `PowerRequest`, `ObserverSet` and
/// `Session`. A third axis must be answered at every construction site rather
/// than substituted — this project has been bitten four times by the other
/// arrangement, most recently by `Session`'s three defaulted fields (Plan 6).
/// What supplies the answer for a rule that never had one is
/// `TriggerEffect.default(for:)` below, at exactly one place: decode time.
///
/// **A third member added here is a wire break of its own, and it needs the same
/// treatment one level up.** This type's own `Codable` is synthesized, so an
/// unknown key inside `effect` is silently dropped by this build exactly as an
/// unknown key anywhere used to be. That is survivable only because a rule
/// carrying an `effect` at all is *already* written under `TriggerRule`'s new
/// condition key, so it is already opaque to every build that predates this one;
/// the build that would drop a fourth axis is this one, and the move that stops
/// it is `TriggerRule.CodingKeys.conditionV3`.
struct TriggerEffect: Codable, Equatable {
    /// The whole power request, not a wake mode. `Agent/EvidenceLoopRunner.swift`
    /// used to hardcode this pair, and named this type while doing it: "If a rule
    /// ever gains its own power request, this is the line that reads it."
    let power: PowerRequest
    let lifetime: TriggerLifetime

    /// What `Agent/EvidenceLoopRunner.swift` hardcoded until Plan 8 Task 10, and
    /// what a rule that has never been told otherwise still gets. **The two axes
    /// are answered in opposite directions on purpose**, and the argument moved
    /// here from the line that used to spell them out:
    ///
    /// * `wakeMode: .clamshell` because a trigger fires while nobody is watching,
    ///   so its session has to be the one that survives a lid close —
    ///   over-applying there protects the work the rule exists for.
    /// * `keepsDisksAwake: false` because holding attached disks out of idle
    ///   costs battery (the IOKit header says so outright) and shows up nowhere
    ///   on screen, so a trigger that held them awake would be a machine-wide
    ///   effect nobody requested and nobody could explain. The same "nobody asked
    ///   for it" reasoning behind `Session`'s decode-time default.
    ///
    /// What changed is only who may override it: a rule can now ask for either
    /// axis explicitly, and the Add sheet is where it does. Absence still means
    /// exactly this.
    static let defaultPower = PowerRequest(wakeMode: .clamshell, keepsDisksAwake: false)

    /// The effect a rule with no stored one behaves as. **Its whole contract is
    /// that it reproduces this file's behaviour before Plan 8 Task 10, for every
    /// condition there is**, which
    /// `testARuleWithNoStoredEffectBehavesExactlyAsItDidBefore` checks against
    /// `TriggerCondition.boundSessionKind` over `allCases` rather than against a
    /// remembered list.
    ///
    /// It takes the whole condition rather than a `TriggerConditionKind` because
    /// that is what every call site has; `defaultLifetime(for:)` is split out
    /// because the Add sheet has only the kind while the picker is still being
    /// changed.
    static func `default`(for condition: TriggerCondition) -> TriggerEffect {
        TriggerEffect(power: defaultPower, lifetime: defaultLifetime(for: condition.kind))
    }

    static func defaultLifetime(for kind: TriggerConditionKind) -> TriggerLifetime {
        kind.bindsSessionLifetime ? .whileConditionHolds : .forDuration
    }

    /// The effect a *user's* choices amount to, with the one combination nobody
    /// may store filtered out at the boundary that stores it.
    ///
    /// `.whileConditionHolds` on a condition with no
    /// `candidateBoundSessionKind` — `.appFrontmost`, and only it — is not a
    /// rule this build knows how to run: there is no bound `SessionKind` to
    /// start, so `sessionKind(firing:now:)` would fall back to `defaultKind` and
    /// the rule would say one thing and do another. The Add sheet does not offer
    /// the choice (`triggerLifetimeChoiceIsOffered`), and this is the belt to
    /// that brace, so a caller that offers it anyway stores something truthful
    /// rather than something misleading.
    static func chosen(power: PowerRequest,
                       lifetime: TriggerLifetime,
                       for condition: TriggerCondition) -> TriggerEffect {
        TriggerEffect(power: power,
                      lifetime: condition.candidateBoundSessionKind == nil ? .forDuration : lifetime)
    }
}

/// One saved trigger.
///
/// ## The wire format, and why this type has a hand-written `Codable`
///
/// **Adding a field here is a downgrade hazard**, and Plan 8 Task 10 is the
/// change that added one. The hazard, unchanged: a synthesized `init(from:)`
/// *ignores* keys it does not recognise, so a rule written by a newer build that
/// carries an extra field decodes in an older one cleanly — it is `.readable`,
/// not `.unreadable`, it is not counted by `unreadableCount`, the pane shows it,
/// the agent fires it, and the next `save()` re-encodes it from the properties
/// that build knows and writes it back **without the field**. Same for a new key
/// inside a known condition's payload. Pinned by
/// `testARuleWithAnUnknownFieldIsAcceptedAndLosesTheField`.
///
/// That is a worse failure than the one `StoredTriggerRule` was built to fix,
/// because it looks like success. Losing an unknown *condition* costs the rule
/// and says so; losing an unknown *field* changes what a rule means and says
/// nothing — and the newer build then reads the mutated rule back and obeys it.
///
/// ### What this comment used to prescribe, and why that was wrong
///
/// It used to say, flatly: *"design the field so an older build fails to decode
/// it"*, on the grounds that an undecodable rule lands in
/// `StoredTriggerRule.unreadable` — preserved verbatim, hidden rather than
/// misinterpreted, counted in the pane's notice. **That is true of every build
/// from Plan 5 onward and false of the only build that has ever shipped.**
/// Measured against `git show v0.1.0:Shared/TriggerRule.swift`: v0.1.0 has no
/// `StoredTriggerRule` at all. Its `load()` is a single
/// `try? JSONDecoder().decode([TriggerRule].self)` with `else { return [] }`,
/// and its `save()` writes the whole list back. So against v0.1.0 "make it
/// undecodable" does not mean "the rule survives, unreadable" — it means the
/// array decode fails, the pane shows *no* triggers, and the next edit writes
/// the empty list over **every rule the user has**. Verified by
/// `testAnOldStoreDestroysEverythingWhenOneElementIsUndecodable`.
///
/// The prescription also only ever considered new→old. The other direction is
/// just as fatal and was silent: a *required* `decode(...)` for the new key
/// makes every payload an older build wrote throw **here**, so the new build
/// cannot show the user a single rule they already have.
///
/// ### What this type actually does: a conditional wire shape
///
/// `encode(to:)` writes one of two shapes, and which one is decided by the
/// rule's own contents:
///
/// * **effect equals `TriggerEffect.default(for: condition)`** — the four keys
///   `id`, `condition`, `defaultKind`, `enabled`, and nothing else. Key for key
///   identical to what this type wrote before Task 10, so a rule from any
///   previous build round-trips unchanged and an old build reads it exactly as
///   it always did. This is the shape every existing user's rules are in, and
///   every rule anybody writes without touching the new controls.
/// * **effect differs** — `effect`, plus the condition under `conditionV2`
///   rather than `condition`. An older build's
///   `decode(TriggerCondition.self, forKey: .condition)` then finds no
///   `condition` key and **throws**, which is the one move that routes the rule
///   into the machinery that preserves it.
///
/// So the population exposed to v0.1.0's destruction is not "everything this
/// build writes", it is "rules that use a capability v0.1.0 could not honour
/// anyway" — the smallest exposure available. Worth stating so nobody reads that
/// as a new problem: a rule using any of Plan 5's six conditions is *already*
/// undecodable to v0.1.0 and already exposed. This design does not enlarge that
/// population, and it does not have to fix it, because fixing it means changing
/// a build that shipped.
///
/// `decode` is the mirror: `condition` **or** `conditionV2`, and `effect` with a
/// default, so every payload any older build wrote still reads here.
///
/// ### The costs, stated rather than discovered later
///
/// A hand-written codec must be updated for **every** future field, which is the
/// same class of silent omission this type is guarding against — so
/// `testEveryFieldOfARuleSurvivesARoundTripWithNothingAtItsDefault` round-trips
/// a whole struct with every value non-default and compares as a struct, and it
/// is the test that catches a field the encoder forgot.
///
/// The next break repeats the trick with `conditionV3`, with `decode` reading
/// all three keys. That is deliberately a ladder and not a version number: there
/// is no schema version on disk, and the key a build looks for *is* the version
/// negotiation.
///
/// Round-tripping unknown keys per rule — a `[String: JSONValue]` bag captured
/// in `init(from:)` and re-emitted by `encode(to:)` — was considered again here
/// and rejected again. It fixes the wrong half: the bytes would survive, but the
/// older build still cannot *honour* the field, so it goes on displaying and
/// firing the rule under the old meaning while the file says otherwise. And it
/// buys nothing against v0.1.0, which has no such bag and never will.
struct TriggerRule: Codable, Equatable, Identifiable {
    let id: UUID
    var condition: TriggerCondition
    /// The *relative* intent ("for one hour"), never an absolute deadline.
    /// A rule outlives the moment it was written by days or weeks; the only
    /// correct time to turn "for one hour" into a real `SessionKind` is the
    /// instant the rule actually fires, which is why this is a
    /// `DefaultSessionKind` and not a `SessionKind`. Storing an absolute
    /// `SessionKind` here (as this field originally did) meant a rule
    /// created on Monday and fired on Friday handed the daemon a deadline
    /// four days in the past: `SessionEngine.apply` calls `removeExpired`
    /// at the end of every event, so the session was deleted by the same
    /// call that admitted it, the daemon still replied `.started`, and
    /// because no live session carried the rule's `triggerID`,
    /// `triggersToFire` below never de-duped it — the agent refired the
    /// identical rule every 5s forever, each time a real XPC round-trip and
    /// a privileged power-assertion write. Materialize with
    /// `defaultKind.sessionKind(now:)` at fire time (agent) or display time
    /// (Settings UI).
    ///
    /// Still stored, and still ignored, when `effect.lifetime` is
    /// `.whileConditionHolds` — see `sessionKind(firing:now:)`.
    var defaultKind: DefaultSessionKind
    var enabled: Bool
    /// What this rule's session should be, beyond which condition starts it.
    /// **No memberwise default**: see the type, and see this type's own doc
    /// comment for what its presence does to the encoded shape.
    var effect: TriggerEffect

    enum CodingKeys: String, CodingKey {
        case id, condition, defaultKind, enabled
        /// The condition of a rule that carries a non-default `effect`, and the
        /// entire mechanism of the conditional wire shape. It holds exactly what
        /// `condition` holds; the only thing that matters about it is that no
        /// build written before `effect` existed looks for it, so such a build's
        /// required `condition` decode throws.
        case conditionV2
        case effect
    }

    init(id: UUID, condition: TriggerCondition, defaultKind: DefaultSessionKind,
         enabled: Bool, effect: TriggerEffect) {
        self.id = id
        self.condition = condition
        self.defaultKind = defaultKind
        self.enabled = enabled
        self.effect = effect
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        defaultKind = try container.decode(DefaultSessionKind.self, forKey: .defaultKind)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        // `decodeIfPresent` answers nil only for an absent key or an explicit
        // null; a *present* condition this build has never heard of still
        // throws, which is what keeps `testAnUnknownConditionNameIsPreserved…`
        // true and keeps such a rule in `StoredTriggerRule.unreadable`.
        if let old = try container.decodeIfPresent(TriggerCondition.self, forKey: .condition) {
            condition = old
        } else {
            condition = try container.decode(TriggerCondition.self, forKey: .conditionV2)
        }
        effect = try container.decodeIfPresent(TriggerEffect.self, forKey: .effect)
            ?? TriggerEffect.default(for: condition)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        // The whole conditional shape, in one branch. Everything else about this
        // method is the old four keys.
        if effect == TriggerEffect.default(for: condition) {
            try container.encode(condition, forKey: .condition)
        } else {
            try container.encode(condition, forKey: .conditionV2)
            try container.encode(effect, forKey: .effect)
        }
        try container.encode(defaultKind, forKey: .defaultKind)
        try container.encode(enabled, forKey: .enabled)
    }
}

/// Just enough of JSON's data model to hold a value verbatim and hand it back
/// unchanged.
///
/// It exists for one job: letting `TriggerStore` keep a rule that some *other*
/// build wrote and this one cannot decode. Nothing here interprets the value —
/// the point is precisely that this build has no idea what it means.
///
/// The `Int` case is not decoration. Holding every number as a `Double` writes
/// an identifier past 2^53 back as a *different* identifier, and leaves whole
/// numbers at the mercy of whatever the encoder does with `5.0`. A preservation
/// that quietly alters what it preserved is a slower version of the loss this
/// whole file is about.
///
/// **It does not hold every JSON value, and the two gaps are measured, not
/// assumed.** This type used to be documented as total ("holds any JSON at
/// all"); it is not, and `init(from:)` below is `throws` precisely because it
/// isn't.
///
/// 1. **A number Foundation's parser accepts but `Double` cannot represent.**
///    `1e309`, `1e999`, `-1e999` and friends: `JSONDecoder` parses them
///    happily, `Int` overflows, `Double` refuses (the default
///    `nonConformingFloatDecodingStrategy` is `.throw`), and `String`, array
///    and object all decline — so the `dataCorruptedError` at the bottom of
///    `init(from:)` fires. `1e308` is fine; the boundary is
///    `Double.greatestFiniteMagnitude`. Adding a `.double(.infinity)` case
///    would not help: `JSONEncoder` refuses to *write* a non-finite double
///    (verified — it throws `EncodingError`), so such a value cannot be
///    round-tripped through Foundation's Swift JSON writer by any route.
///    `TriggerStore` documents what this costs.
/// 2. **An integer literal outside `Int64` but inside `Double`'s range.**
///    `9223372036854775808` decodes as `.double` and is written back as
///    `9.223372036854776e+18` — a different number, silently. That is exactly
///    the failure the `Int` case above exists to prevent, one range further
///    out, and closing it needs arbitrary-precision decimal handling that
///    nothing in this project has a use for. Named here so the `Int` case is
///    not read as a guarantee it does not give.
///
/// Deep nesting is *not* one of these gaps, despite looking like one.
/// `JSONDecoder` refuses a document nested deeper than 512 levels at the top
/// level — `codingPath` is empty and the message is "The given data was not
/// valid JSON" — so it never reaches this type at all, and it lands in
/// `TriggerStore.loadStored()`'s already-documented "not a rule store at all"
/// branch. Measured: total depth 512 decodes, 513 does not.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        // Bool before Int, Int before Double. `JSONDecoder` is strict enough to
        // refuse `true` as an `Int` and `1` as a `Bool` on its own, but the
        // order says which reading wins rather than leaving it to that.
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int.self) { self = .int(value); return }
        if let value = try? container.decode(Double.self) { self = .double(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        // Not "not a value JSON can express" — JSON expresses `1e999` fine,
        // and saying otherwise sends whoever reads this message looking for a
        // malformed file instead of for the gap listed above.
        throw DecodingError.dataCorruptedError(
            in: container, debugDescription: "JSON this type cannot model (see JSONValue's limits)")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// One element of the stored trigger array: a rule this build understands, or
/// the untouched JSON of one it does not.
///
/// This type is the fix. `load()` used to decode `[TriggerRule]` inside a single
/// `try?`, so one element with a `condition` this build had never heard of threw
/// — and the `guard` turned that into `[]`, i.e. "you have no triggers". The
/// file was still on disk and still complete at that point; what made the loss
/// permanent was the next `save()`, which wrote the empty list over it. Plan 5
/// adds six conditions, so the version of this that matters is not exotic: run
/// the new build, then run an older one for any reason, and every rule you have
/// disappears from the pane at once.
///
/// There is no hand-written element loop here, and that is what makes the
/// skipping work. `loadStored()` asks `JSONDecoder` for `[StoredTriggerRule]`
/// and Foundation's synthesized `Array` decoder drives the unkeyed container;
/// this type only ever decodes *one* element, from a decoder handed to it.
/// Writing the loop by hand is the thing to avoid: it has to advance the
/// container past an element it just refused, and `UnkeyedDecodingContainer`
/// only advances on success, so the obvious
/// `while !container.isAtEnd { if let rule = try? container.decode(...) }`
/// spins forever on the first bad element.
///
/// **`init(from:)` is not total, and the safety of the loop does not come from
/// pretending it is.** It `throws`, and `try JSONValue(from: decoder)` really
/// does throw — for the one value listed under `JSONValue`'s limits. What
/// Foundation's array decoder does with that throw is propagate it, which fails
/// the *whole* decode: one element holding `1e999` therefore still costs the
/// entire file, exactly as an unknown condition used to. This doc previously
/// claimed decoding could not throw, which made that hole invisible; the cost
/// is now stated on `TriggerStore.storedPayloadIsUndecodable`, which is also
/// where the case stops being silent.
enum StoredTriggerRule: Codable, Equatable {
    case readable(TriggerRule)
    /// Written by another build, and kept exactly as it arrived.
    ///
    /// Only an element whose decode *fails* lands here — not "any field this
    /// build cannot decode", which is what this said and which is materially
    /// wrong in the direction that matters. A rule carrying an extra field
    /// this build has never heard of decodes **cleanly** as `.readable`:
    /// `Codable`'s synthesized `init(from:)` ignores unknown keys, so the rule
    /// is not counted as unreadable, is shown and acted on normally, and the
    /// unknown field is dropped by the next `save()`. Same for a new key inside
    /// a known condition's payload. See `TriggerRule` for why that is the
    /// hazard Plan 7 has to design around rather than a curiosity.
    case unreadable(JSONValue)

    var rule: TriggerRule? {
        switch self {
        case .readable(let rule): return rule
        case .unreadable: return nil
        }
    }

    init(from decoder: Decoder) throws {
        if let rule = try? TriggerRule(from: decoder) {
            self = .readable(rule)
            return
        }
        self = .unreadable(try JSONValue(from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .readable(let rule): try rule.encode(to: encoder)
        case .unreadable(let json): try json.encode(to: encoder)
        }
    }
}

extension Array where Element == StoredTriggerRule {
    /// How many stored rules this build could not decode. The number the
    /// Triggers pane needs in order to say so out loud — a rule that is
    /// invisible and inert is a far milder failure than one that is deleted,
    /// but it is not one the user should have to discover for themselves.
    var unreadableCount: Int { lazy.filter { $0.rule == nil }.count }
}

/// Off by default (spec §8): an app that starts keeping the Mac awake
/// unasked is a bug, not a feature. Shared with the future UI (plan 3),
/// which is the only thing that will ever populate this beyond the
/// empty default.
///
/// Stored in `PreferencesSuite` — the one shared suite, also used by
/// `SafetyConfigStore` and the UI's `@AppStorage` call sites. That constant
/// is where the `.standard` fallback and the reason it is required are
/// documented; the suite name was hardcoded separately here until the final
/// whole-branch review (Item 5) consolidated it.
enum TriggerStore {
    /// Internal rather than private so `TriggerRuleTests` can plant a payload
    /// under the exact key the store reads. A second copy of the literal in the
    /// tests could drift from this one, and a test that writes somewhere the
    /// store never looks proves nothing.
    ///
    /// Also read by `@AppStorage` in the two views that show rules, so that each
    /// sees what the other writes.
    static let key = "triggerRules"

    private static var defaults: UserDefaults { PreferencesSuite.defaults }

    /// The rules in a payload read by `@AppStorage`.
    static func decode(_ data: Data?) -> [TriggerRule] {
        decodeStored(data).elements.compactMap(\.rule)
    }

    /// The rules this build can act on. Anything else on disk is still on disk;
    /// it is simply not something this build can evaluate or display.
    ///
    /// Deliberately silent about what it skipped: `EvidenceLoopRunner` calls
    /// this every 5s tick, so a log line here would be a log line every 5s
    /// forever. `loadStored()` is where a caller that wants to *tell* somebody
    /// looks, and `save()` is where the one bounded log line lives.
    static func load() -> [TriggerRule] { loadStored().compactMap(\.rule) }

    /// The stored array as it actually is, element by element.
    ///
    /// `[]` here means "no rules to show", and it means it for two different
    /// reasons — see `storedPayloadIsUndecodable` for the one where it is not
    /// the whole truth.
    static func loadStored() -> [StoredTriggerRule] { decodeStored(defaults.data(forKey: key)).elements }

    /// Whether there is a payload on disk that this build could not decode at
    /// all — which `loadStored()` cannot tell you, because it answers `[]` for
    /// that and for "nothing was ever stored" alike.
    ///
    /// For one of those two, `[]` is a lie with consequences: the pane shows no
    /// triggers, the user edits something, and `save()` writes the empty list
    /// over a file that still held all of their rules. That is the destruction
    /// `StoredTriggerRule` exists to prevent, reappearing through the one gap
    /// element-wise skipping does not cover — a `JSONValue` that will not
    /// decode fails the whole array, not just its element (see
    /// `StoredTriggerRule`, and `JSONValue`'s limits for the only value that
    /// does it).
    ///
    /// Reachability is low and worth stating so nobody over-reads this:
    /// `JSONEncoder` refuses to write a non-finite double, so no Keepy Uppy
    /// build can produce such a file. A hand-edited plist or a non-Swift writer
    /// can. The remaining exposure is therefore small, but silent, and silent
    /// is the part this fixes: `save()` logs before it overwrites, and this
    /// property is the hook for a Triggers-pane notice. The pane does not read
    /// it yet — that notice says "lost", not "kept", so it is different copy
    /// from `unreadableTriggerNotice` and a UI decision rather than a
    /// mechanical one.
    static var storedPayloadIsUndecodable: Bool { decodeStored(defaults.data(forKey: key)).undecodable }

    /// The stored array, plus the fact `loadStored()`'s return type cannot
    /// carry. One decode serves both, so `save()` does not pay for it twice.
    ///
    /// The outer failure still returns `[]`, and that is a different judgement,
    /// not an oversight: an element that will not decode is somebody's rule from
    /// another build, whereas a payload that is not an array of *anything* is
    /// not a rule store at all, and there is nothing in it worth carrying
    /// forward. `undecodable` does not distinguish those two — a truly corrupt
    /// payload and an array with one unmodellable number both set it — because
    /// nothing downstream would do anything different with the distinction.
    static func decodeStored(_ data: Data?) -> (elements: [StoredTriggerRule], undecodable: Bool) {
        guard let data else { return ([], false) }
        guard let stored = try? JSONDecoder().decode([StoredTriggerRule].self, from: data)
        else { return ([], true) }
        return (stored, false)
    }

    /// Writes `rules`, and re-emits every element this build could not read.
    ///
    /// The preserved elements are re-read from disk here rather than remembered
    /// from a previous `load()`, which is the whole design. A remembered set is
    /// state that a caller can fail to carry: a `save()` on a code path that
    /// never loaded, or that loaded before the other build wrote, would silently
    /// destroy the rules — the same shape as `Session`'s three defaulted fields,
    /// where the compiler is happy and the value quietly becomes somebody else's
    /// idea of harmless. Going and fetching them means no call site can omit
    /// them, because no call site passes them.
    ///
    /// Preserved elements are appended after `rules`. Their original positions
    /// are not recoverable in any meaningful sense — the caller may have
    /// reordered, added to or deleted from the list it is handing back — and
    /// rule order carries no behaviour, only display order in the pane that
    /// cannot show these anyway.
    ///
    /// The read-then-write is not atomic. Only the app ever writes this key —
    /// Settings and the menu, both from the main thread — so there is no second
    /// writer to race; the agent and daemon only ever read.
    static func save(_ rules: [TriggerRule]) {
        let stored = decodeStored(defaults.data(forKey: key))
        let preserved = stored.elements.filter { $0.rule == nil }
        guard let data = try? JSONEncoder().encode(rules.map(StoredTriggerRule.readable) + preserved)
        else { return }
        if !preserved.isEmpty {
            triggerLogger.notice(
                "kept \(preserved.count, privacy: .public) trigger rule(s) this build cannot decode")
        }
        // The one loss element-wise skipping cannot prevent, said out loud at
        // the instant it becomes permanent. Bounded for the same reason the
        // line above is: only an edit in the app ever reaches `save()`, whereas
        // `load()` runs every 5s forever and is deliberately silent.
        if stored.undecodable {
            triggerLogger.error(
                "overwriting a stored trigger payload this build could not decode at all; any rules it held are being lost now, not merely hidden")
        }
        defaults.set(data, forKey: key)
    }

    /// Changes what is stored now, rather than what a view last saw. Settings
    /// and the menu can both be open, and saving a list one of them read earlier
    /// would undo what the other has done since.
    static func update(_ change: (inout [TriggerRule]) -> Void) {
        var rules = load()
        change(&rules)
        save(rules)
    }

    /// Does nothing to a rule that has since been removed.
    static func setEnabled(_ enabled: Bool, for id: TriggerRule.ID) {
        update { rules in
            guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
            rules[index].enabled = enabled
        }
    }
}

/// Pure: which enabled rules have a **confidently** true condition right now,
/// excluding any rule already represented by a live session (so a still-true
/// condition doesn't refire every tick — the daemon's admission path
/// would reject duplicates anyway via suppression/caps, but there is no
/// reason to hammer it).
///
/// The mirror image of `sessionsToEnd`'s rule: that one ends a session only
/// on `ConditionReading.absent`, this one starts a session only on
/// `.present`. `.undetermined` does neither. Starting a session on a reading
/// that failed is the milder of the two mistakes — it wastes power rather
/// than sleeping a Mac mid-build — but it is still a mistake, and a trigger
/// that fires because an observer broke is a trigger nobody can reason about.
///
/// `ObserverSet.acPower` is a reading rather than a `Bool` for the same reason:
/// `PowerControl.batteryState()` has a `.unknown` source for when IOKit
/// declines to answer, and collapsing that into "not on AC power" is exactly
/// the bug this contract exists to remove.
func triggersToFire(
    _ rules: [TriggerRule],
    activeSessions: [Session],
    observers: ObserverSet,
    now: Date
) -> [TriggerRule] {
    let activeTriggerIDs = Set(activeSessions.compactMap(\.triggerID))
    return rules.filter { rule in
        guard rule.enabled, !activeTriggerIDs.contains(rule.id) else { return false }
        switch rule.condition {
        case .appLaunched(let bundleID):
            return observers.appRunning.isRunning(bundleID: bundleID).isConfidentlyPresent
        case .externalDisplayConnected:
            return observers.display.hasExternalDisplay().isConfidentlyPresent
        case .acPowerConnected:
            return observers.acPower.isConfidentlyPresent
        case .batteryCharged(let minimumPercentage):
            return observers.battery.chargedReading(minimumPercentage: minimumPercentage)
                .isConfidentlyPresent
        case .processRunning(let processName):
            return observers.processRunning.isRunning(processName: processName).isConfidentlyPresent
        case .appFrontmost(let bundleID):
            return observers.frontmostApp.isFrontmost(bundleID: bundleID).isConfidentlyPresent
        case .volumeMounted(let name):
            return observers.mountedVolume.isMounted(volumeName: name).isConfidentlyPresent
        case .onSubnet(let cidr):
            // A rule whose block this build cannot parse cannot fire: nothing
            // is inside a block that is not one. It is refused at both the
            // keyboard (`subnetProblem`) and the command line, so this is the
            // belt to those braces rather than a path a user can reach.
            guard let subnet = IPv4Subnet(cidr: cidr) else { return false }
            return observers.networkAddress.isOnSubnet(subnet).isConfidentlyPresent
        case .vpnActive:
            return observers.vpn.isVPNActive().isConfidentlyPresent
        case .usbDevicePresent(let vendorID, let productID):
            return observers.usbDevice.isPresent(vendorID: vendorID,
                                                 productID: productID).isConfidentlyPresent
        case .sshSessionActive:
            return observers.sshSession.hasIncomingSession().isConfidentlyPresent
        case .networkBusy(let minKBps):
            return observers.networkThroughput
                .reading(atLeast: ThroughputThreshold.bytesPerSecond(kilobytes: minKBps))
                .isConfidentlyPresent
        case .diskBusy(let minMBps):
            return observers.diskThroughput
                .reading(atLeast: ThroughputThreshold.bytesPerSecond(megabytes: minMBps))
                .isConfidentlyPresent
        case .onSchedule(let schedule):
            // No observer, and so no `.undetermined`: a clock cannot decline
            // to be read.
            //
            // `now` is a parameter rather than a member of `ObserverSet`
            // because this function and `sessionsToEnd` must agree about the
            // instant. When the clock lived on the bundle, a caller could hand
            // one value here and another there — and a schedule that starts a
            // session on one clock and ends it on another is the exact bug that
            // shape invites.
            return schedule.includes(now)
        }
    }
}

/// The `SessionKind` a firing rule actually starts: what the rule asked for.
///
/// This used to read the *condition's* table (`boundSessionKind`), because the
/// condition was the only thing that could express the choice. Plan 8 Task 10
/// moved the choice onto the rule, so this reads `effect.lifetime` — and a rule
/// with no stored effect gets `TriggerEffect.default(for:)`, whose entire
/// contract is that it reproduces the old line for every condition there is.
///
/// A rule that asked to bind ignores `defaultKind` entirely. It is still stored
/// (the Settings UI needs somewhere to persist it, and it is what the rule falls
/// back to if the lifetime is changed back), but for a bound session, ending
/// when the thing being watched goes away rather than after some picked duration
/// is the entire reason to write the rule that way. The Add sheet hides the
/// duration picker while that is the choice, rather than showing one it would
/// discard.
///
/// **The one combination that cannot be honoured, and what happens if it is
/// asked for anyway.** `.whileConditionHolds` on a condition with no
/// `candidateBoundSessionKind` — `.appFrontmost`, and only it — has no bound
/// `SessionKind` to start. There is exactly one other thing this function can
/// return, so it returns it: `defaultKind`, materialized now. That is stated
/// here rather than left to be discovered, and it is deliberately the *safe*
/// direction — a session with a deadline rather than one that never ends.
///
/// It is not reachable from the Add sheet, which does not offer the choice
/// (`triggerLifetimeChoiceIsOffered`), nor from `TriggerEffect.chosen`, which
/// filters it at the boundary that stores it. What can still produce it is a
/// hand-edited store or a future build that gives `.appFrontmost` a candidate
/// and is then downgraded to this one. `testARuleThatAskedToBindToAConditionWith
/// NoCandidateFallsBackToItsDuration` pins the answer.
func sessionKind(firing rule: TriggerRule, now: Date) -> SessionKind {
    switch rule.effect.lifetime {
    case .whileConditionHolds:
        return rule.condition.candidateBoundSessionKind ?? rule.defaultKind.sessionKind(now: now)
    case .forDuration:
        return rule.defaultKind.sessionKind(now: now)
    }
}
