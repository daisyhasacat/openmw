import Foundation

/// A value from openmw.cfg.
struct SettingValue: Hashable {
    var value: String
    /// The value as found in openmw.cfg, such as a relative path with a ?slug?
    var originalRepresentation: String
    /// The directory of the openmw.cfg it came from, to resolve relative paths
    var context: String

    init(_ value: String, originalRepresentation: String? = nil, context: String = "") {
        self.value = value
        self.originalRepresentation = originalRepresentation ?? value
        self.context = context
    }
}

/// Orders strings as QString does, by UTF-16 code units.
func qtLess(_ left: String, _ right: String) -> Bool {
    left.utf16.lexicographicallyPrecedes(right.utf16)
}

/// The multi-map openmw.cfg values are kept in, iterating as QMultiMap does: by key, and within a key from the most
/// recently inserted value.
struct SettingsMap: Equatable {
    private var storage: [String: [SettingValue]] = [:]

    var isEmpty: Bool { storage.isEmpty }

    var keys: [String] { storage.keys.sorted(by: qtLess) }

    /// Every value in iteration order.
    var entries: [(key: String, value: SettingValue)] {
        keys.flatMap { key in storage[key]!.map { (key: key, value: $0) } }
    }

    func values(_ key: String) -> [SettingValue] { storage[key] ?? [] }

    func value(_ key: String) -> SettingValue? { storage[key]?.first }

    func contains(_ key: String) -> Bool { storage[key] != nil }

    mutating func insert(_ key: String, _ value: SettingValue) {
        storage[key, default: []].insert(value, at: 0)
    }

    mutating func remove(_ key: String) {
        storage[key] = nil
    }

    mutating func removeAll(_ key: String, where shouldRemove: (SettingValue) -> Bool) {
        guard var values = storage[key] else { return }
        values.removeAll(where: shouldRemove)
        storage[key] = values.isEmpty ? nil : values
    }

    /// Adds other's values, ahead of this map's values for the same key, as QMultiMap::unite does.
    mutating func unite(_ other: SettingsMap) {
        for (key, values) in other.storage {
            storage[key] = values + (storage[key] ?? [])
        }
    }
}

/// Regular expression matching in the manner of QRegularExpression.
struct Pattern {
    private let expression: NSRegularExpression

    init(_ pattern: String) {
        expression = try! NSRegularExpression(pattern: pattern)
    }

    /// The captured groups of the first match, with the whole match at index 0, or nil without a match.
    func match(_ string: String) -> [String]? {
        let range = NSRange(string.startIndex..., in: string)
        guard let result = expression.firstMatch(in: string, range: range) else { return nil }
        return (0..<result.numberOfRanges).map { index in
            let captured = result.range(at: index)
            guard captured.location != NSNotFound, let swiftRange = Range(captured, in: string) else { return "" }
            return String(string[swiftRange])
        }
    }

    func matches(_ string: String) -> Bool { match(string) != nil }
}

extension String {
    /// Removes leading and trailing whitespace, as QString::trimmed does.
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Splits text into lines as QTextStream::readLine does: without the line ends, and with a last line only if it is
/// not empty.
func readLines(_ text: String) -> [String] {
    var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    if lines.last == "" {
        lines.removeLast()
    }
    return lines
}

/// Returns the canonical path of an existing file or directory, resolving symbolic links, as QDir::canonicalPath
/// does, or nil if it does not exist.
func canonicalPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

func directoryExists(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
}

/// The settings in the openmw.cfg files, as Config::GameSettings keeps them for the Qt launcher.
final class GameSettings {
    static let archiveKey = "fallback-archive"
    static let contentKey = "content"
    static let directoryKey = "data"

    // Keys whose values accumulate across files rather than replace each other
    private static let composingKeys: Set<String> = [
        "config", "replace", "data", "fallback-archive", "content", "groundcover", "fallback",
    ]
    // Keys holding paths, which are quoted with & as the escape character
    private static let pathKeys: Set<String> = [
        "config", "user-data", "resources", "data", "data-local", "load-savegame",
    ]

