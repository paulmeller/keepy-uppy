# Keepy Uppy macOS HIG & UX Polish Plan

**Goal:** Bring Keepy Uppy's menu bar UI, Settings window, and onboarding into full alignment with Apple's macOS Human Interface Guidelines (HIG) and add three high-leverage UX upgrades — opt-in menu bar countdown, quick triggers/presets in the menu bar, and one-click Copy Diagnostics — while preserving all architectural invariants (pure testable presentation helpers in `Sources/`, zero privacy permissions, macOS 13+ deployment target compatibility, and zero regressions across the XCTest suite).

**Target release:** `v0.2.1` (building on `v0.2.0` + commit `d0421c8`).

---

## Architectural Guardrails

- **Pure, unit-tested logic first:** Every new formatting, visibility, rounding, state-mapping, or diagnostic-report rule lives in a pure function/struct in `Sources/` (e.g., `SessionDisplay.swift`, `SettingsSearch.swift`) with XCTest coverage in `Tests/`. SwiftUI view bodies only draw what pure helpers return.
- **macOS 13.0 deployment target:** Every SF Symbol used MUST be available on macOS 13.0+ (verify before use). Any macOS 14+ API (`ContentUnavailableView`, `.onKeyPress`, etc.) MUST have a `#available(macOS 14, *)` guard with a clean macOS 13 fallback.
- **No `@ObservedObject DaemonConnection` in `SettingsView` or tabs** that don't need 3-second full-body invalidation (keep the existing `.onReceive` discipline in `AdvancedSettingsTab` and plain `let daemon` in `SettingsView`).
- **Keep `just test` green at every commit.** Break the work into logical, atomic commits.

---

## Workstream 1: Settings Window & Triggers Tab HIG Fixes

### 1.1 Unify `TriggersSettingsTab` into a single System Settings–style grouped `Form`
- **File:** `Sources/TriggersSettingsTab.swift`
- **Problem:** Currently stacks a raw `List`/empty state + `smartPresets` + `+ / -` bar above a second scrolling `Form` (`completionSection`), burying `SettingsPaneHeader(tab: .triggers)` halfway down the window and creating nested scroll views.
- **Fix:**
  - Replace the top-level split `VStack` with a single `Form { ... }.formStyle(.grouped)`.
  - Section order:
    1. `SettingsPaneHeader(tab: .triggers)` at the very top (matching all other 4 tabs).
    2. **Triggers** section:
       - Empty state compactly inside the section when `rules.isEmpty` (clean icon + title + concise description + primary `"Add Trigger…"` button), OR `ForEach(rules)` rows with toggle, title/subtitle/power note, context menu `"Remove"` (`role: .destructive`), and row-level remove button or selection + section header/footer `"Add…"` (`plus`) and `"Remove"` (`minus`) controls (no nested `List` fighting the outer `Form` scroll!).
       - Unreadable rules notice directly below the rules when `unreadableRuleCount > 0`.
    3. **Smart Presets** section (`smartPresetsTitle`): the existing `LazyVGrid` of one-click preset buttons.
    4. `AgentIntegrationsSection()` (existing).
    5. **On Session End** section (Script + Webhook URL).
    6. `AlertSettingsSection()` (existing).
  - Keep `AddTriggerSheet` and all existing persistence (`TriggerStore`, `SessionCompletionStore`) intact.

### 1.2 Fix Sidebar Search ("No Results" state + unique row selection)
- **Files:** `Sources/SettingsView.swift`, `Sources/SettingsSearch.swift`, `Tests/SettingsSearchTests.swift`
- **Problem:**
  1. `if searchResults.isEmpty` falls back to showing all 5 tabs even when `searchQuery` is non-empty.
  2. Multiple search results from the same `SettingsTab` share `.tag(entry.tab)`, causing multi-row selection glitches in SwiftUI `List`.
- **Fix:**
  - Distinguish three states via a pure helper (e.g. `SettingsSearchState` in `SettingsSearch.swift`):
    - `.inactive` (`searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty`): show the 5 `SettingsTab` rows.
    - `.results([SettingsIndexEntry])`: show matching rows where clicking a row navigates to `entry.tab` without duplicate `List` selection tags (e.g. button rows or unique selection ID `entry.title` synced to `selectedTab`, clearing or keeping highlight cleanly).
    - `.noResults(query: String)`: show a clean macOS HIG "No Results" state (`ContentUnavailableView.search(text: query)` on macOS 14+, clean centered VStack fallback on macOS 13).
  - Add unit tests in `Tests/SettingsSearchTests.swift` for `SettingsSearchState`.

