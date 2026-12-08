// A very small stand-in for the few DOM pieces Web/input.js, Web/video.js and Web/transfer.js
// touch, so their page bindings can be exercised under Node without a browser. Not a DOM
// implementation.
import http from 'node:http';

export class FakeTarget {
  constructor() {
    this.handlers = new Map();
  }
  addEventListener(type, fn, opts) {
    if (!this.handlers.has(type)) this.handlers.set(type, []);
    this.handlers.get(type).push({ fn, opts });
  }
  removeEventListener(type, fn) {
    const list = this.handlers.get(type) || [];
    const i = list.findIndex((h) => h.fn === fn);
    if (i >= 0) list.splice(i, 1);
  }
  listenerOptions(type) {
    return (this.handlers.get(type) || []).map((h) => h.opts);
  }
  // Dispatches a plain object as an event and returns it (with `defaultPrevented` filled in).
  fire(type, init = {}) {
    const ev = {
      type, isTrusted: true, defaultPrevented: false, timeStamp: 0,
      shiftKey: false, ctrlKey: false, altKey: false, metaKey: false,
      ...init,
      preventDefault() {
        this.defaultPrevented = true;
      },
    };
    for (const h of [...(this.handlers.get(type) || [])]) h.fn(ev);
    return ev;
  }
}

export class FakeElement extends FakeTarget {
  constructor(rect = { left: 0, top: 0, width: 0, height: 0 }) {
    super();
    this.rect = rect;
    this.style = {};
    this.classes = new Set();
    this.classList = {
      add: (c) => this.classes.add(c),
      remove: (c) => this.classes.delete(c),
      contains: (c) => this.classes.has(c),
    };
    this.captured = new Set();
    this.value = '';
    this.scrollWidth = 40;
    this.scrollLeft = 0;
    this.scrollTop = 0;
    this.focusCount = 0;
    this.width = 0;
    this.height = 0;
  }
  getBoundingClientRect() {
    return { ...this.rect, right: this.rect.left + this.rect.width, bottom: this.rect.top + this.rect.height };
  }
  setPointerCapture(id) {
    this.captured.add(id);
  }
  releasePointerCapture(id) {
    this.captured.delete(id);
  }
  focus() {
    this.focusCount += 1;
    if (this.ownerWindow) this.ownerWindow.document.activeElement = this;
  }
}

// Window with manually driven animation frames and timers.
export class FakeWindow extends FakeTarget {
  constructor() {
    super();
    this.frames = [];
    this.timers = [];
    this.nextId = 1;
    this.now = 0; // the clock `advance` moves
    this.document = { activeElement: null, hidden: false };
    this.requestAnimationFrame = (cb) => {
      const id = this.nextId++;
      this.frames.push({ id, cb });
      return id;
    };
    this.setTimeout = (cb, ms = 0) => {
      const id = this.nextId++;
      this.timers.push({ id, cb, ms, at: this.now + ms });
      return id;
    };
    this.clearTimeout = (id) => {
      this.timers = this.timers.filter((t) => t.id !== id);
    };
  }
  // Runs the animation-frame callbacks queued so far (one browser frame).
  frame() {
    const q = this.frames;
    this.frames = [];
    for (const f of q) f.cb(0);
    return q.length;
  }
  // Moves the clock forward and runs the timers that came due, in the order of their times.
  advance(ms) {
    const end = this.now + ms;
    for (;;) {
      const due = this.timers.filter((t) => t.at <= end).sort((a, b) => a.at - b.at || a.id - b.id)[0];
      if (!due) break;
      this.timers = this.timers.filter((t) => t !== due);
      this.now = Math.max(this.now, due.at);
      due.cb();
    }
    this.now = end;
  }
  // Runs every pending timer once, whatever its delay.
  runTimers() {
    const q = this.timers;
    this.timers = [];
    for (const t of q) t.cb();
    return q.length;
  }
}

// An XMLHttpRequest with just what Web/transfer.js uses (open, setRequestHeader, upload.onprogress,
// send(Blob), abort, status, responseText, onload / onerror / onabort), sending real HTTP to
// `origin`. The body goes out in two pieces so that progress is reported more than once.
export function fakeXHR(origin) {
  return class FakeXHR {
    constructor() {
      this.upload = { onprogress: null };
      this.headers = {};
      this.status = 0;
      this.responseText = '';
      this.onload = this.onerror = this.onabort = this.ontimeout = null;
      this.aborted = false;
      this.req = null;
    }
    open(method, url) {
      this.method = method;
      this.url = url;
    }
    setRequestHeader(name, value) {
      this.headers[name] = value;
    }
    send(body) {
      (async () => {
        const bytes = Buffer.from(await body.arrayBuffer());
        if (this.aborted) return;
        const req = http.request(origin + this.url, { method: this.method, headers: { ...this.headers, Origin: origin, 'Content-Length': bytes.length } });
        this.req = req;
        req.on('response', (res) => {
          const parts = [];
          res.on('data', (d) => parts.push(d));
          res.on('end', () => {
            if (this.aborted) return;
            this.status = res.statusCode;
            this.responseText = Buffer.concat(parts).toString('utf8');
            if (this.onload) this.onload();
          });
          res.on('error', () => {});
        });
        req.on('error', () => {
          if (!this.aborted && !this.status && this.onerror) this.onerror();
        });
        const progress = (loaded) => {
          if (!this.aborted && this.upload.onprogress) this.upload.onprogress({ lengthComputable: true, loaded, total: bytes.length });
        };
        const half = Math.floor(bytes.length / 2);
        req.write(bytes.subarray(0, half), () => {
          progress(half);
          if (this.aborted) return;
          req.end(bytes.subarray(half), () => progress(bytes.length));
        });
      })();
    }
    abort() {
      if (this.aborted) return;
      this.aborted = true;
      if (this.req) this.req.destroy();
      queueMicrotask(() => this.onabort && this.onabort());
    }
  };
}
