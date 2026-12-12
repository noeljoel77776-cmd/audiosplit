# AudioSplit — Technical Architecture

Status: **Phase 1–2 proof of concept** (engine + extension). Dashboard app is Phase 3.
Investigated on: macOS 27.2 (arm64), Xcode 27.2 / Swift 6.4, Google Chrome 157, 2026-11-09.

## 1. Goal and the core constraint

Each Chrome tab must reach a *different physical output device*, independently, at the same time.

Chrome can't do this by itself in a way an extension controls. A page's media element can call
`setSinkId()` on its own, but an extension can't redirect an arbitrary tab's audio output, and tab
audio doesn't follow any per-tab device setting. So AudioSplit **takes the audio out of Chrome**
with `chrome.tabCapture` and **plays it natively**, with one Core Audio output per tab.

```
 Chrome tab A ─┐ tabCapture (tab audio only; Chrome mutes the tab's local playback)
 Chrome tab B ─┤
               ▼
 Offscreen document ── getUserMedia(chromeMediaSource:'tab') ── AudioWorklet "pcm-tap"
               │   10 ms packets: 16-byte header + Float32 interleaved stereo
               │   one WebSocket per tab  (ws://127.0.0.1:<port>, token subprotocol)
               ▼
 audiosplitd / AudioSplit.app
   EngineServer (Network.framework, loopback only, validates every message & frame)
      └─ StreamRenderer.push → AudioRingBuffer (lock-free SPSC, 2 s)
   StreamRouter — one entry per tab
      └─ StreamOutput = dedicated AVAudioEngine
           AVAudioSourceNode (stream rate) → mainMixer (SRC + channel map) → outputNode
           outputNode.auAudioUnit bound to the device by UID, verified by read-back
               ▼
 Headphones A        Headphones B        MacBook speakers …
```

Control path: **native messaging** is used *only* for the handshake (where the engine listens + secret token).
Audio never travels through native messaging (JSON-only, ~1 MB message cap, base64 overhead).

## 2. Research findings

### Chrome (`chrome.tabCapture` + Offscreen Documents, MV3)
| Finding | Consequence |
|---|---|
| `tabCapture.getMediaStreamId({targetTabId})` works only for a tab where **the user invoked the extension** (action click, keyboard command, …), similar to `activeTab`. | Neither the native app nor the popup can start capturing an arbitrary background tab. The user opens the tab and clicks the AudioSplit icon or presses **⌥⇧A**. The dashboard can *stop* captures and *route* them, and *starting* one needs that gesture. |
| Stream IDs are single-use and expire within seconds. Since Chrome 116 an ID minted in the service worker can be consumed in the extension's offscreen document. | Mint the ID in the service worker and immediately `getUserMedia` it in the offscreen doc. |
| A captured tab's audio is **no longer played locally** unless the capturer plays it back. | Provides isolation for free: a captured tab is heard *only* through its routed device, so there's no duplicate playback. Stopping capture restores normal playback. |
| A tab can have only one active capture. `getCapturedTabs()` reports existing ones. | Checked before capturing, with a clear error if another extension already holds the tab. |
| Offscreen documents only get `chrome.runtime`. | Native messaging (`sendNativeMessage`) runs in the service worker, and the offscreen doc asks it for the session. |
| `AudioContext({sinkId:{type:'none'}})` renders without opening an output device. | The capture graph never touches a speaker, so there's no loop and no leak. A gain-0 fallback covers older builds. |
| Capture is tab audio only, with no microphone and no desktop audio. | Meets the privacy requirement. No mic permission is ever requested. |

### Core Audio / AVFoundation
| Finding | Consequence |
|---|---|
| `AVAudioEngine.outputNode.auAudioUnit.setDeviceID(_:)` binds an engine to a specific device. Several engines/processes may play on one device (the HAL mixes them). | **One engine per stream.** Streams are fully independent: rerouting, failure, or device loss affects only that stream. |
| If binding fails, an engine silently plays on the **system default** device. | The engine is started only after the bound device is read back and verified, both before and after `start()`. It never falls back to the default, because the default may be the other person's headphones. |
| `AVAudioEngineConfigurationChange` fires for many reasons, including *other* engines starting on a device or on an aggregate that contains it. **Measured:** rebuilding on every notification caused an endless rebuild loop and zero audio on the HDMI device. | Notifications are coalesced (250 ms). The engine rebuilds only if it actually stopped or the device's rate/channels changed, with at most 5 rebuilds per 10 s. |
| Device IDs change on reconnect, and **UIDs are stable**. | Routing is stored and resolved by UID. `kAudioHardwarePropertyDevices` listener → reconcile: a missing device becomes `deviceMissing` (silent), and when the device returns the engine rebinds automatically. |
| Mixer nodes resample. Device rates seen here: HDMI 48 k, built-in 48 k, Bluetooth 44.1 k. | The source node runs at the tab's rate and the main mixer converts to the device rate. |
| Chrome's capture clock and each device's clock drift apart (tens of ppm). | The renderer adjusts the playback ratio within ±0.5% from a smoothed buffer fill, using linear interpolation. If latency piles up (device was gone), it skips ahead instead of playing stale audio. |
| macOS 27 SDK deprecates `AVAudioNode.auAudioUnit` and `AVAudioEngine.connect(_:to:format:)` in favour of newer APIs (warnings only). | Still functional on 27.2. Migration to `withAUAudioUnit` is tracked for Phase 4. |

