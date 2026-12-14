#if os(macOS)
    import AppKit
#endif
import Foundation

/// A settings.cfg setting shown as a checkbox.
struct ToggleSetting: Identifiable {
    let category: String
    let name: String
    let title: String
    let help: String

    var id: String { category + "/" + name }
    var setting: Setting<Bool> { Setting(category: category, name: name) }
}

/// The settings page, as Launcher::SettingsPage handles it.
final class SettingsModel: ObservableObject {
    private unowned let launcher: Launcher

    // Checkboxes without dependencies on others, by tab

    static let gameplayToggles: [ToggleSetting] = [
        ToggleSetting(
            category: "Game", name: "uncapped damage fatigue", title: "Uncapped Damage Fatigue",
            help:
                "Make Damage Fatigue magic effect uncapped like Drain Fatigue effect.\n\nThis means that unlike Morrowind you will be able to knock down actors using this effect."
        ),
        ToggleSetting(
            category: "Game", name: "allow actors to follow over water surface",
            title: "Always Allow Actors to Follow over Water",
            help:
                "Give actors an ability to swim over the water surface when they follow other actor independently from their ability to swim. Has effect only when nav mesh building is enabled."
        ),
        ToggleSetting(
            category: "Game", name: "barter disposition change is permanent",
            title: "Permanent Barter Disposition Changes",
            help: "Make disposition change of merchants caused by trading permanent."),
        ToggleSetting(
            category: "Game", name: "normalise race speed", title: "Racial Variation in Speed Fix",
            help: "Don't use race weight in NPC movement speed calculations."),
        ToggleSetting(
            category: "Game", name: "classic calm spells behavior", title: "Classic Calm Spells Behavior",
            help: "Stops combat with NPCs affected by Calm spells every frame -- like in Morrowind without the MCP."),
        ToggleSetting(
            category: "Game", name: "NPCs avoid collisions", title: "NPCs Avoid Collisions",
            help: "If enabled NPCs apply evasion maneuver to avoid collisions with others."),
        ToggleSetting(
            category: "Game", name: "rebalance soul gem values", title: "Soulgem Values Rebalance",
            help: "Make the value of filled soul gems dependent only on soul magnitude."),
        ToggleSetting(
            category: "Game", name: "day night switches", title: "Day Night Switch Nodes",
            help: "If this setting is true, supporting models will make use of day night switch nodes."),
        ToggleSetting(
            category: "Game", name: "followers attack on sight", title: "Followers Defend Immediately",
            help:
                "Make player followers and escorters start combat with enemies who have started combat with them or the player. Otherwise they wait for the enemies or the player to do an attack first."
        ),
        ToggleSetting(
            category: "Navigator", name: "enable", title: "Use Navigation Mesh for Pathfinding",
            help:
                "When enabled, a navigation mesh is built in the background for world geometry to be used for pathfinding. When disabled only the path grid is used to build paths. Single-core CPU systems may have a big performance impact on existing interior location and moving across the exterior world. May slightly affect performance on multi-core CPU systems. Multi-core CPU systems may have different latency for nav mesh update depending on other settings and system performance. Moving across external world, entering/exiting location produce nav mesh update. NPC and creatures may not be able to find path before nav mesh is built around them. Try to disable this if you want to have old fashioned AI which doesn't know where to go when you stand behind that stone and cast a firebolt."
        ),
        ToggleSetting(
            category: "Game", name: "only appropriate ammunition bypasses resistance",
            title: "Only Magical Ammo Bypass Resistance",
            help:
                "If enabled, a magical ammunition is required to bypass normal weapon resistance or weakness. If disabled, a magical ranged weapon or a magical ammunition is required."
        ),
        ToggleSetting(
            category: "Game", name: "graphic herbalism", title: "Graphic Herbalism",
            help:
                "If this setting is true, containers supporting graphic herbalism will do so instead of opening the menu."
        ),
        ToggleSetting(
            category: "Game", name: "swim upward correction", title: "Swim Upward Correction",
            help:
                "Makes player swim a bit upward from the line of sight. Applies only in third person mode. Intended to make simpler swimming without diving."
        ),
        ToggleSetting(
            category: "Game", name: "enchanted weapons are magical", title: "Enchanted Weapons Are Magical",
            help:
                "Make enchanted weapons without Magical flag bypass normal weapons resistance, like in Morrowind."),
        ToggleSetting(
            category: "Game", name: "prevent merchant equipping", title: "Merchant Equipping Fix",
            help: "Prevents merchants from equipping items that are sold to them."),
        ToggleSetting(
            category: "Game", name: "trainers training skills based on base skill",
            title: "Trainers Choose Offered Skills by Base Value",
            help:
                "Trainers now only choose which skills to train using their base skill points, allowing mercantile improving effects to be used without making mercantile an offered skill."
        ),
        ToggleSetting(
            category: "Game", name: "can loot during death animation", title: "Can Loot During Death Animation",
            help:
                "If this setting is true, the player is allowed to loot actors (e.g. summoned creatures) during death animation, if they are not in combat. In this case we have to increment death counter and run disposed actor's script instantly.\n\nIf this setting is false, player has to wait until end of death animation in all cases. Makes using of summoned creatures exploit (looting summoned Dremoras and Golden Saints for expensive weapons) a lot harder. Conflicts with mannequin mods, which use SkipAnim to prevent end of death animation."
        ),
        ToggleSetting(
            category: "Game", name: "always allow stealing from knocked out actors",
            title: "Steal from Knocked out Actors in Combat",
            help: "Make stealing items from NPCs that were knocked down possible during combat."),
        ToggleSetting(
            category: "Game", name: "classic reflected absorb spells behavior",
            title: "Classic Reflected Absorb Spells Behavior",
            help: "Effects of reflected Absorb spells are not mirrored - like in Morrowind."),
    ]

