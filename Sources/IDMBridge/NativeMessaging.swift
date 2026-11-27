import Foundation

/// Chrome's Native Messaging wire format on stdin/stdout: each message is a
/// 32-bit length in native byte order (little-endian on Apple silicon and
/// Intel), followed by that many bytes of UTF-8 JSON.
public enum NativeMessaging {
    /// Chrome caps host → browser messages at 1 MB; browser → host at 64 MB.
    static let maxIncoming = 64 << 20

    /// Returns the next message, or nil when the browser closed the pipe.
    public static func read(from handle: FileHandle) throws -> Data? {
        guard let header = try readExactly(4, from: handle) else { return nil }
        let length = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length <= maxIncoming else { throw BridgeError.badMessage }
        guard let body = try readExactly(Int(length), from: handle) else { throw BridgeError.badMessage }
        return body
    }

    public static func write(_ message: Data, to handle: FileHandle) throws {
        var length = UInt32(message.count).littleEndian
        var framed = Data(bytes: &length, count: 4)
        framed.append(message)
        try handle.write(contentsOf: framed)
    }

    /// Pipes may return short reads; loop until `count` bytes or EOF.
    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                return data.isEmpty ? nil : data.count == count ? data : nil
            }
            data.append(chunk)
        }
        return data
    }
}
