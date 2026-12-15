#if os(iOS)
    import GameController
    import SwiftUI
    import UIKit

    /// The launcher in the iOS app: the macOS launcher's pages, a Downloads page for game data from an OpenMW
    /// content server, and Launch, which starts the engine in this process.
    struct IOSMainView: View {
        @ObservedObject var launcher: Launcher

        var body: some View {
            if launcher.isReady {
                IOSLauncherPages(launcher: launcher, dataFiles: launcher.dataFiles)
            } else {
                ProgressView()
            }
        }
    }

    private struct IOSLauncherPages: View {
        @ObservedObject var launcher: Launcher
        @ObservedObject var dataFiles: DataFilesModel

        var body: some View {
            GeometryReader { geometry in
                let lowerActions = usesLowerActions(in: geometry.size)
                NavigationStack {
                    pageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .navigationTitle(launcher.page.rawValue)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            if !lowerActions {
                                ToolbarItem(placement: .topBarLeading) { pagesMenu }
                                ToolbarItem(placement: .topBarTrailing) { playButton }
                            }
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if lowerActions {
                                HStack(spacing: 12) {
                                    pagesMenu.buttonStyle(.bordered)
                                    playButton
                                }
                                .controlSize(.large)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.horizontal)
                                .padding(.vertical, 8)
                                .background(.bar)
                            }
                        }
                }
            }
        }

        private func usesLowerActions(in size: CGSize) -> Bool {
            // The Duo's inner landscape display has room for a bottom bar without crowding the page.
            if #available(iOS 27.1, *) {
                return UIDevice.current.userInterfaceIdiom == .phone
                    && size.height >= 500 && size.width > size.height
            }
            return false
        }

        private var pagesMenu: some View {
            Menu {
                Picker("OpenMW", selection: $launcher.page) {
                    ForEach(Launcher.Page.allCases) { page in
                        Label(page.rawValue, systemImage: page.symbol).tag(page)
                    }
                }
                Button("Help", systemImage: "questionmark.circle") { launcher.help() }
            } label: {
                Label("Launcher Pages", systemImage: "line.3.horizontal")
            }
            .accessibilityLabel("Launcher Pages")
        }

        private var playButton: some View {
            Button { launcher.play() } label: {
                Label("Play", systemImage: "play.fill")
            }
            .accessibilityLabel("Launch OpenMW")
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(dataFiles.isNavMeshRunning)
        }

        @ViewBuilder
        private var pageContent: some View {
            switch launcher.page {
            case .downloads:
                DownloadsView().allowsHitTesting(!dataFiles.isNavMeshRunning)
            case .dataFiles:
                DataFilesView(model: dataFiles, content: dataFiles.content)
            case .settings:
                SettingsView(model: launcher.settings, dataFiles: dataFiles)
            #if OPENMW_USE_SAVESPACE
            case .cloudSaves:
                CloudSavesView()
            #endif
            }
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
        static var controllerObserver: NSObjectProtocol?

        /// The Menu (Start) button of a game controller launches the game, as Launch OpenMW does.
        static func watchControllers() {
            GCController.controllers().forEach(handleMenuButton)
            controllerObserver = NotificationCenter.default.addObserver(
                forName: .GCControllerDidConnect, object: nil, queue: .main
            ) { notification in
                if let controller = notification.object as? GCController {
                    handleMenuButton(controller)
                }
            }
        }

        private static func handleMenuButton(_ controller: GCController) {
            controller.extendedGamepad?.buttonMenu.pressedChangedHandler = { _, _, pressed in
                guard pressed else { return }
                DispatchQueue.main.async { current?.play() }
            }
        }

        /// Hands the controllers to SDL, which sets up its own handlers once the game starts.
        static func releaseControllers() {
            if let observer = controllerObserver {
                NotificationCenter.default.removeObserver(observer)
                controllerObserver = nil
            }
            for controller in GCController.controllers() {
                controller.extendedGamepad?.buttonMenu.pressedChangedHandler = nil
            }
        }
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
            guard let launcher = IOSLauncher.current, launcher.isReady, !launcher.dataFiles.isNavMeshRunning
            else { return }
            _ = launcher.writeSettings()
        }
        // Without game data, start where it can be downloaded.
        launcher.page = .downloads
        launcher.startGame = {
            // The engine loads its own configuration and settings in this process.
            Core.release()
            IOSLauncher.releaseControllers()
            IOSLauncher.current = nil
            if let observer = IOSLauncher.backgroundObserver {
                NotificationCenter.default.removeObserver(observer)
                IOSLauncher.backgroundObserver = nil
            }
            play()
        }
        IOSLauncher.watchControllers()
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
