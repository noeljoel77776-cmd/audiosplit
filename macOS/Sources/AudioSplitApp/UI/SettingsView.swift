import AppKit
import AudioSplitCore
import SwiftUI

struct SettingsView: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        @Bindable var engine = engine
        Form {
            Section("General") {
                Toggle("Launch AudioSplit at login", isOn: Binding(
                    get: { engine.launchAtLogin }, set: { engine.setLaunchAtLogin($0) }))
                Toggle("Start audio engine automatically", isOn: $engine.prefs.startEngineAutomatically)
                LabeledContent("Reconnect to Chrome") {
                    Text("Automatic").foregroundStyle(.secondary)
                }
                .help("The extension reconnects by itself whenever the engine or Chrome restarts.")
            }

            Section("Routing") {
                Toggle("Remember routing per website", isOn: $engine.prefs.rememberRouting)
                Picker("Default output for new tabs", selection: Binding(
                    get: { engine.prefs.defaultDeviceUID ?? "" },
                    set: { engine.prefs.defaultDeviceUID = $0.isEmpty ? nil : $0 })) {
                    Text("None — stay silent until I choose").tag("")
                    ForEach(engine.devices, id: \.uid) { Text($0.name).tag($0.uid) }
                }
                if !engine.prefs.siteRoutes.isEmpty {
                    DisclosureGroup("Remembered sites (\(engine.prefs.siteRoutes.count))") {
                        ForEach(engine.prefs.siteRoutes.sorted(by: { $0.key < $1.key }), id: \.key) { site, uid in
                            HStack {
                                Text(site)
                                Spacer()
                                Text(engine.device(uid)?.name ?? "Disconnected device").foregroundStyle(.secondary)
                                Button { engine.prefs.siteRoutes[site] = nil } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }

            Section {
                VStack(alignment: .leading) {
                    Slider(value: Binding(get: { Double(engine.prefs.latencyMs) },
                                          set: { engine.prefs.latencyMs = Int($0) }), in: 20...200, step: 10) {
                        Text("Buffer")
                    } minimumValueLabel: { Text("20 ms") } maximumValueLabel: { Text("200 ms") }
                    Text("Current: \(engine.prefs.latencyMs) ms. Lower = better lip-sync; raise it if you hear dropouts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Audio buffer") }

            Section("Chrome") {
                LabeledContent("Google Chrome", value: engine.chromeInstalled ? "Installed" : "Not found")
                LabeledContent("Helper registration") {
                    HStack {
                        Text(hostText).foregroundStyle(engine.hostStatus == .installed ? Theme.ok : Theme.warn)
                        Button("Re-register") { engine.installChromeHelper() }
                    }
                }
                LabeledContent("Extension") {
                    HStack {
                        Text(engine.chromeConnected ? "Connected" : "Not connected")
                            .foregroundStyle(engine.chromeConnected ? Theme.ok : Theme.warn)
                        Button("Reveal folder") { ChromeIntegration.revealExtensionFolder() }
                            .disabled(ChromeIntegration.bundledExtensionURL == nil)
                        Button("Open chrome://extensions") { ChromeIntegration.openExtensionsPage() }
                    }
                }
            }

            Section("Engine") {
                LabeledContent("Status", value: statusText)
                HStack {
                    Button(engine.isRunning ? "Stop engine" : "Start engine") {
                        engine.isRunning ? engine.stop() : engine.start()
                    }
                    Button("Restart engine") { engine.restart() }
                }
            }

            Section("Privacy") {
                Text("All audio stays on this Mac: Chrome → 127.0.0.1 → your output devices. Nothing is recorded, uploaded or logged, and the microphone is never used.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }

    private var hostText: String {
        switch engine.hostStatus {
        case .installed: "Registered"
        case .outdated: "Points elsewhere"
        case .missing: "Not registered"
        case .helperMissing: "Helper missing from app"
        }
    }

    private var statusText: String {
        switch engine.status {
        case let .running(port): "Running on 127.0.0.1:\(port)"
        case .starting: "Starting…"
        case .stopped: "Stopped"
        case let .failed(m): "Failed: \(m)"
        }
    }
}

struct DiagnosticsView: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionHeader(title: "Diagnostics", subtitle: "Engine events and per-stream health")
                Button("Copy report") { copyReport() }
                Button("Clear log") { engine.clearLog() }
            }
            if !engine.streams.isEmpty {
                Table(engine.streams) {
                    TableColumn("Tab") { Text($0.site) }
                    TableColumn("Device") { Text($0.deviceName ?? "—") }
                    TableColumn("State") { Text($0.state.rawValue) }
                    TableColumn("Rate") { Text("\(Int($0.sampleRate)) Hz") }
                    TableColumn("Buffer") { Text(String(format: "%.0f ms", $0.bufferedMs)) }
                    TableColumn("Underruns") { Text("\($0.underruns)") }
                    TableColumn("Dropped") { Text("\($0.droppedFrames)") }
                    TableColumn("Bound ID") { Text($0.boundDeviceID.map(String.init) ?? "—") }
                }
                .frame(height: 140)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(engine.log) { line in
                            Text("\(line.date.formatted(date: .omitted, time: .standard))  \(line.text)")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
                .onChange(of: engine.log.count) { _, _ in
                    if let last = engine.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .padding(24)
    }

    private func copyReport() {
        var lines = ["AudioSplit diagnostics — \(Date().formatted())", "Devices:"]
        lines += engine.devices.map { "  \($0.name) [\($0.kindLabel)] \(Int($0.sampleRate)) Hz \($0.outputChannels)ch uid=\($0.uid)" }
        lines.append("Streams:")
        lines += engine.streams.map { "  \($0.site) → \($0.deviceName ?? "-") \($0.state.rawValue) buf \(Int($0.bufferedMs))ms underruns \($0.underruns) bound \($0.boundDeviceID.map(String.init) ?? "-")" }
        lines.append("Log:")
        lines += engine.log.suffix(200).map { "  \($0.date.formatted(date: .omitted, time: .standard)) \($0.text)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

extension StreamStatus: Identifiable { public var id: String { streamId } }
