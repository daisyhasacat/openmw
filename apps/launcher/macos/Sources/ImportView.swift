import SwiftUI

struct ImportView: View {
    @ObservedObject var model: ImportModel

    var body: some View {
        Form {
            Section("Morrowind Installation Wizard") {
                Button("Run Installation Wizard") { model.runWizard() }
            }
            Section("Morrowind Settings Importer") {
                LabeledContent("File to Import Settings From:") {
                    HStack {
                        Picker("", selection: $model.iniPath) {
                            ForEach(model.iniPaths, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        Button("Browse...") { model.browse() }
                    }
                }
                Toggle("Import Add-on and Plugin Selection", isOn: $model.importContentSetup)
                Toggle("Import Bitmap Fonts", isOn: $model.importFonts)
                    .help(
                        "Fonts shipped with the original engine are blurry with UI scaling and support only a small amount of characters, so OpenMW provides another set of fonts to avoid these issues. These fonts use TrueType technology and are quite similar to default Morrowind fonts. Check this box if you still prefer original fonts over OpenMW ones or if you use custom bitmap fonts."
                    )
                HStack {
                    Button("Run Settings Importer") { model.runImporter() }
                        .disabled(!model.canImport)
                    if model.isImporting {
                        ProgressView().progressViewStyle(.linear)
                    } else {
                        ProgressView(value: model.importFinished ? 1 : 0)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
