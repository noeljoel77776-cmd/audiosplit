import AppKit
import AudioSplitCore
import CoreAudio
import Foundation
import Observation
import ServiceManagement

/// The app's model: owns the audio engine in-process and publishes its state to SwiftUI.
@MainActor @Observable
final class EngineController {
    enum EngineStatus: Equatable { case stopped, starting, running(port: UInt16), failed(String) }

    struct LogLine: Identifiable { let id = UUID(); let date: Date; let text: String }

    private(set) var status: EngineStatus = .stopped
    private(set) var devices: [AudioDeviceInfo] = []
    private(set) var streams: [StreamStatus] = []
    private(set) var tabs: [Wire.TabInfo] = []
    private(set) var chromeConnected = false
    private(set) var chromeInstalled = ChromeIntegration.isChromeInstalled
    private(set) var hostStatus = ChromeIntegration.hostStatus()
    private(set) var log: [LogLine] = []
    /// Mac apps currently holding audio clients (Spotify, Music, Safari, VLC…).
    private(set) var macApps: [MacAudioApp] = []
    /// Per-captured-app: no audio samples seen for a while although the app is playing.
    private(set) var silentApps: Set<String> = []
    var lastError: String?
    var launchAtLogin = SMAppService.mainApp.status == .enabled

    var prefs = Preferences.load() {
        didSet {
            prefs.save()
            if prefs.latencyMs != oldValue.latencyMs { router.targetLatencyMs = prefs.latencyMs }
            prefsBox.set(prefs)
        }
    }

    let deviceManager = DeviceManager()
    let router: StreamRouter
    private var server: EngineServer?
    private var timer: Timer?
    private let prefsBox = PrefsBox()
    private var appTaps: [String: (tap: AppAudioTap, objs: [AudioObjectID], quietTicks: Int)] = [:]
    private var appTimer: Timer?

