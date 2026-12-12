import AudioSplitCore
import SwiftUI

enum Theme {
    static let accent = Color(red: 0.23, green: 0.51, blue: 0.96)
    static let ok = Color(red: 0.20, green: 0.78, blue: 0.35)
    static let warn = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let bad = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let card = Color.white.opacity(0.045)
    static let stroke = Color.white.opacity(0.08)
}

/// Horizontal level meter with green → amber → red gradient and a peak tick.
struct LevelMeter: View {
    var level: Float          // linear peak 0…1
    var active: Bool = true

    private var fraction: CGFloat {
        guard level > 0.00001 else { return 0 }
        let db = 20 * log10(Double(level))          // −60…0 dB → 0…1
        return CGFloat(min(1, max(0, (db + 60) / 60)))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.black.opacity(0.35))
                Capsule()
                    .fill(LinearGradient(colors: [Theme.ok, Theme.ok, Theme.warn, Theme.bad],
                                         startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: geo.size.width * fraction)
                    }
                    .opacity(active ? 1 : 0.35)
            }
        }
        .frame(height: 6)
        .animation(.linear(duration: 0.07), value: fraction)
        .accessibilityLabel("Level")
        .accessibilityValue(level > 0 ? String(format: "%.0f dB", 20 * log10(Double(level))) : "silent")
    }
}

struct StatusDot: View {
    var color: Color
    var pulsing = false
    @State private var on = false
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .shadow(color: color.opacity(0.7), radius: pulsing && on ? 4 : 0)
            .onAppear { if pulsing { withAnimation(.easeInOut(duration: 1).repeatForever()) { on = true } } }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.stroke))
    }
}

struct SectionHeader: View {
    var title: String
    var subtitle: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title2.weight(.semibold))
            if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Favicon: View {
    var url: String?
    var size: CGFloat = 18
    var body: some View {
        Group {
            if let url, let u = URL(string: url), u.scheme == "https" || u.scheme == "http" {
                AsyncImage(url: u) { img in img.resizable().interpolation(.high) } placeholder: { placeholder }
            } else { placeholder }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
    private var placeholder: some View {
        Image(systemName: "globe").resizable().scaledToFit().foregroundStyle(.secondary).padding(1)
    }
}

extension AudioDeviceInfo {
    var symbol: String {
        if isAggregate { return "rectangle.stack" }
        switch transport {
        case .builtIn: return name.localizedCaseInsensitiveContains("headphone") ? "headphones" : "laptopcomputer"
        case .bluetooth, .bluetoothLE: return name.localizedCaseInsensitiveContains("buds") || name.localizedCaseInsensitiveContains("pods")
            ? "earbuds" : "hifispeaker"
        case .usb: return "headphones"
        case .hdmi, .displayPort, .thunderbolt: return "tv"
        case .airPlay: return "airplayaudio"
        default: return "speaker.wave.2"
        }
    }

    var kindLabel: String {
        if isAggregate { return "Multi-Output / Aggregate" }
        switch transport {
        case .builtIn: return "Built-in"
        case .usb: return "USB"
        case .bluetooth, .bluetoothLE: return "Bluetooth"
        case .hdmi: return "HDMI"
        case .displayPort: return "DisplayPort"
        case .airPlay: return "AirPlay"
        case .thunderbolt: return "Thunderbolt"
        case .virtual: return "Virtual"
        default: return "Audio device"
        }
    }
}

extension StreamStatus {
    /// A captured Mac app (Core Audio process tap) rather than a Chrome tab.
    var isApp: Bool { meta.url.hasPrefix("app://") }
    var site: String { isApp ? "Mac app" : (Preferences.site(of: meta.url) ?? "Tab \(meta.tabId)") }

    var stateLabel: (String, Color) {
        switch state {
        case .playing: return (muted ? "Muted" : "Playing", muted ? Theme.warn : Theme.ok)
        case .unassigned: return ("Not routed", Theme.warn)
        case .deviceMissing: return ("Device disconnected", Theme.warn)
        case .error: return ("Error", Theme.bad)
        }
    }
}

/// Device picker used on stream cards.
struct DevicePicker: View {
    @Environment(EngineController.self) private var engine
    var stream: StreamStatus

    var body: some View {
        Picker("Output", selection: Binding(
            get: { stream.deviceUID ?? "" },
            set: { engine.route(stream.streamId, to: $0.isEmpty ? nil : $0) }
        )) {
            Text("Not routed (silent)").tag("")
            Divider()
            ForEach(engine.devices, id: \.uid) { d in
                Label(d.name, systemImage: d.symbol).tag(d.uid)
            }
            if let uid = stream.deviceUID, engine.device(uid) == nil {
                Text("Disconnected device").tag(uid)
            }
        }
        .labelsHidden()
    }
}
