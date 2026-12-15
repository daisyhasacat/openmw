#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
import SwiftUI
import UniformTypeIdentifiers

extension View {
    /// The space around a Data Files tab: the macOS tab view's inset, nearly none on iOS, where the lists fill the page.
    func tabPadding() -> some View {
        #if os(macOS)
            padding(8)
        #else
            padding(.top, 4)
        #endif
    }
}

/// Puts text on the clipboard.
func copyToClipboard(_ text: String) {
    #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    #else
        UIPasteboard.general.string = text
    #endif
}

#if os(macOS)
extension Dialog {
    /// Asks which of the directories to add, all unchecked to begin with. Returns nil if cancelled.
    static func chooseDirectories(_ candidates: [String]) -> [String]? {
        let alert = NSAlert()
        alert.messageText = "Select Directories"
        alert.informativeText = "These directories look like they contain data files. Check the ones to add."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let checkboxes = candidates.map { NSButton(checkboxWithTitle: $0, target: nil, action: nil) }
        let stack = NSStackView(views: checkboxes)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        let scroll = NSScrollView(
            frame: NSRect(x: 0, y: 0, width: 520, height: min(320, CGFloat(candidates.count) * 22 + 12)))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let document = NSView(frame: NSRect(origin: .zero, size: stack.fittingSize))
        stack.frame = document.bounds
        document.addSubview(stack)
        document.frame.size.width = max(document.frame.width, 500)
        scroll.documentView = document
        alert.accessoryView = scroll

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return zip(candidates, checkboxes).filter { $0.1.state == .on }.map(\.0)
    }
}
#endif