    static let animationToggles: [ToggleSetting] = [
        ToggleSetting(
            category: "Game", name: "smooth movement", title: "Smooth Movement",
            help:
                "Makes NPCs and player movement more smooth. Recommended to use with \"turn to movement direction\" enabled."
        ),
        ToggleSetting(
            category: "Game", name: "turn to movement direction", title: "Turn to Movement Direction",
            help:
                "Affects side and diagonal movement. Enabling this setting makes movement more realistic.\n\nIf disabled then the whole character's body is pointed to the direction of view. Diagonal movement has no special animation and causes sliding.\n\nIf enabled then the character turns lower body to the direction of movement. Upper body is turned partially. Head is always pointed to the direction of view. In combat mode it works only for diagonal movement. In non-combat mode it changes straight right and straight left movement as well. Also turns the whole body up or down when swimming according to the movement direction."
        ),
        ToggleSetting(
            category: "Game", name: "player movement ignores animation", title: "Player Movement Ignores Animation",
            help:
                "In third person, the camera will sway along with the movement animations of the player. Enabling this option disables this swaying by having the player character move independently of its animation. This was the default behavior of OpenMW 0.48 and earlier."
        ),
        ToggleSetting(
            category: "Game", name: "use magic item animations", title: "Use Magic Item Animation",
            help: "Use casting animations for magic items, just as for spells."),
        ToggleSetting(
            category: "Game", name: "smooth animation transitions", title: "Smooth Animation Transitions",
            help:
                "If enabled - makes transitions between different animations/poses much smoother. Also allows to load animation blending config YAML files that can be bundled with animations in order to customise blending styles."
        ),
    ]

