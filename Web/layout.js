// Stage layout (design 7.4): fixed CSS-px-per-point scale anchored on the stage offset.
//
// The canvas is `geom.w * s` by `geom.h * s` CSS px and sits at `base + (geom.ox, geom.oy) * s`.
// `s` and `base` are chosen when the first geometry of a connection is drawn and then stay, so a
// stage that grows for a menu extends the picture without rescaling or moving what was already
// under the pointer. They change only on fit() (Fit button, browser resize), on a manual scale,
// or when the stage no longer fits into the viewport.
//
// Pure maths; apply() is the only function that touches an element.

const EPS = 0.5; // CSS px of tolerance before a stage counts as "no longer fits"

export class StageLayout {
  constructor({ maxAutoScale = 1 } = {}) {
    this.maxAutoScale = maxAutoScale;
    this.vw = 0;
    this.vh = 0;
    this.reset();
  }

  // New connection: `ox`/`oy` are relative to the first stage of a connection, so nothing carries over.
  reset() {
    this.s = null;
    this.baseX = 0;
    this.baseY = 0;
    this.geom = null;
    this.manual = false;
  }

  setViewport(vw, vh) {
    this.vw = Math.max(0, vw);
    this.vh = Math.max(0, vh);
  }

  fitScale(geom) {
    if (!(this.vw > 0 && this.vh > 0)) return this.maxAutoScale;
    return Math.min(this.maxAutoScale, this.vw / geom.w, this.vh / geom.h);
  }

  // Rectangle for a geometry under the current scale and base, without changing state.
  rectFor(geom) {
    return {
      left: this.baseX + geom.ox * this.s,
      top: this.baseY + geom.oy * this.s,
      width: geom.w * this.s,
      height: geom.h * this.s,
      s: this.s,
    };
  }

  fits(r) {
    return r.left >= -EPS && r.top >= -EPS && r.left + r.width <= this.vw + EPS && r.top + r.height <= this.vh + EPS;
  }

  centre(geom) {
    // Whole CSS pixels keep a 1:1 picture sharp.
    this.baseX = Math.floor((this.vw - geom.w * this.s) / 2) - geom.ox * this.s;
    this.baseY = Math.floor((this.vh - geom.h * this.s) / 2) - geom.oy * this.s;
  }

  // Called when a frame with this geometry is drawn. Returns the canvas rectangle in CSS px
  // relative to the viewport element, plus `refit: true` when scale or base had to change.
  update(geom) {
    this.geom = geom;
    if (this.s === null) {
      this.s = this.fitScale(geom);
      this.centre(geom);
      return { ...this.rectFor(geom), refit: true };
    }
    let r = this.rectFor(geom);
    if (this.manual) {
      // User-chosen scale: the picture may exceed the viewport (it scrolls), but it must stay reachable.
      let moved = false;
      if (r.left < 0) { this.baseX -= r.left; moved = true; }
      if (r.top < 0) { this.baseY -= r.top; moved = true; }
      if (moved) r = this.rectFor(geom);
      return { ...r, refit: moved };
    }
    if (this.fits(r)) return { ...r, refit: false };
    this.s = Math.min(this.s, this.fitScale(geom));
    this.centre(geom);
    return { ...this.rectFor(geom), refit: true };
  }

  // Fit button and browser resize.
  fit() {
    if (!this.geom) return null;
    this.manual = false;
    this.s = this.fitScale(this.geom);
    this.centre(this.geom);
    return { ...this.rectFor(this.geom), refit: true };
  }

  // Manual scale (the 1:1 button passes 1). The picture is centred when it fits and starts at the
  // viewport's top-left corner when it does not, so every part can be reached by scrolling.
  setScale(s) {
    if (!this.geom || !(s > 0)) return null;
    this.manual = true;
    this.s = s;
    this.centre(this.geom);
    const r = this.rectFor(this.geom);
    if (r.left < 0) this.baseX -= r.left;
    if (r.top < 0) this.baseY -= r.top;
    return { ...this.rectFor(this.geom), refit: true };
  }
}

// Writes a rectangle to an absolutely positioned element through the CSSOM (allowed by the page's
// CSP, unlike inline style attributes).
export function applyRect(el, r) {
  el.style.left = `${r.left}px`;
  el.style.top = `${r.top}px`;
  el.style.width = `${r.width}px`;
  el.style.height = `${r.height}px`;
}
