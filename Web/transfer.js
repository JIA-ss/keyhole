// Clipboard and file transfer (docs/transfer.md T5.5 and T6.1): uploads of pasted and dropped
// files, the `paste` request that follows them, and `clip` offers from the Mac.
// The top half is pure and runs under Node for tests; TransferController binds it to the page.
// Nothing transferred is ever rendered here: no preview, no thumbnail, names only as text.

import { msg, isUploadId } from './proto.js';

export const MAX_FILES = 16; // per gesture
export const MAX_CLIP_IMAGE = 33554432; // 32 MiB: a clipboard image, in either direction
export const OFFER_MS = 300000; // lifetime of a `clip` offer
export const PASTE_ANSWER_MS = 10000;
const PASTE_GAP_MS = 1100; // the server accepts one `paste` per second
export const MAX_NAME_BYTES = 255; // `name` of POST /transfer/put, UTF-8 bytes
const NAME_EXT_BYTES = 16; // an extension is at most this long after its dot (T7.2)
const BUSY_RETRIES = 3; // an image fetch answered 429 `busy` is tried again this often
const OFF_HINT_MS = 10000;

// ---- capabilities -------------------------------------------------------------------------

// A `hello` without `clipOut`, `upload` or `maxTransfer` is read as both off.
export function transferCaps(hello) {
  const caps = (hello && hello.caps) || {};
  const max = hello && hello.limits ? hello.limits.maxTransfer : undefined;
  const ok = typeof max === 'number' && Number.isFinite(max) && max >= 1;
  return { clipOut: ok && caps.clipOut === true, upload: ok && caps.upload === true, maxTransfer: ok ? max : 0 };
}

// ---- what a gesture means -----------------------------------------------------------------