    static let shaderToggles: [ToggleSetting] = [
        ToggleSetting(
            category: "Shaders", name: "auto use object normal maps", title: "Auto Use Object Normal Maps",
            help:
                "If this option is enabled, normal maps are automatically recognized and used if they are named appropriately (see 'normal map pattern', e.g. for a base texture foo.dds, the normal map texture would have to be named foo_n.dds). If this option is disabled, normal maps are only used if they are explicitly listed within the mesh file (.nif or .osg file). Affects objects."
        ),
        ToggleSetting(
            category: "Shaders", name: "soft particles", title: "Soft Particles",
            help:
                "Enables soft particles for particle effects. This technique softens the intersection between individual particles and other opaque geometry by blending between them."
        ),
        ToggleSetting(
            category: "Shaders", name: "auto use object specular maps", title: "Auto Use Object Specular Maps",
            help:
                "If this option is enabled, specular maps are automatically recognized and used if they are named appropriately (see 'specular map pattern', e.g. for a base texture foo.dds, the specular map texture would have to be named foo_spec.dds). If this option is disabled, normal maps are only used if they are explicitly listed within the mesh file (.osg file, not supported in .nif files). Affects objects."
        ),
        ToggleSetting(
            category: "Shaders", name: "auto use terrain normal maps", title: "Auto Use Terrain Normal Maps",
            help: "See 'auto use object normal maps'. Affects terrain."),
        ToggleSetting(
            category: "Shaders", name: "auto use terrain specular maps", title: "Auto Use Terrain Specular Maps",
            help:
                "If a file with pattern 'terrain specular map pattern' exists, use that file as a 'diffuse specular' map. The texture must contain the layer colour in the RGB channel (as usual), and a specular multiplier in the alpha channel."
        ),
        ToggleSetting(
            category: "Shaders", name: "adjust coverage for alpha test", title: "Adjust Coverage for Alpha Test",
            help:
                "Simulate coverage-preserving mipmaps to prevent alpha-tested meshes shrinking as they get further away. Will cause meshes whose textures have coverage-preserving mipmaps to grow, though, so refer to mod installation instructions for how to set this."
        ),
        ToggleSetting(
            category: "Shaders", name: "antialias alpha test", title: "Use Anti-Aliased Alpha Testing",
            help:
                "Allows MSAA to work with alpha-tested meshes, producing better-looking edges without pixelation. Can negatively impact performance."
        ),
        ToggleSetting(
            category: "Shaders", name: "apply lighting to environment maps", title: "Bump/Reflect Map Local Lighting",
            help:
                "Normally environment map reflections aren't affected by lighting, which makes environment-mapped (and thus bump-mapped objects) glow in the dark. Morrowind Code Patch includes an option to remedy that by doing environment-mapping before applying lighting, this is the equivalent of that option."
        ),
        ToggleSetting(
            category: "Shaders", name: "weather particle occlusion", title: "Weather Particle Occlusion",
            help: "EXPERIMENTAL: Stop rain and snow from falling through overhangs and roofs."),
    ]

    static let fogToggles: [ToggleSetting] = [
        ToggleSetting(
            category: "Fog", name: "exponential fog", title: "Exponential Fog",
            help: "Use exponential fog formula. By default, linear fog is used."),
        ToggleSetting(
            category: "Fog", name: "radial fog", title: "Radial Fog",
            help:
                "By default, the fog becomes thicker proportionally to your distance from the clipping plane set at the clipping distance, which causes distortion at the edges of the screen. This setting makes the fog use the actual eye point distance (or so called Euclidean distance) to calculate the fog, which makes the fog look less artificial, especially if you have a wide FOV."
        ),
    ]

    static let interfaceToggles: [ToggleSetting] = [
        ToggleSetting(
            category: "Game", name: "show effect duration", title: "Show Effect Duration",
            help:
                "Show the remaining duration of magic effects and lights if this setting is true. The remaining duration is displayed in the tooltip by hovering over the magical effect.\n\nThe default value is false."
        ),
        ToggleSetting(
            category: "GUI", name: "color topic enable", title: "Change Dialogue Topic Color",
            help:
                "If this setting is true, dialogue topics will have a different color if the topic is specific to the NPC you're talking to or the topic was previously seen. Color can be changed in settings.cfg.\n\nThe default value is false."
        ),
        ToggleSetting(
            category: "Map", name: "allow zooming", title: "Can Zoom on Maps",
            help: "Enable zooming on local and global maps."),
        ToggleSetting(
            category: "Game", name: "show projectile damage", title: "Show Projectile Damage",
            help:
                "If this setting is true, damage bonus of arrows and bolts will be shown on item tooltip.\n\nThe default value is false."
        ),
        ToggleSetting(
            category: "Game", name: "show melee info", title: "Show Melee Info",
            help:
                "If this setting is true, melee weapons reach and speed will be shown on item tooltip.\n\nThe default value is false."
        ),
        ToggleSetting(
            category: "GUI", name: "stretch menu background", title: "Stretch Menu Background",
            help: "Stretch menus, load screens, etc. to the window aspect ratio."),
        ToggleSetting(
            category: "Game", name: "show enchant chance", title: "Show Enchant Chance",
            help:
                "Whether or not the chance of success will be displayed in the enchanting menu.\n\nThe default value is false."
        ),
    ]

