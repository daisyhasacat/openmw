#if os(macOS)
import SwiftUI

struct ModsView: View {
    @ObservedObject var model: ModsModel
    @State private var selection: Set<ModsModel.Mod.ID> = []
    @State private var installInput = ""
    @State private var filter = Filter.all
    @State private var search = ""
    @State private var directorySelection: DirectorySelection?
    /// Mods in the developer folder are hidden unless asked for, or the Dev filter is chosen.
    @State private var showDev = false

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case enabled = "Enabled"
        case disabled = "Not Enabled"
        case nexus = "Nexus"
        case dev = "Dev"
        case updates = "Updates"
        case old = "Old Versions"
        case unlinked = "Unlinked"

        var id: String { rawValue }

        func includes(_ mod: ModsModel.Mod) -> Bool {
            switch self {
            case .all: return true
            case .enabled: return mod.isEnabled
            case .disabled: return !mod.isEnabled
            case .nexus: return mod.nexusID != nil
            case .dev: return mod.isDev
            case .updates: return mod.updateAvailable
            case .old: return mod.isOldVersion || !mod.backups.isEmpty
            case .unlinked: return !mod.isLinked
            }
        }
    }

    private func isShown(_ mod: ModsModel.Mod, by filter: Filter) -> Bool {
        filter.includes(mod) && (showDev || filter == .dev || !mod.isDev)
    }

    private var shownMods: [ModsModel.Mod] {
        let query = search.trimmed
        return model.mods.filter { mod in
            isShown(mod, by: filter)
                && (query.isEmpty || mod.name.localizedCaseInsensitiveContains(query)
                    || (mod.detail?.localizedCaseInsensitiveContains(query) ?? false)
                    || mod.root.localizedCaseInsensitiveContains(query))
        }
    }

    private var selectedMods: [ModsModel.Mod] {
        shownMods.filter { selection.contains($0.id) }
    }

    private func canDelete(_ mods: [ModsModel.Mod]) -> Bool {
        !mods.isEmpty && !model.isScanning && !model.isInstalling && !model.isChecking
            && !mods.contains(where: \.isBusy)
    }

    private func editDirectories(for mods: [ModsModel.Mod], setup: Bool = false) {
        directorySelection = DirectorySelection(mods: mods, fixed: model.fixedDataDirectories, setup: setup)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                LabeledContent("Nexus Mods API Key") {
                    HStack {
                        SecureField("", text: $model.apiKey, prompt: Text("From nexusmods.com, Site Preferences → API Keys"))
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { model.validateKey() }
                        Button("Validate") { model.validateKey() }
                            .disabled(model.apiKey.trimmed.isEmpty)
                    }
                }
                if let keyStatus = model.keyStatus {
                    Text(keyStatus).foregroundStyle(.secondary)
                }
                LabeledContent("Install Mod") {
                    HStack {
                        TextField("", text: $installInput, prompt: Text("Nexus mod id or link"))
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(install)
                        Button("Install", action: install)
                            .disabled(installInput.trimmed.isEmpty || model.isInstalling)
                        Button("From Archive…") { model.installArchive() }
                            .disabled(model.isInstalling)
                    }
                }
                folderRow(
                    "Mods Folder", model.installLocation, help: "New mods are installed here, and mods in it are listed",
                    choose: model.chooseInstallLocation)
                folderRow(
                    "Developer Folder", model.developerFolder,
                    help: "Mods in this folder are listed as being developed, with a link to their repository",
                    choose: model.chooseDeveloperFolder)
            }

            HStack {
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases) { filter in
                        Text("\(filter.rawValue) (\(model.mods.filter { isShown($0, by: filter) }.count))").tag(filter)
                    }
                }
                .labelsHidden()
                .fixedSize()
                TextField("", text: $search, prompt: Text("Search"))
                    .textFieldStyle(.roundedBorder)
                Toggle("Show Development Mods", isOn: $showDev)
                    .fixedSize()
                    .help("Show the mods in the developer folder in every list, not only under Dev")
                Button("Data Directories…") { editDirectories(for: selectedMods) }
                    .disabled(selectedMods.isEmpty || model.isScanning)
                    .help("Enable or disable data directories for the selected mods")
            }

            Table(shownMods, selection: $selection) {
                TableColumn("Mod") { mod in
                    nameCell(mod)
                }
                .width(min: 180, ideal: 300)
                TableColumn("Installed") { mod in
                    Text(mod.installedVersion ?? "—")
                        .foregroundStyle(mod.checkState == .upToDate ? .green : .secondary)
                        .help(mod.checkState == .upToDate ? "The latest version is installed" : "")
                }
                .width(min: 60, ideal: 80, max: 120)
                TableColumn("Latest") { mod in
                    latest(mod)
                }
                .width(min: 90, ideal: 130, max: 170)
                TableColumn("Links") { mod in
                    links(mod)
                }
                .width(min: 120, ideal: 140, max: 170)
                TableColumn("") { mod in
                    action(mod)
                }
                .width(min: 80, ideal: 90, max: 110)
            }
            .contextMenu(forSelectionType: ModsModel.Mod.ID.self) { ids in
                let mods = shownMods.filter { ids.contains($0.id) }
                if !mods.isEmpty {
                    Button("Data Directories…") { editDirectories(for: mods) }
                        .disabled(model.isScanning)
                }
                if mods.count == 1, let mod = mods.first {
                    if mod.canRunFomodSetup && mod.updateAvailable {
                        Button("Update") { model.update(mod) }
                            .disabled(mod.isBusy || model.isInstalling)
                    }
                    Button("Show in Finder") { model.reveal(mod) }
                    if let url = mod.nexusFilesURL {
                        Button("Open Nexus Files Page") { model.open(url) }
                    }
                    if let remote = mod.gitRemote {
                        Button("Open Repository") { model.open(remote) }
                    }
                    Divider()
                    Button(mod.isLinked ? "Change Link…" : "Set Link…") { model.editLink(mod) }
                    if mod.nexusID != nil && mod.latestVersion != nil && mod.checkState != .upToDate {
                        Button("Mark as Up to Date") { model.markUpToDate(mod) }
                    }
                }
                if !mods.isEmpty {
                    Divider()
                    Button("Delete Mods…", role: .destructive) { model.deleteMods(mods) }
                        .disabled(!canDelete(mods))
                }
            }

            HStack {
                if model.isChecking || model.isInstalling || model.isScanning {
                    ProgressView().controlSize(.small)
                }
                Text(model.status ?? summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                Button("Delete…", role: .destructive) { model.deleteMods(selectedMods) }
                    .disabled(!canDelete(selectedMods))
                    .help("Move selected mod folders to the Trash and remove their configuration")
                let old = model.oldVersionPaths.count
                if old > 0 {
                    Button("Remove Old Versions (\(old))") { model.removeOldVersions() }
                        .disabled(model.isScanning)
                        .help("Move update backups and older copies of mods that are not enabled to the Trash")
                }
                Button("Refresh") { model.refresh() }
                Button("Check for Updates") { model.checkUpdates() }
                    .disabled(model.isChecking || model.apiKey.trimmed.isEmpty)
            }
        }
        .onAppear { model.pageAppeared() }
        .sheet(isPresented: Binding(
            get: { model.fomodSetup != nil },
            set: { if !$0 { model.finishFomodSetup(nil) } }
        )) {
            if let installer = model.fomodSetup {
                FomodSetupView(installer: installer, complete: model.finishFomodSetup)
            }
        }
        .sheet(item: $directorySelection) { selection in
            DirectoryEditor(selection: selection) { enabled in
                let paths = selection.mods.flatMap { selection.options(for: $0).map(\.path) }
                let previouslyEnabled = selection.enabled
                model.setDataDirectories(
                    enabling: paths.filter { enabled.contains($0) && !previouslyEnabled.contains($0) },
                    disabling: previouslyEnabled.subtracting(enabled))
            }
        }
    }

    private var summary: String {
        let mods = model.mods
        let upToDate = mods.filter { $0.checkState == .upToDate }.count
        let updates = mods.filter(\.updateAvailable).count
        return "\(mods.count) mods: \(mods.filter(\.isEnabled).count) enabled, \(mods.filter(\.isDev).count) in development"
            + (upToDate + updates > 0 ? ", \(upToDate) up to date, \(updates) with updates" : "")
    }

    private func folderRow(_ title: String, _ path: String, help: String, choose: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack {
                Text(path.isEmpty ? "None" : path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(path)
                Spacer()
                Button("Choose…", action: choose)
            }
        }
        .help(help)
    }

    private func install() {
        guard !installInput.trimmed.isEmpty, !model.isInstalling else { return }
        model.install(installInput)
        installInput = ""
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }

    private func nameCell(_ mod: ModsModel.Mod) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(mod.name)
                    .foregroundStyle(mod.isEnabled ? .primary : .secondary)
                if mod.isDev {
                    badge("Dev", .purple)
                }
                if mod.isOldVersion {
                    badge("Old Version", .orange)
                } else if !mod.isEnabled {
                    badge("Not Enabled", .gray)
                }
                if !mod.backups.isEmpty {
                    badge("Backup", .gray)
                        .help("An update kept the old files:\n" + mod.backups.joined(separator: "\n"))
                }
            }
            if let detail = mod.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let message = mod.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(mod.checkState == .error ? .red : .secondary)
                    .lineLimit(2)
                    .help(message)
            }
        }
        .help(([mod.root] + mod.directories.filter { $0 != mod.root }.map { "  " + $0 }).joined(separator: "\n"))
    }

    @ViewBuilder
    private func latest(_ mod: ModsModel.Mod) -> some View {
        switch mod.checkState {
        case .checking:
            ProgressView().controlSize(.small)
        case .outdated:
            Label(
                mod.latestVersion == nil || mod.latestVersion == mod.installedVersion ? "Newer file" : mod.latestVersion!,
                systemImage: "arrow.up.circle.fill"
            )
            .foregroundStyle(.orange)
            .help("Update available: \(mod.latestVersion ?? "a newer version")")
        case .likelyOutdated:
            Label("Likely \(mod.latestVersion ?? "newer")", systemImage: "arrow.up.circle")
                .foregroundStyle(.orange)
                .help("Nexus's latest version, \(mod.latestVersion ?? "?"), came out after this mod was installed. If you have it, right-click, Mark as Up to Date")
        case .likelyUpToDate:
            Label("Likely up to date", systemImage: "checkmark.circle")
                .foregroundStyle(.green.opacity(0.75))
                .help("Installed after Nexus's latest version, \(mod.latestVersion ?? "?"), came out. Right-click, Mark as Up to Date, to confirm")
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help("Nexus's latest version is \(mod.latestVersion ?? "installed")")
        case .installedUnknown:
            Label(mod.latestVersion ?? "?", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
                .help("Nexus's latest version. Which version is installed is unknown: right-click, Mark as Up to Date, if you have it")
        case .error:
            Label("Error", systemImage: "exclamationmark.triangle").foregroundStyle(.red).help(mod.message ?? "")
        case .unknown:
            if mod.isDev {
                Text("In development").foregroundStyle(.secondary)
            } else if mod.isOldVersion {
                Text("Replaced").foregroundStyle(.secondary)
            } else if mod.nexusID == nil {
                Text("Not on Nexus").foregroundStyle(.tertiary)
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
    }

    private func links(_ mod: ModsModel.Mod) -> some View {
        HStack(spacing: 6) {
            if let remote = mod.gitRemote {
                Button("Repo") { model.open(remote) }
                    .help(remote.absoluteString)
            }
            if let nexus = mod.nexusURL {
                Button("Nexus") { model.open(nexus) }
                    .help(nexus.absoluteString)
            }
            if let homepage = mod.homepage {
                Button("Page") { model.open(homepage) }
                    .help(homepage.absoluteString)
            }
            if !mod.isLinked {
                Button("Link…") { model.editLink(mod) }
                    .help("Set this mod's Nexus page or other page")
                Button("MOMW") { model.open(mod.momwURL) }
                    .help("Search Modding-OpenMW for \(mod.name)")
            }
        }
        .buttonStyle(.link)
    }

    @ViewBuilder
    private func action(_ mod: ModsModel.Mod) -> some View {
        if mod.isBusy {
            ProgressView().controlSize(.small)
        } else if mod.canRunFomodSetup {
            Button("Set Up…") { model.configureInstalledMod(mod) }
                .disabled(model.isScanning || model.isInstalling)
                .help("Run the mod’s FOMOD installer using the files already on disk")
        } else if mod.updateAvailable {
            Button("Update") { model.update(mod) }
                .help("Download \(mod.latestVersion ?? "the latest version") and replace this mod's files, keeping the old ones")
        } else if !mod.isEnabled {
            Button("Set Up…") { editDirectories(for: [mod], setup: true) }
                .disabled(model.isScanning)
        }
    }
}

private struct DirectorySelection: Identifiable {
    struct Option: Identifiable {
        var id: String { path }
        let path: String
        let relativePath: String
        let title: String
    }

    let id = UUID()
    let mods: [ModsModel.Mod]
    let fixed: Set<String>
    let setup: Bool
    var enabled: Set<String> { Set(mods.flatMap(\.enabledDirectories)) }

    func options(for mod: ModsModel.Mod) -> [Option] {
        let prefix = mod.root.hasSuffix("/") ? mod.root : mod.root + "/"
        return mod.directories.map { path in
            let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count))
                : (path as NSString).lastPathComponent
            let title = path == mod.root ? "Main files"
                : relative.replacingOccurrences(of: #"^\d{2,3}[\s._-]+"#, with: "", options: .regularExpression)
            return Option(path: path, relativePath: relative, title: title.isEmpty ? relative : title)
        }.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    func core(in options: [Option]) -> Option? {
        let matches = options.filter { ["core", "main files"].contains($0.title.lowercased()) }
        return matches.count == 1 ? matches.first : nil
    }

    var initialSelection: Set<String> {
        guard setup, enabled.isEmpty, let mod = mods.first else { return enabled }
        let options = options(for: mod)
        let base = options.count == 1 ? options.first : core(in: options)
        return base.map { [$0.path] } ?? []
    }
}

private struct DirectoryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var enabled: Set<String>
    let selection: DirectorySelection
    let apply: (Set<String>) -> Void

    init(selection: DirectorySelection, apply: @escaping (Set<String>) -> Void) {
        self.selection = selection
        self.apply = apply
        _enabled = State(initialValue: selection.initialSelection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(selection.mods.count == 1 ? selection.mods[0].name : "Mod Data Directories")
                    .font(.title2.weight(.semibold))
                Text(selection.setup ? "Choose the folders to enable for this mod."
                    : "Choose which folders are active in this profile.")
                    .foregroundStyle(.secondary)
            }
            List {
                ForEach(selection.mods) { mod in
                    let options = selection.options(for: mod)
                    if selection.mods.count == 1, let core = selection.core(in: options) {
                        Section("Core Files") {
                            optionRow(core)
                        }
                        let other = options.filter { $0.id != core.id }
                        if !other.isEmpty {
                            Section("Optional Folders") {
                                ForEach(other) { optionRow($0) }
                            }
                        }
                    } else {
                        Section(selection.mods.count == 1 ? "Folders" : mod.name) {
                            ForEach(options) { optionRow($0) }
                        }
                    }
                }
            }
            .listStyle(.inset)
            HStack {
                if !selection.setup {
                    Button("Disable All") { enabled.formIntersection(selection.fixed) }
                        .disabled(enabled.isSubset(of: selection.fixed))
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(selection.setup ? "Enable Selected" : "Apply") {
                    apply(enabled)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(enabled == selection.enabled)
            }
        }
        .padding(20)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 270, idealHeight: 420)
    }

    private func optionRow(_ option: DirectorySelection.Option) -> some View {
        let fixed = selection.fixed.contains(option.path)
        return Toggle(isOn: Binding(
            get: { enabled.contains(option.path) },
            set: { checked in
                if checked { enabled.insert(option.path) } else { enabled.remove(option.path) }
            }
        )) {
            Text(option.title)
                .lineLimit(2)
        }
        .toggleStyle(.checkbox)
        .disabled(fixed)
        .padding(.vertical, 3)
        .help(fixed ? "Enabled by another configuration.\n\(option.path)" : option.path)
    }
}
#endif
