import Darwin
import Foundation

/// O_NONBLOCK prevents a FIFO from waiting for a writer before fstat can reject it.
nonisolated enum RegularMetadataFile {
    static func open(_ url: URL) throws -> FileHandle {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
