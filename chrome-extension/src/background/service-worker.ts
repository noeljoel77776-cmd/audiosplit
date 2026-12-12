// Service worker: user-gesture entry points (popup, keyboard shortcut), tab tracking,
// offscreen-document lifecycle, and the native-messaging handshake.

import {
  type BackgroundRequest, type OffscreenRequest, type Reply, type Session, type TabMeta, type UiState,
  NATIVE_HOST,
} from '../messaging/protocol';

const OFFSCREEN_URL = 'offscreen.html';
let creatingOffscreen: Promise<void> | null = null;

async function hasOffscreen(): Promise<boolean> {
  const contexts = await chrome.runtime.getContexts({
    contextTypes: [chrome.runtime.ContextType.OFFSCREEN_DOCUMENT],
    documentUrls: [chrome.runtime.getURL(OFFSCREEN_URL)],
  });
  return contexts.length > 0;
}

async function ensureOffscreen() {
  if (await hasOffscreen()) return;
  creatingOffscreen ??= chrome.offscreen.createDocument({
    url: OFFSCREEN_URL,
    reasons: [chrome.offscreen.Reason.USER_MEDIA],
    justification: 'Capture audio from tabs the user selected and stream it to the local AudioSplit app.',
  }).finally(() => { creatingOffscreen = null; });
  await creatingOffscreen;
}

async function toOffscreen<T = unknown>(msg: OffscreenRequest): Promise<Reply<T>> {
  await ensureOffscreen();
  return chrome.runtime.sendMessage(msg);
}

function metaOf(tab: chrome.tabs.Tab): TabMeta {
  return { tabId: tab.id!, title: tab.title ?? '', url: tab.url ?? '', favIconUrl: tab.favIconUrl };
}

// ---------- native messaging ----------

async function getSession(): Promise<Session> {
  let reply: any;
  try {
    reply = await chrome.runtime.sendNativeMessage(NATIVE_HOST, { type: 'getSession' });
  } catch (e) {
    throw new Error('AudioSplit native host is not installed. Run scripts/install-native-host.sh. '
      + `(${(e as Error).message})`);
  }
  if (!reply?.ok) throw new Error(reply?.message ?? 'AudioSplit engine is not running');
  if (typeof reply.port !== 'number' || typeof reply.token !== 'string' || !/^[0-9a-f]{64}$/.test(reply.token)) {
    throw new Error('Invalid session from native host');
  }
  return { port: reply.port, token: reply.token };
}

// ---------- capture control ----------

async function capturedTabIds(): Promise<Set<number>> {
  if (!(await hasOffscreen())) return new Set();
  const r = await toOffscreen<UiState>({ target: 'offscreen', type: 'getState' });
  return new Set(r.data?.captures.map((c) => c.tabId) ?? []);
}

/** Must follow a user gesture on that tab (popup click or the keyboard shortcut). */
async function captureTab(tabId: number, deviceUID?: string): Promise<Reply> {
  const tab = await chrome.tabs.get(tabId);
  if (!tab.url || /^(chrome|chrome-extension|devtools|edge|about):/.test(tab.url)) {
    return { ok: false, error: 'Chrome does not allow capturing this kind of page.' };
  }
  if ((await capturedTabIds()).has(tabId)) return { ok: false, error: 'This tab is already being captured.' };
  const existing = await chrome.tabCapture.getCapturedTabs();
  if (existing.some((c) => c.tabId === tabId && c.status === 'active')) {
    return { ok: false, error: 'Another extension or app is already capturing this tab.' };
  }
  await ensureOffscreen();
  let mediaStreamId: string;
  try {
    mediaStreamId = await chrome.tabCapture.getMediaStreamId({ targetTabId: tabId });
  } catch (e) {
    return { ok: false, error: `Chrome refused to capture this tab: ${(e as Error).message}. `
      + 'Open the tab and click the AudioSplit icon (or press ⌥⇧A) to grant access.' };
  }
  const reply = await toOffscreen({ target: 'offscreen', type: 'start', tabId, mediaStreamId, meta: metaOf(tab), deviceUID });
  updateBadge();
  return reply;
}

