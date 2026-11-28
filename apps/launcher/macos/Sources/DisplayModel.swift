import AppKit
import Foundation

/// The display page, as Launcher::GraphicsPage handles it.
final class DisplayModel: ObservableObject {
    static let windowModes = ["Fullscreen", "Windowed Fullscreen", "Windowed"]
    static let vsyncModes = ["Disabled", "Enabled", "Adaptive"]
    static let antialiasingValues = [0, 2, 4, 8, 16]

    // Settings::WindowMode
    static let fullscreen = 0
    static let windowedFullscreen = 1
    static let windowed = 2

    private let windowMode = EnumSetting(category: "Video", name: "window mode", kind: LCSettingEnumWindowMode)
    private let vsyncMode = EnumSetting(category: "Video", name: "vsync mode", kind: LCSettingEnumVSyncMode)
    private let windowBorder = Setting<Bool>(category: "Video", name: "window border")
    private let antialiasing = Setting<Int>(category: "Video", name: "antialiasing")
    private let resolutionX = Setting<Int>(category: "Video", name: "resolution x")
    private let resolutionY = Setting<Int>(category: "Video", name: "resolution y")
    private let screenSetting = Setting<Int>(category: "Video", name: "screen")
    private let framerateLimitSetting = Setting<Float>(category: "Video", name: "framerate limit")

    @Published private(set) var screens: [String] = []
    private var resolutionsPerScreen: [[String]] = []

    @Published var screen = 0 {
        didSet { if resolution >= resolutions.count { resolution = 0 } }
    }
    @Published var mode = 0 {
        didSet { windowModeChanged() }
    }
    @Published var vsync = 0
    @Published var border = true
    @Published var antialiasingValue = 0
    @Published var useStandardResolution = true
    @Published var resolution = 0
    @Published var customWidth = 800
    @Published var customHeight = 600
    @Published var framerateLimitEnabled = false
    @Published var framerateLimit: Double = 300

    /// The largest window size, for the custom size
    let maximumSize: (width: Int, height: Int) = {
        var width = 0
        var height = 0
        for screen in NSScreen.screens {
            let scale = screen.backingScaleFactor
            width = max(width, Int(screen.frame.width * scale))
            height = max(height, Int(screen.frame.height * scale))
        }
        return (max(width, 800), max(height, 600))
    }()

    var resolutions: [String] {
        screen < resolutionsPerScreen.count ? resolutionsPerScreen[screen] : []
    }

    var isCustomSizeAvailable: Bool { mode == Self.windowed }
    var isResolutionAvailable: Bool { mode != Self.windowedFullscreen && useStandardResolution }

    private func setupDisplays() -> Bool {
        do {
            let count = try Core.displayCount()
            var modes: [[String]] = []
            for display in 0..<count {
                modes.append(try Core.displayModes(display: display))
            }
            resolutionsPerScreen = modes
            screens = (0..<count).map { "Screen \($0 + 1)" }
            return true
        } catch {
            Dialog.show("Error receiving number of screens", "SDL_GetNumVideoDisplays failed:\n\n\(error)")
            return false
        }
    }

    func loadSettings() -> Bool {
        guard setupDisplays() else { return false }

        vsync = vsyncMode.value
        mode = windowMode.value
        border = windowBorder.value

        // antialiasing is the actual value (0, 1, 2, 4, 8, 16)
        if Self.antialiasingValues.contains(antialiasing.value) {
            antialiasingValue = antialiasing.value
        }

        let width = resolutionX.value
        let height = resolutionY.value
        screen = min(max(screenSetting.value, 0), max(screens.count - 1, 0))

        let prefix = "\(width) × \(height)"
        if let index = resolutions.firstIndex(where: { $0.hasPrefix(prefix) }) {
            useStandardResolution = true
            resolution = index
        } else {
            useStandardResolution = false
            customWidth = width
            customHeight = height
        }
        windowModeChanged()

        let limit = framerateLimitSetting.value
        framerateLimitEnabled = limit != 0
        if limit != 0 {
            framerateLimit = Double(limit)
        }
        return true
    }

    func saveSettings() {
        vsyncMode.value = vsync
        windowMode.value = mode
        windowBorder.value = border
        antialiasing.value = antialiasingValue

        var width = 0
        var height = 0
        if useStandardResolution {
            let text = resolution < resolutions.count ? resolutions[resolution] : ""
            if let match = Pattern(#"^(\d+) × (\d+)"#).match(text) {
                width = Int(match[1]) ?? 0
                height = Int(match[2]) ?? 0
            }
        } else {
            width = customWidth
            height = customHeight
        }
        resolutionX.value = width
        resolutionY.value = height
        screenSetting.value = screen

        if framerateLimitEnabled {
            framerateLimitSetting.value = Float(framerateLimit)
        } else if framerateLimitSetting.value != 0 {
            framerateLimitSetting.value = 0
        }
    }

    private func windowModeChanged() {
        if mode == Self.fullscreen || mode == Self.windowedFullscreen {
            // Custom window sizes are only available in windowed mode.
            useStandardResolution = true
        }
        if mode == Self.windowedFullscreen {
            // Windowed fullscreen always uses the native display resolution, assumed to be the first.
            resolution = 0
        }
    }

    var windowedOnlyHelp: String { "Custom window size is available only in Windowed mode." }
    var borderHelp: String { isCustomSizeAvailable ? "" : "Window border is available only in Windowed mode." }
    var resolutionHelp: String {
        mode == Self.windowedFullscreen ? "Windowed Fullscreen mode always uses the native display resolution." : ""
    }
}
