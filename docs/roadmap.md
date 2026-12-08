# Roadmap

Ordered by what blocks a first real use. Nothing here is promised. The authoritative list of what
is missing today is the "Current status" section of [deviations.md](deviations.md).

## 1. Before anyone relies on input

| Step | Why it is first |
|---|---|
| Run `scripts/test-input.sh` on a Mac with Accessibility and event posting granted, signed app | so far run on one development host with a signed development build only (`docs/testing.md`); the installed app under launchd, other Macs and other macOS versions are untested (uncertainty register items 1 to 5, 8, 13 to 16 of the design) |
| Extend the self-test where its conclusions are wider than its samples: the authentication envelope tested with and without, drag, key-up pairing, modifier flags on clicks | the capability profile it writes decides how production input is sent |
| Manual check: lock the screen while a client is connected | implemented fail-closed, never run against a real lock |
| Install path end to end: identity, `make-app.sh`, `install.sh`, grants surviving a rebuild and a LaunchAgent start | scripts were only run dry |

## 2. Missing parts of the 0.1 design

- Status item with "Pause input", takeover indicator and "test password in use"; the setup window.
- Power assertion while a client is connected, and `--wake-display-on-connect`.
- Layer 2 input (AppKit-synthesised events) for targets that do not accept the background path.
- The pasteboard text fallback (`--allow-pasteboard-text`), with preservation of the owner's
  clipboard.
- `doctor`: signature, designated requirement, LaunchAgent and grants of the installed bundle.
- A tool that writes target profiles; re-reading the keyboard layout when the input source changes;
  shortcut tables for the Command and Control layers of non-US layouts.
- Toolbar controls for frame rate, bitrate and scale.

## 3. Wider testing

- A Firefox-engine run and Windows browsers (H.264 decode, CSP, WebDriver BiDi automation).
- A real Windows IME.
- Real Caddy with TLS, and a VPN path.
- A second display, display reconfiguration, a target that moves between displays.
- Targets other than the test app: an AppKit app, a Chromium-based app, a Qt app.
- File transfer outside the test setup (`docs/transfer.md` T11.5): pasting uploads into Finder,
  TextEdit and a Qt app; copying out of a real sandboxed target, with and without Full Disk Access;
  the installed app's clipboard privacy setting; Safari and Firefox clipboard writes; large uploads
  through Caddy; the Windows client once its download handler allows the transfer links (T13).

## 4. Later

Audio. Continuous clipboard sync (one-shot transfer in both directions exists: `docs/transfer.md`);
for transfer, directories, drag out of the stream and resumable uploads. Multi-line paste.
Cursor shapes. Hover on the background path. Dirty-rectangle JPEG. Multi-display. Other Spaces and
native full screen. Reading the system's symbolic-hotkey table instead of a built-in list. Touch
input. A Developer ID release. The Keyboard Lock API in the browser. Per-client encoders.
