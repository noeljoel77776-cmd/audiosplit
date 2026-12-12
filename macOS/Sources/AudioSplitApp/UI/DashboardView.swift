import AudioSplitCore
import SwiftUI

struct DashboardView: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SectionHeader(title: "Dashboard", subtitle: "Each captured Chrome tab plays only on the device you assign.")
                SetupBanner()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                    StatTile(title: "Audio engine", value: engineValue.0, symbol: "waveform", color: engineValue.1)
                    StatTile(title: "Chrome", value: engine.chromeConnected ? "Connected" : "Waiting",
                             symbol: "globe", color: engine.chromeConnected ? Theme.ok : Theme.warn)
                    StatTile(title: "Output devices", value: "\(engine.devices.count)", symbol: "hifispeaker.2",
                             color: engine.devices.isEmpty ? Theme.bad : Theme.accent)
                    StatTile(title: "Captured streams", value: "\(engine.streams.count)", symbol: "rectangle.stack",
                             color: engine.streams.isEmpty ? .secondary : Theme.accent)
                }

                if engine.streams.isEmpty {
                    EmptyCaptureHint()
                } else {
                    Text("Live routes").font(.headline)
                    ForEach(engine.streams, id: \.streamId) { StreamCard(stream: $0) }
                }
            }
            .padding(24)
        }
    }

    private var engineValue: (String, Color) {
        switch engine.status {
        case .running: ("Running", Theme.ok)
        case .starting: ("Starting…", Theme.warn)
        case .stopped: ("Stopped", .secondary)
        case .failed: ("Failed", Theme.bad)
        }
    }
}

struct StatTile: View {
    var title: String
    var value: String
    var symbol: String
    var color: Color
    var body: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(color).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Text(value).font(.title3.weight(.semibold)).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct EmptyCaptureHint: View {
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Label("No tabs captured yet", systemImage: "rectangle.dashed").font(.headline)
                Text("In Chrome, open the tab you want to route, click the **AudioSplit** toolbar icon and press **Capture** — or press **⌥⇧A** in that tab. Chrome only allows capture after you act in the tab itself.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Shows whatever is blocking a working setup, with the fix.
struct SetupBanner: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        if let issue {
            Card {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: issue.symbol).font(.title2).foregroundStyle(issue.color)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(issue.title).font(.headline)
                        Text(issue.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack { issue.actions }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private struct Issue {
        var title: String
        var detail: String
        var symbol = "exclamationmark.triangle.fill"
        var color = Theme.warn
        var actions: AnyView
    }

    private var issue: Issue? {
        if case let .failed(msg) = engine.status {
            return Issue(title: "Audio engine failed", detail: msg, color: Theme.bad,
                         actions: AnyView(Button("Restart engine") { engine.restart() }))
        }
        if !engine.chromeInstalled {
            return Issue(title: "Google Chrome not found",
                         detail: "AudioSplit routes Chrome tabs. Install Google Chrome, then relaunch AudioSplit.",
                         color: Theme.bad, actions: AnyView(EmptyView()))
        }
        if engine.hostStatus != .installed {
            return Issue(title: "Chrome helper not registered",
                         detail: "Chrome needs a small helper registration to find this app.",
                         actions: AnyView(Button("Register helper") { engine.installChromeHelper() }))
        }
        if engine.isRunning && !engine.chromeConnected {
            return Issue(title: "Waiting for the Chrome extension",
                         detail: "Load the AudioSplit extension in Chrome: open chrome://extensions → turn on Developer mode → Load unpacked → choose the extension folder (Reveal it below). If it is already loaded, click its toolbar icon once.",
                         symbol: "puzzlepiece.extension.fill", color: Theme.accent,
                         actions: AnyView(HStack {
                             Button("Reveal extension folder") { ChromeIntegration.revealExtensionFolder() }
                                 .disabled(ChromeIntegration.bundledExtensionURL == nil)
                             Button("Open Chrome Extensions") { ChromeIntegration.openExtensionsPage() }
                         }))
        }
        if engine.devices.isEmpty {
            return Issue(title: "No audio output devices", detail: "Connect headphones or speakers.",
                         color: Theme.bad, actions: AnyView(EmptyView()))
        }
        return nil
    }
}
