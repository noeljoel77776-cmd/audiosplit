import Foundation
import Network

/// Loopback WebSocket server carrying control JSON and binary PCM from the Chrome extension.
///
/// Security:
/// * Bound to 127.0.0.1 only (never reachable from the network).
/// * Every connection must present the per-launch random token as a WebSocket subprotocol
///   (`tk.<hex>`); the token is only obtainable through the native-messaging host (whose manifest
///   restricts callers to the AudioSplit extension ID) or the user's 0600 session file.
/// * Requests carrying a web-page Origin (http/https) are rejected outright.
/// * Every JSON message is decoded into a strict schema and range-checked; binary frames are
///   length/shape validated before touching audio buffers.
public final class EngineServer: @unchecked Sendable {
    public let queue = DispatchQueue(label: "audiosplit.server", qos: .userInitiated)
    public let token: String
    public private(set) var port: UInt16 = 0
    public var engineVersion = "0.1.0"
    public var log: @Sendable (String) -> Void = { print($0) }
    /// Chooses a device for a new stream when the extension did not specify one
    /// (e.g. remembered per-site routing, then the default device). Return nil to leave it unassigned.
    public var resolveDevice: (@Sendable (StreamMeta) -> String?)?
    /// Extension origins allowed when an Origin header is present (empty = any chrome-extension origin).
    public var allowedExtensionOrigins: Set<String> = []

    private let router: StreamRouter
    private let devices: DeviceManager
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var tabs: [Wire.TabInfo] = []
    private var stateTimer: DispatchSourceTimer?
    private var pendingBroadcast = false

    final class Client: @unchecked Sendable {
        enum Role { case pending, control, stream }
        let connection: NWConnection
        var role: Role = .pending
        var streamId: String?
        var renderer: StreamRenderer?
        var channels = 2
        var lastSeq: UInt32?
        var lostPackets = 0
        var scratch: [Float] = []
        init(_ c: NWConnection) { connection = c }
    }

    public init(router: StreamRouter, devices: DeviceManager, token: String = SessionInfo.makeToken()) {
        self.router = router
        self.devices = devices
        self.token = token
        router.addObserver { [weak self] in self?.scheduleBroadcast() }
        devices.addObserver { [weak self] _ in self?.scheduleBroadcast() }
    }

    // MARK: Lifecycle