    static var allToggles: [ToggleSetting] {
        gameplayToggles + animationToggles + shaderToggles + fogToggles + interfaceToggles
    }

    @Published var toggles: [String: Bool] = [:]

    // Gameplay
    @Published var strengthInfluencesHandToHand = 0
    @Published var physicsThreads = 0
    @Published var actorCollisionShapeType = 0

    // Animations
    @Published var additionalAnimSources = false {
        didSet {
            if !additionalAnimSources {
                weaponSheathing = false
                shieldSheathing = false
            }
        }
    }
    @Published var weaponSheathing = false
    @Published var shieldSheathing = false

    // Fog
    @Published var skyBlending = false
    @Published var skyBlendingStart: Double = 0

    // Terrain
    @Published var distantLand = false
    @Published var activeGridObjectPaging = false
    @Published var viewingDistanceCells: Double = 0
    @Published var objectPagingMinSize: Double = 0

    // Post processing
    @Published var postProcessing = false
    @Published var transparentPostpass = false
    @Published var autoExposureSpeed: Double = 0

    // Audio
    let audioDevices: [String] = Core.audioDevices
    let hrtfProfiles: [String] = Core.hrtfProfiles
    /// The selected device, empty for the default one
    @Published var audioDevice = ""
    /// 0: automatic, 1: off, 2: on
    @Published var hrtfMode = 0
    @Published var hrtfProfile = ""
    @Published var cameraListener = false
    @Published var dopplerFactor: Double = 0.25

    // Interface
    @Published var controllerMenus = false
    @Published var controllerTooltips = false
    @Published var showOwned = 1
    @Published var scalingFactor: Double = 1
    /// Video's resolution scale, in percent
    @Published var resolutionScale: Double = 100
    @Published var fontSize = 16

    // Miscellaneous
    @Published var maxQuicksaves = 1
    @Published var screenshotFormats = ["JPG", "PNG", "TGA"]
    @Published var screenshotFormat = "JPG"
    @Published var notifyOnSavedScreenshot = false

    struct ConfigDirectory: Identifiable {
        let path: String
        let isMainUserConfig: Bool
        let toolTip: String
        /// The files of interest present in the directory
        let files: [String]

        var id: String { path }
    }

    @Published private(set) var configDirectories: [ConfigDirectory] = []

    // Testing
    @Published var grabCursor = false
    @Published var skipMenu = false
    @Published var startCell = ""
    @Published var scriptRun = ""

    init(launcher: Launcher) {
        self.launcher = launcher
    }

    private static let cellSizeInUnits = 8192.0

    func binding(_ toggle: ToggleSetting) -> Bool {
        toggles[toggle.id] ?? false
    }

