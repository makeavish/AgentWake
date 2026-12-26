import Foundation

public enum IntegrationPatchOperation: String, Equatable, Sendable {
    case install
    case remove
}

public struct IntegrationPatcherManifest: Equatable, Sendable {
    public var agentID: String
    public var patcherVersion: Int
    public var targetFiles: [String]
    public var ownerMarker: String
    public var backupPolicy: String
    public var removalStrategy: String

    public init(
        agentID: String,
        patcherVersion: Int = 2,
        targetFiles: [String],
        ownerMarker: String,
        backupPolicy: String = "timestamped-before-mutation-keep-latest-3",
        removalStrategy: String = "remove-owned-entries-only"
    ) {
        self.agentID = agentID
        self.patcherVersion = patcherVersion
        self.targetFiles = targetFiles
        self.ownerMarker = ownerMarker
        self.backupPolicy = backupPolicy
        self.removalStrategy = removalStrategy
    }
}

public struct IntegrationPatchPlan: Equatable, Sendable {
    public var operation: IntegrationPatchOperation
    public var manifest: IntegrationPatcherManifest
    public var dryRunDiff: [String]
    public var patchedData: Data
    public var backupRequired: Bool

    public init(
        operation: IntegrationPatchOperation,
        manifest: IntegrationPatcherManifest,
        dryRunDiff: [String],
        patchedData: Data,
        backupRequired: Bool
    ) {
        self.operation = operation
        self.manifest = manifest
        self.dryRunDiff = dryRunDiff
        self.patchedData = patchedData
        self.backupRequired = backupRequired
    }
}

public enum IntegrationPatcherError: Error, Equatable, LocalizedError {
    case invalidJSON
    case invalidEncoding
    case invalidTOML(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            "The config file is not valid JSON, so AgentWake left it unchanged."
        case .invalidEncoding:
            "The config file is not UTF-8 text, so AgentWake left it unchanged."
        case .invalidTOML(let message):
            "AgentWake could not update the TOML config: \(message)"
        }
    }
}

/// Edits the `hooks` section that Claude Code's `settings.json` and Codex's
/// `hooks.json` share: event name → matcher groups → handlers.
///
/// Only handlers whose command carries AgentWake's owner marker are added or
/// removed. Everything else in the file keeps its order and exact values.
struct HooksDocumentEditor {
    var ownerMarker: String
    var mode: String

    func isOwned(_ handler: OrderedJSON) -> Bool {
        guard let command = handler["command"]?.stringValue else {
            return false
        }
        return command.contains("AgentWakeHookAdapter")
            && command.contains("--mode \(mode)")
            && command.contains("--owner-marker \(ownerMarker)")
    }

    func parse(_ data: Data) throws -> OrderedJSON {
        guard !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else {
            return .object([])
        }
        guard let root = try? OrderedJSON.parse(data), root.members != nil else {
            throw IntegrationPatcherError.invalidJSON
        }
        return root
    }

    /// Removes owned handlers from every event. Returns whether anything changed.
    func removeOwned(from root: inout OrderedJSON) -> Bool {
        guard let events = root["hooks"]?.members else {
            return false
        }

        var changed = false
        var keptEvents: [OrderedJSON.Member] = []
        for event in events {
            guard let groups = event.value.elements else {
                keptEvents.append(event)
                continue
            }

            var keptGroups: [OrderedJSON] = []
            var eventChanged = false
            for group in groups {
                guard let handlers = group["hooks"]?.elements else {
                    keptGroups.append(group)
                    continue
                }
                let keptHandlers = handlers.filter { !isOwned($0) }
                if keptHandlers.count == handlers.count {
                    keptGroups.append(group)
                    continue
                }
                eventChanged = true
                if !keptHandlers.isEmpty {
                    var next = group
                    next["hooks"] = .array(keptHandlers)
                    keptGroups.append(next)
                }
            }

            if !eventChanged {
                keptEvents.append(event)
            } else {
                changed = true
                // An event left with no handlers is dropped rather than kept empty.
                if !keptGroups.isEmpty {
                    keptEvents.append(OrderedJSON.Member(event.key, .array(keptGroups)))
                }
            }
        }

        if changed {
            root["hooks"] = .object(keptEvents)
        }
        return changed
    }

