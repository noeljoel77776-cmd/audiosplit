import Foundation
import Security

/// The handshake record the engine writes so the native-messaging host can tell the
/// extension where to connect. Stored with 0600 permissions in the user's Application Support.
public struct SessionInfo: Codable, Sendable {
    public let version: Int
    public let port: UInt16
    public let token: String
    public let pid: Int32
    public let startedAt: Date

    public init(port: UInt16, token: String) {
        version = Wire.version
        self.port = port
        self.token = token
        pid = ProcessInfo.processInfo.processIdentifier
        startedAt = Date()
    }

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AudioSplit", isDirectory: true)
    }

    public static var fileURL: URL { directory.appendingPathComponent("session.json") }

    public static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "secure random unavailable")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public func write() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let tmp = Self.directory.appendingPathComponent(".session.\(pid).tmp")
        fm.createFile(atPath: tmp.path, contents: try encoder.encode(self), attributes: [.posixPermissions: 0o600])
        _ = try fm.replaceItemAt(Self.fileURL, withItemAt: tmp)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
    }

    /// Reads the session and checks that the owning engine process is still alive.
    public static func readLive() -> SessionInfo? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let s = try? decoder.decode(SessionInfo.self, from: data) else { return nil }
        return kill(s.pid, 0) == 0 ? s : nil
    }

    public static func removeIfOwned() {
        guard let data = try? Data(contentsOf: fileURL),
              let s = try? JSONDecoder.iso.decode(SessionInfo.self, from: data),
              s.pid == ProcessInfo.processInfo.processIdentifier else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
