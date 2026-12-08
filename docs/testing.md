# Testing

Four tiers, separated by what they are allowed to touch. The first two need no permission and
are what "the tests pass" means in this repository; the other two need macOS permissions and say so
when they are missing.

## Safety rules of every test

- The only application a test starts, captures or sends input to is the repository's own
  `KeyholeFixture` (or a window the test code creates). `keyhole selftest` refuses other targets.
- Servers listen on `127.0.0.1` only, on ports chosen at random; state lives in a temporary
  directory (`KEYHOLE_STATE_DIR`), never in the real support directory.
- Nothing asks for a permission: permissions are read, and a missing one is a skip or a clear exit.
- No test reads or writes the Mac's general pasteboard. The transfer tests give the server
  (`--test-pasteboard`) and the fixture (`--pasteboard`) a named pasteboard of their own; tier 3
  compares the general pasteboard's change count (a number, no content) before and after.
- No input event is posted outside tier 3.
- Pictures written by tests (`e2e/artifacts/`, git-ignored) show the fixture or the test pattern.

## The tiers

| Tier | Command | Needs | What it proves |
|---|---|---|---|
| 1 | `swift test` | nothing | every pure rule (wire codecs, WebSocket framing, strict HTTP parser, Host policy and request classes, limiter lanes and device marker, sessions, key and pointer policy, text sanitising, input queue, geometry, flow control, rate adaptation, mask planning, restart budget); the Hub with fake sources; encoders on synthetic buffers; input backends with a poster that only records; log redaction; that the embedded web client matches `Web/`; transfer: wire vectors (read from `docs/transfer.md` T4.5), names, the head-first parser, the upload and download routes, the store, the clipboard watcher against an in-memory pasteboard, the pasteboard swap against a named one |
| 1b | `node --test e2e/` | Node 22+, a built `keyhole` (`swift build`) | the browser client's pure code with fakes; the real server over HTTP and WebSocket with the test pattern (sign-in, cookies, Host/Origin rules, parser strictness, deadlines, limits, reconnect, floods); the server behind the in-repo proxy; the shell scripts as far as they run without a keychain or launchd; transfer (`e2e/transfer.test.mjs`): both routes with every refusal, quota, prune, tokens, the paste swap and restore, clip offers, behind the proxy |
| 1b, browser | `KEYHOLE_BROWSER=1 node --test e2e/client-browser.test.mjs e2e/server-browser.test.mjs e2e/server-proxy.test.mjs e2e/review-client-browser.test.mjs e2e/client-transfer-browser.test.mjs e2e/transfer-browser.test.mjs` | Chrome or Chromium | the real page in headless Chrome: CSP, both codecs against a scripted server, pointer/wheel/keyboard/IME capture at device scale factors 1, 1.25 and 2, the sign-in form, expiry, reconnect; transfer: paste and drop uploads, clipboard writes through a stub (the system clipboard is never touched), downloads, against the scripted server and against the real one; the page under an embedding host that refuses clipboard writes and cancels downloads (`docs/transfer.md` T13) |
| 2 | `scripts/test-capture.sh` | Screen Recording for the program that runs it, `ffmpeg`, `ffprobe`, Chrome (`--no-browser` to leave it out) | the real capture path against `KeyholeFixture`: both codecs with pixel checks, geometry changes, the overlay mask and its removal, the picture of a mask refresh, idle streams, rate adaptation through a throttled proxy, the page's canvas in headless Chrome |
| 2, extra | `KEYHOLE_CAPTURE=1 node --test e2e/review-ackdelay.test.mjs` (run it alone) | as tier 2 | sparse frames on a slow but healthy link keep their bitrate |
| 3 | `scripts/test-input.sh` | additionally Accessibility and event posting | part 1 (dry, Screen Recording only): the whole input stage against the fixture with a poster that records and posts nothing. Part 2: real events, addressed to the fixture's process only; `keyhole selftest --input` writes the capability report. Both parts run `e2e/transfer-input.test.mjs`: uploads pasted into the fixture with the internal Cmd+V, and the fixture's Copy (button and Cmd+C) offered to the client |

Exit codes of the scripts: `0` passed, `77` skipped because a permission is missing (the line
`SKIPPED: Accessibility not granted` says which), `2` a tool is missing, `3` screen capture is not
available.

Opt-in tests that are not enabled report themselves as skipped; a plain `node --test e2e/` is
therefore green without a browser and without permissions.

## What has been run, and where

