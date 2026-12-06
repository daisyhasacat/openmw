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
        /// Has installer (FOMOD) options, so its folders are chosen by hand.
        var hasInstaller = false

        var isEnabled: Bool { !enabledDirectories.isEmpty }

        // Filled in by an update check
        var latestVersion: String?
        var latestFileID: Int?
        var checkState: CheckState = .unknown
        var isBusy = false
        var message: String?

        enum CheckState { case unknown, checking, upToDate, outdated, error }

        var updateAvailable: Bool { checkState == .outdated }

        var nexusURL: URL? {
            nexusID.flatMap { URL(string: "https://www.nexusmods.com/morrowind/mods/\($0)") }
        }

        var nexusFilesURL: URL? {
            nexusID.flatMap { URL(string: "https://www.nexusmods.com/morrowind/mods/\($0)?tab=files") }
        }

        /// A Modding-OpenMW search for the mod's name; MOMW has no id to derive a mod page from.
        var momwURL: URL? {
            var components = URLComponents(string: "https://modding-openmw.com/mods/")!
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
    @Published private(set) var isScanning = false
    private var refreshGeneration = 0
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

    /// Adds a mod found on disk to the Data Files page's directories.
    func addToDataFiles(_ mod: Mod) {
        launcher.dataFiles.addDataDirectories(in: mod.directories)
        refresh()
        status = "Added \(mod.name) to the data directories. Enable its plugins on the Data Files page."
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
        var nexusID: Int
        var fileID: Int
        var version: String
        var name: String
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

    private static func isInside(_ path: String, _ folder: String) -> Bool {
        !folder.isEmpty && path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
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
        }

        // Never search the home folder or above it: that would take minutes and find unrelated folders.
        let home = NSHomeDirectory()
        let libraries = Set(
            [installLocation, developerFolder].filter { !$0.isEmpty && $0 != home && !Self.isInside(home, $0) && $0 != "/" })
        let developerFolder = developerFolder
        refreshGeneration += 1
        let generation = refreshGeneration
        isScanning = true
        // Searching the folders can take a moment, so it runs off the main thread.
        Task { @MainActor [weak self] in
            let found = await Task.detached {
                Self.discover(enabled: enabled, libraries: libraries, developerFolder: developerFolder, isMod: isMod)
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
                }
                return mod
            }
        }
    }

    private static func discover(
        enabled: [String], libraries: Set<String>, developerFolder: String, isMod: (String) -> Bool
    ) -> [Mod] {
        let fm = FileManager.default
        let enabledSet = Set(enabled)
        var found: [String] = []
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
                mod.name = parsed.fileName.replacingOccurrences(of: "_", with: " ")
                mod.fileName = parsed.fileName
                mod.nexusID = parsed.nexusID
                mod.installedVersion = parsed.version
                mod.uploadTimestamp = parsed.timestamp
            }
            if let marker = readMarker(root) {
                mod.name = marker.name
                mod.nexusID = marker.nexusID
                mod.installedVersion = marker.version
                mod.installedFileID = marker.fileID
            }
            mod.isDev = isInside(root, developerFolder)
            mod.gitRemote = gitRemote(near: root)
            mod.hasInstaller = ((try? fm.contentsOfDirectory(atPath: root)) ?? []).contains { $0.lowercased() == "fomod" }
            byRoot[root] = mod
            order.append(root)
        }
        return order.compactMap { byRoot[$0] }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
        let toCheck = mods.filter { $0.nexusID != nil }
        Task { @MainActor in
            var failures = 0
            for mod in toCheck {
                modify(mod.id) { $0.checkState = .checking }
                do {
                    let (file, installed) = try await latestFile(for: mod)
                    let outdated: Bool
                    if let installed {
                        outdated = file.id != installed
                    } else if let version = file.version, let current = mod.installedVersion,
                        current.contains(where: \.isNumber)
                    {
                        outdated = Self.isNewer(version, than: current)
                    } else {
                        outdated = false
                    }
                    modify(mod.id) {
                        $0.latestVersion = file.version
                        $0.latestFileID = file.id
                        $0.checkState = outdated ? .outdated : .upToDate
                        $0.message = nil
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
            let count = mods.filter(\.updateAvailable).count
            status =
                (count == 0 ? "No updates found" : "\(count) update\(count == 1 ? "" : "s") available")
                + " for \(toCheck.count) Nexus mod\(toCheck.count == 1 ? "" : "s")"
                + (failures == 0 ? "." : "; \(failures) could not be checked.")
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
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["x", "-y", "-bd", "-o" + destination.path, archive.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw failure("7-Zip could not extract the archive (exit code \(process.terminationStatus)).")
        }
        return destination
    }

    /// The archive's content: inside its single top-level folder if it has one.
    private static func contentRoot(_ extracted: URL) -> URL {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: extracted.path))?.filter { !$0.hasPrefix(".") }
        if let items, items.count == 1, directoryExists(extracted.appendingPathComponent(items[0]).path),
            items[0].lowercased() != "fomod"
        {
            return extracted.appendingPathComponent(items[0])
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
        guard let nexusID = mod.nexusID else { return }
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
                try await Task.detached { try Self.replace(mod, with: extracted) }.value
                let version = file.version ?? mod.latestVersion ?? mod.installedVersion ?? ""
                Self.writeMarker(Marker(nexusID: nexusID, fileID: file.id, version: version, name: mod.name), to: mod.root)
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
        guard let nexusID = Self.parseNexusID(input) else {
            status = "Enter a Nexus mod id or link, such as 49231 or nexusmods.com/morrowind/mods/49231."
            return
        }
        guard directoryExists(installLocation) else {
            status = "Choose an existing folder to install mods to."
            return
        }
        saveApiKey()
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
                let destination = (installLocation as NSString).appendingPathComponent(folder)
                guard !FileManager.default.fileExists(atPath: destination) else {
                    throw Self.failure("\(destination) already exists.")
                }
                try await Task.detached {
                    try FileManager.default.copyItem(at: Self.contentRoot(extracted), to: URL(fileURLWithPath: destination))
                }.value
                Self.writeMarker(Marker(nexusID: nexusID, fileID: file.id, version: version, name: modName), to: destination)

                // An installer's options are chosen by hand, as adding every option folder would break the mod
                let hasInstaller = directoryExists((destination as NSString).appendingPathComponent("fomod"))
                let added = hasInstaller ? [] : launcher.dataFiles.addDataDirectories(in: [destination])
                refresh()
                if hasInstaller {
                    status =
                        "Installed \(modName). It has installer options: add the folders you want on the Data Files page."
                } else if added.isEmpty {
                    status = "Installed \(modName), but found no data in it. Add its folders on the Data Files page."
                } else {
                    status = "Installed \(modName) and added \(added.count) data director\(added.count == 1 ? "y" : "ies"). Enable its plugins on the Data Files page."
                }
            } catch {
                status = "Could not install mod \(nexusID): \(error.localizedDescription)"
            }
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
#endif
