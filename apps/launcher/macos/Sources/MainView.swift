import AppKit
import SwiftUI

/// Gives access to the NSWindow a view is in.
struct WindowAccessor: NSViewRepresentable {
    let configure: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = AccessorView()
        view.configure = configure
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let window = view.window {
            configure(window)
        }
    }

    private final class AccessorView: NSView {
        var configure: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                configure?(window)
            }
        }
    }
}

/// Converts between NSWindow frames and launcher.cfg's window geometry, which uses Qt's convention: the top left
/// corner of the frame measured from the top of the main screen, and the size of the content.
enum WindowGeometry {
    private static var mainScreenHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func frame(fromLauncher geometry: NSRect, in window: NSWindow) -> NSRect? {
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: geometry.size))
        frame.origin = NSPoint(x: geometry.minX, y: mainScreenHeight - geometry.minY - frame.height)
        // Ignore positions no screen shows anymore
        guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return nil }
        return frame
    }

    static func launcherGeometry(of window: NSWindow) -> NSRect {
        let frame = window.frame
        let content = window.contentRect(forFrameRect: frame)
        return NSRect(x: frame.minX, y: mainScreenHeight - frame.maxY, width: content.width, height: content.height)
    }
}

struct MainView: View {
    @ObservedObject var launcher: Launcher
    @State private var window: NSWindow?

    var body: some View {
        Group {
            if launcher.isReady {
                content
            } else {
                // While the installation wizard runs
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Waiting for the Installation Wizard to finish…")
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 820, minHeight: 600)
            }
        }
        .background(
            WindowAccessor { window in
                if self.window !== window {
                    DispatchQueue.main.async { attach(window) }
                }
            })
    }

    private var content: some View {
        NavigationSplitView {
            List(Launcher.Page.allCases, selection: pageSelection) { page in
                Label(page.rawValue, systemImage: page.symbol)
                    .help(page.help)
                    .tag(page)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    switch launcher.page {
                    case .dataFiles: DataFilesView(model: launcher.dataFiles, content: launcher.dataFiles.content)
                    case .mods: ModsView(model: launcher.mods)
                    case .display: DisplayView(model: launcher.display)
                    case .settings:
                        SettingsView(model: launcher.settings, dataFiles: launcher.dataFiles)
                    case .importer: ImportView(model: launcher.importer)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()

                Divider()

                HStack {
                    Text(launcher.versionText)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .help("Compiled on \(compileDate)")
                    Spacer()
                    Button("Help") { launcher.help() }
                    Button("Close") { window?.performClose(nil) }
                    Button("Launch OpenMW") { launcher.play() }
                        .keyboardShortcut(.defaultAction)
                        .frame(minWidth: 160)
                }
                .padding(12)
            }
        }
        .frame(minWidth: 820, minHeight: 600)
    }

    private var pageSelection: Binding<Launcher.Page?> {
        Binding(get: { launcher.page }, set: { if let page = $0 { launcher.page = page } })
    }

    private var compileDate: String {
        let executable = Bundle.main.executableURL?.path ?? ""
        let attributes = try? FileManager.default.attributesOfItem(atPath: executable)
        guard let date = attributes?[.modificationDate] as? Date else { return "" }
        return DateFormatter.localizedString(from: date, dateStyle: .long, timeStyle: .short)
    }

    private func attach(_ window: NSWindow) {
        self.window = window
        window.title = "OpenMW Launcher"
        // launcher.cfg keeps the window's frame, as for the Qt launcher, rather than the system's window
        // restoration.
        window.isRestorable = false
        window.setFrameAutosaveName("")
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [launcher] _ in
            launcher.saveOnExit()
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [launcher] notification in
                guard launcher.isReady, let window = notification.object as? NSWindow else { return }
                launcher.windowFrame = WindowGeometry.launcherGeometry(of: window)
            }
        }
        if let geometry = launcher.windowFrame, let frame = WindowGeometry.frame(fromLauncher: geometry, in: window) {
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        launcher.windowFrame = WindowGeometry.launcherGeometry(of: window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
