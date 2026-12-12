import AppKit
import AudioSplitCore
import CoreAudio
import Foundation

/// A running Mac app that has Core Audio clients (main process and/or helper processes).
struct MacAudioApp: Identifiable, Equatable {
    /// Bundle ID of the owning app — also the routing-memory key ("app://<id>").
    let id: String
    let name: String
    let pid: pid_t
    let processObjectIDs: [AudioObjectID]
    let isPlaying: Bool

    var streamId: String { "app:\(id)" }
    var icon: NSImage? { NSRunningApplication(processIdentifier: pid)?.icon }
}

enum MacApps {
    /// Groups Core Audio processes under the visible app that owns them, e.g. Spotify's helper
    /// processes under Spotify, Safari's WebKit GPU/content processes under Safari.
    static func discover() -> [MacAudioApp] {
        let running = NSWorkspace.shared.runningApplications
        let visible = running.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        let myBundle = Bundle.main.bundleIdentifier

        var groups: [String: (app: NSRunningApplication, objs: [AudioObjectID], playing: Bool)] = [:]
        for proc in AppAudio.processes() {
            guard let owner = owner(of: proc, visible: visible),
                  let bid = owner.bundleIdentifier, bid != myBundle else { continue }
            var g = groups[bid] ?? (owner, [], false)
            g.objs.append(proc.objectID)
            g.playing = g.playing || proc.isRunningOutput
            groups[bid] = g
        }
        return groups.map { bid, g in
            MacAudioApp(id: bid, name: g.app.localizedName ?? bid, pid: g.app.processIdentifier,
                        processObjectIDs: g.objs.sorted(), isPlaying: g.playing)
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
    }

    private static func owner(of proc: AudioProcessInfo, visible: [NSRunningApplication]) -> NSRunningApplication? {
        if let app = visible.first(where: { $0.processIdentifier == proc.pid }) { return app }
        let bid = proc.bundleID
        guard !bid.isEmpty else { return nil }
        // Helper bundles usually extend the app's ID: com.google.Chrome.helper, com.spotify.client.helper…
        if let app = visible
            .filter({ bid.hasPrefix($0.bundleIdentifier! + ".") })
            .max(by: { $0.bundleIdentifier!.count < $1.bundleIdentifier!.count }) { return app }
        // Safari plays web audio from shared WebKit processes.
        if bid.hasPrefix("com.apple.WebKit") {
            return visible.first { $0.bundleIdentifier == "com.apple.Safari" }
        }
        return nil
    }
}
