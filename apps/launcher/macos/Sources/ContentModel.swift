import Foundation

/// A content file: a game file, an addon or an .omwscripts file.
final class ContentFile: Identifiable {
    private(set) var fileName: String
    var author = ""
    // ESM::DefaultFormatVersion until a header is read
    var format = "0"
    var modified: Date?
    var path = ""
    var description = ""
    /// The files this one depends on
    var gameFiles: [String] = []
    /// Part of OpenMW, so always enabled
    var builtIn = false
    /// Enabled by a config file other than the user one, so always enabled
    var fromAnotherConfigFile = false
    private var hasGameExtension = false

    init(fileName: String) {
        self.fileName = fileName
        setFileName(fileName)
    }

    func setFileName(_ name: String) {
        fileName = name
        let lowercased = name.lowercased()
        hasGameExtension = lowercased.hasSuffix(".esm") || lowercased.hasSuffix(".omwgame")
    }

    var isGameFile: Bool { hasGameExtension && gameFiles.isEmpty }

    /// Listed by a non-user config file, but not found in any data directory
    var isMissing: Bool { path.isEmpty }

    var modifiedText: String {
        guard let modified else { return "" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        formatter.timeZone = .current
        return formatter.string(from: modified)
    }

    var toolTip: String {
        if isMissing {
            return "This file is specified in a non-user config file, but does not exist in the VFS."
        }
        var text = """
            Author: \(author)
            Format version: \(format)
            Modified: \(modifiedText)
            Path:
            \(path)

            Description:
            \(description)

            Dependencies: \(gameFiles.joined(separator: ", "))
            """
        if builtIn {
            text += "\n\nThis content file cannot be disabled because it is part of OpenMW."
        } else if fromAnotherConfigFile {
            text +=
                "\n\nThis content file cannot be disabled because it is enabled in a config file other than the user one."
        }
        return text
    }
}

struct LoadOrderError: Hashable {
    enum Code {
        case missingDependency
        case inactiveDependency
        case loadOrder
    }

    let code: Code
    let fileName: String

    var message: String {
        switch code {
        case .missingDependency: return "Unable to find dependent file: \(fileName)"
        case .inactiveDependency: return "Dependent file needs to be active: \(fileName)"
        case .loadOrder: return "This file needs to load after \(fileName)"
        }
    }
}

/// The content files found in the data directories and which of them are enabled, in load order, as
/// ContentSelectorModel::ContentModel keeps them.
final class ContentModel: ObservableObject {
    @Published private(set) var files: [ContentFile] = []
    @Published private(set) var checked: Set<ObjectIdentifier> = []
    @Published private(set) var gameFile: ContentFile?
    /// Game files offered in the game file menu, in the order found
    @Published private(set) var gameFileNames: [String] = []

    var encoding = "win1252"
    private var nonUserContent: [String] = []
    private var newFiles: [String: Bool] = [:]

    // Lookup

    func item(_ name: String) -> ContentFile? {
        let isPath = name.contains("/")
        let lowercased = name.lowercased()
        return files.first { (isPath ? $0.path : $0.fileName).lowercased() == lowercased }
    }

    func index(of file: ContentFile) -> Int? {
        files.firstIndex { $0 === file }
    }

    func isChecked(_ file: ContentFile?) -> Bool {
        guard let file else { return false }
        return file.builtIn || file.fromAnotherConfigFile || checked.contains(ObjectIdentifier(file))
    }

    func isNew(_ file: ContentFile) -> Bool {
        newFiles[file.fileName] ?? false
    }

    private func setNew(_ file: ContentFile, _ isNew: Bool) {
        newFiles[file.fileName] = isNew
    }

