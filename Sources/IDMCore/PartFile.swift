import Foundation

/// The in-progress download file. Segments write straight to their byte
/// offsets with `pwrite`, which is safe to call concurrently from several
/// connections (unlike `FileHandle` seek + write).
final class PartFile: @unchecked Sendable {
    let url: URL
    private let fd: Int32
    private let lock = NSLock()
    private var isClosed = false

    /// Creates (or truncates) the file and preallocates `length` bytes if known.
    init(creating url: URL, length: Int64?) throws {
        self.url = url
        fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw Self.posixError() }
        if let length, length > 0, ftruncate(fd, off_t(length)) != 0 {
            let error = Self.posixError()
            Darwin.close(fd)
            throw error
        }
    }

    /// Opens an existing part file for resuming; fails unless it has `length` bytes.
    init(resuming url: URL, length: Int64) throws {
        self.url = url
        fd = open(url.path, O_RDWR)
        guard fd >= 0 else { throw Self.posixError() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size == off_t(length) else {
            Darwin.close(fd)
            throw DownloadError.cannotResume
        }
    }

    func write(_ buffer: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard let base = buffer.baseAddress else { return }
        var written = 0
        while written < buffer.count {
            let n = pwrite(fd, base + written, buffer.count - written, off_t(offset) + off_t(written))
            if n < 0 {
                if errno == EINTR { continue }
                throw Self.posixError()
            }
            written += n
        }
    }

    /// Flushes written data to the disk before resume state that relies on it is saved.
    func sync() {
        lock.withLock {
            guard !isClosed else { return }
            fsync(fd)
        }
    }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            Darwin.close(fd)
        }
    }

    deinit { close() }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
