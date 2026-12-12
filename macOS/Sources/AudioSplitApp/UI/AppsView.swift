import AppKit
import AudioSplitCore
import SwiftUI

/// Mac apps with audio (Spotify, Music, Safari, VLC, games…): capture and route each one.
struct AppsView: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Mac Apps",
                              subtitle: "Send any app's sound to its own speaker or headphones")

                let captured = engine.streams.filter(\.isApp)
                if !captured.isEmpty {
                    Text("Captured").font(.headline)
                    ForEach(captured, id: \.streamId) { s in
                        StreamCard(stream: s)
                        if engine.silentApps.contains(s.streamId) { PermissionHint() }
                    }
                }

                let others = engine.macApps.filter { !engine.isCaptured($0) }
                Text(captured.isEmpty ? "Apps with audio" : "Other apps").font(.headline)
                if others.isEmpty {
                    Card {
                        Text("No other app is using audio right now. Open Spotify, Music, VLC… and start playback — it will appear here.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Card {
                        VStack(spacing: 0) {
                            ForEach(others) { app in
                                AppRow(app: app)
                                if app.id != others.last?.id { Divider().opacity(0.4) }
                            }
                        }
                    }
                }

                Text("While an app is captured, macOS mutes its normal output and AudioSplit plays it on the device you choose. Stop the capture and its sound goes back to the system output. The first capture asks for **System Audio Recording** permission — audio never leaves this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }
}

struct AppRow: View {
    @Environment(EngineController.self) private var engine
    var app: MacAudioApp

    var body: some View {
        HStack(spacing: 10) {
            AppIcon(pid: app.pid, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1)
                Text(app.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if app.isPlaying {
                Label("Playing", systemImage: "speaker.wave.2.fill").font(.caption).foregroundStyle(Theme.accent)
            }
            Menu("Send to…") {
                ForEach(engine.devices, id: \.uid) { d in
                    Button { engine.captureApp(app, to: d.uid) } label: { Label(d.name, systemImage: d.symbol) }
                }
                Divider()
                Button("Capture (choose device later)") { engine.captureApp(app) }
            }
            .fixedSize()
        }
        .padding(.vertical, 7)
    }
}

struct AppIcon: View {
    var pid: pid_t
    var size: CGFloat = 22
    var body: some View {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            Image(nsImage: icon).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "app.dashed").font(.system(size: size * 0.8)).frame(width: size, height: size)
        }
    }
}

struct PermissionHint: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warn)
            Text("This app is playing but AudioSplit receives only silence. Allow AudioSplit under Privacy & Security → Screen & System Audio Recording → System Audio Recording Only, then stop and capture again.")
                .font(.caption)
            Button("Open Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
            }
        }
        .padding(10)
        .background(Theme.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
