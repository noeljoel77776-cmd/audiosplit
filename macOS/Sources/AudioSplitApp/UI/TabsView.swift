import AudioSplitCore
import SwiftUI

/// All open Chrome tabs (reported by the extension), captured ones first.
struct TabsView: View {
    @Environment(EngineController.self) private var engine
    @State private var query = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Chrome Tabs",
                              subtitle: engine.chromeConnected ? "\(engine.tabs.count) open tabs" : "Chrome extension not connected")

                let tabStreams = engine.streams.filter { !$0.isApp }
                if !tabStreams.isEmpty {
                    Text("Captured").font(.headline)
                    ForEach(tabStreams, id: \.streamId) { StreamCard(stream: $0) }
                }

                let others = uncaptured
                if !others.isEmpty {
                    HStack {
                        Text("Other tabs").font(.headline)
                        Spacer()
                        TextField("Filter", text: $query).textFieldStyle(.roundedBorder).frame(width: 200)
                    }
                    Text("To capture a tab, click **Show** and then press **⌥⇧A** (or click the AudioSplit icon) in Chrome.")
                        .font(.callout).foregroundStyle(.secondary)
                    Card {
                        VStack(spacing: 0) {
                            ForEach(others, id: \.tabId) { tab in
                                TabRow(tab: tab)
                                if tab.tabId != others.last?.tabId { Divider().opacity(0.4) }
                            }
                        }
                    }
                } else if tabStreams.isEmpty {
                    EmptyCaptureHint()
                }
            }
            .padding(24)
        }
    }

    private var uncaptured: [Wire.TabInfo] {
        let captured = Set(engine.streams.map(\.meta.tabId))
        return engine.tabs
            .filter { !captured.contains($0.tabId) }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.url.localizedCaseInsensitiveContains(query) }
            .sorted { ($0.audible ?? false ? 0 : 1, $0.title) < ($1.audible ?? false ? 0 : 1, $1.title) }
    }
}

struct TabRow: View {
    @Environment(EngineController.self) private var engine
    var tab: Wire.TabInfo

    var body: some View {
        HStack(spacing: 10) {
            Favicon(url: tab.favIconUrl)
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title.isEmpty ? tab.url : tab.title).lineLimit(1)
                Text(Preferences.site(of: tab.url) ?? tab.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if tab.audible == true {
                Label("Playing", systemImage: "speaker.wave.2.fill").font(.caption).foregroundStyle(Theme.accent)
            }
            Text("#\(tab.tabId)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            Button("Show") { engine.focusTab(tab.tabId) }
                .help("Bring this tab to the front in Chrome")
        }
        .padding(.vertical, 7)
    }
}
