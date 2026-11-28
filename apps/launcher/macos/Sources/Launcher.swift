import AppKit
import Foundation

/// Modal message boxes, as the Qt launcher shows them.
enum Dialog {
    static func show(_ title: String, _ message: String, style: NSAlert.Style = .critical) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Shows the buttons, the first one being the default, and returns the index of the one chosen.
    static func ask(_ title: String, _ message: String, buttons: [String], style: NSAlert.Style = .warning) -> Int {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}

/// Starts the other OpenMW executables, which sit next to the launcher's.
enum Executables {
    static func url(_ name: String) -> URL {
        Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// Starts an executable, reporting failures as ProcessInvoker does. Returns nil if it could not start.
    static func start(
        _ name: String, arguments: [String] = [], configure: (Process) -> Void = { _ in },
        terminated: ((Process) -> Void)? = nil
    ) -> Process? {
        let url = url(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            Dialog.show(
                "Error starting executable",
                "Could not find \(name)\n\nThe application is not found.\nPlease make sure OpenMW is installed correctly and try again."
            )
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            Dialog.show(
                "Error starting executable",
                "Could not start \(name)\n\nThe application is not executable.\nPlease make sure you have the right permissions and try again."
            )
            return nil
        }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.currentDirectoryURL = url.deletingLastPathComponent()
        configure(process)
        if let terminated {
            process.terminationHandler = { process in DispatchQueue.main.async { terminated(process) } }
        }
        do {
            try process.run()
        } catch {
            Dialog.show(
                "Error running executable",
                "Could not start \(name)\n\nAn error occurred while starting \(name).\n\n\(error.localizedDescription)")
            return nil
        }
        return process
    }
}

/// The launcher's state and the actions of its main window, as Launcher::MainDialog has them.
final class Launcher: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case dataFiles = "Data Files"
        case display = "Display"
        case settings = "Settings"
        case importer = "Import"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .dataFiles: return "doc.on.doc"
            case .display: return "display"
            case .settings: return "gearshape"
            case .importer: return "square.and.arrow.down"
            }
        }

        var help: String {
            switch self {
            case .dataFiles: return "Allows to setup data files and directories"
            case .display: return "Allows to change display settings"
            case .settings: return "Allows to tweak engine settings"
            case .importer: return "Allows to import data from original engine"
            }
        }
    }

    let gameSettings = GameSettings()
    let launcherSettings = LauncherSettings()

    @Published var page: Page = .dataFiles
    /// Whether the configuration is read and the pages can show; not while the installation wizard runs.
    @Published private(set) var isReady = false

    private(set) lazy var dataFiles = DataFilesModel(launcher: self)
    private(set) lazy var display = DisplayModel()
    private(set) lazy var settings = SettingsModel(launcher: self)
    private(set) lazy var importer = ImportModel(launcher: self)
    private var pagesCreated = false

    private var wizard: Process?
    /// The main window's frame, kept for launcher.cfg.
    var windowFrame: NSRect?

    var userConfigPath: String { Core.userConfigPath }

    // Startup

    /// Reads the configuration and decides whether to show the window, run the installation wizard or quit, as
    /// MainDialog::showFirstRunDialog does.
    func start() {
        do {
            try Core.initialize()
        } catch {
            Dialog.show("Error reading OpenMW configuration files", String(describing: error))
            return NSApp.terminate(nil)
        }

        guard setupLauncherSettings() else { return NSApp.terminate(nil) }

        // Dialog wizard and setup will fail if the config directory does not already exist
        guard createUserConfigDirectory() else { return NSApp.terminate(nil) }

        if launcherSettings.isFirstRun {
            let choice = Dialog.ask(
                "Welcome to OpenMW!",
                "It is recommended to run the Installation Wizard.\n\nThe Wizard will let you select an existing Morrowind installation, or install Morrowind for OpenMW to use.",
                buttons: ["Run Installation Wizard", "Skip"], style: .informational)
            if choice == 0 {
                if runWizard() {
                    return
                }
            } else if setup() {
                // Don't bother setting up absent game data.
                return isReady = true
            }
            return NSApp.terminate(nil)
        }

        guard setup(), setupGameData() else { return NSApp.terminate(nil) }
        isReady = true
    }

    private func createUserConfigDirectory() -> Bool {
        let path = userConfigPath
        if directoryExists(path) {
            return true
        }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return true
        } catch {
            Dialog.show(
                "Error creating OpenMW configuration directory",
                "Could not create directory \(path)\n\n\(error.localizedDescription)")
            return false
        }
    }

    var versionText: String {
        let revision = Core.commitHash
        let version = Core.version
        if !version.isEmpty && (revision.isEmpty || revision == Core.tagHash) {
            return "OpenMW \(version) release"
        }
        return "OpenMW development (\(revision.prefix(10)))"
    }

    private func setup() -> Bool {
        guard setupGameSettings() else { return false }

        launcherSettings.setContentList(from: gameSettings)

        guard setupGraphicsSettings() else { return false }

        // Now create the pages as they need the settings
        if !pagesCreated {
            pagesCreated = true
            dataFiles.loadSettings()
            settings.loadSettings()
            importer.loadSettings()
        }

        // Exit on display errors before the main window is shown
        guard display.loadSettings() else { return false }

        let window = launcherSettings.mainWindow
        if window.width > 0 && window.height > 0 {
            windowFrame = NSRect(
                x: window.posX, y: window.posY, width: window.width, height: window.height)
        }
        return true
    }

    func reloadSettings() -> Bool {
        guard setupLauncherSettings(), setupGameSettings() else { return false }
        launcherSettings.setContentList(from: gameSettings)
        guard setupGraphicsSettings() else { return false }
        importer.loadSettings()
        dataFiles.loadSettings()
        guard display.loadSettings() else { return false }
        settings.loadSettings()
        return true
    }

    private func readFile(_ path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return "" }
        guard let data = FileManager.default.contents(atPath: path) else {
            Dialog.show(
                "Error opening OpenMW configuration file",
                "Could not open \(path) for reading\n\nPlease make sure you have the right permissions and try again.")
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func setupLauncherSettings() -> Bool {
        launcherSettings.clear()
        let path = (userConfigPath as NSString).appendingPathComponent(LauncherSettings.fileName)
        guard FileManager.default.fileExists(atPath: path) else { return true }
        guard let text = readFile(path) else { return false }
        launcherSettings.readFile(text)
        return true
    }

    private func setupGameSettings() -> Bool {
        gameSettings.clear()

        // Load the user config file first, separately, so we can write it properly, uncontaminated
        let userPath = (userConfigPath as NSString).appendingPathComponent("openmw.cfg")
        guard let userText = readFile(userPath) else { return false }
        if FileManager.default.fileExists(atPath: userPath) {
            gameSettings.readUserFile(userText, context: (userPath as NSString).deletingLastPathComponent)
        }

        for directory in Core.activeConfigPaths {
            let path = (directory as NSString).appendingPathComponent("openmw.cfg")
            guard FileManager.default.fileExists(atPath: path) else { continue }
            guard let text = readFile(path) else { return false }
            gameSettings.readFile(text, context: (path as NSString).deletingLastPathComponent)
        }
        return true
    }

    /// Offers the installation wizard if no data directory holds content files.
    private func setupGameData() -> Bool {
        let foundData = gameSettings.dataDirectories.contains { ContentModel.containsDataFiles($0.value) }
        if !foundData {
            let choice = Dialog.ask(
                "Error detecting Morrowind installation",
                "Could not find the Data Files location\n\nThe directory containing the data files was not found.",
                buttons: ["Run Installation Wizard...", "Skip"])
            if choice == 0 {
                return runWizard()
            }
        }
        return true
    }

    private func setupGraphicsSettings() -> Bool {
        do {
            try Core.loadSettings()
            return true
        } catch {
            Dialog.show(
                "Error reading OpenMW configuration files",
                "The problem may be due to an incomplete installation of OpenMW.\nReinstalling OpenMW may resolve the problem.\n\n\(error)"
            )
            return false
        }
    }

    // Saving

    func writeSettings() -> Bool {
        // Now write all config files
        if let frame = windowFrame {
            launcherSettings.mainWindow = LauncherSettings.MainWindow(
                width: Int(frame.width), height: Int(frame.height), posX: Int(frame.minX), posY: Int(frame.minY))
        }
        launcherSettings.resetFirstRun()
        if pagesCreated {
            dataFiles.saveSettings()
            display.saveSettings()
            importer.saveSettings()
            settings.saveSettings()
        }

        guard createUserConfigDirectory() else { return false }

        // Game settings
        let configPath = (userConfigPath as NSString).appendingPathComponent("openmw.cfg")
        do {
            let existing = readFile(configPath) ?? ""
            if let text = try gameSettings.writeFileWithComments(
                existing: existing, directory: (configPath as NSString).deletingLastPathComponent)
            {
                // Written in place, so that a symbolic link stays one
                try text.write(toFile: configPath, atomically: false, encoding: .utf8)
            } else if !FileManager.default.fileExists(atPath: configPath) {
                try "".write(toFile: configPath, atomically: false, encoding: .utf8)
            }
        } catch {
            Dialog.show(
                "Error writing OpenMW configuration file",
                "Could not open or create \(configPath) for writing\n\nPlease make sure you have the right permissions and try again.\n\n\(error)"
            )
            return false
        }

        // Graphics settings
        do {
            try Core.saveSettings()
        } catch {
            let path = (userConfigPath as NSString).appendingPathComponent("settings.cfg")
            Dialog.show("Error writing user settings file", "Error writing settings.cfg\n\n\(path)\n\n\(error)")
            return false
        }

        // Launcher settings
        let launcherPath = (userConfigPath as NSString).appendingPathComponent(LauncherSettings.fileName)
        do {
            try launcherSettings.writeFile().write(toFile: launcherPath, atomically: false, encoding: .utf8)
        } catch {
            Dialog.show(
                "Error writing Launcher configuration file",
                "Could not open or create \(launcherPath) for writing\n\nPlease make sure you have the right permissions and try again."
            )
            return false
        }
        return true
    }

    /// Whether the settings were written for the launcher closing
    private var savedOnExit = false

    /// Writes the settings when the main window closes or the launcher quits, once.
    func saveOnExit() {
        guard isReady, !savedOnExit else { return }
        savedOnExit = true
        _ = writeSettings()
    }

    // Actions

    func play() {
        guard writeSettings() else {
            savedOnExit = true
            return NSApp.terminate(nil)
        }

        guard gameSettings.hasMaster else {
            return Dialog.show(
                "No game file selected",
                "You do not have a game file selected.\n\nOpenMW will not start without a game file selected.",
                style: .warning)
        }

        // The game keeps running after the launcher quits.
        if Executables.start("openmw") != nil {
            savedOnExit = true
            NSApp.terminate(nil)
        }
    }

    func help() {
        if let url = URL(string: Core.documentationURL) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Runs the installation wizard with the launcher hidden, and reloads the configuration it writes. Returns false
    /// if it could not start.
    @discardableResult
    func runWizard() -> Bool {
        if isReady {
            _ = writeSettings()
        }
        wizard = Executables.start(
            "openmw-wizard",
            terminated: { [weak self] process in
                self?.wizardFinished(process)
            })
        guard wizard != nil else { return false }
        isReady = false
        return true
    }

    private func wizardFinished(_ process: Process) {
        wizard = nil
        if process.terminationStatus != 0 || process.terminationReason == .uncaughtSignal {
            return NSApp.terminate(nil)
        }
        if !pagesCreated {
            guard setup() else { return NSApp.terminate(nil) }
        }
        if setupGameData() && reloadSettings() {
            isReady = true
        }
    }
}
