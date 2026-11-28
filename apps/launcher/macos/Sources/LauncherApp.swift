import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let launcher = Launcher()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Started from a shell rather than through Launch Services, the launcher would otherwise stay in the
        // background without a window.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read the configuration, and show any first run or error message boxes, before the window opens.
        launcher.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        launcher.saveOnExit()
    }
}

struct LauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("OpenMW Launcher", id: "main") {
            MainView(launcher: delegate.launcher)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .help) {
                Button("OpenMW Help") { delegate.launcher.help() }
            }
        }
    }
}