    /// Starts listening on 127.0.0.1 (port 0 = ephemeral). Calls `ready` with the bound port.
    public func start(port requested: UInt16 = 0, ready: @escaping @Sendable (Result<UInt16, Error>) -> Void) throws {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 1 << 20
        let expected = Wire.tokenPrefix + token
        let allowed = allowedExtensionOrigins
        ws.setClientRequestHandler(queue) { [weak self] rawSubprotocols, headers in
            // Network.framework splits on "," but does not trim the optional whitespace.
            let subprotocols = rawSubprotocols.map { $0.trimmingCharacters(in: .whitespaces) }
            let reject = NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
            if let origin = headers.first(where: { $0.name.lowercased() == "origin" })?.value {
                let isExtension = origin.hasPrefix("chrome-extension://")
                if !isExtension || (!allowed.isEmpty && !allowed.contains(origin)) {
                    self?.log("rejected connection from origin \(origin)")
                    return reject
                }
            }
            guard subprotocols.contains(Wire.subprotocol),
                  subprotocols.contains(where: { constantTimeEquals($0, expected) }) else {
                self?.log("rejected connection: missing/invalid token (\(subprotocols.count) subprotocols offered)")
                return reject
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: Wire.subprotocol, additionalHeaders: nil)
        }

        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1",
                                                 port: NWEndpoint.Port(rawValue: requested) ?? .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = listener.port?.rawValue ?? 0
                ready(.success(self.port))
            case let .failed(error):
                ready(.failure(error))
            case let .waiting(error):
                self.log("listener waiting: \(error)")
            default: break
            }
        }
        listener.start(queue: queue)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.broadcastState() }
        timer.resume()
        stateTimer = timer
    }

    public func stop() {
        queue.sync {
            stateTimer?.cancel()
            listener?.cancel()
            for c in clients.values { c.connection.cancel() }
            clients.removeAll()
        }
    }

    public var currentTabs: [Wire.TabInfo] { queue.sync { tabs } }

    /// Number of connected extension control channels (Chrome is "connected" when > 0).
    public var controlClientCount: Int { queue.sync { clients.values.filter { $0.role == .control }.count } }

    /// Asks the extension to bring a tab to the front (capture itself still needs the user's click/shortcut).
    public func requestFocusTab(tabId: Int) {
        queue.async { [self] in
            for c in clients.values where c.role == .control { sendRaw(#"{"type":"focusTab","tabId":\#(tabId)}"#, to: c) }
        }
    }

    /// Asks the extension to stop capturing a stream (e.g. from the dashboard).
    public func requestStopCapture(streamId: String) {
        queue.async { [self] in
            for c in clients.values where c.role == .control { send(Wire.StopCapture(streamId: streamId), to: c) }
        }
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        guard clients.count < 32 else { conn.cancel(); return }
        let client = Client(conn)
        clients[ObjectIdentifier(client)] = client
        conn.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready: self.receive(client)
            case .failed, .cancelled: self.drop(client)
            default: break
            }
        }
        conn.start(queue: queue)
        // A connection must identify itself promptly.
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak client] in
            guard let self, let client, client.role == .pending else { return }
            self.log("closing connection that never sent hello")
            client.connection.cancel()
        }
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        if client.role == .stream, let id = client.streamId {
            log("stream \(id) disconnected")
            // Only remove if this connection still owns the stream (a reconnect may have replaced it).
            if !clients.values.contains(where: { $0.streamId == id && $0.role == .stream }) {
                router.removeStream(id: id)
            }
        }
    }

    private func receive(_ client: Client) {
        client.connection.receiveMessage { [weak self, weak client] data, context, _, error in
            guard let self, let client else { return }
            if let error {
                self.log("connection error: \(error)")
                client.connection.cancel()
                return
            }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .text?: if let data { self.handleText(data, from: client) }
            case .binary?: if let data { self.handleBinary(data, from: client) }
            case .close?: client.connection.cancel(); return
            default: break
            }
            if client.connection.state == .ready { self.receive(client) }
        }
    }

    // MARK: Messages

    private func reject(_ client: Client, _ code: String, _ message: String) {
        log("protocol error (\(code)): \(message)")
        send(Wire.ErrorMessage(code: code, message: message), to: client)
    }

    private func handleText(_ data: Data, from client: Client) {
        let decoder = JSONDecoder()
        guard let env = try? decoder.decode(Wire.Envelope.self, from: data) else {
            return reject(client, "bad_json", "Message is not valid JSON")
        }
        do {
            switch (env.type, client.role) {
            case ("hello", .pending):
                try handleHello(try decoder.decode(Wire.Hello.self, from: data), client)
            case ("tabs", .control):
                let msg = try decoder.decode(Wire.Tabs.self, from: data)
                tabs = Array(msg.tabs.prefix(500)).map {
                    Wire.TabInfo(tabId: $0.tabId, windowId: $0.windowId, title: Wire.clip($0.title, 512),
                                 url: Wire.clip($0.url), favIconUrl: $0.favIconUrl.map { Wire.clip($0) },
                                 audible: $0.audible, active: $0.active)
                }
                scheduleBroadcast()
            case ("route", .control):
                let msg = try decoder.decode(Wire.Route.self, from: data)
                guard Wire.isValidStreamId(msg.streamId) else { return reject(client, "bad_stream", "Invalid streamId") }
                if let uid = msg.deviceUID, devices.device(uid: uid) == nil {
                    return reject(client, "unknown_device", "Device is not connected")
                }
                router.route(streamId: msg.streamId, deviceUID: msg.deviceUID)
            case ("setVolume", .control):
                let msg = try decoder.decode(Wire.SetVolume.self, from: data)
                guard Wire.isValidStreamId(msg.streamId), msg.volume.isFinite, (0...1).contains(msg.volume) else {
                    return reject(client, "bad_volume", "Volume must be 0…1")
                }
                router.setVolume(streamId: msg.streamId, volume: msg.volume)
            case ("setMute", .control):
                let msg = try decoder.decode(Wire.SetMute.self, from: data)
                guard Wire.isValidStreamId(msg.streamId) else { return reject(client, "bad_stream", "Invalid streamId") }
                router.setMuted(streamId: msg.streamId, muted: msg.muted)
            case ("streamMeta", .control):
                let msg = try decoder.decode(Wire.StreamMetaUpdate.self, from: data)
                guard Wire.isValidStreamId(msg.streamId) else { return reject(client, "bad_stream", "Invalid streamId") }
                let existing = router.snapshot().first { $0.streamId == msg.streamId }
                guard let existing else { return }
                router.updateMeta(id: msg.streamId, meta: StreamMeta(
                    tabId: existing.meta.tabId, title: Wire.clip(msg.title, 512), url: Wire.clip(msg.url),
                    favIconUrl: msg.favIconUrl.map { Wire.clip($0) }))
            case ("ping", _):
                sendRaw(#"{"type":"pong"}"#, to: client)
            default:
                reject(client, "unexpected", "Unexpected message '\(env.type)' for this connection")
            }
        } catch {
            reject(client, "bad_message", "Malformed '\(env.type)' message")
        }
    }

    private func handleHello(_ hello: Wire.Hello, _ client: Client) throws {
        guard hello.version == Wire.version else {
            reject(client, "version", "Unsupported protocol version \(hello.version)")
            client.connection.cancel()
            return
        }
        switch hello.role {
        case "control":
            client.role = .control
            log("control client connected")
            send(makeState(), to: client)
        case "stream":
            guard let streamId = hello.streamId, Wire.isValidStreamId(streamId),
                  let tabId = hello.tabId,
                  let rate = hello.sampleRate, Wire.isValidSampleRate(rate),
                  let channels = hello.channels, (1...Wire.maxChannels).contains(channels),
                  hello.format == "f32le-interleaved" else {
                reject(client, "bad_hello", "Stream hello missing/invalid fields or unsupported format")
                client.connection.cancel()
                return
            }
            // A reconnect replaces the previous connection for this stream (single producer per ring).
            for other in clients.values where other !== client && other.streamId == streamId {
                other.role = .pending; other.streamId = nil; other.renderer = nil
                other.connection.cancel()
            }
            // An unknown-but-given UID is kept: the router marks it deviceMissing and resumes on reconnect.
            let meta = StreamMeta(tabId: tabId, title: Wire.clip(hello.title, 512), url: Wire.clip(hello.url),
                                  favIconUrl: hello.favIconUrl.map { Wire.clip($0) })
            var uid = hello.deviceUID?.isEmpty == false ? hello.deviceUID : nil
            if uid == nil { uid = resolveDevice?(meta) }
            client.role = .stream
            client.streamId = streamId
            client.channels = channels
            client.renderer = router.addStream(id: streamId, meta: meta, sampleRate: rate, channels: channels,
                                               deviceUID: uid)
            log("stream \(streamId) connected: tab \(tabId) \(Int(rate)) Hz × \(channels) → \(uid ?? "unassigned")")
        default:
            reject(client, "bad_role", "Unknown role")
            client.connection.cancel()
        }
    }

    private func handleBinary(_ data: Data, from client: Client) {
        guard client.role == .stream, let renderer = client.renderer else {
            return reject(client, "unexpected_audio", "Audio sent before a stream hello")
        }
        data.withUnsafeBytes { raw in
            let header: Wire.FrameHeader
            do { header = try Wire.parseFrame(raw) } catch {
                self.reject(client, "bad_frame", "Invalid audio frame: \(error)")
                return
            }
            guard header.channels == client.channels else {
                self.reject(client, "bad_frame", "Channel count changed mid-stream")
                return
            }
            if let last = client.lastSeq, header.seq != last &+ 1 { client.lostPackets += Int(header.seq &- last &- 1) }
            client.lastSeq = header.seq
            let count = header.frames * header.channels
            if client.scratch.count < count { client.scratch = [Float](repeating: 0, count: count) }
            client.scratch.withUnsafeMutableBytes { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[Wire.headerSize..<raw.count]))
            }
            client.scratch.withUnsafeBufferPointer { renderer.push($0.baseAddress!, frames: header.frames) }
        }
    }

    // MARK: Outbound

    private func makeState() -> Wire.EngineState {
        Wire.EngineState(engineVersion: engineVersion, devices: devices.outputDevices,
                         streams: router.snapshot(), tabs: tabs, latencyMs: router.targetLatencyMs)
    }

    private func scheduleBroadcast() {
        queue.async { [self] in pendingBroadcast = true }
    }

    /// Sends full state to control clients: immediately-ish after changes, and at 10 Hz while any
    /// stream exists (for level meters).
    private func broadcastState() {
        let controls = clients.values.filter { $0.role == .control }
        guard !controls.isEmpty else { pendingBroadcast = false; return }
        let state = makeState()
        guard pendingBroadcast || !state.streams.isEmpty else { return }
        pendingBroadcast = false
        guard let data = try? JSONEncoder().encode(state) else { return }
        for c in controls { sendData(data, to: c) }
    }

    private func send<T: Encodable>(_ value: T, to client: Client) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        sendData(data, to: client)
    }

    private func sendRaw(_ s: String, to client: Client) { sendData(Data(s.utf8), to: client) }

    private func sendData(_ data: Data, to client: Client) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        client.connection.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }
}

private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<x.count { diff |= x[i] ^ y[i] }
    return diff == 0
}
