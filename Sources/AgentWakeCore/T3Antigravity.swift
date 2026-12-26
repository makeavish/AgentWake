import Foundation
import SQLite3

/// T3 starts agy acp with a separate Gemini home for each provider.
struct T3Antigravity: Codable, Equatable, Sendable {
    let profileID: String
    let minimumSteps: Int
    private static let directory = ".t3/userdata/providers/antigravity"

    private static func validID(_ name: String) -> Bool {
        name.utf8.count == 64 && name.allSatisfy(\.isHexDigit)
    }

    static func profile(in path: String, suffix: String) -> String? {
        guard let range = path.range(of: "/antigravity-acp" + suffix) else { return nil }
        let profile = URL(fileURLWithPath: String(path[..<range.lowerBound]))
        guard profile.deletingLastPathComponent().path.hasSuffix("/" + directory),
              validID(profile.lastPathComponent) else { return nil }
        return profile.lastPathComponent
    }

    static func profiles(beside geminiHome: URL, removing: Bool) throws -> [URL] {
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

    /// ACP can cancel or reject a tool without sending Stop. Consult only
    /// the run flags for an already open turn. agy writes them asynchronously,
    /// so the previous turn's idle row must not end the next prompt.
    func status(beside geminiHome: URL, conversation: String) -> HookAdapterEventKind? {
        // Resolve the home only. SQLite must reject links anywhere below it,
        // including a replacement database or a redirected provider profile.
        let home = geminiHome.deletingLastPathComponent()
        guard Self.validID(profileID), minimumSteps > 0,
              let base = try? home.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else { return nil }
        let file = URL(fileURLWithPath: base).appendingPathComponent(Self.directory)
            .appendingPathComponent(profileID).appendingPathComponent("antigravity-acp/conversation_summaries.db")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return nil }
        let query = """
            SELECT status, not_fully_idle, has_waiting_steps FROM conversation_summaries
            WHERE conversation_id = ? AND app_data_dir = 'antigravity-acp' AND step_count >= ?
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
            case "CASCADE_RUN_STATUS_RUNNING": return waiting ? .waitingForUser : .agentResumed
            case "CASCADE_RUN_STATUS_IDLE" where !waiting && sqlite3_column_int(statement, 1) == 0: return .sessionIdle
            default: return nil
            }
        }
    }
}
