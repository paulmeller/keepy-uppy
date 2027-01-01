# Keepy Uppy 10x Product & Engineering Plan

## Product Thesis

Keepy Uppy today is a remarkably solid **1x utility**: it keeps a Mac awake with the lid shut, enforces thermal/battery/duration safety guards, auto-resumes when charged, updates via Sparkle 2, asks for zero privacy permissions, and has 1,056 unit tests.

The **10x leap** is evolving Keepy Uppy from **"a manual keep-awake switch"** into **"an autonomous power & job co-pilot for unattended Mac work"** — one that:
1. **Knows when real work is happening** (and lets the Mac sleep the moment it stops — not 6 hours later because an idle terminal stayed open),
2. **Proves what it did and shows live headroom** (time remaining until battery cutoff, thermal trend, pending auto-resume, morning-after receipt),
3. **Closes the remote loop** (alerts your phone before a guard fires or when an agent finishes/blocks, and lets you extend or sleep your closed Mac remotely over Tailscale/LAN), and
4. **Eliminates every rough edge** (self-reloading root daemon on Sparkle updates, 30-second guided onboarding with auto-detected tools).

---

## Non-Negotiable Architectural Guardrails

Every phase below preserves Keepy Uppy's core design invariants:

- **Privilege boundary stays strict:** Root `KeepyUppyHelper` owns power state and safety guards only — never UI, never exec, never outbound network, never HTTP servers. Observers and local integrations live in `KeepyUppyAgent` / `keepy-uppy` / `Keepy Uppy.app`.
- **Zero privacy permissions:** No Accessibility, Location Services, Bluetooth, or Files & Folders grants required. Every new observer uses unprivileged POSIX/IOKit/mach APIs.
- **Pure reducers in `Shared/`:** All new state machines (telemetry math, session receipts, hook lease tracking, daemon reload gating, alert formatting) live as pure, clock-injected value types in `Shared/` or `Sources/` so `just test` covers them deterministically offline.
- **Tri-state safety (`ConditionReading`):** Every new observer returns `.present` / `.absent` / `.undetermined`. Failed reads never start or end sessions.
- **XPC & storage compatibility:** Every new `HelperProtocol` verb is gated by `DaemonCapability.Verb` with a matching `CURRENT_PROJECT_VERSION` bump; every new `Codable` field uses backwards-compatible `decodeIfPresent`.

```mermaid
flowchart LR
    subgraph Triggers["Phase 1: Active Work Awareness"]
        Run["keepy-uppy run -- cmd"]
        Hooks["1-Click Agent Hooks\n(Claude, Codex, agy, Cursor)"]
        Detectors["Zero-Perm Detectors\n(SSH, Net I/O, Disk I/O)"]
    end

    subgraph Core["Daemon & Agent Core"]
        Helper["KeepyUppyHelper (root)\nPower + Guards + Telemetry + Self-Reload"]
        Agent["KeepyUppyAgent (user)\nObservers + Hooks + Alerts + Optional Cockpit"]
    end

    subgraph Surfaces["Phases 2–4: Visibility & Control"]
        Menu["Menu Bar + Receipt\nHeadroom, Pending Resume, Timeline"]
        Alerts["Phone Alerts\nntfy, Pushover, Slack, Discord"]
        Remote["Tailscale/LAN Cockpit\nStatus, Extend, Sleep Now"]
    end

    Run --> Helper
    Hooks --> Helper
    Detectors --> Agent --> Helper
    Helper --> Menu
    Agent --> Alerts
    Agent --> Remote
```

---

## Phase 1: Active Work Awareness (Highest Daily ROI)

**Problem solved:** Today `--while-process claude` keeps a Mac awake even when Claude Code sits idle at a prompt for hours, and new users get zero automation until they manually build rules.

### 1A. `keepy-uppy run` — Command Wrapper Mode
A `caffeinate`-style wrapper with lid-closed support, safety guards, zero polling lag, and completion metadata.

- **CLI surface (`Shared/CLICommand.swift`, `CLI/main.swift`):**
  - `keepy-uppy run [--display-may-sleep | --keep-display-awake] [--keep-disks-awake] [--notify] -- <command> [args...]`
  - Starts a **`.clientBound`** session (so even `SIGKILL` on the wrapper immediately releases the session via daemon disconnect!).
  - Spawns `<command>`, inherits stdio/TTY, forwards `SIGINT`/`SIGTERM`/`SIGHUP` to the child process group, waits for exit, stops the session immediately (0ms latency), optionally fires the configured completion action with `exitCode` + `durationSeconds`, and exits with the child's exact exit code.
