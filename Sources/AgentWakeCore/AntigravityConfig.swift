import Foundation

/// agy uses named hook sets. Model and stop handlers are flat, tool events
/// have a matcher group, and all of them run synchronously.
struct AntigravityConfig {
    static let manifest = IntegrationPatcherManifest(
        agentID: AgentKind.antigravityCLI.id,
        targetFiles: ["~/.gemini/config/hooks.json", "~/.gemini/antigravity-cli/settings.json",
                      "~/.t3/userdata/providers/antigravity/<profile>/config/hooks.json"],
        ownerMarker: "com.agentwake.integration.antigravity-cli.v1"
    )
    static let events = ["PreInvocation", "PreToolUse", "PostToolUse", "Stop"]
    private let editor = HooksDocumentEditor(ownerMarker: manifest.ownerMarker, mode: "antigravity-hook")
    let adapterPath: String

    private var arguments: String {
        "--mode \(editor.mode) --agent \(Self.manifest.agentID) --owner-marker \(editor.ownerMarker)"
    }

    var command: String { "\(quoteHookPath(adapterPath)) \(arguments)" }

    private func owns(_ handler: OrderedJSON) -> Bool {
        // Paths can change when the app moves. Don't replace a user command
        // that wraps our adapter or pipes its output to another program.
        guard let value = handler["command"]?.stringValue, value.hasPrefix("'/"),
              value.hasSuffix("/AgentWakeHookAdapter' \(arguments)") else { return false }
        // quoteHookPath escapes apostrophes inside the one quoted executable.
        return value.replacingOccurrences(of: "'\\''", with: "").filter { $0 == "'" }.count == 2
    }

    private var hooks: OrderedJSON {
        let handler = OrderedJSON.object([
            .init("type", .string("command")), .init("command", .string(command)), .init("timeout", .number("2"))
        ])
        let group = OrderedJSON.object([.init("matcher", .string("*")), .init("hooks", .array([handler]))])
        return .object(Self.events.map { .init($0, .array([$0.hasSuffix("ToolUse") ? group : handler])) })
    }

    /// agy 1.6.4 sends no Stop on Esc. The CLI status command reports that
    /// transition and permission prompts. It prints nothing and keeps the
    /// built-in status line visible. Never wrap or replace another command.
    private var statusLine: OrderedJSON {
        .object([.init("type", .string("command")), .init("command", .string(command)),
                 .init("stack_with_default", .bool(true))])
    }

    func definitions(includeStatus: Bool) -> String {
        var files = [OrderedJSON.object([.init("AgentWake", hooks)])]
        if includeStatus { files.append(.object([.init("statusLine", statusLine)])) }
        return files.map { String(decoding: $0.serialized(), as: UTF8.self) }.joined(separator: "\n")
    }

    func hasStatusCommand(in data: Data) throws -> Bool {
        guard let line = try editor.parse(data)["statusLine"] else { return false }
        return owns(line)
    }

    func plan(_ operation: IntegrationPatchOperation, data: Data, status: Bool) throws -> IntegrationPatchPlan {
        var root = try editor.parse(data)
        let key = status ? "statusLine" : "AgentWake"
        guard (root.members?.filter({ $0.key == key }).count ?? 0) <= 1 else {
            throw IntegrationPatcherError.invalidJSON
        }
        let existing = root[key]
        let action: String
        if status, let existing, !owns(existing) {
            action = "Keep your custom status line. Esc and permission waits may not be detected."
        } else if status {
            root[key] = operation == .remove ? nil : statusLine
            action = "Keep the built-in status line and detect cancellations and approval prompts."
        } else {
            let remainder = existing.flatMap(removingOwnedCommands)
            switch operation {
            case .install:
                guard remainder == nil else { throw IntegrationManagerError.hookNameInUse }
                root[key] = hooks
            case .remove:
                root[key] = remainder
            }
            action = "Desktop and CLI share these hooks. AgentWake tracks only the products you connect."
        }
        let patched: Data
        if root[key] == existing {
            patched = data
        } else if operation == .remove, !status, root.members?.isEmpty == true {
            patched = Data()
        } else {
            patched = root.serialized()
        }
        return IntegrationPatchPlan(operation: operation, manifest: Self.manifest, dryRunDiff: [action],
                                    patchedData: patched, backupRequired: !data.isEmpty && patched != data)
    }

    /// A name alone isn't proof of ownership. On disconnect even commands
    /// added by the user inside an AgentWake matcher must survive.
    private func removingOwnedCommands(_ value: OrderedJSON) -> OrderedJSON? {
        guard let members = value.members else { return value }
        let kept = members.compactMap { member -> OrderedJSON.Member? in
            guard Self.events.contains(member.key), let handlers = member.value.elements else { return member }
            let remaining = handlers.compactMap { handler -> OrderedJSON? in
                guard let commands = handler["hooks"]?.elements else {
                    return owns(handler) ? nil : handler
                }
                let others = commands.filter { !owns($0) }
                guard others.count < commands.count else { return handler }
                guard !others.isEmpty else { return nil }
                var group = handler
                group["hooks"] = .array(others)
                return group
            }
            return remaining.isEmpty && !handlers.isEmpty ? nil : .init(member.key, .array(remaining))
        }
        guard kept != members else { return value }
        return kept.allSatisfy { $0.key == "enabled" } ? nil : .object(kept)
    }
}
