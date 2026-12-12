import CoreAudio
import Foundation
import Synchronization

/// A process that Core Audio knows about (anything that has opened an audio client).
public struct AudioProcessInfo: Sendable, Hashable {
    /// Core Audio process object ID (input to a process tap).
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    /// True while the process is actively sending audio to an output device.
    public let isRunningOutput: Bool
}

public enum AppTapError: Error, CustomStringConvertible {
    case unsupported
    case noProcesses
    case createTap(OSStatus)
    case readFormat(OSStatus)
    case createAggregate(OSStatus)
    case ioProc(OSStatus)
    case start(OSStatus)

    public var description: String {
        switch self {
        case .unsupported: "Per-app audio capture needs macOS 14.4 or newer."
        case .noProcesses: "That app has no audio process right now — start playback and try again."
        case let .createTap(s): "Could not create the audio tap (\(s)). Allow AudioSplit under System Settings → Privacy & Security → Screen & System Audio Recording."
        case let .readFormat(s): "Could not read the tap's audio format (\(s))."
        case let .createAggregate(s): "Could not create the capture device (\(s))."
        case let .ioProc(s): "Could not attach to the capture device (\(s))."
        case let .start(s): "Could not start capturing (\(s)). Allow AudioSplit under System Settings → Privacy & Security → Screen & System Audio Recording."
        }
    }
}

public enum AppAudio {
    /// Every process with a Core Audio client, via kAudioHardwarePropertyProcessObjectList.
    public static func processes() -> [AudioProcessInfo] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = HAL.address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        let me = getpid()
        return ids.compactMap { id in
            let pid: pid_t = HAL.get(id, kAudioProcessPropertyPID, default: -1)
            guard pid > 0, pid != me else { return nil }
            let bundle = HAL.string(id, kAudioProcessPropertyBundleID) ?? ""
            let running: UInt32 = HAL.get(id, kAudioProcessPropertyIsRunningOutput, default: 0)
            return AudioProcessInfo(objectID: id, pid: pid, bundleID: bundle, isRunningOutput: running != 0)
        }
    }
}

/// Captures the mixed output of one or more processes with a Core Audio process tap and feeds it
/// into a `StreamRenderer` (so it is routed exactly like a Chrome tab). While tapped, the app's
/// own output is muted (`mutedWhenTapped`), so it is heard only on the device AudioSplit routes to.
///
/// Flow: CATapDescription → AudioHardwareCreateProcessTap → private aggregate device containing
/// only the tap → IOProc reads the tap's input buffers → interleave → renderer.push.
public final class AppAudioTap: @unchecked Sendable {
    public let sampleRate: Double
    public let channels: Int
    public private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    public private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "audiosplit.apptap", qos: .userInteractive)
    private let scratch: Scratch
    private var description: AnyObject?

    /// Highest absolute sample seen since the last call (decays to 0 on read). If this stays 0 while the
    /// app is playing, macOS is delivering silence — usually the capture permission was denied.
    public func takePeak() -> Float { Float(bitPattern: scratch.peakBits.exchange(0, ordering: .relaxed)) }
    /// Number of IO cycles delivered by the tap so far.
    public var callbackCount: Int { scratch.callbacks.load(ordering: .relaxed) }

    private final class Scratch: @unchecked Sendable {
        let capacity: Int
        let buffer: UnsafeMutablePointer<Float>
        weak var renderer: StreamRenderer?
        let peakBits = Atomic<UInt32>(0)
        let callbacks = Atomic<Int>(0)
        init(capacity: Int) {
            self.capacity = capacity
            buffer = .allocate(capacity: capacity)
            buffer.initialize(repeating: 0, count: capacity)
        }
        deinit { buffer.deallocate() }
    }

    /// Creates the tap and reads its format. Call `start(feeding:)` afterwards.
    public init(processObjectIDs: [AudioObjectID], name: String) throws {
        guard #available(macOS 14.4, *) else { throw AppTapError.unsupported }
        guard !processObjectIDs.isEmpty else { throw AppTapError.noProcesses }

        let desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        desc.name = "AudioSplit – \(name)"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        description = desc

        var tap = AudioObjectID(kAudioObjectUnknown)
        let s1 = AudioHardwareCreateProcessTap(desc, &tap)
        guard s1 == noErr, tap != kAudioObjectUnknown else { throw AppTapError.createTap(s1) }
        tapID = tap

        var addr = HAL.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let s2 = AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd)
        guard s2 == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else {
            AudioHardwareDestroyProcessTap(tap)
            throw AppTapError.readFormat(s2)
        }
        sampleRate = asbd.mSampleRate
        channels = Int(asbd.mChannelsPerFrame)
        scratch = Scratch(capacity: 16384 * Int(asbd.mChannelsPerFrame))

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioSplit Tap \(name)",
            kAudioAggregateDeviceUIDKey: "com.audiosplit.tap.\(desc.uuid.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let s3 = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg)
        guard s3 == noErr, agg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tap)
            throw AppTapError.createAggregate(s3)
        }
        aggregateID = agg
    }

    /// Starts IO; captured PCM is pushed into `renderer` (interleaved Float32).
    public func start(feeding renderer: StreamRenderer) throws {
        scratch.renderer = renderer
        let scratch = self.scratch
        let channels = self.channels
        var proc: AudioDeviceIOProcID?
        let s1 = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, queue) { _, input, _, _, _ in
            Self.handle(input, channels: channels, scratch: scratch)
        }
        guard s1 == noErr, let proc else { throw AppTapError.ioProc(s1) }
        procID = proc
        let s2 = AudioDeviceStart(aggregateID, proc)
        guard s2 == noErr else { throw AppTapError.start(s2) }
    }

    private static func handle(_ input: UnsafePointer<AudioBufferList>, channels: Int, scratch: Scratch) {
        guard let renderer = scratch.renderer else { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, let firstData = first.mData else { return }
        let firstCh = max(Int(first.mNumberChannels), 1)
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * firstCh)
        guard frames > 0 else { return }
        scratch.callbacks.add(1, ordering: .relaxed)

        if list.count == 1, firstCh == channels {
            // Already interleaved in the format the renderer expects.
            let p = firstData.assumingMemoryBound(to: Float.self)
            notePeak(p, count: frames * channels, scratch: scratch)
            renderer.push(p, frames: frames)
            return
        }
        // Non-interleaved (one buffer per channel): interleave into scratch.
        let n = min(frames, scratch.capacity / channels)
        let out = scratch.buffer
        for (c, buf) in list.prefix(channels).enumerated() {
            guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for f in 0..<n { out[f * channels + c] = data[f] }
        }
        notePeak(out, count: n * channels, scratch: scratch)
        renderer.push(out, frames: n)
    }

    private static func notePeak(_ p: UnsafePointer<Float>, count: Int, scratch: Scratch) {
        var peak: Float = 0
        for i in stride(from: 0, to: count, by: 4) { peak = max(peak, abs(p[i])) }
        let old = Float(bitPattern: scratch.peakBits.load(ordering: .relaxed))
        if peak > old { scratch.peakBits.store(peak.bitPattern, ordering: .relaxed) }
    }

    public func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        scratch.renderer = nil
    }

    deinit { stop() }
}
