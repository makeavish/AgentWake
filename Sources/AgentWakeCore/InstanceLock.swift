import Darwin
import Foundation

/// Makes sure only one copy of the app runs per user.
///
/// A second copy would take over the control socket and run its own safety
/// monitor. The lock is a file held open with `flock`; the kernel releases it
/// when the process exits, however it exits.
public final class InstanceLock {
    private var descriptor: Int32 = -1

    public init() {}

    /// Returns false if another process holds the lock.
    public func acquire(at url: URL) -> Bool {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let opened = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard opened >= 0 else {
            // If the lock file cannot even be opened, do not block the app from starting.
            return true
        }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            close(opened)
            return false
        }
        descriptor = opened
        return true
    }

    public func release() {
        guard descriptor >= 0 else {
            return
        }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit {
        release()
    }
}
