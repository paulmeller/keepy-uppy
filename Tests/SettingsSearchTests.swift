import XCTest
@testable import KeepyUppy

final class SettingsSearchTests: XCTestCase {
    func testABlankQueryFindsNothingRatherThanEverything() {
        XCTAssertTrue(searchSettings("").isEmpty)
        XCTAssertTrue(searchSettings("   ").isEmpty)
    }

    /// The whole reason `keywords` exists: people search for the problem, not
    /// for the label. None of these words appear in the title they must find.
    func testTheProblemFindsTheControlThatSolvesIt() {
        func tabFor(_ query: String) -> SettingsTab? { searchSettings(query).first?.tab }
        XCTAssertEqual(tabFor("hot"), .safety, "an overheating Mac")
        XCTAssertEqual(tabFor("throttle"), .safety)
        XCTAssertEqual(tabFor("clamshell"), .display, "lid-closed behaviour")
        XCTAssertEqual(tabFor("spin down"), .display, "external drives")
        XCTAssertEqual(tabFor("time left"), .display, "the menu bar countdown")
        XCTAssertEqual(tabFor("hotkey"), .advanced)
        XCTAssertEqual(tabFor("usr local bin"), .advanced)
        XCTAssertEqual(tabFor("weekdays"), .triggers, "the scheduled trigger")
        XCTAssertEqual(tabFor("ssh"), .triggers)
        XCTAssertEqual(tabFor("upload"), .triggers)
        XCTAssertEqual(tabFor("xcodebuild"), .triggers)
        XCTAssertEqual(tabFor("root"), .general, "why it wants a daemon")
        XCTAssertEqual(tabFor("backpack"), .safety)
        XCTAssertEqual(tabFor("history"), .safety)
        XCTAssertEqual(tabFor("sparkle"), .general, "in-app auto-updater")
        XCTAssertEqual(tabFor("auto-update"), .general)
    }

    func testMatchingIsCaseAndDiacriticInsensitiveAndOnSubstrings() {
        XCTAssertFalse(searchSettings("THERM").isEmpty)
        XCTAssertFalse(searchSettings("therm").isEmpty, "a half-typed word still matches")
        XCTAssertEqual(searchSettings("Battery").first?.tab, .safety)
    }

    /// A title match beats a keyword match, so typing an exact label puts that
    /// label first rather than burying it under something that merely mentions
    /// it.
    func testTitleMatchesSortAboveKeywordMatches() {
        let results = searchSettings("battery")
        XCTAssertEqual(results.first?.title, "Battery")
    }

    func testAQueryThatMatchesNothingReturnsNothing() {
        XCTAssertTrue(searchSettings("xyzzy").isEmpty)
    }

    func testNothingTypedIsNotTheSameAsNothingFound() {
        XCTAssertEqual(SettingsSearchState(query: ""), .inactive)
        XCTAssertEqual(SettingsSearchState(query: " \n "), .inactive)
        XCTAssertEqual(SettingsSearchState(query: "xyzzy"), .noResults(query: "xyzzy"))
        XCTAssertEqual(SettingsSearchState(query: "  xyzzy "), .noResults(query: "xyzzy"),
                       "the query is repeated back, so without the stray spaces")
        XCTAssertEqual(SettingsSearchState(query: " battery "), .results(searchSettings("battery")))
    }

    /// Rows are told apart by title, in the list and in its selection.
    func testEveryIndexEntryHasItsOwnTitle() {
        XCTAssertEqual(Set(settingsIndex.map(\.title)).count, settingsIndex.count)
    }

    func testOnlyTheClickedResultIsHighlightedAmongThoseSharingAPane() {
        let battery = SettingsIndexEntry(title: "Battery", tab: .safety, keywords: [])
        let chime = SettingsIndexEntry(title: "Chime", tab: .safety, keywords: [])
        let list = [battery, chime]
        XCTAssertEqual(selectedSearchResult(title: "Chime", in: list, showing: .safety), "Chime")
        XCTAssertNil(selectedSearchResult(title: nil, in: list, showing: .safety),
                     "being on the pane already is not having picked a row")
        XCTAssertNil(selectedSearchResult(title: "Chime", in: list, showing: .general),
                     "the back button has gone elsewhere")
        XCTAssertNil(selectedSearchResult(title: "Chime", in: [battery], showing: .safety),
                     "a narrower query no longer lists it")
    }

    /// Catches a whole tab dropping out of the index — the failure worth
    /// automating, since the index itself is hand-maintained and a missing
    /// *entry* is invisible while a missing *tab* means a pane nobody can find.
    func testEveryTabIsReachableFromSearch() {
        let covered = Set(settingsIndex.map(\.tab))
        XCTAssertEqual(covered, Set(SettingsTab.allCases),
                       "a tab has no searchable settings: \(Set(SettingsTab.allCases).subtracting(covered))")
    }

    func testEveryIndexEntryHasKeywordsAndATitle() {
        for entry in settingsIndex {
            XCTAssertFalse(entry.title.isEmpty)
            XCTAssertFalse(entry.keywords.isEmpty, "\(entry.title) can only be found by its own label")
        }
    }
}

final class MenuBarIconStyleTests: XCTestCase {
    /// **Every style must draw two different glyphs.** The menu bar's one job
    /// is to answer "is this Mac being held awake" without being clicked, and a
    /// style whose active and idle symbols matched would silently delete that
    /// answer for anyone who picked it.
    func testEveryStyleDistinguishesActiveFromIdle() {
        for style in MenuBarIconStyle.allCases {
            XCTAssertNotEqual(style.symbol(active: true), style.symbol(active: false),
                              "\(style) looks the same whether or not the Mac is awake")
            XCTAssertFalse(style.symbol(active: true).isEmpty)
            XCTAssertFalse(style.label.isEmpty)
        }
    }

    /// An unknown stored value falls back rather than drawing nothing — an
    /// unresolvable SF Symbol renders as an invisible menu bar item, which is
    /// indistinguishable from the app having crashed.
    func testAnUnknownStoredStyleFallsBack() {
        XCTAssertEqual(MenuBarIconStylePreference.style(rawValue: "hologram"),
                       MenuBarIconStylePreference.fallback)
        XCTAssertEqual(MenuBarIconStylePreference.style(rawValue: ""),
                       MenuBarIconStylePreference.fallback)
        XCTAssertEqual(MenuBarIconStylePreference.style(rawValue: "sun"), .sun)
    }

    func testTheDefaultIsStillTheBalloon() {
        XCTAssertEqual(MenuBarIconStylePreference.fallback, .balloon)
        XCTAssertEqual(MenuBarIconStylePreference.style(
            rawValue: MenuBarIconStylePreference.defaultRawValue), .balloon)
    }
}