    init() {
        let p = Preferences.load()
        router = StreamRouter(devices: deviceManager, targetLatencyMs: p.latencyMs)
        prefsBox.set(p)
        deviceManager.start()
        router.log = { [weak self] line in Task { @MainActor in self?.append(line) } }
        devices = deviceManager.outputDevices

        if chromeInstalled, hostStatus != .installed, hostStatus != .helperMissing {
            installChromeHelper(quiet: true)
        }
        if prefs.startEngineAutomatically { start() }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refreshApps()
        appTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshApps() }
        }
    }

    var isRunning: Bool { if case .running = status { true } else { false } }

    // MARK: Engine lifecycle

    func start() {
        guard server == nil else { return }
        status = .starting
        let server = EngineServer(router: router, devices: deviceManager)
        server.allowedExtensionOrigins = ["chrome-extension://\(ChromeIntegration.extensionID)"]
        server.log = { [weak self] line in Task { @MainActor in self?.append(line) } }
        let box = prefsBox
        server.resolveDevice = { meta in box.resolve(meta) }
        self.server = server
        do {
            try server.start { [weak self] result in
                Task { @MainActor in
                    guard let self else { return }
                    switch result {
                    case let .success(port):
                        do {
                            try SessionInfo(port: port, token: server.token).write()
                            self.status = .running(port: port)
                            self.append("engine listening on 127.0.0.1:\(port)")
                        } catch {
                            self.status = .failed("Could not write session file: \(error.localizedDescription)")
                        }
                    case let .failure(error):
                        self.status = .failed(error.localizedDescription)
                        self.server = nil
                    }
                }
            }
        } catch {
            status = .failed(error.localizedDescription)
            self.server = nil
        }
    }

    func stop() {
        server?.stop()
        server = nil
        stopAllApps()
        router.stopAll()
        SessionInfo.removeIfOwned()
        status = .stopped
        append("engine stopped")
    }

    func restart() { stop(); start() }

    // MARK: Actions

    func route(_ streamId: String, to deviceUID: String?) {
        router.route(streamId: streamId, deviceUID: deviceUID)
        if prefs.rememberRouting, let s = streams.first(where: { $0.streamId == streamId }),
           let site = Preferences.site(of: s.meta.url) {
            prefs.siteRoutes[site] = deviceUID
        }
    }

    func setVolume(_ streamId: String, _ v: Float) { router.setVolume(streamId: streamId, volume: v) }
    func setMuted(_ streamId: String, _ m: Bool) { router.setMuted(streamId: streamId, muted: m) }
    func stopCapture(_ streamId: String) {
        if appTaps[streamId] != nil { stopApp(streamId); return }
        server?.requestStopCapture(streamId: streamId)
    }
    func focusTab(_ tabId: Int) { server?.requestFocusTab(tabId: tabId) }

    func installChromeHelper(quiet: Bool = false) {
        do {
            let url = try ChromeIntegration.installHost()
            if !quiet { append("Chrome helper registered at \(url.path)") }
        } catch {
            lastError = error.localizedDescription
        }
        hostStatus = ChromeIntegration.hostStatus()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Launch at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func clearLog() { log.removeAll() }

    func shutdown() {
        stopAllApps()
        server?.stop()
        router.stopAll()
        SessionInfo.removeIfOwned()
    }

    // MARK: Mac apps (Core Audio process taps)

    func isCaptured(_ app: MacAudioApp) -> Bool { appTaps[app.streamId] != nil }

    /// Starts capturing an app's audio. Its own output is muted while captured and the audio is
    /// played on the routed device instead (remembered per app, else the default device setting).
    func captureApp(_ app: MacAudioApp, to deviceUID: String? = nil) {
        guard appTaps[app.streamId] == nil else { return }
        let meta = StreamMeta(tabId: -Int(app.pid), title: app.name, url: "app://\(app.id)")
        do {
            let tap = try AppAudioTap(processObjectIDs: app.processObjectIDs, name: app.name)
            let uid = deviceUID ?? prefsBox.resolve(meta)
            let renderer = router.addStream(id: app.streamId, meta: meta, sampleRate: tap.sampleRate,
                                            channels: tap.channels, deviceUID: uid)
            do { try tap.start(feeding: renderer) } catch {
                tap.stop(); router.removeStream(id: app.streamId); throw error
            }
            appTaps[app.streamId] = (tap, app.processObjectIDs, 0)
            append("capturing app \(app.name) (\(app.processObjectIDs.count) process(es), \(Int(tap.sampleRate)) Hz)")
        } catch {
            lastError = "\(app.name): \(error)"
            append("app capture failed for \(app.name): \(error)")
        }
    }

    func stopApp(_ streamId: String) {
        guard let entry = appTaps.removeValue(forKey: streamId) else { return }
        entry.tap.stop()
        router.removeStream(id: streamId)
        silentApps.remove(streamId)
        append("stopped capturing \(streamId.dropFirst(4)) — its audio returns to its normal output")
    }

    func stopAllApps() { for id in appTaps.keys { stopApp(id) } }

    private func refreshApps() {
        let apps = MacApps.discover()
        if apps != macApps { macApps = apps }
        for (id, entry) in appTaps {
            guard let app = apps.first(where: { $0.streamId == id }) else {
                stopApp(id)   // app quit
                continue
            }
            // App spawned/closed audio helper processes: rebuild the tap, keep the stream & routing.
            if app.processObjectIDs != entry.objs {
                entry.tap.stop()
                if let renderer = router.renderer(streamId: id),
                   let tap = try? AppAudioTap(processObjectIDs: app.processObjectIDs, name: app.name),
                   (try? tap.start(feeding: renderer)) != nil {
                    appTaps[id] = (tap, app.processObjectIDs, 0)
                } else {
                    appTaps[id] = nil
                    router.removeStream(id: id)
                    append("lost capture of \(app.name)")
                }
                continue
            }
            // Permission check: playing but only zeros arriving for ~4 s.
            let peak = entry.tap.takePeak()
            let quiet = app.isPlaying && peak == 0 ? entry.quietTicks + 1 : 0
            appTaps[id]?.quietTicks = quiet
            if quiet >= 4 { silentApps.insert(id) } else if peak > 0 { silentApps.remove(id) }
        }
    }

    // MARK: Derived

    func device(_ uid: String?) -> AudioDeviceInfo? { uid.flatMap { u in devices.first { $0.uid == u } } }
    func streams(on uid: String) -> [StreamStatus] { streams.filter { $0.deviceUID == uid } }
    func stream(forTab tabId: Int) -> StreamStatus? { streams.first { $0.meta.tabId == tabId } }

    // MARK: Internals

    private func refresh() {
        devices = deviceManager.outputDevices
        streams = router.snapshot()
        if let server {
            tabs = server.currentTabs
            chromeConnected = server.controlClientCount > 0
        } else {
            tabs = []; chromeConnected = false
        }
    }

    private func append(_ text: String) {
        log.append(LogLine(date: Date(), text: text))
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
    }
}

/// Thread-safe snapshot of preferences for the engine's network queue.
final class PrefsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var prefs = Preferences()
    func set(_ p: Preferences) { lock.withLock { prefs = p } }

    func resolve(_ meta: StreamMeta) -> String? {
        lock.withLock {
            if prefs.rememberRouting, let site = Preferences.site(of: meta.url), let uid = prefs.siteRoutes[site] {
                return uid
            }
            return prefs.defaultDeviceUID
        }
    }
}