    private(set) var settings = SettingsMap()
    private(set) var userSettings = SettingsMap()
    private var contexts: [String] = []
    private var dataDirs: [SettingValue] = []
    private(set) var dataLocal = ""

    func value(_ key: String, default defaultValue: SettingValue = SettingValue("")) -> SettingValue {
        settings.value(key) ?? defaultValue
    }

    func setValue(_ key: String, _ value: SettingValue) {
        remove(key)
        settings.insert(key, value)
        if isUserSetting(value) {
            userSettings.insert(key, value)
        }
    }

    func setMultiValue(_ key: String, _ value: SettingValue) {
        if !settings.values(key).contains(value) {
            settings.insert(key, value)
        }
        if isUserSetting(value) && !userSettings.values(key).contains(value) {
            userSettings.insert(key, value)
        }
    }

    func remove(_ key: String) {
        settings.removeAll(key) { isUserSetting($0) }
        userSettings.remove(key)
    }

    func values(_ key: String, default defaultValues: [SettingValue] = []) -> [SettingValue] {
        let values = settings.values(key)
        return values.isEmpty ? defaultValues : values
    }

    func containsValue(_ key: String, _ value: String) -> Bool {
        settings.values(key).contains { $0.value == value }
    }

    /// The data directories that exist, in the order they load.
    var dataDirectories: [SettingValue] { dataDirs.reversed() }

    /// Drops deleted paths from the list of directories resolved when the configuration was read.
    func forgetDataDirectories(where wasDeleted: (String) -> Bool) {
        dataDirs.removeAll { wasDeleted($0.value) }
    }

    var archiveList: [SettingValue] { values(Self.archiveKey).reversed() }

    var contentList: [SettingValue] { values(Self.contentKey).reversed() }

    var userContext: String { contexts.last ?? "" }

    func isUserSetting(_ value: SettingValue) -> Bool {
        value.context.isEmpty || value.context == userContext
    }

    var resourcesVfs: String {
        let resources = value("resources", default: SettingValue("./resources")).value + "/vfs"
        return canonicalPath(resources) ?? ""
    }

    var hasMaster: Bool {
        settings.values(Self.contentKey).contains {
            let name = $0.value.lowercased()
            return name.hasSuffix(".omwgame") || name.hasSuffix(".esm")
        }
    }

    func setContentList(directories: [SettingValue], archives: [SettingValue], files: [String]) {
        remove(Self.directoryKey)
        directories.forEach { setMultiValue(Self.directoryKey, $0) }
        remove(Self.archiveKey)
        archives.forEach { setMultiValue(Self.archiveKey, $0) }
        remove(Self.contentKey)
        files.forEach { setMultiValue(Self.contentKey, SettingValue($0)) }
    }

    func processPathSettingValue(_ value: SettingValue) -> SettingValue {
        let basePath = value.context.isEmpty ? userContext : value.context
        return SettingValue(
            Core.processPath(value.value, basePath: basePath), originalRepresentation: value.originalRepresentation,
            context: value.context)
    }

    func clear() {
        settings = SettingsMap()
        userSettings = SettingsMap()
        contexts = []
        dataDirs = []
        dataLocal = ""
    }

    // Reading

    func readFile(_ text: String, context: String, ignoreContent: Bool = false) {
        settings = readFile(text, into: settings, context: context, ignoreContent: ignoreContent)
        validatePaths()
        contexts.append(context)
    }

    func readUserFile(_ text: String, context: String, ignoreContent: Bool = false) {
        userSettings = readFile(text, into: userSettings, context: context, ignoreContent: ignoreContent)
        validatePaths()
    }