### Audio MIDI Setup: Aggregate / Multi-Output devices
* Aggregate and Multi-Output devices are ordinary HAL output devices and **can be routed to**. AudioSplit flags them, because audio sent to a Multi-Output device plays on **every** sub-device, which defeats isolation if both people's headphones are inside it.
* AudioSplit **does not need** a Multi-Output device. It routes straight to physical devices.
* This Mac's *system default* output is currently "Multi-Output Device". Tabs that aren't captured, and macOS sounds, still go to the default output. If that aggregate contains someone's headphones, they'll hear uncaptured audio. **Recommendation:** set the system output to the MacBook speakers (or capture every tab that plays sound).

### Bluetooth
* Extra device latency is typically 100–250 ms (A2DP). Chrome can't compensate video for it, because once captured the tab's audio clock ends at the capture sink. **Lip-sync offset ≈ AudioSplit buffer (≈60–80 ms) + device latency.** It's barely noticeable on wired and built-in outputs and noticeable on Bluetooth. Lowering the buffer (`--latency 30`) helps on wired devices.
* If any app opens a Bluetooth headset's **microphone**, macOS switches it to HFP: 16 kHz mono, much lower quality. AudioSplit never opens input devices. The oraimo speaker here exposes a 16 kHz input, so avoid selecting it as a mic elsewhere.
* Disconnection removes the device from the HAL. The stream turns `deviceMissing`, stays silent (no leak to another device), and resumes on reconnect.

## 3. Transport choice

| Option | Verdict |
|---|---|
| Native messaging for audio | Rejected. JSON only, so base64 and allocation per packet, plus a 1 MB host→Chrome cap. Wrong tool for 384 KB/s per stream. |
| **WebSocket over loopback, binary frames** | **Chosen.** Available in offscreen docs, binary ArrayBuffers sent zero-copy from the worklet, back-pressure via `bufferedAmount`, about 0.4 MB/s per stereo stream. |
| WebRTC to a native peer | Rejected. A heavy native stack, Opus would add codec latency, and the gain is small on loopback. |
| WebTransport / shared memory | Not available between an extension and a native process without a server certificate or private APIs. |

Authentication: a random 256-bit token per engine launch, written to `~/Library/Application Support/AudioSplit/session.json` (0600). Two parties can read it: (a) the native-messaging host, which Chrome only lets the AudioSplit extension ID call, and (b) processes running as the same user. The token travels as a WebSocket subprotocol `tk.<hex>`, since browsers can't set custom WS headers. The listener binds 127.0.0.1 only, and connections carrying an `http(s)` Origin (web pages) are rejected.

## 4. Components (this repository)

| Path | Role |
|---|---|
| `macOS/Sources/AudioSplitCore/DeviceManager` | HAL enumeration (name, UID, transport, channels, rate, default, aggregate, latency) + hot-plug listener |
| `…/AudioEngine` | `AudioRingBuffer` (lock-free SPSC) and `StreamRenderer` (prebuffer, drift-compensating resampler, gain ramp, mute, meter, under/overflow stats) |
| `…/StreamRouter` | `StreamRouter` (per-stream state machine, UID routing, device reconcile, rebuild guard) and `StreamOutput` (one verified AVAudioEngine per stream) |
| `…/IPC` | `WireProtocol` (frame + JSON schemas, validation), `EngineServer` (loopback WS), `SessionInfo` (handshake file) |
| `macOS/Sources/audiosplitd` | Headless engine used for the PoC. Live per-stream diagnostics plus stdin routing commands |
| `macOS/Sources/audiosplit-nm-host` | Native-messaging host `com.audiosplit.engine` (handshake only) |
| `chrome-extension/src/background` | User-gesture entry points, tab tracking, offscreen lifecycle, native messaging |
| `chrome-extension/src/capture` | Offscreen document: captures, sockets, reconnection |
| `chrome-extension/src/audio` | `pcm-tap` AudioWorklet that builds wire packets on the audio thread |
| `chrome-extension/src/popup` | PoC control surface: capture, route, volume, mute, meters |

Phase 3 adds `AudioSplitApp` (SwiftUI) that embeds `AudioSplitCore` in-process in place of `audiosplitd`.

## 5. Latency budget (wired output, defaults)
Worklet packet 10 ms + loopback < 1 ms + engine target buffer 60 ms + device I/O ≈ 5–15 ms ⇒ **≈ 75–85 ms**.
Measured steady-state engine buffer in the wire test: 50–80 ms, 0 underruns.

## 6. Known limitations (honest list)
1. **Starting a capture needs a user gesture in that tab** (Chrome security model). The native app can't start capture on its own.
2. Lip-sync offset grows with output latency, and Bluetooth is the worst case (see §2).
3. DRM: Chrome tab capture of protected media (e.g. Netflix with Widevine) may produce **silence or be blocked**, depending on the site and Chrome policy. **Must be verified on real Netflix.** If it's blocked, no supported extension API can capture it.
4. Uncaptured tabs and system sounds still go to the macOS default output.
5. Two tabs on one device are mixed (by design), and flagged as `sharedDevice`.
6. Not yet: launch-at-login, persisted routing preferences, signed/notarized bundle (Phases 3–5).
