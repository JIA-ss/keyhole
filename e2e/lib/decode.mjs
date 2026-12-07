// Bitstream helpers for stream tests: enough of avcC, AVCC and JPEG to assert on what the server
// sent without decoding pixels. Dependency-free; every function takes a Uint8Array or Buffer.

function u8(data) {
  if (data instanceof Uint8Array) return data;
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  throw new TypeError('expected bytes');
}

export const NalType = Object.freeze({ SLICE: 1, IDR: 5, SEI: 6, SPS: 7, PPS: 8, AUD: 9 });

// AVCDecoderConfigurationRecord (ISO/IEC 14496-15 5.3.3.1), as carried in `config.description`.
// Returns { profile, compat, level, lengthSize, sps: [Uint8Array], pps: [Uint8Array], codec }.
export function parseAvcC(data) {
  const b = u8(data);
  if (b.length < 7 || b[0] !== 1) throw new Error('avcC: bad version or too short');
  const out = { profile: b[1], compat: b[2], level: b[3], lengthSize: (b[4] & 3) + 1, sps: [], pps: [] };
  let p = 5;
  const readSets = (count, into) => {
    for (let i = 0; i < count; i++) {
      if (p + 2 > b.length) throw new Error('avcC: truncated');
      const n = (b[p] << 8) | b[p + 1];
      p += 2;
      if (p + n > b.length) throw new Error('avcC: truncated');
      into.push(b.subarray(p, p + n));
      p += n;
    }
  };
  readSets(b[p++] & 0x1f, out.sps);
  if (p >= b.length) throw new Error('avcC: truncated');
  readSets(b[p++], out.pps);
  const hex = (n) => n.toString(16).padStart(2, '0');
  out.codec = `avc1.${hex(out.profile)}${hex(out.compat)}${hex(out.level)}`;
  return out;
}

// One AVCC access unit -> [{ type, refIdc, data }]. Throws when the lengths do not add up.
export function splitAvcc(data, lengthSize = 4) {
  const b = u8(data);
  const out = [];
  let p = 0;
  while (p < b.length) {
    if (p + lengthSize > b.length) throw new Error('avcc: truncated length');
    let n = 0;
    for (let i = 0; i < lengthSize; i++) n = n * 256 + b[p + i];
    p += lengthSize;
    if (n === 0 || p + n > b.length) throw new Error('avcc: bad NAL length');
    out.push({ type: b[p] & 0x1f, refIdc: (b[p] >> 5) & 3, data: b.subarray(p, p + n) });
    p += n;
  }
  return out;
}

export function hasIdr(data, lengthSize = 4) {
  return splitAvcc(data, lengthSize).some((n) => n.type === NalType.IDR);
}

// Annex B start codes must never appear where AVCC is promised.
export function looksLikeAnnexB(data) {
  const b = u8(data);
  return b.length >= 4 && b[0] === 0 && b[1] === 0 && (b[2] === 1 || (b[2] === 0 && b[3] === 1));
}

// Baseline or progressive JPEG -> { width, height, components, progressive }.
export function jpegInfo(data) {
  const b = u8(data);
  if (b.length < 4 || b[0] !== 0xff || b[1] !== 0xd8) throw new Error('jpeg: no SOI');
  let p = 2;
  while (p + 4 <= b.length) {
    if (b[p] !== 0xff) throw new Error('jpeg: marker expected');
    const marker = b[p + 1];
    if (marker === 0xff) { p += 1; continue; } // fill byte
    if (marker === 0xd8 || (marker >= 0xd0 && marker <= 0xd7) || marker === 0x01) { p += 2; continue; }
    const n = (b[p + 2] << 8) | b[p + 3];
    if (n < 2 || p + 2 + n > b.length) throw new Error('jpeg: truncated segment');
    const sof = marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc;
    if (sof) {
      if (n < 8) throw new Error('jpeg: short SOF');
      return { height: (b[p + 5] << 8) | b[p + 6], width: (b[p + 7] << 8) | b[p + 8], components: b[p + 9], progressive: marker === 0xc2 };
    }
    if (marker === 0xda) break; // scan data without a frame header
    p += 2 + n;
  }
  throw new Error('jpeg: no SOF');
}

export function jpegComplete(data) {
  const b = u8(data);
  return b.length >= 4 && b[0] === 0xff && b[1] === 0xd8 && b[b.length - 2] === 0xff && b[b.length - 1] === 0xd9;
}
