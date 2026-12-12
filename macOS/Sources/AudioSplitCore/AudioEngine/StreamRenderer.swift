import AudioToolbox
import Synchronization

/// Pulls audio for one stream out of its ring buffer on the real-time thread.
///
/// * Pre-buffers to `targetFrames` before playing and after every underrun.
/// * Compensates clock drift between Chrome's capture clock and the output device clock by
///   resampling at a ratio within ±0.5% (linear interpolation) driven by a smoothed fill level.
/// * If latency piles up (device was missing, stall), jumps forward instead of playing stale audio.
/// * Per-stream gain with a per-block ramp (no zipper noise), mute, and a peak meter.
public final class StreamRenderer: @unchecked Sendable {
    public let ring: AudioRingBuffer

    // Control (any thread)
    private let volumeBits = Atomic<UInt32>(Float(1).bitPattern)
    private let mutedFlag = Atomic<Bool>(false)
    private let targetFramesValue: Atomic<Int>
    private let resetRequested = Atomic<Bool>(true)

    // Stats (written on render thread / producer, read anywhere)
    private let levelBits = Atomic<UInt32>(0)
    private let underrunCount = Atomic<Int>(0)
    private let overflowCount = Atomic<Int>(0)
    private let renderedCount = Atomic<Int>(0)
    public let receivedFrames = Atomic<Int>(0)
    public let droppedFrames = Atomic<Int>(0)

    // Render-thread-only state
    private var buffering = true
    private var phase: Double = 0
    private var fillAverage: Double = 0
    private var currentGain: Float = 1
    private var heldLevel: Float = 0

    public init(ring: AudioRingBuffer, targetFrames: Int) {
        self.ring = ring
        targetFramesValue = Atomic(max(64, targetFrames))
    }

    public var volume: Float {
        get { Float(bitPattern: volumeBits.load(ordering: .relaxed)) }
        set { volumeBits.store(min(max(newValue, 0), 1).bitPattern, ordering: .relaxed) }
    }
    public var muted: Bool {
        get { mutedFlag.load(ordering: .relaxed) }
        set { mutedFlag.store(newValue, ordering: .relaxed) }
    }
    public var targetFrames: Int {
        get { targetFramesValue.load(ordering: .relaxed) }
        set { targetFramesValue.store(max(64, newValue), ordering: .relaxed) }
    }
    /// Peak level 0...1 with ~300 ms decay, post-gain (what the listener hears).
    public var level: Float { Float(bitPattern: levelBits.load(ordering: .relaxed)) }
    public var underruns: Int { underrunCount.load(ordering: .relaxed) }
    public var overflows: Int { overflowCount.load(ordering: .relaxed) }
    public var renderedFrames: Int { renderedCount.load(ordering: .relaxed) }

    /// Call when (re)attaching to an output: re-prebuffers and resets resampler state.
    public func requestReset() { resetRequested.store(true, ordering: .relaxed) }

    /// Producer side: called with interleaved frames from the network.
    public func push(_ src: UnsafePointer<Float>, frames: Int) {
        receivedFrames.add(frames, ordering: .relaxed)
        if !ring.write(src, frames: frames) {
            droppedFrames.add(frames, ordering: .relaxed)
        }
    }

    /// Real-time render. `out` holds one non-interleaved buffer per channel.
    public func render(frameCount n: Int, into out: UnsafeMutableAudioBufferListPointer) {
        if resetRequested.exchange(false, ordering: .relaxed) {
            buffering = true
            phase = 0
            fillAverage = 0
        }
        let target = targetFrames
        let srcChannels = ring.channels
        let w = ring.writePosition
        var r = ring.readPosition
        var available = w - r

        // Too much latency accumulated (e.g. output was detached): skip to fresh audio.
        if available > target * 3 + 4800 {
            r = w - target
            available = target
            phase = 0
            fillAverage = Double(target)
            overflowCount.add(1, ordering: .relaxed)
        }

        if buffering {
            if available >= target {
                buffering = false
                fillAverage = Double(available)
            } else {
                silence(out, n)
                ring.setReadPosition(r)
                decayLevel(0)
                return
            }
        }

        fillAverage += 0.02 * (Double(available) - fillAverage)
        let error = (fillAverage - Double(target)) / Double(target)
        let ratio = 1.0 + min(0.005, max(-0.005, error * 0.01))

        let needed = Int((phase + Double(n) * ratio).rounded(.up)) + 1
        if available < needed {
            underrunCount.add(1, ordering: .relaxed)
            buffering = true
            silence(out, n)
            ring.setReadPosition(r)
            decayLevel(0)
            return
        }

        let targetGain: Float = muted ? 0 : volume
        let startGain = currentGain
        let gainStep = (targetGain - startGain) / Float(n)
        var peak: Float = 0

        for c in 0..<out.count {
            guard let dst = out[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let sc = min(c, srcChannels - 1)
            var pos = phase
            var g = startGain
            for i in 0..<n {
                let i0 = Int(pos)
                let f = Float(pos - Double(i0))
                let a = ring.sample(frame: r + i0, channel: sc)
                let b = ring.sample(frame: r + i0 + 1, channel: sc)
                let v = (a + (b - a) * f) * g
                dst[i] = v
                let m = abs(v)
                if m > peak { peak = m }
                pos += ratio
                g += gainStep
            }
        }
        currentGain = targetGain

        let end = phase + Double(n) * ratio
        let advance = Int(end)
        phase = end - Double(advance)
        ring.setReadPosition(r + advance)
        renderedCount.add(n, ordering: .relaxed)
        decayLevel(peak)
    }

    private func silence(_ out: UnsafeMutableAudioBufferListPointer, _ n: Int) {
        for c in 0..<out.count {
            if let p = out[c].mData { memset(p, 0, n * MemoryLayout<Float>.size) }
        }
    }

    private func decayLevel(_ peak: Float) {
        heldLevel = max(peak, heldLevel * 0.93)
        levelBits.store(heldLevel.bitPattern, ordering: .relaxed)
    }
}
