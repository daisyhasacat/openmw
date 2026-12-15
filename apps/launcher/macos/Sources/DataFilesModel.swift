#if os(macOS)
    import AppKit
#endif
import Foundation

/// The data files page: content lists, data directories, archives and the navigation mesh cache, as
/// Launcher::DataFilesPage handles them.
final class DataFilesModel: ObservableObject {
    static let defaultContentListName = "Default"

    static let languages: [(value: String, title: String)] = [
        ("English", "English"), ("French", "French"), ("German", "German"), ("Italian", "Italian"),
        ("Polish", "Polish"), ("Russian", "Russian"), ("Spanish", "Spanish"),
    ]

    struct Directory: Identifiable {
        let id = UUID()
        var value: SettingValue
        /// The user can move and remove it; data-local, resources/vfs and directories from other config files are
        /// fixed.
        var isEnabled = true
        var isNew = false
        var containsContent = false
        var toolTip = ""
    }

    struct Archive: Identifiable {
        let id = UUID()
        var name: String
        var value: SettingValue
        var isChecked = false
        var isEnabled = true
        var isNew = false
        var toolTip = ""
    }

    private unowned let launcher: Launcher
    private var gameSettings: GameSettings { launcher.gameSettings }
    private var launcherSettings: LauncherSettings { launcher.launcherSettings }

    let content = ContentModel()

    /// Content list names, as the content list menu offers them
    @Published private(set) var profiles: [String] = [defaultContentListName]
    @Published private(set) var currentProfile = defaultContentListName
    private var previousProfile = ""

    @Published var directories: [Directory] = []
    @Published var archives: [Archive] = []
    @Published var language = "English"

    private var dataLocal = ""
    /// Directories added since the content list was selected, which are highlighted
    private var newDataDirs: [String] = []
    /// Archives present when the content list was selected; others are highlighted
    private var knownArchives: [String] = []

    // Navigation mesh cache
    @Published var navMeshMaxSizeMiB = 2048
    @Published var navMeshRemoveUnusedTiles = true
    @Published private(set) var navMeshLog = ""
    @Published private(set) var navMeshProgress = 0
    @Published private(set) var navMeshMaxProgress = 1
    @Published private(set) var navMeshStatus: String?
    @Published private(set) var isNavMeshRunning = false
    #if os(macOS)
        private var navMeshTool: Process?
    #else
        private var navMeshJob: IOSNavMeshJob?
    #endif
    private var navMeshCancelled = false
    private var navMeshLogData = Data()
    private var navMeshMessageData = Data()
    private var navMeshProgressEnabled = true
    private var navMeshCellsCount = 0
    private var navMeshExpectedMaxProgress = 0

    /// The cells defined by the enabled content files, for the start cell suggestions
    @Published private(set) var cellNames: [String] = []
    private var reloadCellsWork: DispatchWorkItem?
    private var cellNamesFiles: [String] = []
    private let cellNamesQueue = DispatchQueue(label: "org.openmw.launcher.cellnames")

    init(launcher: Launcher) {
        self.launcher = launcher
    }

    var canDeleteProfile: Bool { currentProfile != Self.defaultContentListName }

    // Loading and saving

    func loadSettings() {
        navMeshMaxSizeMiB = Int(
            Setting<UInt64>(category: "Navigator", name: "max navmeshdb file size").value / (1024 * 1024))

        let current = launcherSettings.currentContentListName
        for profile in launcherSettings.contentLists {
            addProfile(profile, setAsCurrent: false)
        }
        // Also add the current profile, and show it even if it was shown before, since the configuration may have
        // changed.
        let profile = current.isEmpty ? currentProfile : current
        addProfile(profile, setAsCurrent: false)
        previousProfile = profile
        setProfile(previous: "", current: profile, savePrevious: false)

        if Self.languages.contains(where: { $0.value == launcherSettings.language }) {
            language = launcherSettings.language
        }
        content.encoding = gameSettings.value("encoding", default: SettingValue("win1252")).value
    }

