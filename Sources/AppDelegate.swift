import AppKit
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let daemon = DaemonConnection()

    /// Everything decidable about a notification lives in here, tested
    /// (`Tests/SessionNotificationTests.swift`). This file's whole job is to
    /// construct it and forward what the daemon already publishes — no policy,
    /// no filtering, no thresholds.
    ///
    /// `DaemonConnection` still holds no notification policy: the closure below
    /// is a *transport* call the notifier decides whether to make, and both the
    /// decision (is there an ending to explain, and has the user asked for a
    /// reason) and the gating (`SafetyStopVerbGate`) live away from this file.
    ///
    /// `lazy` because it takes `daemon`, and a stored property cannot be
    /// initialised from another one. Not defaulted away, deliberately: the
    /// notifier's initialiser refuses a default for `safetyStops` precisely so
    /// that forgetting this line is a compile error rather than a feature that
    /// silently never explains anything.
    private(set) lazy var notifier = SessionNotifier(safetyStops: { [weak self] in
        guard let self else { return [] }
        return await self.daemon.recentSafetyStops()
    }, telemetry: { [weak self] in self?.daemon.telemetry })

    private let lidCloseChime = LidCloseChime()

    /// The global shortcuts, and the only thing in this app that can act
    /// without the menu being open.
    ///
    /// It holds no policy: `HotKeyCenter` knows how to register a combination
    /// and how to say why it could not, and `performHotKeyAction` below routes
    /// what fires into the same two calls the menu's own rows make. Nothing
    /// here can do something the menu cannot.
    let hotKeys = HotKeyCenter()

    /// Sparkle 2 auto-updater, inactive under `xcodebuild test` so tests never
    /// touch the network or show update sheets.
    let updater = UpdateService()

    private let onboardingWindow = OnboardingWindowController()

    private var subscriptions: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Subscribed BEFORE `daemon.start()`, and `dropFirst()` on both, and
        // both halves of that matter.
        //
        // `@Published` replays its current value to a new subscriber, and at
        // this instant `sessions` is `[]` — not "the daemon has no sessions"
        // but "nobody has asked yet". Feeding that to the tracker would spend
        // the no-baseline-on-the-first-snapshot protection on a synthetic empty
        // list, so the first *real* `listSessions` reply would diff as "every
        // live session just started" and announce a trigger session that had
        // been running for hours. Dropping it means the first real assignment
        // is the one that primes the baseline, which is exactly the rule.
        //
        // Subscribing first (rather than after `start()`) is what guarantees
        // there is a subscriber by the time that first real reply lands.
        daemon.$sessions
            .dropFirst()
            .sink { [weak self] sessions in self?.notifier.record(sessions: sessions) }
            .store(in: &subscriptions)

        // `handleDisconnect` is the single funnel for invalidation,
        // interruption and a mid-call XPC error alike, and it is where
        // `isConnected` goes false — so this is the one place that sees every
        // way the connection can break. `refresh()` returns early on a failed
        // call and leaves `sessions` at its stale value, so the outage is
        // invisible in the published array and this subscription is the only
        // thing that can catch it.
        daemon.$isConnected
            .dropFirst()
            .sink { [weak self] connected in
                guard !connected else { return }
                self?.notifier.forgetSnapshot()
            }
            .store(in: &subscriptions)

        daemon.$telemetry
            .dropFirst()
            .sink { [weak self] telemetry in
                guard let self else { return }
                self.lidCloseChime.observe(telemetry, sessions: self.daemon.sessions)
            }
            .store(in: &subscriptions)

        daemon.start()
        startHotKeys()
        onboardingWindow.showIfNeeded()
    }

    /// What was applied last, so an unrelated preference write does not churn
    /// the registrations.
    ///
    /// `UserDefaults.didChangeNotification` fires for **every** change in this
    /// process — a Safety slider, a trigger rule, the login-item toggle — and
    /// re-applying on each one would unregister and re-register the live
    /// shortcuts several times per Settings visit. Each of those cycles briefly
    /// frees the combination, which is exactly the window in which another
    /// exclusive registrant could take it and leave this app reporting a
    /// conflict it caused itself.
    private var appliedHotKeyBindings: [HotKeyAction: HotKeyBinding] = [:]

    private func startHotKeys() {
        hotKeys.perform = { [weak self] action in
            // Carbon dispatches on the main thread, but `perform` is not
            // main-actor-isolated (it is called from a C function pointer), so
            // the hop is stated rather than assumed.
            Task { @MainActor in self?.performHotKeyAction(action) }
        }
        // **Not under XCTest**, and this is a safety guard rather than test
        // tidiness — the same guard, for the same reason, that
        // `PreferencesSuite.name` makes about which domain to write.
        //
        // `xcodebuild test` hosts the bundle inside this app, so
        // `applicationDidFinishLaunching` runs for real and this delegate is
        // live for the whole run. Every hot key preference any test writes
        // would therefore be picked up by the subscription below and
        // *registered against the live window server*, exclusively, for the
        // rest of the process. That is not hypothetical: it is how this guard
        // was found. `SettingsPreferenceRoundTripTests` writes both shortcuts
        // to prove they round trip, the host registered them within
        // milliseconds, and `HotKeyRegistrationTests` then failed with
        // `eventHotKeyExistsErr` against a registration nobody in the test had
        // made.
        //
        // Those two tests used combinations nothing ships. The next test to
        // write a preference might reasonably use ⌘⇧K, and then a suite run
        // would quietly take that shortcut away from every app on the machine
        // for as long as the run lasted. A test process must not be able to
        // arm a global keystroke as a side effect of storing a value.
        //
        // The registration path itself is not left untested by this:
        // `HotKeyRegistrationTests` drives `HotKeyCenter` directly and gives
        // every combination back in the same test.
        guard !PreferencesSuite.isRunningTests else { return }

        applyHotKeyBindings()

        // The recorder writes a preference and nothing else; this is what makes
        // that write take effect. Without it the pane would store a binding,
        // show it back, and register it only at the next launch — a control
        // that looks like it worked and did nothing, which is the shape this
        // project keeps finding.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in self?.applyHotKeyBindings() }
            .store(in: &subscriptions)
    }

    /// The stored shortcuts, plus — in a development build only — whatever the
    /// launch environment names.
    ///
    /// **The environment is the only override, and never a preference write.**
    /// `PreferencesSuite.name` is the *production* domain outside XCTest, the
    /// installed app reads it live through `@AppStorage`, and a stored binding
    /// outlives the process that wrote it. A "temporary default" written from a
    /// development build would therefore arm an arbitrary global shortcut in
    /// the user's shipping app and leave it armed after the development build
    /// quit — the header's promise that the system unregisters at termination
    /// ends the *registration*, not the *binding*. `#if DEBUG` as well as an
    /// environment variable, so a Release build cannot be driven this way at
    /// all.
    private func applyHotKeyBindings() {
        var bindings = HotKeyPreference.allBindings(in: PreferencesSuite.defaults)
        #if DEBUG
        // Last, so it wins: the point of the override is to drive an action
        // during development without disturbing whatever is stored.
        for (action, binding) in hotKeyDebugBindings(in: ProcessInfo.processInfo.environment) {
            bindings[action] = binding
        }
        #endif

        guard bindings != appliedHotKeyBindings else { return }
        appliedHotKeyBindings = bindings
        hotKeys.apply(bindings)
        for (action, failure) in hotKeys.failures {
            appLogger.error("Hot key \(action.rawValue, privacy: .public) not registered: \(String(describing: failure))")
        }
    }

    /// Both arms call exactly what `MenuContent`'s own rows call.
    ///
    /// The `notifier.appWillStop` line is not optional garnish: it is marked
    /// **before** the call and synchronously, so that the commonest way for the
    /// last session to end — this very keystroke — cannot produce a banner
    /// explaining the keystroke back to the person who just made it. The menu's
    /// Stop rows do the same thing for the same reason.
    ///
    /// ## The marked set is up to one poll old, and stays that way
    ///
    /// `daemon.sessions` is refreshed on a 3s timer, so the ids marked here are
    /// a snapshot up to 3s stale while `stopAllSessions(all: false)` is
    /// evaluated by the daemon against the live table. Reviewed in Plan 8 and
    /// left alone, with the reasoning recorded rather than the deferral:
    ///
    /// * The two directions are not symmetric. A session that *ended* during the
    ///   window is marked needlessly, which costs nothing — ids are UUIDs so no
    ///   later session inherits the mark, and it expires anyway
    ///   (`SessionNotificationTracker.stopSuppressionWindow`). A session that
    ///   *started* during the window is stopped without being marked, and that
    ///   is the whole exposure.
    /// * Its worst case is **one extra banner**: the unmarked ending counts as
    ///   unrequested, and only if it is also the tick that empties the table and
    ///   only if the user has the stop notification switched on at all. Nothing
    ///   is corrupted, no session is left running, and the next poll re-syncs —
    ///   which is what "self-limiting" meant.
    /// * The fix that would actually close it is not a smaller one. Marking ids
    ///   at all is the mismatch: `all: false` means "every session of mine",
    ///   including ones this app has not seen yet, so the faithful mark is that
    ///   intent and not a list. That is a second kind of mark in the tracker,
    ///   shared with `MenuContent`'s Stop-all row, which has exactly the same
    ///   staleness for exactly the same reason — so it is a change to the
    ///   notification design, not a fix to this keystroke.
    ///
    /// Worth revisiting if the poll ever becomes a push, at which point the
    /// window closes for free.
    private func performHotKeyAction(_ action: HotKeyAction) {
        switch action {
        case .startDefaultSession:
            let start = MenuDefaultStart(readingFrom: PreferencesSuite.defaults)
            appLogger.log("Hot key: starting the menu's default session")
            Task {
                await daemon.startSession(kind: start.sessionKind(now: Date()),
                                          power: start.power)
            }
        case .stopAppSessions:
            // Exactly the set `stopAllSessions(all: false)` will end —
            // `SessionIsolation` scopes it to this client's own `ClientID`,
            // which is what `.thisApp` means. This user's own trigger and
            // command-line sessions are deliberately not in it; see
            // `HotKeyAction.stopAppSessions`.
            let userID = UInt32(getuid())
            let mine = daemon.sessions.filter {
                menuSessionGroup(for: $0, userID: userID) == .thisApp
            }
            appLogger.log("Hot key: stopping \(mine.count) session(s) started from the menu")
            notifier.appWillStop(sessionIDs: mine.map(\.id))
            Task { await daemon.stopAllSessions(all: false) }
        }
    }
}