    /// Appends one owned handler group per event.
    func addOwned(
        to root: inout OrderedJSON,
        events: [String],
        handler: (String) -> OrderedJSON
    ) throws {
        var hooks = root["hooks"] ?? .object([])
        guard hooks.members != nil else {
            // `hooks` exists but is not an object. Do not guess at the user's intent.
            throw IntegrationPatcherError.invalidJSON
        }

        for event in events {
            var groups: [OrderedJSON]
            if let existing = hooks[event] {
                guard let elements = existing.elements else {
                    throw IntegrationPatcherError.invalidJSON
                }
                groups = elements
            } else {
                groups = []
            }
            groups.append(.object([OrderedJSON.Member("hooks", .array([handler(event)]))]))
            hooks[event] = .array(groups)
        }
        root["hooks"] = hooks
    }
}

public struct ClaudeCodeConfigPatcher {
    public static let manifest = IntegrationPatcherManifest(
        agentID: AgentKind.claudeCode.rawValue,
        targetFiles: ["~/.claude/settings.json"],
        ownerMarker: "com.agentwake.integration.claude-code.v1"
    )

    /// Seconds Claude Code allows each hook. They run in the background, so this
    /// only bounds a hook that hangs.
    public static let hookTimeoutSeconds = 10

    private let editor = HooksDocumentEditor(ownerMarker: manifest.ownerMarker, mode: "claude-hook")

    public init() {}

    public func installPlan(currentData: Data, adapterPath: String) throws -> IntegrationPatchPlan {
        var root = try editor.parse(currentData)
        _ = editor.removeOwned(from: &root)
        let command = Self.command(adapterPath: adapterPath)
        try editor.addOwned(to: &root, events: HookAdapterMapper.claudeHookEventNames) { event in
            var members = [
                OrderedJSON.Member("type", .string("command")),
                OrderedJSON.Member("command", .string(command)),
                OrderedJSON.Member("timeout", .number(String(Self.hookTimeoutSeconds)))
            ]
            // SessionEnd runs while Claude Code is exiting, where a background
            // hook may not get to finish.
            if event != "SessionEnd" {
                members.append(OrderedJSON.Member("async", .bool(true)))
            }
            return .object(members)
        }

        let patched = root.serialized()
        return IntegrationPatchPlan(
            operation: .install,
            manifest: Self.manifest,
            dryRunDiff: [
                "add AgentWake background hooks for \(HookAdapterMapper.claudeHookEventNames.joined(separator: ", "))"
            ],
            patchedData: patched,
            backupRequired: !currentData.isEmpty && patched != currentData
        )
    }

    public func removalPlan(currentData: Data) throws -> IntegrationPatchPlan {
        var root = try editor.parse(currentData)
        guard editor.removeOwned(from: &root) else {
            return IntegrationPatchPlan(
                operation: .remove,
                manifest: Self.manifest,
                dryRunDiff: ["remove AgentWake hooks only"],
                patchedData: currentData,
                backupRequired: false
            )
        }

        if root["hooks"]?.members?.isEmpty == true {
            root["hooks"] = nil
        }
        return IntegrationPatchPlan(
            operation: .remove,
            manifest: Self.manifest,
            dryRunDiff: ["remove AgentWake hooks only"],
            patchedData: root.serialized(),
            backupRequired: !currentData.isEmpty
        )
    }

    public func validate(_ data: Data) throws {
        _ = try editor.parse(data)
        // The result must also be acceptable to a standard JSON parser.
        if !data.isEmpty, (try? JSONSerialization.jsonObject(with: data)) == nil {
            throw IntegrationPatcherError.invalidJSON
        }
    }

    static func command(adapterPath: String) -> String {
        [
            quoteHookPath(adapterPath),
            "--mode", "claude-hook",
            "--agent", AgentKind.claudeCode.rawValue,
            "--host", AgentKind.claudeCode.rawValue,
            "--owner-marker", manifest.ownerMarker
        ].joined(separator: " ")
    }
}