/// Asks for a content list name.
private struct NameSheet: View {
    let title: String
    let initial: String
    let isValid: (String) -> Bool
    let done: (String?) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("Content List name:", text: $name)
                .frame(width: 320)
                .onSubmit { if isValid(name) { done(name) } }
            HStack {
                Spacer()
                Button("Cancel") { done(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("OK") { done(name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid(name))
            }
        }
        .padding(20)
        .onAppear { name = initial }
    }
}

/// Matches as QSortFilterProxyModel::setFilterWildcard does: anywhere in the text, ignoring case, with * and ?.
private func matchesWildcard(_ text: String, _ filter: String) -> Bool {
    if filter.isEmpty {
        return true
    }
    var pattern = ""
    for character in filter {
        switch character {
        case "*": pattern += ".*"
        case "?": pattern += "."
        default: pattern += NSRegularExpression.escapedPattern(for: String(character))
        }
    }
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

struct DataFilesView: View {
    @ObservedObject var model: DataFilesModel
    @ObservedObject var content: ContentModel

    private enum NameRequest: Identifiable {
        case new, clone, rename
        var id: Self { self }
    }

    @State private var nameRequest: NameRequest?
    @State private var tab = 0

    #if os(macOS)
    private var layout: some View {
        VStack(spacing: 12) {
            GroupBox("Content List") {
                HStack {
                    Picker("Content List", selection: Binding(get: { model.currentProfile }, set: model.selectProfile))
                    {
                        ForEach(model.profiles, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .help("Select a content list")
                    Button {
                        nameRequest = .new
                    } label: {
                        Label("New Content List", systemImage: "plus")
                    }
                    .help("New Content List")
                    Button {
                        nameRequest = .clone
                    } label: {
                        Label("Clone Content List", systemImage: "plus.square.on.square")
                    }
                    .help("Clone Content List")
                    Button {
                        nameRequest = .rename
                    } label: {
                        Label("Rename Content List", systemImage: "pencil")
                    }
                    .help("Rename Content List")
                    .disabled(!model.canDeleteProfile)
                    Button {
                        model.deleteProfile()
                    } label: {
                        Label("Delete Content List", systemImage: "trash")
                    }
                    .help("Delete Content List")
                    .disabled(!model.canDeleteProfile)
                }
                .labelStyle(.iconOnly)
                .padding(4)
            }

            TabView(selection: $tab) {
                ContentFilesTab(model: model, content: content)
                    .tabItem { Text("Content Files") }.tag(0)
                DirectoriesTab(model: model)
                    .tabItem { Text("Data Directories") }.tag(1)
                ArchivesTab(model: model)
                    .tabItem { Text("Archive Files") }.tag(2)
                #if os(macOS)
                    NavMeshTab(model: model)
                        .tabItem { Text("Navigation Mesh Cache") }.tag(3)
                #endif
            }
        }
    }
    #else
    private var layout: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    profileMenu
                    Spacer()
                    if tab != 3 {
                        EditButton()
                    }
                }
                Picker("Data Files Section", selection: $tab) {
                    Text("Files").tag(0)
                    Text("Folders").tag(1)
                    Text("Archives").tag(2)
                    Text("Cache").tag(3)
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            Group {
                switch tab {
                case 1: DirectoriesTab(model: model)
                case 2: ArchivesTab(model: model)
                case 3: IOSNavMeshTab(model: model)
                default: ContentFilesTab(model: model, content: content)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .listStyle(.plain)
        }
    }

    /// The content list, and what can be done with it, in one compact menu.
    private var profileMenu: some View {
        Menu {
            Picker("Content List", selection: Binding(get: { model.currentProfile }, set: model.selectProfile)) {
                ForEach(model.profiles, id: \.self) { Text($0).tag($0) }
            }
            Divider()
            Button("New Content List…", systemImage: "plus") { nameRequest = .new }
            Button("Clone Content List…", systemImage: "plus.square.on.square") { nameRequest = .clone }
            Button("Rename Content List…", systemImage: "pencil") { nameRequest = .rename }
                .disabled(!model.canDeleteProfile)
            Button("Delete Content List", systemImage: "trash", role: .destructive) { model.deleteProfile() }
                .disabled(!model.canDeleteProfile)
        } label: {
            Label(model.currentProfile, systemImage: "list.bullet.rectangle")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: 320, alignment: .leading)
    }
    #endif

    var body: some View {
        layout
        .sheet(item: $nameRequest) { request in
            switch request {
            case .new:
                NameSheet(title: "New Content List", initial: "", isValid: model.isValidNewProfileName) { name in
                    nameRequest = nil
                    if let name { model.newProfile(name) }
                }
            case .clone:
                NameSheet(title: "Clone Content List", initial: "", isValid: model.isValidNewProfileName) { name in
                    nameRequest = nil
                    if let name { model.cloneProfile(name) }
                }
            case .rename:
                NameSheet(
                    title: "Rename Content List", initial: model.currentProfile,
                    isValid: { !$0.isEmpty && !model.profiles.contains($0) }
                ) { name in
                    nameRequest = nil
                    if let name { model.renameProfile(name) }
                }
            }
        }
    }
}

/// A note shown under a list, with the highlighting it refers to.
private struct HighlightNote: View {
    let subject: String

    var body: some View {
        Text("Note: \(subject) that are not part of current Content List are \(Text("highlighted").bold().italic())")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ContentFilesTab: View {
    @ObservedObject var model: DataFilesModel
    @ObservedObject var content: ContentModel
    @State private var search = ""
    @State private var selection = Set<ObjectIdentifier>()

    private var visibleFiles: [ContentFile] {
        content.addons.filter { matchesWildcard($0.fileName, search) }
    }

    var body: some View {
        VStack(spacing: 8) {
            #if os(iOS)
            VStack(spacing: 8) {
                HStack {
                    gameFilePicker
                    Spacer(minLength: 4)
                    Menu {
                        languagePicker
                        refreshButton
                    } label: {
                        Label("File Options", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                    }
                }
                searchField
            }
            .padding(.horizontal)
            #else
            HStack {
                gameFilePicker.frame(maxWidth: 260)
                searchField
                languagePicker.labelsHidden().frame(maxWidth: 120)
                refreshButton.labelStyle(.iconOnly)
            }
            #endif

            List(selection: $selection) {
                #if os(iOS)
                if content.gameFileNames.isEmpty {
                    ContentUnavailableView(
                        "No Game Files", systemImage: "externaldrive",
                        description: Text("Open Downloads to install a content profile."))
                    .listRowBackground(Color.clear)
                }
                #endif
                ForEach(visibleFiles) { file in
                    ContentFileRow(file: file, content: content) { model.contentChanged() }
                        .tag(ObjectIdentifier(file))
                        .moveDisabled(!search.isEmpty || content.access(file) != .movable)
                }
                .onMove { source, destination in
                    let files = visibleFiles
                    let moving = source.map { files[$0] }
                    content.move(moving, before: destination < files.count ? files[destination] : nil)
                    selection = []
                    model.contentChanged()
                }
            }
            .contextMenu(forSelectionType: ObjectIdentifier.self) { ids in
                Button("Check Selected") { setChecked(ids, true) }
                Button("Uncheck Selected") { setChecked(ids, false) }
                Button("Copy Path(s) to Clipboard") { copyPaths(ids) }
            } primaryAction: { ids in
                // Toggles the files activated by double click or the keyboard
                for file in files(ids) where content.access(file) != .fixed {
                    content.setChecked(file, !content.isChecked(file))
                }
                model.contentChanged()
            }

            #if os(macOS)
            HighlightNote(subject: "content files")
            #endif
        }
        .tabPadding()
    }

    private var gameFilePicker: some View {
        Picker("Game file", selection: gameFile) {
            Text("No game file").tag(String?.none)
            ForEach(content.gameFileNames, id: \.self) { Text($0).tag(String?.some($0)) }
        }
        #if os(iOS)
        .labelsHidden()
        .lineLimit(1)
        #endif
    }

    private var searchField: some View {
        TextField("Search", text: $search)
            .textFieldStyle(.roundedBorder)
    }

    private var languagePicker: some View {
        Picker("Language", selection: $model.language) {
            ForEach(DataFilesModel.languages, id: \.value) { Text($0.title).tag($0.value) }
        }
        .help("Select language used by ESM/ESP content files to allow OpenMW to detect their encoding.")
    }

    private var refreshButton: some View {
        Button("Refresh Data Files", systemImage: "arrow.clockwise") {
            model.refresh()
        }
        .help("Refresh Data Files")
    }

    private var gameFile: Binding<String?> {
        Binding(
            get: { content.gameFile?.fileName },
            set: { name in
                content.selectGameFile(name)
                model.contentChanged()
            })
    }

    private func files(_ ids: Set<ObjectIdentifier>) -> [ContentFile] {
        content.files.filter { ids.contains(ObjectIdentifier($0)) }
    }

    private func setChecked(_ ids: Set<ObjectIdentifier>, _ isChecked: Bool) {
        for file in files(ids) where content.isChecked(file) != isChecked && content.access(file) != .fixed {
            content.setChecked(file, isChecked)
        }
        model.contentChanged()
    }

    private func copyPaths(_ ids: Set<ObjectIdentifier>) {
        let paths = files(ids).map(\.path)
        guard !paths.isEmpty else { return }
        copyToClipboard(paths.joined(separator: "\n"))
    }
}

private struct ContentFileRow: View {
    let file: ContentFile
    @ObservedObject var content: ContentModel
    let changed: () -> Void

    var body: some View {
        let access = content.access(file)
        let errors = content.loadOrderErrors(file)
        HStack(spacing: 6) {
            Toggle(
                isOn: Binding(
                    get: { content.isChecked(file) },
                    set: { isChecked in
                        content.setChecked(file, isChecked)
                        changed()
                    })
            ) { EmptyView() }
            .toggleStyle(.listCheckbox)
            .disabled(access == .fixed)

            Group {
                if file.isMissing {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                } else if !errors.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
            }
            .frame(width: 18)

            Text(file.fileName)
                .bold(content.isNew(file))
                .italic(content.isNew(file))
                .foregroundStyle(access == .fixed ? .secondary : .primary)
            Spacer()
        }
        .help(content.toolTip(file))
    }
}

private struct DirectoriesTab: View {
    @ObservedObject var model: DataFilesModel
    @State private var selection = Set<UUID>()

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                List(selection: $selection) {
                    ForEach(model.directories) { directory in
                        HStack(spacing: 6) {
                            Image(systemName: "puzzlepiece.extension")
                                .opacity(directory.containsContent ? 1 : 0)
                            Text(directory.value.originalRepresentation)
                                .bold(directory.isNew)
                                .italic(directory.isNew)
                                .foregroundStyle(directory.isEnabled ? .primary : .secondary)
                                .truncationMode(.middle)
                                .lineLimit(1)
                        }
                        .help(directory.toolTip)
                        .tag(directory.id)
                        .moveDisabled(!directory.isEnabled)
                    }
                    .onMove { source, destination in
                        DataFilesModel.reorder(&model.directories, from: source, to: destination) { $0.isEnabled }
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                    loadURLs(providers) { model.addDroppedDirectories($0) }
                    return true
                }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    Button("Copy Path(s) to Clipboard") { copyPaths(ids) }
                    #if os(macOS)
                        Button("Open Path in Finder") { openPath(ids) }
                    #endif
                }

                VStack(spacing: 8) {
                    #if os(macOS)
                    Button("Append") {
                        model.chooseDirectories(at: model.directories.count, choose: Dialog.chooseDirectories)
                    }
                    .help("Scan directories for likely data directories and append them at the end of the list.")
                    Button("Insert Above") {
                        guard let row = model.directories.firstIndex(where: { selection.contains($0.id) }) else {
                            return
                        }
                        model.chooseDirectories(at: row, choose: Dialog.chooseDirectories)
                    }
                    .help("Scan directories for likely data directories and insert them above the selected position")
                    .disabled(selection.isEmpty)
                    #endif
                    Button("Move Up") {
                        DataFilesModel.move(&model.directories, selected: selection, step: -1) { $0.isEnabled }
                    }
                    .help("Move selected directory one position up")
                    Button("Move Down") {
                        DataFilesModel.move(&model.directories, selected: selection, step: 1) { $0.isEnabled }
                    }
                    .help("Move selected directory one position down")
                    Button("Remove") {
                        model.removeDirectories(selection)
                        selection = []
                    }
                    .help("Remove selected directory")
                    .disabled(selection.isEmpty)
                }
                .frame(width: 120)
                .buttonStyle(.bordered)
            }
            HighlightNote(subject: "directories")
        }
        .tabPadding()
    }

    private func copyPaths(_ ids: Set<UUID>) {
        let paths = model.directories.filter { ids.contains($0.id) }.map(\.value.originalRepresentation)
        guard !paths.isEmpty else { return }
        copyToClipboard(paths.joined(separator: "\n"))
    }

    #if os(macOS)
    private func openPath(_ ids: Set<UUID>) {
        guard let directory = model.directories.first(where: { ids.contains($0.id) }) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: directory.value.value, isDirectory: true))
    }
    #endif

    private func loadURLs(_ providers: [NSItemProvider], _ completion: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        var urls: [URL] = []
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    if let url { urls.append(url) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { completion(urls) }
    }
}

private struct ArchivesTab: View {
    @ObservedObject var model: DataFilesModel
    @State private var selection = Set<UUID>()

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                List(selection: $selection) {
                    ForEach($model.archives) { $archive in
                        HStack(spacing: 6) {
                            Toggle(isOn: $archive.isChecked) { EmptyView() }
                                .toggleStyle(.listCheckbox)
                                .disabled(!archive.isEnabled)
                            Text(archive.name)
                                .bold(archive.isNew)
                                .italic(archive.isNew)
                                .foregroundStyle(archive.isEnabled ? .primary : .secondary)
                        }
                        .help(archive.toolTip)
                        .tag(archive.id)
                        .moveDisabled(!archive.isEnabled)
                    }
                    .onMove { source, destination in
                        DataFilesModel.reorder(&model.archives, from: source, to: destination) { $0.isEnabled }
                    }
                }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    Button("Check Selected") { setChecked(ids, true) }
                    Button("Uncheck Selected") { setChecked(ids, false) }
                }

                VStack(spacing: 8) {
                    Button("Move Up") {
                        DataFilesModel.move(&model.archives, selected: selection, step: -1) { $0.isEnabled }
                    }
                    .help("Move selected archive one position up")
                    Button("Move Down") {
                        DataFilesModel.move(&model.archives, selected: selection, step: 1) { $0.isEnabled }
                    }
                    .help("Move selected archive one position down")
                }
                .frame(width: 120)
                .buttonStyle(.bordered)
            }
            HighlightNote(subject: "archives")
        }
        .tabPadding()
    }

    private func setChecked(_ ids: Set<UUID>, _ isChecked: Bool) {
        for index in model.archives.indices
        where ids.contains(model.archives[index].id) && model.archives[index].isEnabled {
            model.archives[index].isChecked = isChecked
        }
    }
}