One development host: Mac mini (Apple silicon), macOS 27, one display, Swift 6.4, Node 26, Chrome.
There, a debug build started from a shell has Screen Recording only (its responsible process is the
shell's application). A build signed with the host's local signing identity and started so that it
answers for itself has Screen Recording, Accessibility and event posting; tier 3 part 2 runs with
such a build (`KEYHOLE_BIN` names it).

| | Run there | Not run anywhere |
|---|---|---|
| Debug and release build (`swift build`, `swift build -c release`) | yes | `make-app.sh` with a real identity |
| Tier 1, 1b, 1b browser | yes | |
| Tier 2 | yes | a second display, HDR, display reconfiguration; a real lock, sleep or fast user switch; a minimised or hidden target; a menu of the target; any target other than the fixture; a target with helper processes |
| Tier 3 part 1 (dry) | yes | |
| Tier 3 part 2 (delivery) | yes, with the signed development build: `e2e/input.test.mjs`, `e2e/browser-input.test.mjs`, `e2e/transfer-input.test.mjs`, `selftest --input` | takeover; the activation ladder; the permission prompts of `setup`; the installed app under launchd |
| Packaging | `--dry-run` of the scripts; the `once`-mode checks of `sign.sh` against a throw-away bundle; grants surviving a rebuild re-signed with the same local identity (development build) | `install.sh`; a launchd start |
| Browsers | headless Chrome | Firefox, Safari, any browser on Windows or Linux, a real IME |
| Proxy | the in-repo test proxy over plain HTTP | Caddy, nginx, real TLS, a VPN |
| Transfer | tiers 1 and 1b, both browser files, and tier 3 against the fixture on a named pasteboard | the general pasteboard; any target other than the fixture (Finder, TextEdit, a Qt app); a file inside another app's container; a consent prompt for a protected folder; the installed app's `pasteboard-access`; Firefox and Safari clipboard writes; uploads and downloads through a real proxy; WebView2 and the Windows client |

So: "input goes only to the target" and "the file-panel guard blocks" are confirmed by tier 3 part
2 against the test app on one Mac; "takeover is confined" still rests on unit tests of the rules and
on a recorder in place of the system call. Any other Mac, macOS version or target app needs its own
run.

## Known gaps in the tests themselves

- The self-test has one text sample that crosses the 16-unit chunk boundary (never run); it does
  not test the "authentication envelope" with and without (a failed key row leaves the stored value
  alone); it has no drag, key-up pairing or modifier-flag case. (Roadmap, first block.)
- Taking a mask off a **still** screen is tested in two halves that never met in one run: the rule (`MaskPlanner`, unit tests) and the picture (`mask-refresh` test command in tier 2). On the development host the stream always delivered a frame first, so the automatic refresh never fired by itself; nor did the case "a window's class changes without a redraw", which needs Accessibility.
- A real VideoToolbox encoder failure cannot be provoked; the rebuild and the JPEG fallback are
  tested through a test hook that reports a failure.
- The stream's reaction to the system's "stop sharing" button (error -3817: no restart until every
  viewer has left) has no test at all: the restart budget next to it is unit-tested, the user-stop
  branch is only compiled.
- Numbers in `e2e/artifacts/measurements-*.json` are single-host measurements, not guarantees.
- Transfer: the rule that Keyhole's own posts do not count as local input for clipboard-out
  (`LocalIdle`) is covered by a unit test with a scripted idle counter only; tier 3 runs with
  `--test-hooks`, which overrides the idle time, so a copy made by a real takeover click is not
  exercised. Whether Keyhole's own posts reset the system's idle counter at all is unmeasured.
- Transfer: a pasted picture over 32 MiB decoded is written as PNG only and relies on macOS to offer
  the TIFF form. That rests on the design's probes (`docs/transfer.md` T2.3, W3 and W4); the tests
  check it against an in-memory pasteboard, and no real app was given such a picture.
- Transfer: the stress test for the blocked-open count (`ClipFileOpener`) is probabilistic; the race
  it targets is short and the test can pass on code that still has it.
- Transfer: the system clipboard of the machine that runs headless Chrome is never touched; the
  page's clipboard calls are stubbed, so real browser rules about when a page may write the
  clipboard are not tested.

## Manual checklist before a release

1. Lock the screen while a client is connected: the stream stops, input is refused, nothing of the
   lock screen is sent; unlock: the stream resumes.
2. `scripts/test-input.sh` on a Mac with the grants, signed app.
3. Install with a fresh identity; grant; rebuild; check that the grants hold; log out and in.
4. One target of each kind (AppKit, Chromium-based, Qt), by its owner, with nothing private on
   screen.
5. A Windows browser with a real IME; Firefox.
6. Caddy with a real certificate.
7. With the transfer options, the checklist of `docs/transfer.md` T11.5: `keyhole doctor` of the
   installed app shows `pasteboard-access`; an uploaded file and picture pasted into Finder,
   TextEdit (rich and plain) and a Qt app; text, a picture and a received file copied in a real
   sandboxed target; a file below a protected folder; clipboard writes in Safari and Firefox; an
   upload of the largest allowed size through the proxy.
