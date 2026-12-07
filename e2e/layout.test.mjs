// Web/layout.js and the coordinate maths of Web/input.js (docs/design.md 6.5, 7.4, 9.6). Pure tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { StageLayout, applyRect } from '../Web/layout.js';
import { normalize, inRange, clampNorm, NORM_MAX, ClickCounter, WheelAccumulator, wheelMods } from '../Web/input.js';
import { Mods } from '../Web/proto.js';

const geom = (g, w, h, ox = 0, oy = 0, k = 2) => ({ t: 'geom', g, w, h, k, ox, oy });

test('layout: first geometry fits the viewport, never above 1 CSS px per point, centred', () => {
  const l = new StageLayout();
  l.setViewport(1000, 800);
  let r = l.update(geom(1, 600, 400));
  assert.deepEqual(r, { left: 200, top: 200, width: 600, height: 400, s: 1, refit: true });

  const big = new StageLayout();
  big.setViewport(1000, 800);
  r = big.update(geom(1, 2000, 1000)); // limited by width: s = 0.5
  assert.equal(r.s, 0.5);
  assert.deepEqual([r.left, r.top, r.width, r.height], [0, 150, 1000, 500]);

  const tall = new StageLayout();
  tall.setViewport(1000, 800);
  r = tall.update(geom(1, 400, 1600)); // limited by height
  assert.equal(r.s, 0.5);
  assert.deepEqual([r.left, r.top, r.width, r.height], [400, 0, 200, 800]);
});

test('layout: a stage that grows for a menu extends the picture without moving what was there', () => {
  const l = new StageLayout();
  l.setViewport(1000, 800);
  const a = l.update(geom(1, 600, 400));
  // A popup hangs 96 pt below and 40 pt to the right: same origin, larger size.
  const b = l.update(geom(2, 640, 496, 0, 0));
  assert.equal(b.refit, false);
  assert.equal(b.s, a.s);
  assert.deepEqual([b.left, b.top], [a.left, a.top]);
  assert.deepEqual([b.width, b.height], [640, 496]);
  // The stage grows to the left and up by 80/40 pt: the origin moves, the old pixels stay put.
  const c = l.update(geom(3, 720, 536, -80, -40));
  assert.equal(c.refit, false);
  assert.deepEqual([c.left, c.top], [a.left - 80, a.top - 40]);
  // A point of the original window is at the same CSS position in all three layouts.
  const cssOf = (r, g, px, py) => [r.left + (px - g.ox) * r.s, r.top + (py - g.oy) * r.s];
  assert.deepEqual(cssOf(a, geom(1, 600, 400), 100, 50), cssOf(c, geom(3, 720, 536, -80, -40), 100, 50));
});

test('layout: the same holds at a scale below 1', () => {
  const l = new StageLayout();
  l.setViewport(800, 600);
  const a = l.update(geom(1, 1600, 800)); // s = 0.5, top = 100
  assert.equal(a.s, 0.5);
  const b = l.update(geom(2, 1600, 900, 0, -100)); // grows 100 pt upwards: 50 CSS px, still fits
  assert.equal(b.refit, false);
  assert.equal(b.s, 0.5);
  assert.deepEqual([b.left, b.top, b.width, b.height], [0, 50, 800, 450]);
});

test('layout: scale and base change only when the stage no longer fits', () => {
  const l = new StageLayout();
  l.setViewport(1000, 800);
  l.update(geom(1, 600, 400)); // left 200, top 200
  // Extends past the right edge at the current base, but fits after re-centring: s stays 1.
  let r = l.update(geom(2, 900, 400));
  assert.equal(r.refit, true);
  assert.equal(r.s, 1);
  assert.deepEqual([r.left, r.top], [50, 200]);
  // Larger than the viewport: s shrinks.
  r = l.update(geom(3, 2000, 400));
  assert.equal(r.refit, true);
  assert.equal(r.s, 0.5);
  assert.deepEqual([r.left, r.width], [0, 1000]);
  // A smaller stage afterwards keeps the scale (no rescale until Fit).
  r = l.update(geom(4, 600, 400));
  assert.equal(r.refit, false);
  assert.equal(r.s, 0.5);
  // Fit button.
  r = l.fit();
  assert.equal(r.s, 1);
  assert.deepEqual([r.left, r.top, r.width, r.height], [200, 200, 600, 400]);
});

