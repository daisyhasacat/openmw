#if os(macOS)
import AppKit
import Foundation

/// The Mods page: finds the mods installed across the data directories, links each to its Nexus, Modding-OpenMW or
/// source (git) page, checks the Nexus API for updates, and installs or updates mods by downloading and extracting
/// their archives.
///
/// It does not change the load order: updates replace files inside the existing data directories, and new mods are
/// added to the Data Files page's directory list, where their plugins are enabled as usual.
final class ModsModel: ObservableObject {
    /// One installed mod: one or more data directories under a common folder (a Nexus download folder, a FOMOD tree
    /// or a git working copy).
    struct Mod: Identifiable, Sendable {
        var id: String { root }
        var name: String
        /// The folder that holds the mod.
        var root: String
        /// The data directories that make up the mod.
        var directories: [String]
        var nexusID: Int?
        var installedVersion: String?
        /// The Nexus file installed, when the launcher installed it or the folder's upload timestamp identifies it.
        var installedFileID: Int?
        /// The upload timestamp Nexus download folders end with.
        var uploadTimestamp: Int?
        /// The name of the Nexus file, as the download folder starts with it.
        var fileName: String?
        var gitRemote: URL?
        /// In the developer folder: a mod being worked on, rather than a download.
        var isDev = false
        /// The data directories the Data Files page lists; empty if the mod is only on disk.
        var enabledDirectories: [String] = []
        var hasFomodSetup = false
        /// A page other than Nexus: a homepage from the mod's metadata, or a link the user set.
        var homepage: URL?
        /// Whether the user set the mod's link.
        var hasUserLink = false
        /// The version in the mod's -metadata.toml, which updates keep current unlike the folder name.
        var metadataVersion: String?
        /// Folders an update replaced, kept as <folder>.bak-<time>.
        var backups: [String] = []
        /// When an update last replaced the mod's files.
        var replacedAt: Date?
        /// An older copy of a mod also installed in a newer version, and not enabled.
        var isOldVersion = false
        /// When the files were installed, as far as the disk tells: the folder's creation or its newest file.
        var installedAt: Date?

        var isEnabled: Bool { !enabledDirectories.isEmpty }
        var canRunFomodSetup: Bool { hasFomodSetup && !isEnabled && !isDev && gitRemote == nil }
        var isLinked: Bool { nexusID != nil || homepage != nil || gitRemote != nil }
        /// The name of the installed file or folder, when it says more than the mod's Nexus name.
        var detail: String?

        // Filled in by an update check
        var latestVersion: String?
        var latestFileID: Int?
        var checkState: CheckState = .unknown
        var isBusy = false
        var message: String?

        enum CheckState {
            case unknown, checking, upToDate, outdated, error
            /// Nexus has a latest version, but which one is installed is unknown.
            case installedUnknown
            /// Installed after Nexus's latest version came out, though its version is unknown.
            case likelyUpToDate
            /// Installed before Nexus's latest version came out, though its version is unknown.
            case likelyOutdated
        }

        var updateAvailable: Bool { checkState == .outdated || checkState == .likelyOutdated }

        var nexusURL: URL? {
            nexusID.flatMap { URL(string: "https://www.nexusmods.com/morrowind/mods/\($0)") }
        }

        var nexusFilesURL: URL? {
            nexusID.flatMap { URL(string: "https://www.nexusmods.com/morrowind/mods/\($0)?tab=files") }
        }

        /// A Modding-OpenMW search for the mod's name; MOMW has no id to derive a mod page from.
        var momwURL: URL? {
            var components = URLComponents(string: "https://modding-openmw.com/search/")!
            components.queryItems = [URLQueryItem(name: "q", value: name)]
            return components.url
        }
    }

    private unowned let launcher: Launcher
    private var gameSettings: GameSettings { launcher.gameSettings }

    @Published private(set) var mods: [Mod] = []
    @Published var apiKey = ""
    @Published private(set) var keyStatus: String?
    @Published private(set) var isChecking = false
    @Published private(set) var isInstalling = false
    @Published private(set) var fomodSetup: FomodInstaller?
    private var fomodContinuation: CheckedContinuation<[FomodInstaller.FileRule]?, Never>?
    @Published private(set) var isScanning = false
    private var refreshGeneration = 0
    /// Whether to check for updates once the mods are found, the first time the page shows.
    private var checkAfterRefresh = false
    private var checkedOnce = false
    /// The status of the last check or install.
    @Published private(set) var status: String?
    /// Where new mods are unpacked, and searched for mods not in the Data Files list; by default the folder holding
    /// the Nexus downloads.
    @Published var installLocation = ""
    /// Where mods being developed are, each usually a git working copy; also searched for mods.
    @Published var developerFolder = ""

    init(launcher: Launcher) {
        self.launcher = launcher
    }

    // MARK: Settings

