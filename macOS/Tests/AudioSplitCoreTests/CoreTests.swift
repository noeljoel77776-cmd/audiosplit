import AudioToolbox
import Foundation
import Testing
@testable import AudioSplitCore

// MARK: - Helpers

/// Owns a non-interleaved AudioBufferList for driving the renderer directly.
final class TestOutput {
    let channels: Int
    let frames: Int
    let list: UnsafeMutableAudioBufferListPointer
    init(channels: Int, frames: Int) {
        self.channels = channels; self.frames = frames
        list = AudioBufferList.allocate(maximumBuffers: channels)
        for c in 0..<channels {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p)
        }
    }
    func samples(_ c: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: list[c].mData!.assumingMemoryBound(to: Float.self), count: frames))
    }
    deinit {
        for c in 0..<channels { list[c].mData?.deallocate() }
        free(list.unsafeMutablePointer)
    }
}

/// Streams a constant signal in real time (10 ms packets), like the Chrome extension does.
func feedRealtime(_ renderers: [(StreamRenderer, Double)], ms: Int) async throws {
    let start = ContinuousClock.now
    var sent = [Int](repeating: 0, count: renderers.count)
    while start.duration(to: .now) < .milliseconds(ms) {
        let elapsed = Double(start.duration(to: .now).components.attoseconds) / 1e18
            + Double(start.duration(to: .now).components.seconds)
        for (i, (r, rate)) in renderers.enumerated() {
            let due = Int(elapsed * rate) + Int(rate * 0.06) // keep ~60 ms ahead
            if due > sent[i] {
                push(r, [Float](repeating: 0.1, count: (due - sent[i]) * r.ring.channels))
                sent[i] = due
            }
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

func push(_ r: StreamRenderer, _ samples: [Float]) {
    samples.withUnsafeBufferPointer { r.push($0.baseAddress!, frames: samples.count / r.ring.channels) }
}

// MARK: - Ring buffer

@Suite struct RingBufferTests {
    @Test func writeAndWrap() {
        let ring = AudioRingBuffer(channels: 2, capacityFrames: 8)
        let a: [Float] = [1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6]
        #expect(a.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 6) })
        #expect(ring.availableFrames == 6)
        ring.setReadPosition(5)
        let b: [Float] = [7, -7, 8, -8, 9, -9, 10, -10]
        #expect(b.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 4) })
        #expect(ring.availableFrames == 5)
        // frames 5..9 → 6,7,8,9,10 across the wrap point
        #expect((5..<10).map { ring.sample(frame: $0, channel: 0) } == [6, 7, 8, 9, 10])
        #expect((5..<10).map { ring.sample(frame: $0, channel: 1) } == [-6, -7, -8, -9, -10])
    }

    @Test func refusesOverflowWithoutCorruptingUnreadData() {
        let ring = AudioRingBuffer(channels: 1, capacityFrames: 4)
        let a: [Float] = [1, 2, 3]
        #expect(a.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 3) })
        #expect(!a.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 3) })
        #expect((0..<3).map { ring.sample(frame: $0, channel: 0) } == [1, 2, 3])
    }
}

// MARK: - Renderer

@Suite struct RendererTests {
    @Test func prebuffersThenPlaysExactSamplesAtTargetFill() {
        let r = StreamRenderer(ring: AudioRingBuffer(channels: 2, capacityFrames: 4800), targetFrames: 256)
        let out = TestOutput(channels: 2, frames: 128)
        push(r, (0..<200).flatMap { [Float($0), -Float($0)] })
        r.render(frameCount: 128, into: out.list)
        #expect(out.samples(0).allSatisfy { $0 == 0 }, "should stay silent until target fill is reached")
        #expect(r.renderedFrames == 0)

        push(r, (200..<256).flatMap { [Float($0), -Float($0)] })
        r.render(frameCount: 128, into: out.list)
        // Fill == target → ratio exactly 1.0 → bit-exact passthrough.
        #expect(out.samples(0) == (0..<128).map(Float.init))
        #expect(out.samples(1) == (0..<128).map { -Float($0) })
        #expect(r.renderedFrames == 128)
    }

    @Test func countsUnderrunAndRecovers() {
        let r = StreamRenderer(ring: AudioRingBuffer(channels: 1, capacityFrames: 4800), targetFrames: 128)
        let out = TestOutput(channels: 1, frames: 128)
        push(r, [Float](repeating: 0.5, count: 130))
        r.render(frameCount: 128, into: out.list) // plays
        r.render(frameCount: 128, into: out.list) // starves
        #expect(r.underruns == 1)
        #expect(out.samples(0).allSatisfy { $0 == 0 })
        push(r, [Float](repeating: 0.5, count: 256))
        r.render(frameCount: 128, into: out.list)
        #expect(out.samples(0).allSatisfy { abs($0 - 0.5) < 1e-6 })
    }

    @Test func muteAndVolumeAreIndependentPerRenderer() {
        let a = StreamRenderer(ring: AudioRingBuffer(channels: 1, capacityFrames: 4800), targetFrames: 128)
        let b = StreamRenderer(ring: AudioRingBuffer(channels: 1, capacityFrames: 4800), targetFrames: 128)
        let outA = TestOutput(channels: 1, frames: 128), outB = TestOutput(channels: 1, frames: 128)
        for _ in 0..<4 { push(a, [Float](repeating: 1, count: 128)); push(b, [Float](repeating: 1, count: 128)) }
        a.muted = true
        b.volume = 0.5
        // first block ramps from unity; second block is at the steady target gain
        for _ in 0..<2 { a.render(frameCount: 128, into: outA.list); b.render(frameCount: 128, into: outB.list) }
        #expect(outA.samples(0).allSatisfy { $0 == 0 })
        #expect(outB.samples(0).allSatisfy { abs($0 - 0.5) < 1e-6 })
    }

    @Test func skipsStaleAudioWhenLatencyPilesUp() {
        let r = StreamRenderer(ring: AudioRingBuffer(channels: 1, capacityFrames: 48000), targetFrames: 480)
        let out = TestOutput(channels: 1, frames: 128)
        push(r, (0..<20000).map(Float.init))
        r.render(frameCount: 128, into: out.list)
        #expect(r.overflows == 1)
        #expect(out.samples(0)[0] == Float(20000 - 480), "should resume target-latency behind the newest frame")
    }

    @Test func driftCompensationSpeedsUpWhenOverfilled() {
        let r = StreamRenderer(ring: AudioRingBuffer(channels: 1, capacityFrames: 48000), targetFrames: 1000)
        let out = TestOutput(channels: 1, frames: 128)
        push(r, (0..<2500).map(Float.init)) // 2.5× target, below the skip threshold
        var consumed = 0
        for _ in 0..<40 {
            let before = r.ring.readPosition
            r.render(frameCount: 128, into: out.list)
            consumed += r.ring.readPosition - before
            push(r, [Float](repeating: 0, count: 128))
        }
        #expect(consumed > 40 * 128, "overfilled buffer must be drained slightly faster than real time")
        #expect(consumed <= Int(Double(40 * 128) * 1.006) + 1, "rate change must stay within ±0.5%")
    }
}

// MARK: - Wire protocol

@Suite struct WireTests {
    @Test func roundTripsFrames() throws {
        let data = Wire.makeFrame(seq: 7, samples: [0.1, 0.2, 0.3, 0.4], channels: 2)
        let h = try data.withUnsafeBytes { try Wire.parseFrame($0) }
        #expect(h == Wire.FrameHeader(seq: 7, frames: 2, channels: 2))
    }

    @Test func rejectsMalformedFrames() {
        var bad = Wire.makeFrame(seq: 1, samples: [0, 0], channels: 2)
        bad.removeLast()
        #expect(throws: Wire.FrameError.lengthMismatch) { try bad.withUnsafeBytes { try Wire.parseFrame($0) } }
        var magic = Wire.makeFrame(seq: 1, samples: [0, 0], channels: 2)
        magic[0] = 0
        #expect(throws: Wire.FrameError.badMagic) { try magic.withUnsafeBytes { try Wire.parseFrame($0) } }
        let short = Data([1, 2, 3])
        #expect(throws: Wire.FrameError.tooShort) { try short.withUnsafeBytes { try Wire.parseFrame($0) } }
        var zeroCh = Wire.makeFrame(seq: 1, samples: [0, 0], channels: 2)
        zeroCh[12] = 0; zeroCh[13] = 0
        #expect(throws: Wire.FrameError.badShape) { try zeroCh.withUnsafeBytes { try Wire.parseFrame($0) } }
    }

    @Test func validatesStreamIds() {
        #expect(Wire.isValidStreamId("tab-123_abc"))
        #expect(!Wire.isValidStreamId(""))
        #expect(!Wire.isValidStreamId("../etc"))
        #expect(!Wire.isValidStreamId(String(repeating: "a", count: 65)))
    }
}

// MARK: - Real hardware (Core Audio)

/// Physical (non-aggregate) outputs on this Mac.
let physicalOutputs = DeviceManager.enumerateOutputDevices().filter { !$0.isAggregate }

@Suite(.serialized) struct HardwareTests {
    @Test func discoversOutputDevicesWithUniqueUIDs() {
        let list = DeviceManager.enumerateOutputDevices()
        #expect(!list.isEmpty)
        #expect(Set(list.map(\.uid)).count == list.count)
        #expect(list.allSatisfy { $0.outputChannels > 0 && $0.sampleRate > 0 })
    }

    /// Plays silence-level (volume 0) audio through a real engine on each physical device and checks
    /// the render callback is driven by that device and the output unit is bound to it.
    @Test(.enabled(if: !physicalOutputs.isEmpty))
    func rendersOnEachAssignedDevice() async throws {
        for device in physicalOutputs {
            let r = StreamRenderer(ring: AudioRingBuffer(channels: 2, capacityFrames: 96000), targetFrames: 2400)
            r.volume = 0
            let out = try StreamOutput(renderer: r, device: device, sampleRate: 48000, channels: 2) {}
            #expect(out.engine.outputNode.auAudioUnit.deviceID == device.id, "\(device.name)")
            try await feedRealtime([(r, 48000)], ms: 600)
            // ~600 ms minus prebuffer and device start-up (Bluetooth is slowest)
            #expect(r.renderedFrames > 9600, "\(device.name): rendered \(r.renderedFrames) underruns \(r.underruns) overflows \(r.overflows) avail \(r.ring.availableFrames) running \(out.isRunning)")
            out.stop()
        }
    }

    /// Two streams, two different devices at the same time: each engine stays bound to its own device.
    @Test(.enabled(if: physicalOutputs.count >= 2))
    func twoStreamsOnTwoDevicesSimultaneously() async throws {
        let devices = DeviceManager()
        let router = StreamRouter(devices: devices, targetLatencyMs: 50)
        router.log = { print("ROUTER: \($0)") }
        let a = router.addStream(id: "A", meta: StreamMeta(tabId: 1, title: "A", url: "x"), sampleRate: 48000,
                                 channels: 2, deviceUID: physicalOutputs[0].uid)
        let b = router.addStream(id: "B", meta: StreamMeta(tabId: 2, title: "B", url: "y"), sampleRate: 44100,
                                 channels: 2, deviceUID: physicalOutputs[1].uid)
        router.setVolume(streamId: "A", volume: 0)
        router.setVolume(streamId: "B", volume: 0)
        try await feedRealtime([(a, 48000), (b, 44100)], ms: 800)
        let snap = router.snapshot()
        #expect(snap.map(\.state) == [.playing, .playing])
        #expect(router.boundDeviceID(streamId: "A") == physicalOutputs[0].id)
        #expect(router.boundDeviceID(streamId: "B") == physicalOutputs[1].id)
        #expect(snap.allSatisfy { $0.renderedFrames > 9600 }, "\(snap.map { ($0.renderedFrames, $0.underruns) })")
        #expect(snap.allSatisfy { !$0.sharedDevice })
        router.stopAll()
    }

    @Test func missingDeviceNeverFallsBackToDefault() throws {
        let devices = DeviceManager()
        let router = StreamRouter(devices: devices)
        _ = router.addStream(id: "Z", meta: StreamMeta(tabId: 9, title: "Z", url: "z"), sampleRate: 48000,
                             channels: 2, deviceUID: "no-such-device-uid")
        let s = try #require(router.snapshot().first)
        #expect(s.state == .deviceMissing)
        #expect(router.boundDeviceID(streamId: "Z") == nil, "must not create an engine on any device")
        router.stopAll()
    }
}

// MARK: - IPC (real loopback sockets)

final class WSClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    let task: URLSessionWebSocketTask
    let session: URLSession
    init(port: UInt16, protocols: [String]) {
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/")!, protocols: protocols)
        super.init()
        task.resume()
    }
    func send(_ s: String) async throws { try await task.send(.string(s)) }
    func send(_ d: Data) async throws { try await task.send(.data(d)) }
    func receiveString() async throws -> String {
        if case let .string(s) = try await task.receive() { return s }
        return ""
    }
    func close() { task.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel() }
}

@Suite(.serialized) struct ServerTests {
    func startServer() async throws -> (EngineServer, StreamRouter, UInt16) {
        let devices = DeviceManager()
        let router = StreamRouter(devices: devices)
        let server = EngineServer(router: router, devices: devices)
        server.log = { _ in }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            do { try server.start { cont.resume(with: $0) } } catch { cont.resume(throwing: error) }
        }
        return (server, router, port)
    }

    @Test func rejectsWrongToken() async throws {
        let (server, _, port) = try await startServer()
        defer { server.stop() }
        let c = WSClient(port: port, protocols: [Wire.subprotocol, "tk.deadbeef"])
        defer { c.close() }
        await #expect(throws: (any Error).self) { try await c.send(#"{"type":"hello","role":"control","version":1}"#) ; _ = try await c.receiveString() }
    }

    @Test func controlHelloReturnsDevices() async throws {
        let (server, _, port) = try await startServer()
        defer { server.stop() }
        let c = WSClient(port: port, protocols: [Wire.subprotocol, Wire.tokenPrefix + server.token])
        defer { c.close() }
        try await c.send(#"{"type":"hello","role":"control","version":1}"#)
        let state = try JSONDecoder().decode(Wire.EngineState.self, from: Data(try await c.receiveString().utf8))
        #expect(state.devices.count == DeviceManager.enumerateOutputDevices().count)
    }

    @Test func streamFramesReachTheRouter() async throws {
        let (server, router, port) = try await startServer()
        defer { server.stop(); router.stopAll() }
        let c = WSClient(port: port, protocols: [Wire.subprotocol, Wire.tokenPrefix + server.token])
        defer { c.close() }
        try await c.send(#"{"type":"hello","role":"stream","version":1,"streamId":"t1","tabId":5,"title":"T","url":"https://e.x","sampleRate":48000,"channels":2,"format":"f32le-interleaved"}"#)
        for seq in 0..<10 {
            try await c.send(Wire.makeFrame(seq: UInt32(seq), samples: [Float](repeating: 0.2, count: 960), channels: 2))
        }
        try await Task.sleep(for: .milliseconds(300))
        let s = try #require(router.snapshot().first)
        #expect(s.streamId == "t1" && s.meta.tabId == 5)
        #expect(s.receivedFrames == 4800)
        #expect(s.state == .unassigned)
    }

    @Test func rejectsWebPageOrigin() async throws {
        let (server, _, port) = try await startServer()
        defer { server.stop() }
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/")!)
        req.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        req.setValue("\(Wire.subprotocol), \(Wire.tokenPrefix + server.token)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(); session.invalidateAndCancel() }
        await #expect(throws: (any Error).self) { try await task.send(.string("{}")); _ = try await task.receive() }
    }
}

@Suite struct DeviceListHygieneTests {
    /// Core Audio creates private aggregate devices while engines run; they must never be offered as outputs.
    @Test(.enabled(if: !physicalOutputs.isEmpty))
    func runningEngineDoesNotAddPhantomDevices() async throws {
        let before = Set(DeviceManager.enumerateOutputDevices().map(\.uid))
        let r = StreamRenderer(ring: AudioRingBuffer(channels: 2, capacityFrames: 96000), targetFrames: 2400)
        r.volume = 0
        let out = try StreamOutput(renderer: r, device: physicalOutputs[0], sampleRate: 48000, channels: 2) {}
        try await feedRealtime([(r, 48000)], ms: 300)
        let during = DeviceManager.enumerateOutputDevices()
        out.stop()
        let extra = during.filter { !before.contains($0.uid) }
        #expect(extra.isEmpty, "phantom devices: \(extra.map { "\($0.name) uid=\($0.uid)" })")
    }
}
