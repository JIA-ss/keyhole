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
- No input event is posted outside tier 3.
- Pictures written by tests (`e2e/artifacts/`, git-ignored) show the fixture or the test pattern.

## The tiers

| Tier | Command | Needs | What it proves |
|---|---|---|---|
| 1 | `swift test` | nothing | every pure rule (wire codecs, WebSocket framing, strict HTTP parser, Host policy and request classes, limiter lanes and device marker, sessions, key and pointer policy, text sanitising, input queue, geometry, flow control, rate adaptation, mask planning, restart budget); the Hub with fake sources; encoders on synthetic buffers; input backends with a poster that only records; log redaction; that the embedded web client matches `Web/` |
| 1b | `node --test e2e/` | Node 22+, a built `keyhole` (`swift build`) | the browser client's pure code with fakes; the real server over HTTP and WebSocket with the test pattern (sign-in, cookies, Host/Origin rules, parser strictness, deadlines, limits, reconnect, floods); the server behind the in-repo proxy; the shell scripts as far as they run without a keychain or launchd |
| 1b, browser | `KEYHOLE_BROWSER=1 node --test e2e/client-browser.test.mjs e2e/server-browser.test.mjs e2e/server-proxy.test.mjs e2e/review-client-browser.test.mjs` | Chrome or Chromium | the real page in headless Chrome: CSP, both codecs against a scripted server, pointer/wheel/keyboard/IME capture at device scale factors 1, 1.25 and 2, the sign-in form, expiry, reconnect |
| 2 | `scripts/test-capture.sh` | Screen Recording for the program that runs it, `ffmpeg`, `ffprobe`, Chrome (`--no-browser` to leave it out) | the real capture path against `KeyholeFixture`: both codecs with pixel checks, geometry changes, the overlay mask and its removal, the picture of a mask refresh, idle streams, rate adaptation through a throttled proxy, the page's canvas in headless Chrome |
| 2, extra | `KEYHOLE_CAPTURE=1 node --test e2e/review-ackdelay.test.mjs` (run it alone) | as tier 2 | sparse frames on a slow but healthy link keep their bitrate |
| 3 | `scripts/test-input.sh` | additionally Accessibility and event posting | part 1 (dry, Screen Recording only): the whole input stage against the fixture with a poster that records and posts nothing. Part 2: real events, addressed to the fixture's process only; `keyhole selftest --input` writes the capability report |

Exit codes of the scripts: `0` passed, `77` skipped because a permission is missing (the line
`SKIPPED: Accessibility not granted` says which), `2` a tool is missing, `3` screen capture is not
available.

Opt-in tests that are not enabled report themselves as skipped; a plain `node --test e2e/` is
therefore green without a browser and without permissions.

## What has been run, and where

One development host: Mac mini (Apple silicon), macOS 27, one display, Swift 6.4, Node 26, Chrome.
That host has Screen Recording and **no Accessibility or event-posting grant**.

| | Run there | Not run anywhere |
|---|---|---|
| Debug and release build (`swift build`, `swift build -c release`) | yes | `make-app.sh` with a real identity |
| Tier 1, 1b, 1b browser | yes | |
| Tier 2 | yes | a second display, HDR, display reconfiguration; a real lock, sleep or fast user switch; a minimised or hidden target; a menu of the target; any target other than the fixture; a target with helper processes |
| Tier 3 part 1 (dry) | yes | |
| **Tier 3 part 2 (delivery)** | **no: skipped with exit code 77** | every real event post; every Accessibility call of the panel guard; the activation ladder; takeover; `selftest --input`; the permission prompts of `setup` |
| Packaging | `--dry-run` of the scripts; the `once`-mode checks of `sign.sh` against a throw-away bundle | creating a real identity; `install.sh`; a launchd start; grants surviving a rebuild |
| Browsers | headless Chrome | Firefox, Safari, any browser on Windows or Linux, a real IME |
| Proxy | the in-repo test proxy over plain HTTP | Caddy, nginx, real TLS, a VPN |

So: the statements "input goes only to the target", "the file-panel guard blocks", "takeover is
confined" rest on unit tests of the rules and on a recorder in place of the system call. Tier 3
part 2 is the test that can confirm or refute them, and it has to be run by someone with the
grants.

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

## Manual checklist before a release

1. Lock the screen while a client is connected: the stream stops, input is refused, nothing of the
   lock screen is sent; unlock: the stream resumes.
2. `scripts/test-input.sh` on a Mac with the grants, signed app.
3. Install with a fresh identity; grant; rebuild; check that the grants hold; log out and in.
4. One target of each kind (AppKit, Chromium-based, Qt), by its owner, with nothing private on
   screen.
5. A Windows browser with a real IME; Firefox.
6. Caddy with a real certificate.