### 1.3 Wire Escape-to-close in `SettingsView`
- **File:** `Sources/SettingsView.swift`
- **Problem:** Doc comment promises Escape closes the modeless Settings window alongside `⌘W`, but no Escape handler exists.
- **Fix:**
  - Wire `.onExitCommand { NSApp.keyWindow?.performClose(nil) }` (and/or `NSEvent` local key monitor only while Settings is key, taking care NOT to steal Escape while a sheet like `AddTriggerSheet`, a `HotKeyRecorder`, or the search field is active!).
  - Specifically: `.onExitCommand` on SwiftUI macOS fires Escape cleanly without breaking active sheets or text-field cancel behavior; verify that `HotKeyRecorder` and sheets still handle Escape normally.

### 1.4 Clean up `GeneralSettingsTab`, `AlertSettingsSection`, `RemoteCockpitSettingsSection`, `SafetySettingsTab`, and `AgentIntegrations`
- **`Sources/SettingsView.swift` (`GeneralSettingsTab`):**
  - Remove the empty `footer: { Text("").settingsFootnote() }` under `Default session`.
  - Wrap `Toggle(notifyWhenSafetyGuardStopsTitle, ...)` and `notifyWhenSafetyGuardStopsFootnote` in `SettingsRow(notifyWhenSafetyGuardStopsFootnote) { Toggle(...) }` so it sits inside one card row instead of splitting across two rows.
- **`Sources/AlertSettingsSection.swift`:**
  - Apply macOS HIG progressive disclosure: when `config.isEnabled` is `false`, collapse or cleanly hide the provider fields, event toggles, and action buttons (keep the `Toggle("Send alerts", ...)` and section footer visible so enabling reveals the setup cleanly).
  - Separate status outcome into success vs. error (e.g., an enum `AlertSectionStatus { case success(String), error(String) }`): render errors with `Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)` and success in `.secondary`.
  - Disable `Send Test Alert` when `isSending` or `!config.isEnabled` or required provider fields are blank (pure helper `alertCanSendTest(config:secret:)` tested in `Tests/`).
- **`Sources/RemoteCockpitSettingsSection.swift`:**
  - Render `problem` (invalid port, missing token, Keychain failure) with semantic error styling (`Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)`) instead of plain grey `.settingsFootnote()`.
- **`Sources/SafetySettingsTab.swift`:**
  - Add a `.confirmationDialog("Clear session history?", ...)` with `Button("Clear", role: .destructive)` on the Recent Sessions `Clear` button so users can't wipe 50 sessions by misclick.
- **`Sources/AgentIntegrations.swift`:**
  - Give the `Remove` button `role: .destructive` (and ensure readable error messages use semantic `.red` / warning icon when an error occurs vs `.secondary` for `tool.installNote`).

