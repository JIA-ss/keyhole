// Chord translation for a browser keyboard event (design 9.6, docs/keys.md).
// Mac clients map 1:1. On Windows/Linux the table below runs first, then the generic swap
// (Ctrl -> Command, Alt -> Option). Pure module.

import { Mods, singleScalarLower } from './proto.js';
import { VK, vkForCode, vkForUSChar } from './keymap.js';

const { SHIFT, CONTROL, OPTION, COMMAND } = Mods;

// ev: { code, key, shiftKey, ctrlKey, altKey, metaKey }
// Returns { vk, mods, ch? } or null when the key must not be sent (Windows key held, or no usable key code).
export function translateKey(ev, isMac) {
  const ch = singleScalarLower(ev.key);
  let vk = vkForCode(ev.code);
  if (vk === undefined && ch !== undefined) vk = vkForUSChar(ch) ?? 0;
  if (vk === undefined) return null;

  const shift = ev.shiftKey ? SHIFT : 0;
  if (isMac) {
    const mods = shift | (ev.ctrlKey ? CONTROL : 0) | (ev.altKey ? OPTION : 0) | (ev.metaKey ? COMMAND : 0);
    return withCh({ vk, mods }, ch);
  }

  if (ev.metaKey) return null; // the Windows key is never sent
  const opt = ev.altKey ? OPTION : 0;
  const ctrl = !!ev.ctrlKey;

  switch (ev.code) {
    case 'Home':
      return { vk: ctrl ? VK.UP : VK.LEFT, mods: COMMAND | shift | opt };
    case 'End':
      return { vk: ctrl ? VK.DOWN : VK.RIGHT, mods: COMMAND | shift | opt };
    case 'ArrowLeft':
    case 'ArrowRight':
    case 'Backspace':
    case 'Delete':
      if (ctrl) return { vk, mods: OPTION | shift };
      break;
    default:
      break;
  }
  if (ctrl && !ev.altKey && ch === 'y') return { vk: VK.Z, mods: COMMAND | SHIFT, ch: 'z' };

  return withCh({ vk, mods: shift | (ctrl ? COMMAND : 0) | opt }, ch);
}

function withCh(out, ch) {
  if (ch !== undefined) out.ch = ch;
  return out;
}

// Modifier bits for pointer and wheel events. They are advisory (the server rebuilds the flags),
// but the generic swap is applied so Ctrl+click on a PC means Command+click on the Mac.
export function pointerMods(ev, isMac) {
  const shift = ev.shiftKey ? SHIFT : 0;
  if (isMac) return shift | (ev.ctrlKey ? CONTROL : 0) | (ev.altKey ? OPTION : 0) | (ev.metaKey ? COMMAND : 0);
  return shift | (ev.ctrlKey ? COMMAND : 0) | (ev.altKey ? OPTION : 0);
}

export function detectMac(nav) {
  if (!nav) return false;
  const p = (nav.userAgentData && nav.userAgentData.platform) || nav.platform || '';
  if (/mac|iphone|ipad|ipod/i.test(p)) return true;
  return /Macintosh|Mac OS X/i.test(nav.userAgent || '');
}
