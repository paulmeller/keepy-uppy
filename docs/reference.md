# Reference

Everything the [README](../README.md) summarises, in full: every command and
flag, all fourteen trigger conditions and how they differ, and what each row of the
menu means.

It is a separate page because a README's job is to get somebody running in two
minutes, and this is the part you come back to afterwards — with the caveats
intact, because the caveats are the useful half.

## The whole CLI

```sh
keepy-uppy on                                # until you say otherwise (see the backstop)
keepy-uppy on --for 2h
keepy-uppy on --until 17:00
keepy-uppy on --while-app com.apple.dt.Xcode # until Xcode quits
keepy-uppy on --while-process claude         # until the process exits
keepy-uppy on --while-display                # until the external screen is unplugged
keepy-uppy on --while-ac-power               # until the charger comes out
keepy-uppy on --while-battery-charged 100    # while on AC and at least 100% (or Is Charged); accepts 80-100
keepy-uppy on --while-cpu-busy 30            # until the CPU drops under 30% for 2 min
keepy-uppy on --while-volume Backup          # until that drive is ejected
keepy-uppy on --while-subnet 192.168.1.0/24  # until you leave that network
keepy-uppy on --while-vpn                    # until the tunnel drops
keepy-uppy on --while-usb 05ac:024f          # until that device is unplugged
keepy-uppy on --while-schedule 'weekdays 09:00-18:00'  # until the window closes
keepy-uppy on --while-ssh                    # until the last SSH login closes
keepy-uppy on --while-network-busy 500       # until traffic stays under 500 KB/s for 2 min
keepy-uppy on --while-disk-busy 5            # until disks stay under 5 MB/s for 2 min
keepy-uppy run -- make -j8                   # until that command finishes, see below
keepy-uppy off                               # stop yours
keepy-uppy off --all                         # stop everything
keepy-uppy mode --session <id>               # change a running session, see below
keepy-uppy status --json                     # {"keepingAwake": true}
keepy-uppy sessions
keepy-uppy integrate install                 # follow your AI coding agents, see below
```

Every `--while-…` session lasts exactly as long as the thing it names, and two
things are checked before one starts rather than left to end it a tick later.
`--while-ac-power` wants the charger actually in. `--while-battery-charged`
takes a whole percentage from 80 to 100 (use 80 if you have macOS Optimized
Battery Charging enabled) and requires AC power plus either that percentage or
IOKit reporting `Is Charged`. Every other `--while-…` wants
the per-user agent running, since a daemon with no login session can't see a
screen, a CPU, a volume, an address, a tunnel, a USB port, a login or a busy disk.

`--while-cpu-busy` takes a whole percentage from 1 to 99 and needs two solid
minutes below it before it gives up — a lull between test runs won't end your
session. `--while-subnet` takes an address or a block, and matches Ethernet as
happily as Wi-Fi, so docking doesn't end it. `--while-usb` takes the vendor and
product ID `system_profiler SPUSBDataType` prints. `--while-vpn` sees any VPN
macOS itself knows about — System Settings, Tailscale, Cloudflare WARP, a work
client — but not a `wg-quick` or bare `openvpn` tunnel, which macOS never
models as a VPN at all.

`--while-ssh` sees logins that open a terminal, from any account on this Mac.
**A command sent without one — `ssh mac make`, `scp`, `rsync`, `sftp` — leaves no
login record and isn't seen**; for a large copy use `--while-network-busy`, and
for a remote command use `keepy-uppy run`. `--while-network-busy` takes 10 to
1000000 KB/s and counts both directions across every interface except loopback
and VPN tunnels (whose traffic is already counted on the network underneath).
`--while-disk-busy` takes 1 to 10000 MB/s, reads and writes together, across
every attached disk. Both use decimal units, as Activity Monitor does, and both
need two solid minutes below the rate before they give up.

`on` also takes one flag saying *how* awake, and it combines with any of the
above:

```sh
keepy-uppy on --for 8h                       # lid can be shut (the default)
keepy-uppy on --for 8h --display-may-sleep   # lid open only
keepy-uppy on --for 8h --keep-display-awake  # lid open only, screen stays lit
```

