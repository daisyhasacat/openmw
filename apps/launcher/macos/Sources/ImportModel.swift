import AppKit
import Foundation

/// The import page: the installation wizard and the Morrowind.ini importer, as Launcher::ImportPage handles them.
final class ImportModel: ObservableObject {
    private unowned let launcher: Launcher

    @Published private(set) var iniPaths: [String] = []
    @Published var iniPath = ""
    @Published var importContentSetup = true
    @Published var importFonts = true
    @Published private(set) var isImporting = false
    /// Whether the last import finished; the progress bar shows it as complete.
    @Published private(set) var importFinished = false
    private var importer: Process?

    init(launcher: Launcher) {
        self.launcher = launcher
    }

    var canImport: Bool { !iniPath.isEmpty && !isImporting }

    func loadSettings() {
        importContentSetup = launcher.launcherSettings.importContentSetup
        importFonts = launcher.launcherSettings.importFontSetup

        // Detect Morrowind configuration files next to the data directories
        var paths: [String] = []
        for directory in launcher.gameSettings.dataDirectories {
            guard let path = canonicalPath(directory.value) else { continue }
            var ini = (path as NSString).appendingPathComponent("Morrowind.ini")
            if !FileManager.default.fileExists(atPath: ini) {
                let parent = (path as NSString).deletingLastPathComponent
                if parent == path {
                    continue
                }
                ini = (parent as NSString).appendingPathComponent("Morrowind.ini")
                if !FileManager.default.fileExists(atPath: ini) {
                    continue
                }
            }
            if !paths.contains(ini) {
                paths.append(ini)
            }
        }
        for path in iniPaths where !paths.contains(path) {
            paths.append(path)
        }
        iniPaths = paths
        if !paths.contains(iniPath) {
            iniPath = paths.first ?? ""
        }
    }

    func saveSettings() {
        launcher.launcherSettings.importContentSetup = importContentSetup
        launcher.launcherSettings.importFontSetup = importFonts
    }

    func browse() {
        let panel = NSOpenPanel()
        panel.title = "Select configuration file"
        panel.allowedContentTypes = [.init(filenameExtension: "ini") ?? .plainText]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url,
            FileManager.default.isReadableFile(atPath: url.path)
        else { return }
        if !iniPaths.contains(url.path) {
            iniPaths.append(url.path)
        }
        iniPath = url.path
    }

    func runWizard() {
        launcher.runWizard()
    }

    func runImporter() {
        _ = launcher.writeSettings()

        // Create the file if it doesn't already exist, else the importer will fail
        let configPath = (launcher.userConfigPath as NSString).appendingPathComponent("openmw.cfg")
        if !FileManager.default.fileExists(atPath: configPath)
            && !FileManager.default.createFile(atPath: configPath, contents: nil)
        {
            return Dialog.show(
                "Error writing OpenMW configuration file",
                "Could not open or create \(configPath) for writing\n\nPlease make sure you have the right permissions and try again."
            )
        }

        var arguments: [String] = []
        if importContentSetup {
            arguments.append("--game-files")
        }
        if importFonts {
            arguments.append("--fonts")
        }
        arguments += [
            "--encoding", launcher.gameSettings.value("encoding", default: SettingValue("win1252")).value,
            "--ini", iniPath, "--cfg", configPath,
        ]

        importFinished = false
        importer = Executables.start(
            "openmw-iniimporter", arguments: arguments,
            terminated: { [weak self] process in
                self?.importerFinished(process)
            })
        isImporting = importer != nil
    }

    private func importerFinished(_ process: Process) {
        importer = nil
        isImporting = false
        if process.terminationStatus != 0 || process.terminationReason == .uncaughtSignal {
            Dialog.show("Importer finished", "Failed to import settings from INI file.", style: .warning)
            return
        }
        importFinished = true
        // Importer may have changed settings, so refresh
        _ = launcher.reloadSettings()
    }
}