    func loadSettings() {
        var values: [String: Bool] = [:]
        for toggle in Self.allToggles {
            values[toggle.id] = toggle.setting.value
        }
        toggles = values

        strengthInfluencesHandToHand = Setting<Int>(category: "Game", name: "strength influences hand to hand").value
        physicsThreads = Setting<Int>(category: "Physics", name: "async num threads").value
        actorCollisionShapeType =
            EnumSetting(category: "Game", name: "actor collision shape type", kind: LCSettingEnumCollisionShapeType)
            .value

        additionalAnimSources = Setting<Bool>(category: "Game", name: "use additional anim sources").value
        if additionalAnimSources {
            weaponSheathing = Setting<Bool>(category: "Game", name: "weapon sheathing").value
            shieldSheathing = Setting<Bool>(category: "Game", name: "shield sheathing").value
        }

        distantLand =
            Setting<Bool>(category: "Terrain", name: "distant terrain").value
            && Setting<Bool>(category: "Terrain", name: "object paging").value
        activeGridObjectPaging = Setting<Bool>(category: "Terrain", name: "object paging active grid").value
        viewingDistanceCells =
            Double(Setting<Float>(category: "Camera", name: "viewing distance").value) / Self.cellSizeInUnits
        objectPagingMinSize = Double(Setting<Float>(category: "Terrain", name: "object paging min size").value)

        postProcessing = Setting<Bool>(category: "Post Processing", name: "enabled").value
        transparentPostpass = Setting<Bool>(category: "Post Processing", name: "transparent postpass").value
        autoExposureSpeed = Double(Setting<Float>(category: "Post Processing", name: "auto exposure speed").value)

        skyBlending = Setting<Bool>(category: "Fog", name: "sky blending").value
        skyBlendingStart = Double(Setting<Float>(category: "Fog", name: "sky blending start").value)

        let device = Setting<String>(category: "Sound", name: "device").value
        audioDevice = audioDevices.contains(device) ? device : ""
        switch EnumSetting(category: "Sound", name: "hrtf enable", kind: LCSettingEnumHrtfMode).value {
        case 0: hrtfMode = 1
        case 1: hrtfMode = 2
        default: hrtfMode = 0
        }
        let profile = Setting<String>(category: "Sound", name: "hrtf").value
        hrtfProfile = hrtfProfiles.contains(profile) ? profile : ""
        cameraListener = Setting<Bool>(category: "Sound", name: "camera listener").value
        dopplerFactor = Double(Setting<Float>(category: "Sound", name: "doppler factor").value)

        controllerMenus = Setting<Bool>(category: "GUI", name: "controller menus").value
        controllerTooltips = Setting<Bool>(category: "GUI", name: "controller tooltips").value
        showOwned = Setting<Int>(category: "Game", name: "show owned").value
        scalingFactor = Double(Setting<Float>(category: "GUI", name: "scaling factor").value)
        resolutionScale = (Double(Setting<Float>(category: "Video", name: "resolution scale").value) * 100).rounded()
        fontSize = Setting<Int>(category: "GUI", name: "font size").value

        maxQuicksaves = Setting<Int>(category: "Saves", name: "max quicksaves").value
        let format = Setting<String>(category: "General", name: "screenshot format").value.uppercased()
        if !screenshotFormats.contains(format) {
            screenshotFormats.append(format)
        }
        screenshotFormat = format
        notifyOnSavedScreenshot = Setting<Bool>(category: "General", name: "notify on saved screenshot").value

        populateLoadedConfigs()

        grabCursor = Setting<Bool>(category: "Input", name: "grab cursor").value
        let gameSettings = launcher.gameSettings
        skipMenu = Int(gameSettings.value("skip-menu").value) == 1
        startCell = gameSettings.value("start").value
        scriptRun = gameSettings.value("script-run").value
    }

