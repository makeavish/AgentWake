import Foundation

public struct AgentWakePaths: Equatable, Sendable {
    public let applicationSupportDirectory: URL

    public init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    /// Set to run AgentWake against a different data directory, for development
    /// and tests. The app, CLI and hook adapter all honour it.
    public static let overrideEnvironmentKey = "AGENTWAKE_APP_SUPPORT_DIR"

    public static func defaultPaths(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AgentWakePaths {
        if let override = environment[overrideEnvironmentKey], override.hasPrefix("/") {
            return AgentWakePaths(applicationSupportDirectory: URL(fileURLWithPath: override, isDirectory: true))
        }

        let directory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("AgentWake", isDirectory: true)

        return AgentWakePaths(applicationSupportDirectory: directory)
    }

    public var settingsURL: URL {
        applicationSupportDirectory.appendingPathComponent("settings.json", isDirectory: false)
    }

    public var logsDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    public var auditLogURL: URL {
        logsDirectory.appendingPathComponent("audit.jsonl", isDirectory: false)
    }

    public var runtimeDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("run", isDirectory: true)
    }

    public var controlSocketURL: URL {
        runtimeDirectory.appendingPathComponent("agentwake.sock", isDirectory: false)
    }

    var taskPreviewPipeURL: URL {
        runtimeDirectory.appendingPathComponent("task-previews")
    }

    public var hookTokenURL: URL {
        runtimeDirectory.appendingPathComponent("hook-token", isDirectory: false)
    }

    public var cwdHashSaltURL: URL {
        applicationSupportDirectory.appendingPathComponent("cwd-hash-salt", isDirectory: false)
    }

    /// Where hooks drop events for the app to read.
    public var eventSpoolDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("events", isDirectory: true)
    }

    /// Held for the life of the app so a second copy can tell it is not alone.
    public var instanceLockURL: URL {
        runtimeDirectory.appendingPathComponent("app.lock", isDirectory: false)
    }

    public var closedLidModeStateURL: URL {
        runtimeDirectory.appendingPathComponent("closed-lid-mode-state.json", isDirectory: false)
    }
}
