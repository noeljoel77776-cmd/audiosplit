import Foundation

/// Wire protocol v1 shared with the Chrome extension. See shared/protocols/PROTOCOL.md.
public enum Wire {
    public static let version = 1
    public static let subprotocol = "audiosplit.v1"
    public static let tokenPrefix = "tk."

    /// Binary audio frame header (little-endian), 16 bytes:
    /// magic u32 'ASP1' | seq u32 | frames u32 | channels u16 | flags u16 | Float32 interleaved PCM
    public static let frameMagic: UInt32 = 0x3150_5341 // "ASP1" as LE bytes
    public static let headerSize = 16
    public static let maxFramesPerPacket = 8192
    public static let maxChannels = 8

    public struct FrameHeader: Equatable, Sendable {
        public let seq: UInt32
        public let frames: Int
        public let channels: Int
    }

    public enum FrameError: Error, Equatable { case tooShort, badMagic, badShape, lengthMismatch }

    /// Validates a binary packet; returns the header. Payload starts at `headerSize`.
    public static func parseFrame(_ bytes: UnsafeRawBufferPointer) throws(FrameError) -> FrameHeader {
        guard bytes.count >= headerSize else { throw .tooShort }
        let magic = bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
        guard magic == frameMagic else { throw .badMagic }
        let seq = bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        let frames = Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian)
        let channels = Int(bytes.loadUnaligned(fromByteOffset: 12, as: UInt16.self).littleEndian)
        guard (1...maxFramesPerPacket).contains(frames), (1...maxChannels).contains(channels) else { throw .badShape }
        guard bytes.count == headerSize + frames * channels * 4 else { throw .lengthMismatch }
        return FrameHeader(seq: seq, frames: frames, channels: channels)
    }

    /// Builds a packet (used by tests and the synthetic client).
    public static func makeFrame(seq: UInt32, samples: [Float], channels: Int) -> Data {
        var d = Data(capacity: headerSize + samples.count * 4)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(frameMagic); put(seq); put(UInt32(samples.count / channels)); put(UInt16(channels)); put(UInt16(0))
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    // MARK: JSON messages (client → engine)

    public struct Envelope: Decodable { public let type: String }

    public struct Hello: Codable, Sendable {
        public let type: String
        public let role: String           // "control" | "stream"
        public let version: Int
        // stream role only
        public let streamId: String?
        public let tabId: Int?
        public let title: String?
        public let url: String?
        public let favIconUrl: String?
        public let sampleRate: Double?
        public let channels: Int?
        public let format: String?        // "f32le-interleaved"
        public let deviceUID: String?
    }

    public struct TabInfo: Codable, Sendable, Equatable {
        public let tabId: Int
        public let windowId: Int?
        public let title: String
        public let url: String
        public let favIconUrl: String?
        public let audible: Bool?
        public let active: Bool?
    }

    public struct Tabs: Codable { public let type: String; public let tabs: [TabInfo] }
    public struct Route: Codable { public let type: String; public let streamId: String; public let deviceUID: String? }
    public struct SetVolume: Codable { public let type: String; public let streamId: String; public let volume: Float }
    public struct SetMute: Codable { public let type: String; public let streamId: String; public let muted: Bool }
    public struct StreamMetaUpdate: Codable {
        public let type: String; public let streamId: String; public let title: String; public let url: String
        public let favIconUrl: String?
    }

    // MARK: JSON messages (engine → client)

    public struct EngineState: Codable, Sendable {
        public var type = "state"
        public let engineVersion: String
        public let devices: [AudioDeviceInfo]
        public let streams: [StreamStatus]
        public let tabs: [TabInfo]
        public let latencyMs: Int
    }

    public struct ErrorMessage: Codable { public var type = "error"; public let code: String; public let message: String }
    public struct StopCapture: Codable { public var type = "stopCapture"; public let streamId: String }

    // MARK: Validation

    public static func isValidStreamId(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    public static func clip(_ s: String?, _ max: Int = 2048) -> String {
        guard let s else { return "" }
        return s.count > max ? String(s.prefix(max)) : s
    }

    public static func isValidSampleRate(_ r: Double) -> Bool { r >= 8000 && r <= 192_000 && r.isFinite }
}
