#if os(macOS)
    import AppKit
#endif
import SwiftUI

/// A numeric setting with a field and a stepper, as a spin box.
private struct NumberField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let decimals: Int
    var suffix = ""

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField(
                    "", value: clampedDouble($value, range), format: .number.precision(.fractionLength(decimals))
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                .multilineTextAlignment(.trailing)
                Stepper("", value: $value, in: range, step: step)
                    .labelsHidden()
                if !suffix.isEmpty {
                    Text(suffix)
                }
            }
        }
    }
}

private struct IntegerField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField("", value: clamped($value, range), format: .number)
                    .frame(width: 80)
                    .multilineTextAlignment(.trailing)
                Stepper("", value: $value, in: range)
                    .labelsHidden()
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var dataFiles: DataFilesModel

    var body: some View {
        #if os(iOS)
        List {
            settingsLink("Gameplay", icon: "gamecontroller", destination: gameplay)
            settingsLink("Visuals", icon: "display", destination: visuals)
            settingsLink("Audio", icon: "speaker.wave.2", destination: audio)
            settingsLink("Interface", icon: "rectangle.on.rectangle", destination: interface)
            settingsLink("Miscellaneous", icon: "slider.horizontal.3", destination: miscellaneous)
            settingsLink("Testing", icon: "wrench.and.screwdriver", destination: testing)
        }
        .listStyle(.insetGrouped)
        #else
        TabView {
            gameplay.tabItem { Text("Gameplay") }
            visuals.tabItem { Text("Visuals") }
            audio.tabItem { Text("Audio") }
            interface.tabItem { Text("Interface") }
            miscellaneous.tabItem { Text("Miscellaneous") }
            testing.tabItem { Text("Testing") }
        }
        #endif
    }

    #if os(iOS)
    private func settingsLink(_ title: String, icon: String, destination: some View) -> some View {
        NavigationLink {
            destination.navigationTitle(title)
        } label: {
            Label(title, systemImage: icon)
        }
    }
    #endif

    private func toggles(_ settings: [ToggleSetting]) -> some View {
        ForEach(settings) { toggle in
            Toggle(toggle.title, isOn: Binding(get: { model.binding(toggle) }, set: { model.toggles[toggle.id] = $0 }))
                .help(toggle.help)
        }
    }

    private var gameplay: some View {
        Form {
            Section {
                toggles(SettingsModel.gameplayToggles)
            }
            Section {
                Picker("Factor Strength into Hand-to-Hand Combat", selection: $model.strengthInfluencesHandToHand) {
                    Text("Off").tag(0)
                    Text("Affect Werewolves").tag(1)
                    Text("Do Not Affect Werewolves").tag(2)
                }
                .help(
                    "This setting controls the behavior of factoring of Strength attribute into hand-to-hand damage: damage is multiplied by Strength value divided by 40.\n\nCan apply to all actors or only to non-werewolf actors."
                )
                IntegerField(title: "Background Physics Threads", value: $model.physicsThreads, range: 0...99)
                    .help(
                        "How many threads will be spawned to compute physics update in the background. A value of 0 means that the update will be performed in the main thread.\n\nA value greater than 1 requires the Bullet library be compiled with multithreading support."
                    )
                Picker("Actor Collision Shape Type", selection: $model.actorCollisionShapeType) {
                    Text("Axis-Aligned Bounding Box").tag(0)
                    Text("Rotating Box").tag(1)
                    Text("Cylinder").tag(2)
                }
                .help(
                    "Collision is used for both physics simulation and navigation mesh generation for pathfinding. Cylinder gives the best consistency between available navigation paths and ability to move by them. Changing this value affects navigation mesh generation therefore navigation mesh disk cache generated for one value will not be useful with another."
                )
            }
        }
        .formStyle(.grouped)
    }

    private var visuals: some View {
        #if os(iOS)
        List {
            settingsLink("Animations", icon: "figure.walk", destination: animations)
            settingsLink("Shaders", icon: "sparkles", destination: shaders)
            settingsLink("Fog", icon: "cloud.fog", destination: fog)
            settingsLink("Terrain", icon: "mountain.2", destination: terrain)
            settingsLink("Post Processing", icon: "camera.filters", destination: postProcessing)
        }
        .listStyle(.insetGrouped)
        #else
        TabView {
            animations.tabItem { Text("Animations") }
            shaders.tabItem { Text("Shaders") }
            fog.tabItem { Text("Fog") }
            terrain.tabItem { Text("Terrain") }
            postProcessing.tabItem { Text("Post Processing") }
        }
        #endif
    }

    private var animations: some View {
        Form {
            toggles(Array(SettingsModel.animationToggles.prefix(2)))
            Toggle("Use Additional Animation Sources", isOn: $model.additionalAnimSources)
                .help("Load per-group KF-files and skeleton files from Animations folder")
            Toggle("Weapon Sheathing", isOn: $model.weaponSheathing)
                .disabled(!model.additionalAnimSources)
                .help("Render holstered weapons (with quivers and scabbards), requires modded assets.")
            Toggle("Shield Sheathing", isOn: $model.shieldSheathing)
                .disabled(!model.additionalAnimSources)
                .help("Render holstered shield, requires modded assets.")
            toggles(Array(SettingsModel.animationToggles.dropFirst(2)))
        }
        .formStyle(.grouped)
    }

    private var shaders: some View {
        Form {
            NumberField(
                title: "Render Resolution", value: $model.resolutionScale, range: 25...100, step: 5, decimals: 0,
                suffix: "%"
            )
            .help(
                "Renders the 3D scene at this share of the screen's resolution and stretches it to fill the screen. Menus stay at full resolution. Lower values are less sharp but faster and cooler."
            )
            toggles(SettingsModel.shaderToggles)
        }
        .formStyle(.grouped)
    }

    private var fog: some View {
        Form {
            toggles(SettingsModel.fogToggles)
            Toggle("Sky Blending", isOn: $model.skyBlending)
                .help("Reduce visibility of clipping plane by blending objects with the sky.")
            NumberField(
                title: "Sky Blending Start", value: $model.skyBlendingStart, range: 0...1, step: 0.005, decimals: 3
            )
            .disabled(!model.skyBlending)
            .help("The fraction of the maximum distance at which blending with the sky starts.")
        }
        .formStyle(.grouped)
    }

    private var terrain: some View {
        Form {
            Toggle("Distant Land", isOn: $model.distantLand)
                .help(
                    "If true, use paging and LOD algorithms to display the entire terrain. If false, only display terrain of the loaded cells."
                )
            Toggle("Active Grid Object Paging", isOn: $model.activeGridObjectPaging)
                .disabled(!model.distantLand)
                .help("Use object paging for active cells grid.")
            NumberField(
                title: "Viewing Distance", value: $model.viewingDistanceCells, range: 0.25...99.99, step: 0.125,
                decimals: 3, suffix: "cells")
            NumberField(
                title: "Object Paging Min Size", value: $model.objectPagingMinSize, range: 0...0.25, step: 0.005,
                decimals: 3
            )
            .disabled(!model.distantLand)
            .help(
                "Controls how large an object must be to be visible in the scene. The object’s size is divided by its distance to the camera and the result of the division is compared with this value. The smaller this value is, the more objects you will see in the scene."
            )
        }
        .formStyle(.grouped)
    }

    private var postProcessing: some View {
        Form {
            Toggle("Enable Post Processing", isOn: $model.postProcessing)
                .help("If this setting is true, post processing will be enabled.")
            Toggle("Transparent Postpass", isOn: $model.transparentPostpass)
                .disabled(!model.postProcessing)
                .help("Re-render transparent objects with forced alpha clipping.")
            NumberField(
                title: "Auto Exposure Speed", value: $model.autoExposureSpeed, range: 0.01...10, step: 0.001,
                decimals: 3
            )
            .disabled(!model.postProcessing)
            .help(
                "Controls how much eye adaptation can change from frame to frame. Smaller values makes for slower transitions."
            )
        }
        .formStyle(.grouped)
        .padding(8)
    }

    private var audio: some View {
        Form {
            Picker("Audio Device", selection: $model.audioDevice) {
                Text("Default").tag("")
                ForEach(model.audioDevices, id: \.self) { Text($0).tag($0) }
            }
            .help("Select your preferred audio device.")
            Picker("HRTF", selection: $model.hrtfMode) {
                Text("Automatic").tag(0)
                Text("Off").tag(1)
                Text("On").tag(2)
            }
            .help("This setting controls HRTF, which simulates 3D sound on stereo systems.")
            Picker("HRTF Profile", selection: $model.hrtfProfile) {
                Text("Default").tag("")
                ForEach(model.hrtfProfiles, id: \.self) { Text($0).tag($0) }
            }
            .help("Select your preferred HRTF profile.")
            Toggle("Use the Camera as the Sound Listener", isOn: $model.cameraListener)
                .help("In third-person view, use the camera as the sound listener instead of the player character.")
            NumberField(title: "Doppler Factor", value: $model.dopplerFactor, range: 0...1, step: 0.01, decimals: 2)
                .help(
                    "Controls the strength of the Doppler effect. Zero means it is completely disabled.\n\nThe Doppler effect increases or decreases the pitch of sounds relative to the velocity of the sound source and the listener."
                )
        }
        .formStyle(.grouped)
    }

    private var interface: some View {
        Form {
            Section {
                toggles(SettingsModel.interfaceToggles)
                Toggle("Enable Controller Menus", isOn: $model.controllerMenus)
                    .help("Make it easier to use game menus with a controller.")
                Toggle("Show Controller Tooltips By Default", isOn: $model.controllerTooltips)
                    .disabled(!model.controllerMenus)
                    .help("When using controller menus, make tooltips visible by default.")
            }
            Section {
                Picker("Show Owned Objects", selection: $model.showOwned) {
                    Text("Off").tag(0)
                    Text("Tooltip").tag(1)
                    Text("Crosshair").tag(2)
                    Text("Tooltip and Crosshair").tag(3)
                }
                NumberField(
                    title: "GUI Scaling Factor", value: $model.scalingFactor, range: 0.5...8, step: 0.25, decimals: 2
                )
                .help("This setting scales GUI windows. A value of 1.0 results in the normal scale.")
                IntegerField(title: "Font Size", value: $model.fontSize, range: 12...18)
                    .help("Size of characters in game texts.")
            }
        }
        .formStyle(.grouped)
    }

    private var miscellaneous: some View {
        Form {
            Section("Saves") {
                IntegerField(title: "Maximum Quicksaves", value: $model.maxQuicksaves, range: 1...99)
            }
            Section("Screenshots") {
                Picker("Screenshot Format", selection: $model.screenshotFormat) {
                    ForEach(model.screenshotFormats, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Notify on Saved Screenshot", isOn: $model.notifyOnSavedScreenshot)
            }
            Section("Active Config Directories") {
                ForEach(model.configDirectories) { directory in
                    DisclosureGroup(isExpanded: .constant(true)) {
                        ForEach(directory.files, id: \.self) { file in
                            Button(file) { open((directory.path as NSString).appendingPathComponent(file)) }
                                .buttonStyle(.linkStyle)
                        }
                    } label: {
                        Button(directory.path) { open(directory.path) }
                            .buttonStyle(.linkStyle)
                            .help(directory.toolTip)
                            .contextMenu {
                                Button("Open Directory") { open(directory.path) }
                                ForEach(directory.files, id: \.self) { file in
                                    Button("Open \(file)") {
                                        open((directory.path as NSString).appendingPathComponent(file))
                                    }
                                }
                            }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var testing: some View {
        Form {
            Text("These settings are intended for testing mods and will cause issues if used for normal gameplay.")
                .foregroundStyle(.secondary)
            Toggle("Grab Cursor", isOn: $model.grabCursor)
                .help(
                    "OpenMW will capture control of the cursor if this setting is true.\n\nIn “look mode”, OpenMW will center the cursor regardless of the value of this setting (since the cursor/crosshair is always centered in the OpenMW window). However, in GUI mode, this setting determines the behavior when the cursor is moved outside the OpenMW window. If true, the cursor movement stops at the edge of the window preventing access to other applications. If false, the cursor is allowed to move freely on the desktop.\n\nThis setting does not apply to the screen where escape has been pressed, where the cursor is never captured. Regardless of this setting “Alt-Tab” or some other operating system dependent key sequence can be used to allow the operating system to regain control of the mouse cursor. This setting interacts with the minimize on focus loss setting by affecting what counts as a focus loss. Specifically on a two-screen configuration it may be more convenient to access the second screen with setting disabled.\n\nNote for developers: it’s desirable to have this setting disabled when running the game in a debugger, to prevent the mouse cursor from becoming unusable when the game pauses on a breakpoint."
                )
            Toggle("Skip Menu and Generate Default Character", isOn: $model.skipMenu)
            LabeledContent("Start Default Character at") {
                CellField(text: $model.startCell, suggestions: dataFiles.cellNames)
            }
            .disabled(!model.skipMenu)
            LabeledContent("Run Script After Startup:") {
                HStack {
                    TextField("", text: $model.scriptRun)
                    #if os(macOS)
                        Button("Browse…") { model.chooseScript() }
                    #endif
                }
            }
        }
        .formStyle(.grouped)
    }

    private func open(_ path: String) {
        #if os(macOS)
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        #endif
    }
}

/// A text field suggesting the cells of the enabled content files, as the start cell completer does.
private struct CellField: View {
    @Binding var text: String
    let suggestions: [String]
    @State private var showSuggestions = false
    @FocusState private var focused: Bool

    private var matches: [String] {
        guard !text.isEmpty else { return [] }
        return Array(suggestions.filter { $0.localizedCaseInsensitiveContains(text) && $0 != text }.prefix(30))
    }

    var body: some View {
        TextField("Default Cell", text: $text)
            .focused($focused)
            .onChange(of: text) { showSuggestions = focused && !matches.isEmpty }
            .popover(isPresented: $showSuggestions, arrowEdge: .bottom) {
                List(matches, id: \.self) { cell in
                    Button(cell) {
                        text = cell
                        showSuggestions = false
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: 320, height: 220)
            }
    }
}

extension PrimitiveButtonStyle where Self == LinkLikeButtonStyle {
    /// A link on macOS; a borderless button elsewhere, which has no link style.
    static var linkStyle: LinkLikeButtonStyle { LinkLikeButtonStyle() }
}

struct LinkLikeButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
            Button(configuration).buttonStyle(.link)
        #else
            Button(configuration).buttonStyle(.borderless)
        #endif
    }
}

func clamped(_ binding: Binding<Int>, _ range: ClosedRange<Int>) -> Binding<Int> {
    Binding(
        get: { binding.wrappedValue }, set: { binding.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
}

func clampedDouble(_ binding: Binding<Double>, _ range: ClosedRange<Double>) -> Binding<Double> {
    Binding(
        get: { binding.wrappedValue }, set: { binding.wrappedValue = min(max($0, range.lowerBound), range.upperBound) })
}

extension ToggleStyle where Self == ListCheckboxToggleStyle {
    /// A checkbox on macOS; iOS has none, so a check square that toggles when tapped.
    static var listCheckbox: ListCheckboxToggleStyle { ListCheckboxToggleStyle() }
}

struct ListCheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
            Toggle(configuration).toggleStyle(.checkbox)
        #else
            Button {
                configuration.isOn.toggle()
            } label: {
                HStack {
                    Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    configuration.label
                }
            }
            .buttonStyle(.plain)
        #endif
    }
}
