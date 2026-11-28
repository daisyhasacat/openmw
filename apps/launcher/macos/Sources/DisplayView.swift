import SwiftUI

struct DisplayView: View {
    @ObservedObject var model: DisplayModel

    var body: some View {
        Form {
            Picker("Screen", selection: $model.screen) {
                ForEach(model.screens.indices, id: \.self) { Text(model.screens[$0]).tag($0) }
            }
            Picker("Window Mode", selection: $model.mode) {
                ForEach(DisplayModel.windowModes.indices, id: \.self) { Text(DisplayModel.windowModes[$0]).tag($0) }
            }
            Picker("Resolution", selection: $model.useStandardResolution) {
                Text("Standard:").tag(true)
                Text("Custom:").tag(false)
                    .disabled(!model.isCustomSizeAvailable)
            }
            .pickerStyle(.radioGroup)
            .help(model.isCustomSizeAvailable ? model.resolutionHelp : model.windowedOnlyHelp)
            Picker("Standard Resolution", selection: $model.resolution) {
                ForEach(model.resolutions.indices, id: \.self) { Text(model.resolutions[$0]).tag($0) }
            }
            .disabled(!model.isResolutionAvailable)
            .help(model.resolutionHelp)
            LabeledContent("Custom Size") {
                HStack {
                    TextField(
                        "Width", value: clamped($model.customWidth, 800...model.maximumSize.width), format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    Text("×")
                    TextField(
                        "Height", value: clamped($model.customHeight, 600...model.maximumSize.height), format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                }
                .labelsHidden()
            }
            .disabled(!model.isCustomSizeAvailable || model.useStandardResolution)
            .help(model.isCustomSizeAvailable ? "" : model.windowedOnlyHelp)
            Toggle("Window Border", isOn: $model.border)
                .disabled(!model.isCustomSizeAvailable)
                .help(model.borderHelp)
            Picker("Anti-Aliasing", selection: $model.antialiasingValue) {
                ForEach(DisplayModel.antialiasingValues, id: \.self) { Text(String($0)).tag($0) }
            }
            Picker("Vertical Synchronization", selection: $model.vsync) {
                ForEach(DisplayModel.vsyncModes.indices, id: \.self) { Text(DisplayModel.vsyncModes[$0]).tag($0) }
            }
            LabeledContent("Framerate Limit") {
                HStack {
                    Toggle("", isOn: $model.framerateLimitEnabled)
                        .labelsHidden()
                    TextField(
                        "", value: clampedDouble($model.framerateLimit, 1...1000),
                        format: .number.precision(.fractionLength(1))
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .disabled(!model.framerateLimitEnabled)
                    Stepper("", value: $model.framerateLimit, in: 1...1000, step: 15)
                        .labelsHidden()
                        .disabled(!model.framerateLimitEnabled)
                    Text("FPS")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Keeps a numeric field's value in a range, as a spin box does.
func clamped(_ binding: Binding<Int>, _ range: ClosedRange<Int>) -> Binding<Int> {
    Binding(
        get: { binding.wrappedValue }, set: { binding.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
}

func clampedDouble(_ binding: Binding<Double>, _ range: ClosedRange<Double>) -> Binding<Double> {
    Binding(
        get: { binding.wrappedValue }, set: { binding.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
}
