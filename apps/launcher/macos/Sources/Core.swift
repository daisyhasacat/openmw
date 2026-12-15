import Foundation

/// Swift access to the C++ components through launchercore.h.
enum Core {
    // Collects the strings a C callback reports.
    private final class StringCollector {
        var values: [String] = []
    }

    private static func collect(_ body: (UnsafeMutableRawPointer, LCStringCallback) -> Void) -> [String] {
        let collector = StringCollector()
        let context = Unmanaged.passUnretained(collector).toOpaque()
        body(context) { context, value in
            guard let context, let value else { return }
            Unmanaged<StringCollector>.fromOpaque(context).takeUnretainedValue().values.append(String(cString: value))
        }
        return collector.values
    }

    /// Takes ownership of a string from the C interface.
    private static func take(_ value: UnsafeMutablePointer<CChar>?) -> String? {
        guard let value else { return nil }
        defer { lc_free(value) }
        return String(cString: value)
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func check(_ succeeded: Bool, _ error: UnsafeMutablePointer<CChar>?) throws {
        let message = take(error)
        if !succeeded {
            throw Failure(description: message ?? "Unknown error")
        }
    }

    static func initialize() throws {
        var error: UnsafeMutablePointer<CChar>?
        #if os(iOS)
            // Embedded in the game's process, which sets up logging when the engine starts.
            try check(lc_init_embedded(&error), error)
        #else
            try check(lc_init(&error), error)
        #endif
    }

    /// Releases the configuration and settings, before the engine loads its own in the same process.
    static func release() {
        lc_release()
    }

    static var version: String { take(lc_version()) ?? "" }
    static var commitHash: String { take(lc_commit_hash()) ?? "" }
    static var tagHash: String { take(lc_tag_hash()) ?? "" }
    static var documentationURL: String { take(lc_documentation_url()) ?? "" }

    static var userConfigPath: String { take(lc_user_config_path()) ?? "" }
    static var userDataPath: String { take(lc_user_data_path()) ?? "" }
    static var localPath: String { take(lc_local_path()) ?? "" }
    static var globalPath: String { take(lc_global_path()) ?? "" }
    static var activeConfigPaths: [String] { collect { lc_active_config_paths($0, $1) } }

    static func processPath(_ path: String, basePath: String) -> String {
        take(lc_process_path(path, basePath)) ?? path
    }

    // settings.cfg

    static func loadSettings() throws {
        var error: UnsafeMutablePointer<CChar>?
        try check(lc_settings_load(&error), error)
    }

    static func saveSettings() throws {
        var error: UnsafeMutablePointer<CChar>?
        try check(lc_settings_save(&error), error)
    }

    // Content files

    struct ContentHeader {
        var author: String
        var description: String
        var format: String
        var masters: [String]
    }

    static func readContentHeader(path: String, encoding: String) throws -> ContentHeader {
        var header = LCContentHeader()
        var error: UnsafeMutablePointer<CChar>?
        var succeeded = false
        let masters = collect { context, callback in
            succeeded = lc_read_content_header(path, encoding, &header, context, callback, &error)
        }
        try check(succeeded, error)
        defer { lc_free_content_header(&header) }
        func string(_ value: UnsafeMutablePointer<CChar>?) -> String { value.map { String(cString: $0) } ?? "" }
        return ContentHeader(
            author: string(header.author), description: string(header.description), format: string(header.format),
            masters: masters)
    }

    static func cellNames(paths: [String]) -> [String] {
        var cStrings = paths.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        return cStrings.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) { pointer in
                collect { lc_cell_names(pointer, paths.count, $0, $1) }
            }
        }
    }

    static func isArchive(path: String) -> Bool {
        lc_is_archive(path)
    }

    // Displays

    static func displayCount() throws -> Int {
        var error: UnsafeMutablePointer<CChar>?
        let count = lc_display_count(&error)
        try check(count >= 0, error)
        return Int(count)
    }

    static func displayModes(display: Int) throws -> [String] {
        var error: UnsafeMutablePointer<CChar>?
        var succeeded = false
        let modes = collect { context, callback in
            succeeded = lc_display_modes(Int32(display), context, callback, &error)
        }
        try check(succeeded, error)
        return modes
    }

    // Audio

    static var audioDevices: [String] { collect { lc_audio_devices($0, $1) } }
    static var hrtfProfiles: [String] { collect { lc_hrtf_profiles($0, $1) } }

    // The navmesh tool's progress messages

    enum NavMeshMessage {
        case expectedCells(Int)
        case processedCells(Int)
        case expectedTiles(Int)
        case generatedTiles(Int)
    }

    private final class NavMeshCollector {
        var messages: [NavMeshMessage] = []
    }

    /// Decodes the complete messages at the start of data, and returns them with the number of bytes they took.
    static func parseNavMeshMessages(_ data: Data) throws -> (messages: [NavMeshMessage], consumed: Int) {
        let collector = NavMeshCollector()
        let context = Unmanaged.passUnretained(collector).toOpaque()
        var error: UnsafeMutablePointer<CChar>?
        let consumed = data.withUnsafeBytes { bytes in
            lc_navmesh_parse(
                bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, context,
                { context, type, count in
                    guard let context else { return }
                    let collector = Unmanaged<NavMeshCollector>.fromOpaque(context).takeUnretainedValue()
                    let value = Int(clamping: count)
                    switch type {
                    case LCNavMeshExpectedCells: collector.messages.append(.expectedCells(value))
                    case LCNavMeshProcessedCells: collector.messages.append(.processedCells(value))
                    case LCNavMeshExpectedTiles: collector.messages.append(.expectedTiles(value))
                    default: collector.messages.append(.generatedTiles(value))
                    }
                }, &error)
        }
        try check(consumed >= 0, error)
        return (collector.messages, consumed)
    }
}