#if os(macOS)
/// A read-only text view following the end of a log, which may be long, unless scrolled back to read.
private struct LogView: NSViewRepresentable {
    let text: String

    final class Coordinator {
        var followsEnd = true
        var observer: NSObjectProtocol?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)
        let coordinator = context.coordinator
        coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: scrollView, queue: .main
        ) { _ in
            let visible = scrollView.contentView.bounds
            coordinator.followsEnd = visible.maxY >= (scrollView.documentView?.bounds.height ?? 0) - 20
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let textView = scrollView.documentView as! NSTextView
        guard textView.string != text else { return }
        if text.isEmpty {
            context.coordinator.followsEnd = true
        }
        textView.string = text
        if context.coordinator.followsEnd {
            textView.scrollToEndOfDocument(nil)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let observer = coordinator.observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

private struct NavMeshTab: View {
    @ObservedObject var model: DataFilesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Update Cache") { model.startNavMeshTool() }
                    .help(
                        "Precompute navigation meshes for the selected content to speed up cell loading."
                    )
                    .disabled(model.isNavMeshRunning)
                Button("Cancel") { model.cancelNavMeshTool() }
                    .help("Cancel navigation mesh generation. Already processed data will be saved.")
                    .disabled(!model.isNavMeshRunning)
                ProgressView(value: Double(model.navMeshProgress), total: Double(model.navMeshMaxProgress))
                    .opacity(model.isNavMeshRunning ? 1 : 0.5)
            }
            if let status = model.navMeshStatus {
                Text(status).font(.callout)
            }
            HStack(spacing: 20) {
                Toggle("Remove Unused Tiles", isOn: $model.navMeshRemoveUnusedTiles)
                HStack {
                    Text("Max Size")
                    TextField("", value: $model.navMeshMaxSizeMiB, format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                    Text("MiB")
                }
            }
            .disabled(model.isNavMeshRunning)
            LogView(text: model.navMeshLog)
                .border(Color(nsColor: .separatorColor))
        }
        .padding(8)
    }
}
#endif


