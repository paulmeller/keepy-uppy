import SwiftUI

/// The five tabs, as a value rather than five `.tabItem` calls in a row.
///
/// It exists because search has to be able to *name* a destination, and until
/// now the tabs were anonymous positions in a `TabView`. Being `CaseIterable`
/// is also what lets the index below be checked for completeness by a test
/// rather than by eye.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general, triggers, display, safety, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .triggers: return "Triggers"
        case .display: return "Display"
        case .safety: return "Safety & Guards"
        case .advanced: return "CLI & Advanced"
        }
    }

    /// The sentence under the pane's title in its header card.
    ///
    /// Says what the pane *decides*, not what it contains — a list of the
    /// controls below would be read twice by anyone who then reads the
    /// controls. Each one is scoped where the pane is scoped, because the
    /// commonest confusion in this app is which sessions a setting reaches:
    /// Display governs what the *menu* starts, Safety governs everything the
    /// daemon holds whoever asked for it.
    var paneDescription: String {
        switch self {
        case .general:
            return "How Keepy Uppy starts, which session the menu's first row starts, and whether you are told when one ends."
        case .triggers:
            return "Standing rules that start a session without you asking, and what runs when one finishes."
        case .display:
            return "What a session started from the menu holds awake: the lid, the screen, and attached disks."
        case .safety:
            return "When the background service ends a session no matter what asked for it — too hot, too low on battery, or running too long."
        case .advanced:
            return "The command line on your PATH, keyboard shortcuts, checking on this Mac from your phone, and what to quote in a bug report."
        }
    }

    /// The tile colour behind the glyph.
    ///
    /// System Settings draws every sidebar row's icon as a white symbol on a
    /// filled, rounded square, and that — far more than the typeface or the
    /// spacing — is what makes a sidebar read as a *settings* sidebar rather
    /// than a file list. Bare monochrome symbols are what this had, and they
    /// looked like a generic outline view sitting next to the real thing.
    ///
    /// The colours are picked to mean something rather than to decorate:
    /// Triggers is the yellow of something firing, Safety the red of something
    /// stopping, Display the blue macOS itself uses for screen settings, and
    /// the two that are "the app itself" are grey.
    var tint: Color {
        switch self {
        case .general: return .gray
        case .triggers: return .orange
        case .display: return .blue
        case .safety: return .red
        case .advanced: return Color(nsColor: .darkGray)
        }
    }

    /// Verified available at this project's 13.0 target, for the reason the tab
    /// bar's own comment gives: an unavailable SF Symbol renders as nothing at
    /// all, with no warning and no crash.
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .triggers: return "bolt"
        case .display: return "display"
        case .safety: return "exclamationmark.shield"
        case .advanced: return "terminal"
        }
    }
}

/// One findable setting: what it is called, where it lives, and the words
/// somebody might look for it under.
///
/// `keywords` is the whole point. People do not search for the label — they
/// search for the *problem*. "hot", "throttle" and "temperature" all have to
/// find a control actually labelled "Overheating", and "password" has to find
/// the honest answer that this app cannot change the lock screen, rather than
/// nothing at all.
struct SettingsIndexEntry: Equatable {
    let title: String
    let tab: SettingsTab
    let keywords: [String]
}

