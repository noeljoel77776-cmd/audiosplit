// Shared types: extension-internal messages and the engine wire protocol (v1).
// Keep in sync with macOS/Sources/AudioSplitCore/IPC/WireProtocol.swift.

export const NATIVE_HOST = 'com.audiosplit.engine';
export const WIRE_VERSION = 1;
export const SUBPROTOCOL = 'audiosplit.v1';
export const FRAME_MAGIC = 0x31505341; // "ASP1" little-endian
export const HEADER_BYTES = 16;

export interface Session { port: number; token: string }

export interface TabMeta { tabId: number; title: string; url: string; favIconUrl?: string }

export interface DeviceInfo {
  id: number; uid: string; name: string; manufacturer: string; transport: string;
  outputChannels: number; sampleRate: number; isDefaultOutput: boolean; isAggregate: boolean;
  latencyFrames: number;
}

export type StreamStateName = 'unassigned' | 'playing' | 'deviceMissing' | 'error';

export interface StreamStatus {
  streamId: string;
  meta: TabMeta;
  sampleRate: number; channels: number;
  deviceUID?: string; deviceName?: string;
  state: StreamStateName; message?: string;
  volume: number; muted: boolean; level: number;
  bufferedMs: number; underruns: number; overflows: number;
  receivedFrames: number; droppedFrames: number; renderedFrames: number;
  sharedDevice: boolean;
}

export interface EngineState {
  type: 'state'; engineVersion: string; devices: DeviceInfo[]; streams: StreamStatus[]; latencyMs: number;
}

/** Local capture as seen by the offscreen document. */
export interface CaptureInfo {
  tabId: number; streamId: string; meta: TabMeta; sampleRate: number;
  socket: 'connecting' | 'open' | 'closed'; packetsSent: number; packetsDropped: number; startedAt: number;
}

export interface UiState {
  engineConnected: boolean;
  engineError?: string;
  devices: DeviceInfo[];
  streams: StreamStatus[];
  captures: CaptureInfo[];
}

/** Popup/background → offscreen requests. */
export type OffscreenRequest =
  | { target: 'offscreen'; type: 'start'; tabId: number; mediaStreamId: string; meta: TabMeta; deviceUID?: string }
  | { target: 'offscreen'; type: 'stop'; tabId: number }
  | { target: 'offscreen'; type: 'getState' }
  | { target: 'offscreen'; type: 'route'; streamId: string; deviceUID: string | null }
  | { target: 'offscreen'; type: 'setVolume'; streamId: string; volume: number }
  | { target: 'offscreen'; type: 'setMute'; streamId: string; muted: boolean }
  | { target: 'offscreen'; type: 'tabs'; tabs: unknown[] }
  | { target: 'offscreen'; type: 'tabMeta'; meta: TabMeta };

/** Popup / offscreen → background requests. */
export type BackgroundRequest =
  | { target: 'background'; type: 'captureTab'; tabId: number; deviceUID?: string }
  | { target: 'background'; type: 'stopTab'; tabId: number }
  | { target: 'background'; type: 'getState' }
  | { target: 'background'; type: 'getSession' }
  | { target: 'background'; type: 'control'; request: OffscreenRequest }
  | { target: 'background'; type: 'captureEnded'; tabId: number }
  | { target: 'background'; type: 'focusTab'; tabId: number };

export interface Reply<T = unknown> { ok: boolean; error?: string; data?: T }