/// Installs AgentWake's hooks into Codex's `hooks.json`.
///
/// Codex skips new or changed hooks until the user reviews them with `/hooks`,
/// so the command string and settings here stay stable between releases.
public struct CodexHooksPatcher {
    public static let manifest = IntegrationPatcherManifest(
        agentID: AgentKind.codexCLI.rawValue,
        targetFiles: ["~/.codex/hooks.json"],
        ownerMarker: "com.agentwake.integration.codex-cli.v1"
    )

    private let editor = HooksDocumentEditor(ownerMarker: manifest.ownerMarker, mode: "codex-hook")

    public init() {}

    public func installPlan(currentData: Data, adapterPath: String) throws -> IntegrationPatchPlan {
        var root = try editor.parse(currentData)
        _ = editor.removeOwned(from: &root)
        let command = Self.command(adapterPath: adapterPath)
        try editor.addOwned(to: &root, events: HookAdapterMapper.codexHookEventNames) { event in
            var members = [
                OrderedJSON.Member("type", .string("command")),
                OrderedJSON.Member("command", .string(command))
            ]
            switch event {
            case "SessionEnd":
                // Codex always runs SessionEnd hooks synchronously, for at most 3 seconds.
                members.append(OrderedJSON.Member("timeout", .number("2")))
            case "Interrupt":
                members.append(OrderedJSON.Member("timeout", .number("2")))
                members.append(OrderedJSON.Member("async", .bool(true)))
            default:
                members.append(OrderedJSON.Member("timeout", .number("10")))
                members.append(OrderedJSON.Member("async", .bool(true)))
            }
            return .object(members)
        }

        let patched = root.serialized()
        return IntegrationPatchPlan(
            operation: .install,
            manifest: Self.manifest,
            dryRunDiff: [
                "add AgentWake background hooks for \(HookAdapterMapper.codexHookEventNames.joined(separator: ", "))"
            ],
            patchedData: patched,
            backupRequired: !currentData.isEmpty && patched != currentData
        )
    }

    /// `patchedData` is empty when nothing but AgentWake's hooks was in the file,
    /// which tells the writer to delete it.
    public func removalPlan(currentData: Data) throws -> IntegrationPatchPlan {
        var root = try editor.parse(currentData)
        guard editor.removeOwned(from: &root) else {
            return IntegrationPatchPlan(
                operation: .remove,
                manifest: Self.manifest,
                dryRunDiff: ["remove AgentWake hooks only"],
                patchedData: currentData,
                backupRequired: false
            )
        }

        let onlyEmptyHooksRemain = root.members?.allSatisfy { member in
            member.key == "hooks" && member.value.members?.isEmpty == true
        } ?? false
        return IntegrationPatchPlan(
            operation: .remove,
            manifest: Self.manifest,
            dryRunDiff: ["remove AgentWake hooks only"],
            patchedData: onlyEmptyHooksRemain ? Data() : root.serialized(),
            backupRequired: !currentData.isEmpty
        )
    }

    public func validate(_ data: Data) throws {
        _ = try editor.parse(data)
        if !data.isEmpty, (try? JSONSerialization.jsonObject(with: data)) == nil {
            throw IntegrationPatcherError.invalidJSON
        }
    }

    public func containsOwnedHooks(_ data: Data) -> Bool {
        guard var root = try? editor.parse(data) else {
            return false
        }
        return editor.removeOwned(from: &root)
    }

    static func command(adapterPath: String) -> String {
        [
            quoteHookPath(adapterPath),
            "--mode", "codex-hook",
            "--agent", AgentKind.codexCLI.rawValue,
            "--host", AgentKind.codexCLI.rawValue,
            "--owner-marker", manifest.ownerMarker
        ].joined(separator: " ")
    }
}

/// Cleans up what earlier AgentWake versions wrote into Codex's `config.toml`:
/// marked blocks holding inline hooks and a `notify` wrapper.
///
/// This type only removes. AgentWake no longer writes TOML, because editing a
/// user's TOML by hand cannot be made reliable without a full parser.
public struct CodexConfigPatcher {
    public static let manifest = IntegrationPatcherManifest(
        agentID: AgentKind.codexCLI.rawValue,
        targetFiles: ["~/.codex/config.toml"],
        ownerMarker: "com.agentwake.integration.codex-cli.v1"
    )

    private static let beginMarker = "# BEGIN \(manifest.ownerMarker)"
    private static let endMarker = "# END \(manifest.ownerMarker)"
    private static let previousNotifyPrefix = "# agentwake-previous-notify-base64: "

