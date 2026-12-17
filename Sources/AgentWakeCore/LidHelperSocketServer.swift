import Darwin
import Foundation

/// The helper's socket: accepts one request per connection and answers it.
///
/// Kept apart from the daemon's `main` so it can be exercised without root.
/// Clients are served one at a time, each with a deadline on both reading and
/// writing, so a client that connects and goes quiet delays the next one by at
/// most that deadline and can never block the helper's own timer.
public final class LidHelperSocketServer: @unchecked Sendable {
    public static let maxRequestBytes = 16 * 1024

    private let socketPath: String
    private let core: LidHelperCore
    private let coreQueue: DispatchQueue
    private let socketOwnerUID: UInt32?
    private let timeoutSeconds: Int
    private let lock = NSLock()
    private var listener: Int32 = -1

    /// `socketOwnerUID` is the user allowed to connect. When set and the process
    /// is root, the socket is handed to that user with mode 0600. `core` is only
    /// ever touched on `coreQueue`.
    public init(
        socketPath: String,
        core: LidHelperCore,
        coreQueue: DispatchQueue,
        socketOwnerUID: UInt32?,
        timeoutSeconds: Int = 3
    ) {
        self.socketPath = socketPath
        self.core = core
        self.coreQueue = coreQueue
        self.socketOwnerUID = socketOwnerUID
        self.timeoutSeconds = timeoutSeconds
    }

    public func start() throws {
        // A client that disconnects before reading its reply must not kill the helper.
        signal(SIGPIPE, SIG_IGN)

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw UnixSocketIO.Failure(message: "socket failed: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        unlink(socketPath)

        do {
            try UnixSocketIO.withAddress(path: socketPath) { address, length in
                guard bind(descriptor, address, length) == 0 else {
                    throw UnixSocketIO.Failure(message: "bind failed: \(String(cString: strerror(errno)))")
                }
            }
            if geteuid() == 0 {
                _ = chown(socketPath, socketOwnerUID ?? 0, 0)
            }
            _ = chmod(socketPath, 0o600)
            guard listen(descriptor, 32) == 0 else {
                throw UnixSocketIO.Failure(message: "listen failed: \(String(cString: strerror(errno)))")
            }
        } catch {
            close(descriptor)
            unlink(socketPath)
            throw error
        }

        lock.withLock { listener = descriptor }
        let thread = Thread { [weak self] in
            self?.acceptLoop(descriptor)
        }
        thread.name = "agentwake-helper-accept"
        thread.start()
    }

    public func stop() {
        let descriptor = lock.withLock { () -> Int32 in
            let current = listener
            listener = -1
            return current
        }
        guard descriptor >= 0 else {
            return
        }
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
        unlink(socketPath)
    }

    private func acceptLoop(_ descriptor: Int32) {
        while true {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if UnixSocketIO.shouldKeepAccepting(after: errno) {
                    continue
                }
                return
            }
            UnixSocketIO.configure(client, timeoutSeconds: timeoutSeconds)
            // This is a long-lived Foundation thread without a run loop.
            autoreleasepool { serve(client) }
            close(client)
        }
    }

    private func serve(_ client: Int32) {
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(client, &uid, &gid) == 0 else {
            return
        }

        let response: LidHelperResponse
        do {
            let data = try UnixSocketIO.read(from: client, maxBytes: Self.maxRequestBytes)
            let request = try JSONDecoder().decode(LidHelperRequest.self, from: data)
            response = coreQueue.sync {
                core.handle(request, peerUID: uid)
            }
        } catch {
            response = LidHelperResponse(ok: false, message: "Bad request", refusal: .badRequest)
        }

        if let data = try? JSONEncoder().encode(response) {
            try? UnixSocketIO.write(data, to: client)
        }
    }
}