// What a browser `paste` event carries: 'text' keeps the typed-text path, 'upload' sends the files.
// Text next to files is the files' own names (a file manager) or a rendering of the text as a
// picture (a spreadsheet cell, a word processor selection); only the first is an upload.
export function classifyPaste({ text = '', files = [] } = {}) {
  if (!files || files.length === 0) return 'text';
  if (typeof text !== 'string' || text.trim() === '') return 'upload';
  const lines = text.split(/\r\n|\r|\n/);
  while (lines.length && lines[lines.length - 1] === '') lines.pop();
  if (lines.length === files.length && lines.every((l, i) => l === files[i].name)) return 'upload';
  if (files.some((f) => !/^image\//i.test(f.type || ''))) return 'upload';
  return 'text';
}

// 'image' (pasted into the target as picture data) only for a paste of exactly one PNG.
export function uploadKind(gesture, files) {
  return gesture === 'paste' && files.length === 1 && files[0].type === 'image/png' ? 'image' : 'file';
}

// Which files of a gesture are sent. Returns { items: [{ file, kind, name }], tooMany, empty,
// tooLarge, limit }: the counts are files left out, `limit` the size limit that applied.
export function planUpload(files, { gesture, maxTransfer }) {
  const kind = uploadKind(gesture, files);
  const limit = kind === 'image' ? Math.min(maxTransfer, MAX_CLIP_IMAGE) : maxTransfer;
  const taken = files.slice(0, MAX_FILES);
  const plan = { items: [], tooMany: files.length - taken.length, empty: 0, tooLarge: 0, limit };
  for (const file of taken) {
    if (!(file.size >= 1)) plan.empty += 1;
    else if (file.size > limit) plan.tooLarge += 1;
    else plan.items.push({ file, kind, name: fitName(file.name) });
  }
  return plan;
}

const utf8Length = (s) => new TextEncoder().encode(s).length;

// The name sent with an upload: at most 255 UTF-8 bytes, which the server requires. File systems
// allow longer names (APFS counts characters, NTFS UTF-16 units), so a longer one is shortened the
// way the server's sanitiser shortens (T7.2 step 5): the part before the extension, on a code point
// boundary. No name, or one that cannot be encoded (a lone surrogate), is 'upload'.
export function fitName(name) {
  if (typeof name !== 'string' || !name) return 'upload';
  try {
    encodeURIComponent(name);
  } catch {
    return 'upload';
  }
  if (utf8Length(name) <= MAX_NAME_BYTES) return name;
  const dot = name.lastIndexOf('.');
  let ext = dot > 0 ? name.slice(dot) : '';
  if (utf8Length(ext) - 1 > NAME_EXT_BYTES) ext = '';
  const budget = MAX_NAME_BYTES - utf8Length(ext);
  let stem = '';
  let used = 0;
  for (const ch of ext ? name.slice(0, dot) : name) {
    const n = utf8Length(ch);
    if (used + n > budget) break;
    stem += ch;
    used += n;
  }
  return stem ? stem + ext : 'upload';
}

export function uploadPath(kind, name) {
  let encoded;
  try {
    encoded = encodeURIComponent(name);
  } catch {
    encoded = 'upload'; // a lone surrogate in the name
  }
  return `/transfer/put?kind=${kind}&name=${encoded}`;
}

// The files of a drop. Directories are counted, not sent.
export function droppedFiles(dt) {
  const items = dt && dt.items;
  if (!items || !items.length) return { files: Array.from((dt && dt.files) || []), dirs: 0 };
  const files = [];
  let dirs = 0;
  for (const item of Array.from(items)) {
    if (item.kind !== 'file') continue;
    let entry = null;
    try {
      entry = typeof item.webkitGetAsEntry === 'function' ? item.webkitGetAsEntry() : null;
    } catch { /* not supported for this item */ }
    if (entry && entry.isDirectory) {
      dirs += 1;
      continue;
    }
    const file = item.getAsFile();
    if (file) files.push(file);
  }
  return { files, dirs };
}

export function hasFiles(dt) {
  return !!dt && !!dt.types && Array.from(dt.types).includes('Files');
}

export function formatSize(bytes) {
  if (!(bytes >= 0)) return '';
  if (bytes < 1024) return `${Math.round(bytes)} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let v = bytes;
  let u = -1;
  do {
    v /= 1024;
    u += 1;
  } while (v >= 1024 && u < units.length - 1);
  return `${v >= 100 ? Math.round(v) : v.toFixed(1)} ${units[u]}`;
}

// ---- page binding -------------------------------------------------------------------------

// Texts for the `{"error":code}` answers of POST /transfer/put that deserve more than "failed".
const PUT_ERRORS = { too_large: 'up_err_too_large', quota: 'up_err_quota', not_controller: 'note.not_controller', view_only: 'note.view_only', busy: 'note.busy' };

export class TransferController {
  // opts: win, ui ({ t, toast(text), card(slot, spec), dropCard(slot), copyText(s) }),
  //       send(messageObject) -> boolean, stage (drops count inside it), overlay (shown while files
  //       are dragged over the page), XMLHttpRequest and now() for tests.
  constructor(opts) {
    this.win = opts.win || globalThis;
    this.ui = opts.ui;
    this.t = opts.ui.t;
    this.sendRaw = opts.send;
    this.stage = opts.stage || null;
    this.overlay = opts.overlay || null;
    this.XHR = opts.XMLHttpRequest || this.win.XMLHttpRequest;
    this.now = opts.now || (() => performance.now());

    this.caps = transferCaps(null);
    this.controller = false;
    this.allowed = false;
    this.queue = []; // batches of a gesture each, waiting for the one in progress
    this.batch = null; // { items, ids, xhr, cancelled }
    this.running = false;
    this.pending = null; // { n, resolve, timer }: the `paste` that waits for its answer
    this.pasteN = 0;
    this.lastPasteAt = -Infinity;
    this.lastOffHint = -Infinity;
    this.offer = null; // { id, timer, shown, text, blob, url }
    this.dragDepth = 0;
    this.listeners = [];
  }

  attach() {
    const doc = this.win.document;
    const on = (target, type, fn) => {
      target.addEventListener(type, fn);
      this.listeners.push(() => target.removeEventListener(type, fn));
    };
    // Always on the whole document, also without the capability: a dropped file must never make
    // the browser navigate away from the page.
    on(doc, 'dragenter', (e) => this.onDragEnter(e));
    on(doc, 'dragover', (e) => this.onDragOver(e));
    on(doc, 'dragleave', (e) => this.onDragLeave(e));
    on(doc, 'drop', (e) => this.onDrop(e));
    on(this.win, 'blur', () => this.endDrag());
  }
  detach() {
    for (const off of this.listeners) off();
    this.listeners = [];
  }

  setHello(hello) {
    this.caps = transferCaps(hello);
    if (!this.caps.clipOut) this.dropOffer();
    if (!this.caps.upload) this.endDrag();
  }
  // controller: this page holds control. allowed: its input is forwarded right now.
  setControl({ controller, allowed }) {
    this.controller = !!controller;
    this.allowed = !!allowed;
    if (!this.controller) this.dropOffer(); // the offer's tokens died with the control
    if (!this.canUpload()) this.endDrag();
  }
  canUpload() {
    return this.caps.upload && this.controller && this.allowed;
  }

  // A server message of type `paste` or `clip`.
  onMessage(m) {
    if (m.t === 'clip') this.onClip(m);
    else if (m.t === 'paste') this.onPasteAnswer(m);
  }
  // `bye`: the session or the server is going away, and the offer with it.
  offerGone() {
    this.dropOffer();
  }
  connectionLost() {
    this.dropOffer();
    this.endDrag();
    this.queue = [];
    const b = this.batch;
    if (b && !b.cancelled) {
      b.cancelled = true;
      b.lost = true;
      if (b.xhr) b.xhr.abort();
    }
    this.settle(null);
  }

  // ---- upload ----

  // Files of a paste or a drop. Returns false when uploads are off on this server, so that the
  // caller can keep its own path for what else the gesture carried.
  offerFiles(files, gesture) {
    const { ui, t } = this;
    if (!this.caps.upload) {
      if (files.length) {
        const now = this.now();
        if (now - this.lastOffHint >= OFF_HINT_MS) {
          this.lastOffHint = now;
          ui.toast(t('up_off'));
        }
      }
      return false;
    }
    if (!files.length) return true;
    if (!this.controller) {
      ui.toast(t('up_not_controller'));
      return true;
    }
    if (!this.allowed) {
      ui.toast(t('up_input_off'));
      return true;
    }
    const plan = planUpload(files, { gesture, maxTransfer: this.caps.maxTransfer });
    if (plan.tooMany) ui.toast(t('up_too_many', { n: MAX_FILES }));
    if (plan.tooLarge) ui.toast(t('up_too_large', { n: plan.tooLarge, max: formatSize(plan.limit) }));
    if (plan.empty) ui.toast(t('up_empty', { n: plan.empty }));
    if (plan.items.length) {
      this.queue.push(plan.items);
      this.run();
    }
    return true;
  }

  async run() {
    if (this.running) return;
    this.running = true;
    try {
      while (this.queue.length) await this.runBatch(this.queue.shift());
    } finally {
      this.running = false;
    }
  }

  // One gesture: the files one request at a time, then one `paste` with the ids, then its answer.
  async runBatch(items) {
    const { ui, t } = this;
    const b = { items, ids: [], xhr: null, cancelled: false, lost: false };
    this.batch = b;
    const m = items.length;
    const label = (i, frac) => t('up_sending', { n: i + 1, m, p: Math.floor(frac * 100) });
    const card = ui.card('upload', {
      text: label(0, 0),
      progress: 0,
      actions: [{ id: 'cancel', label: t('up_cancel'), onClick: () => this.cancel(b) }],
    });
    const end = (text) => {
      if (this.batch === b) this.batch = null;
      ui.dropCard('upload');
      if (text) ui.toast(text);
    };
    for (let i = 0; i < m; i++) {
      card.update({ text: label(i, 0), progress: 0 });
      const r = await this.put(b, items[i], (frac) => {
        if (!b.cancelled) card.update({ text: label(i, frac), progress: frac });
      });
      if (b.cancelled) return end(b.lost ? t('up_failed', { n: b.ids.length, m }) : '');
      if (!r.ok) {
        const why = Object.hasOwn(PUT_ERRORS, r.code) ? ` ${t(PUT_ERRORS[r.code])}` : '';
        return end(t('up_failed', { n: i, m }) + why);
      }
      b.ids.push(r.id);
    }
    // Uploaded; from here nothing can be cancelled.
    card.update({ text: t('up_pasting'), progress: 1, actions: [] });
    const wait = this.lastPasteAt + PASTE_GAP_MS - this.now();
    if (wait > 0) await new Promise((resolve) => this.win.setTimeout(resolve, wait));
    if (b.cancelled) return end(t('up_failed', { n: m, m }));
    this.pasteN = this.pasteN >= 0xffffffff ? 1 : this.pasteN + 1;
    const n = this.pasteN;
    this.lastPasteAt = this.now();
    const answer = await new Promise((resolve) => {
      this.pending = { n, resolve, timer: this.win.setTimeout(() => this.settle('timeout'), PASTE_ANSWER_MS) };
      if (!this.sendRaw(msg.paste({ n, ids: b.ids }))) this.settle(null);
    });
    if (answer === null) return end(t('up_failed', { n: m, m }));
    if (answer === 'timeout') return end(t('up_no_answer'));
    if (answer.ok) return end(t('up_done'));
    const why = typeof answer.why === 'string' && answer.why ? answer.why : '?';
    const key = `note.${why}`;
    const text = why === 'unknown' ? key : t(key); // `note.unknown` is the fallback itself
    return end(text === key ? t('note.unknown', { why }) : text);
  }

  // Resolves the waiting `paste` with its answer, 'timeout', or null (connection lost).
  settle(answer) {
    const p = this.pending;
    if (!p) return;
    this.pending = null;
    this.win.clearTimeout(p.timer);
    p.resolve(answer);
  }
  onPasteAnswer(m) {
    if (this.pending && m.n === this.pending.n) this.settle(m);
  }

  // The Cancel button: aborts the request in progress and the rest of the batch.
  cancel(b) {
    if (!b || b.cancelled || this.batch !== b) return;
    b.cancelled = true;
    if (b.xhr) b.xhr.abort();
  }

  // One POST /transfer/put. Resolves { ok: true, id } or { ok: false, status, code }.
  put(b, item, onProgress) {
    return new Promise((resolve) => {
      const x = new this.XHR();
      let done = false;
      const finish = (r) => {
        if (done) return;
        done = true;
        b.xhr = null;
        resolve(r);
      };
      b.xhr = x;
      x.open('POST', uploadPath(item.kind, item.name));
      x.setRequestHeader('Content-Type', 'application/octet-stream');
      if (x.upload) {
        x.upload.onprogress = (e) => {
          const total = e.lengthComputable && e.total > 0 ? e.total : item.file.size;
          onProgress(Math.max(0, Math.min(1, e.loaded / total)));
        };
      }
      x.onload = () => {
        let body = null;
        try {
          body = JSON.parse(x.responseText);
        } catch { /* not JSON */ }
        if (x.status === 200 && body && isUploadId(body.id)) finish({ ok: true, id: body.id });
        else finish({ ok: false, status: x.status, code: body && typeof body.error === 'string' ? body.error : '' });
      };
      x.onerror = x.ontimeout = () => finish({ ok: false, status: 0, code: '' });
      x.onabort = () => finish({ ok: false, status: 0, code: 'aborted' });
      x.send(item.file); // the browser sets Content-Length from the File
    });
  }

  // ---- drag and drop ----

  inStage(target) {
    return !!this.stage && !!target && this.stage.contains(target);
  }
  showOverlay(on) {
    if (this.overlay) this.overlay.hidden = !on;
  }
  endDrag() {
    this.dragDepth = 0;
    this.showOverlay(false);
  }
  onDragEnter(ev) {
    if (!hasFiles(ev.dataTransfer)) return;
    ev.preventDefault();
    this.dragDepth += 1;
    this.showOverlay(this.canUpload());
  }
  onDragOver(ev) {
    if (!hasFiles(ev.dataTransfer)) return;
    ev.preventDefault();
    try {
      ev.dataTransfer.dropEffect = this.inStage(ev.target) ? 'copy' : 'none';
    } catch { /* read-only in a synthetic event */ }
    this.showOverlay(this.canUpload());
  }
  onDragLeave(ev) {
    if (!hasFiles(ev.dataTransfer)) return;
    this.dragDepth = Math.max(0, this.dragDepth - 1);
    if (this.dragDepth === 0 || !ev.relatedTarget) this.endDrag(); // no related target: left the window
  }
  onDrop(ev) {
    if (!hasFiles(ev.dataTransfer)) return;
    ev.preventDefault();
    this.endDrag();
    if (!this.inStage(ev.target)) return;
    const { files, dirs } = droppedFiles(ev.dataTransfer);
    if (dirs && this.caps.upload) this.ui.toast(this.t('up_dir'));
    if (files.length) this.offerFiles(files, 'drop');
  }

  // ---- clipboard out ----

  // A new offer replaces the previous one; the server has revoked that one's tokens already.
  onClip(m) {
    if (!this.caps.clipOut) return;
    this.dropOffer();
    const offer = { id: m.id, timer: 0, shown: false, text: null, blob: null, url: null };
    offer.timer = this.win.setTimeout(() => this.expire(offer), OFFER_MS);
    this.offer = offer;
    if (m.kind === 'text') this.clipText(offer, m.s);
    else if (m.kind === 'image') this.clipImage(offer, m);
    else if (m.kind === 'files') this.clipFiles(offer, m);
  }
  // Forgets the offer and what it kept (text, image bytes, object URL) and removes its controls.
  dropOffer() {
    const o = this.offer;
    if (!o) return;
    this.offer = null;
    this.win.clearTimeout(o.timer);
    if (o.url) this.win.URL.revokeObjectURL(o.url);
    o.text = o.blob = o.url = null;
    this.ui.dropCard('clip');
  }
  expire(offer) {
    if (this.offer !== offer) return;
    const shown = offer.shown;
    this.dropOffer();
    if (shown) this.ui.toast(this.t('clip_expired'));
  }
  copied(offer) {
    if (this.offer === offer) this.dropOffer();
    this.ui.toast(this.t('clip_copied'));
  }
  showOffer(offer, spec) {
    offer.shown = true;
    this.ui.card('clip', { ...spec, onClose: () => { if (this.offer === offer) this.dropOffer(); } });
  }

  clipboard() {
    const nav = this.win.navigator;
    return (nav && nav.clipboard) || null; // absent on a cleartext origin
  }
  async writeText(s) {
    const c = this.clipboard();
    if (!c || typeof c.writeText !== 'function') return false;
    try {
      await c.writeText(s);
      return true;
    } catch {
      return false; // no focus, no permission, or the browser wants a click
    }
  }
  async writeImage(blob) {
    try {
      await this.clipboard().write([new this.win.ClipboardItem({ 'image/png': blob })]);
      return true;
    } catch {
      return false;
    }
  }

  async clipText(offer, s) {
    if (await this.writeText(s)) return this.copied(offer);
    if (this.offer !== offer) return undefined;
    offer.text = s;
    // The fallback is always a real click: the clipboard call starts inside its handler.
    const onClick = async () => {
      if (this.offer !== offer) return;
      const ok = (await this.writeText(offer.text)) || (this.offer === offer && this.ui.copyText(offer.text));
      if (ok) this.copied(offer);
      else this.ui.toast(this.t('clip_failed'));
    };
    return this.showOffer(offer, { text: this.t('clip_text'), actions: [{ id: 'copy', label: this.t('clip_copy'), onClick }] });
  }

  async clipImage(offer, m) {
    const { win, t } = this;
    const href = `/transfer/get/${m.tok}`;
    const c = this.clipboard();
    const text = t('clip_image', { size: formatSize(m.size) });
    if (typeof win.ClipboardItem !== 'function' || !c || typeof c.write !== 'function' || m.size > MAX_CLIP_IMAGE) {
      // No way to write a picture to this clipboard: the token is left for the download.
      return this.showOffer(offer, { text, usedNote: t('clip_used'), actions: [{ id: 'save', label: t('clip_save'), href, download: 'image.png', once: true }] });
    }
    let blob = null;
    let busy = false;
    for (let attempt = 0; ; attempt++) {
      let r = null;
      try {
        r = await win.fetch(href, { credentials: 'same-origin', cache: 'no-store' }); // consumes the token
      } catch { /* network error */ }
      if (this.offer !== offer) return undefined;
      // 429 `busy`: two downloads are running (also of an earlier offer); the token is untouched.
      busy = !!r && r.status === 429;
      if (busy && attempt < BUSY_RETRIES) {
        const after = Number.parseInt((r.headers && r.headers.get('retry-after')) || '', 10);
        const ms = 1000 * (Number.isFinite(after) ? Math.min(10, Math.max(1, after)) : 2);
        await new Promise((resolve) => win.setTimeout(resolve, ms));
        if (this.offer !== offer) return undefined;
        continue;
      }
      try {
        const type = r ? (r.headers.get('content-type') || '').split(';')[0].trim().toLowerCase() : '';
        if (r && r.status === 200 && type === 'image/png') blob = await r.blob();
      } catch { /* the body did not arrive */ }
      break;
    }
    if (this.offer !== offer) return undefined;
    if (!blob && busy) {
      // Still busy: the token is still valid, so it is left for a download the user starts.
      return this.showOffer(offer, { text, usedNote: t('clip_used'), actions: [{ id: 'save', label: t('clip_save'), href, download: 'image.png', once: true }] });
    }
    if (!blob) {
      this.dropOffer();
      return this.ui.toast(t('clip_expired'));
    }
    if (await this.writeImage(blob)) return this.copied(offer);
    if (this.offer !== offer) return undefined;
    offer.blob = blob;
    offer.url = win.URL.createObjectURL(blob);
    const onClick = async () => {
      if (this.offer !== offer) return;
      if (await this.writeImage(offer.blob)) this.copied(offer);
      else this.ui.toast(t('clip_failed'));
    };
    return this.showOffer(offer, {
      text,
      actions: [
        { id: 'copy', label: t('clip_copy_image'), onClick },
        { id: 'save', label: t('clip_save'), href: offer.url, download: 'image.png' },
      ],
    });
  }

  clipFiles(offer, m) {
    const { t } = this;
    const skipped = typeof m.skipped === 'number' && m.skipped > 0 ? Math.floor(m.skipped) : 0;
    this.showOffer(offer, {
      text: t('clip_files'),
      // Each link is a single-use token: the page disables it after its click.
      rows: m.files.map((f) => ({ name: f.name, detail: formatSize(f.size), href: `/transfer/get/${f.tok}`, download: f.name || 'download', once: true })),
      note: skipped ? t('clip_skipped', { n: skipped }) : '',
      // Shown after a link's click: neither a browser nor an embedding host that refuses the download
      // tells the page, and the token was used by the request either way.
      usedNote: t('clip_used'),
    });
  }
}
