// Offscreen document: owns every tab capture (MediaStream → AudioWorklet → WebSocket) and the
// control connection to the AudioSplit engine. Offscreen documents only get chrome.runtime, so
// native messaging (session lookup) goes through the service worker.

import {
  type BackgroundRequest, type CaptureInfo, type DeviceInfo, type EngineState, type OffscreenRequest,
  type Reply, type Session, type StreamStatus, type TabMeta, type UiState, SUBPROTOCOL, WIRE_VERSION,
} from '../messaging/protocol';

const MAX_BUFFERED_BYTES = 512 * 1024; // ~0.7 s of stereo f32 @ 48 kHz; beyond this we drop

interface Capture {
  info: CaptureInfo;
  media: MediaStream;
  ctx: AudioContext;
  node: AudioWorkletNode;
  ws: WebSocket | null;
  deviceUID?: string; // last known route, re-sent on reconnect
  stopped: boolean;
  reconnectTimer?: number;
}

const captures = new Map<number, Capture>();
let session: Session | null = null;
let control: WebSocket | null = null;
let controlRetry = 0;
let controlTimer: number | undefined;
let engineConnected = false;
let engineError: string | undefined;
let engineDevices: DeviceInfo[] = [];
let engineStreams: StreamStatus[] = [];
let lastTabs: unknown[] = [];

const toBackground = (msg: BackgroundRequest) => chrome.runtime.sendMessage(msg) as Promise<Reply<any>>;

// ---------- engine session / control channel ----------

async function fetchSession(): Promise<Session> {
  const reply = await toBackground({ target: 'background', type: 'getSession' });
  if (!reply?.ok || !reply.data) throw new Error(reply?.error ?? 'AudioSplit engine unavailable');
  return reply.data as Session;
}

function openSocket(s: Session): WebSocket {
  // Token travels as a subprotocol (browsers cannot set custom WS headers); loopback only.
  const ws = new WebSocket(`ws://127.0.0.1:${s.port}/`, [SUBPROTOCOL, `tk.${s.token}`]);
  ws.binaryType = 'arraybuffer';
  return ws;
}

async function connectControl() {
  clearTimeout(controlTimer);
  if (control && control.readyState <= WebSocket.OPEN) return;
  try {
    session = await fetchSession();
  } catch (e) {
    engineConnected = false;
    engineError = String((e as Error).message ?? e);
    scheduleControlReconnect();
    return;
  }
  const ws = openSocket(session);
  control = ws;
  ws.onopen = () => {
    controlRetry = 0;
    engineConnected = true;
    engineError = undefined;
    ws.send(JSON.stringify({ type: 'hello', role: 'control', version: WIRE_VERSION }));
    if (lastTabs.length) ws.send(JSON.stringify({ type: 'tabs', tabs: lastTabs }));
    // Engine restarted? Re-attach any captures whose stream socket died.
    for (const c of captures.values()) if (!c.ws || c.ws.readyState > WebSocket.OPEN) connectStream(c);
  };
  ws.onmessage = (ev) => {
    if (typeof ev.data !== 'string') return;
    let msg: any;
    try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg?.type === 'state') {
      const st = msg as EngineState;
      engineDevices = st.devices;
      engineStreams = st.streams;
      for (const s of st.streams) {
        const c = [...captures.values()].find((x) => x.info.streamId === s.streamId);
        if (c) c.deviceUID = s.deviceUID ?? undefined;
      }
    } else if (msg?.type === 'stopCapture' && typeof msg.streamId === 'string') {
      const c = [...captures.values()].find((x) => x.info.streamId === msg.streamId);
      if (c) stopCapture(c.info.tabId, 'stopped from AudioSplit app');
    } else if (msg?.type === 'focusTab' && Number.isInteger(msg.tabId)) {
      toBackground({ target: 'background', type: 'focusTab', tabId: msg.tabId }).catch(() => {});
    } else if (msg?.type === 'error') {
      console.warn('[AudioSplit] engine error', msg.code, msg.message);
      engineError = msg.message;
    }
  };
  ws.onclose = () => {
    if (control === ws) control = null;
    engineConnected = false;
    engineStreams = [];
    scheduleControlReconnect();
  };
  ws.onerror = () => { engineError = 'Cannot reach the AudioSplit engine'; };
}