test('layout: base is anchored on the stage offset when re-centring', () => {
  const l = new StageLayout();
  l.setViewport(1000, 800);
  l.update(geom(1, 600, 400));
  const g = geom(2, 1200, 400, -300, 0);
  const r = l.update(g); // does not fit -> s = 1000/1200, centred
  assert.equal(r.refit, true);
  assert.ok(Math.abs(r.s - 1000 / 1200) < 1e-12);
  assert.ok(Math.abs(r.left) < 1e-9);
  assert.ok(Math.abs(r.width - 1000) < 1e-9);
  // base + ox * s == left
  assert.ok(Math.abs(l.baseX + g.ox * l.s - r.left) < 1e-9);
});

test('layout: resize refits; reset forgets the previous connection', () => {
  const l = new StageLayout();
  assert.equal(l.fit(), null);
  l.setViewport(1000, 800);
  l.update(geom(1, 2000, 1000));
  l.setViewport(500, 800);
  const r = l.fit();
  assert.equal(r.s, 0.25);
  assert.deepEqual([r.left, r.top, r.width, r.height], [0, 275, 500, 250]);
  l.reset();
  l.setViewport(1000, 800);
  const first = l.update(geom(7, 600, 400, 0, 0));
  assert.equal(first.s, 1);
  assert.equal(first.refit, true);
});

test('layout: manual 1:1 scale may exceed the viewport but stays reachable', () => {
  const l = new StageLayout();
  l.setViewport(1000, 800);
  l.update(geom(1, 2000, 1000));
  let r = l.setScale(1);
  assert.deepEqual([r.left, r.top, r.width, r.height, r.s], [0, 0, 2000, 1000, 1]);
  // A stage that grows to the left must not go to negative coordinates (it could not be scrolled to).
  r = l.update(geom(2, 2100, 1000, -100, 0));
  assert.equal(r.left, 0);
  assert.equal(r.s, 1);
  // Not refitted automatically while the user chose the scale.
  r = l.update(geom(3, 4000, 3000, -100, 0));
  assert.equal(r.s, 1);
  assert.equal(l.fit().s, 0.25);
  assert.equal(l.manual, false);
});

test('layout: applyRect writes CSS pixels through the CSSOM', () => {
  const el = { style: {} };
  applyRect(el, { left: 12.5, top: 0, width: 640, height: 400 });
  assert.deepEqual(el.style, { left: '12.5px', top: '0px', width: '640px', height: '400px' });
});

// ---- coordinates (6.5) --------------------------------------------------------------------

test('coordinates: nx, ny are exact fractions of the canvas rectangle', () => {
  const rect = { left: 100, top: 50, width: 800, height: 400 };
  assert.deepEqual(normalize(100, 50, rect), { nx: 0, ny: 0 });
  assert.deepEqual(normalize(500, 250, rect), { nx: 0.5, ny: 0.5 });
  assert.deepEqual(normalize(300, 150, rect), { nx: 0.25, ny: 0.25 });
  assert.deepEqual(normalize(900, 450, rect), { nx: 1, ny: 1 });
  // device scale factor 1.25: client coordinates are fractional CSS px
  const r125 = { left: 10.4, top: 20.8, width: 512, height: 256 };
  const p = normalize(10.4 + 128, 20.8 + 192, r125);
  assert.ok(Math.abs(p.nx - 0.25) < 1e-12 && Math.abs(p.ny - 0.75) < 1e-12);
});

test('coordinates: a down or free move counts only for 0 <= n < 1', () => {
  assert.equal(inRange(0, 0), true);
  assert.equal(inRange(0.999999, 0.999999), true);
  assert.equal(inRange(1, 0.5), false);
  assert.equal(inRange(0.5, 1), false);
  assert.equal(inRange(-1e-9, 0.5), false);
  assert.equal(inRange(0.5, -0.1), false);
  assert.equal(inRange(NaN, 0.5), false);
  assert.equal(inRange(Infinity, 0.5), false);
});

