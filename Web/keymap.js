// KeyboardEvent.code -> macOS virtual key code (design 9.6).
// The value is authoritative only for non-character keys; for character keys the server
// resolves the key code from `ch` under the Mac's own layout. Pure module.

export const VK = Object.freeze({
  A: 0, S: 1, D: 2, F: 3, H: 4, G: 5, Z: 6, X: 7, C: 8, V: 9, ISO_SECTION: 10, B: 11, Q: 12, W: 13, E: 14, R: 15,
  Y: 16, T: 17, N1: 18, N2: 19, N3: 20, N4: 21, N6: 22, N5: 23, EQUAL: 24, N9: 25, N7: 26, MINUS: 27, N8: 28, N0: 29,
  RIGHT_BRACKET: 30, O: 31, U: 32, LEFT_BRACKET: 33, I: 34, P: 35, RETURN: 36, L: 37, J: 38, QUOTE: 39, K: 40,
  SEMICOLON: 41, BACKSLASH: 42, COMMA: 43, SLASH: 44, N: 45, M: 46, PERIOD: 47, TAB: 48, SPACE: 49, GRAVE: 50,
  BACKSPACE: 51, ESCAPE: 53, RIGHT_COMMAND: 54, COMMAND: 55, SHIFT: 56, CAPS_LOCK: 57, OPTION: 58, CONTROL: 59,
  RIGHT_SHIFT: 60, RIGHT_OPTION: 61, RIGHT_CONTROL: 62, FN: 63, F17: 64, KP_DECIMAL: 65, KP_MULTIPLY: 67, KP_PLUS: 69,
  KP_CLEAR: 71, VOLUME_UP: 72, VOLUME_DOWN: 73, MUTE: 74, KP_DIVIDE: 75, KP_ENTER: 76, KP_MINUS: 78, F18: 79, F19: 80,
  KP_EQUALS: 81, KP0: 82, KP1: 83, KP2: 84, KP3: 85, KP4: 86, KP5: 87, KP6: 88, KP7: 89, F20: 90, KP8: 91, KP9: 92,
  JIS_YEN: 93, JIS_UNDERSCORE: 94, JIS_KP_COMMA: 95, F5: 96, F6: 97, F7: 98, F3: 99, F8: 100, F9: 101, JIS_EISU: 102,
  F11: 103, JIS_KANA: 104, F13: 105, F16: 106, F14: 107, F10: 109, CONTEXT_MENU: 110, F12: 111, F15: 113, HELP: 114,
  HOME: 115, PAGE_UP: 116, FORWARD_DELETE: 117, F4: 118, END: 119, F2: 120, PAGE_DOWN: 121, F1: 122, LEFT: 123,
  RIGHT: 124, DOWN: 125, UP: 126,
});

const CODE_TO_VK = Object.freeze({
  KeyA: VK.A, KeyB: VK.B, KeyC: VK.C, KeyD: VK.D, KeyE: VK.E, KeyF: VK.F, KeyG: VK.G, KeyH: VK.H, KeyI: VK.I,
  KeyJ: VK.J, KeyK: VK.K, KeyL: VK.L, KeyM: VK.M, KeyN: VK.N, KeyO: VK.O, KeyP: VK.P, KeyQ: VK.Q, KeyR: VK.R,
  KeyS: VK.S, KeyT: VK.T, KeyU: VK.U, KeyV: VK.V, KeyW: VK.W, KeyX: VK.X, KeyY: VK.Y, KeyZ: VK.Z,
  Digit0: VK.N0, Digit1: VK.N1, Digit2: VK.N2, Digit3: VK.N3, Digit4: VK.N4, Digit5: VK.N5, Digit6: VK.N6,
  Digit7: VK.N7, Digit8: VK.N8, Digit9: VK.N9,
  Minus: VK.MINUS, Equal: VK.EQUAL, BracketLeft: VK.LEFT_BRACKET, BracketRight: VK.RIGHT_BRACKET,
  Backslash: VK.BACKSLASH, Semicolon: VK.SEMICOLON, Quote: VK.QUOTE, Comma: VK.COMMA, Period: VK.PERIOD,
  Slash: VK.SLASH, Backquote: VK.GRAVE, IntlBackslash: VK.ISO_SECTION, IntlYen: VK.JIS_YEN, IntlRo: VK.JIS_UNDERSCORE,
  Enter: VK.RETURN, Tab: VK.TAB, Space: VK.SPACE, Backspace: VK.BACKSPACE, Escape: VK.ESCAPE, Delete: VK.FORWARD_DELETE,
  Home: VK.HOME, End: VK.END, PageUp: VK.PAGE_UP, PageDown: VK.PAGE_DOWN,
  ArrowLeft: VK.LEFT, ArrowRight: VK.RIGHT, ArrowUp: VK.UP, ArrowDown: VK.DOWN,
  Insert: VK.HELP, ContextMenu: VK.CONTEXT_MENU, Help: VK.HELP,
  Numpad0: VK.KP0, Numpad1: VK.KP1, Numpad2: VK.KP2, Numpad3: VK.KP3, Numpad4: VK.KP4, Numpad5: VK.KP5,
  Numpad6: VK.KP6, Numpad7: VK.KP7, Numpad8: VK.KP8, Numpad9: VK.KP9,
  NumpadDecimal: VK.KP_DECIMAL, NumpadMultiply: VK.KP_MULTIPLY, NumpadAdd: VK.KP_PLUS, NumpadSubtract: VK.KP_MINUS,
  NumpadDivide: VK.KP_DIVIDE, NumpadEnter: VK.KP_ENTER, NumpadEqual: VK.KP_EQUALS, NumpadComma: VK.JIS_KP_COMMA,
  NumLock: VK.KP_CLEAR,
  F1: VK.F1, F2: VK.F2, F3: VK.F3, F4: VK.F4, F5: VK.F5, F6: VK.F6, F7: VK.F7, F8: VK.F8, F9: VK.F9, F10: VK.F10,
  F11: VK.F11, F12: VK.F12, F13: VK.F13, F14: VK.F14, F15: VK.F15, F16: VK.F16, F17: VK.F17, F18: VK.F18,
  F19: VK.F19, F20: VK.F20,
  Lang1: VK.JIS_KANA, Lang2: VK.JIS_EISU, KanaMode: VK.JIS_KANA,
  AudioVolumeUp: VK.VOLUME_UP, AudioVolumeDown: VK.VOLUME_DOWN, AudioVolumeMute: VK.MUTE,
  CapsLock: VK.CAPS_LOCK, Fn: VK.FN,
  ShiftLeft: VK.SHIFT, ShiftRight: VK.RIGHT_SHIFT, ControlLeft: VK.CONTROL, ControlRight: VK.RIGHT_CONTROL,
  AltLeft: VK.OPTION, AltRight: VK.RIGHT_OPTION, MetaLeft: VK.COMMAND, MetaRight: VK.RIGHT_COMMAND,
  OSLeft: VK.COMMAND, OSRight: VK.RIGHT_COMMAND,
});

