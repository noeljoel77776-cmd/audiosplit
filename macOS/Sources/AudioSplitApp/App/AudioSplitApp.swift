import AppKit
import AudioSplitCore
import SwiftUI

@main
struct AudioSplitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var engine = EngineController()

    var body: some Scene {
        Window("AudioSplit", id: "main") {
            RootView()
                .environment(engine)
                .preferredColorScheme(.dark)
                .frame(minWidth: 860, minHeight: 560)
                .onAppear { delegate.engine = engine }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1040, height: 700)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra {
            MenuBarContent().environment(engine)
        } label: {
            Image(systemName: engine.streams.isEmpty ? "speaker.wave.2" : "speaker.wave.2.fill")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var engine: EngineController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--app-tap-selftest"), i + 1 < args.count, let pid = Int32(args[i + 1]) {
            AppTapSelfTest.run(pid: pid)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @MainActor func applicationWillTerminate(_ notification: Notification) {
        engine?.shutdown()
    }
}

enum SidebarItem: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard", tabs = "Chrome Tabs", apps = "Mac Apps", devices = "Audio Devices", routing = "Routing",
         settings = "Settings", diagnostics = "Diagnostics"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .dashboard: "gauge.with.dots.needle.67percent"
        case .tabs: "macwindow.on.rectangle"
        case .apps: "music.note.list"
        case .devices: "hifispeaker.2"
        case .routing: "point.3.connected.trianglepath.dotted"
        case .settings: "gearshape"
        case .diagnostics: "stethoscope"
        }
    }
}

struct RootView: View {
    @Environment(EngineController.self) private var engine
    @State private var selection: SidebarItem? = .dashboard

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(SidebarItem.allCases) { s in
                    Label(s.rawValue, systemImage: s.symbol)
                        .badge(badge(for: s))
                        .tag(s)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
            .safeAreaInset(edge: .bottom) { EngineFooter().padding(12) }
        } detail: {
            Group {
                switch selection ?? .dashboard {
                case .dashboard: DashboardView()
                case .tabs: TabsView()
                case .apps: AppsView()
                case .devices: DevicesView()
                case .routing: RoutingView()
                case .settings: SettingsView()
                case .diagnostics: DiagnosticsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .alert("AudioSplit", isPresented: Binding(get: { engine.lastError != nil }, set: { if !$0 { engine.lastError = nil } })) {
            Button("OK") { engine.lastError = nil }
        } message: { Text(engine.lastError ?? "") }
    }
}

extension RootView {
    func badge(for item: SidebarItem) -> Int {
        switch item {
        case .tabs: engine.streams.filter { !$0.isApp }.count
        case .apps: engine.streams.filter(\.isApp).count
        default: 0
        }
    }
}

struct EngineFooter: View {
    @Environment(EngineController.self) private var engine
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StatusDot(color: engine.isRunning ? Theme.ok : Theme.bad, pulsing: engine.isRunning)
                Text(engine.isRunning ? "Engine running" : "Engine stopped").font(.caption)
            }
            HStack(spacing: 6) {
                StatusDot(color: engine.chromeConnected ? Theme.ok : Theme.warn)
                Text(engine.chromeConnected ? "Chrome connected" : "Chrome not connected").font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.secondary)
    }
}

struct MenuBarContent: View {
    @Environment(EngineController.self) private var engine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(engine.isRunning ? "Engine running · \(engine.streams.count) tab(s)" : "Engine stopped")
        Divider()
        ForEach(engine.streams, id: \.streamId) { s in
            Menu("\(s.site) → \(s.deviceName ?? "not routed")") {
                ForEach(engine.devices, id: \.uid) { d in
                    Button(d.name) { engine.route(s.streamId, to: d.uid) }
                }
                Divider()
                Button(s.muted ? "Unmute" : "Mute") { engine.setMuted(s.streamId, !s.muted) }
                Button("Stop capture") { engine.stopCapture(s.streamId) }
            }
        }
        if !engine.streams.isEmpty { Divider() }
        let free = engine.macApps.filter { !engine.isCaptured($0) }
        if !free.isEmpty {
            Menu("Capture Mac app") {
                ForEach(free) { app in
                    Menu(app.isPlaying ? "\(app.name) ♪" : app.name) {
                        ForEach(engine.devices, id: \.uid) { d in
                            Button(d.name) { engine.captureApp(app, to: d.uid) }
                        }
                    }
                }
            }
            Divider()
        }
        Button("Open AudioSplit") { openWindow(id: "main"); NSApp.activate() }
        Button(engine.isRunning ? "Stop engine" : "Start engine") { engine.isRunning ? engine.stop() : engine.start() }
        Divider()
        Button("Quit AudioSplit") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
