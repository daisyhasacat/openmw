#if os(macOS)
import SwiftUI

struct ModsView: View {
    @ObservedObject var model: ModsModel
    @State private var selection: Set<ModsModel.Mod.ID> = []
    @State private var installInput = ""
    @State private var filter = Filter.all
    @State private var search = ""

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case enabled = "Enabled"
        case disabled = "Not Enabled"
        case nexus = "Nexus"
        case dev = "Dev"
        case updates = "Updates"

        var id: String { rawValue }

        func includes(_ mod: ModsModel.Mod) -> Bool {
            switch self {
            case .all: return true
            case .enabled: return mod.isEnabled
            case .disabled: return !mod.isEnabled
            case .nexus: return mod.nexusID != nil
            case .dev: return mod.isDev
            case .updates: return mod.updateAvailable
            }
        }
    }

    private var shownMods: [ModsModel.Mod] {
        let query = search.trimmed
        return model.mods.filter { mod in
            filter.includes(mod)
                && (query.isEmpty || mod.name.localizedCaseInsensitiveContains(query)
                    || mod.root.localizedCaseInsensitiveContains(query))
        }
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
                        Text("\(filter.rawValue) (\(model.mods.filter(filter.includes).count))").tag(filter)
                    }
                }
                .labelsHidden()
                .fixedSize()
                TextField("", text: $search, prompt: Text("Search"))
                    .textFieldStyle(.roundedBorder)
            }

            Table(shownMods, selection: $selection) {
                TableColumn("Mod") { mod in
                    nameCell(mod)
                }
                .width(min: 180, ideal: 300)
                TableColumn("Installed") { mod in
                    Text(mod.installedVersion ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 60, ideal: 80, max: 120)
                TableColumn("Latest") { mod in
                    latest(mod)
                }
                .width(min: 70, ideal: 100, max: 140)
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
                if let id = ids.first, let mod = model.mods.first(where: { $0.id == id }) {
                    Button("Show in Finder") { model.reveal(mod) }
                    if let url = mod.nexusFilesURL {
                        Button("Open Nexus Files Page") { model.open(url) }
                    }
                    if let remote = mod.gitRemote {
                        Button("Open Repository") { model.open(remote) }
                    }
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
                Button("Refresh") { model.refresh() }
                Button("Check for Updates") { model.checkUpdates() }
                    .disabled(model.isChecking || model.apiKey.trimmed.isEmpty)
            }
        }
        .onAppear { model.refresh() }
    }

    private var summary: String {
        let mods = model.mods
        return "\(mods.count) mods: \(mods.filter(\.isEnabled).count) enabled, \(mods.filter { $0.nexusID != nil }.count) from Nexus, \(mods.filter(\.isDev).count) in development"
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
                if !mod.isEnabled {
                    badge("Not Enabled", .gray)
                }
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
            Text(mod.latestVersion ?? "newer").foregroundStyle(.orange).bold()
        case .upToDate:
            Label(mod.latestVersion ?? "Current", systemImage: "checkmark").foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.red).help(mod.message ?? "")
        case .unknown:
            Text(mod.nexusID == nil ? "" : "—").foregroundStyle(.secondary)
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
            if !mod.isDev {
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
        } else if mod.updateAvailable {
            Button("Update") { model.update(mod) }
                .help("Download \(mod.latestVersion ?? "the latest version") and replace this mod's files, keeping the old ones")
        } else if !mod.isEnabled && !mod.hasInstaller {
            Button("Add") { model.addToDataFiles(mod) }
                .help("Add this mod's data directories on the Data Files page")
        } else if !mod.isEnabled {
            Text("Has options").foregroundStyle(.secondary)
                .help("This mod has installer options: add the folders you want on the Data Files page")
        }
    }
}
#endif
