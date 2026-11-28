import Foundation

/// Normalizes a path textually as QDir::cleanPath does: collapses separators and resolves "." and "..".
func cleanPath(_ path: String) -> String {
    guard !path.isEmpty else { return path }
    let absolute = path.hasPrefix("/")
    var parts: [Substring] = []
    for part in path.split(separator: "/", omittingEmptySubsequences: true) {
        if part == "." {
            continue
        }
        if part == ".." {
            if let last = parts.last, last != ".." {
                parts.removeLast()
                continue
            }
            if absolute {
                continue
            }
        }
        parts.append(part)
    }
    let joined = parts.joined(separator: "/")
    if absolute {
        return "/" + joined
    }
    return joined.isEmpty ? "." : joined
}

/// launcher.cfg: the content lists (profiles) and the launcher's own state, as Config::LauncherSettings keeps them.
final class LauncherSettings {
    static let fileName = "launcher.cfg"

    typealias UnknownKeys = [(key: String, value: String)]

    struct MainWindow {
        var width = 0
        var height = 0
        var posX = 0
        var posY = 0
    }

    struct Profile {
        var archives: [String] = []
        var data: [String] = []
        var content: [String] = []
        var userFilesInOrder: [String] = []
    }

    // [Settings]
    var language = ""
    private var settingsUnknown: UnknownKeys = []
    // [Profiles]
    var currentContentListName = ""
    private var profiles: [String: Profile] = [:]
    private var profilesUnknown: UnknownKeys = []
    // [General]
    private(set) var isFirstRun = true
    var mainWindow = MainWindow()
    private var generalUnknown: UnknownKeys = []
    // [Importer]
    var importContentSetup = true
    var importFontSetup = true
    private var importerUnknown: UnknownKeys = []
    /// Sections this version does not know at all, written back as read
    private var unknownSections: [String: UnknownKeys] = [:]

    func resetFirstRun() {
        isFirstRun = false
    }

    func clear() {
        language = ""
        settingsUnknown = []
        currentContentListName = ""
        profiles = [:]
        profilesUnknown = []
        isFirstRun = true
        mainWindow = MainWindow()
        generalUnknown = []
        importContentSetup = true
        importFontSetup = true
        importerUnknown = []
        unknownSections = [:]
    }

    /// The names of all content lists.
    var contentLists: [String] { profiles.keys.sorted(by: qtLess) }

    func dataDirectoryList(_ name: String) -> [String] { profiles[name]?.data ?? [] }
    func archiveList(_ name: String) -> [String] { profiles[name]?.archives ?? [] }
    func contentListFiles(_ name: String) -> [String] { profiles[name]?.content ?? [] }
    func userFilesInOrder(_ name: String) -> [String] { profiles[name]?.userFilesInOrder ?? [] }

    /// Creates a content list, or replaces one.
    func setContentList(
        _ name: String, directories: [String], archives: [String], files: [String], userFilesInOrder: [String]
    ) {
        profiles[name] = Profile(
            archives: archives, data: directories, content: files, userFilesInOrder: userFilesInOrder)
    }

    func removeContentList(_ name: String) {
        profiles[name] = nil
        profilesUnknown.removeAll { entry in
            guard let separator = entry.key.lastIndex(of: "/") else { return false }
            return entry.key[..<separator] == name
        }
    }

    /// Selects the content list matching openmw.cfg, creating one if necessary.
    func setContentList(from gameSettings: GameSettings) {
        var directories = gameSettings.dataDirectories.filter { gameSettings.isUserSetting($0) }
        // archives and content files aren't preprocessed, so we don't need to track their original form
        let archives = gameSettings.archiveList.filter { gameSettings.isUserSetting($0) }.map(\.value)
        let files = gameSettings.contentList.filter { gameSettings.isUserSetting($0) }.map(\.value)

        // if openmw.cfg has no content, exit so we don't create an empty content list.
        if directories.isEmpty || files.isEmpty {
            return
        }

        // local data directory and resources/vfs are not part of any profile
        let resourcesVfs = gameSettings.resourcesVfs
        let dataLocal = gameSettings.dataLocal
        directories.removeAll { $0.value == resourcesVfs || $0.value == dataLocal }

        // if any existing profile in launcher matches the content list, make that profile the default
        func sameDirectory(_ directory: SettingValue, _ listDirectory: String) -> Bool {
            directory.originalRepresentation == listDirectory
                || cleanPath(directory.originalRepresentation) == cleanPath(listDirectory)
        }
        func sameFiles(_ left: [String], _ right: [String]) -> Bool {
            left.count == right.count && zip(left, right).allSatisfy { $0.lowercased() == $1.lowercased() }
        }
        for name in contentLists {
            let listDirectories = dataDirectoryList(name)
            guard directories.count == listDirectories.count,
                zip(directories, listDirectories).allSatisfy(sameDirectory),
                sameFiles(files, contentListFiles(name)), sameFiles(archives, archiveList(name))
            else { continue }
            currentContentListName = name
            return
        }

        // otherwise, add content list
        let name = Self.makeNewContentListName()
        currentContentListName = name
        setContentList(
            name, directories: directories.map(\.originalRepresentation), archives: archives, files: files,
            userFilesInOrder: [])
    }

