import Synchronization

/// Single-producer / single-consumer ring buffer of interleaved Float32 frames.
///
/// Producer: the IPC queue that receives network frames.
/// Consumer: the Core Audio real-time render thread.
/// No locks and no allocation after init, so it is safe to touch from the render thread.
/// Indices are monotonically increasing frame counters; position = index % capacity.
public final class AudioRingBuffer: @unchecked Sendable {
    public let channels: Int
    public let capacityFrames: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    public init(channels: Int, capacityFrames: Int) {
        precondition(channels > 0 && capacityFrames > 0)
        self.channels = channels
        self.capacityFrames = capacityFrames
        storage = .allocate(capacity: channels * capacityFrames)
        storage.initialize(repeating: 0, count: channels * capacityFrames)
    }

    deinit { storage.deallocate() }

    /// Frames written but not yet consumed.
    public var availableFrames: Int { writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .acquiring) }

    // MARK: Producer

    /// Copies `frames` interleaved frames in. Returns false (and writes nothing) if there is not enough room;
    /// the producer never moves the read index, the consumer handles latency build-up itself.
    @discardableResult
    public func write(_ src: UnsafePointer<Float>, frames: Int) -> Bool {
        guard frames > 0 else { return true }
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        guard capacityFrames - (w - r) >= frames else { return false }
        var remaining = frames
        var srcFrame = 0
        var pos = w % capacityFrames
        while remaining > 0 {
            let n = min(remaining, capacityFrames - pos)
            (storage + pos * channels).update(from: src + srcFrame * channels, count: n * channels)
            remaining -= n
            srcFrame += n
            pos = 0
        }
        writeIndex.store(w + frames, ordering: .releasing)
        return true
    }

    // MARK: Consumer (render thread only)

    public var readPosition: Int { readIndex.load(ordering: .relaxed) }
    public var writePosition: Int { writeIndex.load(ordering: .acquiring) }

    @inline(__always)
    public func sample(frame: Int, channel: Int) -> Float {
        storage[(frame % capacityFrames) * channels + channel]
    }

    public func setReadPosition(_ frame: Int) {
        readIndex.store(frame, ordering: .releasing)
    }
}
