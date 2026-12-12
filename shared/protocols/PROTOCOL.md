# AudioSplit wire protocol v1

Source of truth: `macOS/Sources/AudioSplitCore/IPC/WireProtocol.swift` and
`chrome-extension/src/messaging/protocol.ts`.

## 1. Handshake (native messaging)
Host name `com.audiosplit.engine`, stdio, 4-byte native-endian length + UTF-8 JSON.

| Request | Response |
|---|---|
| `{"type":"getSession"}` | `{"type":"session","ok":true,"port":64093,"token":"<64 hex>","version":1,"pid":123}` or `{"ok":false,"error":"engine_not_running","message":"…"}` |
| `{"type":"ping"}` | `{"type":"pong","ok":true}` |

## 2. Connection
`ws://127.0.0.1:<port>/` with subprotocols `["audiosplit.v1", "tk.<token>"]`.
The server accepts with `audiosplit.v1`. Any of these is rejected: a missing or invalid token, or an `Origin` that isn't `chrome-extension://…`.
The first message must be a text `hello` within 5 s.

## 3. Control connection (`role: "control"`)
Client → engine:
```json
{"type":"hello","role":"control","version":1}
{"type":"tabs","tabs":[{"tabId":1,"windowId":1,"title":"…","url":"…","favIconUrl":"…","audible":true,"active":false}]}
{"type":"route","streamId":"tab1-xyz","deviceUID":"BuiltInSpeakerDevice"}   // null = detach (silent)
{"type":"setVolume","streamId":"tab1-xyz","volume":0.5}                      // 0…1
{"type":"setMute","streamId":"tab1-xyz","muted":true}
{"type":"streamMeta","streamId":"tab1-xyz","title":"…","url":"…","favIconUrl":"…"}
{"type":"ping"}
```
Engine → client: `state` right after hello and on every change (10 Hz while streams exist, for meters):
```json
{"type":"state","engineVersion":"0.1.0","latencyMs":60,
 "devices":[{"id":75,"uid":"BuiltInSpeakerDevice","name":"MacBook Pro Speakers","manufacturer":"Apple Inc.",
             "transport":"builtIn","outputChannels":2,"sampleRate":48000,"isDefaultOutput":false,"isAggregate":false,"latencyFrames":…}],
 "streams":[{"streamId":"tab1-xyz","meta":{"tabId":1,"title":"…","url":"…"},"sampleRate":48000,"channels":2,
             "deviceUID":"…","deviceName":"…","state":"playing","message":null,"volume":1,"muted":false,"level":0.42,
             "bufferedMs":64.1,"underruns":0,"overflows":0,"receivedFrames":…,"droppedFrames":0,"renderedFrames":…,
             "sharedDevice":false,"boundDeviceID":75}],
 "tabs":[…]}
```
Other engine messages: `{"type":"stopCapture","streamId":"…"}` (the dashboard asked to stop), `{"type":"error","code":"…","message":"…"}`, `{"type":"pong"}`.

Stream `state`: `unassigned` (received, silent) · `playing` · `deviceMissing` (silent, auto-resumes) · `error`.

## 4. Stream connection (`role: "stream"`, one per tab)
```json
{"type":"hello","role":"stream","version":1,"streamId":"tab12-abc","tabId":12,"title":"…","url":"…",
 "favIconUrl":"…","sampleRate":48000,"channels":2,"format":"f32le-interleaved","deviceUID":"…|null"}
```
`streamId` matches `[A-Za-z0-9_-]{1,64}`. A new connection with an existing `streamId` replaces the old one (reconnect).
`sampleRate` 8000–192000, `channels` 1–8.

Then **binary** packets, little-endian:

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | magic `0x31505341` ("ASP1") |
| 4 | u32 | sequence (wraps; gaps = lost packets) |
| 8 | u32 | frames (1–8192) |
| 12 | u16 | channels (must equal hello) |
| 14 | u16 | flags (0) |
| 16 | f32 × frames × channels | interleaved PCM, −1…1 |

Packet length must equal `16 + frames·channels·4`, otherwise the packet is rejected with an `error`. The extension sends 10 ms packets
(480 frames @ 48 kHz). If its socket backs up past 512 KB it drops packets rather than adding latency.