**Only the default survives a lid close**, and that is the entire difference
between it and `--display-may-sleep`: both leave your screen free to go dark on
its usual idle timer. `--keep-display-awake` reads like the strongest of the
three and isn't — it adds a lit screen and gives up the closed lid just the
same. Neither name says so, which is why `on` says it on stderr the moment you
type one: a session in either mode does not keep this Mac awake with the lid
closed.

Sessions combine rather than compete, and the strongest request wins, so a
`--display-may-sleep` session running beside a default one doesn't make the Mac
unsafe to shut. The lid-closed guarantee lasts exactly as long as the last
default session does. `keepy-uppy sessions` prints every live session's mode,
and the menu bar tags the ones that aren't holding the lid.

Pick the default for a headless box or a docked laptop you'll shut; pick a flag
when the Mac is open in front of you and you'd rather it behaved normally in
every other respect. Settings → Display picks the mode for sessions you start
from the menu bar.

### Wrapping a command

```sh
keepy-uppy run -- make -j8
keepy-uppy run --notify -- ./render.sh --quality high
keepy-uppy run --display-may-sleep --keep-disks-awake -- rsync -a src/ /Volumes/Backup/
```

`run` starts the command, keeps this Mac awake while it runs, and lets go the
moment it exits. There is no polling involved, so it's exact where
`--while-process` is within a few seconds, and it can't match the wrong process.

**The `--` is required**, and everything after it is the command's own: it's
looked up on your `PATH` and its arguments are passed on untouched, with no
shell in between. For a pipeline or `&&`, run a shell:
`keepy-uppy run -- sh -c 'make && make install'`. The flags before it are the
ones `on` takes for *how* awake, and they mean the same things.

It's meant to disappear into a script. The command gets your terminal and your
stdin, and anything Keepy Uppy has to say goes to stderr. Ctrl-C reaches the
command as usual; a `kill` aimed at `keepy-uppy` is passed on to it. The exit
status is the command's own, or one of these:

| Status | Meaning |
|---|---|
| 128 + *n* | the command was killed by signal *n* |
| 127 | the command wasn't found |
| 126 | it was found but couldn't be started |
| 125 | Keepy Uppy couldn't start a session, **so the command was not run** |

That last one is deliberate. Finding out at the start costs you a retry; finding
out in the morning costs you the night.

Unlike `keepy-uppy on`, the session doesn't outlive the process that started it.
Kill `keepy-uppy` outright and the daemon ends the session as soon as your last
`keepy-uppy` connection closes — at once, unless another `run` of yours is still
going, in which case it ends with that one. The safety guards apply as they do
to everything else, and a guard that fires ends the session and not your
command.

