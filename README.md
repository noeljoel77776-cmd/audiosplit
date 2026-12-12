# AudioSplit

Per-tab audio routing for macOS. Each Chrome tab plays through its own output device, so two
people can watch different tabs on one Mac with separate headphones.

**Status: Phase 1–2 proof of concept.** Engine (Swift/Core Audio) + Chrome extension (MV3/TypeScript).
The SwiftUI dashboard (Phase 3) isn't built yet. Until then, the extension popup and the
`audiosplitd` console are the controls. Design and limitations: [shared/documentation/ARCHITECTURE.md](shared/documentation/ARCHITECTURE.md).
Wire protocol: [shared/protocols/PROTOCOL.md](shared/protocols/PROTOCOL.md).

## Setup (once)

```sh
cd ~/AudioSplit
scripts/install-native-host.sh                 # builds engine + host, registers host with Chrome
cd chrome-extension && npm install && npm run build
```
In Chrome open `chrome://extensions` → enable **Developer mode** → **Load unpacked** → choose
`~/AudioSplit/chrome-extension/dist`. The ID must be `jgpejclaaefhdohigdfgplnhpblkofod`
(pinned by `.keys/`, which the native-host allowlist depends on).

## Run

```sh
"$HOME/Library/Application Support/AudioSplit/bin/audiosplitd"        # leave this terminal open
```
Then for **each** tab: open it → click the AudioSplit toolbar icon → pick an output → **Capture**
(or press **⌥⇧A** in the tab, then pick the device in the popup).
The console prints, every 2 s, each stream's device, the device it's actually bound to,
frames in/out, buffer, underruns, and peak level. Console commands:
`devices`, `streams`, `route <stream#> <device#|none>`, `vol <stream#> <0-100>`, `mute|unmute <stream#>`.

## Permissions (why each is needed)

| Permission | Why |
|---|---|
| `tabCapture` | Capture the audio of a tab you selected. Tab audio only, never mic or desktop. |
| `activeTab` | Chrome grants capture of a tab only after you click the icon / press the shortcut in it. |
| `offscreen` | MV3 service workers can't hold media streams, so the hidden offscreen page does. |
| `nativeMessaging` | Ask the local AudioSplit engine where it's listening (port + one-time token). |
| `tabs` | Show tab titles/URLs/icons in AudioSplit and keep them updated after navigation. |

All audio stays on this Mac (127.0.0.1). Nothing is recorded to disk, and there's no telemetry.

## Tests

```sh
tests/run-all.sh          # Swift unit + real-device + socket tests, TS typecheck, wire end-to-end (silent)
```

### Results so far (executed 2026-11-09 on this Mac)
| Test | Status |
|---|---|
| Device discovery (HDMI, built-in, Bluetooth, Multi-Output) | ✅ executed |
| Ring buffer, renderer prebuffer/underrun/overflow/drift, per-stream gain & mute | ✅ executed (unit) |
| Frame/JSON validation, bad token rejected, web-page Origin rejected | ✅ executed (real sockets) |
| Engine bound and rendering on each physical device (read-back verified) | ✅ executed (silent, volume 0) |
| Two streams → two devices simultaneously (Speakers + Bluetooth, 48 k + 44.1 k) | ✅ executed (wire client, silent): 0 underruns, ~50–80 ms buffer |
| Mute A doesn't affect B, volume B doesn't affect A | ✅ executed (engine state read-back) |
| Missing device never falls back to default output | ✅ executed |
| Native-messaging host handshake (engine up / down) | ✅ executed |
| **Chrome capture of one tab / two tabs** | ⏳ **not yet executed**: needs you to load the extension and click (Chrome requires a user gesture) |
| **Physical isolation by ear** (Tab A only in device A, Tab B only in device B) | ⏳ **not yet executed**: needs a person listening |
| Bluetooth disconnect/reconnect, Chrome restart, 1-hour run, Netflix (DRM) | ⏳ not yet executed |

### Isolation test (by ear): please run this
1. Start `audiosplitd`. Set the macOS output to something nobody is wearing (or leave it).
2. Tab A: a YouTube video → capture → **MacBook Pro Speakers**.
3. Tab B: a different video → capture → **oraimo BoomPop Lite**.
4. Check: A is only on the speakers, B is only on the oraimo, and neither tab plays from its old output.
5. Mute A in the popup: B keeps playing. Move B's volume: A is unchanged.
6. Turn the oraimo off: B shows *Device missing*, A is unaffected, and B doesn't jump to another device. Turn it on: B resumes.

Quick engine-only check without Chrome (audible, two different tones):
`node scripts/wire-test-client.mjs --a MacBook --b oraimo --volume 0.1`

## Mac apps (Spotify, Music, Safari, VLC, games…)

The **Mac Apps** page (and the menu-bar item *Capture Mac app*) captures any app's audio with a
Core Audio process tap (macOS 14.4+) and routes it like a Chrome tab. While captured, macOS mutes
the app's normal output; stopping the capture returns it. The first capture asks for
*System Audio Recording* permission. Because the app is ad-hoc signed, macOS may ask again after
every rebuild. Verified: `AudioSplit --app-tap-selftest <pid>` (launch via `open -a … --args`)
captured a 440 Hz afplay tone at the expected level (PASS).
