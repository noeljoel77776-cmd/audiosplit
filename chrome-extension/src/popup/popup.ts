import type { BackgroundRequest, DeviceInfo, OffscreenRequest, Reply, StreamStatus, UiState } from '../messaging/protocol';

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const send = <T>(msg: BackgroundRequest) => chrome.runtime.sendMessage(msg) as Promise<Reply<T>>;
const control = (request: OffscreenRequest) => send({ target: 'background', type: 'control', request });

let activeTab: chrome.tabs.Tab | undefined;
let state: UiState | undefined;
const LAST_DEVICE_KEY = 'audiosplit:lastDevice';

function showError(msg?: string) {
  const el = $('error');
  el.hidden = !msg;
  el.textContent = msg ?? '';
}

function deviceLabel(d: DeviceInfo) {
  const kind = d.isAggregate ? 'Multi-Output' : d.transport === 'builtIn' ? 'Built-in'
    : d.transport.startsWith('bluetooth') ? 'Bluetooth' : d.transport.toUpperCase();
  return `${d.name} · ${kind}`;
}

function fillDevices(select: HTMLSelectElement, devices: DeviceInfo[], selected?: string, allowNone = true) {
  const key = devices.map((d) => d.uid).join('|') + '#' + (selected ?? '');
  if (select.dataset.key === key) return;
  select.dataset.key = key;
  select.replaceChildren();
  if (allowNone) select.add(new Option('— Not routed (silent) —', ''));
  for (const d of devices) select.add(new Option(deviceLabel(d), d.uid));
  if (selected && !devices.some((d) => d.uid === selected)) select.add(new Option('Disconnected device', selected));
  select.value = selected ?? '';
}

function renderCurrent() {
  const captured = state?.captures.find((c) => c.tabId === activeTab?.id);
  $('curTitle').textContent = activeTab?.title ?? '—';
  ($('curIcon') as HTMLImageElement).src = activeTab?.favIconUrl ?? '';
  const sel = $<HTMLSelectElement>('curDevice');
  if (!sel.matches(':focus')) {
    let pref: string | undefined;
    try { pref = localStorage.getItem(LAST_DEVICE_KEY) ?? undefined; } catch { /* ignore */ }
    fillDevices(sel, state?.devices ?? [], sel.value || pref);
  }
  sel.disabled = !!captured;
  const btn = $<HTMLButtonElement>('curCapture');
  btn.textContent = captured ? 'Stop' : 'Capture';
  btn.classList.toggle('primary', !captured);
  btn.disabled = !state?.engineConnected && !captured;
}

function renderStreams() {
  const list = $('streams');
  const streams = state?.streams ?? [];
  const captures = state?.captures ?? [];
  $('count').textContent = captures.length ? `(${captures.length})` : '';
  $('empty').hidden = captures.length > 0;
  const seen = new Set<string>();

  for (const cap of captures) {
    const s: StreamStatus | undefined = streams.find((x) => x.streamId === cap.streamId);
    seen.add(cap.streamId);
    let el = list.querySelector<HTMLElement>(`[data-id="${cap.streamId}"]`);
    if (!el) {
      el = ($('streamTpl') as HTMLTemplateElement).content.firstElementChild!.cloneNode(true) as HTMLElement;
      el.dataset.id = cap.streamId;
      const id = cap.streamId;
      el.querySelector<HTMLSelectElement>('.device')!.onchange = (e) =>
        control({ target: 'offscreen', type: 'route', streamId: id, deviceUID: (e.target as HTMLSelectElement).value || null })
          .then((r) => showError(r.ok ? undefined : r.error));
      el.querySelector<HTMLInputElement>('.volume')!.oninput = (e) =>
        control({ target: 'offscreen', type: 'setVolume', streamId: id, volume: +(e.target as HTMLInputElement).value / 100 });
      el.querySelector<HTMLButtonElement>('.mute')!.onclick = () => {
        const muted = !(state?.streams.find((x) => x.streamId === id)?.muted);
        control({ target: 'offscreen', type: 'setMute', streamId: id, muted });
      };
      el.querySelector<HTMLButtonElement>('.stop')!.onclick = () =>
        send({ target: 'background', type: 'stopTab', tabId: cap.tabId }).then(refresh);
      list.appendChild(el);
    }
    el.querySelector<HTMLImageElement>('.icon')!.src = cap.meta.favIconUrl ?? '';
    el.querySelector('.title')!.textContent = cap.meta.title || cap.meta.url;
    const stateEl = el.querySelector<HTMLElement>('.state')!;
    const st = s?.state ?? (cap.socket === 'open' ? 'unassigned' : 'connecting');
    stateEl.className = `state ${st}`;
    stateEl.textContent = { playing: 'Playing', unassigned: 'Not routed', deviceMissing: 'Device missing',
      error: 'Error', connecting: 'Connecting…' }[st] ?? st;
    const sel = el.querySelector<HTMLSelectElement>('.device')!;
    if (!sel.matches(':focus')) fillDevices(sel, state?.devices ?? [], s?.deviceUID);
    const vol = el.querySelector<HTMLInputElement>('.volume')!;
    if (s && !vol.matches(':active')) vol.value = String(Math.round(s.volume * 100));
    el.querySelector('.vol')!.textContent = `${vol.value}%`;
    const mute = el.querySelector<HTMLButtonElement>('.mute')!;
    mute.classList.toggle('on', !!s?.muted);
    mute.textContent = s?.muted ? 'Muted' : 'Mute';
    const level = s ? Math.min(1, Math.sqrt(s.level)) : 0; // sqrt ≈ perceptual
    el.querySelector<HTMLElement>('.fill')!.style.width = `${(level * 100).toFixed(1)}%`;
    const notes = [s?.message, s?.sharedDevice ? 'Shares its device with another tab (mixed).' : undefined,
      s && s.underruns > 0 ? `${s.underruns} buffer underruns` : undefined].filter(Boolean);
    el.querySelector('.note')!.textContent = notes.join(' · ');
  }
  for (const el of [...list.children] as HTMLElement[]) if (!seen.has(el.dataset.id!)) el.remove();
}

async function refresh() {
  const r = await send<UiState>({ target: 'background', type: 'getState' }).catch((e) => ({ ok: false, error: String(e) }) as Reply<UiState>);
  if (r.ok && r.data) state = r.data;
  const status = $('status');
  const ok = !!state?.engineConnected;
  status.className = `status ${ok ? 'ok' : 'bad'}`;
  $('statusText').textContent = ok ? `Engine · ${state!.devices.length} outputs` : 'Engine offline';
  if (!ok && state?.engineError) showError(state.engineError);
  else if (ok && $('error').textContent === state?.engineError) showError();
  renderCurrent();
  renderStreams();
}

$('curCapture').onclick = async () => {
  if (activeTab?.id === undefined) return;
  showError();
  const captured = state?.captures.some((c) => c.tabId === activeTab!.id);
  const deviceUID = $<HTMLSelectElement>('curDevice').value || undefined;
  if (deviceUID) try { localStorage.setItem(LAST_DEVICE_KEY, deviceUID); } catch { /* ignore */ }
  const r = captured
    ? await send({ target: 'background', type: 'stopTab', tabId: activeTab.id })
    : await send({ target: 'background', type: 'captureTab', tabId: activeTab.id, deviceUID });
  if (!r.ok) showError(r.error);
  refresh();
};

(async () => {
  [activeTab] = await chrome.tabs.query({ active: true, currentWindow: true });
  await refresh();
  setInterval(refresh, 150);
})();