async function updateBadge() {
  const n = (await capturedTabIds()).size;
  await chrome.action.setBadgeText({ text: n ? String(n) : '' });
  await chrome.action.setBadgeBackgroundColor({ color: '#2f6fed' });
}

// ---------- tab tracking → engine (for the macOS dashboard) ----------

let tabsTimer: ReturnType<typeof setTimeout> | undefined;
function scheduleTabsSync() {
  clearTimeout(tabsTimer);
  tabsTimer = setTimeout(async () => {
    if (!(await hasOffscreen())) return;
    const tabs = await chrome.tabs.query({});
    await toOffscreen({
      target: 'offscreen', type: 'tabs',
      tabs: tabs.filter((t) => t.id !== undefined).map((t) => ({
        tabId: t.id, windowId: t.windowId, title: t.title ?? '', url: t.url ?? '',
        favIconUrl: t.favIconUrl, audible: !!t.audible, active: !!t.active,
      })),
    }).catch(() => {});
  }, 300);
}

chrome.tabs.onCreated.addListener(scheduleTabsSync);
chrome.tabs.onActivated.addListener(scheduleTabsSync);
chrome.tabs.onRemoved.addListener(async (tabId) => {
  scheduleTabsSync();
  if ((await capturedTabIds()).has(tabId)) await toOffscreen({ target: 'offscreen', type: 'stop', tabId });
  updateBadge();
});
chrome.tabs.onUpdated.addListener(async (tabId, change, tab) => {
  if (change.title !== undefined || change.url !== undefined || change.audible !== undefined || change.favIconUrl) {
    scheduleTabsSync();
    if ((change.title || change.url) && (await capturedTabIds()).has(tabId)) {
      // Capture survives in-tab navigation; keep the engine's metadata current.
      toOffscreen({ target: 'offscreen', type: 'tabMeta', meta: metaOf(tab) }).catch(() => {});
    }
  }
});

chrome.commands.onCommand.addListener(async (command, tab) => {
  if (command !== 'toggle-capture' || tab?.id === undefined) return;
  if ((await capturedTabIds()).has(tab.id)) {
    await toOffscreen({ target: 'offscreen', type: 'stop', tabId: tab.id });
  } else {
    const r = await captureTab(tab.id);
    if (!r.ok) console.warn('[AudioSplit]', r.error);
  }
  updateBadge();
});

// Bring the control channel up when Chrome starts so the dashboard sees tabs/devices.
chrome.runtime.onStartup.addListener(() => { ensureOffscreen().then(scheduleTabsSync); });
chrome.runtime.onInstalled.addListener(() => { ensureOffscreen().then(scheduleTabsSync); });

// ---------- message router ----------

chrome.runtime.onMessage.addListener((msg: BackgroundRequest, sender, sendResponse) => {
  if (msg?.target !== 'background' || sender.id !== chrome.runtime.id) return false;
  (async (): Promise<Reply> => {
    switch (msg.type) {
      case 'captureTab': return captureTab(msg.tabId, msg.deviceUID);
      case 'stopTab': {
        const r = await toOffscreen({ target: 'offscreen', type: 'stop', tabId: msg.tabId });
        updateBadge();
        return r;
      }
      case 'getState': {
        const r = await toOffscreen<UiState>({ target: 'offscreen', type: 'getState' });
        scheduleTabsSync();
        return r;
      }
      case 'getSession':
        return { ok: true, data: await getSession() };
      case 'control':
        return toOffscreen(msg.request);
      case 'captureEnded':
        updateBadge();
        return { ok: true };
      case 'focusTab': {
        const tab = await chrome.tabs.update(msg.tabId, { active: true });
        if (tab?.windowId !== undefined) await chrome.windows.update(tab.windowId, { focused: true });
        return { ok: true };
      }
    }
  })().then(sendResponse, (e) => sendResponse({ ok: false, error: String(e?.message ?? e) }));
  return true;
});
