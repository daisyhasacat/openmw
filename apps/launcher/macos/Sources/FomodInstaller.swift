#if os(macOS)
import Foundation

/// The declarative FOMOD installer shipped in fomod/ModuleConfig.xml.
struct FomodInstaller: Sendable {
    struct Node: Sendable {
        let name: String
        let attributes: [String: String]
        let text: String
        let children: [Node]

        init(_ element: XMLElement) {
            name = element.localName ?? ""
            attributes = Dictionary(uniqueKeysWithValues: (element.attributes ?? []).compactMap { attribute in
                guard let name = attribute.name, let value = attribute.stringValue else { return nil }
                return (name, value)
            })
            text = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            children = (element.children ?? []).compactMap { ($0 as? XMLElement).map(Node.init) }
        }

        subscript(_ name: String) -> String { attributes[name] ?? "" }

        func child(_ name: String) -> Node? { children.first { $0.name == name } }

        func ordered(_ name: String) -> [Node] {
            let items = children.filter { $0.name == name }
            switch attributes["order"] ?? "Ascending" {
            case "Ascending":
                return items.sorted { $0["name"].localizedCaseInsensitiveCompare($1["name"]) == .orderedAscending }
            case "Descending":
                return items.sorted { $0["name"].localizedCaseInsensitiveCompare($1["name"]) == .orderedDescending }
            default:
                return items
            }
        }

        func descendants() -> [Node] { [self] + children.flatMap { $0.descendants() } }
    }

    struct FileRule: Sendable {
        let source: String
        let destination: String
        let priority: Int
        let isFolder: Bool
        let alwaysInstall: Bool
        let installIfUsable: Bool

        init(_ node: Node) {
            source = node["source"]
            destination = node.attributes["destination"] ?? source
            priority = Int(node["priority"]) ?? 0
            isFolder = node.name == "folder"
            alwaysInstall = node["alwaysInstall"].lowercased() == "true"
            installIfUsable = node["installIfUsable"].lowercased() == "true"
        }
    }

    struct Option: Identifiable {
        let id: Int
        let name: String
        let description: String
        let image: String
        let type: String

        var required: Bool { type == "Required" }
        var available: Bool { type != "NotUsable" }
    }

    struct Group: Identifiable {
        let id: String
        let name: String
        let type: String
        let options: [Option]
        let selected: Set<Int>

        var singleChoice: Bool { type == "SelectExactlyOne" || type == "SelectAtMostOne" }

        var instruction: String {
            switch type {
            case "SelectExactlyOne": return "Choose one option."
            case "SelectAtMostOne": return "Choose up to one option."
            case "SelectAtLeastOne": return "Choose at least one option."
            case "SelectAll": return "All available options are included."
            default: return ""
            }
        }

        var valid: Bool {
            switch type {
            case "SelectExactlyOne": return selected.count == 1
            case "SelectAtMostOne": return selected.count <= 1
            case "SelectAtLeastOne": return !selected.isEmpty
            case "SelectAll": return options.allSatisfy(\.available)
            default: return true
            }
        }
    }

    struct Step: Identifiable {
        let id: Int
        let name: String
        let groups: [Group]
    }

    struct Setup {
        let steps: [Step]
        let files: [FileRule]
        var valid: Bool { steps.allSatisfy { $0.groups.allSatisfy(\.valid) } }
    }

    let root: URL
    let name: String
    private let config: Node
    private let installedFiles: [String: String]

    /// Returns nil for a regular archive. A legacy scripted FOMOD requires manual setup.
    init?(root: URL, installedFiles: [String: String]) throws {
        guard let folder = try Self.child(named: "fomod", in: root) else { return nil }
        guard let manifest = try Self.child(named: "ModuleConfig.xml", in: folder) else {
            throw Self.failure("This package has no XML FOMOD setup and requires manual installation.")
        }
        let document = try XMLDocument(data: Data(contentsOf: manifest), options: [.nodeLoadExternalEntitiesNever])
        guard document.dtd == nil, let element = document.rootElement(), element.localName == "config" else {
            throw Self.failure("Invalid FOMOD ModuleConfig.xml.")
        }
        let config = Node(element)
        for node in config.descendants() {
            if ["dependencies", "moduleDependencies", "visible"].contains(node.name),
                let unsupported = node.children.first(where: { !["dependencies", "flagDependency", "fileDependency"].contains($0.name) })
            {
                throw Self.failure("This FOMOD requires an unsupported dependency rule (\(unsupported.name)).")
            }
            if node.name == "group",
                !["SelectAny", "SelectAll", "SelectExactlyOne", "SelectAtMostOne", "SelectAtLeastOne"].contains(node["type"])
            {
                throw Self.failure("Unknown FOMOD option group type: \(node["type"]).")
            }
        }
        self.config = config
        self.root = root
        self.installedFiles = installedFiles
        name = config.child("moduleName")?.text ?? root.lastPathComponent
        guard matches(config.child("moduleDependencies"), flags: [:]) else {
            throw Self.failure("The current content profile does not meet this FOMOD’s installation requirements.")
        }
    }

