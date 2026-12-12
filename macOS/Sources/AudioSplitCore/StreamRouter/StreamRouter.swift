import Foundation
import Synchronization

public enum StreamState: String, Codable, Sendable {
    /// No output device chosen yet — stream is received but silent.
    case unassigned
    case playing
    /// Assigned device is disconnected; will resume automatically when it returns.
    case deviceMissing
    case error
}

public struct StreamMeta: Codable, Sendable, Equatable {
    public var tabId: Int
    public var title: String
    public var url: String
    public var favIconUrl: String?

    public init(tabId: Int, title: String, url: String, favIconUrl: String? = nil) {
        self.tabId = tabId; self.title = title; self.url = url; self.favIconUrl = favIconUrl
    }
}

public struct StreamStatus: Codable, Sendable {
    public let streamId: String
    public let meta: StreamMeta
    public let sampleRate: Double
    public let channels: Int
    public let deviceUID: String?
    public let deviceName: String?
    public let state: StreamState
    public let message: String?
    public let volume: Float
    public let muted: Bool
    public let level: Float
    public let bufferedMs: Double
    public let underruns: Int
    public let overflows: Int
    public let receivedFrames: Int
    public let droppedFrames: Int
    public let renderedFrames: Int
    /// Another playing stream uses the same device (audio is mixed there).
    public let sharedDevice: Bool
    /// Core Audio device the stream's output unit is actually bound to (read back from the unit).
    public let boundDeviceID: UInt32?
}

/// Owns every routed stream and its per-stream output engine. All mutation happens on `queue`.
public final class StreamRouter: @unchecked Sendable {
    public let queue = DispatchQueue(label: "audiosplit.router", qos: .userInitiated)
    private let devices: DeviceManager
    private let observers = Mutex<[@Sendable () -> Void]>([])

    private final class Entry {
        let id: String
        var meta: StreamMeta
        let sampleRate: Double
        let channels: Int
        let renderer: StreamRenderer
        var deviceUID: String?
        var output: StreamOutput?
        var state: StreamState = .unassigned
        var message: String?
        var rebuildPending = false
        var recentRebuilds: [Date] = []

        init(id: String, meta: StreamMeta, sampleRate: Double, channels: Int, renderer: StreamRenderer) {
            self.id = id; self.meta = meta; self.sampleRate = sampleRate; self.channels = channels
            self.renderer = renderer
        }
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let latencyMs = Atomic<Int>(60)
    /// Diagnostics sink (routing decisions, engine rebuilds, failures).
    public var log: @Sendable (String) -> Void = { _ in }

    public init(devices: DeviceManager, targetLatencyMs: Int = 60) {
        self.devices = devices
        latencyMs.store(targetLatencyMs, ordering: .relaxed)
        devices.addObserver { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.reconcileDevices() }
        }
    }

    public func addObserver(_ handler: @escaping @Sendable () -> Void) {
        observers.withLock { $0.append(handler) }
    }

    public var targetLatencyMs: Int {
        get { latencyMs.load(ordering: .relaxed) }
        set {
            latencyMs.store(min(max(newValue, 20), 500), ordering: .relaxed)
            queue.async { [self] in
                for e in entries.values { e.renderer.targetFrames = frames(ms: targetLatencyMs, rate: e.sampleRate) }
            }
        }
    }

    // MARK: Stream lifecycle

    /// Registers a new stream (replacing any stream with the same id) and returns its renderer,
    /// whose `push` the transport calls with incoming PCM.
    public func addStream(id: String, meta: StreamMeta, sampleRate: Double, channels: Int,
                          deviceUID: String?) -> StreamRenderer {
        queue.sync {
            if let old = entries.removeValue(forKey: id) {
                old.output?.stop()
                order.removeAll { $0 == id }
            }
            let ring = AudioRingBuffer(channels: channels, capacityFrames: Int(sampleRate * 2))
            let renderer = StreamRenderer(ring: ring, targetFrames: frames(ms: targetLatencyMs, rate: sampleRate))
            let entry = Entry(id: id, meta: meta, sampleRate: sampleRate, channels: channels, renderer: renderer)
            entries[id] = entry
            order.append(id)
            if let deviceUID { attach(entry, to: deviceUID) }
            notify()
            return renderer
        }
    }

    /// The renderer of an existing stream (to re-attach a new producer to it).
    public func renderer(streamId: String) -> StreamRenderer? {
        queue.sync { entries[streamId]?.renderer }
    }

    public func removeStream(id: String) {
        queue.async { [self] in
            guard let e = entries.removeValue(forKey: id) else { return }
            e.output?.stop()
            e.output = nil
            order.removeAll { $0 == id }
            notify()
        }
    }

    public func updateMeta(id: String, meta: StreamMeta) {
        queue.async { [self] in
            guard let e = entries[id], e.meta != meta else { return }
            e.meta = meta
            notify()
        }
    }

    /// Routes a stream to a device by UID; nil detaches it (stream becomes silent).
    public func route(streamId: String, deviceUID: String?) {
        queue.async { [self] in
            guard let e = entries[streamId] else { return }
            if let deviceUID {
                attach(e, to: deviceUID)
            } else {
                e.output?.stop(); e.output = nil
                e.deviceUID = nil; e.state = .unassigned; e.message = nil
            }
            notify()
        }
    }

