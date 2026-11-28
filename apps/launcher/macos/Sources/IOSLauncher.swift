#if os(iOS)
    import SwiftUI
    import UIKit

    /// The launcher in the iOS app: the macOS launcher's pages, a Downloads page for game data from an OpenMW
    /// content server, and Launch, which starts the engine in this process.
    struct IOSMainView: View {
        @ObservedObject var launcher: Launcher

        var body: some View {
            if launcher.isReady {
                NavigationSplitView {
                    List(Launcher.Page.allCases, selection: pageSelection) { page in
                        Label(page.rawValue, systemImage: page.symbol)
                            .tag(page)
                    }
                    .navigationTitle("OpenMW")
                } detail: {
                    VStack(spacing: 0) {
                        Group {
                            switch launcher.page {
                            case .downloads: DownloadsView()
                            case .dataFiles:
                                DataFilesView(model: launcher.dataFiles, content: launcher.dataFiles.content)
                            case .settings:
                                SettingsView(model: launcher.settings, dataFiles: launcher.dataFiles)
                                    .padding()
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider()

                        HStack {
                            Text(launcher.versionText)
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                            Spacer()
                            Button("Help") { launcher.help() }
                            Button("Launch OpenMW") { launcher.play() }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                        }
                        .padding(12)
                    }
                    .navigationTitle(launcher.page.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                }
            } else {
                ProgressView()
            }
        }

        private var pageSelection: Binding<Launcher.Page?> {
            Binding(get: { launcher.page }, set: { if let page = $0 { launcher.page = page } })
        }
    }

    /// The LAN content download screen from contentsetup.mm.
    private struct DownloadsView: UIViewControllerRepresentable {
        func makeUIViewController(context: Context) -> UIViewController {
            let controller = omw_ios_content_setup_create {
                // A download changed openmw.cfg: read it again, so that the pages show the new profile and Launch does
                // not write the previous one back.
                guard let launcher = IOSLauncher.current else { return }
                _ = launcher.reloadSettings()
                launcher.objectWillChange.send()
            }
            return Unmanaged<UIViewController>.fromOpaque(controller!).takeRetainedValue()
        }

        func updateUIViewController(_ controller: UIViewController, context: Context) {}
    }

    enum IOSLauncher {
        /// The launcher of the app's one scene, for the C callbacks, which have no context.
        static var current: Launcher?
        static var backgroundObserver: NSObjectProtocol?
    }

    @_cdecl("omw_ios_launcher_create")
    public func omwIosLauncherCreate(_ play: @escaping @convention(c) () -> Void) -> UnsafeMutableRawPointer {
        let launcher = Launcher()
        IOSLauncher.current = launcher
        // launcher.cfg and the configuration are written when the macOS launcher's window closes; an iOS app is not
        // closed, so write them whenever it leaves the foreground.
        IOSLauncher.backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            guard let launcher = IOSLauncher.current, launcher.isReady else { return }
            _ = launcher.writeSettings()
        }
        // Without game data, start where it can be downloaded.
        launcher.page = .downloads
        launcher.startGame = {
            // The engine loads its own configuration and settings in this process.
            Core.release()
            IOSLauncher.current = nil
            if let observer = IOSLauncher.backgroundObserver {
                NotificationCenter.default.removeObserver(observer)
                IOSLauncher.backgroundObserver = nil
            }
            play()
        }
        let controller = UIHostingController(rootView: IOSMainView(launcher: launcher))
        // Read the configuration, and show any error, once the controller is on screen.
        DispatchQueue.main.async {
            launcher.start()
            if launcher.isReady && launcher.gameSettings.hasMaster {
                launcher.page = .dataFiles
            }
        }
        return Unmanaged.passRetained(controller as UIViewController).toOpaque()
    }
#endif
