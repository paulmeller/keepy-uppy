import SwiftUI

@main
struct KeepyUppyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(daemon: appDelegate.daemon,
                        notifier: appDelegate.notifier,
                        updater: appDelegate.updater)
        } label: {
            MenuBarIcon(daemon: appDelegate.daemon)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(hotKeys: appDelegate.hotKeys,
                         daemon: appDelegate.daemon,
                         updater: appDelegate.updater)
        }
    }
}
