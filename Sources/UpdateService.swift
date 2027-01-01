import AppKit
import Combine
import Foundation
import Sparkle

/// Pure constants and copy for Sparkle in-app updates, kept separate from
/// `SPUStandardUpdaterController` so tests can verify the feed URL, plist
/// wiring, and user-facing copy without ever touching the network.
enum UpdateFeed {
    /// GitHub Releases latest-download URL for the signed Sparkle appcast.
    /// Each release uploads both `Keepy.Uppy.dmg` and `appcast.xml` together.
    static let appcastURL = "https://github.com/paulmeller/keepy-uppy/releases/latest/download/appcast.xml"

    static let checkForUpdatesMenuTitle = "Check for Updates…"
    static let automaticChecksTitle = "Check for updates automatically"

    /// Honest about both halves: what reaches the network (GitHub Releases,
    /// signed with EdDSA, never silently installing mid-session) and what an
    /// in-place app swap does not replace at once (the root daemon, which
    /// follows when idle — `DaemonReload`).
    ///
    /// The last sentence is for whoever reads this straight after updating from
    /// a daemon that predates `DaemonReload`, and can go once nobody does.
    static let updatesFootnote =
        "Checks GitHub Releases for signed updates and asks before installing, so an update never ends a running session unasked. The background service switches to the new version by itself once nothing is keeping this Mac awake, no restart needed. Updating from 0.1.9 or earlier is the exception: restart your Mac once afterwards."
}

/// Thin wrapper around Sparkle 2's `SPUStandardUpdaterController`.
///
/// **Never starts Sparkle's scheduler under `xcodebuild test`**
/// (`PreferencesSuite.isRunningTests`): unit tests are hosted inside the app
/// bundle, so an active updater would make live network requests or present
/// dialogs during `just test`.
@MainActor
final class UpdateService: ObservableObject {
    @Published private(set) var canCheckForUpdates: Bool
    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            guard controller.updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates else {
                return
            }
            controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private let controller: SPUStandardUpdaterController
    private var cancellables: Set<AnyCancellable> = []

    init(startingUpdater: Bool = !PreferencesSuite.isRunningTests) {
        let controller = SPUStandardUpdaterController(
            startingUpdater: startingUpdater,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.controller = controller
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates

        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                self?.canCheckForUpdates = value
            }
            .store(in: &cancellables)

        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.automaticallyChecksForUpdates != value else { return }
                self.automaticallyChecksForUpdates = value
            }
            .store(in: &cancellables)
    }

    func checkForUpdates() {
        // An LSUIElement menu-bar app is not frontmost when clicked from the
        // menu bar; activating ensures Sparkle's update sheet appears on top.
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }
}
