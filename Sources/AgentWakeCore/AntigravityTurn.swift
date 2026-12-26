import Foundation
import SQLite3

/// Only native hooks can associate a running conversation with a status row.
/// Desktop uses the connected Gemini home. T3 uses one profile per provider.
struct AntigravityTurn: Codable, Equatable, Sendable {
    let profileID: String?
    let minimumSteps: Int
    private static let directory = ".t3/userdata/providers/antigravity"

    private static func validID(_ name: String) -> Bool {
        name.utf8.count == 64 && name.allSatisfy(\.isHexDigit)
    }

    static func t3Profile(in path: String, suffix: String) -> String? {
        guard let range = path.range(of: "/antigravity-acp" + suffix) else { return nil }
        let profile = URL(fileURLWithPath: String(path[..<range.lowerBound]))
        guard profile.deletingLastPathComponent().path.hasSuffix("/" + directory),
              validID(profile.lastPathComponent) else { return nil }
        return profile.lastPathComponent
    }

    static func t3Profiles(beside geminiHome: URL, removing: Bool) throws -> [URL] {
        let root = geminiHome.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(directory)
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let names = try fm.contentsOfDirectory(atPath: root.path)
        return names.sorted().compactMap { name in
            guard validID(name) else { return nil }
            let profile = root.appendingPathComponent(name)
            let app = profile.appendingPathComponent("antigravity-acp")
            let config = profile.appendingPathComponent("config")
            let hooks = config.appendingPathComponent("hooks.json")
            var isDirectory: ObjCBool = false
            let active = fm.fileExists(atPath: app.path, isDirectory: &isDirectory) && isDirectory.boolValue
            guard active || (removing && fm.fileExists(atPath: hooks.path)),
                  profile.resolvingSymlinksInPath().path == profile.path,
                  (try? fm.destinationOfSymbolicLink(atPath: config.path)) == nil,
                  (try? fm.destinationOfSymbolicLink(atPath: hooks.path)) == nil
            else { return nil }
            return profile
        }
    }

    /// Desktop and ACP can cancel without Stop. Read only the run flags
    /// for a turn we already know about. The database updates asynchronously,
    /// so the previous turn's idle row must not end the next prompt.
    func status(for agent: AgentKind, in geminiHome: URL, conversation: String) -> HookAdapterEventKind? {
        // Resolve the home only. SQLite must reject links anywhere below it,
        // including a replacement database or a redirected provider profile.
        let home = geminiHome.deletingLastPathComponent()
        guard minimumSteps > 0, UUID(uuidString: conversation) != nil,
              let base = try? home.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else { return nil }
        let root = URL(fileURLWithPath: base)
        let file: URL
        let product: String
        switch (agent, profileID) {
        case (.antigravityDesktop, nil):
            product = "antigravity"
            file = root.appendingPathComponent(geminiHome.lastPathComponent)
                .appendingPathComponent("antigravity/conversation_summaries.db")
        case (.antigravityCLI, let profile?) where Self.validID(profile):
            product = "antigravity-acp"
            file = root.appendingPathComponent(Self.directory).appendingPathComponent(profile)
                .appendingPathComponent("antigravity-acp/conversation_summaries.db")
        default: return nil
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return nil }
        // Desktop 2.43.1 has no has_waiting_steps. A running row there
        // cannot tell us whether the user approved a tool or answered a question.
        let waitingColumn = agent == .antigravityDesktop ? "0" : "has_waiting_steps"
        let query = """
            SELECT status, not_fully_idle, \(waitingColumn) FROM conversation_summaries
            WHERE conversation_id = ? AND app_data_dir = '\(product)'
              AND typeof(step_count) = 'integer' AND step_count >= ?
            """
        return conversation.withCString { id in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_text(statement, 1, id, -1, nil) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 2, Int64(minimumSteps)) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW,
                  let status = sqlite3_column_text(statement, 0),
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 2) == SQLITE_INTEGER else { return nil }
            let waiting = sqlite3_column_int(statement, 2) != 0
            switch String(cString: status) {
            case "CASCADE_RUN_STATUS_RUNNING" where agent == .antigravityCLI:
                return waiting ? .waitingForUser : .agentResumed
            case "CASCADE_RUN_STATUS_IDLE" where !waiting && sqlite3_column_int(statement, 1) == 0: return .sessionIdle
            default: return nil
            }
        }
    }
}
