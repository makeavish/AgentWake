import CryptoKit
import Foundation

public struct ProcessSnapshot: Equatable, Sendable {
    public var pid: Int32
    public var parentPID: Int32?
    public var processName: String
    public var executablePath: String?
    public var processStartTime: Date?
    public var cpuPercent: Double?

    public init(
        pid: Int32,
        parentPID: Int32? = nil,
        processName: String,
        executablePath: String? = nil,
        processStartTime: Date? = nil,
        cpuPercent: Double? = nil
    ) {
        self.pid = pid
        self.parentPID = parentPID
        self.processName = processName
        self.executablePath = executablePath
        self.processStartTime = processStartTime
        self.cpuPercent = cpuPercent
    }

    public var executableName: String {
        if let executablePath {
            return URL(fileURLWithPath: executablePath).lastPathComponent
        }

        return processName
    }

    public var matchingExecutableNames: Set<String> {
        var names = Set([processName])
        names.insert(executableName)
        return names
    }
}

/// An agent process found by scanning the process table. Used only to list
/// open agents and to offer "keep awake while open"; it never decides a hold.
public struct AgentProcessObservation: Equatable, Sendable {
    public var agent: AgentKind
    public var snapshot: ProcessSnapshot

    public init(agent: AgentKind, snapshot: ProcessSnapshot) {
        self.agent = agent
        self.snapshot = snapshot
    }
}

public struct AgentProcessDetector: Sendable {
    public var agentConfigurations: [AgentConfiguration]

    public init(agentConfigurations: [AgentConfiguration] = AgentConfiguration.v1Defaults) {
        self.agentConfigurations = agentConfigurations
    }

    public init(settings: AgentWakeSettings) {
        self.init(agentConfigurations: settings.agents)
    }

    public func observations(in snapshots: [ProcessSnapshot]) -> [AgentProcessObservation] {
        let snapshotsByPID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.pid, $0) })
        return snapshots.compactMap { snapshot in
            observation(for: snapshot, snapshotsByPID: snapshotsByPID)
        }
    }

    private func observation(
        for snapshot: ProcessSnapshot,
        snapshotsByPID: [Int32: ProcessSnapshot]
    ) -> AgentProcessObservation? {
        for configuration in agentConfigurations where configuration.isEnabled {
            guard let kind = AgentKind(agentID: configuration.id) else {
                continue
            }

            let executableNames = kind.defaultExecutableNames.union(configuration.executableNames)
            guard !snapshot.matchingExecutableNames.isDisjoint(with: executableNames) else {
                continue
            }
            guard !shouldExclude(snapshot: snapshot, for: kind, snapshotsByPID: snapshotsByPID) else {
                continue
            }

            return AgentProcessObservation(agent: kind, snapshot: snapshot)
        }

        return nil
    }

    private func shouldExclude(
        snapshot: ProcessSnapshot,
        for kind: AgentKind,
        snapshotsByPID: [Int32: ProcessSnapshot]
    ) -> Bool {
        if kind == .antigravityDesktop {
            // The worker sends hooks and owns the tasks. Listing its window
            // as well would offer two separate holds for one idle app.
            guard let parentPID = snapshot.parentPID, let parent = snapshotsByPID[parentPID],
                  let executable = parent.executablePath, executable.hasSuffix(".app/Contents/MacOS/Antigravity")
            else { return true }
            let contents = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent()
            return snapshot.executablePath != contents.appendingPathComponent("Resources/bin/language_server").path
        }
        guard kind == .codexCLI, let executablePath = snapshot.executablePath else {
            return false
        }

        if executablePath.contains(".app/Contents/Resources/codex"),
           isPrimaryCodexDesktopAppServer(snapshot: snapshot, snapshotsByPID: snapshotsByPID) {
            return false
        }

        let appServerPathFragments = [
            ".app/Contents/Resources/codex",
            "/.vscode/extensions/openai.chatgpt-"
        ]
        return appServerPathFragments.contains { executablePath.contains($0) }
    }

    private func isPrimaryCodexDesktopAppServer(
        snapshot: ProcessSnapshot,
        snapshotsByPID: [Int32: ProcessSnapshot]
    ) -> Bool {
        guard let parentPID = snapshot.parentPID,
              let parent = snapshotsByPID[parentPID],
              parent.processName == "Codex",
              parent.executablePath?.hasSuffix("/Contents/MacOS/Codex") == true else {
            return false
        }

        return true
    }
}

public enum StablePathHash {
    public static func sha256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
