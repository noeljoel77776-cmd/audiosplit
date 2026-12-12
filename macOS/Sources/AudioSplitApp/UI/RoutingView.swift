import AudioSplitCore
import SwiftUI

/// Visual patch bay: captured tabs on the left, devices on the right, connection lines between.
/// Drag a tab onto a device to route it.
struct RoutingView: View {
    @Environment(EngineController.self) private var engine
    @State private var targeted: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Routing", subtitle: "Drag a tab onto a device to send its audio there.")
                if engine.streams.isEmpty { EmptyCaptureHint() }
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 10) {
                        ForEach(engine.streams, id: \.streamId) { s in
                            TabNode(stream: s)
                                .anchorPreference(key: NodeAnchors.self, value: .trailing) { ["s:" + s.streamId: $0] }
                        }
                    }
                    .frame(maxWidth: 300)
                    Spacer(minLength: 120)
                    VStack(spacing: 10) {
                        ForEach(engine.devices, id: \.uid) { d in
                            DeviceNode(device: d, highlighted: targeted == d.uid)
                                .anchorPreference(key: NodeAnchors.self, value: .leading) { ["d:" + d.uid: $0] }
                                .dropDestination(for: String.self) { ids, _ in
                                    for id in ids { engine.route(id, to: d.uid) }
                                    return !ids.isEmpty
                                } isTargeted: { targeted = $0 ? d.uid : (targeted == d.uid ? nil : targeted) }
                        }
                    }
                    .frame(maxWidth: 300)
                }
                .overlayPreferenceValue(NodeAnchors.self) { anchors in
                    GeometryReader { geo in
                        ForEach(engine.streams, id: \.streamId) { s in
                            if let uid = s.deviceUID, let a = anchors["s:" + s.streamId], let b = anchors["d:" + uid] {
                                Wire(from: geo[a], to: geo[b], active: s.state == .playing && !s.muted, level: s.level)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .padding(.top, 8)

                if !engine.streams.isEmpty {
                    Card {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(engine.streams, id: \.streamId) { s in
                                HStack {
                                    Favicon(url: s.meta.favIconUrl, size: 14)
                                    Text(s.site).bold()
                                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                    Text(s.deviceName ?? (s.deviceUID == nil ? "Not routed" : "Disconnected device"))
                                    Spacer()
                                    Text(s.stateLabel.0).font(.caption).foregroundStyle(s.stateLabel.1)
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct NodeAnchors: PreferenceKey {
    static let defaultValue: [String: Anchor<CGPoint>] = [:]
    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct Wire: View {
    var from: CGPoint
    var to: CGPoint
    var active: Bool
    var level: Float
    var body: some View {
        Path { p in
            p.move(to: from)
            let dx = (to.x - from.x) * 0.5
            p.addCurve(to: to, control1: CGPoint(x: from.x + dx, y: from.y), control2: CGPoint(x: to.x - dx, y: to.y))
        }
        .stroke(active ? Theme.accent : Color.secondary.opacity(0.5),
                style: StrokeStyle(lineWidth: active ? 2 + CGFloat(min(level, 1)) * 3 : 1.5, lineCap: .round,
                                   dash: active ? [] : [5, 5]))
        .shadow(color: active ? Theme.accent.opacity(0.6) : .clear, radius: 4)
        .animation(.linear(duration: 0.08), value: level)
    }
}

private struct TabNode: View {
    var stream: StreamStatus
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Favicon(url: stream.meta.favIconUrl)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(stream.site).font(.callout.weight(.semibold)).lineLimit(1)
                        Text(stream.meta.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                }
                LevelMeter(level: stream.level, active: stream.state == .playing && !stream.muted)
            }
        }
        .draggable(stream.streamId) {
            Label(stream.site, systemImage: "music.note").padding(8).background(.regularMaterial, in: Capsule())
        }
    }
}

private struct DeviceNode: View {
    @Environment(EngineController.self) private var engine
    var device: AudioDeviceInfo
    var highlighted: Bool
    var body: some View {
        Card {
            HStack(spacing: 10) {
                Image(systemName: device.symbol).font(.title3).foregroundStyle(Theme.accent).frame(width: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text(device.name).font(.callout.weight(.semibold)).lineLimit(1)
                    Text("\(device.kindLabel) · \(engine.streams(on: device.uid).count) tabs")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: highlighted ? 2 : 0))
        .scaleEffect(highlighted ? 1.02 : 1)
        .animation(.spring(duration: 0.2), value: highlighted)
    }
}
