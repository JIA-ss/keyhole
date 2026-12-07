// A very small stand-in for the few DOM pieces Web/input.js and Web/video.js touch, so their page
// bindings can be exercised under Node without a browser. Not a DOM implementation.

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
    this.document = { activeElement: null, hidden: false };
    this.requestAnimationFrame = (cb) => {
      const id = this.nextId++;
      this.frames.push({ id, cb });
      return id;
    };
    this.setTimeout = (cb, ms = 0) => {
      const id = this.nextId++;
      this.timers.push({ id, cb, ms });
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
  // Runs every pending timer once, whatever its delay.
  runTimers() {
    const q = this.timers;
    this.timers = [];
    for (const t of q) t.cb();
    return q.length;
  }
}