- **Files:** `Shared/CLICommand.swift`, `CLI/main.swift`, `Shared/SessionCompletion.swift` (add optional `exitCode: Int?`, `durationSeconds: Double?`), `Tests/CLICommandTests.swift`, `docs/reference.md`.

### 1B. Lease-Backed AI Coding Agent Hooks + 1-Click Installer
Distinguish **"agent is actively thinking/running tools"** from **"agent REPL is open and idle"**.

- **Hook CLI (`keepy-uppy hook`):**
  - `keepy-uppy hook active --tool claude-code --key <session-id> [--ttl 15m]`
    - Starts or renews a `.lease` session keyed by `(tool, key)` (stored in `~/Library/Caches/KeepyUppy/hook-leases.json` with atomic write + flock).
    - Keeps the Mac awake while the agent is actively executing tools or streaming; if the agent crashes, the 15m lease expires automatically.
  - `keepy-uppy hook idle --tool claude-code --key <session-id> [--grace 2m]`
    - Shortens the lease to `now + grace` (so rapid follow-up prompts don't flap sleep, while finished work lets the Mac sleep 2 minutes later) and optionally fires a `"waiting"` notification.
  - `keepy-uppy hook end --tool claude-code --key <session-id>`
    - Ends the session immediately and triggers `finished` completion hooks.
- **1-Click Integration Installer (`Sources/IntegrationsSettingsTab.swift` or section in Triggers, plus `keepy-uppy integrate`):**
  - Pure JSON patcher (`Shared/AgentHookInstaller.swift`) with **dry-run diff preview**, **timestamped backup**, and **clean uninstall** (idempotent, never clobbers existing user hooks).
  - Supported tools:
    - **Claude Code** (`~/.claude/settings.json`: `UserPromptSubmit` + `PreToolUse` → `hook active`, `Stop` / `Notification` → `hook idle`, `SessionEnd` → `hook end`)
    - **Codex CLI** (`~/.codex/hooks.json`)
    - **Antigravity (`agy`)**, **Cursor CLI**, **Pi**
  - Auto-detects which tools exist on `$PATH` and shows green/grey status badges + 1-click **Enable / Remove** buttons.

### 1C. Built-in Unattended Activity Detectors (Zero Privacy Permissions)
Three high-signal detectors that work with no TCC grants:

| Condition | SessionKind / CLI Flag | Underlying API (Unprivileged) | Debounce |
|---|---|---|---|
| **Incoming SSH session** | `.whileSSHActive` / `--while-ssh` | Active `USER_PROCESS` entries with non-empty `ut_host` via `getutxent()` / `utmpx` | 2 ticks (10s) |
| **Network transfer active** | `.whileNetworkBusy(minKBps:)` / `--while-network-busy <KB/s>` | Stateful delta over `getifaddrs` `if_data.ifi_ibytes + ifi_obytes` (excluding `IFF_LOOPBACK`), mirroring `SystemCPUBusyObserver` | 120s quiet window |
| **Disk I/O active** | `.whileDiskBusy(minMBps:)` / `--while-disk-busy <MB/s>` | Stateful delta over `IOBlockStorageDriver` `Statistics` (`Bytes (Read)` + `Bytes (Write)`) | 120s quiet window |

- **Curated Smart Presets** in Settings → Triggers ("Incoming SSH connections", "Uploads & downloads (>500 KB/s)", "Disk backups & builds (>5 MB/s)", "Xcode / Docker builds") — 1-click add instead of filling out fields from scratch.

---

## Phase 2: Live Telemetry, Pending State & Morning-After Proof

**Problem solved:** Users can't see how much battery/thermal headroom remains, whether auto-resume is queued, or proof that Keepy Uppy worked and put the Mac back to sleep cleanly overnight.

### 2A. Live Daemon Telemetry (`Shared/DaemonTelemetry.swift` + XPC)
- New pure `DaemonTelemetry: Codable, Equatable` returned by a new `HelperProtocol.telemetrySnapshot(reply:)` verb (gated by `DaemonCapability.Verb.telemetrySnapshot`, bumped build number):
  - `batteryPercentage: Int?`, `powerSource: PowerSource`, `isCharged: Bool`, `estimatedMinutesUntilBatteryCutoff: Int?` (derived from `IOPSGetTimeRemainingEstimate()` scaled by `(current - effectiveCutoff) / current`, pure & testable!)
  - `thermalLevel: ThermalLevel`, `thermalTrend: ThermalTrend` (`.cooling`, `.steady`, `.rising`), `lidClosed: Bool`
  - `triggersSuppressedUntil: Date?`, `suppressionReason: SafetyReason?`
  - `pendingResumeCount: Int`, `pendingResumeThreshold: Int?`
- Add `HelperProtocol.cancelPendingResume(reply:)` (gated by `DaemonCapability.Verb`) so the user can explicitly cancel a queued low-battery auto-resume from the menu bar with one click.

### 2B. Glanceable Menu Bar Enhancements (`Sources/MenuContent.swift`, `Sources/SessionDisplay.swift`)
Keep the native menu compact — only show lines that carry live actionable signal:
- While on battery with a live session:
  - `Battery 64% · ~2h 15m before 15% guard`
- While low-battery auto-resume is queued:
  - `Paused for low battery — resumes at 100% on AC (82% now)`
  - `Cancel Auto-Resume` button
- While in safety cooldown:
  - `Triggers paused for 2m 40s (overheating cooldown)`

### 2C. Morning-After Session Receipt & Activity History (`Shared/SessionHistoryLog.swift`)
- Pure bounded ring buffer (last 50 ended sessions, stored locally in `PreferencesSuite` — never leaves the Mac) maintained by the app/agent from daemon snapshots + `recentSafetyStops` + battery readings:
  - Fields: `kind`, `origin`, `startedAt`, `endedAt`, `endCause` (`.manual`, `.expired`, `.conditionEnded`, `.safetyStop(SafetyReason)`), `startBatteryPct`, `endBatteryPct`, `peakThermal`.
- **Menu bar receipt** (shown when idle and last session was ≥ 5 minutes):
  - `Last: claude · 3h 42m · ended 02:14 · 68% battery` (clickable to dismiss or open Activity).
- **Settings → Safety & Guards (or Activity section):** compact timeline of recent runs with duration, end cause, and battery delta.

### 2D. Backpack Protection
- **Lid-close confirmation chime / notification** (opt-in in Settings → Safety & Guards): plays a distinct subtle sound or posts a banner when `AppleClamshellState` transitions `false → true` while a `.clamshell` session is live on battery — preventing accidental "forgot it was on and put it in my backpack" moments.
- **Thermal-trend escalation:** Track rolling thermal readings over the last 3 minutes in `SafetyEngine`; if lid is closed on battery and temperature climbs monotonically (`nominal → fair → serious`), skip grace immediately and record the escalation in `SafetyStopLog`.

---

## Phase 3: Invisible Updates, Self-Reloading Daemon & 30-Second Onboarding

**Problem solved:** Replacing `/Applications/Keepy Uppy.app` via Sparkle leaves root `KeepyUppyHelper` running the old build until reboot or manual `reset && setup`. New users also face a blank Triggers screen on first launch.

### 3A. Self-Reloading Root Daemon on Upgrade
Eliminate client/daemon version skew permanently:
- **On-disk version check (`Helper/DaemonRuntime.swift`):**
  - Every 60s (or on a new `HelperProtocol.reloadIfUpdated(reply:)` verb called by the app on launch when `DaemonCapability` detects an older daemon):
  - Read `CFBundleVersion` from `bundlePath/Contents/Info.plist` directly off disk (not cached `Bundle.main`).
  - Verify the on-disk helper binary satisfies `SigningRequirement.helperRequirement` via `SecStaticCodeCheckValidity` before trusting it (fail-closed: never reload into an unsigned or tampered binary).
  - When `onDiskBuild > runningBuild` **and** `sessions.sessions.isEmpty`:
    1. Force `PowerControl.setSleepDisabled(false)` and release all assertions.
    2. Log `"Newer signed build detected on disk; exiting cleanly for launchd respawn"` and `exit(0)`.
    3. Because `KeepyUppyHelper` is a Mach-service `LaunchDaemon`, the next XPC poll (~3s) automatically respawns the new binary!
  - If sessions ARE live when an update lands: defer exit until the last session ends (and show `"Background service will update once current sessions finish"` in Diagnostics).
- **Result:** Sparkle 2 updates upgrade both the app AND the root daemon seamlessly in 1 click, with zero reboot!

### 3B. Signed Appcast Hardening & Cask Polish
- Mirror `inbound-monorepo`'s signed-feed hardening in `justfile` / `Resources/Info.plist`:
  - Add `SURequireSignedFeed` (`true`) to `Resources/Info.plist` and have `just appcast` sign `appcast.xml` itself with `sign_update`, plus run a pure `verify-ed25519.swift` check before uploading to GitHub Releases.
- In `../homebrew-tap/Casks/keepy-uppy.rb`:
  - Add `auto_updates true` so `brew upgrade` cooperates with Sparkle.
  - Migrate deprecated `postflight` → `postflight_steps` to eliminate the Homebrew warning.

### 3C. 30-Second Guided First-Run Onboarding (`Sources/OnboardingWindow.swift`)
- Shown once when `OnboardingService.state != .running` (never during `PreferencesSuite.isRunningTests`):
  - **Step 1 — Background Service:** Plain explanation of the root helper boundary + 1-click **Enable Keepy Uppy**.
  - **Step 2 — Smart Setup:** Scans installed tools (`claude`, `codex`, `agy`, `cursor`, `Xcode`, `Tailscale`) and lets the user tick what they want on (e.g. *"Keep awake while Claude Code works"*, *"Resume automatically when charged"*, *"Notify when a safety guard stops sessions"*).
  - **Step 3 — Done:** Shows where the balloon lives in the menu bar and closes cleanly.

---

## Phase 4: Remote Loop & First-Class Alerts (Phone Control Over Your Closed Mac)

**Problem solved:** The whole reason to shut the lid and walk away is remote/unattended work, yet today Keepy Uppy is blind and one-way once you step away from the keyboard.

### 4A. First-Class Alert Presets (`Shared/AlertPresets.swift`, `Agent/SessionCompletionNotifier.swift`)
Keep raw script + webhook, and add built-in zero-boilerplate presets with credentials stored in macOS Keychain (never in `UserDefaults`):
- **ntfy** (topic + optional bearer token; supports priority levels & tags so low-battery warnings buzz louder than normal finishes)
- **Pushover** (user key + app token)
- **Slack / Discord / Telegram** (proper rich message formatting instead of raw JSON blobs)
- **New alert events:**
  - Session finished (with duration & exit code if from `keepy-uppy run`)
  - Agent waiting for input (`keepy-uppy hook idle --notify`)
  - Safety guard warning (sent *during* grace period so you know before it stops!) & safety stop
  - Auto-resumed after battery charged

### 4B. Optional Local / Tailscale Remote Cockpit (`Agent/RemoteCockpitServer.swift`)
- **Opt-in, off by default** (configured in Settings → CLI & Advanced → Remote Control).
- Runs inside the **unprivileged `KeepyUppyAgent`** (never in the root daemon!), talking to `KeepyUppyHelper` over the existing XPC boundary.
- **Security by construction:**
  - Binds ONLY to `127.0.0.1` or the Mac's Tailscale `100.64.0.0/10` address (refuses `0.0.0.0` unless explicitly overridden with a warning).
  - Authenticated by a 256-bit random bearer token stored in Keychain, paired to your phone via a one-tap QR code in Settings.
  - Rate-limited, strict CORS/Host header validation (no DNS rebinding), TLS or Tailscale WireGuard encryption.
- **Tiny embedded mobile web UI + JSON API:**
  - Live card: keeping awake status, active sessions, battery %, time-to-cutoff, thermal state, pending auto-resume.
  - Controls: **Start (1h / 4h / Indefinite)**, **Extend +1h**, **Stop Session**, **Let Mac Sleep Now**.
  - Zero cloud server, zero accounts, works from anywhere over Tailscale.

---

## Phase 5: Smarter Power & Battery Intelligence

- **Dynamic Open-Lid Efficiency:** Optional setting *"Only disable lid-sleep while lid is closed or starting a clamshell job"* — keeps `.system` assertions while you're actively working with the lid open, reducing persistent `SleepDisabled` writes.
- **Auto-Resume Notification:** Optional notification when `LowBatteryResumeQueue` restores sessions (*"Battery reached 100% — resumed your session"*).
- **Forgotten-Session Nudge:** If a manual `.indefinite` session has been running >4h with zero CPU/network/agent activity, surface a gentle notification (*"Keepy Uppy has been keeping this Mac awake for 4h with no activity — still need it?"*).

---

## Execution Roadmap & Milestones

| Phase | Deliverables | Key Files | Est. Effort | Impact |
|---|---|---|---|---|
| **1A** | `keepy-uppy run` wrapper + exit code/duration in completion events | `Shared/CLICommand.swift`, `CLI/main.swift`, `Shared/SessionCompletion.swift` | 1–2 days | Immediate CLI & scripting power |
| **1B** | `keepy-uppy hook` lease manager + 1-click Claude/Codex/agy/Cursor installer | `Shared/AgentHookInstaller.swift`, `CLI/main.swift`, `Sources/TriggersSettingsTab.swift` | 2–3 days | Solves idle-REPL problem; flagship AI-agent story |
| **1C** | SSH, Network I/O, and Disk I/O observers + Smart Presets | `Agent/ConditionObservers.swift`, `Shared/TriggerRule.swift`, `Shared/Session.swift` | 2–3 days | Zero-config unattended wake |
| **2A–2B** | `DaemonTelemetry` XPC verb + menu bar headroom & pending-resume row | `Shared/DaemonTelemetry.swift`, `Helper/DaemonRuntime.swift`, `Sources/MenuContent.swift` | 2 days | Makes guards & auto-resume visible |
| **2C–2D** | Morning-after session receipt + Backpack Protection (lid chime + thermal trend) | `Shared/SessionHistoryLog.swift`, `Shared/SafetyEngine.swift`, `Sources/SafetySettingsTab.swift` | 2–3 days | Massive user trust |
| **3A–3C** | Self-reloading daemon + signed appcast verification + 3-step onboarding | `Helper/DaemonRuntime.swift`, `justfile`, `Sources/OnboardingWindow.swift` | 2–3 days | Eliminates upgrade & first-run friction |
| **4A** | First-class ntfy / Pushover / Slack / Discord / Telegram alerts | `Shared/AlertPresets.swift`, `Agent/SessionCompletionNotifier.swift` | 2 days | Zero-boilerplate phone alerts |
| **4B** | Optional Tailscale/LAN mobile cockpit (Agent-hosted, token + QR) | `Agent/RemoteCockpitServer.swift`, `Sources/AdvancedSettingsTab.swift` | 3–4 days | True remote Mac control |
| **5** | Dynamic lid efficiency, auto-resume alert, forgotten-session nudge | `Shared/SafetyEngine.swift`, `Sources/SessionNotifications.swift` | 1–2 days | Polish & battery savings |

### Recommended Build Order
1. **Release `v0.1.9` first** (finish the paused `sign_update` Keychain prompt → publish GitHub Release + `appcast.xml` + `homebrew-tap`).
2. **Ship `v0.2.0` (Phases 1A + 1B + 3A):** `keepy-uppy run`, 1-click AI agent hook installer, and self-reloading root daemon (so every subsequent Sparkle update upgrades the daemon seamlessly).
3. **Ship `v0.3.0` (Phases 1C + 2):** SSH / Network / Disk activity detectors, live menu-bar telemetry & pending-resume controls, morning-after receipt, and Backpack Protection.
4. **Ship `v0.4.0` (Phases 3C + 4 + 5):** Guided onboarding, first-class mobile alerts (ntfy/Pushover/Slack), Tailscale remote cockpit, and battery intelligence.

---

## Verification Strategy (Applied to Every Phase)

- **Automated (`just test`):** Every new reducer, parser, JSON hook patcher, telemetry calculation, observer tri-state failure path, and `DaemonCapability` gate gets unit tests — keeping offline, zero-dialog test isolation intact.
- **Signing & packaging (`just install-local` / `just notarize`):** Verify `codesign --verify --deep --strict`, `SigningRequirement` match (`2F2JR84D4V`), and Sparkle EdDSA feed+DMG verification before every release.
- **Hardware checklist (`docs/manual-test-checklist.md`):** Append real-machine checks for every user-visible behavior (actual `pmset -g assertions`, real Claude Code hook cycle, real lid-closed thermal/chime test, real Sparkle in-place app+daemon self-reload).