### 1.5 Polish `OnboardingWindow`
- **File:** `Sources/OnboardingWindow.swift`, `Sources/OnboardingFlow.swift`, `Tests/OnboardingFlowTests.swift`
- **Fix:**
  - Add `var previous: OnboardingStep?` to `OnboardingStep` (pure + tested) and show a `"Back"` button on Step 2 (`smartSetup`) and Step 3 (`ready` if user wants to adjust choices before clicking Done — or at least Step 2; let's support Back on Step 2 cleanly).
  - Add `.keyboardShortcut(.cancelAction)` to `"Set Up Later"` so Escape / `⌘.` dismisses onboarding cleanly.
  - Add a subtle macOS step indicator (3 small pill/dot indicators beside `"Step X of 3"`).
  - Style Step 3's balloon icon inside a tinted rounded square (`SettingsPaneHeader`-style `44x44` rounded rect with `.accentColor` or `.blue` fill and white `balloon.fill`) for visual cohesion.

---

## Workstream 2: Menu Bar Icon, Telemetry Copy & Quick Controls

### 2.1 Menu Bar Icon Accessibility, State Nuance & Opt-In Countdown
- **Files:** `Sources/MenuContent.swift`, `Sources/SessionDisplay.swift`, `Sources/DisplaySettingsTab.swift`, `Sources/SettingsSearch.swift`, `Tests/SessionDisplayTests.swift`, `Tests/SettingsSearchTests.swift`
- **Pure helpers (`SessionDisplay.swift`):**
  - `MenuBarIconVisualState`: pure enum derived from `(isConnected: Bool, keepingAwake: Bool, pendingResumeCount: Int)` -> `.active`, `.idle`, `.pausedForResume`, `.disconnected`.
  - `menuBarIconAccessibilityLabel(state:activeSessions:now:) -> String`: clear VoiceOver text (`"Keepy Uppy — keeping awake"`, `"Keepy Uppy — idle"`, `"Keepy Uppy — paused until charged"`, `"Keepy Uppy — daemon not connected"`).
  - `menuBarIconSymbol(style:state:) -> String`:
    - `.active` -> `style.symbol(active: true)` (filled)
    - `.idle` -> `style.symbol(active: false)` (outline)
    - `.pausedForResume` -> `style.symbol(active: false)` (outline; or `"battery.25"`? Wait: keep user's chosen `style` outline so the icon doesn't shape-shift unexpectedly, OR keep `style.symbol(active: false)` and communicate via accessibilityLabel; for `.disconnected` use `"exclamationmark.triangle"`? No, wait: macOS HIG prefers recognizable app silhouette; use `style.symbol(active: false)` with `.opacity(0.45)` when disconnected, or `"bolt.slash"`? Even cleaner and unmistakably HIG-native: keep the user's chosen symbol with `.symbolRenderingMode(.monochrome)` and render dimmed (`.opacity(0.45)`) when disconnected so the silhouette never disappears!).
  - **Opt-in Menu Bar Countdown (`ShowMenuBarCountdownPreference`):**
    - `@AppStorage` preference (`key = "showMenuBarCountdown"`, `fallback = false`, off by default so the menu bar stays clean unless opted in).
    - Pure helper `menuBarCountdownText(sessions:now:) -> String?`:
      - Returns `nil` when disabled, when no timed session is active, or when only indefinite / condition-based sessions are running.
      - When one or more timed sessions (`.duration(until:)`, `.untilTime(until:)`, `.lease(expires:)`) are active, picks the **longest remaining deadline** among them (the soonest the Mac could actually sleep from timed sessions alone, or if an indefinite session is also running returns `nil` since the Mac won't sleep at that deadline!).
      - Formats compactly using tabular numerals: e.g. `"2h 15m"`, `"45m"`, `"<1m"` (never seconds ticking every second — calm, low-distraction!).
    - In `MenuBarIcon`:
      - Renders `HStack(spacing: 4)` (or `Label`) with `Image(systemName: ...)` and optional `Text(countdown).monospacedDigit()` when enabled and non-nil.
      - Applies `.accessibilityLabel(menuBarIconAccessibilityLabel(...))`.
    - In `DisplaySettingsTab`:
      - Add a `Toggle("Show countdown in menu bar", isOn: $showMenuBarCountdown)` in the Menu Bar section with a clear `SettingsRow` note explaining it appears only for timed sessions and stays hidden for indefinite sessions.
    - Add `"Show countdown in menu bar"` keywords to `SettingsSearch.swift`.

### 2.2 Calmer Battery Headroom Copy
- **Files:** `Sources/SessionDisplay.swift`, `Tests/DaemonTelemetryTests.swift`
- **Problem:** `Battery 100% · ~3h 58m before 10% guard` pairs `~` with exact 1-minute precision (`58m`), jittering on every 3-second poll, and uses jargon (`guard`).
- **Fix:**
  - In `menuBatteryHeadroomLine(_:sessionsAreLive:)`:
    - Pure rounding rule for `minutes`:
      - `minutes <= 0` -> `"under a minute"`
      - `1..<60` -> `"~\(minutes)m"` (or round to nearest 5m when `>= 15`? Keeping exact minutes under 1 hour or nearest 5m when `>= 15`: let's round `>= 60` minutes to nearest **15 minutes**, e.g. `238` min -> `240` min -> `"~4h"`, `192` min -> `195` min -> `"~3h 15m"`, and `< 60` minutes stays `"~\(minutes)m"` so the final hour is accurate!).
    - Plain wording: `"Battery \(percentage)% · \(left) before \(cutoff)% stop"` (replaces jargon `"guard"` with clear `"stop"`).
  - Update `Tests/DaemonTelemetryTests.swift` and add rounding edge-case tests (`58m`, `60m`, `238m` -> `~4h`, `192m` -> `~3h 15m`, `0m` -> `under a minute`).

### 2.3 Quick Triggers & Presets Submenu in the Menu Bar
- **Files:** `Sources/MenuContent.swift`, `Sources/SessionDisplay.swift`, `Tests/SessionDisplayTests.swift`
- **Goal:** Let users toggle their configured triggers or enable a Smart Preset right from the menu bar without opening Settings, while keeping the top-level menu clean and compact (1 single `Menu("Triggers")` submenu row!).
- **Design:**
  - Place a compact `Menu("Triggers")` submenu in `MenuContent` right above `Divider()` + `Check for Updates…` (or right after the Start rows).
  - Inside `Menu("Triggers")`:
    - Read rules live via `@AppStorage` (Wait: `TriggerStore` currently uses `PreferencesSuite.defaults.data(forKey: "triggerRules")` — expose `TriggerStore.key` + `TriggerStore.decode(_:)` just like `SafetyStopHistoryStore` so `MenuContent` stays live-reactive!).
    - If rules exist: show each rule as a toggleable row (`checkmark` / `Toggle` in menu) using `triggerRuleTitle(rule)` so clicking toggles `rule.enabled` and saves via `TriggerStore.save(...)` (the Agent notices immediately!).
    - Divider + `"Quick Add"` section with any `SmartTriggerPreset` not yet covered by `rules` (one click adds and enables the preset rule right from the menu!).
    - If no rules exist yet, show `"No triggers configured"` (passive `Text`) above the Quick Add presets.
  - Keep pure helper logic (`menuQuickAddPresets(existing:)`) tested in `Tests/`.

---

## Workstream 3: One-Click Copy Diagnostics

### 3.1 Structured Diagnostics Snapshot + "Copy Diagnostics" Button
- **Files:** `Sources/SessionDisplay.swift`, `Sources/AdvancedSettingsTab.swift`, `Tests/SessionDisplayTests.swift`
- **Pure helper (`SessionDisplay.swift`):**
  - `diagnosticsReport(appVersion:daemonReachability:sessions:telemetry:safetyConfig:recentStops:osVersion:now:) -> String`
  - Produces a clean, privacy-safe plain-text block ready to paste into a GitHub issue:
    - Keepy Uppy version & build
    - macOS version
    - Background service reachability & version
    - Active session count & wake modes (NO process names, NO paths, NO usernames, NO tokens, NO webhook URLs!)
    - Safety config summary (battery cutoff, thermal sensitivity, max duration, lid-closed stricter, auto-resume enabled)
    - Telemetry summary if available (power source, battery %, thermal level, lid closed)
    - Recent safety stop count & reasons (timestamps + reasons only, no session UUIDs if unnecessary — or just reason + relative age)
  - Note privacy guarantee in a comment and unit test that no personal paths/URLs/tokens ever enter the report.
- **UI (`Sources/AdvancedSettingsTab.swift`):**
  - Add a `"Copy Diagnostics"` button (switching briefly to `"Copied"` with checkmark) inside the Diagnostics section alongside the existing `log show` `CommandToCopy` box.
  - Keep `diagnosticsLogCommand` untouched so all existing `SessionDisplayTests` stay green.

---

## Verification & Release Plan

1. **Test suite:** Run `just test` — every existing test (1,321) plus all new unit tests must pass with 0 failures and 0 compiler warnings on modified files.
2. **Merge & ship `v0.2.1`:**
   - Merge `feat/ui-hig-polish` into `main` (fast-forward).
   - Bump `MARKETING_VERSION` in `project.yml` to `"0.2.1"` and `README.md` to `v0.2.1`.
   - Run `just notarize && just appcast v0.2.1` (notarizes + staples `.app` and `.dmg`, signs & verifies `appcast.xml`).
   - Commit `Cut 0.2.1`, tag `v0.2.1`, push `origin main v0.2.1`, publish GitHub Release `v0.2.1`.
   - Run `just cask v0.2.1`, push `../homebrew-tap`, and run `brew update && brew upgrade --cask --greedy keepy-uppy` on this Mac.
   - Verify `/Applications/Keepy Uppy.app` is `0.2.1`, stapled, running, and visually clean.