    private static let replacePattern = Pattern(#"^\s*replace\s*=\s*(.+)$"#)
    private static let keyPattern = Pattern(#"^([^=]+)\s*=\s*(.+)$"#)

    /// Returns map with the settings of an openmw.cfg added.
    private func readFile(_ text: String, into map: SettingsMap, context: String, ignoreContent: Bool = false)
        -> SettingsMap
    {
        var map = map
        let lines = readLines(text)
        var cache = SettingsMap()

        // Replace composing entries with a replace= line
        for line in lines where !line.isEmpty && !line.hasPrefix("#") {
            if let match = Self.replacePattern.match(line) {
                let key = match[1].trimmed
                if Self.composingKeys.contains(key) {
                    map.remove(key)
                }
            }
        }

        for line in lines where !line.isEmpty && !line.hasPrefix("#") {
            guard let match = Self.keyPattern.match(line) else { continue }
            let key = match[1].trimmed
            var value = SettingValue(match[2].trimmed, context: context)

            // Don't remove composing entries
            if !Self.composingKeys.contains(key) {
                map.remove(key)
            }

            if Self.pathKeys.contains(key) {
                // Paths are quoted as boost::io::quoted does, with & as the escape character.
                if value.value.first == "\"" {
                    var unquoted = ""
                    var characters = value.value.dropFirst().makeIterator()
                    while var character = characters.next() {
                        if character == "&" {
                            guard let escaped = characters.next() else { break }
                            character = escaped
                        } else if character == "\"" {
                            break
                        }
                        unquoted.append(character)
                    }
                    value.value = unquoted
                    value.originalRepresentation = unquoted
                }
                value = processPathSettingValue(value)
            }
            if ignoreContent && (key == "content" || key == "data") {
                continue
            }

            if !cache.values(key).contains(where: { $0.value == value.value })
                && !map.values(key).contains(where: { $0.value == value.value })
            {
                cache.insert(key, value)
            }
        }

        if map.isEmpty {
            return cache
        }
        map.unite(cache)
        return map
    }

    private func validatePaths() {
        dataDirs = settings.values("data").compactMap { dir in
            guard directoryExists(dir.value), let canonical = canonicalPath(dir.value) else { return nil }
            var copy = dir
            copy.value = canonical
            return copy
        }

        let local = settings.value("data-local")?.value ?? ""
        if !local.isEmpty, directoryExists(local), let canonical = canonicalPath(local) {
            dataLocal = canonical
        }
    }

    // Writing

    private static func quotedPath(_ value: String) -> String {
        var result = "\""
        for character in value {
            if character == "\"" || character == "&" {
                result.append("&")
            }
            result.append(character)
        }
        return result + "\""
    }

    /// The lines for the user settings, in the order they are written.
    private var userSettingLines: [String] {
        // Iterate in reverse order to preserve insertion order
        userSettings.entries.reversed().map { entry in
            if Self.pathKeys.contains(entry.key) {
                return entry.key + "=" + Self.quotedPath(entry.value.originalRepresentation)
            }
            return entry.key + "=" + entry.value.originalRepresentation
        }
    }

    func writeFile() -> String {
        userSettingLines.map { $0 + "\n" }.joined()
    }

    private static let orderedLinePatterns = [
        "fallback-archive", "fallback", "data", "data-local", "resources", "groundcover", "content",
    ].map { Pattern(#"^\s*"# + $0 + #"\s*="#) }
    private static let settingPattern = Pattern(#"^([^=]+)\s*=\s*(.+?)\s*$"#)
    private static let commentPattern = Pattern(#"^\s*#"#)
    private static let removedContentPattern = Pattern(#"^##content\s*="#)
    private static let contentPattern = Pattern(#"^\s*content\s*="#)

    private static func isOrderedLine(_ line: String) -> Bool {
        orderedLinePatterns.contains { $0.matches(line) }
    }

    /// Returns the user openmw.cfg's new contents, keeping the comments of the existing file as
    /// Config::GameSettings::writeFileWithComments does, or nil if the file already holds the user settings.
    ///
    /// - Lines beginning with '#' and empty lines are comments for the setting below them.
    /// - A line whose key and value match a user setting is replaced by it; a line whose key only matches loses its
    ///   comments.
    /// - User settings without a line are added at the end.
    /// - Removed content items are kept as comments if they had any. Content lines prefixed with '##' are
    ///   considered previously removed.
    func writeFileWithComments(existing: String, directory: String) throws -> String? {
        var fileCopy: [String?] = readLines(existing)

        // empty file, no comments to keep
        if fileCopy.isEmpty {
            return writeFile()
        }

        let existingSettings = readFile(existing, into: SettingsMap(), context: directory)
        validatePaths()
        let existingEntries = existingSettings.entries
        let userEntries = userSettings.entries
        if existingEntries.map(\.key) == userEntries.map(\.key)
            && existingEntries.map(\.value.originalRepresentation) == userEntries.map(\.value.originalRepresentation)
        {
            // The existing file already contains what we need, don't risk scrambling comments and formatting
            return nil
        }

        var comments: [String] = []
        var commentStart = fileCopy.count
        var commentsMap: [String: [String]] = [:]
        for index in fileCopy.indices {
            let line = fileCopy[index]!
            if Self.isOrderedLine(line) {
                // save in a separate map of comments keyed by "ordered" line
                if !comments.isEmpty, let match = Self.settingPattern.match(line) {
                    commentsMap[match[1] + "=" + match[2]] = comments
                    comments.removeAll()
                    commentStart = fileCopy.count
                }
                fileCopy[index] = nil  // "ordered" lines to be removed later
            } else if line.isEmpty || Self.commentPattern.matches(line) {
                // comment line, save in temp buffer
                if comments.isEmpty {
                    commentStart = index
                }

                // special removed content processing
                if Self.removedContentPattern.matches(line) {
                    if !comments.isEmpty {
                        commentsMap[line] = comments
                        comments.removeAll()
                        commentStart = fileCopy.count
                    }
                } else {
                    comments.append(line)
                }

                fileCopy[index] = nil  // assume to be deleted later
            } else {
                let match = Self.settingPattern.match(line)

                // blank or non-"ordered" line, write saved comments
                if !comments.isEmpty, let match, userSettings.contains(match[1]) {
                    if commentStart == fileCopy.count {
                        throw Core.Failure(
                            description:
                                "Config::GameSettings: failed to parse settings - iterator is past of end of settings file"
                        )
                    }
                    for comment in comments {
                        fileCopy[commentStart] = comment
                        commentStart += 1
                    }
                    comments.removeAll()
                    commentStart = fileCopy.count
                }

                // look for a key in the line
                guard let match else {
                    // no key or no value found in line, replace with a null string which will be removed later
                    fileCopy[index] = nil
                    comments.removeAll()
                    commentStart = fileCopy.count
                    continue
                }

                // look for a matching key in user settings
                fileCopy[index] = nil  // assume no match
                let key = match[1]
                let keyValue = match[1] + "=" + match[2]
                for value in userSettings.values(key) {
                    let settingLine = key + "=" + value.originalRepresentation
                    if let keyMatch = Self.settingPattern.match(settingLine),
                        keyMatch[1] + "=" + keyMatch[2] == keyValue
                    {
                        fileCopy[index] = settingLine
                        break
                    }
                }
            }
        }

        var output = ""

        // comments at top of file
        for line in fileCopy {
            if let line, Self.commentPattern.matches(line) {
                output += line + "\n"
            }
        }

        for settingLine in userSettingLines {
            if let match = Self.settingPattern.match(settingLine) {
                var key = match[1] + "=" + match[2]
                // check if previous removed content item with comments
                if commentsMap[key] == nil {
                    key = "##" + key
                }
                if let lines = commentsMap.removeValue(forKey: key) {
                    for line in lines {
                        output += line + "\n"
                    }
                }
            }
            output += settingLine + "\n"
        }

        // flush any removed settings
        for key in commentsMap.keys.sorted(by: qtLess) where Self.contentPattern.matches(key) {
            for line in commentsMap[key]! {
                output += line + "\n"
            }
            // mark the content line entry for future processing
            output += "##" + key + "\n"
        }

        // flush any end comments
        for comment in comments {
            output += comment + "\n"
        }

        return output
    }
}
