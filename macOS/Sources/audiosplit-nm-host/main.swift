import AudioSplitCore
import Foundation

// Chrome native-messaging host: com.audiosplit.engine
// Chrome launches this per request; it hands the extension the engine's loopback port and
// per-launch token. It never carries audio. Chrome's host manifest restricts callers to the
// AudioSplit extension ID (allowed_origins).
//
// Framing: 4-byte native-endian length + UTF-8 JSON, both directions.

func readMessage() -> [String: Any]? {
    let header = FileHandle.standardInput.readData(ofLength: 4)
    guard header.count == 4 else { return nil }
    let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard length > 0, length <= 64 * 1024 else { return nil }
    let body = FileHandle.standardInput.readData(ofLength: Int(length))
    guard body.count == Int(length) else { return nil }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
}

func writeMessage(_ object: [String: Any]) {
    guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
    var length = UInt32(body.count)
    let out = FileHandle.standardOutput
    out.write(Data(bytes: &length, count: 4))
    out.write(body)
}

while let message = readMessage() {
    switch message["type"] as? String {
    case "getSession":
        if let s = SessionInfo.readLive() {
            writeMessage(["type": "session", "ok": true, "port": Int(s.port), "token": s.token,
                          "version": s.version, "pid": Int(s.pid)])
        } else {
            writeMessage(["type": "session", "ok": false, "error": "engine_not_running",
                          "message": "The AudioSplit engine is not running. Start AudioSplit, then try again."])
        }
    case "ping":
        writeMessage(["type": "pong", "ok": true])
    default:
        writeMessage(["type": "error", "ok": false, "error": "unknown_request"])
    }
}
