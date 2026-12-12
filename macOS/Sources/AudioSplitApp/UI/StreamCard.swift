import AudioSplitCore
import SwiftUI

/// A captured Chrome tab: identity, routing, volume, mute, stop, live meter.
struct StreamCard: View {
    @Environment(EngineController.self) private var engine
    var stream: StreamStatus
    @State private var volume: Double = 1
    @State private var editingVolume = false

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    if stream.isApp { AppIcon(pid: pid_t(-stream.meta.tabId), size: 22) }
                    else { Favicon(url: stream.meta.favIconUrl, size: 22) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stream.site).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(stream.meta.title.isEmpty ? stream.meta.url : stream.meta.title)
                            .font(.headline).lineLimit(1)
                        Text(stream.meta.url).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    let (label, color) = stream.stateLabel
                    HStack(spacing: 6) {
                        StatusDot(color: color, pulsing: stream.state == .playing && !stream.muted)
                        Text(label).font(.caption.weight(.medium)).foregroundStyle(color)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(color.opacity(0.12), in: Capsule())
                }

                LevelMeter(level: stream.level, active: stream.state == .playing && !stream.muted)

                HStack(spacing: 10) {
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    DevicePicker(stream: stream).frame(maxWidth: 260)
                    Spacer()
                    Button {
                        engine.setMuted(stream.streamId, !stream.muted)
                    } label: {
                        Image(systemName: stream.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 18)
                    }
                    .help(stream.muted ? "Unmute" : "Mute")
                    .tint(stream.muted ? Theme.warn : nil)
                    Button(role: .destructive) { engine.stopCapture(stream.streamId) } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .help(stream.isApp ? "Stop capturing this app (its sound returns to the system output)"
                                       : "Stop capturing this tab (its audio returns to Chrome)")
                }

                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $volume, in: 0...1) { editing in
                        editingVolume = editing
                    }
                    .onChange(of: volume) { _, v in engine.setVolume(stream.streamId, Float(v)) }
                    Text("\(Int(volume * 100))%").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }

                if let note = notes { Text(note).font(.caption).foregroundStyle(Theme.warn) }
            }
        }
        .onAppear { volume = Double(stream.volume) }
        .onChange(of: stream.volume) { _, v in if !editingVolume { volume = Double(v) } }
        .draggable(stream.streamId)
    }

    private var notes: String? {
        var n: [String] = []
        if let m = stream.message { n.append(m) }
        if stream.sharedDevice { n.append("Shares this device with another stream — they are mixed.") }
        if stream.underruns > 0 { n.append("\(stream.underruns) dropouts (buffer underruns).") }
        return n.isEmpty ? nil : n.joined(separator: " ")
    }
}
