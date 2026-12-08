# Keys, chords and text

How a key pressed in the browser becomes (or does not become) a key in the target app. The rules
are section 9.2 and 9.6 of `docs/design.md`; the code is `Web/input.js`, `Web/winkeys.js`,
`Web/keymap.js` on the browser side and `KeyPolicy`, `LayoutMap` on the Mac.

## Two paths

| What you do | How it travels | Why |
|---|---|---|
| type characters, also through an IME, or paste | as **text** (`text` message), once it is committed | the Mac receives the characters themselves, independent of both keyboard layouts |
| press a key that is not a character (arrows, Return, Escape, Backspace, Tab...) or a combination with Ctrl, Alt or Command | as a **key** (`k` message) with the character it stands for | macOS matches shortcuts by character, so Ctrl+A on an AZERTY keyboard is "a" (select all), wherever that key sits |

A key that is a character is looked up in the Mac's current keyboard layout; Shift is added when
that layout needs it. Modifier keys on their own are never sent.

## Windows and Linux keyboards

On a Mac, modifiers go through unchanged. Elsewhere this table is applied first, then the general
rule "Ctrl means Command, Alt means Option":

| You press | The Mac receives |
|---|---|
| Home / End (also with Shift) | Cmd+Left / Cmd+Right: start / end of line |
| Ctrl+Home / Ctrl+End (also with Shift) | Cmd+Up / Cmd+Down: start / end of document |
| Ctrl+Left / Ctrl+Right (also with Shift) | Opt+Left / Opt+Right: word by word |
| Ctrl+Backspace / Ctrl+Delete | Opt+Backspace / Opt+Delete: delete a word |
| Ctrl+Y | Cmd+Shift+Z: redo |
| any other Ctrl+key | Cmd+key (so Ctrl+Enter is Cmd+Return, Ctrl+A is Cmd+A, Ctrl+Z is Cmd+Z) |
| Alt+key | Opt+key |
| the Windows key, with anything | never sent |
| AltGr+key | the character it types, as text; AltGr is never a chord |

On a Mac keyboard, Option+key that types a character is sent as that character (text), not as an
Option chord; with Command or Control it stays a chord.

Pointer events use only the general rule (Ctrl+click on a PC is Command+click), and the Mac only
honours it with `--allow-pointer-mods`.

## What the Mac accepts

In this order; the first rule that matches decides.

1. **Never**: CapsLock, Fn/Globe, F1 to F20, the context-menu key, Help/Insert, volume keys,
   Eisu/Kana, the ISO section key, keypad Clear. The browser does not even send these, so they keep
   their meaning in your browser (F5, F11, F12).
2. **Always**: a key with no modifier other than Shift.
3. **Hard-denied, no option opens these** (system shortcuts): Cmd+Space, Ctrl+Space and their
   variants; Cmd+Tab, Cmd+` (also with Shift); Cmd+Opt+Esc; Ctrl+Cmd+Q, Cmd+Shift+Q;
   Cmd+Shift+3/4/5/6 and the Ctrl variants (screenshots); Ctrl+arrows and Ctrl+digits (Mission
   Control, Spaces); Cmd+Opt+D (Dock); Ctrl+Cmd+F (full screen); any combination with an F-key.
   The check looks at the character, at the key position, and at the modifiers the event will
   really carry after the layout lookup.
4. **Allowed by default**: Cmd+A, Cmd+Z, Cmd+Shift+Z, Cmd+F, Cmd+G, Cmd+Return, Opt+Return,
   Cmd+arrows, Opt+arrows (both also with Shift), Opt+Backspace, Cmd+Backspace, Opt+Delete, Cmd+=,
   Cmd+-, Cmd+0. `--allow-chord Cmd+K` adds one (repeatable).
5. **Only with their own option**: Cmd+V (`--allow-paste`), Cmd+C and Cmd+X (`--allow-copy`),
   Ctrl+Return (`--allow-right-click`).
6. **Everything else is refused**; the page shows a short notice ("shortcut not allowed").

This is best-effort blocking of known default shortcuts. Shortcuts the Mac's owner customised are
not known to Keyhole.

While the focused window of the target is a file dialog, a full-display overlay or not yet
classified, only Escape passes.

A key that went down always gets its up: releases are not subject to these rules.

## Copy and paste

- **Paste (Ctrl+V / Cmd+V in the browser)** pastes the clipboard of the computer you sit at; the
  text travels as typed text. Line breaks and tabs are removed (no multi-line text in 0.1), and a
  paste longer than 4096 UTF-16 units is cut with a notice.
- With `--allow-paste`, a toolbar switch chooses between that and the Mac's own clipboard (Cmd+V on
  the Mac).
- **Copy and cut** send nothing unless the owner passed `--allow-copy`; the page shows a hint. With
  it, Cmd+C/Cmd+X act on the Mac's clipboard, which does not travel to your computer unless the
  owner also passed `--allow-clipboard-out` (then what the app copies right after your input is
  offered on the page; `docs/transfer.md`).
- **Pasting files or pictures** (with `--allow-upload`) uploads them and pastes them on the Mac with
  a Cmd+V of Keyhole's own; that Cmd+V does not need `--allow-paste`. A paste that carries text and
  only pictures (a spreadsheet cell, a word-processor selection) stays a text paste. With
  `--allow-paste` and the toolbar switch on "Mac", Cmd+V goes to the Mac as before and nothing is
  uploaded.

## Text rules

During IME composition the viewer keeps the preedit text near the last point clicked in the
remote picture. Resizing the viewer or scrolling in 1:1 mode repositions that text within the
visible viewport. Keyhole receives no caret coordinates from the remote application.

Removed from text: control characters, line breaks and tabs, U+2028/U+2029, the private-use range
U+F700 to U+F8FF (AppKit reads those as function keys), lone surrogates. Text that is empty
afterwards is refused. Long text is typed in pieces of at most 16 UTF-16 units, never splitting a
character.

## Cannot be intercepted by a web page

Ctrl+W, Ctrl+T, Ctrl+N, Ctrl+Tab, Alt+F4, Alt+Tab, the Windows key and whatever else the browser or
the operating system on your side reserves. They act on your computer and never reach the Mac.

## Verification

Browser regression tests exercise composition with synthetic IME events. The manual run against
native WeChat 4.x covered Chinese text in its search field, Backspace and Escape. See the
[native application measurements](deviations.md#measured-with-a-real-target-wechat-4x-for-macos-qt-after-the-first-release).
A physical non-US keyboard and the Windows IME candidate popup still need hands-on verification.
