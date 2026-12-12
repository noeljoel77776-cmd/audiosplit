// AudioWorklet that taps a captured tab and emits ready-to-send wire packets.
// Runs on Chrome's audio rendering thread; builds the 16-byte header + interleaved Float32
// so the main thread only forwards ArrayBuffers (transferred, zero-copy).

declare const sampleRate: number;
declare function registerProcessor(name: string, ctor: unknown): void;
declare class AudioWorkletProcessor {
  readonly port: MessagePort;
  constructor(options?: unknown);
}

const MAGIC = 0x31505341;
const HEADER = 16;
const CHANNELS = 2;

class PcmTap extends AudioWorkletProcessor {
  private readonly chunk: number;
  private packet!: ArrayBuffer;
  private pcm!: Float32Array;
  private filled = 0;
  private seq = 0;

  constructor(options: { processorOptions?: { chunkFrames?: number } }) {
    super();
    this.chunk = options.processorOptions?.chunkFrames ?? Math.round(sampleRate / 100); // 10 ms
    this.fresh();
  }

  private fresh() {
    this.packet = new ArrayBuffer(HEADER + this.chunk * CHANNELS * 4);
    this.pcm = new Float32Array(this.packet, HEADER);
    this.filled = 0;
  }

  process(inputs: Float32Array[][]): boolean {
    const input = inputs[0];
    const frames = input?.[0]?.length ?? 128;
    const left = input?.[0];
    const right = input?.[1] ?? left; // mono tabs → duplicate
    for (let i = 0; i < frames; i++) {
      // A disconnected/silent input still produces frames so the engine clock stays steady.
      const o = this.filled * CHANNELS;
      this.pcm[o] = left ? left[i] : 0;
      this.pcm[o + 1] = right ? right[i] : 0;
      if (++this.filled === this.chunk) this.flush();
    }
    return true;
  }

  private flush() {
    const v = new DataView(this.packet, 0, HEADER);
    v.setUint32(0, MAGIC, true);
    v.setUint32(4, this.seq >>> 0, true);
    v.setUint32(8, this.chunk, true);
    v.setUint16(12, CHANNELS, true);
    v.setUint16(14, 0, true);
    this.seq = (this.seq + 1) >>> 0;
    this.port.postMessage(this.packet, [this.packet]);
    this.fresh();
  }
}

registerProcessor('audiosplit-pcm-tap', PcmTap);