    func setup(choices: [String: Set<Int>]) -> Setup {
        var flags: [String: String] = [:]
        var steps: [Step] = []
        var files = rules(config.child("requiredInstallFiles"))
        for (stepIndex, step) in (config.child("installSteps")?.ordered("installStep") ?? []).enumerated()
        where matches(step.child("visible"), flags: flags) {
            var groups: [Group] = []
            var stepFlags: [String: String] = [:]
            let groupNodes = step.child("optionalFileGroups")?.ordered("group") ?? []
            for (groupIndex, node) in groupNodes.enumerated() {
                let id = "\(stepIndex).\(groupIndex)"
                let plugins = node.child("plugins")?.ordered("plugin") ?? []
                let options = plugins.enumerated().map { index, plugin in
                    Option(
                        id: index, name: plugin["name"], description: plugin.child("description")?.text ?? "",
                        image: plugin.child("image")?["path"] ?? "", type: optionType(plugin, flags: flags))
                }
                let available = options.filter(\.available)
                let required = Set(available.filter(\.required).map(\.id))
                let single = ["SelectExactlyOne", "SelectAtMostOne"].contains(node["type"])
                let recommended = available.filter { $0.type == "Recommended" }.map(\.id)
                let defaults = single ? Set(recommended.prefix(1)) : Set(recommended)
                var selected = (choices[id] ?? defaults).intersection(available.map(\.id))
                if single && !required.isEmpty { selected = [] }
                selected.formUnion(required)
                if node["type"] == "SelectAll" { selected = Set(available.map(\.id)) }
                for option in options {
                    let plugin = plugins[option.id]
                    if selected.contains(option.id) {
                        for flag in plugin.child("conditionFlags")?.children ?? [] {
                            stepFlags[flag["name"]] = flag.text
                        }
                    }
                    files += rules(plugin.child("files")).filter {
                        selected.contains(option.id) || $0.alwaysInstall || ($0.installIfUsable && option.available)
                    }
                }
                groups.append(Group(id: id, name: node["name"], type: node["type"], options: options, selected: selected))
            }
            flags.merge(stepFlags) { _, new in new }
            steps.append(Step(id: stepIndex, name: step["name"], groups: groups))
        }
        for pattern in config.child("conditionalFileInstalls")?.child("patterns")?.children ?? []
        where matches(pattern.child("dependencies"), flags: flags) {
            files += rules(pattern.child("files"))
        }
        return Setup(steps: steps, files: files)
    }

    private func optionType(_ plugin: Node, flags: [String: String]) -> String {
        let descriptor = plugin.child("typeDescriptor")
        if let type = descriptor?.child("type") { return type["name"] }
        let dependency = descriptor?.child("dependencyType")
        let patterns = dependency?.child("patterns")?.children ?? []
        let match = patterns.first { matches($0.child("dependencies"), flags: flags) }
        return match?.child("type")?["name"] ?? dependency?.child("defaultType")?["name"] ?? "Optional"
    }

    private func matches(_ node: Node?, flags: [String: String]) -> Bool {
        guard let node, !node.children.isEmpty else { return true }
        let results = node.children.map { rule in
            switch rule.name {
            case "dependencies": return matches(rule, flags: flags)
            case "flagDependency": return flags[rule["flag"], default: ""] == rule["value"]
            case "fileDependency": return installedFiles[rule["file"].lowercased(), default: "Missing"] == rule["state"]
            default: return false
            }
        }
        return node["operator"] == "Or" ? results.contains(true) : results.allSatisfy { $0 }
    }

    private func rules(_ node: Node?) -> [FileRule] {
        // A blank source is used by some installers for a "keep the default" option.
        (node?.children ?? []).filter {
            ($0.name == "file" || $0.name == "folder") && !$0["source"].isEmpty
        }.map(FileRule.init)
    }

    func imageURL(_ path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        return try? Self.resolve(path, in: root)
    }

    /// Builds a mod's own data directory. Later rules at equal priority override earlier ones.
    func assemble(_ rules: [FileRule], in destination: URL) throws {
        let fm = FileManager.default
        guard !rules.isEmpty else { throw Self.failure("The selected options contain no files to install.") }
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        for rule in rules.enumerated().sorted(by: {
            ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset)
        }).map(\.element) {
            let source = try Self.resolve(rule.source, in: root)
            let components = try Self.components(rule.destination)
            let target = components.reduce(destination) { $0.appendingPathComponent($1) }
            let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            guard isDirectory == rule.isFolder else { throw Self.failure("Unexpected FOMOD source type: \(rule.source).") }
            let targetIsFolder = components.isEmpty || rule.destination.hasSuffix("/") || rule.destination.hasSuffix("\\")
            try Self.copy(source, to: !isDirectory && targetIsFolder ? target.appendingPathComponent(source.lastPathComponent) : target)
        }
    }

    private static func copy(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw failure("FOMOD source is a symbolic link: \(source.lastPathComponent).") }
        if values.isDirectory == true {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for child in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try copy(child, to: target.appendingPathComponent(child.lastPathComponent))
            }
        } else if values.isRegularFile == true {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                guard try target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
                    throw failure("FOMOD file conflicts with a directory: \(target.lastPathComponent).")
                }
                try fm.removeItem(at: target)
            }
            try fm.copyItem(at: source, to: target)
        } else {
            throw failure("Unsupported FOMOD file: \(source.lastPathComponent).")
        }
    }

    private static func components(_ raw: String) throws -> [String] {
        let path = raw.replacingOccurrences(of: "\\", with: "/")
        let parts = path.split(separator: "/").map(String.init)
        guard !path.hasPrefix("/"), !parts.contains(".."), !path.contains(":"), !path.contains("\0") else {
            throw failure("Invalid path in FOMOD installer: \(raw).")
        }
        return parts.filter { $0 != "." }
    }

    private static func resolve(_ path: String, in root: URL) throws -> URL {
        var current = root
        for part in try components(path) {
            guard let child = try child(named: part, in: current) else {
                throw failure("The FOMOD archive is missing \(path).")
            }
            current = child
        }
        return current
    }

    private static func child(named name: String, in directory: URL) throws -> URL? {
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
        guard let child = children.first(where: { $0.lastPathComponent == name })
            ?? children.first(where: { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame })
        else { return nil }
        guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw failure("FOMOD source is a symbolic link: \(name).")
        }
        return child
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "FOMOD", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
#endif
