#!/usr/bin/env node
// Wire-level end-to-end test client for the AudioSplit engine.
//
// Speaks the exact protocol the Chrome extension's offscreen document uses (token subprotocol,
// stream hello, 10 ms binary Float32 packets) and streams two DIFFERENT synthetic signals to two
// different output devices, then reports what the engine says it is doing.
//
// This exercises transport → buffering → routing → Core Audio on real devices. It does NOT
// exercise Chrome tab capture; that requires the extension (see README "Isolation test").
//
//   node scripts/wire-test-client.mjs --a "MacBook" --b "oraimo" [--seconds 10] [--volume 0.15]
//
// Stream A: 440 Hz tone, steady.   Stream B: 880 Hz beeps, 4 per second.
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';

const args = Object.fromEntries(process.argv.slice(2).reduce((acc, v, i, a) =>
  (v.startsWith('--') ? [...acc, [v.slice(2), a[i + 1]]] : acc), []));
const seconds = +(args.seconds ?? 10);
const volume = +(args.volume ?? 0.15);
const rateA = 48000, rateB = 44100;

const session = JSON.parse(readFileSync(`${homedir()}/Library/Application Support/AudioSplit/session.json`, 'utf8'));
const url = `ws://127.0.0.1:${session.port}/`;
const protocols = ['audiosplit.v1', `tk.${session.token}`];

function open() {
  return new Promise((res, rej) => {
    const ws = new WebSocket(url, protocols);
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => res(ws);
    ws.onerror = (e) => rej(new Error('connect failed: ' + (e.message ?? e.type)));
  });
}

const control = await open();
let state = null;
let stateAt = 0;
let controlClosed = false;
control.onmessage = (ev) => { const m = JSON.parse(ev.data); if (m.type === 'state') { state = m; stateAt = Date.now(); } else console.log('engine:', m); };
control.onclose = () => { controlClosed = true; console.log('!! control connection closed by engine'); };
const fresh = () => !controlClosed && Date.now() - stateAt < 1000;
control.send(JSON.stringify({ type: 'hello', role: 'control', version: 1 }));
while (!state) await new Promise((r) => setTimeout(r, 20));

const pick = (needle) => state.devices.find((d) => d.name.toLowerCase().includes(String(needle).toLowerCase()));
const devA = pick(args.a ?? 'MacBook'), devB = pick(args.b ?? 'oraimo');
if (!devA || !devB) { console.error('devices:', state.devices.map((d) => d.name)); throw new Error('device not found'); }
console.log(`A (440 Hz tone)  → ${devA.name} [id ${devA.id}]`);
console.log(`B (880 Hz beeps) → ${devB.name} [id ${devB.id}]`);

function makeStream(id, tabId, rate, deviceUID, gen) {
  return open().then((ws) => {
    ws.send(JSON.stringify({ type: 'hello', role: 'stream', version: 1, streamId: id, tabId, title: `wire-test ${id}`,
      url: 'about:wire-test', sampleRate: rate, channels: 2, format: 'f32le-interleaved', deviceUID }));
    const chunk = rate / 100;
    let seq = 0, t = 0;
    const start = performance.now();
    const timer = setInterval(() => {
      const due = Math.floor(((performance.now() - start) / 1000) * rate / chunk) + 3; // stay 30 ms ahead
      while (seq < due) {
        const buf = new ArrayBuffer(16 + chunk * 8);
        const v = new DataView(buf);
        v.setUint32(0, 0x31505341, true); v.setUint32(4, seq++, true); v.setUint32(8, chunk, true); v.setUint16(12, 2, true);
        const pcm = new Float32Array(buf, 16);
        for (let i = 0; i < chunk; i++, t++) { const s = gen(t / rate) * volume; pcm[2 * i] = s; pcm[2 * i + 1] = s; }
        ws.send(buf);
      }
    }, 5);
    return { ws, stop: () => { clearInterval(timer); ws.close(); } };
  });
}

const a = await makeStream('wireA', 9001, rateA, devA.uid, (t) => Math.sin(2 * Math.PI * 440 * t));
const b = await makeStream('wireB', 9002, rateB, devB.uid, (t) => ((t * 4) % 1 < 0.12 ? Math.sin(2 * Math.PI * 880 * t) : 0));

const report = () => {
  for (const s of state.streams.filter((x) => x.streamId.startsWith('wire'))) {
    console.log(`  ${s.streamId}: ${s.state.padEnd(8)} → ${s.deviceName} (bound id ${s.boundDeviceID})  in ${s.receivedFrames}  out ${s.renderedFrames}  buf ${s.bufferedMs.toFixed(1)} ms  underruns ${s.underruns}  dropped ${s.droppedFrames}  vol ${(s.volume * 100) | 0}%${s.muted ? ' MUTED' : ''}  peak ${s.level.toFixed(3)}`);
  }
};

const steps = [
  [2, () => console.log('t=2s  both playing:')],
  [Math.max(3, seconds * 0.4), () => { console.log('mute A'); control.send(JSON.stringify({ type: 'setMute', streamId: 'wireA', muted: true })); }],
  [Math.max(4, seconds * 0.6), () => { console.log('unmute A, B volume → 30%'); control.send(JSON.stringify({ type: 'setMute', streamId: 'wireA', muted: false })); control.send(JSON.stringify({ type: 'setVolume', streamId: 'wireB', volume: 0.3 })); }],
];
const t0 = Date.now();
const iv = setInterval(() => {
  const el = (Date.now() - t0) / 1000;
  while (steps.length && el >= steps[0][0]) { steps.shift()[1](); }
  console.log(`t=${el.toFixed(1)}s${fresh() ? '' : '  !! STALE engine state'}`); report();
}, 1000);

// Track that mute/volume commands actually took effect (read back from engine state).
const seen = { muteA: false, volB: false };
const watch = setInterval(() => {
  const A = state.streams.find((x) => x.streamId === 'wireA'), B = state.streams.find((x) => x.streamId === 'wireB');
  if (A?.muted) seen.muteA = true;
  if (B && Math.abs(B.volume - 0.3) < 0.01) seen.volB = true;
}, 50);
await new Promise((r) => setTimeout(r, seconds * 1000));
clearInterval(iv); clearInterval(watch);
const wasFresh = fresh();
const final = state.streams.filter((x) => x.streamId.startsWith('wire'));
a.stop(); b.stop(); control.close();

const ok = wasFresh && seen.muteA && seen.volB && final.length === 2
  && final.every((s) => s.state === 'playing' && s.renderedFrames > 0)
  && final.find((s) => s.streamId === 'wireA').boundDeviceID === devA.id
  && final.find((s) => s.streamId === 'wireB').boundDeviceID === devB.id;
console.log(`fresh state: ${wasFresh}, mute A observed: ${seen.muteA}, B volume 30% observed: ${seen.volB}`);
console.log(ok ? 'RESULT: PASS (engine-side routing verified; listen to confirm physically)' : 'RESULT: FAIL');
process.exit(ok ? 0 : 1);
