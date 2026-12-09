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
        fileManager: FileManager = .default
    ) throws {
        let target = destinationURL.resolvingSymlinksInPath()
        let directoryURL = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let existingMode = (try? fileManager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        let temporaryURL = directoryURL.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporaryURL.path])
        }

        do {
            let handle = try FileHandle(forWritingTo: temporaryURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            if let existingMode {
                _ = chmod(temporaryURL.path, mode_t(existingMode.uint16Value))
            }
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