    func saveSettings(profile: String? = nil) {
        Setting<UInt64>(category: "Navigator", name: "max navmeshdb file size").value =
            min(UInt64(max(0, navMeshMaxSizeMiB)), UInt64.max / (1024 * 1024)) * 1024 * 1024

        let profileName = profile ?? currentProfile
        let directoryList = selectedDirectories
        let files = content.checkedFiles.map(\.fileName)

        // set the value of the current profile (not necessarily the profile being saved!)
        launcherSettings.currentContentListName = currentProfile

        launcherSettings.setContentList(
            profileName,
            directories: directoryList.filter(gameSettings.isUserSetting).map(\.originalRepresentation),
            archives: selectedArchives.filter(gameSettings.isUserSetting).map(\.originalRepresentation),
            files: files, userFilesInOrder: content.userFilesInOrder)
        gameSettings.setContentList(directories: directoryList, archives: selectedArchives, files: files)

        launcherSettings.language = language
        let encoding: String
        switch language {
        case "Polish": encoding = "win1250"
        case "Russian": encoding = "win1251"
        default: encoding = "win1252"
        }
        gameSettings.setValue("encoding", SettingValue(encoding))
    }

    private var selectedDirectories: [SettingValue] {
        directories.filter(\.isEnabled).map(\.value)
    }

    private var selectedArchives: [SettingValue] {
        archives.filter(\.isChecked).map(\.value)
    }

    /// Fills the views with the data directories, archives and content files of a content list.
    private func populateFileViews(_ profile: String) {
        content.clearFiles()
        archives = []
        var directoryItems: [Directory] = []

        var directoryValues = gameSettings.dataDirectories
        let profileDirectories = launcherSettings.dataDirectoryList(profile)
        if !profileDirectories.isEmpty {
            directoryValues.removeAll(where: gameSettings.isUserSetting)
            directoryValues += profileDirectories.map { gameSettings.processPathSettingValue(SettingValue($0)) }
        }

        dataLocal = gameSettings.dataLocal
        if !dataLocal.isEmpty {
            directoryValues.insert(SettingValue(dataLocal), at: 0)
        }
        let resourcesVfs = gameSettings.resourcesVfs
        if !resourcesVfs.isEmpty {
            directoryValues.insert(SettingValue(resourcesVfs), at: 0)
        }

        var visited = Set<String>()
        for directory in directoryValues where visited.insert(directory.value).inserted {
            // add new archives present in the directory
            addArchives(from: directory.value)

            // add content files present in the directory
            let isNew = newDataDirs.contains(directory.value)
            content.addFiles(directory.value, newFiles: isNew)

            var item = Directory(value: directory, isNew: isNew)
            var toolTip: [String] = []
            if directory.value != directory.originalRepresentation {
                toolTip.append("Resolved as \(directory.value)")
            }
            if isNew {
                toolTip.append("Will be added to the current profile")
            }
            // data-local and resources/vfs are always included, as are directories from non-user config files
            if directory.value == dataLocal {
                item.isEnabled = false
                toolTip.append("This is the data-local directory and cannot be disabled")
            } else if directory.value == resourcesVfs {
                item.isEnabled = false
                toolTip.append("This directory is part of OpenMW and cannot be disabled")
            } else if !gameSettings.isUserSetting(directory) {
                item.isEnabled = false
                toolTip.append("This directory is enabled in an openmw.cfg other than the user one")
            }
            if ContentModel.containsDataFiles(directory.value) {
                item.containsContent = true
                toolTip.append("Contains content file(s)")
            }
            item.toolTip = toolTip.joined(separator: "\n")
            directoryItems.append(item)
        }
        directories = directoryItems
        content.sortFiles()

        var selected = gameSettings.archiveList
        let profileArchives = launcherSettings.archiveList(profile)
        if !profileArchives.isEmpty {
            selected.removeAll(where: gameSettings.isUserSetting)
            selected += profileArchives.map { SettingValue($0) }
        }

        // sort and tick archives according to the profile
        var row = 0
        for archive in selected {
            guard
                let oldRow = archives.firstIndex(where: {
                    $0.name.caseInsensitiveCompare(archive.value) == .orderedSame
                })
            else { continue }
            // entries may be duplicated, e.g. if a content list predated an archive being added to a non-user config
            if oldRow < row {
                continue
            }
            var item = archives.remove(at: oldRow)
            item.isChecked = true
            item.value = archive
            if !gameSettings.isUserSetting(archive) {
                item.isEnabled = false
                item.toolTip = "This archive is enabled in an openmw.cfg other than the user one"
            }
            archives.insert(item, at: row)
            row += 1
        }

        content.setNonUserContent(gameSettings.contentList.filter { !gameSettings.isUserSetting($0) }.map(\.value))
        content.setProfileContent(
            enabledFiles: launcherSettings.contentListFiles(profile), order: launcherSettings.userFilesInOrder(profile))
        contentChanged()
    }

