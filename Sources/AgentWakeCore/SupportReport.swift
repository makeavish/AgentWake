import Foundation

public extension MenuBarModel {
    /// Allowlist fixed labels, counts and system readings. No event payload,
    /// free-form process error, helper message or configuration path is copied.
    func redactedReport(temperature: TemperatureReading) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let reading: String
        if case .sample(let sample) = temperature {
            reading = "\(Int(sample.celsius.rounded())) °C, \(sample.isScaleVerified ? "verified" : "unverified")"
        } else {
            reading = "unavailable"
        }
        let agents = AgentKind.allCases.map { agent in
            let record = settings.integrationStates[agent.id]
            let installed = record?.status.rawValue ?? "notInstalled"
            let enabled = settings.agents.contains { $0.id == agent.id && $0.isEnabled }
            return "\(agent.displayName) · \(installed), monitoring \(enabled ? "on" : "off"), complete turn \(record?.verifiedTurnAt == nil ? "unseen" : "seen")"
        }
        return """
        AgentWake \(version)
        \(ProcessInfo.processInfo.operatingSystemVersionString)
        \(status.title)
        Power source · \(power.rawValue)
        Open sessions · \(sessions.count)
        Waiting for input · \(sessions.filter(\.needsInput).count)
        Idle sleep requests · \(assertions.heldAssertions.count)
        Automatic mode · \(lid.automatic ? "on" : "off")
        Desk session · \(lid.deskDeadline == nil ? "no" : "yes")
        SleepDisabled · \(lid.value.map(String.init) ?? "unknown")
        Restoration pending · \(lid.restoring ? "yes" : "no")
        Temperature · \(reading)
        Limits · \(settings.safety.maxLidClosedHours) hr, \(settings.safety.batteryFloorPercent)%, \(settings.safety.temperatureCutoffCelsius) °C

        \(agents.joined(separator: "\n"))
        """
    }
}