    public func setVolume(streamId: String, volume: Float) {
        queue.async { [self] in
            guard let e = entries[streamId] else { return }
            e.renderer.volume = volume
            notify()
        }
    }

    public func setMuted(streamId: String, muted: Bool) {
        queue.async { [self] in
            guard let e = entries[streamId] else { return }
            e.renderer.muted = muted
            notify()
        }
    }

    public func snapshot() -> [StreamStatus] {
        queue.sync {
            let playingUIDs = order.compactMap { entries[$0] }.filter { $0.state == .playing }.compactMap(\.deviceUID)
            return order.compactMap { id -> StreamStatus? in
                guard let e = entries[id] else { return nil }
                let r = e.renderer
                let uid = e.deviceUID
                return StreamStatus(
                    streamId: id, meta: e.meta, sampleRate: e.sampleRate, channels: e.channels,
                    deviceUID: uid, deviceName: uid.flatMap { devices.device(uid: $0)?.name },
                    state: e.state, message: e.message, volume: r.volume, muted: r.muted, level: r.level,
                    bufferedMs: Double(r.ring.availableFrames) / e.sampleRate * 1000,
                    underruns: r.underruns, overflows: r.overflows,
                    receivedFrames: r.receivedFrames.load(ordering: .relaxed),
                    droppedFrames: r.droppedFrames.load(ordering: .relaxed),
                    renderedFrames: r.renderedFrames,
                    sharedDevice: e.state == .playing && uid.map { u in playingUIDs.filter { $0 == u }.count > 1 } ?? false,
                    boundDeviceID: e.output.map { $0.engine.outputNode.auAudioUnit.deviceID }
                )
            }
        }
    }

    /// Device the stream's engine is actually bound to (read back from the output unit).
    public func boundDeviceID(streamId: String) -> UInt32? {
        queue.sync { entries[streamId]?.output.map { $0.engine.outputNode.auAudioUnit.deviceID } }
    }

    public func stopAll() {
        queue.sync {
            for e in entries.values { e.output?.stop(); e.output = nil }
            entries.removeAll(); order.removeAll()
        }
    }

    // MARK: Internals (on queue)

    private func frames(ms: Int, rate: Double) -> Int { Int(rate * Double(ms) / 1000) }

    private func attach(_ e: Entry, to uid: String) {
        e.output?.stop()
        e.output = nil
        e.deviceUID = uid
        guard let device = devices.device(uid: uid) else {
            e.state = .deviceMissing
            e.message = "Output device is not connected; will resume when it reconnects."
            return
        }
        do {
            let id = e.id
            e.output = try StreamOutput(renderer: e.renderer, device: device, sampleRate: e.sampleRate,
                                        channels: e.channels) { [weak self] in
                guard let self else { return }
                self.queue.async { self.scheduleConfigurationCheck(streamId: id) }
            }
            e.state = .playing
            e.message = device.isAggregate
                ? "Aggregate / Multi-Output device: audio plays on every sub-device it contains."
                : nil
        } catch {
            e.output = nil
            e.state = .error
            e.message = String(describing: error)
        }
    }

    /// AVAudioEngine posts configuration changes for many reasons — including other clients
    /// starting on a shared device or an aggregate that contains it. Coalesce them, and only
    /// rebuild when the engine actually stopped or the device format changed; rebuilding on every
    /// notification causes a feedback loop (each new engine triggers another notification).
    private func scheduleConfigurationCheck(streamId: String) {
        guard let e = entries[streamId], !e.rebuildPending else { return }
        e.rebuildPending = true
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.handleConfigurationChange(streamId: streamId)
        }
    }

    private func handleConfigurationChange(streamId: String) {
        guard let e = entries[streamId], let uid = e.deviceUID else { return }
        e.rebuildPending = false
        devices.refresh() // pick up nominal sample-rate / channel changes the HAL listener doesn't cover
        let device = devices.device(uid: uid)
        if let out = e.output, let device, out.isRunning, out.deviceID == device.id,
           out.engine.outputNode.auAudioUnit.deviceID == device.id,
           out.deviceSampleRate == device.sampleRate, out.deviceChannels == device.outputChannels {
            return // spurious: still running on the right device with the same format
        }
        let now = Date()
        e.recentRebuilds = e.recentRebuilds.filter { now.timeIntervalSince($0) < 10 } + [now]
        guard e.recentRebuilds.count <= 5 else {
            e.output?.stop(); e.output = nil
            e.state = .error
            e.message = "Output device keeps reconfiguring; stream paused. Re-select the device to retry."
            log("\(streamId): too many engine rebuilds in 10 s — paused")
            notify()
            return
        }
        log("\(streamId): output engine stopped or device format changed; rebuilding")
        attach(e, to: uid)
        notify()
    }

    private func reconcileDevices() {
        var changed = false
        for e in entries.values {
            guard let uid = e.deviceUID else { continue }
            let device = devices.device(uid: uid)
            if let out = e.output {
                if device == nil || device?.id != out.deviceID || !out.isRunning {
                    attach(e, to: uid) // becomes deviceMissing, or rebinds to the new device id
                    changed = true
                }
            } else if device != nil, e.state == .deviceMissing || e.state == .error {
                attach(e, to: uid)
                changed = true
            }
        }
        if changed { notify() }
    }

    private func notify() {
        for h in observers.withLock({ $0 }) { h() }
    }
}
