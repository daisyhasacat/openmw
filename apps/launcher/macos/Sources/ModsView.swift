#if os(macOS)
import SwiftUI

struct ModsView: View {
    @ObservedObject var model: ModsModel
    @State private var selection: Set<ModsModel.Mod.ID> = []
    @State private var installInput = ""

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
                LabeledContent("Install Location") {
                    HStack {
                        Text(model.installLocation.isEmpty ? "None" : model.installLocation)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(model.installLocation)
                        Spacer()
                        Button("Choose…") { model.chooseInstallLocation() }
                    }
                }
            }

            Table(model.mods, selection: $selection) {
                TableColumn("Mod") { mod in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mod.name)
                        if let message = mod.message {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(mod.checkState == .error ? .red : .secondary)
                                .lineLimit(2)
                                .help(message)
                        }
                    }
                    .help(mod.directories.joined(separator: "\n"))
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
                .width(min: 110, ideal: 120, max: 140)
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
                }
            }

            HStack {
                if model.isChecking || model.isInstalling {
                    ProgressView().controlSize(.small)
                }
                Text(model.status ?? "\(model.mods.count) mods, \(model.mods.filter { $0.nexusID != nil }.count) from Nexus")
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

    private func install() {
        guard !installInput.trimmed.isEmpty, !model.isInstalling else { return }
        model.install(installInput)
        installInput = ""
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
            Button("Nexus") { model.open(mod.nexusURL) }
                .disabled(mod.nexusURL == nil)
                .help(mod.nexusURL?.absoluteString ?? "Not from Nexus Mods")
            Button("MOMW") { model.open(mod.momwURL) }
                .help("Search Modding-OpenMW for \(mod.name)")
            if let remote = mod.gitRemote {
                Button {
                    model.open(remote)
                } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                }
                .help(remote.absoluteString)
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
        }
    }
}
#endif