`--notify` fires the script and webhook from Settings → Triggers → On Session
End when the command finishes, with two things an ordinary ending can't tell
you: `KEEPY_UPPY_EXIT_CODE` and `KEEPY_UPPY_DURATION_SECONDS` for the script,
`exitCode` and `durationSeconds` in the webhook's JSON. `KEEPY_UPPY_TOOL` is the
command's name. Without the flag the session is still announced like any other,
a few seconds later, with the exit code and duration left empty. [Alert
presets](#alerts-on-your-phone-or-in-a-chat) follow the same rule.

### AI coding agents

```sh
keepy-uppy integrate status                  # which tools are here, and which are set up
keepy-uppy integrate install --dry-run       # show the change without making it
keepy-uppy integrate install                 # every tool found, or name one with --tool
keepy-uppy integrate remove --tool codex
```

`--while-process claude` keeps this Mac awake for as long as Claude Code is
*open*, which includes all night at an empty prompt. The integration follows
what the agent is *doing*: awake, lid closed included, while it works, and free
to sleep about two minutes after it stops to wait for you. If you also have a
trigger for the same tool's process, that one still holds the Mac for as long as
the tool is open; remove it if you want only this.

It works by adding hooks to the tool's own settings file — the same thing as
**Settings → Triggers → Agent Integrations**, which has an Enable and a Remove
button for each:

| `--tool` | File | Working | Waiting | Over |
|---|---|---|---|---|
| `claude-code` | `~/.claude/settings.json` | `UserPromptSubmit`, `PreToolUse` | `Stop`, `Notification` (idle only) | `SessionEnd` |
| `codex` | `~/.codex/hooks.json` | `UserPromptSubmit`, `PreToolUse` | `Stop` | *(expires)* |
| `agy` | `~/.gemini/config/hooks.json` | `PreInvocation` | `Stop` | *(expires)* |

Your own hooks aren't touched, in either direction. An existing file is copied
to `<name>.keepy-uppy-backup-<date>` before every change, and one that isn't
plain JSON is left alone, with the reason. Key order is kept; the file is
re-indented. Codex may ask you to approve new hooks before it runs them.
`CLAUDE_CONFIG_DIR` and `CODEX_HOME` are honoured, but the app can't see
variables set in your shell, so use the command if you rely on either.

The hooks call this, and so can any other tool's:

```sh
keepy-uppy hook active --tool mytool --key "$ID"              # working: awake for 15m more
keepy-uppy hook active --tool mytool --key "$ID" --ttl 1h
keepy-uppy hook idle   --tool mytool --key "$ID" --grace 5m   # waiting: 2m unless you say
keepy-uppy hook end    --tool mytool --key "$ID" --notify     # over: stop now, and say so
```

`--key` tells one conversation from another. `--key @stdin` takes it from the
`session_id` in the JSON these tools pipe to their hooks. `--notify`, on `idle`
and `end`, fires your script and webhook at that moment; without it a session
that ends is announced like any other, a few seconds later. An [alert
preset](#alerts-on-your-phone-or-in-a-chat) that covers "waiting for you" is
sent on `idle` with or without the flag.

What is held is a lease, so a crashed agent can't keep this Mac awake: with
nobody renewing it, it's gone in 15 minutes. **The same is true of a single tool
call that runs for longer than that**, since nothing fires while it runs. For
those, start the long command with `keepy-uppy run`, or use a longer `--ttl`.
`keepy-uppy off` ends an agent's session like any other, and the agent's next
tool call starts a new one. A safety stop is different: hooks wait out the
cooldown, as triggers do.

### Changing your mind, without restarting the session

```sh
keepy-uppy sessions                                   # find the id
keepy-uppy mode --session <id>                        # lid can be shut
keepy-uppy mode --session <id> --display-may-sleep    # lid open only
keepy-uppy mode --session <id> --keep-disks-awake     # …and hold the disks
```

`mode` sets a **running** session's whole request, which matters because
stopping and starting one is not the same thing: a `--while-volume` session
restarted is a new session that won't end when the *original* drive goes, and a
timed one starts its clock again.

It takes exactly the flags `on` takes, and they mean exactly what they mean
there — including when you leave one out. `mode --session <id>` with no flags
sets the lid-closed mode and stops holding disks awake, because it sets the
whole request rather than editing the one axis you mentioned. That's the same
rule as `on` and it bites harder here, so `keepy-uppy mode` with no flags is
worth reading twice.

You can change sessions **you** started from a terminal; sessions started from
the menu bar are the menu bar's, exactly as with `off --session`. The menu has a
row of its own for this, on any of its sessions that gave up the closed lid.

If the background service on this Mac is older than this build, `mode` says so
and changes nothing. That happens when an update is waiting for your sessions to
end, so stop the session and start a fresh one; if `mode` still says it a minute
later, restart the Mac.

One more flag, on an axis of its own — it combines with any wake mode and any
`--while-…`:

```sh
keepy-uppy on --for 8h --keep-disks-awake    # …and keep attached disks spun up
```

It holds off macOS's spin-down timer for as long as the session runs, so an
external drive doesn't park itself in the middle of a backup. It's system-wide
rather than per-drive — there's no per-device version of it in the API at all —
and it can't overrule an enclosure that decides for itself when to spin down. A
disk already parked when the session starts stays parked. And if this Mac's
background service is older than the app — which it is after an update, until
your sessions end and it can reload — it drops the request rather than failing
it: the session runs, the disks don't stay awake, and the menu is where that's
owned up to.

**Network shares aren't covered, and can't be.** macOS offers nothing at any
layer that says "keep this SMB or AFP mount alive"; the only thing that works
is touching a file on the share every few minutes, which needs a Files and
Folders permission for a feature whose whole point is running while you're
away. So the flag means disks attached to this Mac, and nothing here pretends
otherwise.

The same switch sits under the mode picker on the Display tab, for the sessions
you start from the menu. A trigger ignores both of those and carries its own
answer, picked in the sheet that adds it — and the answer it starts with is the
one every trigger used to give unconditionally: keep this Mac awake with the lid
closed, and don't ask for disks. So a rule you saved before either axis existed
still does exactly what it always did.

**It can't stop your Mac asking for a password.** macOS only lets a
configuration profile change when the lock kicks in, and an app isn't allowed to
install one — the setting is yours to change in System Settings → Lock Screen.

`keepy-uppy on` sessions outlive the shell that started them. Menu-bar sessions end when
you quit the app. That's deliberate — one is for automation, the other is for
you.

## Or don't type anything at all

Settings → Triggers turns a condition into a standing rule, so the Mac starts
keeping itself awake without you remembering to ask. Fourteen conditions, and they
fall into two groups that behave differently — which is the thing worth knowing
before you write a rule.

**Nine start out holding a session open for exactly as long as the condition
lasts:** a process is running, a volume is mounted, this Mac is on a given
network, a VPN is connected, a USB device is attached, someone is connected over
SSH, the network is busy, the disks are busy, or the clock is inside a recurring
window you set — "weekdays, 09:00 to 18:00". Eject the drive, drop the tunnel or
unplug the dongle and the session goes with it, the same way `--while-…` does
from the command line.

The two busy ones start on a single five-second reading at or above the rate, so
one large web page can start a session that lasts a little over two minutes. Set
the rate above what you see while browsing.

**Smart Presets**, at the bottom of that pane, add the common ones in a click:
incoming SSH connections, large uploads and downloads (500 KB/s), disk backups
and builds (5 MB/s), and Xcode builds. Each makes an ordinary rule you can remove
like any other. The Xcode one watches `xcodebuild`, which builds started inside
the Xcode app don't use.

**Five start out as a starting gun:** an app launches, an app comes to the
front, an external display connects, power is connected, or the battery is
charged (on AC power, at least your chosen 80–100% threshold or reported fully
charged by macOS). The condition fires the session; the session then runs for
the duration you picked on the rule, and unplugging doesn't end it — unless you
switch the rule to "While it lasts".

Separately, **Settings → Safety & Guards → Battery** has an opt-in **"Resume
automatically when charged"** toggle (also configurable from 80% to 100%). When
enabled, if the low-battery guard stops your sessions, Keepy Uppy remembers them
and restores whichever ones are still valid (skipping expired deadlines or
inactive schedules) once plugged in and charged. Starting or stopping a session
manually cancels the pending resume, and if the Mac went to sleep after the
low-battery stop, Keepy Uppy checks as soon as the Mac wakes rather than
forcing scheduled wakeups.

Those are only where each rule *starts*. The Add sheet asks "Keep awake: while
it lasts, or for a set time?", so a volume rule can run for four hours and — new
here — a display, power or app-launch rule can hold the Mac awake until you
unplug, unplug, or quit. The defaults are what they are because of rules people
have already saved: a display rule somebody wrote last year means "start four
hours when I dock", and quietly turning it into "…and stop when I undock" would
change what their Mac does without them asking. Changing your own rule is a
different thing entirely.

The one condition that is *not* offered the choice is "an app comes to the
front", and that is deliberate rather than unfinished. Frontmost changes the
instant you glance at a browser window, so a session bound to it would end
because you looked away for ten seconds — worse than no session. The durable
version is "an app launches" with "while it lasts", which is exactly what the
sheet now offers.

The same sheet asks the other question a trigger could never answer for itself:
what it holds awake. A rule can pick any of the three wake modes and can hold
attached disks out of idle, instead of every trigger silently getting
lid-closed-and-no-disks. Leave both alone and that is still what you get.

**A rule that uses either of those two controls can't be read by an older Keepy
Uppy**, and that's worth knowing before you write one. Rules you leave alone are
stored exactly as they always were, so every build reads them — that's the
design, and it's what keeps a downgrade cheap. A rule that picks its own mode or
its own lifetime is stored differently, and what an older build does with it
depends on how old. Any build from `main` since the extra trigger conditions
arrived keeps it, hides it and counts it in the Triggers pane — *"1 trigger was
created by a newer version of Keepy Uppy … it has been kept"* — and hands it
straight back the moment you run the newer build again. **The download has none
of that machinery:** it shows no rules at all, and writes over them the next
time anything in that pane changes. That's already true of any rule using one of
the six conditions it never knew about, so it isn't a new hazard — but it's a
real one, and it's what a per-rule effect costs.

There's no Wi-Fi-network trigger and no Bluetooth-device one, and that's also a
decision. Each needs a privacy grant that a background agent with no window can
never obtain, and a refused grant doesn't produce an error — it produces a rule
that looks right and silently never fires. The network condition covers the
same "while I'm at the office" intent by address block instead, with no
permission at all, and it keeps working when you dock to Ethernet, which a
network name never could.

Which leaves something worth saying out loud: **nothing in Keepy Uppy needs a
privacy permission to work.** No Location, no Bluetooth, no Accessibility,
nothing to grant per-trigger — every trigger, every session and the whole
command line run without a single one. Exactly one optional feature asks for
anything: switching on a notification is what raises macOS's notification
prompt, at that moment and nowhere else, and saying no to it costs you the
notifications and nothing else. The one thing macOS asks you to approve to
*use* Keepy Uppy is still the pair of background Login Items, once, when you
enable it.

## The menu bar

It's the whole interface for most people, and it's where you watch what's
running — nothing here requires the terminal at all. The menu lists every live
session, and each row says where its session came from: you started it, one of
your own rules started it automatically, it came from a terminal, or it belongs
to another account on this Mac.

**A session your own rule started has a Stop button.** So does one you started
here. The daemon otherwise scopes every stop to the client that asked — that's
what stops one client ending another's work — and the one exception is this: the
app may end a session started by *your own* trigger rules, on this account. It
can't end one from `keepy-uppy on` (that's your terminal's, and `keepy-uppy off`
ends it), it can't end another account's anything, and it can't extend anything
it didn't start. Switching a rule off doesn't end a session it has already
started; stopping the session does.

**It can still show you a session it can't stop.** A `keepy-uppy on` session of
yours, and another account's sessions, are listed without a Stop button. End
your own with `keepy-uppy off`, or let the condition or the duration end them.

**One row changes a session instead of ending it.** A session of yours that gave
up the closed lid — the ones tagged "lid open only" — gets a second row that
switches it back, without restarting it. It only ever goes that way: switching
*to* the lid-closed mode can't cost you anything, and switching away from it by
a stray click can. `keepy-uppy mode` goes both ways, and it's also where to
change a session that's holding the screen on, since no single mode both holds
the screen and survives a shut lid.

**Your triggers are in there too.** The **Triggers** submenu lists every rule
with a tick beside the ones that are on; click one to switch it. Below them,
**Quick Add** has the smart presets you haven't added yet. Everything else about a
trigger is in Settings.

**The icon can count down.** Settings → Display → **Show countdown in menu bar**,
off by default, puts the time left beside it, to the minute. It only appears while
every running session has an end time: with an indefinite one running there's
nothing to count down to. The icon is faint while the app can't reach the
background service.

**It tells you what's about to happen by itself.** Three lines appear only while
they apply:

- `Battery 64% · ~2h 15m before 15% stop`, on battery with a session running.
  It's macOS's own estimate, scaled to the point where the battery guard steps
  in and rounded to a quarter of an hour until the last one. It's missing for the
  first few minutes after unplugging because macOS doesn't have one yet.
- `Paused for low battery — resumes at 100% on AC (82% now)`, while "Resume
  automatically when charged" has sessions of yours waiting. **Cancel
  Auto-Resume** beneath it drops them.
- `Triggers paused for 2m 40s (overheating cooldown)`, after a guard has stopped
  sessions and the cause has cleared. Triggers can't start anything until it
  runs out; you still can.

They come from the background service, so they don't appear until it's as new as
the app.

**It tells you how the last one went.** With nothing running, the menu shows a
receipt for your last session if it ran for five minutes or more: `Last: While
claude is running · 3h 42m · ended 02:14 · 68% battery`. Click it to dismiss it.
**Settings → Safety & Guards → Recent Sessions** keeps the last 50, with why each
ended and what it did to the battery, and a Clear button. It's stored on this Mac
only. The app does the recording, so a session that ends while it's quit is
missed, and a session with a condition that you end with `keepy-uppy off` is
listed as its condition ending, because from the app the two look the same.

**Two things guard against a Mac left awake in a bag.** Shut and on battery, a
Mac that goes from cool to throttling within three minutes is stopped there and
then, even on the Permissive setting, which otherwise waits for critical.
(Cautious and Balanced already stop a shut Mac at that point or sooner, and Never
stop still means never.) And **Play a sound when the lid closes on battery**, off
by default, plays one within a few seconds of shutting the lid on a session that
will keep running.

**Why sleep isn't left alone until the lid closes.** A lid-closed session turns
macOS's `SleepDisabled` setting on when it starts and holds it the whole time. It
would be tidier to wait for the lid to shut, but that doesn't work: the
background service looks at the lid every 5 seconds, and a Mac whose lid closes
without the setting already on goes to sleep in hardware before the next look.
So the setting has to be there first, and the guards above are what limit the
cost of that.

**Five notifications, all off until you turn one on.** Four are in Settings →
General: when nothing of yours is keeping this Mac awake any more, when a trigger
starts a session, when a safety guard stops your sessions, and when sessions that
low battery stopped start again after charging. The fifth, about a forgotten
session, is described below. The app is what announces them, so a session
that ends while it's quit ends without a word. Stopping a session yourself in
the menu is never announced — you were there — but stopping one with
`keepy-uppy off` in a terminal is, because from the app that looks exactly like
a session expiring.

**It can remind you about a session you forgot.** Settings → Safety & Guards →
**Remind me about a forgotten session** sends one notification when a session you
started to run indefinitely has sat through 4 hours of almost nothing: processor
under 5%, network under 50 KB/s and disk under 1 MB/s, checked once a minute. One
busy minute, or more than five minutes that nobody measured (this Mac slept, or
the app was quit), starts the 4 hours again. Each session is mentioned once and
**never stopped**, because a Mac waiting quietly for something looks exactly like
a forgotten one. Sessions with an end, sessions a trigger started and
`keepy-uppy run` are left out. To have long sessions ended for you, use the
session limit in the same pane.

**The safety one names the guard** — too hot, low battery, or the time limit —
and the same reason is kept in Settings → Safety & Guards. **A reason isn't
always available**, and you're told so rather than handed a guess: the daemon
remembers a stop for five minutes and no longer, a background service older than
the app can't be asked for one at all, and an ending no guard was behind has none
to give. In each of those you get the plain notice instead, if that one is switched on. A reason is matched to
the exact sessions that ended and never to whatever happened to end around the
same time, so a guard stopping one session while another expires on its own
clock is reported as neither.

**Two global keyboard shortcuts**, needing no permission of any kind: one
starts the session the menu's first row starts, the other stops the sessions
you started from the menu — only those, so a trigger's session and a
`keepy-uppy on` session keep running. That's deliberate, and it's narrower than
the menu: a trigger's session has its own Stop button up there, one at a time,
because a keystroke pressed inside another app shows you nothing and shouldn't
sweep away something you didn't name. macOS won't tell an app that another app
already owns a combination, so a shortcut that never fires is almost always one
that's already taken; pick another.

**It's in Shortcuts.** Three actions — keep awake for a chosen duration, stop
the sessions this app started, and ask whether anything is holding this Mac
awake — so a session can be a step in an Automation, a Focus filter or a
Shortcut you run from anywhere. They need no permission of any kind, and they
run as the app: a session a Shortcut starts appears in the menu with a Stop
button, and the stop shortcut ends it, exactly as if you had clicked the row.

**In-app updates (Sparkle 2).** The menu bar and **Settings → General → Updates**
check GitHub Releases for EdDSA-signed updates (`appcast.xml`) and prompt before
installing, so an update never silently terminates a live session. Automatic
checks can be toggled off there at any time. The list of updates is signed as well
as the download, and the download's signature is checked before it is unpacked. A
list or a download that fails is refused.

**The first launch walks you through setup.** If the background service isn't
running yet, a window opens with three steps: turn the service on, choose what to
set up (hooks for the coding assistants it finds, resuming after low battery,
safety-stop notifications), and where to find the menu. Nothing that isn't already
on is ticked for you. It opens once, and closing it counts as done; the same
choices are all in Settings.

**The background service updates itself, with no restart.** It looks for a newer
build once a minute and switches to it when nothing is keeping this Mac awake.
While a session is running it waits, and it also waits out a safety cooldown and
any session due to resume when the battery recovers. It checks the new build's
signature first and stays on the old one if that fails.

One exception: the copy being replaced is the one that has to know how to do
this, and 0.1.9 and earlier don't. After updating from one of those, restart
your Mac once (or run `keepy-uppy reset && keepy-uppy setup`).


## Alerts on your phone or in a chat

**Settings → Triggers → Alert Presets** sends a message through ntfy, Pushover,
Slack, Discord or Telegram. It's off until you switch it on, and you choose which
of these it covers:

- a session ends
- a coding assistant is waiting for you
- a safety guard is about to stop everything
- a safety guard stopped everything
- sessions start again after charging

| Service | What it needs |
|---|---|
| ntfy | A topic, and an access token if the topic is protected. Your own server works too |
| Pushover | Your user key and an application token |
| Slack | An incoming webhook address |
| Discord | A channel's webhook address |
| Telegram | A bot token and a chat ID |

Tokens, keys and webhook addresses go in your Keychain, not in the preferences
file. Everything is sent over HTTPS, except to an ntfy server on this Mac itself.
**Send Test Alert** says whether the service accepted it.

- **The service sees what the alert says**, which includes the name of the tool
  or process that finished. On ntfy.sh, anybody who knows an unprotected topic can
  read it, so choose a name nobody would guess.
- **The advance warning needs the lid open.** With it shut, a guard acts at once
  and there is nothing to warn about. If the guard was all that stood between this
  Mac and sleep, the alert saying so may not get out before it sleeps.
- The background agent does the sending, so this works with the app quit.

## Remote Cockpit

**Settings → CLI & Advanced → Remote Cockpit** serves a small web page from this
Mac, so you can look in from your phone: what's keeping it awake, its battery and
how hot it is. From there you can start a session, stop one, or let this Mac
sleep. It's off by default. Off means nothing is listening.

Choose where it can be reached:

- **This Mac only** listens on `127.0.0.1`.
- **Tailscale** listens on this Mac's Tailscale address and no other, so the
  rest of your Wi-Fi or office network can't reach it. Your phone needs Tailscale
  too.

Scan the QR code or copy the link. **Both contain the key**, so treat them like a
password; **Regenerate Token…** cuts off every device using the old
one.

What it can't do:

- **Wake a sleeping Mac.** Once this Mac is asleep the page stops answering.
- **Stop one session you started in the menu or a terminal.** Those are listed
  without a Stop button, because the background service lets each client stop only
  its own.
- **Let Mac Sleep Now** is the exception. It ends *every* session, another
  account's included, and drops any waiting to resume. A trigger whose condition
  still holds starts its session again within seconds.
- **Use a name.** Open it by address; a Tailscale machine name is refused, which
  is part of what stops another website from reaching it through your browser.

The page is plain HTTP. On Tailscale that travels inside Tailscale's own
encryption. Keepy Uppy recognises the address by its range (`100.64.0.0/10`) on a
VPN interface, so another VPN using that same range would look identical to it.
