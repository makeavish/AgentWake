import Darwin
import Foundation

/// A display-only excerpt. Deliberately not Codable.
struct TaskPreview: Equatable, Sendable {
    let text: String

    init?(_ prompt: String) {
        // Bound work even for pasted documents and pathological combining marks.
        let bytes = prompt.utf8.prefix(1_024)
        let prefix = String(decoding: bytes, as: UTF8.self)
        var line = ""
        var space = false
        var shortened = bytes.endIndex != prompt.utf8.endIndex
        for scalar in prefix.unicodeScalars {
            if CharacterSet.newlines.contains(scalar), !line.isEmpty {
                shortened = true
                break
            }
            if scalar.properties.isWhitespace {
                space = !line.isEmpty
                continue
            }
            guard !scalar.properties.isBidiControl, scalar.properties.generalCategory != .control else { continue }
            if space { line += " " }
            space = false
            line.unicodeScalars.append(scalar)
        }
        guard !line.isEmpty else { return nil }
        var excerpt = String(line.prefix(60))
        if excerpt != line { shortened = true }
        // Leave room for the delivery identifier in one atomic pipe write.
        while excerpt.utf8.count > 384 {
            excerpt.removeLast()
            shortened = true
        }
        guard !excerpt.isEmpty else { return nil }
        if shortened {
            if excerpt.count == 60 { excerpt.removeLast() }
            excerpt = excerpt.trimmingCharacters(in: .whitespaces) + "…"
        }
        text = excerpt
    }
}

/// A one-way, nonblocking FIFO in the private runtime directory. Only a
/// subscribed app reads it. No bytes are stored in the filesystem.
/// The monitor owns the reader and accesses it only on its serial queue.
final class TaskPreviewPipe {
    private static let frameSize = Int(PIPE_BUF)
    private let path: String
    private let reader: Int32
    private var pending: [String: (preview: TaskPreview, received: TimeInterval)] = [:]

    init?(paths: AgentWakePaths) {
        guard (try? ControlRuntimeStore(paths: paths).prepareRuntimeDirectory()) != nil else { return nil }
        let path = paths.taskPreviewPipeURL.path
        // The instance lock excludes another live reader. Only replace a
        // leftover FIFO from an interrupted run, never a regular file or link.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard Self.isPrivatePipe(info), unlink(path) == 0 else { return nil }
        }
        guard mkfifo(path, 0o600) == 0 else { return nil }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0, fstat(fd, &info) == 0, Self.isPrivatePipe(info) else {
            if fd >= 0 { close(fd) }
            return nil
        }
        self.path = path
        reader = fd
    }

    deinit {
        var opened = stat(), current = stat()
        if fstat(reader, &opened) == 0, lstat(path, &current) == 0,
           opened.st_dev == current.st_dev, opened.st_ino == current.st_ino {
            unlink(path)
        }
        close(reader)
    }

    private static func isPrivatePipe(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFIFO && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }

    private static func hasConsent(for agent: AgentKind, paths: AgentWakePaths) -> Bool {
        // Check the saved opt-in independently of the pipe. A stale endpoint
        // or a malformed preference must never enable previews on its own.
        let fd = open(paths.settingsURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_size > 0, info.st_size <= 1_048_576,
              let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let settings = try? JSONDecoder().decode(AgentWakeSettings.self, from: data) else { return false }
        return settings.showTaskPreviews && settings.agents.contains { $0.id == agent.id && $0.isEnabled }
            && settings.integrationSuppressions[agent.id]?.doNotAutoInstall != true
    }

    /// Hook side. A missing, full or disconnected pipe just drops the preview.
    static func send(_ input: Data, for agent: AgentKind, name: String, paths: AgentWakePaths) {
        let path = paths.taskPreviewPipeURL.path
        var info = stat()
        guard lstat(path, &info) == 0, isPrivatePipe(info), hasConsent(for: agent, paths: paths) else { return }

        let fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, isPrivatePipe(info), fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
              let payload = try? JSONSerialization.jsonObject(with: input) as? [String: Any] else { return }
        let prompt: String?
        if agent == .antigravityCLI {
            guard payload["hookEventName"] as? String == "PreInvocation", payload["invocationNum"] as? Int == 0 else { return }
            prompt = payload["lastUserInput"] as? String
        } else {
            guard payload["hook_event_name"] as? String == "UserPromptSubmit" else { return }
            prompt = payload["prompt"] as? String
        }
        guard let prompt, let preview = TaskPreview(prompt) else { return }

        let bytes = Data("\(name)\t\(preview.text)".utf8)
        guard bytes.count <= frameSize else { return }
        var frame = Data(count: frameSize)
        frame.replaceSubrange(0..<bytes.count, with: bytes)
        _ = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Called after enumerating event files. A concurrent submission can
    /// already be in the pipe but not yet renamed, so allow a short overlap.
    func collect() {
        let now = ProcessInfo.processInfo.systemUptime
        pending = pending.filter { now - $0.value.received < 5 }
        var frame = [UInt8](repeating: 0, count: Self.frameSize)
        for _ in 0..<128 {
            let count = read(reader, &frame, Self.frameSize)
            guard count > 0 else { break }
            guard count == Self.frameSize,
                  let payload = String(bytes: frame.prefix(while: { $0 != 0 }), encoding: .utf8),
                  let tab = payload.firstIndex(of: "\t"), pending.count < 128,
                  let preview = TaskPreview(String(payload[payload.index(after: tab)...])) else { continue }
            pending[String(payload[..<tab])] = (preview, now)
        }
    }

    func take(_ name: String) -> TaskPreview? {
        pending.removeValue(forKey: name)?.preview
    }
}