/// A setting in settings.cfg, read and written through the engine's settings manager.
struct Setting<Value> {
    let category: String
    let name: String
}

extension Setting where Value == Bool {
    var value: Bool {
        get { var result = false; _ = lc_setting_get_bool(category, name, &result); return result }
        nonmutating set { _ = lc_setting_set_bool(category, name, newValue) }
    }
}

extension Setting where Value == Int {
    var value: Int {
        get { var result: Int32 = 0; _ = lc_setting_get_int(category, name, &result); return Int(result) }
        nonmutating set { _ = lc_setting_set_int(category, name, Int32(clamping: newValue)) }
    }
}

extension Setting where Value == Float {
    var value: Float {
        get { var result: Float = 0; _ = lc_setting_get_float(category, name, &result); return result }
        nonmutating set { _ = lc_setting_set_float(category, name, newValue) }
    }
}

extension Setting where Value == UInt64 {
    var value: UInt64 {
        get { var result: UInt64 = 0; _ = lc_setting_get_uint64(category, name, &result); return result }
        nonmutating set { _ = lc_setting_set_uint64(category, name, newValue) }
    }
}

extension Setting where Value == String {
    var value: String {
        get {
            guard let result = lc_setting_get_string(category, name) else { return "" }
            defer { lc_free(result) }
            return String(cString: result)
        }
        nonmutating set { _ = lc_setting_set_string(category, name, newValue) }
    }
}

/// An enumeration setting, as its integer value; see LCSettingEnum.
struct EnumSetting {
    let category: String
    let name: String
    let kind: LCSettingEnum

    var value: Int {
        get { var result: Int32 = 0; _ = lc_setting_get_enum(category, name, kind, &result); return Int(result) }
        nonmutating set { _ = lc_setting_set_enum(category, name, kind, Int32(clamping: newValue)) }
    }
}


#if os(iOS)
/// Owns the native job until its worker and all progress callbacks have finished.
final class IOSNavMeshJob: @unchecked Sendable {
    private let job = omw_ios_navmesh_create()!
    private let progress: (Core.NavMeshMessage) -> Void

    init(progress: @escaping (Core.NavMeshMessage) -> Void) {
        self.progress = progress
    }

    deinit { omw_ios_navmesh_destroy(job) }

    func cancel() {
        omw_ios_navmesh_cancel(job)
    }

    func run(removeUnused: Bool, completion: @escaping (Int32, String?) -> Void) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let context = Unmanaged.passUnretained(self).toOpaque()
            let status = omw_ios_navmesh_run(job, removeUnused, context) { context, type, count in
                guard let context else { return }
                let owner = Unmanaged<IOSNavMeshJob>.fromOpaque(context).takeUnretainedValue()
                let value = Int(clamping: count)
                let message: Core.NavMeshMessage
                switch type {
                case LCNavMeshExpectedCells: message = .expectedCells(value)
                case LCNavMeshProcessedCells: message = .processedCells(value)
                case LCNavMeshExpectedTiles: message = .expectedTiles(value)
                default: message = .generatedTiles(value)
                }
                DispatchQueue.main.async { owner.progress(message) }
            }
            let error = omw_ios_navmesh_error(job).map { String(cString: $0) }
            DispatchQueue.main.async { completion(status, error) }
        }
    }
}
#endif