    public init() {}

    public func containsOwnedBlock(_ data: Data) -> Bool {
        guard let content = String(data: data, encoding: .utf8) else {
            return false
        }
        return content.contains(Self.beginMarker)
    }

    public func removalPlan(currentData: Data) throws -> IntegrationPatchPlan {
        guard !currentData.isEmpty else {
            return unchangedPlan(currentData)
        }
        guard let content = String(data: currentData, encoding: .utf8) else {
            throw IntegrationPatcherError.invalidEncoding
        }

        let lines = content.components(separatedBy: "\n")
        let blocks = try Self.ownedBlocks(in: lines)
        guard !blocks.isEmpty else {
            return unchangedPlan(currentData)
        }

        let ownedLines = Set(blocks.flatMap { Array($0) })
        let outside = lines.enumerated().filter { !ownedLines.contains($0.offset) }.map(\.element)
        // Another tool may have set its own top-level `notify` since. Restoring
        // the recorded one as well would define the key twice.
        let canRestoreNotify = !Self.hasTopLevelNotify(in: outside)

        var output: [String] = []
        var index = 0
        while index < lines.count {
            guard let block = blocks.first(where: { $0.lowerBound == index }) else {
                output.append(lines[index])
                index += 1
                continue
            }

            if canRestoreNotify, let restored = Self.previousNotify(in: lines[block]) {
                output.append(contentsOf: restored.components(separatedBy: "\n"))
            }
            index = block.upperBound

            // Removing a block leaves the blank lines that surrounded it side
            // by side. Keep one. Nothing else in the file is reflowed.
            if output.last?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    index += 1
                }
            }
        }

        var result = output.joined(separator: "\n")
        if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result = ""
        } else if !result.hasSuffix("\n") {
            result.append("\n")
        }

        return IntegrationPatchPlan(
            operation: .remove,
            manifest: Self.manifest,
            dryRunDiff: ["remove AgentWake's block from config.toml and restore the notify command it replaced"],
            patchedData: Data(result.utf8),
            backupRequired: true
        )
    }

    public func validate(_ data: Data) throws {
        guard data.isEmpty || String(data: data, encoding: .utf8) != nil else {
            throw IntegrationPatcherError.invalidEncoding
        }
        if containsOwnedBlock(data) {
            throw IntegrationPatcherError.invalidTOML("an AgentWake block is still present")
        }
    }

    private func unchangedPlan(_ data: Data) -> IntegrationPatchPlan {
        IntegrationPatchPlan(
            operation: .remove,
            manifest: Self.manifest,
            dryRunDiff: ["no AgentWake block in config.toml"],
            patchedData: data,
            backupRequired: false
        )
    }

    /// Line ranges of owned blocks, markers included.
    private static func ownedBlocks(in lines: [String]) throws -> [Range<Int>] {
        var blocks: [Range<Int>] = []
        var openAt: Int?
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker {
                guard openAt == nil else {
                    throw IntegrationPatcherError.invalidTOML("AgentWake block markers are nested")
                }
                openAt = index
            } else if trimmed == endMarker {
                guard let start = openAt else {
                    throw IntegrationPatcherError.invalidTOML("AgentWake block has an end marker without a start")
                }
                blocks.append(start..<(index + 1))
                openAt = nil
            }
        }
        guard openAt == nil else {
            throw IntegrationPatcherError.invalidTOML("AgentWake block is missing its end marker")
        }
        return blocks
    }

    private static func previousNotify(in block: ArraySlice<String>) -> String? {
        for line in block {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(previousNotifyPrefix) else {
                continue
            }
            let raw = String(trimmed.dropFirst(previousNotifyPrefix.count))
            guard raw != "none",
                  let data = Data(base64Encoded: raw),
                  let restored = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
                  !restored.trimmingCharacters(in: .whitespaces).isEmpty,
                  // Never restore AgentWake's own wrapper. Another tool's command
                  // is put back as it was, even if it forwards to AgentWake
                  // further down: dropping it would switch that tool's
                  // notification off.
                  !notifyProgramIsAgentWake(restored) else {
                return nil
            }
            return restored
        }
        return nil
    }

    /// Whether the program a `notify = [...]` line runs, its first string, is
    /// AgentWake's adapter. A line that cannot be read is treated as AgentWake's
    /// if it mentions the adapter at all.
    private static func notifyProgramIsAgentWake(_ line: String) -> Bool {
        guard let open = line.firstIndex(of: "["),
              let quote = line[open...].firstIndex(where: { $0 == "\"" || $0 == "'" }) else {
            return line.contains("AgentWakeHookAdapter")
        }
        let delimiter = line[quote]
        var program = ""
        var escaped = false
        for character in line[line.index(after: quote)...] {
            if escaped {
                program.append(character)
                escaped = false
            } else if character == "\\", delimiter == "\"" {
                escaped = true
            } else if character == delimiter {
                return program.contains("AgentWakeHookAdapter")
            } else {
                program.append(character)
            }
        }
        return line.contains("AgentWakeHookAdapter")
    }

    /// Whether `notify` is assigned before the first table header, in any of
    /// TOML's three key spellings. Lines inside multi-line strings are skipped.
    static func hasTopLevelNotify(in lines: [String]) -> Bool {
        var multilineDelimiter: String?
        for line in lines {
            if let delimiter = multilineDelimiter {
                if line.contains(delimiter) {
                    multilineDelimiter = nil
                }
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                return false
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            let compact = trimmed.filter { !$0.isWhitespace }
            if compact.hasPrefix("notify=") || compact.hasPrefix("\"notify\"=") || compact.hasPrefix("'notify'=") {
                return true
            }

            for delimiter in ["\"\"\"", "'''"] where occurrences(of: delimiter, in: line) % 2 == 1 {
                multilineDelimiter = delimiter
                break
            }
        }
        return false
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }
}