#if os(iOS)
private struct IOSNavMeshTab: View {
    @ObservedObject var model: DataFilesModel

    var body: some View {
        Form {
            Section {
                Toggle("Remove Unused Tiles", isOn: $model.navMeshRemoveUnusedTiles)
                LabeledContent("Cache Size Limit") {
                    HStack(spacing: 6) {
                        TextField("MiB", value: $model.navMeshMaxSizeMiB, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Cache size limit in MiB")
                        Text("MiB").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Navigation Mesh Cache")
            } footer: {
                Text("Precompute navigation meshes for the selected content to speed up cell loading.")
            }
            .disabled(model.isNavMeshRunning)

            Section {
                if model.isNavMeshRunning {
                    if model.navMeshMaxProgress > 1 {
                        ProgressView(value: Double(model.navMeshProgress), total: Double(model.navMeshMaxProgress))
                            .accessibilityLabel("Cache update progress")
                    } else {
                        ProgressView("Preparing cache…")
                    }
                    Button("Cancel Update", role: .cancel) { model.cancelNavMeshTool() }
                } else {
                    Button("Update Cache", systemImage: "arrow.clockwise") { model.startNavMeshTool() }
                }
                if let status = model.navMeshStatus {
                    Text(status).foregroundStyle(.secondary)
                }
            }
        }
    }
}
#endif