    private func addArchives(from path: String) {
        var known = Set(archives.map { $0.name.lowercased() })
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { ["bsa", "ba2"].contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted { $0.lowercased() < $1.lowercased() }
        for name in names {
            guard Core.isArchive(path: (path as NSString).appendingPathComponent(name)),
                known.insert(name.lowercased()).inserted
            else { continue }
            archives.append(
                Archive(
                    name: name, value: SettingValue(name), isNew: !knownArchives.contains { $0.contains(name) }))
        }
    }

    // Content lists

    private func addProfile(_ profile: String, setAsCurrent: Bool) {
        if profile.isEmpty {
            return
        }
        if !profiles.contains(profile) {
            profiles.append(profile)
        }
        if setAsCurrent {
            let previous = previousProfile
            previousProfile = profile
            setProfile(previous: previous, current: profile, savePrevious: false)
        }
    }

    private func setProfile(previous: String, current: String, savePrevious: Bool) {
        // abort if no change (possibly a duplicate request)
        if previous == current {
            return
        }
        if !previous.isEmpty && savePrevious {
            saveSettings(profile: previous)
        }
        currentProfile = current
        previousProfile = current

        newDataDirs = []
        knownArchives = []
        populateFileViews(current)

        // keep the list of "old" archives to highlight new ones
        knownArchives = archives.map(\.name)
    }

    /// Switches to another content list, keeping the changes made to the current one.
    func selectProfile(_ profile: String) {
        setProfile(previous: currentProfile, current: profile, savePrevious: true)
    }

    /// Whether a name can be used for a new content list.
    func isValidNewProfileName(_ name: String) -> Bool {
        !name.isEmpty && !profiles.contains(name)
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    func newProfile(_ name: String) {
        guard isValidNewProfileName(name) else { return }
        saveSettings()
        launcherSettings.currentContentListName = name
        addProfile(name, setAsCurrent: true)
    }

    func cloneProfile(_ name: String) {
        guard isValidNewProfileName(name) else { return }
        launcherSettings.setContentList(
            name, directories: selectedDirectories.filter(gameSettings.isUserSetting).map(\.originalRepresentation),
            archives: selectedArchives.filter(gameSettings.isUserSetting).map(\.originalRepresentation),
            files: content.checkedFiles.map(\.path).filter { FileManager.default.fileExists(atPath: $0) },
            userFilesInOrder: content.userFilesInOrder)
        addProfile(name, setAsCurrent: true)
    }

    func renameProfile(_ name: String) {
        let previous = currentProfile
        guard canDeleteProfile, !name.isEmpty, name != previous, !profiles.contains(name),
            let index = profiles.firstIndex(of: previous)
        else { return }
        profiles[index] = name
        currentProfile = name
        previousProfile = name
        // Save the new profile name and remove the old one
        saveSettings()
        launcherSettings.removeContentList(previous)
    }

    func deleteProfile() {
        let profile = currentProfile
        guard canDeleteProfile, let index = profiles.firstIndex(of: profile) else { return }
        let choice = Dialog.ask(
            "Delete Content List", "Are you sure you want to delete \(profile)?", buttons: ["Delete", "Cancel"])
        guard choice == 0 else { return }

        // The Default content list can't be deleted and is always first.
        selectProfile(profiles[index - 1])
        launcherSettings.removeContentList(profile)
        profiles.removeAll { $0 == profile }
    }

    func refresh() {
        saveSettings()
        populateFileViews(currentProfile)
    }

    // Data directories

    #if os(macOS)
    /// Asks for a directory, finds the data directories in it and adds the ones chosen at row.
    func chooseDirectories(at row: Int, choose: ([String]) -> [String]?) {
        let panel = NSOpenPanel()
        panel.title = "Select Directory"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url, let rootPath = canonicalPath(url.path) else { return }

        var subdirectories: [String] = []
        Self.contentSubdirectories(rootPath, into: &subdirectories)

        // Always offer to append the root directory just in case
        if subdirectories.first != rootPath {
            subdirectories.insert(rootPath, at: 0)
        } else if subdirectories.count == 1 {
            // Nothing else looks like a content directory, so add the chosen directory
            guard !directories.contains(where: { $0.value.originalRepresentation == rootPath }) else { return }
            insertDirectories([rootPath], at: row)
            return
        }

        let candidates = subdirectories.filter { candidate in
            !directories.contains { $0.value.originalRepresentation == candidate }
        }
        guard let chosen = choose(candidates), !chosen.isEmpty else { return }
        insertDirectories(chosen, at: row)
    }
    #endif

    private func insertDirectories(_ paths: [String], at row: Int) {
        let items = paths.map { Directory(value: SettingValue($0), isNew: true) }
        directories.insert(contentsOf: items, at: min(max(row, 0), directories.count))
        newDataDirs += paths
        refresh()
    }

    /// Adds the data directories found in each of roots (the root itself if it has data, else its subdirectories that
    /// do) at the end, skipping those already listed. Returns the directories added.
    @discardableResult
    func addDataDirectories(in roots: [String]) -> [String] {
        var found: [String] = []
        for root in roots {
            Self.contentSubdirectories(canonicalPath(root) ?? root, into: &found)
        }
        var paths: [String] = []
        for path in found
        where !paths.contains(path) && !directories.contains(where: { $0.value.value == path })
        {
            paths.append(path)
        }
        if !paths.isEmpty {
            insertDirectories(paths, at: directories.count)
        }
        return paths
    }

    /// Adds dropped directories at the end.
    func addDroppedDirectories(_ urls: [URL]) {
        let paths = urls.compactMap { url -> String? in
            guard directoryExists(url.path), let path = canonicalPath(url.path),
                !directories.contains(where: { $0.value.originalRepresentation == path })
            else { return nil }
            return path
        }
        if !paths.isEmpty {
            insertDirectories(paths, at: directories.count)
        }
    }

    func removeDirectories(_ ids: Set<UUID>) {
        directories.removeAll { ids.contains($0.id) && $0.isEnabled }
        refresh()
    }

    /// Changes the selected data paths together, keeping the order of paths already in the profile.
    func setModDirectories(enabling paths: [String], disabling removedPaths: Set<String>) {
        let previousCount = directories.count
        directories.removeAll { $0.isEnabled && removedPaths.contains($0.value.value) }
        let removed = directories.count != previousCount
        var existing = Set(directories.map(\.value.value))
        let added = paths.filter { directoryExists($0) && existing.insert($0).inserted }
        if !added.isEmpty {
            insertDirectories(added, at: directories.count)
        } else if removed {
            refresh()
        }
    }

    #if os(macOS)
    struct ModRemovalConfiguration {
        let profileDirectories: [String: [(entry: String, path: String)]]
        let filenames: [String: Set<String>]
    }

    static func isInModFolder(_ path: String, folder: String) -> Bool {
        let path = cleanPath(path).lowercased()
        let folder = cleanPath(folder).lowercased()
        return path == folder || path.hasPrefix(folder + "/")
    }

    /// Record file ownership before the directories are moved, including profiles that aren't open.
    func captureModRemovalConfiguration(modDirectories: [String]) -> ModRemovalConfiguration {
        saveSettings()
        let byProfile = Dictionary(uniqueKeysWithValues: launcherSettings.contentLists.map { profile in
            let paths = launcherSettings.dataDirectoryList(profile).map { entry in
                let path = gameSettings.processPathSettingValue(SettingValue(entry)).value
                return (entry: entry, path: canonicalPath(path) ?? path)
            }
            return (profile, paths)
        })
        let paths = Set(modDirectories + directories.map(\.value.value) + byProfile.values.flatMap { $0.map(\.path) })
        let filenames = Dictionary(uniqueKeysWithValues: paths.map { path in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            return (path, Set(names.map { $0.lowercased() }))
        })
        return ModRemovalConfiguration(profileDirectories: byProfile, filenames: filenames)
    }

    func removeModConfiguration(folders: [String], from snapshot: ModRemovalConfiguration) {
        func removedPath(_ path: String) -> Bool {
            folders.contains { Self.isInModFolder(path, folder: $0) }
        }
        let removedNames = snapshot.filenames.reduce(into: Set<String>()) { names, entry in
            if removedPath(entry.key) { names.formUnion(entry.value) }
        }
        let fixed = directories.filter { !$0.isEnabled }.map(\.value.value)
        func filenames(in paths: [String]) -> Set<String> {
            paths.reduce(into: Set<String>()) { $0.formUnion(snapshot.filenames[$1] ?? []) }
        }
        func shouldRemove(_ entry: String, available: Set<String>) -> Bool {
            if entry.hasPrefix("/"), removedPath(entry) { return true }
            let name = (entry as NSString).lastPathComponent.lowercased()
            return removedNames.contains(name) && !available.contains(name)
        }

        let activeDirectories = selectedDirectories.filter { !removedPath($0.value) }
        let activeNames = filenames(in: activeDirectories.map(\.value) + fixed)
        for (profile, paths) in snapshot.profileDirectories {
            let kept = paths.filter { !removedPath($0.path) }
            let profilePaths = paths.isEmpty ? activeDirectories.map(\.value) : kept.map(\.path)
            let available = filenames(in: profilePaths + fixed)
            launcherSettings.setContentList(
                profile,
                directories: kept.map(\.entry),
                archives: launcherSettings.archiveList(profile).filter { !shouldRemove($0, available: available) },
                files: launcherSettings.contentListFiles(profile).filter { !shouldRemove($0, available: available) },
                userFilesInOrder: launcherSettings.userFilesInOrder(profile).filter { !shouldRemove($0, available: available) })
        }
        gameSettings.setContentList(
            directories: activeDirectories,
            archives: selectedArchives.filter { !gameSettings.isUserSetting($0) || !shouldRemove($0.value, available: activeNames) },
            files: launcherSettings.contentListFiles(currentProfile))
        gameSettings.forgetDataDirectories(where: removedPath)
        let groundcover = gameSettings.values("groundcover").filter(gameSettings.isUserSetting)
        gameSettings.remove("groundcover")
        for entry in groundcover.reversed() where !shouldRemove(entry.value, available: activeNames) {
            gameSettings.setMultiValue("groundcover", entry)
        }
        newDataDirs.removeAll(where: removedPath)
        populateFileViews(currentProfile)
    }
    #endif

    static let dataFileExtensions: Set<String> = ["esm", "esp", "bsa", "ba2", "omwgame", "omwaddon", "omwscripts"]
    static let dataDirectoryNames: Set<String> = [
        "animations", "bookart", "fonts", "icons", "interface", "l10n", "meshes", "music", "mygui", "scripts",
        "shaders", "sound", "splash", "strings", "textures", "trees", "video",
    ]

    /// Whether a directory holds content files or one of the directories the engine reads data from.
    static func looksLikeData(_ path: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.contains { name in
            let full = (path as NSString).appendingPathComponent(name)
            if directoryExists(full) {
                return dataDirectoryNames.contains(name.lowercased())
            }
            return dataFileExtensions.contains((name as NSString).pathExtension.lowercased())
        }
    }

    /// Finds the directories that look like data directories: the directory itself if it has content, or else its
    /// subdirectories that do.
    private static func contentSubdirectories(_ path: String, into result: inout [String]) {
        if looksLikeData(path) {
            result.append(canonicalPath(path) ?? path)
            return
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted(by: qtLess)
        for name in names where !name.hasPrefix(".") {
            let full = (path as NSString).appendingPathComponent(name)
            if directoryExists(full), let canonical = canonicalPath(full) {
                contentSubdirectories(canonical, into: &result)
            }
        }
    }

    /// Moves the selected items one step, as long as they stay below the fixed ones.
    static func move<Item: Identifiable>(
        _ items: inout [Item], selected: Set<Item.ID>, step: Int, isEnabled: (Item) -> Bool
    ) {
        var rows = items.indices.filter { selected.contains(items[$0].id) }
        if step > 0 {
            rows.reverse()
        }
        for row in rows {
            let newRow = row + step
            if newRow < 0 || newRow >= items.count || !isEnabled(items[newRow]) {
                break
            }
            items.swapAt(row, newRow)
        }
    }

    /// Reorders by drag and drop, keeping the fixed items at the top.
    static func reorder<Item>(
        _ items: inout [Item], from source: IndexSet, to destination: Int, isEnabled: (Item) -> Bool
    ) {
        items.move(fromOffsets: source, toOffset: destination)
        let fixed = items.filter { !isEnabled($0) }
        let movable = items.filter(isEnabled)
        items = fixed + movable
    }

    // Content files

    /// Call after the enabled content files change, to update the cell names.
    func contentChanged() {
        objectWillChange.send()
        reloadCellsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reloadCells() }
        reloadCellsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func reloadCells() {
        let files = content.checkedFiles.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard files != cellNamesFiles else { return }
        cellNamesFiles = files
        cellNamesQueue.async { [weak self] in
            let names = Core.cellNames(paths: files).sorted()
            DispatchQueue.main.async {
                guard let self, self.cellNamesFiles == files else { return }
                self.cellNames = names
            }
        }
    }

    // Navigation mesh cache

    func startNavMeshTool() {
        guard !isNavMeshRunning, launcher.writeSettings() else { return }
        guard gameSettings.hasMaster else {
            navMeshStatus = "Select a game file before updating the cache."
            return
        }

        navMeshCancelled = false
        navMeshLog = ""
        navMeshProgress = 0
        navMeshMaxProgress = 1
        navMeshStatus = nil
        navMeshLogData = Data()
        navMeshMessageData = Data()
        navMeshProgressEnabled = true
        navMeshCellsCount = 0
        navMeshExpectedMaxProgress = 0

        #if os(iOS)
        let job = IOSNavMeshJob { [weak self] message in
            self?.updateNavMeshProgress([message])
        }
        navMeshJob = job
        isNavMeshRunning = true
        job.run(removeUnused: navMeshRemoveUnusedTiles) { [weak self] status, error in
            guard let self else { return }
            self.navMeshJob = nil
            self.finishNavMeshUpdate(success: status == 0, full: status == 2, error: error)
        }
        #else
        var arguments = ["--write-binary-log"]
        if navMeshRemoveUnusedTiles {
            arguments.append("--remove-unused-tiles")
        }

        let output = Pipe()
        let errors = Pipe()
        let readers = DispatchGroup()
        navMeshTool = Executables.start(
            "openmw-navmeshtool", arguments: arguments,
            configure: { process in
                process.standardOutput = output
                process.standardError = errors
            },
            terminated: { [weak self] process in
                readers.notify(queue: .main) { self?.navMeshToolFinished(process) }
            })
        isNavMeshRunning = navMeshTool != nil
        guard isNavMeshRunning else {
            navMeshStatus = "Could not start the navigation mesh cache tool."
            return
        }

        // Drain both pipes concurrently and finish only after all output has been delivered.
        for (pipe, isProgress) in [(output, false), (errors, true)] {
            DispatchQueue.global(qos: .utility).async(group: readers) { [weak self] in
                let handle = pipe.fileHandleForReading
                while true {
                    let data = handle.availableData
                    guard !data.isEmpty else { break }
                    DispatchQueue.main.async { [weak self] in
                        if isProgress {
                            self?.readNavMeshMessages(data, minimumSize: 4096)
                        } else {
                            self?.readNavMeshOutput(data)
                        }
                    }
                }
            }
        }
        #endif
    }

    func cancelNavMeshTool() {
        #if os(iOS)
        if !navMeshCancelled, let job = navMeshJob {
            navMeshCancelled = true
            navMeshStatus = "Cancelling…"
            job.cancel()
        }
        #else
        if !navMeshCancelled, let process = navMeshTool, process.isRunning {
            navMeshCancelled = kill(process.processIdentifier, SIGKILL) == 0
        }
        #endif
    }

    private func readNavMeshOutput(_ data: Data) {
        navMeshLogData.append(data)
        guard let lineEnd = navMeshLogData.lastIndex(of: UInt8(ascii: "\n")) else { return }
        var text = String(decoding: navMeshLogData[navMeshLogData.startIndex..<lineEnd], as: UTF8.self)
        if text.hasSuffix("\r") {
            text.removeLast()
        }
        appendNavMeshLog(text)
        navMeshLogData = Data(navMeshLogData[navMeshLogData.index(after: lineEnd)...])
    }

    private func appendNavMeshLog(_ text: String) {
        if text.isEmpty {
            return
        }
        navMeshLog += navMeshLog.isEmpty ? text : "\n" + text
    }

    private func readNavMeshMessages(_ data: Data, minimumSize: Int) {
        guard navMeshProgressEnabled else { return }
        navMeshMessageData.append(data)
        guard !navMeshMessageData.isEmpty, navMeshMessageData.count >= minimumSize else { return }

        do {
            let (messages, consumed) = try Core.parseNavMeshMessages(navMeshMessageData)
            updateNavMeshProgress(messages)
            navMeshMessageData.removeFirst(consumed)
        } catch {
            NSLog("Failed to deserialize navmeshtool message: %@", String(describing: error))
            navMeshProgressEnabled = false
            navMeshStatus = "Failed to update progress: \(error)"
        }
    }

    private func updateNavMeshProgress(_ messages: [Core.NavMeshMessage]) {
        var cellsCount = navMeshCellsCount
        var expectedMaxProgress = navMeshExpectedMaxProgress
        var maxProgress = navMeshMaxProgress
        var progress = navMeshProgress
        for message in messages {
            switch message {
            case .expectedCells(let count):
                cellsCount = count
                maxProgress = count * 100
            case .processedCells(let count):
                progress = max(progress, count)
            case .expectedTiles(let count):
                expectedMaxProgress = cellsCount + count
                maxProgress = max(maxProgress, expectedMaxProgress)
            case .generatedTiles(let count):
                var value = cellsCount + count
                if expectedMaxProgress > 0 && expectedMaxProgress < maxProgress {
                    value += Int(
                        (Double(maxProgress - expectedMaxProgress)
                            * (Double(value) / Double(expectedMaxProgress))).rounded())
                }
                progress = max(progress, value)
            }
        }
        navMeshCellsCount = cellsCount
        navMeshExpectedMaxProgress = expectedMaxProgress
        navMeshMaxProgress = max(maxProgress, 1)
        navMeshProgress = min(progress, navMeshMaxProgress)
    }

    #if os(macOS)
    private func navMeshToolFinished(_ process: Process) {
        readNavMeshMessages(Data(), minimumSize: 0)
        appendNavMeshLog(String(decoding: navMeshLogData, as: UTF8.self))
        navMeshLogData = Data()
        navMeshTool = nil
        finishNavMeshUpdate(success: process.terminationReason == .exit && process.terminationStatus == 0)
    }
    #endif

    private func finishNavMeshUpdate(success: Bool, full: Bool = false, error: String? = nil) {
        if success {
            navMeshProgress = navMeshMaxProgress
            navMeshStatus = "Cache updated."
        } else if full {
            navMeshStatus = "The cache reached its size limit or the device ran out of storage."
        } else if navMeshCancelled {
            navMeshStatus = "Cache update cancelled."
        } else {
            #if os(iOS)
            navMeshStatus = error ?? "Cache update failed."
            #else
            navMeshStatus = "Cache update failed. See the log for details."
            #endif
        }
        isNavMeshRunning = false
    }
}
