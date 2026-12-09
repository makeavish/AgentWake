import Darwin
import Foundation

/// Read-only facts about running processes.
public protocol ProcessInspecting: Sendable {
    func reference(for pid: Int32) -> ProcessRef?
    func parentPID(of pid: Int32) -> Int32?
    func name(of pid: Int32) -> String?
    func childPIDs(of pid: Int32) -> [Int32]
    /// Total CPU seconds the process has used since it started.
    func cpuSeconds(of pid: Int32) -> Double?
}

public extension ProcessInspecting {
    func isAlive(_ process: ProcessRef) -> Bool {
        guard let current = reference(for: process.pid) else {
            return false
        }
        guard let expected = process.startTime, let actual = current.startTime else {
            return true
        }
        return abs(expected.timeIntervalSince(actual)) < 1
    }

    /// Descendants of `pid`, breadth first, bounded so a runaway tree stays cheap.
    func descendants(of pid: Int32, limit: Int = 256, maxDepth: Int = 6) -> [Int32] {
        var result: [Int32] = []
        var frontier = [pid]
        var seen: Set<Int32> = [pid]
        var depth = 0
        while !frontier.isEmpty, depth < maxDepth, result.count < limit {
            var next: [Int32] = []
            for parent in frontier {
                for child in childPIDs(of: parent) where seen.insert(child).inserted {
                    result.append(child)
                    next.append(child)
                    if result.count >= limit {
                        return result
                    }
                }
            }
            frontier = next
            depth += 1
        }
        return result
    }
}

public struct LibprocProcessInspector: ProcessInspecting {
    public init() {}

    public func reference(for pid: Int32) -> ProcessRef? {
        guard let info = bsdInfo(for: pid) else {
            return nil
        }
        // A zombie has exited; only its parent has yet to collect it.
        guard info.pbi_status != UInt32(SZOMB) else {
            return nil
        }
        return ProcessRef(pid: pid, startTime: Self.startTime(from: info))
    }

    public func parentPID(of pid: Int32) -> Int32? {
        guard let info = bsdInfo(for: pid) else {
            return nil
        }
        return Int32(info.pbi_ppid)
    }

    public func name(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        if length > 0 {
            let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return URL(fileURLWithPath: path).lastPathComponent
        }

        guard let info = bsdInfo(for: pid) else {
            return nil
        }
        return withUnsafeBytes(of: info.pbi_comm) { rawBuffer in
            let characters = rawBuffer.bindMemory(to: UInt8.self)
            let end = characters.firstIndex(of: 0) ?? characters.endIndex
            return String(decoding: characters[..<end], as: UTF8.self)
        }
    }

    public func childPIDs(of pid: Int32) -> [Int32] {
        let capacity = 512
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listchildpids(pid, buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else {
            return []
        }
        let filled = Array(pids[0..<min(Int(count), capacity)])
        return filled.filter { $0 > 0 }.map { Int32($0) }
    }

    public func cpuSeconds(of pid: Int32) -> Double? {
        var info = proc_taskinfo()
        let size = MemoryLayout<proc_taskinfo>.size
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            proc_pidinfo(pid, PROC_PIDTASKINFO, 0, pointer, Int32(size))
        }
        guard result == Int32(size) else {
            return nil
        }
        let ticks = info.pti_total_user &+ info.pti_total_system
        return Double(ticks) * Self.secondsPerTick
    }

    private func bsdInfo(for pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(size))
        }
        return result == Int32(size) ? info : nil
    }

    private static func startTime(from info: proc_bsdinfo) -> Date {
        Date(
            timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        )
    }

    /// Task times are reported in Mach time units, which are not nanoseconds on Apple silicon.
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        guard timebase.denom != 0 else {
            return 1e-9
        }
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()
}

public enum ProcessAncestry {
    /// Programs that only launch something else. A hook's nearest ancestor that
    /// is not one of these is the first guess at the agent process.
    static let launcherNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "env", "nice", "nohup", "timeout"
    ]

    /// Ancestors of `pid`, nearest first, stopping before launchd.
    public static func ancestors(
        of pid: Int32,
        inspector: ProcessInspecting,
        maxDepth: Int = 16
    ) -> [(process: ProcessRef, name: String)] {
        var result: [(ProcessRef, String)] = []
        var seen: Set<Int32> = [pid]
        var current = inspector.parentPID(of: pid)
        while let candidate = current, candidate > 1, seen.insert(candidate).inserted, result.count < maxDepth {
            guard let reference = inspector.reference(for: candidate) else {
                break
            }
            result.append((reference, inspector.name(of: candidate) ?? ""))
            current = inspector.parentPID(of: candidate)
        }
        return result
    }

    /// The chain a hook reports: its ancestors with leading shells dropped.
    public static func agentCandidates(
        forHookProcess pid: Int32,
        inspector: ProcessInspecting
    ) -> [ProcessRef] {
        let chain = ancestors(of: pid, inspector: inspector)
        let firstReal = chain.firstIndex { !isLauncher($0.name) } ?? chain.startIndex
        return chain[firstReal...].map(\.process)
    }

    static func isLauncher(_ name: String) -> Bool {
        let trimmed = name.hasPrefix("-") ? String(name.dropFirst()) : name
        return launcherNames.contains(trimmed)
    }
}

/// Keeps a short history of CPU use per watched process.
public final class ProcessActivityTracker {
    public let window: TimeInterval
    public let sampleInterval: TimeInterval
    private let inspector: ProcessInspecting
    private var samples: [ProcessRef: [(at: Date, cpuSeconds: Double)]] = [:]

    public init(
        inspector: ProcessInspecting,
        window: TimeInterval = 5 * 60,
        sampleInterval: TimeInterval = 15
    ) {
        self.inspector = inspector
        self.window = window
        self.sampleInterval = sampleInterval
    }

    /// Samples each process if its last sample is old enough, and forgets the rest.
    public func sample(_ processes: Set<ProcessRef>, at now: Date) {
        samples = samples.filter { processes.contains($0.key) }
        for process in processes {
            if let last = samples[process]?.last, now.timeIntervalSince(last.at) < sampleInterval {
                continue
            }
            guard inspector.isAlive(process) else {
                continue
            }
            let tree = [process.pid] + inspector.descendants(of: process.pid)
            let total = tree.compactMap { inspector.cpuSeconds(of: $0) }.reduce(0, +)
            var history = samples[process] ?? []
            history.append((now, total))
            history.removeAll { now.timeIntervalSince($0.at) > window * 1.5 }
            samples[process] = history
        }
    }

    public func evidence(for process: ProcessRef, at now: Date) -> ProcessEvidence? {
        guard inspector.isAlive(process) else {
            return nil
        }

        let newestStart = inspector.descendants(of: process.pid)
            .compactMap { inspector.reference(for: $0)?.startTime }
            .max()

        var cpuInWindow: Double?
        if let history = samples[process], let latest = history.last {
            let inWindow = history.filter { now.timeIntervalSince($0.at) <= window }
            if let oldest = inWindow.first, latest.at.timeIntervalSince(oldest.at) >= window * 0.8 {
                // Descendants that exit take their CPU time with them, so the
                // total can drop. Count only increases between samples.
                var used = 0.0
                for (previous, next) in zip(inWindow, inWindow.dropFirst()) {
                    used += max(0, next.cpuSeconds - previous.cpuSeconds)
                }
                cpuInWindow = used
            }
        }

        return ProcessEvidence(
            cpuSecondsInWindow: cpuInWindow,
            windowSeconds: window,
            newestDescendantStart: newestStart
        )
    }
}