/// Everything the Settings window can be searched for.
///
/// Hand-maintained, and that is a known cost — a sixth control added without a
/// line here is a control search cannot find. It is a list of *labels*, not of
/// behaviour, so it cannot be derived from the types the way
/// `TriggerConditionKind.allCases` is; `testEveryTabIsReachableFromSearch`
/// catches a whole tab going missing, which is the failure worth automating.
let settingsIndex: [SettingsIndexEntry] = [
    .init(title: "Launch at login", tab: .general,
          keywords: ["startup", "login item", "boot", "start automatically"]),
    .init(title: "Updates", tab: .general,
          keywords: ["update", "auto-update", "sparkle", "upgrade", "new version", "check for updates"]),
    .init(title: "Background services", tab: .general,
          keywords: ["daemon", "agent", "enable", "root", "privileged", "helper", "install"]),
    .init(title: "Default session", tab: .general,
          keywords: ["duration", "how long", "indefinite", "hours", "menu default"]),
    .init(title: "Notifications", tab: .general,
          keywords: ["notify", "banner", "alert", "announce", "when a session ends"]),

    .init(title: "Triggers", tab: .triggers,
          keywords: ["rule", "automatic", "automation", "when", "condition", "battery", "charged", "fully charged"]),
    .init(title: "Schedule", tab: .triggers,
          keywords: ["time of day", "weekdays", "weekend", "recurring", "9 to 5", "office hours", "calendar"]),
    .init(title: smartPresetsTitle, tab: .triggers,
          keywords: ["preset", "ssh", "remote login", "upload", "download", "transfer",
                     "network activity", "disk activity", "xcodebuild", "xcode"]),
    .init(title: agentIntegrationsTitle, tab: .triggers,
          keywords: ["claude code", "codex", "antigravity", "agy", "ai", "coding assistant", "hooks", "integrate"]),
    .init(title: "On session end", tab: .triggers,
          keywords: ["script", "webhook", "hook", "post", "run a command", "finished"]),
    .init(title: alertPresetsTitle, tab: .triggers,
          keywords: ["ntfy", "pushover", "slack", "discord", "telegram", "phone", "push", "chat", "message"]),

    .init(title: "Wake mode", tab: .display,
          keywords: ["lid", "clamshell", "closed", "screen", "display sleep", "keep screen on"]),
    .init(title: keepDisksAwakeSettingsTitle, tab: .display,
          keywords: ["disk", "drive", "spin down", "external", "volume", "idle"]),
    .init(title: menuBarIconSettingsTitle, tab: .display,
          keywords: ["icon", "menu bar", "balloon", "appearance", "symbol", "status item"]),
    .init(title: showMenuBarCountdownTitle, tab: .display,
          keywords: ["timer", "time left", "remaining", "clock", "minutes", "status item"]),

    .init(title: "Overheating", tab: .safety,
          keywords: ["hot", "heat", "thermal", "temperature", "throttle", "fan"]),
    .init(title: "Battery", tab: .safety,
          keywords: ["power", "percent", "low battery", "cutoff", "charge", "charged", "fully charged", "resume", "auto-resume", "recharge", "optimized battery charging"]),
    .init(title: "Maximum length", tab: .safety,
          keywords: ["limit", "backstop", "too long", "forgot", "time limit", "session limit"]),
    .init(title: idleNudgeTitle, tab: .safety,
          keywords: ["idle", "forgotten", "nudge", "still running", "notification"]),
    .init(title: lidCloseChimeTitle, tab: .safety,
          keywords: ["chime", "beep", "backpack", "bag", "alert", "closed lid", "reminder"]),
    .init(title: recentSessionsTitle, tab: .safety,
          keywords: ["history", "log", "receipt", "last session", "overnight", "how long", "recent stops"]),

    .init(title: "Install command line tool", tab: .advanced,
          keywords: ["cli", "path", "terminal", "usr local bin", "symlink", "keepy-uppy command"]),
    .init(title: "Keyboard shortcuts", tab: .advanced,
          keywords: ["hot key", "hotkey", "shortcut", "keystroke", "binding"]),
    .init(title: remoteCockpitTitle, tab: .advanced,
          keywords: ["tailscale", "phone", "web page", "browser", "qr code", "token", "port", "remote control"]),
    .init(title: "Diagnostics", tab: .advanced,
          keywords: ["log", "version", "debug", "issue", "report a bug", "support",
                     "copy diagnostics"]),
]

/// Matches on the title first, then the keywords, and returns nothing for a
/// blank query.
///
/// Case- and diacritic-insensitive, and matched on *substrings* rather than
/// whole words: somebody typing "therm" has not finished the word yet, and a
/// search that waits for "thermal" is a search that looks broken while you use
/// it. Title matches sort above keyword matches so that typing an exact label
/// puts it first, which is the one ordering guarantee worth having.
func searchSettings(_ query: String, in index: [SettingsIndexEntry] = settingsIndex)
    -> [SettingsIndexEntry] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return [] }

    func contains(_ haystack: String) -> Bool {
        haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    let byTitle = index.filter { contains($0.title) }
    let byKeyword = index.filter { entry in
        !contains(entry.title) && entry.keywords.contains(where: contains)
    }
    return byTitle + byKeyword
}

/// What the sidebar shows for what is in the search field.
///
/// Three cases, because a list of results alone cannot tell "nothing typed" from
/// "nothing found", and showing all five panes for the second reads as a search
/// that matched everything.
enum SettingsSearchState: Equatable {
    case inactive
    case results([SettingsIndexEntry])
    case noResults(query: String)

    init(query: String, in index: [SettingsIndexEntry] = settingsIndex) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            self = .inactive
            return
        }
        let found = searchSettings(trimmed, in: index)
        self = found.isEmpty ? .noResults(query: trimmed) : .results(found)
    }
}

/// Which result row is highlighted: the one last clicked, for as long as it is
/// still listed and its pane is still the one showing.
///
/// Rows are identified by title, not by pane. Several results usually share a
/// pane, and a `List` whose rows share a selection value highlights all of them.
func selectedSearchResult(title: String?, in results: [SettingsIndexEntry],
                          showing tab: SettingsTab) -> String? {
    results.first { $0.title == title && $0.tab == tab }?.title
}