function scheduleControlReconnect() {
  clearTimeout(controlTimer);
  const delay = Math.min(10_000, 500 * 2 ** controlRetry++);
  controlTimer = setTimeout(connectControl, delay) as unknown as number;
}

function sendControl(obj: object): boolean {
  if (control?.readyState !== WebSocket.OPEN) return false;
  control.send(JSON.stringify(obj));
  return true;
}

// ---------- captures ----------

function newStreamId(tabId: number) {
  const rnd = crypto.getRandomValues(new Uint32Array(2));
  return `tab${tabId}-${rnd[0].toString(36)}${rnd[1].toString(36)}`;
}

async function startCapture(tabId: number, mediaStreamId: string, meta: TabMeta, deviceUID?: string): Promise<CaptureInfo> {
  if (captures.has(tabId)) throw new Error('This tab is already being captured');

  // Tab audio only — never the microphone, never the whole desktop.
  const media = await navigator.mediaDevices.getUserMedia({
    audio: { mandatory: { chromeMediaSource: 'tab', chromeMediaSourceId: mediaStreamId } } as any,
    video: false,
  });

  // sinkId 'none': the graph runs without opening any output device. Chrome already silences
  // the tab locally while it is captured, so the tab is only ever heard through AudioSplit.
  let ctx: AudioContext;
  try {
    ctx = new AudioContext({ latencyHint: 'interactive', sinkId: { type: 'none' } } as AudioContextOptions);
  } catch {
    ctx = new AudioContext({ latencyHint: 'interactive' });
  }
  await ctx.audioWorklet.addModule(chrome.runtime.getURL('pcm-worklet.js'));
  const source = ctx.createMediaStreamSource(media);
  const node = new AudioWorkletNode(ctx, 'audiosplit-pcm-tap', {
    numberOfInputs: 1, numberOfOutputs: 1, outputChannelCount: [1], channelCount: 2,
    channelCountMode: 'explicit', processorOptions: { chunkFrames: Math.round(ctx.sampleRate / 100) },
  });
  source.connect(node);
  const sink = ctx.createGain();
  sink.gain.value = 0; // keeps the worklet pulled; outputs silence (and nothing at all with sinkId none)
  node.connect(sink).connect(ctx.destination);
  if (ctx.state !== 'running') await ctx.resume();

  const info: CaptureInfo = {
    tabId, streamId: newStreamId(tabId), meta, sampleRate: ctx.sampleRate,
    socket: 'connecting', packetsSent: 0, packetsDropped: 0, startedAt: Date.now(),
  };
  const capture: Capture = { info, media, ctx, node, ws: null, deviceUID, stopped: false };
  captures.set(tabId, capture);

  node.port.onmessage = (ev: MessageEvent<ArrayBuffer>) => {
    const ws = capture.ws;
    if (ws?.readyState === WebSocket.OPEN && ws.bufferedAmount < MAX_BUFFERED_BYTES) {
      ws.send(ev.data);
      info.packetsSent++;
    } else {
      info.packetsDropped++;
    }
  };

  // Tab closed, or Chrome ended the capture (e.g. extension reload).
  for (const track of media.getAudioTracks()) {
    track.onended = () => stopCapture(tabId, 'capture ended by Chrome');
  }

  await connectControl();
  connectStream(capture);
  return info;
}