public enum IntegrationConfigWriter {
    public static let backupsToKeep = 3

    /// Writes the plan's data. Empty data means "delete the file".
    public static func write(
        _ plan: IntegrationPatchPlan, to url: URL, fileManager: FileManager = .default,
        verify: () throws -> Void = {}
    ) throws {
        try verify()
        // Follow a symlinked dotfile to the file it points at, so the link survives.
        let target = url.resolvingSymlinksInPath()
        let exists = fileManager.fileExists(atPath: target.path)

        if plan.backupRequired, exists {
            let backupURL = target.deletingLastPathComponent().appendingPathComponent(
                "\(target.lastPathComponent).agentwake-backup.\(Int(Date().timeIntervalSince1970)).\(UUID().uuidString)"
            )
            try fileManager.copyItem(at: target, to: backupURL)
            pruneBackups(of: target, fileManager: fileManager)
        }

        if plan.patchedData.isEmpty, plan.operation == .remove {
            guard exists else {
                return
            }
            let type = try? fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                // The file is a symlink, usually into a dotfiles folder. Deleting
                // what it points at would leave the link dangling, and the next
                // install would replace the link with a plain file. Leave an
                // empty document instead: `{}` for JSON, nothing for TOML.
                let empty = url.pathExtension.lowercased() == "json" ? "{}\n" : ""
                try AtomicFileWriter.write(Data(empty.utf8), to: target, fileManager: fileManager, verify: verify)
            } else {
                try verify()
                try fileManager.removeItem(at: target)
            }
            return
        }

        try AtomicFileWriter.write(plan.patchedData, to: target, fileManager: fileManager, verify: verify)
    }

    /// Keeps the newest few backups of `target` and deletes the rest.
    static func pruneBackups(of target: URL, fileManager: FileManager = .default) {
        let directory = target.deletingLastPathComponent()
        let prefix = "\(target.lastPathComponent).agentwake-backup."
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            return
        }

        var backups: [(name: String, stamp: Int)] = []
        for name in names where name.hasPrefix(prefix) {
            let stampText = name.dropFirst(prefix.count).split(separator: ".").first.map(String.init) ?? ""
            backups.append((name, Int(stampText) ?? 0))
        }
        backups.sort { lhs, rhs in
            if lhs.stamp == rhs.stamp {
                return lhs.name > rhs.name
            }
            return lhs.stamp > rhs.stamp
        }

        for backup in backups.dropFirst(backupsToKeep) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(backup.name))
        }
    }
}

func quoteHookPath(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
