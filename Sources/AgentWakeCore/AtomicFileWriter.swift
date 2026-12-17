import Darwin
import Foundation

enum AtomicFileWriter {
    /// Replaces the file at `destinationURL` in one step, so a reader never sees
    /// a partial write. A symlink is followed and the file it points to is
    /// replaced; the link itself is left alone. An existing file's permissions
    /// are kept.
    static func write(
        _ data: Data,
        to destinationURL: URL,
        fileManager: FileManager = .default,
        verify: () throws -> Void = {}
    ) throws {
        let target = destinationURL.resolvingSymlinksInPath()
        let directoryURL = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let existingMode = (try? fileManager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        let temporaryURL = directoryURL.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        // Keep one descriptor from creation through sync. In particular, the
        // root helper must never briefly publish a world-readable ledger. A
        // failed create must also report the underlying reason (e.g. ENOSPC).
        let descriptor = open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: temporaryURL.path])
        }

        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            if let existingMode, fchmod(descriptor, mode_t(existingMode.uint16Value)) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: temporaryURL.path])
            }
            try handle.synchronize()
            try handle.close()
            try verify()
            guard rename(temporaryURL.path, target.path) == 0 else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(errno),
                    userInfo: [NSFilePathErrorKey: target.path]
                )
            }
            fsyncDirectory(directoryURL)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    private static func fsyncDirectory(_ directoryURL: URL) {
        let descriptor = open(directoryURL.path, O_RDONLY)
        guard descriptor >= 0 else {
            return
        }

        _ = fsync(descriptor)
        _ = close(descriptor)
    }
}