    /// The date and time, as YYYY-MM-DDThh:mm:ss
    private static func makeNewContentListName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: Date())
    }

    // Reading

    private static let sectionPattern = Pattern(#"^\[([^\]]+)\]$"#)
    private static let keyPattern = Pattern(#"^([^=]+)\s*=\s*(.+)$"#)

    func readFile(_ text: String) {
        var section = ""
        for line in readLines(text) where !line.isEmpty && !line.hasPrefix("#") {
            if let match = Self.sectionPattern.match(line) {
                section = match[1]
                continue
            }
            if section.isEmpty {
                continue
            }
            guard let match = Self.keyPattern.match(line) else { continue }
            let key = match[1].trimmed
            let value = match[2].trimmed
            if !setValue(section: section, key: key, value: value) {
                NSLog("Invalid value in the launcher config file: section: %@ key: %@ value: %@", section, key, value)
            }
        }
    }

    private func setValue(section: String, key: String, value: String) -> Bool {
        switch section {
        case "Settings":
            if key == "language" {
                language = value
            } else {
                settingsUnknown.append((key, value))
            }
            return true
        case "Profiles":
            if key == "currentprofile" {
                currentContentListName = value
            } else if !setProfilePart(key: key, value: value) {
                profilesUnknown.append((key, value))
            }
            return true
        case "General":
            switch key {
            case "firstrun": return parseBool(value) { isFirstRun = $0 }
            case "MainWindow/width": return parseInt(value) { mainWindow.width = $0 }
            case "MainWindow/height": return parseInt(value) { mainWindow.height = $0 }
            case "MainWindow/posx": return parseInt(value) { mainWindow.posX = $0 }
            case "MainWindow/posy": return parseInt(value) { mainWindow.posY = $0 }
            default:
                generalUnknown.append((key, value))
                return true
            }
        case "Importer":
            switch key {
            case "importcontentsetup": return parseBool(value) { importContentSetup = $0 }
            case "importfontsetup": return parseBool(value) { importFontSetup = $0 }
            default:
                importerUnknown.append((key, value))
                return true
            }
        default:
            unknownSections[section, default: []].append((key, value))
            return true
        }
    }

    private func parseBool(_ value: String, _ assign: (Bool) -> Void) -> Bool {
        switch value {
        case "true": assign(true)
        case "false": assign(false)
        default: return false
        }
        return true
    }

    private func parseInt(_ value: String, _ assign: (Int) -> Void) -> Bool {
        guard let number = Int32(value.trimmed) else { return false }
        assign(Int(number))
        return true
    }

    private func setProfilePart(key: String, value: String) -> Bool {
        guard let separator = key.lastIndex(of: "/") else { return false }
        let name = String(key[..<separator])
        switch key[key.index(after: separator)...] {
        case "fallback-archive": profiles[name, default: Profile()].archives.append(value)
        case "data": profiles[name, default: Profile()].data.append(value)
        case "order": profiles[name, default: Profile()].userFilesInOrder.append(value)
        case "content": profiles[name, default: Profile()].content.append(value)
        default: return false
        }
        return true
    }

    // Writing

    func writeFile() -> String {
        var output = ""
        func section(_ name: String) { output += "\n[\(name)]\n" }
        func line(_ key: String, _ value: String) { output += "\(key)=\(value)\n" }
        func unknown(_ keys: UnknownKeys) { keys.forEach { line($0.key, $0.value) } }

        section("Settings")
        line("language", language)
        unknown(settingsUnknown)

        section("Profiles")
        line("currentprofile", currentContentListName)
        for name in contentLists.reversed() {
            let profile = profiles[name]!
            profile.archives.forEach { line(name + "/fallback-archive", $0) }
            profile.data.forEach { line(name + "/data", $0) }
            profile.content.forEach { line(name + "/content", $0) }
            profile.userFilesInOrder.forEach { line(name + "/order", $0) }
        }
        unknown(profilesUnknown)

        section("General")
        line("firstrun", isFirstRun ? "true" : "false")
        line("MainWindow/width", String(mainWindow.width))
        line("MainWindow/posy", String(mainWindow.posY))
        line("MainWindow/posx", String(mainWindow.posX))
        line("MainWindow/height", String(mainWindow.height))
        unknown(generalUnknown)

        section("Importer")
        line("importcontentsetup", importContentSetup ? "true" : "false")
        line("importfontsetup", importFontSetup ? "true" : "false")
        unknown(importerUnknown)

        for name in unknownSections.keys.sorted(by: qtLess) {
            output += "\n[\(name)]\n"
            unknown(unknownSections[name]!)
        }
        return output
    }
}
