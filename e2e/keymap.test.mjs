// Web/keymap.js and Web/winkeys.js: key codes and the non-Mac chord translation table
// (docs/design.md 9.6). Pure tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { VK, vkForCode, vkForUSChar, isModifier, isNeverSent } from '../Web/keymap.js';
import { translateKey, pointerMods, detectMac } from '../Web/winkeys.js';
import { Mods } from '../Web/proto.js';

const { SHIFT, CONTROL, OPTION, COMMAND } = Mods;
const ev = (code, key, m = '') => ({
  code, key,
  shiftKey: m.includes('S'), ctrlKey: m.includes('C'), altKey: m.includes('A'), metaKey: m.includes('M'),
});

test('keymap: macOS virtual key codes for the named keys', () => {
  const expected = {
    Enter: 36, Tab: 48, Space: 49, Backspace: 51, Escape: 53, Delete: 117, Home: 115, End: 119, PageUp: 116, PageDown: 121,
    ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126, NumpadEnter: 76,
    F1: 122, F2: 120, F3: 99, F4: 118, F5: 96, F6: 97, F7: 98, F8: 100, F9: 101, F10: 109, F11: 103, F12: 111,
    F13: 105, F14: 107, F15: 113, F16: 106, F17: 64, F18: 79, F19: 80, F20: 90,
    CapsLock: 57, ContextMenu: 110, Insert: 114,
  };
  for (const [code, vk] of Object.entries(expected)) assert.equal(vkForCode(code), vk, code);
});

test('keymap: ANSI letter, digit and punctuation positions', () => {
  const letters = { A: 0, S: 1, D: 2, F: 3, H: 4, G: 5, Z: 6, X: 7, C: 8, V: 9, B: 11, Q: 12, W: 13, E: 14, R: 15, Y: 16, T: 17,
                    O: 31, U: 32, I: 34, P: 35, L: 37, J: 38, K: 40, N: 45, M: 46 };
  for (const [l, vk] of Object.entries(letters)) {
    assert.equal(vkForCode(`Key${l}`), vk, l);
    assert.equal(vkForUSChar(l.toLowerCase()), vk, l);
  }
  const digits = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25];
  digits.forEach((vk, d) => {
    assert.equal(vkForCode(`Digit${d}`), vk);
    assert.equal(vkForUSChar(String(d)), vk);
  });
  const punct = { Minus: 27, Equal: 24, BracketLeft: 33, BracketRight: 30, Backslash: 42, Semicolon: 41, Quote: 39,
                  Comma: 43, Period: 47, Slash: 44, Backquote: 50 };
  for (const [code, vk] of Object.entries(punct)) assert.equal(vkForCode(code), vk, code);
  const pad = { Numpad0: 82, Numpad1: 83, Numpad2: 84, Numpad3: 85, Numpad4: 86, Numpad5: 87, Numpad6: 88, Numpad7: 89,
                Numpad8: 91, Numpad9: 92, NumpadDecimal: 65, NumpadMultiply: 67, NumpadAdd: 69, NumpadSubtract: 78, NumpadDivide: 75 };
  for (const [code, vk] of Object.entries(pad)) assert.equal(vkForCode(code), vk, code);
  assert.equal(vkForUSChar('+'), 24);
  assert.equal(vkForUSChar('?'), 44);
  assert.equal(vkForUSChar(' '), 49);
  assert.equal(vkForUSChar('é'), undefined);
});

test('keymap: every mapped key code fits the wire range 0..127 and unknown codes are undefined', () => {
  for (const vk of Object.values(VK)) assert.ok(Number.isInteger(vk) && vk >= 0 && vk <= 127);
  assert.equal(vkForCode(''), undefined);
  assert.equal(vkForCode('BrowserBack'), undefined);
  assert.equal(vkForCode('toString'), undefined);
  assert.equal(vkForCode('__proto__'), undefined);
});

test('keymap: modifier keys are never key events', () => {
  for (const code of ['ShiftLeft', 'ShiftRight', 'ControlLeft', 'ControlRight', 'AltLeft', 'AltRight', 'MetaLeft', 'MetaRight', 'CapsLock']) {
    assert.equal(isModifier(code, ''), true, code);
  }
  assert.equal(isModifier('', 'AltGraph'), true);
  assert.equal(isModifier('', 'Meta'), true);
  assert.equal(isModifier('KeyA', 'a'), false);
  assert.equal(isModifier('Enter', 'Enter'), false);
});

