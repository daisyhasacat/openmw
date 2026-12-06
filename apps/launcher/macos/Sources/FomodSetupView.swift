#if os(macOS)
import SwiftUI

struct FomodSetupView: View {
    let installer: FomodInstaller
    let complete: ([FomodInstaller.FileRule]?) -> Void
    @State private var choices: [String: Set<Int>] = [:]

    var body: some View {
        let setup = installer.setup(choices: choices)
        VStack(alignment: .leading, spacing: 12) {
            Text(installer.name).font(.title2)
            Text("Choose installation options. Required files are included automatically.")
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(setup.steps) { step in
                        Text(step.name).font(.headline)
                        ForEach(step.groups) { group in
                            groupView(group)
                        }
                    }
                    if setup.steps.isEmpty {
                        Text("This package installs its required files without additional options.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            HStack {
                Spacer()
                Button("Cancel") { complete(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Install") { complete(setup.files) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!setup.valid || setup.files.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 650, height: 480)
    }

    private func groupView(_ group: FomodInstaller.Group) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if !group.instruction.isEmpty {
                    Text(group.instruction).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(group.options) { option in
                    HStack(alignment: .top, spacing: 10) {
                        if let url = installer.imageURL(option.image), let image = NSImage(contentsOf: url) {
                            Image(nsImage: image).resizable().scaledToFit().frame(width: 72, height: 54)
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(option.name, isOn: Binding(
                                get: { group.selected.contains(option.id) },
                                set: { choose(option, in: group, selected: $0) }
                            ))
                            .toggleStyle(.checkbox)
                            .disabled(!option.available || option.required || group.type == "SelectAll"
                                || (group.singleChoice && group.options.contains(where: \.required)
                                    && !group.selected.contains(option.id)))
                            if !option.description.isEmpty {
                                Text(option.description).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Text(group.name)
        }
    }

    private func choose(_ option: FomodInstaller.Option, in group: FomodInstaller.Group, selected: Bool) {
        var updated = group.selected
        if selected {
            if group.singleChoice { updated.removeAll() }
            updated.insert(option.id)
        } else {
            updated.remove(option.id)
        }
        choices[group.id] = updated
    }
}
#endif
