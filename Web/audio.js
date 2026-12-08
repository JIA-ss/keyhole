// Optional protocol-v1 extension: 24 kHz mono little-endian PCM16, never a video ACK.
const RATE = 24000;
const LEAD = 0.025;
const MAX_QUEUED = 0.2;

export function decodeAppAudio(bytes, subscription) {
  if (bytes.length < 8 || bytes[0] !== 3 || bytes[1] !== 1) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const frames = view.getUint16(2, true);
  if (!subscription || view.getUint32(4, true) !== subscription ||
      frames < 1 || frames > 2400 || bytes.length !== 8 + frames * 2) return null;
  const samples = new Float32Array(frames);
  for (let i = 0; i < frames; i++) samples[i] = view.getInt16(8 + i * 2, true) / 32768;
  return samples;
}

export class AppAudioPlayer {
  constructor(AudioContext) {
    this.AudioContext = AudioContext;
    this.context = null;
    this.subscription = 0;
    this.nodes = new Set();
    this.next = 0;
  }

  // A new or resumed connection needs a fresh user gesture.
  async enable() {
    const ctx = new this.AudioContext();
    this.context = ctx;
    this.subscription = (this.subscription + 1) >>> 0 || 1;
    try {
      await ctx.resume();
      if (this.context !== ctx) return false;
      if (ctx.state === 'running') return true;
      this.stop();
      return false;
    } catch {
      if (this.context === ctx) this.stop();
      return false;
    }
  }

  stop() {
    const ctx = this.context;
    this.context = null;
    for (const node of this.nodes) {
      node.onended = null;
      node.stop();
      node.disconnect();
    }
    this.nodes.clear();
    this.next = 0;
    if (ctx) ctx.close().catch(() => {});
  }

  receive(bytes) {
    const ctx = this.context;
    if (!ctx || ctx.state !== 'running') return;
    const samples = decodeAppAudio(bytes, this.subscription);
    if (!samples) return;
    const now = ctx.currentTime;
    const start = this.next > now ? this.next : now + LEAD;
    if (start + samples.length / RATE - now > MAX_QUEUED || this.nodes.size >= 24) return;
    const buffer = ctx.createBuffer(1, samples.length, RATE);
    buffer.copyToChannel(samples, 0);
    const node = ctx.createBufferSource();
    node.buffer = buffer;
    node.connect(ctx.destination);
    this.nodes.add(node);
    node.onended = () => { this.nodes.delete(node); node.disconnect(); };
    node.start(start);
    this.next = start + buffer.duration;
  }
}
