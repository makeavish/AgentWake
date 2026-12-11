import Foundation

public enum PowerSource: String, Equatable, Sendable {
    case ac
    case battery
    case unknown
}

public enum PowerSourceReader {
    public static func current() -> PowerSource {
        parse(pmsetBatteryOutput: pmsetBatteryOutput() ?? "")
    }

    /// Power source and battery level from a single `pmset` call.
    public static func snapshot() -> (source: PowerSource, batteryPercent: Int?) {
        guard let output = pmsetBatteryOutput() else {
            return (.unknown, nil)
        }
        return (parse(pmsetBatteryOutput: output), parseBatteryPercent(pmsetBatteryOutput: output))
    }

    public static func currentBatteryPercent() -> Int? {
        guard let output = pmsetBatteryOutput() else {
            return nil
        }

        return parseBatteryPercent(pmsetBatteryOutput: output)
    }

    private static func pmsetBatteryOutput() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "batt"]

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            return nil
        }

        return String(data: data, encoding: .utf8) ?? ""
    }

    public static func parse(pmsetBatteryOutput output: String) -> PowerSource {
        if output.localizedCaseInsensitiveContains("Battery Power") {
            return .battery
        }

        if output.localizedCaseInsensitiveContains("AC Power") {
            return .ac
        }

        return .unknown
    }

    public static func parseBatteryPercent(pmsetBatteryOutput output: String) -> Int? {
        let pattern = #"(\d{1,3})%;"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output),
              let percent = Int(output[range]),
              (0...100).contains(percent) else {
            return nil
        }

        return percent
    }
}
