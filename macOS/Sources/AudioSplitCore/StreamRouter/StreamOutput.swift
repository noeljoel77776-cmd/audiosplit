import AVFoundation
import AudioToolbox

public enum OutputError: Error, CustomStringConvertible {
    case setDeviceFailed(String, Error)
    case deviceMismatch(expected: UInt32, actual: UInt32)
    case startFailed(Error)
    case badFormat

    public var description: String {
        switch self {
        case let .setDeviceFailed(name, e): "Could not bind output to \(name): \(e.localizedDescription)"
        case let .deviceMismatch(e, a): "Output bound to device \(a) instead of \(e) — refusing to play (would leak audio)"
        case let .startFailed(e): "Audio engine failed to start: \(e.localizedDescription)"
        case .badFormat: "Unsupported stream format"
        }
    }
}

/// One AVAudioEngine pinned to one physical output device, playing one stream.
///
/// A dedicated engine per stream keeps streams fully independent: rerouting, a device
/// vanishing, or an engine failing affects only that stream. Core Audio mixes multiple
/// clients on the same device, so two streams may share a device.
///
/// Safety rule: the engine is only started after the output unit is confirmed bound to the
/// requested device. If binding fails we throw rather than fall back to the system default
/// output, because the default device may belong to the other listener.
final class StreamOutput {
    let engine = AVAudioEngine()
    let deviceID: AudioDeviceID
    let deviceUID: String
    /// Device format at bind time; a change means the graph must be rebuilt.
    let deviceSampleRate: Double
    let deviceChannels: Int
    private var configObserver: NSObjectProtocol?

    init(renderer: StreamRenderer, device: AudioDeviceInfo, sampleRate: Double, channels: Int,
         onConfigurationChange: @escaping @Sendable () -> Void) throws {
        deviceID = device.id
        deviceUID = device.uid
        deviceSampleRate = device.sampleRate
        deviceChannels = device.outputChannels
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channels)) else { throw OutputError.badFormat }

        let output = engine.outputNode
        do {
            try output.auAudioUnit.setDeviceID(device.id)
        } catch {
            throw OutputError.setDeviceFailed(device.name, error)
        }
        guard output.auAudioUnit.deviceID == device.id else {
            throw OutputError.deviceMismatch(expected: device.id, actual: output.auAudioUnit.deviceID)
        }

        let source = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList -> OSStatus in
            renderer.render(frameCount: Int(frameCount),
                            into: UnsafeMutableAudioBufferListPointer(bufferList))
            return noErr
        }
        engine.attach(source)
        // The main mixer performs sample-rate and channel conversion to the device format.
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: output, format: nil)

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in onConfigurationChange() }

        renderer.requestReset()
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stop()
            throw OutputError.startFailed(error)
        }
        // Re-verify after start: never let a stream play on a device it was not assigned to.
        guard output.auAudioUnit.deviceID == device.id else {
            let actual = output.auAudioUnit.deviceID
            stop()
            throw OutputError.deviceMismatch(expected: device.id, actual: actual)
        }
    }

    var isRunning: Bool { engine.isRunning }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.stop()
        engine.reset()
    }

    deinit { stop() }
}