    func saveSettings() {
        for toggle in Self.allToggles {
            toggle.setting.value = toggles[toggle.id] ?? false
        }

        Setting<Int>(category: "Game", name: "strength influences hand to hand").value = strengthInfluencesHandToHand
        Setting<Int>(category: "Physics", name: "async num threads").value = physicsThreads
        EnumSetting(category: "Game", name: "actor collision shape type", kind: LCSettingEnumCollisionShapeType).value =
            actorCollisionShapeType

        Setting<Bool>(category: "Game", name: "use additional anim sources").value = additionalAnimSources
        Setting<Bool>(category: "Game", name: "weapon sheathing").value = weaponSheathing
        Setting<Bool>(category: "Game", name: "shield sheathing").value = shieldSheathing

        let distantTerrain = Setting<Bool>(category: "Terrain", name: "distant terrain")
        let objectPaging = Setting<Bool>(category: "Terrain", name: "object paging")
        if distantLand != (distantTerrain.value && objectPaging.value) {
            distantTerrain.value = distantLand
            objectPaging.value = distantLand
        }
        Setting<Bool>(category: "Terrain", name: "object paging active grid").value = activeGridObjectPaging
        Setting<Float>(category: "Camera", name: "viewing distance").value =
            Float(Int(Self.cellSizeInUnits * viewingDistanceCells))
        Setting<Float>(category: "Terrain", name: "object paging min size").value = Float(objectPagingMinSize)

        Setting<Bool>(category: "Post Processing", name: "enabled").value = postProcessing
        Setting<Bool>(category: "Post Processing", name: "transparent postpass").value = transparentPostpass
        Setting<Float>(category: "Post Processing", name: "auto exposure speed").value = Float(autoExposureSpeed)

        Setting<Bool>(category: "Fog", name: "sky blending").value = skyBlending
        Setting<Float>(category: "Fog", name: "sky blending start").value = Float(skyBlendingStart)

        Setting<String>(category: "Sound", name: "device").value = audioDevice
        let hrtfModes = [-1, 0, 1]
        EnumSetting(category: "Sound", name: "hrtf enable", kind: LCSettingEnumHrtfMode).value = hrtfModes[hrtfMode]
        Setting<String>(category: "Sound", name: "hrtf").value = hrtfProfile
        Setting<Bool>(category: "Sound", name: "camera listener").value = cameraListener
        Setting<Float>(category: "Sound", name: "doppler factor").value = Float(dopplerFactor)

        Setting<Bool>(category: "GUI", name: "controller menus").value = controllerMenus
        Setting<Bool>(category: "GUI", name: "controller tooltips").value = controllerTooltips
        Setting<Int>(category: "Game", name: "show owned").value = showOwned
        Setting<Float>(category: "GUI", name: "scaling factor").value = Float(scalingFactor)
        Setting<Float>(category: "Video", name: "resolution scale").value = Float(resolutionScale / 100)
        Setting<Int>(category: "GUI", name: "font size").value = fontSize

        Setting<Int>(category: "Saves", name: "max quicksaves").value = maxQuicksaves
        Setting<String>(category: "General", name: "screenshot format").value = screenshotFormat.lowercased()
        Setting<Bool>(category: "General", name: "notify on saved screenshot").value = notifyOnSavedScreenshot

        Setting<Bool>(category: "Input", name: "grab cursor").value = grabCursor

        let gameSettings = launcher.gameSettings
        let skip = skipMenu ? 1 : 0
        if skip != Int(gameSettings.value("skip-menu").value) ?? 0 {
            gameSettings.setValue("skip-menu", SettingValue(String(skip)))
        }
        if startCell != gameSettings.value("start").value {
            gameSettings.setValue("start", SettingValue(startCell))
        }
        if scriptRun != gameSettings.value("script-run").value {
            gameSettings.setValue("script-run", SettingValue(scriptRun))
        }
    }

    private static let configFiles: [(name: String, inAllDirectories: Bool)] = [
        ("launcher.log", false), ("openmw.cfg", true), ("openmw.log", false), ("openmw-cs.log", false),
        ("settings.cfg", true),
    ]

    private func populateLoadedConfigs() {
        let userConfig = Core.userConfigPath
        let localPath = Core.localPath
        let globalPath = Core.globalPath
        let mainUserNote = "Logs and settings changed through the launcher and in-game will be saved here."

        configDirectories = Core.activeConfigPaths.map { path in
            let isMainUserConfig = path == userConfig
            var toolTip = ""
            if path == localPath {
                toolTip = "Local config directory used because it contains an openmw.cfg."
                if isMainUserConfig {
                    toolTip += "\n" + mainUserNote
                }
            } else if path == globalPath {
                toolTip = "Global config directory used because local directory did not contain an openmw.cfg."
                if isMainUserConfig {
                    toolTip +=
                        "\n" + mainUserNote
                        + "\nThis is typically a symptom of a broken OpenMW installation or bad package."
                }
            } else if let config = launcher.gameSettings.values("config").first(where: { $0.value == path }) {
                let file = (config.context as NSString).appendingPathComponent("openmw.cfg")
                toolTip =
                    "User config directory used because \(file) contains the line config=\(config.originalRepresentation)."
                if isMainUserConfig {
                    toolTip += "\n" + mainUserNote
                }
            } else if isMainUserConfig {
                toolTip = mainUserNote
            }

            let files = Self.configFiles.filter { file in
                (isMainUserConfig || file.inAllDirectories)
                    && FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(file.name))
            }.map(\.name)
            return ConfigDirectory(path: path, isMainUserConfig: isMainUserConfig, toolTip: toolTip, files: files)
        }
    }

    #if os(macOS)
    func chooseScript() {
        let panel = NSOpenPanel()
        panel.title = "Select script file"
        panel.allowedContentTypes = [.plainText]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url,
            FileManager.default.isReadableFile(atPath: url.path)
        else { return }
        scriptRun = url.path
    }
    #endif
}
