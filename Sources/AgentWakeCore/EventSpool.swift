import Darwin
import Foundation

/// A directory that hooks drop events into and the app reads from.
///
/// A hook writes one small file and exits. It never opens a connection, never
/// waits for a reply and never depends on the app running, so it cannot stall
/// or crash either side. Events written while the app is down are picked up at
/// the next launch.
public struct EventSpool: Sendable {
    public static let maxPendingEvents = 2_000
    public static let maxEventBytes = 16 * 1024

    public let directory: URL
    let paths: AgentWakePaths?

    public init(directory: URL) {
        self.directory = directory
        paths = nil
    }

    public init(paths: AgentWakePaths = .defaultPaths()) {
        self.paths = paths
        directory = paths.eventSpoolDirectory
    }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = chmod(directory.path, 0o700)
    }

    /// Writes one event. Throws rather than blocking; callers ignore the error.
    public func write(_ event: HookAdapterEvent) throws {
        try write(event, beforePublish: { _ in })
    }

    func write(_ event: HookAdapterEvent, beforePublish: (String) -> Void) throws {
        try prepare()
        if let pending = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
           pending.count >= Self.maxPendingEvents {
            // Nobody is reading. Dropping is better than filling the disk.
            return
        }

        let data = try JSONEncoder().encode(event)
        let millis = UInt64(Date().timeIntervalSince1970 * 1000)
        let unique = UUID().uuidString
        let temporary = directory.appendingPathComponent(".tmp-\(unique)")
        // The CLI repaints its status as often as every 300 ms. Keep just
        // the latest snapshot per conversation, even when the app is closed.
        let name: String
        if event.isAntigravityStatus, let id = event.integrationSessionId.flatMap(UUID.init(uuidString:)) {
            name = "status-\(id.uuidString).json"
        } else {
            name = String(format: "%020llu-%@.json", millis, unique)
        }
        let final = directory.appendingPathComponent(name)
        try data.write(to: temporary, options: [])
        beforePublish(final.lastPathComponent)
        guard rename(temporary.path, final.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Returns pending events in arrival order and removes them.
    public func drain() -> [HookAdapterEvent] {
        drainNamed().map(\.event)
    }

    var hasPendingDelivery: Bool {
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names?.contains { $0.hasPrefix(".tmp-") || $0.hasSuffix(".json") } == true
    }

    /// The filename identifies one delivery, even across concurrent hooks
    /// whose agent-supplied session, turn, or event IDs are missing or reused.
    func drainNamed() -> [(name: String, event: HookAdapterEvent)] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
            return []
        }

        var events: [(String, HookAdapterEvent)] = []
        let decoder = JSONDecoder()
        for name in names.sorted() {
            var url = directory.appendingPathComponent(name)
            if name.hasPrefix(".tmp-") {
                // A hook that died mid-write leaves one of these behind.
                if let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                   Date().timeIntervalSince(modified) > 60 {
                    try? fileManager.removeItem(at: url)
                }
                continue
            }
            guard name.hasSuffix(".json") else {
                continue
            }
            if name.hasPrefix("status-") {
                // Claim the snapshot so cleanup cannot unlink a newer one.
                let claimed = directory.appendingPathComponent(".tmp-\(UUID().uuidString)")
                guard rename(url.path, claimed.path) == 0 else { continue }
                url = claimed
            }

            defer {
                try? fileManager.removeItem(at: url)
            }
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= Self.maxEventBytes,
                  let data = try? Data(contentsOf: url),
                  let event = try? decoder.decode(HookAdapterEvent.self, from: data) else {
                continue
            }
            events.append((name, event))
        }
        return events
    }
}

/// Calls back when something is written into a directory.
public final class DirectoryWatcher {
    private var source: DispatchSourceFileSystemObject?
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) {
        self.queue = queue
    }

    public func start(directory: URL, onChange: @escaping () -> Void) {
        stop()
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename],
            queue: queue
        )
        source.setEventHandler(handler: onChange)
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        self.source = source
    }

    public func stop() {
        source?.cancel()
        source = nil
    }
}

/// Reports when watched processes exit, using the kernel's exit notification.
public final class ProcessExitWatcher {
    private let queue: DispatchQueue
    private let inspector: ProcessInspecting
    private var sources: [ProcessRef: DispatchSourceProcess] = [:]
    public var onExit: ((ProcessRef) -> Void)?

    public init(queue: DispatchQueue, inspector: ProcessInspecting) {
        self.queue = queue
        self.inspector = inspector
    }

    /// Watches exactly `processes`. Must be called on `queue`.
    /// Returns the processes that were already gone.
    @discardableResult
    public func setWatched(_ processes: Set<ProcessRef>) -> [ProcessRef] {
        for (process, source) in sources where !processes.contains(process) {
            source.cancel()
            sources[process] = nil
        }

        var alreadyGone: [ProcessRef] = []

        // The kernel notification is the fast path. Checking again here covers a
        // notification that never arrives, and a PID that now belongs to a
        // different process.
        for (process, source) in sources where !inspector.isAlive(process) {
            source.cancel()
            sources[process] = nil
            alreadyGone.append(process)
        }

        for process in processes where sources[process] == nil && !alreadyGone.contains(process) {
            guard inspector.isAlive(process) else {
                alreadyGone.append(process)
                continue
            }
            let source = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else {
                    return
                }
                self.sources[process]?.cancel()
                self.sources[process] = nil
                self.onExit?(process)
            }
            source.resume()
            sources[process] = source

            // The process may have exited between the liveness check and the watch.
            if !inspector.isAlive(process) {
                source.cancel()
                sources[process] = nil
                alreadyGone.append(process)
            }
        }
        return alreadyGone
    }

    public func stop() {
        sources.values.forEach { $0.cancel() }
        sources = [:]
    }
}