    /// The Nexus API key is kept next to openmw.cfg, readable only by the user.
    private var apiKeyPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("nexus-apikey")
    }

    func loadSettings() {
        if let data = FileManager.default.contents(atPath: apiKeyPath) {
            apiKey = String(decoding: data, as: UTF8.self).trimmed
        }
        installLocation = Self.readSetting(installLocationPath)
        developerFolder = Self.readSetting(developerFolderPath)
        refresh()
    }

    func saveApiKey() {
        let key = apiKey.trimmed
        if key.isEmpty {
            try? FileManager.default.removeItem(atPath: apiKeyPath)
            return
        }
        FileManager.default.createFile(
            atPath: apiKeyPath, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
    }

    private var installLocationPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("mods-install-location")
    }

    private var developerFolderPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("mods-developer-folder")
    }

    /// Links the user set for mods, by mod folder: a Nexus mod page or any other page.
    private var linksPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("mods-links.json")
    }

    private func readLinks() -> [String: String] {
        guard let data = FileManager.default.contents(atPath: linksPath),
            let links = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return links
    }

    private func writeLinks(_ links: [String: String]) {
        try? saveLinks(links)
    }

    private func saveLinks(_ links: [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(links).write(to: URL(fileURLWithPath: linksPath), options: .atomic)
    }

    static func nexusID(fromURL text: String) -> Int? {
        Pattern(#"nexusmods\.com/morrowind/mods/(\d+)"#).match(text).flatMap { Int($0[1]) }
    }

    /// Asks for the mod's Nexus page or other page, and keeps it.
    func editLink(_ mod: Mod) {
        let alert = NSAlert()
        alert.messageText = "Link for \(mod.name)"
        alert.informativeText = "Enter a Nexus mod page or id, or any other page for this mod."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.placeholderString = "https://www.nexusmods.com/morrowind/mods/12345"
        field.stringValue = readLinks()[mod.root] ?? mod.nexusURL?.absoluteString ?? mod.homepage?.absoluteString ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if mod.hasUserLink {
            alert.addButton(withTitle: "Remove Link")
        }
        alert.window.initialFirstResponder = field
        var links = readLinks()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            var text = field.stringValue.trimmed
            if let id = Int(text) {
                text = "https://www.nexusmods.com/morrowind/mods/\(id)"
            }
            guard !text.isEmpty else { return }
            if !text.contains("://") {
                text = "https://" + text
            }
            links[mod.root] = text
        case .alertThirdButtonReturn:
            links[mod.root] = nil
        default:
            return
        }
        writeLinks(links)
        refresh()
    }

    /// Records that the mod has Nexus's latest version, for mods whose installed version cannot be told otherwise.
    func markUpToDate(_ mod: Mod) {
        var marker = Self.readMarker(mod.root) ?? Marker()
        marker.nexusID = mod.nexusID ?? marker.nexusID
        marker.fileID = mod.latestFileID ?? marker.fileID
        marker.version = mod.latestVersion ?? marker.version
        marker.updatedAt = Date()
        Self.writeMarker(marker, to: mod.root)
        modify(mod.id) {
            $0.installedVersion = mod.latestVersion ?? $0.installedVersion
            $0.installedFileID = mod.latestFileID
            $0.checkState = .upToDate
            $0.message = nil
        }
    }

    // MARK: Old versions

    /// Update backups and old copies of mods, which can go.
    var oldVersionPaths: [String] {
        mods.flatMap(\.backups) + mods.filter(\.isOldVersion).map(\.root)
    }

    /// Moves update backups and old copies of mods to the Trash, after asking.
    func removeOldVersions() {
        let paths = oldVersionPaths
        guard !paths.isEmpty else { return }
        let home = NSHomeDirectory()
        var list = paths.prefix(25).map { "• " + ($0.hasPrefix(home) ? "~" + $0.dropFirst(home.count) : $0) }
        if paths.count > 25 {
            list.append("and \(paths.count - 25) more")
        }
        let choice = Dialog.ask(
            "Move \(paths.count) old version\(paths.count == 1 ? "" : "s") to the Trash?",
            "These are folders kept by updates and older copies of mods installed in a newer version, which are not enabled:\n\n"
                + list.joined(separator: "\n"),
            buttons: ["Move to Trash", "Cancel"])
        guard choice == 0 else { return }

        // The backups show when a mod was last updated; keep that, as the folder name keeps the old version.
        for mod in mods where !mod.backups.isEmpty {
            var marker = Self.readMarker(mod.root) ?? Marker()
            marker.nexusID = marker.nexusID ?? mod.nexusID
            if let replacedAt = mod.replacedAt, (marker.updatedAt ?? .distantPast) < replacedAt {
                marker.updatedAt = replacedAt
            }
            if mod.checkState == .upToDate {
                marker.fileID = mod.latestFileID ?? marker.fileID
                marker.version = mod.latestVersion ?? marker.version
            }
            Self.writeMarker(marker, to: mod.root)
        }

        var failed: [String] = []
        for path in paths {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            } catch {
                failed.append((path as NSString).lastPathComponent)
            }
        }
        status =
            "Moved \(paths.count - failed.count) old version\(paths.count - failed.count == 1 ? "" : "s") to the Trash."
            + (failed.isEmpty ? "" : " Could not move: " + failed.joined(separator: ", "))
        refresh()
    }

    func deleteMods(_ selected: [Mod]) {
        guard !selected.isEmpty, !isScanning, !isInstalling, !isChecking,
            !selected.contains(where: \.isBusy)
        else { return }

        let roots = selected.map(\.root)
        let selectedIDs = Set(selected.map(\.id))
        let fixed = fixedDataDirectories
        let gameData = launcher.dataFiles.directories.map(\.value.value).filter { path in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            return names.contains { $0.caseInsensitiveCompare("Morrowind.esm") == .orderedSame }
        }
        let protected = (["/", NSHomeDirectory(), installLocation, developerFolder, launcher.userConfigPath]
            + Array(fixed) + gameData).filter { !$0.isEmpty }
        func contains(_ path: String, in folder: String) -> Bool {
            DataFilesModel.isInModFolder(path, folder: folder)
        }
        func canTrash(_ folder: String) -> Bool {
            guard folder.hasPrefix("/"), directoryExists(folder), let canonical = canonicalPath(folder),
                cleanPath(folder).caseInsensitiveCompare(canonical) == .orderedSame
            else { return false }
            guard !protected.contains(where: { contains($0, in: canonical) }),
                !fixed.contains(where: { contains(canonical, in: $0) })
            else { return false }
            return !mods.contains { mod in
                !selectedIDs.contains(mod.id)
                    && ([mod.root] + mod.directories).contains { contains($0, in: canonical) }
            }
        }
        if let unsafe = roots.first(where: { !canTrash($0) }) {
            status = "Cannot delete the shared, protected, or unavailable folder \(unsafe)."
            return
        }
        let backups = Set(selected.flatMap(\.backups)).filter { backup in
            !roots.contains(where: { contains(backup, in: $0) }) && canTrash(backup)
        }
        confirmDeletion(selected, backups: backups.sorted())
    }

    private func confirmDeletion(_ selected: [Mod], backups: [String]) {
        let paths = selected.map(\.root) + backups
        let listing = paths.prefix(15).map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
        let remainder = paths.count > 15 ? "\nAnd \(paths.count - 15) more folders." : ""
        let choice = Dialog.ask(
            selected.count == 1 ? "Delete \(selected[0].name)?" : "Delete \(selected.count) mods?",
            "Move these folders to the Trash and remove their entries from all launcher profiles?\n\n"
                + listing + remainder,
            buttons: ["Move to Trash", "Cancel"])
        guard choice == 0 else { return }

        let dataFiles = launcher.dataFiles
        let snapshot = dataFiles.captureModRemovalConfiguration(modDirectories: paths + selected.flatMap(\.directories))
        var trashed: [String] = []
        var failures: [String] = []
        func removed(_ path: String) -> Bool {
            trashed.contains { DataFilesModel.isInModFolder(path, folder: $0) }
        }
        func trash(_ path: String) {
            guard !removed(path) else { return }
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                trashed.append(path)
            } catch {
                failures.append("\((path as NSString).lastPathComponent): \(error.localizedDescription)")
            }
        }
        for mod in selected.sorted(by: { $0.root.count < $1.root.count }) {
            trash(mod.root)
        }
        let removedMods = selected.filter { removed($0.root) }
        let removedModBackups = Set(removedMods.flatMap(\.backups))
        for backup in backups where removedModBackups.contains(backup) {
            trash(backup)
        }
        if !trashed.isEmpty {
            dataFiles.removeModConfiguration(folders: trashed, from: snapshot)
            if !launcher.writeSettings() {
                failures.append("Could not save the updated launcher configuration.")
            }
            do {
                let links = readLinks()
                let remaining = links.filter { !removed($0.key) }
                if remaining.count != links.count { try saveLinks(remaining) }
            } catch {
                failures.append("Could not remove saved mod links: \(error.localizedDescription)")
            }
            let remaining = disabledDirectories.filter { !removed($0) }
            if remaining != disabledDirectories {
                disabledDirectories = remaining
                do {
                    try saveDisabledDirectories()
                } catch {
                    failures.append("Could not remove remembered data directories: \(error.localizedDescription)")
                }
            }
        }
        let count = removedMods.count
        status = "Moved \(count) mod\(count == 1 ? "" : "s") to the Trash."
        if !failures.isEmpty {
            Dialog.show("Mod deletion incomplete", failures.joined(separator: "\n\n"))
        }
        refresh()
    }

    private static func readSetting(_ path: String) -> String {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self).trimmed } ?? ""
    }

    /// The deepest folder holding at least four fifths of paths, so that a few mods kept elsewhere do not pull it up
    /// to the home folder.
    private static func mainParent(of paths: [String]) -> String? {
        var counts: [String: Int] = [:]
        for path in paths {
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1 {
                counts[parent, default: 0] += 1
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let needed = (paths.count * 4 + 4) / 5
        return counts.filter { $0.value >= needed }.max { $0.key.count < $1.key.count }?.key
    }

    private static func chooseFolder(_ title: String, current: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if !current.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return canonicalPath(url.path) ?? url.path
    }

    func chooseInstallLocation() {
        guard let path = Self.chooseFolder("Select Mods Folder", current: installLocation) else { return }
        installLocation = path
        try? path.write(toFile: installLocationPath, atomically: true, encoding: .utf8)
        refresh()
    }

    func chooseDeveloperFolder() {
        guard let path = Self.chooseFolder("Select Developer Folder", current: developerFolder) else { return }
        developerFolder = path
        try? path.write(toFile: developerFolderPath, atomically: true, encoding: .utf8)
        refresh()
    }

    /// Paths supplied by the engine or by configuration files the launcher does not edit.
    var fixedDataDirectories: Set<String> {
        Set(launcher.dataFiles.directories.filter { !$0.isEnabled }.map(\.value.value))
    }

    private var disabledDirectoriesPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("mods-disabled-directories.json")
    }

    /// Keep disabled mods discoverable even when they are outside the scanned libraries.
    private lazy var disabledDirectories: Set<String> = {
        guard let data = FileManager.default.contents(atPath: disabledDirectoriesPath),
            let paths = try? JSONDecoder().decode(Set<String>.self, from: data)
        else { return [] }
        return paths
    }()

    private func saveDisabledDirectories() throws {
        let data = try JSONEncoder().encode(disabledDirectories.sorted())
        try data.write(to: URL(fileURLWithPath: disabledDirectoriesPath), options: .atomic)
    }

    func setDataDirectories(enabling paths: [String], disabling removedPaths: Set<String>) {
        guard !paths.isEmpty || !removedPaths.isEmpty else { return }
        let removable = removedPaths.subtracting(fixedDataDirectories)
        launcher.dataFiles.setModDirectories(enabling: paths, disabling: removable)
        disabledDirectories.formUnion(removable)
        disabledDirectories.subtract(paths)
        do {
            try saveDisabledDirectories()
            status = nil
        } catch {
            status = "Could not remember disabled data directories: \(error.localizedDescription)"
        }
        refresh()
    }

    func open(_ url: URL?) {
        if let url {
            NSWorkspace.shared.open(url)
        }
    }

    func reveal(_ mod: Mod) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: mod.root)])
    }

    // MARK: Discovery

    /// Nexus download folders are named `<file name>-<mod id>-<version>-<upload timestamp>`, e.g.
    /// "BCOM Core-49231-3-2-6-1753547316", sometimes followed by a copy number.
    private static let nexusFolder = Pattern(#"^(.+?)-(\d{3,6})-((?:[0-9A-Za-z]+-)*?[0-9A-Za-z]+?)(?:-(\d{9,10}))?(?: \d+| \(.*\))?$"#)

    /// Folders named `nexus-morrowind-<mod id>-<file id>`.
    private static let nexusFileFolder = Pattern(#"^nexus-morrowind-(\d+)-(\d+)$"#)

    /// Packaging folders inside a mod that are not its name: FOMOD options ("00 Core", "01 Patch") and "Data Files".
    private static func isPackagingFolder(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["data files", "data", "#data files"].contains(lower)
            || lower.range(of: #"^\d{2,3}([\s_.-]|$)"#, options: .regularExpression) != nil
    }

    private struct ParsedFolder {
        var fileName: String
        var nexusID: Int
        var version: String
        var timestamp: Int?
    }

    private static func parseNexusFolder(_ name: String) -> ParsedFolder? {
        guard let match = nexusFolder.match(name), let id = Int(match[2]) else { return nil }
        return ParsedFolder(
            fileName: match[1].trimmed, nexusID: id, version: match[3].replacingOccurrences(of: "-", with: "."),
            timestamp: Int(match[4]))
    }

    /// The folder holding the mod a data directory belongs to: the nearest Nexus download folder, else a git working
    /// copy at most two folders up (but not a library folder), else the directory without its trailing packaging
    /// folders.
    private static func modRoot(for path: String, libraries: Set<String>) -> String {
        var components = (path as NSString).pathComponents
        if let index = components.lastIndex(where: { parseNexusFolder($0) != nil }), index > 0 {
            return NSString.path(withComponents: Array(components[...index]))
        }
        var directory = path
        for _ in 0...2 {
            if libraries.contains(directory) { break }
            if FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent(".git")) {
                return directory
            }
            directory = (directory as NSString).deletingLastPathComponent
        }
        while components.count > 2, isPackagingFolder(components.last!) {
            components.removeLast()
        }
        return NSString.path(withComponents: components)
    }

    /// The browsable URL of the git remote ("origin", or the first) of the working copy at or above path.
    private static func gitRemote(near path: String) -> URL? {
        var directory = path
        for _ in 0..<4 {
            let config = (directory as NSString).appendingPathComponent(".git/config")
            if let text = try? String(contentsOfFile: config, encoding: .utf8) {
                var first: String?
                var origin: String?
                var inOrigin = false
                for line in readLines(text).map(\.trimmed) {
                    if line.hasPrefix("[") {
                        inOrigin = line == "[remote \"origin\"]"
                    } else if let match = Pattern(#"^url\s*=\s*(.+)$"#).match(line) {
                        first = first ?? match[1]
                        if inOrigin { origin = match[1] }
                    }
                }
                return (origin ?? first).flatMap(browsableURL)
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { break }
            directory = parent
        }
        return nil
    }

    /// Turns an ssh or git remote into an https URL.
    private static func browsableURL(_ remote: String) -> URL? {
        var url = remote
        if url.hasSuffix(".git") { url.removeLast(4) }
        if let match = Pattern(#"^[\w.-]+@([^:/]+):(.+)$"#).match(url) {
            url = "https://\(match[1])/\(match[2])"
        } else if let match = Pattern(#"^(?:ssh|git)://(?:[^@/]+@)?([^/:]+)(?::\d+)?/(.+)$"#).match(url) {
            url = "https://\(match[1])/\(match[2])"
        }
        guard url.hasPrefix("http") else { return nil }
        return URL(string: url)
    }

    /// What the launcher records in a mod folder it installed or updated, as the folder's name keeps the version it
    /// was first downloaded with.
    private struct Marker: Codable {
        var nexusID: Int?
        var fileID: Int?
        var version: String?
        var name: String?
        /// When an update last replaced the mod's files.
        var updatedAt: Date?
        var fomodInstalled: Bool?
    }

    private static let markerName = ".openmw-launcher-mod.json"

    private static func readMarker(_ root: String) -> Marker? {
        guard let data = FileManager.default.contents(atPath: (root as NSString).appendingPathComponent(markerName))
        else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data)
    }

    private static func writeMarker(_ marker: Marker, to root: String) {
        guard let data = try? JSONEncoder().encode(marker) else { return }
        try? data.write(to: URL(fileURLWithPath: (root as NSString).appendingPathComponent(markerName)))
    }

    private struct Metadata {
        var name: String?
        var version: String?
        var homepage: String?
    }

    /// Reads the [package] section of the first <name>-metadata.toml in the folders, as mods packaged for OpenMW
    /// ship.
    private static func metadata(in folders: [String]) -> Metadata? {
        let fm = FileManager.default
        for folder in folders {
            guard
                let file = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).sorted()
                    .first(where: { $0.lowercased().hasSuffix("-metadata.toml") }),
                let text = try? String(contentsOfFile: (folder as NSString).appendingPathComponent(file), encoding: .utf8)
            else { continue }
            var result = Metadata()
            var section = ""
            for line in readLines(text).map(\.trimmed) {
                if line.hasPrefix("[") {
                    section = line
                    continue
                }
                guard section == "[package]" || section.isEmpty,
                    let match = Pattern(#"^(name|version|homepage)\s*=\s*"?([^"]*)"?\s*$"#).match(line)
                else { continue }
                let value = match[2].trimmed
                switch match[1] {
                case "name": result.name = result.name ?? value
                case "version": result.version = result.version ?? value
                default: result.homepage = result.homepage ?? value
                }
            }
            return result
        }
        return nil
    }

    private static let backupDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// The <folder>.bak-<time> folders updates left beside folders.
    private static func backups(of folders: [String]) -> [String] {
        var result: [String] = []
        var listings: [String: [String]] = [:]
        for folder in Set(folders) {
            let parent = (folder as NSString).deletingLastPathComponent
            if listings[parent] == nil {
                listings[parent] = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
            }
            let prefix = (folder as NSString).lastPathComponent + ".bak-"
            for name in listings[parent]! where name.hasPrefix(prefix) {
                result.append((parent as NSString).appendingPathComponent(name))
            }
        }
        return result.sorted()
    }

    /// When a mod's files were installed: the later of the folder's creation and its newest file. Archives keep
    /// their files' times, which are never later than the release they come from.
    private static func installDate(of mod: Mod) -> Date? {
        let fm = FileManager.default
        var latest = (try? fm.attributesOfItem(atPath: mod.root))?[.creationDate] as? Date
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var count = 0
        for directory in mod.directories {
            guard
                let files = fm.enumerator(
                    at: URL(fileURLWithPath: directory), includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles])
            else { continue }
            for case let file as URL in files {
                count += 1
                if count > 5000 { break }
                guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                    let date = values.contentModificationDate
                else { continue }
                if latest == nil || date > latest! { latest = date }
            }
        }
        return latest
    }

    /// Folder names never searched for mods.
    private static let ignoredFolders: Set<String> = ["node_modules", "__pycache__", "build", "dist"]

    /// Collects the data directories under path, as the Data Files page finds them when adding a directory, but
    /// treating a folder whose data-named subfolders hold whole mods (such as "Assets/Textures/<mod>") as a
    /// category, not a mod.
    private static func scan(_ path: String, depth: Int, into result: inout [String]) {
        guard depth > 0 else { return }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted(by: qtLess)
        for name in names where !name.hasPrefix(".") && !name.contains(".bak-") && !ignoredFolders.contains(name) {
            let full = (path as NSString).appendingPathComponent(name)
            guard directoryExists(full) else { continue }
            if DataFilesModel.looksLikeData(full) && !holdsMods(full) {
                result.append(canonicalPath(full) ?? full)
            } else {
                scan(full, depth: depth - 1, into: &result)
            }
        }
    }

    /// Whether one of a folder's data-named subfolders holds folders that look like mods themselves.
    private static func holdsMods(_ path: String) -> Bool {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: path)) ?? []
        where DataFilesModel.dataDirectoryNames.contains(name.lowercased()) {
            let category = (path as NSString).appendingPathComponent(name)
            for child in (try? fm.contentsOfDirectory(atPath: category)) ?? [] where !child.hasPrefix(".") {
                let full = (category as NSString).appendingPathComponent(child)
                if directoryExists(full) && DataFilesModel.looksLikeData(full) { return true }
            }
        }
        return false
    }

    /// Whether path is inside folder, ignoring case as macOS volumes do.
    private static func isInside(_ path: String, _ folder: String) -> Bool {
        guard !folder.isEmpty else { return false }
        let prefix = (folder.hasSuffix("/") ? folder : folder + "/").lowercased()
        return path.lowercased().hasPrefix(prefix)
    }

    /// Groups the Data Files page's directories (including ones added but not saved yet) and the data directories in
    /// the mods and developer folders into mods.
    func refresh() {
        let fm = FileManager.default
        let skipped = Set([gameSettings.resourcesVfs, gameSettings.dataLocal].filter { !$0.isEmpty })
        // The engine's resources hold vfs and vfs-mw
        let resources = (gameSettings.resourcesVfs as NSString).deletingLastPathComponent
        @Sendable func isMod(_ path: String) -> Bool {
            // The engine's own directories and the game's Data Files are not mods.
            !skipped.contains(path) && (resources.isEmpty || (path as NSString).deletingLastPathComponent != resources)
                && !FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("Morrowind.esm"))
        }
        let enabled = launcher.dataFiles.directories.map(\.value.value).filter(isMod)

        // Default folders: where the Nexus downloads are, and the folder holding most git working copies.
        if installLocation.isEmpty {
            let downloads = enabled.filter { path in
                path.components(separatedBy: "/").contains {
                    Self.parseNexusFolder($0) != nil && Self.nexusFileFolder.match($0) == nil
                }
            }
            installLocation = Self.mainParent(of: downloads.map { Self.modRoot(for: $0, libraries: []) }) ?? ""
            // Keep the default, so that which mods count as what does not change between launches
            if !installLocation.isEmpty {
                try? installLocation.write(toFile: installLocationPath, atomically: true, encoding: .utf8)
            }
        }
        if developerFolder.isEmpty {
            var counts: [String: Int] = [:]
            for path in enabled {
                let root = Self.modRoot(for: path, libraries: [])
                if fm.fileExists(atPath: (root as NSString).appendingPathComponent(".git")) {
                    counts[(root as NSString).deletingLastPathComponent, default: 0] += 1
                }
            }
            developerFolder = counts.max { $0.value < $1.value }?.key ?? ""
            if !developerFolder.isEmpty {
                try? developerFolder.write(toFile: developerFolderPath, atomically: true, encoding: .utf8)
            }
        }

        // Never search the home folder or above it: that would take minutes and find unrelated folders.
        let home = NSHomeDirectory()
        let libraries = Set(
            [installLocation, developerFolder].filter { !$0.isEmpty && $0 != home && !Self.isInside(home, $0) && $0 != "/" })
        let developerFolder = developerFolder
        let disabled = disabledDirectories.sorted()
        let links = readLinks()
        let names = nexusNames.mapValues(\.name)
        refreshGeneration += 1
        let generation = refreshGeneration
        isScanning = true
        // Searching the folders can take a moment, so it runs off the main thread.
        Task { @MainActor [weak self] in
            let found = await Task.detached {
                Self.discover(
                    enabled: enabled, disabled: disabled, libraries: libraries, developerFolder: developerFolder,
                    links: links, nexusNames: names, isMod: isMod)
            }.value
            guard let self, generation == self.refreshGeneration else { return }
            self.isScanning = false
            self.mods = found.map { mod in
                var mod = mod
                // Keep what an earlier check found
                if let old = self.mods.first(where: { $0.id == mod.id }), old.nexusID == mod.nexusID {
                    mod.latestVersion = old.latestVersion
                    mod.latestFileID = old.latestFileID
                    mod.checkState = old.checkState
                    mod.message = old.message
                    mod.isBusy = old.isBusy
                    if old.checkState == .upToDate {
                        mod.installedVersion = old.installedVersion
                    }
                }
                return mod
            }
            self.fetchNexusNames()
            if self.checkAfterRefresh {
                self.checkAfterRefresh = false
                self.checkUpdates()
            }
        }
    }

    // MARK: Nexus names

    /// A mod's details as Nexus lists them, kept between launches.
    struct NexusInfo: Codable {
        var name: String
        var author: String?
        var version: String?
        var fetched: Date
    }

    private var nexusNamesPath: String {
        (launcher.userConfigPath as NSString).appendingPathComponent("mods-nexus-cache.json")
    }

    private lazy var nexusNames: [Int: NexusInfo] = {
        guard let data = FileManager.default.contents(atPath: nexusNamesPath),
            let cache = try? JSONDecoder().decode([String: NexusInfo].self, from: data)
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: cache.compactMap { key, value in Int(key).map { ($0, value) } })
    }()

    private var isFetchingNames = false

    /// Looks up the Nexus names of mods not in the cache, or cached over a week ago, and shows them. Nexus's public
    /// GraphQL API gives them for many mods at once, without an API key.
    private func fetchNexusNames() {
        let stale = Date().addingTimeInterval(-7 * 24 * 3600)
        let ids = Set(mods.compactMap(\.nexusID)).filter { (nexusNames[$0]?.fetched ?? .distantPast) < stale }
        guard !ids.isEmpty, !isFetchingNames else { return }
        isFetchingNames = true
        Task { @MainActor in
            defer { isFetchingNames = false }
            var found: [Int: NexusInfo] = [:]
            for chunk in stride(from: 0, to: ids.count, by: 100).map({ Array(ids.sorted()[$0..<min($0 + 100, ids.count)]) }) {
                guard let infos = try? await Self.queryNexusNames(chunk) else { return }
                found.merge(infos) { _, new in new }
            }
            nexusNames.merge(found) { _, new in new }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let cache = Dictionary(uniqueKeysWithValues: nexusNames.map { (String($0.key), $0.value) })
            try? encoder.encode(cache).write(to: URL(fileURLWithPath: nexusNamesPath))
            for index in mods.indices {
                if let id = mods[index].nexusID, let info = found[id] {
                    Self.applyNexusName(info.name, to: &mods[index])
                }
            }
            mods.sort(by: Self.byName)
        }
    }

    private static func queryNexusNames(_ ids: [Int]) async throws -> [Int: NexusInfo] {
        let query = """
            query($ids: [CompositeDomainWithIdInput!]!) {
              legacyModsByDomain(ids: $ids, count: 100) { nodes { modId name author version } }
            }
            """
        let body: [String: Any] = [
            "query": query,
            "variables": ["ids": ids.map { ["gameDomain": "morrowind", "modId": $0] }],
        ]
        var request = URLRequest(url: URL(string: "https://api.nexusmods.com/v2/graphql")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("OpenMW Launcher", forHTTPHeaderField: "Application-Name")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let nodes = ((json?["data"] as? [String: Any])?["legacyModsByDomain"] as? [String: Any])?["nodes"] as? [[String: Any]]
        guard let nodes else { throw NexusError.badResponse }
        var result: [Int: NexusInfo] = [:]
        for node in nodes {
            guard let id = node["modId"] as? Int, let name = node["name"] as? String, !name.isEmpty else { continue }
            result[id] = NexusInfo(
                name: name, author: node["author"] as? String, version: node["version"] as? String, fetched: Date())
        }
        return result
    }

    /// Orders mods by name, ignoring a leading note such as "(OpenMW 0.49)" that some Nexus names start with.
    private static func byName(_ a: Mod, _ b: Mod) -> Bool {
        func key(_ name: String) -> String {
            name.replacingOccurrences(of: #"^\s*[\(\[][^\)\]]*[\)\]]\s*"#, with: "", options: .regularExpression)
        }
        return key(a.name).localizedCaseInsensitiveCompare(key(b.name)) == .orderedAscending
    }

    /// Names the mod as Nexus does, keeping the installed file's or folder's name as its detail when it adds to it,
    /// such as "BCOM Core" for "Beautiful Cities of Morrowind - BCOM Core".
    private static func applyNexusName(_ nexusName: String, to mod: inout Mod) {
        let local = mod.detail ?? mod.name
        func simple(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: "_", with: " ").filter { $0.isLetter || $0.isNumber }
        }
        mod.name = nexusName
        var detail = local
        for suffix in [".zip", ".7z", ".rar"] where detail.lowercased().hasSuffix(suffix) {
            detail = String(detail.dropLast(suffix.count))
        }
        // "Beautiful Cities of Morrowind - BCOM Core" says only "BCOM Core" more
        let separators = CharacterSet(charactersIn: " -_:")
        if detail.lowercased().hasPrefix(nexusName.lowercased()),
            let next = detail.dropFirst(nexusName.count).unicodeScalars.first, separators.contains(next)
        {
            detail = String(detail.dropFirst(nexusName.count)).trimmingCharacters(in: separators)
        }
        // A folder name that only repeats the Nexus name, in other spelling, says nothing more
        let simpleDetail = simple(detail)
        mod.detail = simpleDetail.isEmpty || simple(nexusName).contains(simpleDetail) ? nil : detail
    }

    /// Refreshes the list when the page shows, and checks for updates the first time.
    func pageAppeared() {
        if !checkedOnce && !apiKey.trimmed.isEmpty {
            checkedOnce = true
            checkAfterRefresh = true
        }
        refresh()
    }

    private static func discover(
        enabled: [String], disabled: [String], libraries: Set<String>, developerFolder: String, links: [String: String],
        nexusNames: [Int: String], isMod: (String) -> Bool
    ) -> [Mod] {
        let fm = FileManager.default
        let enabledSet = Set(enabled)
        var found = disabled.filter(directoryExists)
        for library in libraries.sorted() where directoryExists(library) {
            scan(library, depth: 6, into: &found)
        }
        let all = enabled + found.filter { !enabledSet.contains($0) && isMod($0) }

        var order: [String] = []
        var byRoot: [String: Mod] = [:]
        for path in all {
            let root: String
            if isInside(path, developerFolder) {
                // Each folder in the developer folder is one mod, usually a repository
                let relative = path.dropFirst(developerFolder.count).drop { $0 == "/" }
                root = (developerFolder as NSString).appendingPathComponent(
                    String(relative.prefix { $0 != "/" }))
            } else {
                root = modRoot(for: path, libraries: libraries)
            }
            if byRoot[root] != nil {
                if !byRoot[root]!.directories.contains(path) {
                    byRoot[root]!.directories.append(path)
                }
                if enabledSet.contains(path) { byRoot[root]!.enabledDirectories.append(path) }
                continue
            }
            let folderName = (root as NSString).lastPathComponent
            var mod = Mod(name: folderName, root: root, directories: [path])
            if enabledSet.contains(path) { mod.enabledDirectories = [path] }
            if let match = nexusFileFolder.match(folderName) {
                // Named by mod and file id, as some downloaders do
                mod.nexusID = Int(match[1])
                mod.installedFileID = Int(match[2])
            } else if let parsed = parseNexusFolder(folderName) {
                // Names like "Tamriel Rebuilt 25.08.12" repeat the version, which updates make wrong
                var name = parsed.fileName.replacingOccurrences(of: "_", with: " ")
                if parsed.version.contains(where: \.isNumber), name.hasSuffix(" " + parsed.version) {
                    name = String(name.dropLast(parsed.version.count + 1))
                }
                mod.name = name
                mod.fileName = parsed.fileName
                mod.nexusID = parsed.nexusID
                mod.installedVersion = parsed.version
                mod.uploadTimestamp = parsed.timestamp
            }
            mod.isDev = ([root] + mod.directories).contains { isInside($0, developerFolder) }
            mod.gitRemote = gitRemote(near: root)
            byRoot[root] = mod
            order.append(root)
        }

        var mods = order.compactMap { byRoot[$0] }
        for index in mods.indices {
            var mod = mods[index]
            let folders = [mod.root] + mod.enabledDirectories + mod.directories
            if let meta = metadata(in: folders) {
                if mod.fileName == nil, let name = meta.name, !name.isEmpty, !mod.isDev {
                    mod.name = name
                }
                if let version = meta.version, version.contains(where: \.isNumber) {
                    mod.metadataVersion = version
                    mod.installedVersion = version
                }
                if let homepage = meta.homepage, !homepage.isEmpty {
                    if let id = nexusID(fromURL: homepage) {
                        mod.nexusID = mod.nexusID ?? id
                    } else {
                        mod.homepage = URL(string: homepage)
                    }
                }
            }
            if let link = links[mod.root] {
                mod.hasUserLink = true
                if let id = nexusID(fromURL: link) {
                    mod.nexusID = id
                } else {
                    mod.homepage = URL(string: link)
                }
            }
            let rootItems = (try? fm.contentsOfDirectory(atPath: mod.root)) ?? []
            if !rootItems.contains(".git"), let folder = rootItems.first(where: { $0.lowercased() == "fomod" }) {
                let setup = (mod.root as NSString).appendingPathComponent(folder)
                mod.hasFomodSetup = ((try? fm.contentsOfDirectory(atPath: setup)) ?? [])
                    .contains { $0.lowercased() == "moduleconfig.xml" }
            }
            let inside = rootItems.filter { $0.contains(".bak-") }
                .map { (mod.root as NSString).appendingPathComponent($0) }
            mod.backups = Array(Set(backups(of: Array(Set(mod.directories + [mod.root]))) + inside)).sorted()
            mod.replacedAt = mod.backups.compactMap { path in
                path.range(of: ".bak-").flatMap { backupDate.date(from: String(path[$0.upperBound...])) }
            }.max()
            if let marker = readMarker(mod.root) {
                mod.name = marker.name ?? mod.name
                mod.nexusID = marker.nexusID ?? mod.nexusID
                mod.installedVersion = marker.version ?? mod.installedVersion
                mod.installedFileID = marker.fileID ?? mod.installedFileID
                if let updatedAt = marker.updatedAt, (mod.replacedAt ?? .distantPast) < updatedAt {
                    mod.replacedAt = updatedAt
                }
            }
            if mod.nexusID != nil && mod.installedFileID == nil && mod.uploadTimestamp == nil && mod.metadataVersion == nil {
                mod.installedAt = installDate(of: mod)
            }
            mods[index] = mod
        }

        // Copies of the same Nexus file: all but the newest are old versions, unless enabled.
        func normalized(_ name: String) -> String {
            name.lowercased().replacingOccurrences(of: "_", with: " ").trimmed
        }
        let copies = Dictionary(grouping: mods.indices.filter { mods[$0].nexusID != nil && !mods[$0].isDev }) {
            "\(mods[$0].nexusID!)|\(normalized(mods[$0].fileName ?? mods[$0].name))"
        }
        for indices in copies.values where indices.count > 1 {
            let newest = indices.max { a, b in
                let x = mods[a]
                let y = mods[b]
                if (x.uploadTimestamp ?? 0) != (y.uploadTimestamp ?? 0) {
                    return (x.uploadTimestamp ?? 0) < (y.uploadTimestamp ?? 0)
                }
                return isNewer(y.installedVersion ?? "", than: x.installedVersion ?? "")
            }!
            for index in indices where index != newest && !mods[index].isEnabled {
                mods[index].isOldVersion = true
            }
        }
        for index in mods.indices {
            if let id = mods[index].nexusID, let name = nexusNames[id] {
                applyNexusName(name, to: &mods[index])
            }
        }
        return mods.sorted(by: byName)
    }

    // MARK: Nexus API

    enum NexusError: LocalizedError {
        case noKey, http(Int, String?), badResponse, noFile, premiumRequired, layoutMismatch

        var errorDescription: String? {
            switch self {
            case .noKey: return "Enter a Nexus Mods API key first."
            case .http(let code, let message): return message ?? "Nexus returned HTTP \(code)."
            case .badResponse: return "Unexpected response from Nexus."
            case .noFile: return "Nexus lists no file to download for this mod."
            case .premiumRequired:
                return "Nexus gives direct downloads to Premium members only. Download the file from the website."
            case .layoutMismatch: return "The new archive does not contain this mod's folders; install it by hand."
            }
        }
    }

    private struct NexusFile {
        var id: Int
        var name: String
        var version: String?
        var category: String
        var uploaded: Int

        init?(_ json: [String: Any]) {
            guard let id = json["file_id"] as? Int else { return nil }
            self.id = id
            name = json["name"] as? String ?? ""
            version = json["version"] as? String
            category = json["category_name"] as? String ?? ""
            uploaded = json["uploaded_timestamp"] as? Int ?? 0
        }
    }

    private func request(_ path: String) throws -> URLRequest {
        let key = apiKey.trimmed
        guard !key.isEmpty else { throw NexusError.noKey }
        var request = URLRequest(url: URL(string: "https://api.nexusmods.com/v1" + path)!)
        request.setValue(key, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("OpenMW Launcher", forHTTPHeaderField: "Application-Name")
        request.setValue(Core.version.isEmpty ? "1.0" : Core.version, forHTTPHeaderField: "Application-Version")
        return request
    }

    private func json(_ path: String) async throws -> Any {
        let (data, response) = try await URLSession.shared.data(for: try request(path))
        let json = try? JSONSerialization.jsonObject(with: data)
        guard let http = response as? HTTPURLResponse else { throw NexusError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw NexusError.http(http.statusCode, (json as? [String: Any])?["message"] as? String)
        }
        guard let json else { throw NexusError.badResponse }
        return json
    }

    func validateKey() {
        saveApiKey()
        keyStatus = "Checking…"
        Task { @MainActor in
            do {
                let user = try await json("/users/validate.json") as? [String: Any]
                let name = user?["name"] as? String ?? "?"
                let premium = user?["is_premium"] as? Bool ?? false
                keyStatus = "Signed in as \(name)" + (premium ? " (Premium)." : ". Downloads need Premium.")
            } catch {
                keyStatus = error.localizedDescription
            }
        }
    }

    /// The mod's files and the file that replaces the installed one: the end of Nexus's update chain from the
    /// installed file if that is known, else the newest main file with the installed file's name, else the newest
    /// main file.
    private func latestFile(for mod: Mod) async throws -> (file: NexusFile, installed: Int?) {
        guard let nexusID = mod.nexusID else { throw NexusError.noFile }
        let response = try await json("/games/morrowind/mods/\(nexusID)/files.json") as? [String: Any]
        let files = (response?["files"] as? [[String: Any]] ?? []).compactMap(NexusFile.init)
        var updates: [Int: Int] = [:]
        for update in response?["file_updates"] as? [[String: Any]] ?? [] {
            if let old = update["old_file_id"] as? Int, let new = update["new_file_id"] as? Int {
                updates[old] = new
            }
        }
        let byID = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let installed =
            mod.installedFileID
            ?? mod.uploadTimestamp.flatMap { timestamp in files.first { $0.uploaded == timestamp }?.id }
        if var id = installed {
            var seen: Set<Int> = [id]
            while let next = updates[id], !seen.contains(next) {
                seen.insert(next)
                id = next
            }
            if let file = byID[id], file.category != "DELETED" {
                return (file, installed)
            }
        }

        let current = files.filter { ["MAIN", "UPDATE", "OPTIONAL"].contains($0.category) }
        func normalized(_ name: String) -> String {
            name.lowercased().replacingOccurrences(of: "_", with: " ").trimmed
        }
        if let fileName = mod.fileName,
            let file = current.filter({ normalized($0.name) == normalized(fileName) }).max(by: { $0.uploaded < $1.uploaded })
        {
            return (file, installed)
        }
        let main = files.filter { $0.category == "MAIN" }
        guard let file = (main.isEmpty ? current : main).max(by: { $0.uploaded < $1.uploaded }) else {
            throw NexusError.noFile
        }
        return (file, installed)
    }

    /// Compares dotted versions numerically, part by part, ignoring a leading "v".
    static func isNewer(_ latest: String, than installed: String) -> Bool {
        func parts(_ version: String) -> [Int] {
            version.lowercased().drop { $0 == "v" }.split(whereSeparator: { ".-_ ".contains($0) }).map {
                Int($0.prefix { $0.isNumber }) ?? 0
            }
        }
        let a = parts(latest)
        let b = parts(installed)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private func modify(_ id: String, _ change: (inout Mod) -> Void) {
        if let index = mods.firstIndex(where: { $0.id == id }) {
            change(&mods[index])
        }
    }

    func checkUpdates() {
        guard !apiKey.trimmed.isEmpty else {
            status = NexusError.noKey.localizedDescription
            return
        }
        saveApiKey()
        isChecking = true
        status = "Checking Nexus for updates…"
        // Mods in development are their own source, and old copies are not used.
        let toCheck = mods.filter { $0.nexusID != nil && !$0.isDev && !$0.isOldVersion }
        Task { @MainActor in
            var failures = 0
            for mod in toCheck {
                modify(mod.id) { $0.checkState = .checking }
                do {
                    let (file, installed) = try await latestFile(for: mod)
                    let state: Mod.CheckState
                    if let replacedAt = mod.replacedAt, TimeInterval(file.uploaded) <= replacedAt.timeIntervalSince1970 {
                        // Updated in place after this file came out
                        state = .upToDate
                    } else if let current = mod.metadataVersion, let version = file.version,
                        version.contains(where: \.isNumber)
                    {
                        state = Self.isNewer(version, than: current) ? .outdated : .upToDate
                    } else if let installed {
                        state = file.id == installed ? .upToDate : .outdated
                    } else if let version = file.version, let current = mod.installedVersion,
                        current.contains(where: \.isNumber)
                    {
                        state = Self.isNewer(version, than: current) ? .outdated : .upToDate
                    } else if let installedAt = mod.installedAt {
                        state =
                            installedAt.timeIntervalSince1970 >= TimeInterval(file.uploaded) ? .likelyUpToDate : .likelyOutdated
                    } else {
                        state = .installedUnknown
                    }
                    if state == .upToDate, mod.replacedAt != nil, mod.installedFileID != file.id {
                        // Keep it, so the backups can go and the folder name does not count
                        var marker = Self.readMarker(mod.root) ?? Marker()
                        marker.nexusID = mod.nexusID
                        marker.fileID = file.id
                        marker.version = file.version ?? marker.version
                        marker.updatedAt = marker.updatedAt ?? mod.replacedAt
                        Self.writeMarker(marker, to: mod.root)
                    }
                    modify(mod.id) {
                        $0.latestVersion = file.version
                        $0.latestFileID = file.id
                        $0.checkState = state
                        $0.message = nil
                        if state == .upToDate {
                            // What is installed is the latest version, whatever the folder name says
                            $0.installedVersion = file.version ?? $0.installedVersion
                            $0.installedFileID = file.id
                        }
                    }
                } catch {
                    failures += 1
                    modify(mod.id) {
                        $0.checkState = .error
                        $0.message = error.localizedDescription
                    }
                    if case NexusError.http(let code, _) = error, code == 401 || code == 429 { break }
                }
            }
            isChecking = false
            let checked = mods.filter { toCheck.map(\.id).contains($0.id) }
            let upToDate = checked.filter { $0.checkState == .upToDate }.count
            let outdated = checked.filter { $0.checkState == .outdated }.count
            let likely = checked.filter { $0.checkState == .likelyOutdated }.count
            status =
                "Checked \(toCheck.count) Nexus mods: \(upToDate) up to date, \(outdated) with updates"
                + (likely > 0 ? ", \(likely) likely outdated" : "")
                + (failures == 0 ? "." : ", \(failures) could not be checked.")
        }
    }

    // MARK: Downloading and installing

    private func downloadLink(nexusID: Int, fileID: Int) async throws -> URL {
        let links: Any
        do {
            links = try await json("/games/morrowind/mods/\(nexusID)/files/\(fileID)/download_link.json")
        } catch NexusError.http(let code, _) where code == 403 {
            throw NexusError.premiumRequired
        }
        guard let uri = (links as? [[String: Any]])?.first?["URI"] as? String else { throw NexusError.badResponse }
        // The CDN's links can hold unencoded spaces
        if let url = URL(string: uri) { return url }
        guard let encoded = uri.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
            let url = URL(string: encoded)
        else { throw NexusError.badResponse }
        return url
    }

    /// Downloads and extracts a Nexus file, returning the temporary directory it was extracted to.
    private func fetch(nexusID: Int, fileID: Int, progress: (String) -> Void) async throws -> URL {
        let url = try await downloadLink(nexusID: nexusID, fileID: fileID)
        progress("Downloading…")
        let (download, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: download) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NexusError.http(http.statusCode, nil)
        }
        progress("Extracting…")
        return try await Task.detached { try Self.extract(download) }.value
    }

    /// 7-Zip opens the archive formats mods come in (7z, zip and rar).
    private static var extractor: String? {
        ["/opt/homebrew/bin/7zz", "/opt/homebrew/bin/7z", "/usr/local/bin/7zz", "/usr/local/bin/7z", "/opt/homebrew/bin/7za", "/usr/local/bin/7za"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "Mods", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func extract(_ archive: URL) throws -> URL {
        guard let tool = extractor else {
            throw failure("7-Zip is needed to extract mods. Install it with `brew install sevenzip`.")
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("openmw-mod-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: destination) } }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["x", "-y", "-bd", "-o" + destination.path, archive.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw failure("7-Zip could not extract the archive (exit code \(process.terminationStatus)).")
        }
        success = true
        return destination
    }

    /// The archive's content: inside its single top-level folder if it has one.
    private static func contentRoot(_ extracted: URL) -> URL {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: extracted.path))?.filter { !$0.hasPrefix(".") }
        if let items, items.count == 1, items[0].lowercased() != "fomod" {
            let candidate = extracted.appendingPathComponent(items[0])
            if let type = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                type.isDirectory == true, type.isSymbolicLink != true
            {
                return candidate
            }
        }
        return extracted
    }

    /// Replaces each of the mod's data directories with the same folder from the new archive, keeping the old one
    /// beside it, so the configuration and load order stay as they are.
    private static func replace(_ mod: Mod, with extracted: URL) throws {
        let fm = FileManager.default
        let base = contentRoot(extracted)
        let suffix = ".bak-" + timestamp()
        // Parents first, so a subdirectory is replaced after the directory holding it
        let directories = mod.directories.sorted { $0.count < $1.count }
        var replaced = 0
        for directory in directories {
            let relative = directory == mod.root ? "" : String(directory.dropFirst(mod.root.count + 1))
            let source = [base, extracted]
                .map { relative.isEmpty ? $0 : $0.appendingPathComponent(relative) }
                .first { directoryExists($0.path) }
            guard let source else { continue }
            if fm.fileExists(atPath: directory) {
                try fm.moveItem(atPath: directory, toPath: directory + suffix)
            }
            try fm.copyItem(at: source, to: URL(fileURLWithPath: directory))
            replaced += 1
        }
        if replaced == 0 {
            throw NexusError.layoutMismatch
        }
    }

    func update(_ mod: Mod) {
        guard let nexusID = mod.nexusID, !mod.isBusy else { return }
        modify(mod.id) {
            $0.isBusy = true
            $0.message = "Finding the latest file…"
        }
        Task { @MainActor in
            do {
                let (file, _) = try await latestFile(for: mod)
                let extracted = try await fetch(nexusID: nexusID, fileID: file.id) { message in
                    modify(mod.id) { $0.message = message }
                }
                defer { try? FileManager.default.removeItem(at: extracted) }
                modify(mod.id) { $0.message = "Installing…" }
                let version = file.version ?? mod.latestVersion ?? mod.installedVersion ?? ""
                let marker = Marker(nexusID: nexusID, fileID: file.id, version: version, name: mod.name, updatedAt: Date())
                if Self.readMarker(mod.root)?.fomodInstalled == true {
                    guard try await installExtracted(extracted, at: mod.root, marker: marker, replacingFomod: true) else {
                        modify(mod.id) {
                            $0.isBusy = false
                            $0.message = "Update cancelled."
                        }
                        return
                    }
                } else {
                    try await Task.detached { try Self.replace(mod, with: extracted) }.value
                    Self.writeMarker(marker, to: mod.root)
                }
                modify(mod.id) {
                    $0.installedVersion = version
                    $0.installedFileID = file.id
                    $0.checkState = .upToDate
                    $0.message = "Updated to \(version). The old files were kept with a .bak suffix."
                }
                launcher.dataFiles.refresh()
            } catch {
                modify(mod.id) { $0.message = error.localizedDescription }
            }
            modify(mod.id) { $0.isBusy = false }
        }
    }

    static func parseNexusID(_ input: String) -> Int? {
        let text = input.trimmed
        if let id = Int(text) { return id }
        return Pattern(#"mods/(\d+)"#).match(text).flatMap { Int($0[1]) }
    }

    /// Downloads a mod's main file into the install location and adds its data directories to the Data Files page.
    func install(_ input: String) {
        guard !isInstalling else { return }
        guard let nexusID = Self.parseNexusID(input) else {
            status = "Enter a Nexus mod id or link, such as 49231 or nexusmods.com/morrowind/mods/49231."
            return
        }
        guard directoryExists(installLocation) else {
            status = "Choose an existing folder to install mods to."
            return
        }
        saveApiKey()
        let location = installLocation
        isInstalling = true
        status = "Looking up mod \(nexusID)…"
        Task { @MainActor in
            defer { isInstalling = false }
            do {
                let info = try await json("/games/morrowind/mods/\(nexusID).json") as? [String: Any]
                let modName = info?["name"] as? String ?? "Mod \(nexusID)"
                let probe = Mod(name: modName, root: "", directories: [], nexusID: nexusID)
                let (file, _) = try await latestFile(for: probe)
                let extracted = try await fetch(nexusID: nexusID, fileID: file.id) { message in
                    status = "\(modName): \(message.lowercased())"
                }
                defer { try? FileManager.default.removeItem(at: extracted) }

                // Name the folder as Nexus names downloads, so it is recognized like the others
                let version = file.version ?? info?["version"] as? String ?? "1"
                let safeName = (file.name.isEmpty ? modName : file.name).replacingOccurrences(of: "/", with: "-")
                let folder = "\(safeName)-\(nexusID)-\(version.replacingOccurrences(of: ".", with: "-"))-\(file.uploaded)"
                let destination = (location as NSString).appendingPathComponent(folder)
                let marker = Marker(nexusID: nexusID, fileID: file.id, version: version, name: modName, updatedAt: Date())
                try await installNewExtracted(extracted, at: destination, marker: marker)
            } catch {
                status = "Could not install mod \(nexusID): \(error.localizedDescription)"
            }
        }
    }

    func installArchive() {
        guard !isInstalling else { return }
        let location = installLocation
        guard directoryExists(location) else {
            status = "Choose an existing folder to install mods to."
            return
        }
        let picker = NSOpenPanel()
        picker.title = "Choose a Mod Archive"
        picker.canChooseDirectories = false
        guard picker.runModal() == .OK, let archive = picker.url else { return }
        let name = archive.deletingPathExtension().lastPathComponent
        guard !name.hasPrefix(".") else {
            status = "Choose an archive with a visible file name."
            return
        }
        isInstalling = true
        status = "\(name): extracting…"
        Task { @MainActor in
            defer { isInstalling = false }
            do {
                let extracted = try await Task.detached { try Self.extract(archive) }.value
                defer { try? FileManager.default.removeItem(at: extracted) }
                let destination = (location as NSString).appendingPathComponent(name)
                try await installNewExtracted(extracted, at: destination, marker: Marker(name: name, updatedAt: Date()))
            } catch {
                status = "Could not install \(name): \(error.localizedDescription)"
            }
        }
    }

    func configureInstalledMod(_ mod: Mod) {
        guard mod.canRunFomodSetup, !mod.isBusy, !isInstalling else { return }
        isInstalling = true
        Task { @MainActor in
            defer { isInstalling = false }
            do {
                let root = URL(fileURLWithPath: mod.root)
                var marker = Self.readMarker(mod.root) ?? Marker()
                marker.nexusID = marker.nexusID ?? mod.nexusID
                marker.fileID = marker.fileID ?? mod.installedFileID
                marker.version = marker.version ?? mod.installedVersion
                marker.name = marker.name ?? mod.name
                // Configuring an existing version does not change its Nexus update date.
                guard try await installExtracted(
                    root, at: mod.root, marker: marker, replacingFomod: true, requireDisabled: true
                ) else {
                    status = "Setup cancelled."
                    return
                }
                addInstalledData(at: mod.root, name: mod.name)
            } catch {
                status = "Could not configure \(mod.name): \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func installNewExtracted(_ extracted: URL, at destination: String, marker: Marker) async throws {
        guard try await installExtracted(extracted, at: destination, marker: marker) else {
            status = "Installation cancelled."
            return
        }
        addInstalledData(at: destination, name: marker.name ?? (destination as NSString).lastPathComponent)
    }

    private func addInstalledData(at destination: String, name: String) {
        let added = launcher.dataFiles.addDataDirectories(in: [destination])
        refresh()
        if added.isEmpty {
            status = "Installed \(name). Review its folders on the Data Files page."
        } else {
            status = "Installed \(name). Enable its plugins and archives on the Data Files page."
        }
    }

    @MainActor
    private func installExtracted(
        _ extracted: URL, at path: String, marker: Marker, replacingFomod: Bool = false, requireDisabled: Bool = false
    ) async throws -> Bool {
        let destination = URL(fileURLWithPath: path)
        let fm = FileManager.default
        guard replacingFomod || !fm.fileExists(atPath: path) else {
            throw Self.failure("\(path) already exists.")
        }
        let root = Self.contentRoot(extracted)
        let content = launcher.dataFiles.content
        var files = [String: String]()
        for file in content.files { files[file.fileName.lowercased()] = "Inactive" }
        for file in content.checkedFiles { files[file.fileName.lowercased()] = "Active" }
        for archive in launcher.dataFiles.archives {
            files[archive.name.lowercased()] = archive.isChecked ? "Active" : "Inactive"
        }
        let installer = try FomodInstaller(root: root, installedFiles: files)
        let rules: [FomodInstaller.FileRule]
        if let installer {
            guard fomodContinuation == nil else { throw Self.failure("Finish the current mod setup first.") }
            guard let selected = await withCheckedContinuation({ continuation in
                fomodContinuation = continuation
                fomodSetup = installer
            }) else { return false }
            rules = selected
        } else {
            guard !replacingFomod else {
                throw Self.failure("This update no longer includes FOMOD setup. Install it as a separate mod.")
            }
            rules = []
        }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".openmw-install-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        var installedMarker = marker
        installedMarker.fomodInstalled = installer != nil
        let markerData = try JSONEncoder().encode(installedMarker)
        try await Task.detached {
            let fm = FileManager.default
            if let installer {
                try installer.assemble(rules, in: stage)
            } else {
                try fm.copyItem(at: root, to: stage)
            }
            try markerData.write(to: stage.appendingPathComponent(Self.markerName), options: .atomic)
        }.value
        if requireDisabled && launcher.dataFiles.directories.contains(where: {
            $0.value.value.caseInsensitiveCompare(path) == .orderedSame || Self.isInside($0.value.value, path)
        }) {
            throw Self.failure("Disable this mod’s data directories before running setup.")
        }
        if replacingFomod {
            let backup = URL(fileURLWithPath: path + ".bak-" + Self.timestamp())
            try fm.moveItem(at: destination, to: backup)
            do {
                try fm.moveItem(at: stage, to: destination)
            } catch {
                try fm.moveItem(at: backup, to: destination)
                throw error
            }
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
        return true
    }

    func finishFomodSetup(_ rules: [FomodInstaller.FileRule]?) {
        guard let continuation = fomodContinuation else { return }
        fomodContinuation = nil
        fomodSetup = nil
        continuation.resume(returning: rules)
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
#endif