async function connectStream(c: Capture) {
  if (c.stopped) return;
  clearTimeout(c.reconnectTimer);
  try {
    if (!session) session = await fetchSession();
  } catch (e) {
    c.info.socket = 'closed';
    c.reconnectTimer = setTimeout(() => connectStream(c), 2000) as unknown as number;
    return;
  }
  const ws = openSocket(session);
  c.ws = ws;
  c.info.socket = 'connecting';
  ws.onopen = () => {
    c.info.socket = 'open';
    ws.send(JSON.stringify({
      type: 'hello', role: 'stream', version: WIRE_VERSION,
      streamId: c.info.streamId, tabId: c.info.tabId,
      title: c.info.meta.title, url: c.info.meta.url, favIconUrl: c.info.meta.favIconUrl,
      sampleRate: c.ctx.sampleRate, channels: 2, format: 'f32le-interleaved',
      deviceUID: c.deviceUID ?? null,
    }));
  };
  ws.onclose = () => {
    if (c.ws !== ws) return;
    c.info.socket = 'closed';
    c.ws = null;
    if (!c.stopped) {
      session = null; // engine may have restarted with a new port/token
      c.reconnectTimer = setTimeout(() => connectStream(c), 1500) as unknown as number;
    }
  };
  ws.onmessage = (ev) => {
    if (typeof ev.data === 'string') {
      try {
        const m = JSON.parse(ev.data);
        if (m?.type === 'error') console.warn('[AudioSplit] stream error', m.code, m.message);
      } catch { /* ignore */ }
    }
  };
}

function stopCapture(tabId: number, reason = 'stopped') {
  const c = captures.get(tabId);
  if (!c) return;
  c.stopped = true;
  clearTimeout(c.reconnectTimer);
  captures.delete(tabId);
  try { c.ws?.close(1000, reason); } catch { /* ignore */ }
  c.media.getTracks().forEach((t) => t.stop()); // releases the tab: its audio plays normally again
  c.node.port.onmessage = null;
  c.ctx.close().catch(() => {});
  toBackground({ target: 'background', type: 'captureEnded', tabId }).catch(() => {});
}

function uiState(): UiState {
  return {
    engineConnected, engineError, devices: engineDevices, streams: engineStreams,
    captures: [...captures.values()].map((c) => c.info),
  };
}

// ---------- message handling ----------

async function handle(msg: OffscreenRequest): Promise<Reply> {
  switch (msg.type) {
    case 'start':
      return { ok: true, data: await startCapture(msg.tabId, msg.mediaStreamId, msg.meta, msg.deviceUID) };
    case 'stop':
      stopCapture(msg.tabId);
      return { ok: true };
    case 'getState':
      if (!control) connectControl();
      return { ok: true, data: uiState() };
    case 'route': {
      const c = [...captures.values()].find((x) => x.info.streamId === msg.streamId);
      if (c) c.deviceUID = msg.deviceUID ?? undefined;
      return sendControl({ type: 'route', streamId: msg.streamId, deviceUID: msg.deviceUID })
        ? { ok: true } : { ok: false, error: 'Engine not connected' };
    }
    case 'setVolume':
      return sendControl({ type: 'setVolume', streamId: msg.streamId, volume: Math.min(1, Math.max(0, msg.volume)) })
        ? { ok: true } : { ok: false, error: 'Engine not connected' };
    case 'setMute':
      return sendControl({ type: 'setMute', streamId: msg.streamId, muted: !!msg.muted })
        ? { ok: true } : { ok: false, error: 'Engine not connected' };
    case 'tabs':
      lastTabs = msg.tabs;
      sendControl({ type: 'tabs', tabs: msg.tabs });
      return { ok: true };
    case 'tabMeta': {
      const c = captures.get(msg.meta.tabId);
      if (c) {
        c.info.meta = msg.meta;
        sendControl({ type: 'streamMeta', streamId: c.info.streamId, title: msg.meta.title, url: msg.meta.url,
                      favIconUrl: msg.meta.favIconUrl });
      }
      return { ok: true };
    }
  }
}

chrome.runtime.onMessage.addListener((msg: OffscreenRequest, _sender, sendResponse) => {
  if (msg?.target !== 'offscreen') return false;
  handle(msg).then(sendResponse, (e) => sendResponse({ ok: false, error: String(e?.message ?? e) }));
  return true;
});

connectControl();
