import AppKit
import AudioSplitCore
import Foundation
import Synchronization

/// `AudioSplit --app-tap-selftest <pid>`: taps one process for 4 s (unrouted, so nothing is played),
/// writes callback count / peak / frames to ~/Library/Application Support/AudioSplit/apptap-selftest.txt, quits.
/// Launch via `open -a AudioSplit --args …` so the permission prompt is attributed to AudioSplit.
enum AppTapSelfTest {
    @MainActor static func run(pid: pid_t) {
        let out = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AudioSplit/apptap-selftest.txt")
        func finish(_ text: String) {
            try? text.write(to: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
        let objs = AppAudio.processes().filter { $0.pid == pid }.map(\.objectID)
        guard !objs.isEmpty else { return finish("FAIL no Core Audio process for pid \(pid)") }
        do {
            let tap = try AppAudioTap(processObjectIDs: objs, name: "selftest")
            let ring = AudioRingBuffer(channels: tap.channels, capacityFrames: Int(tap.sampleRate) * 10)
            let renderer = StreamRenderer(ring: ring, targetFrames: 2048)
            try tap.start(feeding: renderer)
            var peak: Float = 0
            let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in peak = max(peak, tap.takePeak()) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                t.invalidate()
                peak = max(peak, tap.takePeak())
                let cb = tap.callbackCount, frames = renderer.receivedFrames.load(ordering: .relaxed)
                tap.stop()
                let verdict = cb > 0 && frames > 0 && peak > 0 ? "PASS" : (cb > 0 && peak == 0 ? "SILENT" : "FAIL")
                finish("\(verdict) rate=\(Int(tap.sampleRate)) ch=\(tap.channels) callbacks=\(cb) frames=\(frames) peak=\(peak)")
            }
        } catch {
            finish("FAIL \(error)")
        }
    }
}