test('coordinates: while a button is held the point is clamped into [0, 1 - 1e-6]', () => {
  assert.equal(NORM_MAX, 1 - 1e-6);
  assert.equal(clampNorm(-3), 0);
  assert.equal(clampNorm(0), 0);
  assert.equal(clampNorm(0.5), 0.5);
  assert.equal(clampNorm(1), NORM_MAX);
  assert.equal(clampNorm(7), NORM_MAX);
  assert.equal(clampNorm(NaN), 0);
  assert.equal(clampNorm(Infinity), NORM_MAX);
  assert.equal(clampNorm(-Infinity), 0);
  assert.ok(inRange(clampNorm(5), clampNorm(-5)));
});

test('click counting: same button within 500 ms and 4 CSS px, clamped to 1..3', () => {
  const c = new ClickCounter();
  assert.equal(c.down(0, 1000, 100, 100), 1);
  assert.equal(c.down(0, 1300, 102, 98), 2);
  assert.equal(c.down(0, 1600, 104, 100), 3);
  assert.equal(c.down(0, 1900, 104, 100), 3); // clamped
  assert.equal(c.down(0, 2401, 104, 100), 1); // 501 ms later
  assert.equal(c.down(0, 2901, 104, 100), 2); // exactly 500 ms
  assert.equal(c.down(0, 3000, 109, 100), 1); // 5 px away
  assert.equal(c.down(2, 3100, 109, 100), 1); // other button
  assert.equal(c.down(2, 3200, 109, 100), 2);
  assert.equal(c.down(0, 3300, 109, 100), 1);
  c.reset();
  assert.equal(c.down(0, 3400, 109, 100), 1);
});

test('wheel: integer part is sent, the fractional remainder is carried', () => {
  const w = new WheelAccumulator();
  w.add(0, 0.4, 0, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: 0 });
  w.add(0, 0.4, 0, 600);
  w.add(0, 0.4, 0, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: 1 }); // 1.2 -> 1, carry 0.2
  for (let i = 0; i < 4; i++) w.add(0, 0.2, 0, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: 1 }); // 0.2 + 0.8
  // ten events of 2.5 px sum to exactly 25 over any split into frames
  let sum = 0;
  for (let i = 0; i < 10; i++) {
    w.add(0, 2.5, 0, 600);
    sum += w.take().dy;
  }
  assert.equal(sum, 25);
  // negative deltas truncate towards zero and carry the negative remainder
  w.reset();
  w.add(-1.5, -0.75, 0, 600);
  assert.deepEqual(w.take(), { dx: -1, dy: 0 });
  w.add(-0.5, -0.25, 0, 600);
  assert.deepEqual(w.take(), { dx: -1, dy: -1 });
});

test('wheel: deltaMode lines are 16 px, pages are the canvas height; values clamp to +-2000', () => {
  const w = new WheelAccumulator();
  w.add(0, 3, 1, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: 48 });
  w.add(0, -1, 2, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: -600 });
  w.add(5000, -5000.5, 0, 600);
  assert.deepEqual(w.take(), { dx: 2000, dy: -2000 });
  // the clamped excess is dropped, only the fraction is carried
  assert.deepEqual(w.take(), { dx: 0, dy: 0 });
  w.add(0, -0.5, 0, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: -1 });
  w.add(NaN, Infinity, 0, 600);
  assert.deepEqual(w.take(), { dx: 0, dy: 0 });
});

test('wheel: Shift is cleared when the browser already made the scroll horizontal', () => {
  const e = (o) => ({ shiftKey: false, ctrlKey: false, altKey: false, metaKey: false, deltaX: 0, deltaY: 0, ...o });
  assert.equal(wheelMods(e({ shiftKey: true, deltaX: 40, deltaY: 0 }), false), 0);
  assert.equal(wheelMods(e({ shiftKey: true, deltaX: 0, deltaY: 40 }), false), Mods.SHIFT);
  assert.equal(wheelMods(e({ shiftKey: true, deltaX: 40, deltaY: 0, altKey: true }), true), Mods.OPTION);
  assert.equal(wheelMods(e({ ctrlKey: true, deltaY: 40 }), false), Mods.COMMAND);
});