    private func dependsOn(_ file: ContentFile, _ name: String) -> Bool {
        file.gameFiles.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    // What a row allows, as ContentModel::flags

    enum Access {
        /// Hidden, since the game it is for is not enabled
        case none
        /// Shown, but always enabled
        case fixed
        case checkable
        case movable
    }

    func access(_ file: ContentFile) -> Access {
        if file.builtIn || file.fromAnotherConfigFile {
            return .fixed
        }
        // game files can always be checked
        if file === gameFile {
            return .checkable
        }
        // files with no dependencies can always be checked
        if file.gameFiles.isEmpty {
            return .movable
        }
        // Show the file if the game it is for is enabled. A file is visible only if its earliest found game
        // dependency is enabled.
        for dependency in files where dependency.isGameFile && dependsOn(file, dependency.fileName) {
            return isChecked(dependency) ? .movable : .none
        }
        return .none
    }

    /// The files listed as addons: everything shown except the selected game file.
    var addons: [ContentFile] {
        files.filter { $0 !== gameFile && access($0) != .none }
    }

    // Load order errors

    func loadOrderErrors(_ file: ContentFile) -> [LoadOrderError] {
        guard let row = index(of: file) else { return [] }
        var errors: [LoadOrderError] = []
        for name in file.gameFiles {
            guard let dependency = item(name) else {
                errors.append(LoadOrderError(code: .missingDependency, fileName: name))
                continue
            }
            if !isChecked(dependency) {
                errors.append(LoadOrderError(code: .inactiveDependency, fileName: name))
            }
            if let dependencyRow = index(of: dependency), row < dependencyRow {
                errors.append(LoadOrderError(code: .loadOrder, fileName: name))
            }
        }

        // Warn the user if Bloodmoon is loaded before Tribunal (Tribunal is not a hard dependency)
        if file.fileName.caseInsensitiveCompare("Bloodmoon.esm") == .orderedSame, let tribunal = item("Tribunal.esm"),
            isChecked(tribunal), let tribunalRow = index(of: tribunal), row < tribunalRow
        {
            errors.append(LoadOrderError(code: .loadOrder, fileName: "Tribunal.esm"))
        }
        return errors
    }

    func toolTip(_ file: ContentFile) -> String {
        let errors = loadOrderErrors(file)
        if errors.isEmpty {
            return file.toolTip
        }
        return errors.map(\.message).joined(separator: "\n") + "\n\n" + file.toolTip
    }

    // Scanning

    func clearFiles() {
        files = []
        checked = []
        gameFile = nil
        gameFileNames = []
    }

    static let contentExtensions = ["esp", "esm", "omwgame", "omwaddon"]

    static func containsDataFiles(_ path: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.contains { name in
            contentExtensions.contains((name as NSString).pathExtension.lowercased())
                && !directoryExists((path as NSString).appendingPathComponent(name))
        }
    }

    /// Adds the content files in a directory. A file found again replaces the earlier one, as it comes from a
    /// directory loaded later.
    func addFiles(_ path: String, newFiles areNew: Bool) {
        let extensions = Self.contentExtensions + ["omwscripts"]
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted(by: qtLess)

        var added: [ContentFile] = []
        for name in names {
            let filePath = (path as NSString).appendingPathComponent(name)
            var file = item(name) ?? added.first { $0.fileName.caseInsensitiveCompare(name) == .orderedSame }
            let isAdded = file == nil
            if let existing = file {
                // We've found the same file in a higher priority dir, update our existing entry
                existing.setFileName(name)
                existing.gameFiles = []
            } else {
                file = ContentFile(fileName: name)
            }
            let content = file!

            if name.caseInsensitiveCompare("builtin.omwscripts") == .orderedSame {
                content.builtIn = true
            }
            content.fromAnotherConfigFile = nonUserContent.contains(name.lowercased())
            let attributes = try? FileManager.default.attributesOfItem(atPath: filePath)
            content.modified = attributes?[.modificationDate] as? Date
            content.path = filePath

            if name.lowercased().hasSuffix(".omwscripts") {
                if isAdded {
                    added.append(content)
                }
                setNew(content, areNew)
                continue
            }

            do {
                let header = try Core.readContentHeader(path: filePath, encoding: encoding)
                content.author = header.author
                content.format = header.format
                content.description = header.description
                content.gameFiles = header.masters
                if isAdded {
                    added.append(content)
                }
                setNew(content, areNew)
            } catch {
                NSLog("Error reading addon file %@: %@", name, String(describing: error))
            }
        }
        files += added

        for name in files.filter(\.isGameFile).map(\.fileName) where !gameFileNames.contains(name) {
            gameFileNames.append(name)
        }
        gameFile = nil
        checked = []
    }

    /// Orders the files: built-in first, then those from other config files, then by dependency.
    func sortFiles() {
        var list = files

        // ensure built-in are first
        var firstModifiable = 0
        for index in list.indices where list[index].builtIn {
            list.insert(list.remove(at: index), at: firstModifiable)
            firstModifiable += 1
        }

        // then non-user content
        for name in nonUserContent {
            if let position = list.firstIndex(where: { $0.fileName.lowercased() == name }) {
                list.insert(list.remove(at: position), at: firstModifiable)
            } else {
                // the file is not in the VFS, and will be displayed with an error
                let missing = ContentFile(fileName: name)
                missing.fromAnotherConfigFile = true
                list.insert(missing, at: firstModifiable)
            }
            firstModifiable += 1
        }

        // For the purposes of dependency sort we'll hallucinate that Bloodmoon is dependent on Tribunal
        let tribunal = list.first { $0.fileName.caseInsensitiveCompare("Tribunal.esm") == .orderedSame }
        let bloodmoon = list.first { $0.fileName.caseInsensitiveCompare("Bloodmoon.esm") == .orderedSame }
        let sortExpansions = tribunal != nil && bloodmoon != nil

        // Dependency sort
        var moved = Set<ObjectIdentifier>()
        var i = list.count - 1
        while i > firstModifiable {
            let file = list[i]
            if !moved.contains(ObjectIdentifier(file)) {
                // All addon files are implicitly dependent on the game file so that they don't accidentally become
                // the game file
                let dependent = (firstModifiable..<i).first { j in
                    let addon = list[j]
                    return dependsOn(addon, file.fileName) || file === gameFile
                        || (sortExpansions && file === tribunal && addon === bloodmoon)
                }
                if let dependent {
                    list.insert(list.remove(at: i), at: dependent)
                    moved.insert(ObjectIdentifier(file))
                    continue
                }
            }
            i -= 1
            moved.removeAll()
        }
        files = list
    }

    func setNonUserContent(_ names: [String]) {
        nonUserContent = names.map { $0.lowercased() }
        for file in files {
            file.fromAnotherConfigFile = nonUserContent.contains(file.fileName.lowercased())
        }
        sortFiles()
    }

    // Checking

    /// Checks or unchecks a file. Checking a file checks the files it depends on; unchecking it unchecks the files
    /// that depend on it.
    @discardableResult
    func setChecked(_ file: ContentFile, _ isChecked: Bool) -> Bool {
        if file.builtIn || file.fromAnotherConfigFile {
            return false
        }
        var checked = self.checked
        if isChecked {
            checked.insert(ObjectIdentifier(file))
            for name in file.gameFiles {
                if let upstream = item(name), !self.isChecked(upstream) {
                    checked.insert(ObjectIdentifier(upstream))
                }
            }
        } else {
            checked.remove(ObjectIdentifier(file))
            for other in files where dependsOn(other, file.fileName) {
                checked.remove(ObjectIdentifier(other))
            }
        }
        self.checked = checked
        return true
    }

    func uncheckAll() {
        checked = []
    }

    /// Selects the game file, as the game file menu does.
    func selectGameFile(_ name: String?) {
        if let previous = gameFile {
            setChecked(previous, false)
        }
        let file = name.flatMap(item)
        if let file {
            setChecked(file, true)
        }
        gameFile = file
    }

    /// Checks the files in the list, and moves them into its order relative to each other. With orderOnly, only
    /// moves them.
    func setContentList(_ names: [String], orderOnly: Bool = false) {
        var previousPosition = -1
        for name in names {
            guard let file = item(name) else { continue }
            if orderOnly || setChecked(file, true) {
                // move plug-ins in visible list to match sequence of supplied filelist
                guard let position = index(of: file) else { continue }
                if position < previousPosition {
                    files.insert(files.remove(at: position), at: previousPosition)
                } else {
                    previousPosition = position
                }
            }
        }
    }

    /// Restores a content list: its game file, enabled files and the order the user arranged.
    func setProfileContent(enabledFiles: [String], order: [String]) {
        uncheckAll()

        let game = enabledFiles.lazy.compactMap(item).first { $0.isGameFile }
        selectGameFile(game?.fileName)

        if !enabledFiles.isEmpty {
            setContentList(enabledFiles)
        }

        if order.isEmpty {
            return
        }

        // files added since the order was saved go after the ones the user placed
        let current = userFilesInOrder
        func contains(_ list: [String], _ name: String) -> Bool {
            list.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        var complete: [String] = []
        for name in order where contains(current, name) && !contains(complete, name) {
            complete.append(name)
        }
        for name in current where !contains(complete, name) {
            complete.append(name)
        }
        setContentList(complete, orderOnly: true)
    }

    /// The files the user can arrange, in order.
    var userFilesInOrder: [String] {
        files.filter { !$0.builtIn && !$0.fromAnotherConfigFile }.map(\.fileName)
    }

    /// The checked files in load order.
    var checkedFiles: [ContentFile] {
        files.filter { checked.contains(ObjectIdentifier($0)) }
    }

    // Reordering

    /// Moves files to before the file at destination, or to the end if destination is nil, as dropping them in the
    /// addon list does. Files can't move above the ones that are always enabled.
    func move(_ moving: [ContentFile], before destination: ContentFile?) {
        var beginRow = destination.flatMap(index) ?? files.count
        let firstModifiable = files.firstIndex { !$0.builtIn && !$0.fromAnotherConfigFile } ?? files.count
        if beginRow < firstModifiable {
            return
        }
        var list = files
        for file in moving {
            guard let from = list.firstIndex(where: { $0 === file }) else { continue }
            var to = beginRow
            if from < beginRow {
                to -= 1
            } else if from > beginRow {
                beginRow += 1
            }
            list.insert(list.remove(at: from), at: to)
        }
        files = list
    }
}
