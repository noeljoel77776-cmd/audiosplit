import AudioSplitCore
import Foundation

// AudioSplit headless engine (Phase 1/2 proof of concept).
// Receives tab streams from the Chrome extension and routes each to its own output device.
// Prints live per-stream diagnostics; accepts routing commands on stdin.

setvbuf(stdout, nil, _IOLBF, 0)

var latency = 60
var statsInterval = 2.0
var allowedOrigin: String?
var args = CommandLine.arguments.dropFirst().makeIterator()
while let a = args.next() {
    switch a {
    case "--latency": latency = Int(args.next() ?? "") ?? latency
    case "--stats": statsInterval = Double(args.next() ?? "") ?? statsInterval
    case "--extension-id": allowedOrigin = args.next().map { "chrome-extension://\($0)" }
    case "--list-devices":
        for (i, d) in DeviceManager.enumerateOutputDevices().enumerated() {
            print("[\(i)] \(d.name) — \(d.transport.rawValue), \(d.outputChannels)ch @ \(Int(d.sampleRate)) Hz"
                + "\(d.isDefaultOutput ? ", default" : "")\(d.isAggregate ? ", aggregate" : "")  uid=\(d.uid)")
        }
        exit(0)
    default:
        print("usage: audiosplitd [--latency ms] [--stats seconds] [--extension-id id] [--list-devices]")
        exit(2)
    }
}

let devices = DeviceManager()
devices.start()
let router = StreamRouter(devices: devices, targetLatencyMs: latency)
let server = EngineServer(router: router, devices: devices)
if let allowedOrigin { server.allowedExtensionOrigins = [allowedOrigin] }
server.log = { print("[engine] \($0)") }

func printDevices() {
    print("Output devices:")
    for (i, d) in devices.outputDevices.enumerated() {
        print("  [\(i)] \(d.name) (\(d.transport.rawValue), \(d.outputChannels)ch, \(Int(d.sampleRate)) Hz)"
            + "\(d.isDefaultOutput ? " *default*" : "")\(d.isAggregate ? " [aggregate]" : "")")
    }
}

devices.addObserver { _ in print("[devices] changed"); printDevices() }

do {
    try server.start { result in
        switch result {
        case let .success(port):
            do {
                try SessionInfo(port: port, token: server.token).write()
                print("[engine] listening on 127.0.0.1:\(port); session → \(SessionInfo.fileURL.path)")
            } catch {
                print("[engine] FAILED to write session file: \(error)")
                exit(1)
            }
        case let .failure(error):
            print("[engine] listener failed: \(error)")
            exit(1)
        }
    }
} catch {
    print("[engine] could not start server: \(error)")
    exit(1)
}
printDevices()

func shutdown() -> Never {
    SessionInfo.removeIfOwned()
    router.stopAll()
    print("[engine] stopped")
    exit(0)
}

nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { shutdown() }
    src.resume()
    signalSources.append(src)
}

func dbfs(_ v: Float) -> String { v <= 0.00001 ? "  -inf" : String(format: "%6.1f", 20 * log10(v)) }

// Main queue: top-level code is @MainActor in Swift 6; a global-queue closure here traps at runtime.
let stats = DispatchSource.makeTimerSource(queue: .main)
stats.schedule(deadline: .now() + statsInterval, repeating: statsInterval)
stats.setEventHandler {
    let streams = router.snapshot()
    guard !streams.isEmpty else { return }
    for (i, s) in streams.enumerated() {
        let bound = router.boundDeviceID(streamId: s.streamId).map(String.init) ?? "-"
        print(String(format: "[stream %d] %@ | %@ → %@ (boundID %@) | in %d fr, out %d fr, buf %5.1f ms, underruns %d, overflows %d, dropped %d | peak %@ dBFS | vol %.0f%%%@",
                     i, s.state.rawValue, String(s.meta.title.prefix(32)), s.deviceName ?? "none", bound,
                     s.receivedFrames, s.renderedFrames, s.bufferedMs, s.underruns, s.overflows, s.droppedFrames,
                     dbfs(s.level), s.volume * 100, s.muted ? " MUTED" : ""))
        if let m = s.message { print("           note: \(m)") }
    }
}
stats.resume()

// stdin commands
Thread.detachNewThread {
    print("Commands: devices | streams | route <stream#> <device#|none> | vol <stream#> <0-100> | mute <stream#> | unmute <stream#> | quit")
    while let line = readLine() {
        let p = line.split(separator: " ").map(String.init)
        guard let cmd = p.first else { continue }
        let streams = router.snapshot()
        func stream(_ i: Int) -> StreamStatus? { p.count > i ? Int(p[i]).flatMap { streams.indices.contains($0) ? streams[$0] : nil } : nil }
        switch cmd {
        case "devices": printDevices()
        case "streams": for (i, s) in streams.enumerated() { print("[\(i)] \(s.meta.title) → \(s.deviceName ?? "none") (\(s.state.rawValue))") }
        case "route":
            guard let s = stream(1), p.count > 2 else { print("usage: route <stream#> <device#|none>"); continue }
            if p[2] == "none" { router.route(streamId: s.streamId, deviceUID: nil); continue }
            let list = devices.outputDevices
            guard let di = Int(p[2]), list.indices.contains(di) else { print("bad device #"); continue }
            router.route(streamId: s.streamId, deviceUID: list[di].uid)
            print("routing \(s.meta.title) → \(list[di].name)")
        case "vol":
            guard let s = stream(1), p.count > 2, let v = Float(p[2]) else { print("usage: vol <stream#> <0-100>"); continue }
            router.setVolume(streamId: s.streamId, volume: v / 100)
        case "mute", "unmute":
            guard let s = stream(1) else { print("usage: \(cmd) <stream#>"); continue }
            router.setMuted(streamId: s.streamId, muted: cmd == "mute")
        case "quit", "exit": DispatchQueue.main.async { shutdown() }
        default: print("unknown command")
        }
    }
}

dispatchMain()