test('keymap: keys the server always denies stay with the browser', () => {
  for (const code of ['F1', 'F5', 'F11', 'F12', 'F20', 'CapsLock', 'ContextMenu', 'Insert', 'NumLock', 'AudioVolumeUp', 'AudioVolumeMute', 'Lang1', 'Lang2']) {
    assert.equal(isNeverSent(vkForCode(code)), true, code);
  }
  for (const vk of [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]) assert.equal(isNeverSent(vk), true, String(vk));
  for (const code of ['Enter', 'Escape', 'Tab', 'Backspace', 'Delete', 'ArrowLeft', 'Home', 'PageDown', 'KeyA', 'Space']) {
    assert.equal(isNeverSent(vkForCode(code)), false, code);
  }
});

test('winkeys: Mac clients map modifiers 1:1', () => {
  assert.deepEqual(translateKey(ev('KeyA', 'a', 'M'), true), { vk: 0, mods: COMMAND, ch: 'a' });
  assert.deepEqual(translateKey(ev('KeyA', 'a', 'C'), true), { vk: 0, mods: CONTROL, ch: 'a' });
  assert.deepEqual(translateKey(ev('KeyZ', 'Z', 'MS'), true), { vk: 6, mods: COMMAND | SHIFT, ch: 'z' });
  assert.deepEqual(translateKey(ev('ArrowLeft', 'ArrowLeft', 'A'), true), { vk: 123, mods: OPTION });
  assert.deepEqual(translateKey(ev('Home', 'Home', ''), true), { vk: 115, mods: 0 });
  assert.deepEqual(translateKey(ev('Enter', 'Enter', 'M'), true), { vk: 36, mods: COMMAND });
});

test('winkeys: the Windows/Linux table of design 9.6', () => {
  const t = (code, key, m) => translateKey(ev(code, key, m), false);
  // Home / End (+Shift) -> Cmd+Left / Cmd+Right (+Shift)
  assert.deepEqual(t('Home', 'Home', ''), { vk: VK.LEFT, mods: COMMAND });
  assert.deepEqual(t('End', 'End', ''), { vk: VK.RIGHT, mods: COMMAND });
  assert.deepEqual(t('Home', 'Home', 'S'), { vk: VK.LEFT, mods: COMMAND | SHIFT });
  assert.deepEqual(t('End', 'End', 'S'), { vk: VK.RIGHT, mods: COMMAND | SHIFT });
  // Ctrl+Home / Ctrl+End (+Shift) -> Cmd+Up / Cmd+Down (+Shift)
  assert.deepEqual(t('Home', 'Home', 'C'), { vk: VK.UP, mods: COMMAND });
  assert.deepEqual(t('End', 'End', 'C'), { vk: VK.DOWN, mods: COMMAND });
  assert.deepEqual(t('Home', 'Home', 'CS'), { vk: VK.UP, mods: COMMAND | SHIFT });
  assert.deepEqual(t('End', 'End', 'CS'), { vk: VK.DOWN, mods: COMMAND | SHIFT });
  // Ctrl+Left / Ctrl+Right (+Shift) -> Opt+Left / Opt+Right (+Shift)
  assert.deepEqual(t('ArrowLeft', 'ArrowLeft', 'C'), { vk: VK.LEFT, mods: OPTION });
  assert.deepEqual(t('ArrowRight', 'ArrowRight', 'C'), { vk: VK.RIGHT, mods: OPTION });
  assert.deepEqual(t('ArrowLeft', 'ArrowLeft', 'CS'), { vk: VK.LEFT, mods: OPTION | SHIFT });
  assert.deepEqual(t('ArrowRight', 'ArrowRight', 'CS'), { vk: VK.RIGHT, mods: OPTION | SHIFT });
  // Ctrl+Backspace / Ctrl+Delete -> Opt+Backspace / Opt+Delete
  assert.deepEqual(t('Backspace', 'Backspace', 'C'), { vk: VK.BACKSPACE, mods: OPTION });
  assert.deepEqual(t('Delete', 'Delete', 'C'), { vk: VK.FORWARD_DELETE, mods: OPTION });
  // Ctrl+Y -> Cmd+Shift+Z
  assert.deepEqual(t('KeyY', 'y', 'C'), { vk: VK.Z, mods: COMMAND | SHIFT, ch: 'z' });
  // any other Ctrl+key -> Cmd+key; Ctrl+Enter becomes Cmd+Return
  assert.deepEqual(t('KeyA', 'a', 'C'), { vk: VK.A, mods: COMMAND, ch: 'a' });
  assert.deepEqual(t('KeyZ', 'Z', 'CS'), { vk: VK.Z, mods: COMMAND | SHIFT, ch: 'z' });
  assert.deepEqual(t('Enter', 'Enter', 'C'), { vk: VK.RETURN, mods: COMMAND });
  assert.deepEqual(t('ArrowUp', 'ArrowUp', 'C'), { vk: VK.UP, mods: COMMAND });
  // Alt+key -> Opt+key
  assert.deepEqual(t('ArrowLeft', 'ArrowLeft', 'A'), { vk: VK.LEFT, mods: OPTION });
  assert.deepEqual(t('Enter', 'Enter', 'A'), { vk: VK.RETURN, mods: OPTION });
  assert.deepEqual(t('Backspace', 'Backspace', 'A'), { vk: VK.BACKSPACE, mods: OPTION });
  // plain keys are unchanged
  assert.deepEqual(t('ArrowLeft', 'ArrowLeft', ''), { vk: VK.LEFT, mods: 0 });
  assert.deepEqual(t('Backspace', 'Backspace', 'S'), { vk: VK.BACKSPACE, mods: SHIFT });
  // the Windows key is never sent
  assert.equal(t('KeyD', 'd', 'M'), null);
  assert.equal(t('ArrowLeft', 'ArrowLeft', 'M'), null);
});