// Virtual key for a `code`, or undefined when the code is unknown (empty on some virtual keyboards).
export function vkForCode(code) {
  return Object.hasOwn(CODE_TO_VK, code) ? CODE_TO_VK[code] : undefined;
}

const MODIFIER_CODES = new Set([
  'ShiftLeft', 'ShiftRight', 'ControlLeft', 'ControlRight', 'AltLeft', 'AltRight', 'MetaLeft', 'MetaRight',
  'OSLeft', 'OSRight', 'CapsLock', 'Fn', 'FnLock',
]);
const MODIFIER_KEYS = new Set([
  'Shift', 'Control', 'Alt', 'AltGraph', 'Meta', 'OS', 'CapsLock', 'Fn', 'FnLock', 'Hyper', 'Super', 'Symbol',
  'SymbolLock', 'NumLock', 'ScrollLock',
]);

// Modifier keys never travel as key events: modifiers exist on the wire only as `mods` bits.
export function isModifier(code, key) {
  return MODIFIER_CODES.has(code) || MODIFIER_KEYS.has(key);
}

// Key codes the server denies unconditionally (design 9.2 step 1). The client leaves these to
// the browser instead of swallowing them, so F5, F11, F12 and the menu key keep working locally.
const NEVER_SENT = new Set([
  VK.CAPS_LOCK, VK.FN, VK.ISO_SECTION, VK.KP_CLEAR, VK.VOLUME_UP, VK.VOLUME_DOWN, VK.MUTE, VK.JIS_EISU, VK.JIS_KANA,
  VK.CONTEXT_MENU, VK.HELP,
  VK.F1, VK.F2, VK.F3, VK.F4, VK.F5, VK.F6, VK.F7, VK.F8, VK.F9, VK.F10, VK.F11, VK.F12, VK.F13, VK.F14, VK.F15,
  VK.F16, VK.F17, VK.F18, VK.F19, VK.F20,
  VK.SHIFT, VK.RIGHT_SHIFT, VK.CONTROL, VK.RIGHT_CONTROL, VK.OPTION, VK.RIGHT_OPTION, VK.COMMAND, VK.RIGHT_COMMAND,
]);
export function isNeverSent(vk) {
  return NEVER_SENT.has(vk);
}

// US-layout position of a character. Used only when `code` is missing; the server still decides
// from `ch`, so this merely supplies a plausible in-range `vk`.
const US_CHAR_TO_VK = (() => {
  const m = new Map();
  const rows = [
    ['abcdefghijklmnopqrstuvwxyz', [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]],
    ['0123456789', [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]],
    [')!@#$%^&*(', [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]],
    ['-=[]\\;\',./`', [27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50]],
    ['_+{}|:"<>?~', [27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50]],
    [' ', [49]],
  ];
  for (const [chars, vks] of rows) [...chars].forEach((c, i) => m.set(c, vks[i]));
  return m;
})();
export function vkForUSChar(ch) {
  return US_CHAR_TO_VK.get(ch);
}
