import AudioSplitCore
import SwiftUI

struct DevicesView: View {
    @Environment(EngineController.self) private var engine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Audio Devices", subtitle: "\(engine.devices.count) output devices detected")
                ForEach(engine.devices, id: \.uid) { DeviceRow(device: $0) }
                Text("Routing is stored by device UID, so a reconnected device picks its tabs back up automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }
}

struct DeviceRow: View {
    @Environment(EngineController.self) private var engine
    var device: AudioDeviceInfo

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: device.symbol).font(.title2).frame(width: 34).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(device.name).font(.headline)
                            if device.isDefaultOutput {
                                Text("System default").font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.18), in: Capsule())
                            }
                        }
                        Text(device.kindLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 6) { StatusDot(color: Theme.ok); Text("Connected").font(.caption) }
                }
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    GridRow {
                        spec("Sample rate", device.sampleRate >= 1000 ? String(format: "%.1f kHz", device.sampleRate / 1000) : "—")
                        spec("Channels", "\(device.outputChannels)")
                        spec("Device latency", device.sampleRate > 0
                             ? String(format: "%.0f ms", Double(device.latencyFrames) / device.sampleRate * 1000) : "—")
                        spec("Tabs routed", "\(engine.streams(on: device.uid).count)")
                    }
                }
                if device.isAggregate {
                    Label("Audio sent here plays on every device inside this Multi-Output/Aggregate device — anyone listening on those will hear it.",
                          systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warn)
                } else if device.transport.isWireless {
                    Label("Wireless: expect extra delay between picture and sound.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func spec(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.callout.monospacedDigit())
        }
    }
}