test('winkeys: layout chords follow the character, not the key position', () => {
  // AZERTY: the key that types "a" sits at the US "Q" position. Ctrl+A must stay "a" (select all).
  assert.deepEqual(translateKey(ev('KeyQ', 'a', 'C'), false), { vk: VK.Q, mods: COMMAND, ch: 'a' });
  assert.deepEqual(translateKey(ev('KeyQ', 'a', 'M'), true), { vk: VK.Q, mods: COMMAND, ch: 'a' });
  // QWERTZ: Ctrl+Y typed on the US "Z" position is still redo.
  assert.deepEqual(translateKey(ev('KeyZ', 'y', 'C'), false), { vk: VK.Z, mods: COMMAND | SHIFT, ch: 'z' });
  // No usable code (virtual keyboards): the US position of the character is used as vk.
  assert.deepEqual(translateKey(ev('', 'f', 'C'), false), { vk: VK.F, mods: COMMAND, ch: 'f' });
  assert.deepEqual(translateKey(ev('', 'é', 'C'), false), { vk: 0, mods: COMMAND, ch: 'é' });
  assert.equal(translateKey(ev('', 'Unidentified', 'C'), false), null);
});

test('winkeys: pointer modifiers use the generic swap on non-Mac clients', () => {
  assert.equal(pointerMods(ev('', '', 'C'), false), COMMAND);
  assert.equal(pointerMods(ev('', '', 'A'), false), OPTION);
  assert.equal(pointerMods(ev('', '', 'SM'), false), SHIFT);
  assert.equal(pointerMods(ev('', '', 'SCAM'), true), SHIFT | CONTROL | OPTION | COMMAND);
});

test('winkeys: platform detection', () => {
  assert.equal(detectMac({ platform: 'MacIntel', userAgent: '' }), true);
  assert.equal(detectMac({ userAgentData: { platform: 'macOS' }, platform: '', userAgent: '' }), true);
  assert.equal(detectMac({ platform: 'Win32', userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' }), false);
  assert.equal(detectMac({ platform: 'Linux x86_64', userAgent: 'X11; Linux' }), false);
  assert.equal(detectMac({ platform: '', userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)' }), true);
  assert.equal(detectMac(undefined), false);
});
