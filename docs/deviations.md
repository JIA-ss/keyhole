# Deviations from docs/design.md

One bullet per deviation, with the reason. Appended by each work package, oldest first. The
sections below the first one are a log: a bullet that a later stage made untrue carries a note in
bold brackets at its start that names the stage. **"Current status" is the part to read first**; it
is rewritten, not appended to, and lists only what is missing or different at HEAD.

## Current status

### Never run (it compiles, and is tested only up to the system call)

- **Real input events beyond one host.** Tier 3 part 2 (`scripts/test-input.sh`), `keyhole selftest --input` and the file-panel block have run on one development host (macOS 27), with a development build signed by the local identity, against `KeyholeFixture` only (`docs/testing.md`); one manual run reached a real Qt app (below). Never executed: the activation ladder, takeover against the real system, the permission prompts of `setup`, the installed app under launchd, any other Mac or macOS version.
- **File and clipboard transfer outside the test setup** (`docs/transfer.md`): every transfer test uses a named pasteboard, never the general one, and the fixture as the only target. Not run: a paste into Finder, TextEdit or a Qt app; a copy out of a real sandboxed target (files in another app's container, F3); a consent prompt for a protected folder (F4); `pasteboard-access` of the installed app; a pasted picture over 32 MiB decoded reaching a real app as TIFF; Firefox and Safari clipboard writes; uploads and downloads through Caddy; physical Explorer drag and the Windows system clipboard. Windows WebView2 fixture measurements are listed in [T13.6](transfer.md#t136-the-windows-client-today). Whether Keyhole's own events reset the system idle counter is unmeasured; the rule that ignores them is unit-tested only.
- A real screen lock, display sleep or fast user switch; a second display; a target other than `KeyholeFixture`; a target with helper processes.
- A real signing identity, `scripts/install.sh` (other than `--dry-run`), a launchd start, grants surviving a rebuild.
- Any browser other than headless Chrome; a real IME; Caddy, TLS or a VPN.
- A real VideoToolbox encoder failure and the system's "stop sharing" button (the reactions to both exist; the first is tested through a test hook, the second not at all).

### Not implemented

- **Status item** ("Pause input", takeover indicator, "test password in use", unlock logins), the **setup window**, the **power assertion** while a client is connected. `setup` is a command-line command.
- **`--wake-display-on-connect`** and **`--allow-pasteboard-text`**: accepted, warned about at start ("not implemented in this build and has no effect"), marked in `keyhole help`, not counted as risk flags. The pasteboard text fallback of 9.4 does not exist.
- **Layer 2 input** (`AppKitSynthBackend`) and `EffectObserver`. A profile that asks for layer 2 switches that kind of input off.
- Background hover. The default background profiles for Chromium and Qt also disable drag.
- Target profiles are read, never written. The keyboard layout is not re-read when the input source changes. `LayoutMap` has no tables for the Command and Control layers of a layout (a layout whose Command layer differs from its plain layer resolves shortcuts by the plain layer).
- `doctor` does not check the signature, the designated requirement, the LaunchAgent, the grants of the installed bundle, or `ScreenCaptureApprovals.plist`.
- Toolbar controls for `fps`, `kbps` and `scale`; the `view` role is chosen with `?role=view` only.
- `e2e/lib/bidi.mjs` and every Firefox-engine test.
- Most of the self-test extensions the input review asked for: the authentication envelope tested with and without, drag, key-up pairing, modifier flags on clicks, and the same cases in `e2e/input.test.mjs`. They could not be run here and were not written blind. (Done, compiled, never run: a `text-chunks` row whose sample crosses the 16-unit boundary with a surrogate pair on it, `unicodeUnits` recorded only by that row, and a failed key row no longer stores `authEnvelopeOK = false`.) `HostProfile.hidPostsResetIdle` is read by takeover and written by nothing.
- `packaging/AppIcon.icns`.
- Transfer: directories, more than 16 items per gesture, resumable transfers, rich text and HTML, drag out of the stream, continuous clipboard sync, upload without pasting (`docs/transfer.md` T1).

### Different from the design (and staying that way)

- Wire protocol: everything listed at the end of `docs/protocol.md` (device marker version 2 bound to the request class, control inherited within a session, releases bypass the gates, a lone H.264 frame acknowledged at once, own rate lanes for `ack` and `idr`, nesting and flood limits).
- Rate adaptation works on the ack delay **above the connection's own baseline**, not on the absolute delay of 7.3.
- A mask is taken off only by a picture captured after the overlay left the window list (a screenshot when the screen is still), never by a timer (6.6 says nothing; the M2 stage used 150 ms).
- H.264 encoder errors rebuild the session; after three in a row the source offers JPEG only for a minute.
- A capture stream the user stopped at the Mac is not restarted until every viewer has left.
- A `pid:N` target must exist at start and is pinned to that process, not to the number.
- A start failure of `serve` under launchd ends with exit code 0 (so that the LaunchAgent does not respawn it) after writing the reason to `agent.log`; on a terminal it is exit code 4.
- Overlays on layers **below** the normal window layer are not masked.
- File and clipboard transfer is not in the design; `docs/transfer.md` is its specification, and the differences from that file are in its own "Deviations" section. The ones that change what a user sees: a pasted picture between 32 and 256 MiB decoded is written as PNG only and is checked from its header, not decoded (a corrupt body is pasted instead of refused); clipboard-out refuses a TIFF over 32 MiB decoded (`clip_too_large`); a used single-use download link stays clickable (a second click gets `404`); a third concurrent download is `429` and keeps its token.
- The details and reasons are in the stage sections below.

## Browser client and Node tests (`Web/`, `e2e/`)

- **[Resolved in M1: the server cases are `e2e/server.test.mjs` and `e2e/security-review.test.mjs`]** `e2e/proto.test.mjs` covers the client codec only (frame header, client messages, server message parsing against hand-built vectors). The server cases the design lists under that name (slow-header deadline, smuggling shapes, foreign Host -> 421, security headers of the real server) are not written: this work package had no server to run against.
- **[Mostly resolved: `e2e/server-proxy.test.mjs` and `server-browser.test.mjs` (M1), `stream.test.mjs`, `browser.test.mjs`, `lib/fixture.mjs` (M2), `input.test.mjs`, `browser-input.test.mjs` (M3). Still missing: `e2e/lib/bidi.mjs` and with it every Firefox-engine run]** `e2e/proxy.test.mjs`, `e2e/stream.test.mjs`, `e2e/browser-input.test.mjs`, `e2e/input.test.mjs`, `e2e/lib/bidi.mjs` and `e2e/lib/fixture.mjs` are not written. Instead: `e2e/lib.test.mjs` tests the helpers (`wsframe`, `wsclient`, `decode`, `proxy`) against a scripted fake server, and `e2e/client-browser.test.mjs` (opt-in, `KEYHOLE_BROWSER=1`) drives the real page in headless Chrome against that fake server. Reason: same as above; the real-server versions have to be added once the Host exists. Real-form login/logout, restart -> `/login` and `__Host-kh` are therefore only exercised against the fake server's stand-ins.
- No Firefox-engine run and no run on Windows browsers or with a real IME. The IME path is tested with Chrome's synthetic composition (`Input.imeSetComposition` / `Input.insertText`) and with both event orders (Chrome and Firefox) in the fake-DOM unit tests.
- Keys that can never be delivered (F1-F20, CapsLock, Fn, ContextMenu, Help/Insert, volume, Eisu/Kana, ISO section, keypad Clear) are not sent at all and keep their browser default, instead of being sent and refused with a `note`. Reason: the server would drop them anyway, and blocking e.g. F5/F11/F12 in the viewer's browser has a cost and no benefit.
- On a Mac client, Option+printable is sent as `text` (the composed character), not as a `k` with the Option bit. Reason: that is what the user sees on their own keyboard; an Option chord with Command or Control still goes as `k`.
- On a Mac client, wheel events with `ctrlKey` (trackpad pinch) are swallowed and not forwarded. Reason: the protocol has no magnify message, and forwarding them would turn a pinch into Control+scroll.
- `w.dx`/`w.dy` are CSS pixels in the DOM sign convention (positive `dy` scrolls the content down); line and page deltas are converted to pixels (16 px per line, one viewport per page) and the fractional remainder is carried. The design gives the range only. The Host must negate for `CGEvent` scroll deltas.
- `m.b` is the DOM `buttons` mask restricted to bits 1 (left) and 2 (right). The design does not define the bit layout. Middle, back and forward buttons are not forwarded (the protocol's `btn` is 0 or 2).
- Pointer modifiers (`mods` on `m`/`b`/`w`) on non-Mac clients use the generic swap (Ctrl -> Command, Alt -> Option) and not the per-chord table of 9.6, which is defined for keys only.
- A key-down with Command held is sent as down and up together. Reason: macOS browsers do not deliver `keyup` for keys released while Command is held, which would leave the key stuck on the Host.
- Text is paced by the client: pieces of at most 900 UTF-16 units, at most 1800 units and 20 `text` messages per second; a paste longer than `limits.maxText` is truncated with a notice. Keys typed meanwhile wait behind the queued text so order is kept. Reason: stay below the server's per-connection rate limits instead of being refused with `note rate`.
- Paste is taken from the `paste` event (`clipboardData`), with the text that reaches the hidden input field through the `input` event as fallback; the async Clipboard API is not used. Reason: no permission prompt, works in insecure contexts.
- JPEG frames are drawn as soon as they are decoded (not on the next animation frame). H.264 output is drawn latest-wins per animation frame as designed. Reason: one decode is in flight at a time, so there is nothing to coalesce, and a hidden tab still has to finish the frame it acks.
- Every close that is not final (version mismatch) is followed by the `/api/status` probe, including 4001 and 4003; the probe's 401 is what sends the page to `/login`. Repeated quick failures use the 0.5-10 s backoff with jitter.
- `act release` on window blur is sent only if something was sent since the last release; on `visibilitychange` to hidden it is always sent.
- Reserved bits of the frame header's `flags` byte are ignored, not treated as an error. Reason: forward compatibility within protocol v1.
- `state.controller` is read as a JSON boolean (true = this connection controls), as the Host emits it. The page cannot tell "another browser controls" from "nobody controls", so the banner says "You are watching. Take control to send input." in both cases.
- The sign-in page has no script, so it cannot use `navigator.language`: its texts are bilingual (English with zh-CN below). Its variants are selected by the server adding class tokens to the one `<body class="login">` tag: `s-cleartext`, `s-wrong`, `s-limited`, `s-no-lan` (the last hides the form). The Host has to do that replacement and serve the files of `Web/` at `/<name>` with a JavaScript MIME type for `.js`.
- Banners and toasts are overlays on the picture instead of rows above it. Reason: showing one must not resize the viewport (which would trigger a `set` and move what is under the pointer).
- The toolbar has no controls for `fps`, `kbps` or `scale` (the message builders exist in `proto.js`), and the `view` role is chosen with `?role=view` only. `?codec=jpeg|h264` forces a codec for tests.
- `window.__keyhole` exposes connection state, codec, geomId, stats and (for tests) the list of sent messages. It holds no secret; the cookie is HttpOnly.

## Package skeleton and KeyholeCore (M0)

Not implemented in this work package (placeholders only):

- **[Resolved in M1 to M3]** `KeyholeHost` contains only `App/AppMain.swift` (`keyholeMain`): it parses the command line with Core's `ArgParser`, answers `version` and `help`, exits 4 on a usage error and exits 1 with "not implemented" for every other command. No server, capture, encoder or input code exists yet.
- **[Resolved in M2]** `KeyholeFixture` is a placeholder executable that prints one line and exits; it opens no window.
- **[Resolved in M1 to M3]** `KeyholeHostTests` holds one placeholder test. The tier 1 items that need Host code are not written: encoders on synthetic buffers (increasing PTS across refreshes), record-getter agreement, listener port-in-use exit path, asset drift.
- **[Resolved: `scripts/` and `packaging/` in M4; `README.md`, `SECURITY.md`, the other documents and `packaging/Caddyfile.example` in the review-fix stage]** `README.md`, `SECURITY.md`, `docs/` other than this file and the design, `scripts/` and `packaging/` are not written.

Additions to the module list of 3.1:

- `Util/JSONWriter.swift` (`JSONValue`): a small deterministic JSON writer used by `ServerMessage` and `AuditEvent`. Reason: `JSONEncoder` gives no control over key order or escaping, and both outputs must be byte-stable; it also escapes `<`, `>`, `&`, U+2028 and U+2029.
- `InputJobQueue<Payload>` lives in `Input/InputBudget.swift`: the epoch-stamped FIFO with TTL and flush that the design describes for Host's `InputQueue`. Reason: the "pause with a full queue yields zero further backend calls" test of tier 1 needs the queue itself, without any Host type. Host's `InputQueue` should wrap it.
- `Stream/AVC.swift` also has `makeAvcC(sps:pps:)`, `avcc(annexB:)`, `nalUnits`, `containsIDR` and `parseSPS` (width/height from a real SPS), beyond "codec string, avcC parse, AVCC -> Annex B".
- `Mods` is declared in `Wire/ClientMessage.swift`, not in `Input/KeyCodes.swift`. Reason: the wire parser produces it; same module, so nothing changes for users. `KeyCodes.swift` holds `VK`, `EventFlags`, `cgFlags` and the US layout table.
- `KeyholeCore` imports `CoreGraphics` (for `CGRect`/`CGPoint`/`CGSize` in Geometry, `PointerGrab` and `DirtyRectFilter`) and `os` (`OSAllocatedUnfairLock` in `Locked`), in addition to the four frameworks named in section 2. Reason: with `import Foundation` alone, `CGRect` and `CGPoint` are not `Equatable`, so the value types of 3.1 would not compile. No AppKit and nothing that needs a permission.

Wire protocol:

- `state.controller` is a JSON boolean: true when the receiving connection is the controller. The design lists the field without a type; the browser client reads a boolean. Core keeps a three-way `ControllerStatus` (`you`/`other`/`none`) for the Host and serialises only `you` as true.
- `state.viewers` is defined as the number of connected clients that are not the controller. The design does not define it.
- `ack` has its own rate lane of 120 messages per second, and `idr` one of 1 per second, instead of falling under "everything else 10/s". Reason: at 30-60 fps one ack per frame is the designed flow control and 10/s would drop them; `idr` at 1/s is the limit 5.6 states separately.
- The 2000 units per second limit for `text` is a token bucket that may go into debt. Reason: a single message may be 4096 units, so a hard per-second cap of 2000 would reject every maximum-size message; the long-run average is still 2000 units per second.
- `vw`/`vh` of 0 are accepted (range 0-32768) and stored as 1. Reason: a hidden or collapsed browser viewport reports 0 and must not close the connection as a bad message.
- An unknown message type gives `err unknown_type`; any other invalid message gives `err bad_msg`. The design names `err` with `code` and `msg` but lists no codes.

HTTP layer:

- The parser answers methods other than GET, HEAD and POST with 405 itself. A missing `Host` header is not a parse error: it is left to `HostPolicy`, which gives 421 like any other host that is not on the allowlist; a repeated `Host` is 400.
- A request counts as proxied only when the peer is a trusted proxy and at least one `X-Forwarded-*` header is present. Reason: with `--behind-proxy` the trusted address is 127.0.0.1, and a browser on the Mac itself connecting directly must still get the loopback class.
- `X-Forwarded-Proto` or `X-Forwarded-Host` present more than once (as separate header lines) is treated as absent, which gives the cleartext class or 421. Reason: fail closed on ambiguity.

Auth:

- `LoginLimiter` takes wall-clock time for every lane, not monotonic time. Reason: the daily count is persisted across restarts. A wall clock set backwards cannot leave a permanent lock: buckets and stamps in the future are ignored.
- The rolling 24 h ceiling is kept as 24 hourly buckets, so "200 per rolling day" is accurate to one hour.
- After the fifth consecutive failure every further failure locks again, with the duration doubling from 30 s to 1 h; the global lock doubles from 5 min, and its level resets after an hour without a global lock. The design gives the thresholds and "doubling" only.
- Device lane: 5 failures lock that device marker (same doubling), 10 failures revoke it (denylist of at most 1024 ids, persisted). Device-lane failures do not count towards the global or daily lanes. The design names the lane without numbers.
- The limiter tables hold at most 4096 entries; the least recently seen unlocked entry is evicted first.
- **[Changed in the review-fix stage: the cap and the eviction are per quota group, see there]** `SessionStore` evicts the session with the oldest user activity when 8 exist and a ninth is created. The design gives the cap, not the victim.
- Stored password records with fewer than 100,000 iterations (or more than 10,000,000) are refused as malformed. Reason: a tampered or downgraded `auth.json` must not weaken or stall verification.
- Generated passwords use 32 symbols (a-z without l and o, digits 2-9): 20 characters in four groups, 100 bits.

Input policy:

- The hard-deny patterns are supersets of the listed chords where the list is silent about extra modifiers: Space with Command or Control (any other modifiers), Cmd+Opt+Esc and Ctrl+Cmd+Q and Cmd+Shift+Q with any additional modifiers, Cmd+Tab and Cmd+` with or without Shift.
- `--allow-chord` refuses the gated chords (Cmd+V, Cmd+C, Cmd+X, Ctrl+Return) with a message naming their own option, and `KeyPolicy` ignores them in `extraChords`. Reason: step 5 says these open "only with" their option.
- Allowlist matching ignores Shift for characters without case. Reason: on layouts where a digit or sign needs Shift, `Cmd+0` or `Cmd+=` arrives with the Shift bit set; letters stay exact (Cmd+Shift+A is not Cmd+A).
- With a blocked focus (`filePanel`, `overlay`, `unknown`, `foreign`) Escape passes with or without Shift, but not with Command, Control or Option.
- `KeyState` holds at most 16 keys at once; a 17th down is refused. The design sets no bound.
- An unknown wire button (anything but 0 and 2) is reported with `note policy_key`; the design has no reason code for it.

Geometry and stream:

- `StagePlanner.desiredStage` treats every target window that is not `overlay` or `foreign` as admitted, including `unknown` and `filePanel` ones. Reason: those are masked or blocked, and cropping them away would shift every coordinate when the class changes.
- Quantisation: the origin is floored to whole points and the size ceiled to a multiple of 8 points measured from that origin. When the result would leave the display it is moved back inside; on a display whose size is not a multiple of 8 the size is floored to the multiple, so a full-screen window loses up to 7 points at the right or bottom edge.
- "`unknown` and larger than the popup rule allows" is implemented as wider than 480 pt or taller than 640 pt (`WindowRules.unknownUnmaskedMaxSize`). The design gives no number.
- `GeomKey` contains stage, k and the ordered `(id, rect, class)` list as designed; alpha and layer are not part of it.
- `SettlePlan`: the five refreshes come at 200 ms intervals, the first one 200 ms after the last real frame; a caller that polls late by more than one interval gets one refresh and a fresh interval, not a burst.
- `H264Flow` returns no delay sample for an ack whose send stamp has already left the 256-entry ring; the ack itself still counts.
- Odd encoder sizes are not representable in a 4:2:0 SPS (the recorded 1281x721 session describes 1280x720), which is why `outputSize` only produces even sizes.

Configuration:

- Config file keys are the long option names without the leading dashes (`"allow-right-click": true`); unknown keys, including `config` and anything that looks like a password, are errors. In the environment, list options are comma-separated, except `KEYHOLE_ALLOW_CHORD`, which is separated by `;`.
- `--fps` above `--max-fps`, `--kbps` above `--max-kbps` and `--scale` above `--max-scale` are clamped with a warning, not refused.
- `doctor` accepts the `serve` options as well, so it can check the same configuration.

## Network server and `keyhole` executable (M1)

Not implemented in this work package (the seams exist, the behaviour does not):

- **[Resolved in M2 (capture, video) and M3 (input)]** No capture, no H.264, no real input. `Capture/*`, `Encode/H264Encoder.swift`, `Encode/JPEGEncoder.swift`, `Encode/VideoPipeline.swift`, `Target/TargetResolver.swift`, `Target/WindowTracker.swift`, `Target/PanelGuard.swift` and everything under `Input/` are not written. `serve` without `--test-pattern` starts the server with an `UnavailableFrameSource` (clients get `hello`/`state` with `capture: failed` and no picture) and an `UnavailableInputSink` (`state.input` is `no_permission`; every input message is answered with a `note`).
- **[Still true as a rule; since M2 the capture source offers H.264, and since the review-fix stage it withdraws it for a minute after repeated encoder failures]** A client that asks for `h264` is served JPEG when the frame source offers no H.264 (`hello.codec` says so). The only source in this package is the test pattern, which is JPEG only.
- **[Partly resolved in M3: `selftest` exists. Still missing: `App/StatusItem.swift`, `App/PowerAssertion.swift`, the status item and the power assertion]** `selftest` is recognised and exits 1 with "needs the capture and input stages". `App/SelfTestCommand.swift`, `App/StatusItem.swift` and `App/PowerAssertion.swift` are not written; `serve` runs on `dispatchMain()` without `NSApplication`, so there is no status item and no power assertion.
- **[Partly resolved in M3: `setup` reads the permissions and, in the bundle or with `--request-permissions`, requests them. Still no window and no System Settings buttons]** `setup` is a terminal placeholder: it creates the support directory, asks for a main password if none is stored and prints the current permission state. It never requests a permission and opens no System Settings pane (12.3 is not implemented).
- **[Partly resolved in M2 and M3: `doctor` has capture and input checks. The exit-code order still holds]** `doctor` checks configuration, state directory, stored passwords, the three permission preflights, the responsible process and the web assets; capture and input are reported as "not part of this build". When several things are wrong the exit code is the first of 4 (configuration), 3 (not self-responsible), 2 (permission missing).
- `list-apps` prints `bundle-id<TAB>name[<TAB>full-access]` for regular running apps from `NSWorkspace`; it does not check which of them have windows.
- **[Resolved in M2]** The target is not resolved or watched. `state.target` is `visible` with the test pattern and is otherwise whatever the frame source reports; `Target/SystemState.swift` holds the permission preflights, the responsible-process diagnostic, the interface list for `--bind-all` and a name/bundle-id lookup among running apps, but no lock, console, display-sleep or Secure Input tracking.
- **[Resolved in M3]** `Hub` has no input queue or input epoch yet: accepted input is handed straight to the `InputSink`, and the sink is flushed on release, controller change, controller silence and disconnect. Gates A-D of 9.1 belong to the input stage.
- **[Resolved in M2]** No rate adaptation: the test pattern runs at a fixed rate; `set` values are validated, stored and echoed in `config`, nothing else acts on them.

Additions:

- Files that 3.2 does not list: `App/StateDirectory.swift` (support directory, `auth.json`, device key, `serve.lock`), `Net/AuthState.swift` (passwords, sessions and limiter behind one type, with the `auth` queue), `Session/FrameSource.swift` and `Session/InputSink.swift` (the two protocols later stages implement, plus the "unavailable" and recording implementations), `Encode/TestPatternSource.swift`. `SetupCommand` and `ListAppsCommand` live in `App/DoctorCommand.swift`. Reason: the seams had to be named somewhere, and the three small commands share the same report code.
- `--test-pattern` (hidden, command line only, not accepted in the config file or environment): streams a synthetic 640x400 JPEG picture (red, green, blue and white quadrants, a dark strip with a moving yellow block) so the whole client path can be tested without Screen Recording. It is counted as a risk flag in the audit log and, like `--test-hooks` and `--test-password-from-env`, refused inside an app bundle or under launchd.
- `KEYHOLE_STATE_DIR` relocates the support directory (and with it the default `config.json`). Reason: tests and the Node suite must never read or write the real one under the user's Library.
- `run` is accepted as an alias of `serve` and `passwd` as an alias of `set-password`.
- Test hooks beyond the two the design names: `POST /api/test/clock?advance=<seconds>` moves an offset clock (the server keeps using real dispatch timers; the periodic tick is run once right after the response is written), `GET`/`POST /api/test/input-log` reads and clears the recording sink, `GET /api/test/stats` returns connection counters. With `--test-hooks` the input sink is the recording sink, which accepts everything and delivers nothing.
- `set-password` reads the password twice from the terminal (`/dev/tty`, echo off) or, when stdin is not a terminal, takes the first line of stdin; `--generate` prints the generated password once on stdout. No command takes a password as an argument. Stored records below 100000 PBKDF2 iterations are refused on load.

HTTP and WebSocket behaviour the design leaves open:

- A request whose head or body does not arrive within its deadline is answered with 408 and the connection is closed; the design only says the connection is dropped.
- Every close is a lingering close: the response is written, the write side is shut down and input is drained for at most 2 s before the socket is released. Reason: closing with unread input makes the kernel send a reset, which can destroy the response (a 400 or 413) before the peer has read it.
- A request without a `Host` header gets 421, because the host check runs before routing. An HTTP/1.0 request is 400.
- `POST /login` on a cleartext-class request while no LAN password is set answers 403 with the sign-in page in its `s-no-lan` variant; no hash is computed and the limiter is not charged.
- `POST /logout` without a valid session still answers 303 to `/login` and clears the cookie.
- `GET /api/status` answers `{"state":{...},"clients":n}`, where `state` is the object of the `state` message as that session would receive it. The design lists the route without a body.
- The write-stall limit (30 s) is measured from the moment bytes start waiting in an empty send queue, not from the last completed write. Reason: otherwise the first write after 30 quiet seconds counts as stalled at once.
- A WebSocket beyond `--max-clients` is refused with 503 before the upgrade (`/api/status` answers 503 `too_many_clients` in the same situation, so the page can tell the user); a login from a locked-out key gets 429 with `Retry-After` and the `s-limited` page; a client key over its connection cap gets 429 with `Retry-After: 5`.
- If `auth.json` disappears or becomes unreadable while the server runs, logins answer 503 until a password is set again; existing sessions are ended.
- Input is refused with `note` (`outside_target`) while the frame source reports the target as anything but `visible`, in addition to the `locked` and permission cases.
- **[Changed in the review-fix stage: control is inherited within a session, see there]** When the controller disconnects or releases control, nobody is promoted: the next `control` hello or `ctl take` gets it (10.4 defines only those two ways).
- `App/ControlWatcher.swift` polls the `auth.json` stamp and `control/unlock-logins` once per second on the network queue instead of using a file-system event source. Reason: atomic replacement swaps the inode, which a vnode source on the file loses; a one-second poll of two `stat` calls is simpler and has no such gap. `unlock-logins` without a running server edits `limiter.json` directly.

Tests:

- **[Its last sentence is resolved in M2 and M3, except `e2e/lib/bidi.mjs`]** The server cases the design lists under `e2e/proto.test.mjs` are in `e2e/server.test.mjs`; `proto.test.mjs` stays the client codec test. The real-server browser and proxy runs are `e2e/server-browser.test.mjs` and `e2e/server-proxy.test.mjs` (the browser ones opt-in with `KEYHOLE_BROWSER=1`). `e2e/stream.test.mjs`, `e2e/browser-input.test.mjs`, `e2e/input.test.mjs`, `e2e/lib/bidi.mjs` and `e2e/lib/fixture.mjs` are still not written; they need capture and input.
- The proxy tests use the in-repo proxy of `e2e/lib/proxy.mjs`, not Caddy or nginx. The HTTPS class is exercised over plain HTTP with `X-Forwarded-Proto: https`; no TLS is terminated anywhere in the tests, and a browser was only driven through the cleartext class and the loopback class.
- Never run: `--bind-all` (interface enumeration, path monitor, cleartext audit line), password entry on a real terminal, `setup` interactively, a launchd or app-bundle start, any browser other than headless Chrome.
- The Swift live-listener tests and the Node launcher probe for a free port and retry on "address already in use", since another process can take the port between probe and bind.

## Capture and video (M2)

What this stage delivers: `Target/TargetResolver`, `Target/WindowTracker`, `Target/SystemState` (session state, other instances), `Capture/` (`SCKShim`, `CaptureEngine`, `CaptureSource`, `FrameStore`, `MaskPainter`, `StallProbe`), `Encode/` (`H264Encoder`, `JPEGEncoder`, `VideoPipeline`), the capture checks of `doctor`, `list-apps`, `KeyholeFixture`, and tier 2 (`scripts/test-capture.sh`, `e2e/stream.test.mjs`, `e2e/browser.test.mjs`).

Not implemented in this stage (nothing below is stubbed to look done):

- **[Resolved in M3 (`PanelGuard`); never run with the Accessibility grant]** **No Accessibility window classification.** `UnguardedClassifier` gives no verdict, so window classes come from the CoreGraphics facts alone (`WindowRules.combinedClass`): `overlay` is detected and masked, but an open/save panel is not recognised as `filePanel` and is streamed like any other window of the target. The file-panel rule of section 6.3 belongs to the input stage, which owns the AX guard; until then `--view-only` use shows such panels.
- **[Resolved in M3]** **`selftest`** still answers that it needs the capture and input stages. Tier 2 is run by `scripts/test-capture.sh`.
- **`doctor` capture checks** cover: ScreenCaptureKit reachable, display count, H.264 encoder session, target running/kind/window count/listed by ScreenCaptureKit, other processes of the same executable, session state. Not done: the `ScreenCaptureApprovals.plist` warning of section 6.3 (reading another group container can itself raise a privacy prompt, and `doctor` must not prompt), the capability table of section 9.7, and "lock detection verified" (`host-profile.json`); the session line says "unverified in this build". A capture failure found by `doctor` is shown as `fail` but does not change the exit code: section 11 defines no code for it.
- **Lock, console and display-sleep handling** is implemented (`SessionMonitor`, fail-closed, stream stopped while locked or off console) but was **never run against a real lock**: tier 2 cannot lock the owner's screen. Only `SessionMonitor.combine` is tested. It stays a manual check.
- **Second display, display reconfiguration, HDR, a target that moves between displays**: the code chooses the display that holds most of the target's windows and restarts the stream when that changes; this host has one display, so none of it was run (register item 10 is still open).
- **Helper grouping** (`--no-helpers`, Chromium helper processes inside the bundle) is implemented and unit-tested for the kind detection only; it was run against the fixture, which has no helpers.
- **Launch watching** (`TargetResolver.startWatching`) uses workspace notifications; a target that starts after `serve` was exercised only through the "not running" state, not through a real late launch in tier 2.
- The Qt recipe table, `--target-kind` effects on input, and everything else of section 9 are not part of this stage.

Deviations in the capture path:

- **macOS identifies a command-line capture client by its executable path** (found here; `replayd` logs `uniqueClientIdentifierWithPID: using identifier from executablePath`). Consequence, measured on macOS 27: while one `keyhole` process that has streamed before is connected and idle, a stream started by a second process **of the same executable file** stops with `SCStreamError` -3805, and the retries either work (about half of the runs) or start without an error and never deliver a sample, because the daemon delivers the new stream's queues to the older process. A copy of the executable at another path is a separate client (4 of 4 runs clean); a hard link is not. What Keyhole does about it: `serve` warns at start when another process of its executable is running, `doctor` has an `other-instances` check, a stream that runs for 2 s without a single sample is restarted (within the stall budget of 3 per 10 minutes) and then reported as failed with a log line that names the cause. Not solved: two instances from one installed binary can still disturb each other; the fix (one client identity per instance, for example a bundled helper per target) belongs to packaging (M4). The tests that need a second server start it from a copy (`copyBinary` in `e2e/lib/server.mjs`).
- **Never-delivered watchdog** (`StallPolicy.firstSampleTimeout`, 2 s): not in the design. Section 6.4's probe compares a screenshot with the last streamed frame and so cannot act when there never was one.
- **Stall probe**: rule (a) of 6.4 only (10 s without any sample, then one screenshot through the same filter, 32x32 luma hash). A masked stored frame is not compared.
- **[Changed in the review-fix stage: masked frames go through the gate too, see there]** **Unchanged-content gate** (`FrameCompare.identical`): a frame whose dirty rectangles touch a target window is forwarded only when its pixels differ from the last forwarded frame (row-wise `memcmp`), unless a keyframe is pending or the frame is masked. Reason, measured: ScreenCaptureKit reports dirty rectangles also when an **excluded** application redraws behind the target's window, with a bit-identical picture (82 of 84 frames in one run); without the gate an idle target cost a full frame rate whenever anything behind it animated.
- **[Replaced in the review-fix stage by `MaskPlanner` and the mask refresh, see there]** **Mask linger**: after an overlay disappears the stream stays masked for 150 ms and one unmasked frame is then forced, so that a frame captured before the window list changed is never shown unmasked.
- **Capture generations**: `CaptureEngine` numbers its streams; `VideoPipeline.reset(before:)` discards frames of an older stream that were still on their way. Not in the design; it replaces "release every retained frame" being enough.
- **Stage and scale**: the output is the stage at the display's native pixel scale, never larger (no upscaling for a client with a bigger viewport) and otherwise limited by the planner's scale ceilings; the stage is planned from the window list once per frame on the capture queue and at 5 Hz on the tracker queue. Windows on the status-item layer (25) and below layer 0 are never part of the stage.
- **The window list can be one frame newer than the picture**: right after a resize, one frame may still show the old size inside the new geometry. `geom` is sent before the frame either way; the next frame is consistent.
- **A client that leaves and rejoins within a moment restarts the stream** (the capture stops with the last client); there is no grace period.
- `SCKShim.stop` keeps the stream object alive until the stop is answered or timed out.
- `serve` runs the main run loop (`CFRunLoopRunInMode`) instead of `dispatchMain()`: workspace and distributed notifications (target launch, lock) are only delivered there.

Deviations in the video path:

- **H.264 timestamps advance by the time that really passed** between submissions, limited to 1/120 s ... 0.2 s (`H264Encoder.ptsStep`), not by `90000 / fps` per frame. Reason, measured: VideoToolbox's low-latency rate control budgets bits by presentation time; with a fixed step, settle refreshes at 5 Hz were starved and retries after a dropped frame raised the real bitrate above the target.
- **Bitrate budget in the pipeline** (`h264Credit`, at most 0.25 s of credit): a non-key frame is not submitted while the stream has spent more than its target. Reason, measured: for content the encoder cannot make small (every pixel changing each frame) the real bitrate was about three times the target at 300 kbit/s, which defeated rate adaptation on the 1 Mbit/s test link.
- **Frames the encoder's rate control leaves out are offered again** (`onDropped` sets a trailing frame), and `REFRESH` is decided when a frame comes out, not when it is submitted. Otherwise a still screen could stay on an older picture.
- **[Changed in the review-fix stage: `RateAdapt` is fed the delay above the path's baseline, see there]** **Rate adaptation** runs in the pipeline on the lead client's ack delay, fed by the Hub (`flowFeedback`) every 500 ms; thresholds are those of `RateAdapt` (Core, unchanged). Stale-frame recovery (keyframe when a client fell behind) stays in the Hub.
- **A keyframe request is remembered when it arrives before the demand that includes its client**, and a client of the second codec that joins a still stream gets the stored picture at once.
- **JPEG**: `VTCreateCGImageFromCVPixelBuffer`, ImageIO; the size cap is applied by drawing into a `CGContext`. One encode per distinct output size. The JPEG rate cap is 12 fps (`--jpeg-fps`).
- **Colour**: the stream is what ScreenCaptureKit delivers, 4:2:0 full range with BT.709 signalled (`yuvj420p`, `color_range=pc`, `bt709` in ffprobe); the colour properties of the first buffer are copied to the encoder session. Fixture colours come back within +-2 of 255 through ffmpeg and within the test tolerance (16) on Chrome's canvas for both codecs.
- `/api/test/stats` (`--test-hooks` only) carries a `source` object with capture and pipeline counters. `e2e/lib/server.mjs` gained `target`, `bin` and `copyBinary`; `e2e/lib/wsclient.mjs` an `onMessage` hook.

KeyholeFixture (tests only): commands on stdin (among them `frame`, `move`, `resize`, `patch`, `color`, `anim`, `heavy`, `detail on|shift|noise|off`, `popup`, `second`, `overlay on [alpha]`, `mini`, `orderout`, `orderfront`, `menu`, `state`); windows open without animation (the open animation made the window list report a larger rectangle for a moment); `--role occluder` gives a plain window of another process; `openpanel` exists and is never used by the tests.

Measured on this host (Mac mini M4, macOS 27, one 2560x1080 pt display at scale 2; 640x480 pt fixture, 1280x960 px stream; loopback). These are single-host numbers, not guarantees; the files are `e2e/artifacts/measurements-stream.json` and `measurements-browser.json`:

- Register item 11 (empty crop area): verified, it is the stage background rgb(30,30,30) in both codecs.
- Idle window: 0 frames, 0 kbit/s after the five settle refreshes, also while other applications redraw behind it.
- H.264, 30 Hz animation of a small strip: about 28 fps, about 30 kbit/s, capture-to-arrival p50 about 11 ms (Node client), command-to-arrival p50 about 40 ms, command-to-canvas in headless Chrome p50 about 60 ms.
- JPEG: capped at 12 fps (about 10.7 measured), about 3.4 Mbit/s for the same animation, capture-to-arrival p50 about 30 ms, command-to-canvas p50 about 55 ms.
- Register item 18 (settle refreshes): at the default bitrate, after full-frame noise stops, the mean absolute error of the still picture falls by 4% to 54% over the five refreshes (most runs 12% to 20%). The effect is real but varies with what the rate controller did in the last moving frame; the test asserts the direction only. With the fixed timestamp step there was no effect at 1000 kbit/s and below.
- Register item 19 (rate adaptation on 1 Mbit/s with 100 ms each way, worst-case content): the bitrate steps from 1659 to the 300 kbit/s floor and the frame rate from 30 to 5 within about 4 s; the latency peaks at 1.5 to 1.9 s while adapting and is 250 to 420 ms afterwards; one keyframe in the whole run. At the floor the encoder leaves out most frames for this content (0.4 to 2 frames per second arrive). The thresholds were left as designed.

Never run in this stage: a real lock or sleep, a second display, a minimised, hidden or closed target window (the `target` states are reported; tier 2 does not drive them), a menu of the target, any target other than KeyholeFixture, a target with helper processes, any browser other than headless Chrome, capture under launchd or from an app bundle, `--bind-all` with capture.

## Input, self-test and packaging (M3, M4, minimal M5 takeover)

What this stage delivers: `Input/` (`InputBackend`, `InputQueue`, `InputRouter`, `InputStack`, `SkyLight`, `EventFactory`, `EventPoster`, `BackgroundBackend`, `FocusSession`, `TakeoverBackend`, `Activation`, `SideEffectMonitor`, `LayoutMap`, `TextInjector`, `CapabilityProfile`), `Target/PanelGuard`, `App/SelfTestCommand`, the input wiring of `serve`, `doctor` and `setup`, `packaging/`, the packaging scripts, `scripts/test-input.sh`, `e2e/input-dry.test.mjs`, `e2e/input.test.mjs`, `e2e/browser-input.test.mjs`.

**The development host of this stage has no Accessibility and no event-posting permission, and posting events was forbidden there. No event was ever posted by anything in this stage.** What that means, precisely:

- *Run and verified*: every pure rule (unit tests); event construction read back from the built `CGEvent` objects; the whole router end to end against the real capture path and the real fixture with a poster that only records (`e2e/input-dry.test.mjs`, 15 tests); the private-symbol table and the record agreement check on macOS 27; the skip paths (exit 77); `make-app.sh` with an ad-hoc signature in a scratch directory; the dry runs of the identity, signing, install and uninstall scripts.
- *Compiles, never run*: `LivePoster` (every real post), every Accessibility call of `PanelGuard` (classification, focus verdict, un-minimise, raise, text insertion), the activation ladder over the real system, `TakeoverAbortWatch`, takeover as a whole, the permission requests of `setup` and `selftest`, the matrix of `keyhole selftest --input` and `--takeover`, `e2e/input.test.mjs`, `e2e/browser-input.test.mjs`, a signing identity in a keychain, `sign.sh` with an identity, `install.sh`, `uninstall.sh`, the LaunchAgent.
- Whether pid-routed events are delivered at all, with or without the focus record, the window stamps and the authentication message, on macOS 27 or any other version, is **unknown** until `scripts/test-input.sh` runs on a Mac with the grants.

Deviations from the design:

- **`SLEventGetEventRecord` does not have the prototype the design assumed** (`void *(CGEventRef)`, section 9.7). Found here on macOS 27: it is `(CGEventRef, void *out, size_t size)`, copies the record, and **aborts the process** with `Assertion failed: (eventRecordSize == sizeof(SLSEventRecord))` for any size other than 0xF8; called with one argument it killed `serve` at start. Implemented instead: the record is found by the structure read (first non-null pointer at event offsets 24, 32, 16, never reading beyond the object's allocation); the getter is called only when that record is a heap block of at least 0xF8 bytes whose own size field says 0xF8, and the record is used only when the getter's copy is byte-for-byte equal. On another OS whose record size differs, the size field does not say 0xF8, the getter is not called and `bg.authEnvelope` is unavailable. Verified on this host: both agree; the envelope itself was never attached to a posted event.
- **Scroll events do not keep the window-under-pointer fields** (they read back as 0 on macOS 27). The fields are still written as designed, together with the window number field and the explicit location; whether a pid-routed scroll reaches the right view is a tier 3 question.
- **`InputBackend` differs from the sketch in 9.4**: `text(chunk:route:)` takes the route (the pid and the window that should have key focus), `drag` takes the button, and `supportsDrag` was added so that `caps.drag` follows the backend. `press` gets the click count from the client and caps it at 3.
- **`EventPoster`** (not in the design) is the one place where an event leaves the process: `LivePoster` posts, `RecordingPoster` remembers. Backends build with `EventFactory` and never post themselves. This is what lets the whole stage be tested without posting.
- **Hidden test flags** (refused inside an app bundle and under launchd, need `--test-hooks`, counted as risk flags): `--test-dry-input` (real router, recording poster, permissions treated as granted, `/api/test/posted`) and `--test-deliver-input` (real router and real posting with the test hooks, for tier 3). `--test-hooks` alone keeps the recording sink of the earlier stages.
- **`setup --request-permissions`, `selftest --request-permissions`, `selftest --fixture <path>`** are additions. Permission prompts are shown only inside the app bundle or with that flag; otherwise permissions are only read. The `Command` enum is unchanged; the extra options travel in the parsed flags.
- **`selftest` exit code 77** with `SKIPPED: Accessibility not granted` (or `SKIPPED: event posting not granted`) when the input permissions are missing; nothing is started in that case. `selftest --capture` only checks that the fixture's window is listed and capture is permitted (pixels are tier 2's subject). The self-test refuses any executable that is not named `KeyholeFixture`, but it cannot prove that a file of that name is the repository's fixture.
- **The self-test's input environment** is a window list restricted to the fixture's pid with a geometry built on demand, not the capture path; it runs the same router and backends as `serve`. `HostProfile` gets `primerMoveLeaksCursor`, `authEnvelopeOK` and `unicodeUnits` from it; `modifierEventsLeak`, `defocusRestores`, `hidPostsResetIdle`, `activationRung` and `lockObserved` are never written (they stay "untested").
- **Overflow counting is in the Hub** (per connection: the third `input_overflow` within 10 s closes with 1008), not in the queue, so that `InputSink.submit` keeps its shape. `InputSink` gained `onNote` (refusals decided after `submit` returned go to the current controller) and `InputFlushReason.hostLocked` (the Hub flushes when the Mac session leaves `ok`).
- **Gate A reasons** when the router itself refuses: paused -> `view_only`, no permission -> `no_permission`, no usable panel guard -> `blocked_window`, session not `ok` -> `locked`, target not visible -> `outside_target`.
- **Hover requires takeover.** The controller can select takeover on a host started with `--allow-takeover`. Unpressed moves then use the guarded HID pointer path on the idle Mac. A controller change returns input to background mode. Background mode forwards moves only for a drag.
- **One button at a time**: a second button-down while one is held is dropped silently.
- **Key identity**: with `ch`, the key code posted is the one that types that character on the Mac's current layout (Shift added to the event flags when that layout needs it; the policy intent keeps the wire modifiers); a character the layout cannot type keeps the reported key code. Without `ch`, policy sees the character the key types on the Mac's layout, or the named key. The layout tables are read once at start and are not refreshed when the owner switches the input source.
- **Panel guard**:
  - while the guard is unavailable (no Accessibility grant, `_AXUIElementGetWindow` missing, or the target exposes no windows to Accessibility) capture classifies as before (CoreGraphics rules only, nothing extra is masked) and all input is off (`input: no_panel_guard` or `no_permission`);
  - with `--unsafe-no-panel-guard` no guard is constructed at all: classification is CoreGraphics-only and file panels are operable, as the flag says;
  - a window is classified once (full subtree scan) and its sheets are looked at afresh on every classification; a classification without a verdict is retried at most every 0.5 s;
  - the panel-service signal holds windows first seen since the service started as "unknown" (no pointer, Escape only) instead of forcing a class; the scan for the service runs at most every 0.5 s;
  - the Accessibility identifiers and roles of open/save panels are from general knowledge and were never checked against a live panel (register item 13 stays open).
- **Background input protection.** The host identifies the front application by a WindowServer PSN match or by the frontmost application reported by NSWorkspace. Window Z order only supplies candidates for matching a PSN. If both APIs give conflicting identities and none of the candidate PIDs matches, the front process is unknown. A verified cursor movement while the local user was idle still triggers cursor restoration and disables the primer. When the foreground PID changes after a background action, the host attempts to restore the previous app via the activation ladder up to rung 2 and keeps that class of background input disabled for the service run. The note describes the observed transition, which by itself does not identify what activated the Mac app. A change of controller or input generation invalidates a pending 50/200 ms attribution window, so its delayed callback cannot revert focus or warn the new controller.
- **Input refusals and recovery.** New hosts distinguish a disabled target-profile route, a foreground change after background input, an unverified takeover foreground, and a failed takeover restore. Established restrictions appear in the current controller’s state after a handoff. An explicitly authorized takeover uses independent guards for pointer and wheel input. Keyboard, text and paste keep their background restrictions. A failed restore leaves takeover disabled until the service restarts. An older host's `side_effect` note cannot distinguish these cases. See the [wire protocol](protocol.md#55-text-messages-server---client).
- **Takeover**: when a burst ends because the local user took over (abort flag, local activity, or the cursor is not where Keyhole put it), the cursor is not warped back and the previous application is not re-activated; the held button is released at the HID level without a warp. The idle check uses "local idle + 50 ms < time since Keyhole's own last post", which holds whether or not HID posts reset the idle counter. The status item that should turn red during a burst does not exist (below).
- **Text**: Unicode key events (key code 0) per sanitised chunk, down and up 2 ms apart. For `--target-kind qt` the Accessibility path (`kAXSelectedTextAttribute` on the focused element, refused for secure fields and while Secure Input is on) is used instead. The pasteboard fallback of 9.4 is not implemented.
- **Signing**: `scripts/lib-signing.sh` (shared helpers) and `identity.env` in the signing directory (mode, identity name, certificate hash; no secret) are additions. In `once` mode the identity script itself signs `build/*.app` and then deletes the keychain. `/usr/bin/openssl` is used on purpose (a newer OpenSSL writes PKCS#12 files `security import` does not read). The transit password of the PKCS#12 file appears on a command line for a moment; it protects a temporary file that is deleted, not the identity.
- **Info.plist** carries `NSScreenCaptureUsageDescription`, `NSAccessibilityUsageDescription` and `NSAppleEventsUsageDescription`; macOS shows its own wording for Screen Recording and Accessibility, so these are informational. There is no `AppIcon.icns` in the repository; `make-app.sh` adds one when `packaging/AppIcon.icns` exists.

Not implemented (nothing below is stubbed to look done):

- **Layer 2, `AppKitSynthBackend`** (9.4): no AppKit-synthesised events. A profile that says `L2` for a kind switches that kind off. Consequently Qt targets get layer 1 only.
- **`EffectObserver`** (9.5 "gives a hint only"): absent.
- **Status item, "Pause input" menu, takeover indicator, power assertion, the setup window** (12.3 step 2: live status, Request and Open Settings buttons, Relaunch): absent. `InputRouter.setPaused` exists and is tested, but nothing in the product calls it. `setup` is a command-line command that prints the three states and, in the bundle or with `--request-permissions`, triggers the system prompts.
- **`--unsafe-takeover-hid-keys`** is implemented in `TakeoverBackend` and unit-tested only for the default (keys stay pid-routed).
- **Background hover and background drag for Chromium and Qt targets.** Their default drag profile is `off` and refuses drags with `drag_unsupported`.
- **Target profiles are read, never written**: there is no tool that creates `profiles/<bundle-id>.json`.
- **Re-reading the keyboard layout** when the input source changes.
- **`doctor`** prints the capability table and the Secure Input state; it does not check the signature, the designated requirement, the LaunchAgent or the grants of the installed bundle.

Tests:

- `swift test`: the input stage adds `Tests/KeyholeHostTests/InputTests.swift`. Everything there uses `RecordingPoster`, a recording backend or fakes; the two tests that touch the real system only build events and read them back, and read the current keyboard layout.
- `scripts/test-input.sh`: dry part (Screen Recording only), then `SKIPPED: Accessibility not granted` with exit code 77, verified by running it on the development host. The tier 3 files run directly (`node e2e/input.test.mjs`) also exit with 77; under `node --test` they report every test as skipped with that reason, because the runner would otherwise show a child that exits with 77 as a failure.
- The fixture's `state` reply gained `controls` (rectangles of its button, text field, secure field, pop-up and scroll view from the window's top-left corner).

## Review-fix stage (after the security, capture, input, client and repository reviews)

Every bullet is a deviation from the design or from an earlier stage of this log, with its reason.

Auth and network:

- **Device marker `v2`, bound to the request class.** Format `v2.<deviceId>.<issuedAt>.<scope>.<MAC>` with scope `h`, `o` or `c`; a marker verifies only on the class it was issued on, and `v1` markers are refused (their owners fall back to the client-key lane once and get a new marker at the next sign-in). Reason: a marker earned with the LAN password on the cleartext path selected a private limiter lane for guesses at the main password on the HTTPS path.
- **New device ids are rationed**: at most 16 per client key per rolling day; beyond that a successful sign-in gets no marker. Reason: each marker is ten guesses that no other lane counts.
- Device-lane failures still do not count towards the global or daily lanes (10.3 says the lane is immune to them); the review suggestion to feed them in was not adopted, because it would let an attacker who holds one marker spend the owner's daily budget.
- **Session cap per quota group** (`SessionStore`): the HTTPS and loopback classes share one cap of 8, the cleartext class has its own, and a new session only evicts sessions of its own group. Reason: sign-ins with the LAN password could evict the owner's HTTPS sessions.
- **JSON nesting limit of 8** for client messages, checked before `JSONSerialization` sees the text. Reason: a 16 KiB message of nested brackets overflowed the stack of the parser on a dispatch queue (a crash of the server from an authenticated connection).
- **WebSocket control frames**: at most one pong waits to be written, more than 300 ping/pong frames in a second close with 1008, and a connection with more than 8 MiB waiting to be written is closed at once. Reason: a peer that pings and never reads grew the send queue without bound for the 30 s of the write-stall deadline.
- **Control is inherited within a session.** When the controller's connection ends, the newest other live connection of the same session that asked for control gets it; a `control` hello on a session whose controller has been silent for 10 s takes control at once. Reason: a page that reconnected after a silent path loss came back as a viewer and stayed one. This replaces "nobody is promoted" above and goes beyond 10.4, which names only `hello` and `ctl take`. Control never moves to another session by itself.

Target:

- **The full-access rule is applied at every resolution**, not once at start: a target that is not running when `serve` starts is refused when it appears (`state.target` stays `not_running`, the reason is logged and audited). `serve` also looks a not-running target up on disk (`/Applications`, `/System/Applications`, their `Utilities`, `/System/Library/CoreServices`, `~/Applications`, and by bundle identifier through LaunchServices) so that the usual case still fails at start.
- **`pid:N` must name a live process at start, and is pinned to it** (pid plus process start time). When that process exits the target is gone for good; a later process with the same number is not the target. Reason: pid reuse handed the stream and the input to an unrelated process.
- **Panel-service margin**: windows first seen from 2 s before the panel service was detected are held `unknown`. Reason: the service is polled at most every 0.5 s, so its window could be seen before the service was.

Capture and video:

- **Overlays on layer 25 (status-window level) stay in the target's window list and are masked.** Windows on negative layers (desktop level) are still left out and are **not** masked, even when they cover the display. Reason for the limit: applications that draw a desktop-level window would be blacked out permanently.
- **`MaskPlanner` replaces the 150 ms linger.** A mask stays until a picture exists whose content time is later than the window-list reading that no longer showed the overlay (plus 0.1 s). When no new frame comes (still screen), the 5 Hz tick takes a screenshot through the same filter and sends that; when the screenshot fails, the picture stays black. An old picture is never re-sent unmasked. Masked frames now go through the unchanged-content gate as well. Reason: ScreenCaptureKit delivers frames up to several hundred milliseconds old, so a fixed delay could show a frame from before the overlay left; and a window whose class changed without a redraw kept its stale mask.
- **H.264 session rebuilt after an encoder error** (`VideoPipeline.encoderFailed`): teardown, keyframe pending, the frame offered again. After three failures in a row the pipeline reports it, the source withdraws H.264 from `codecs` for 60 s, and the Hub moves H.264 clients to JPEG with a new `config`; the encoder is retried every 5 s. Not in the design.
- **`RestartBudget`**: three restarts (0.5, 1, 2 s), given back only by a stream that ran for 10 s and delivered a sample; then `failed`, with a retry every 30 s. Stream error -3817 (stopped from the system's screen-recording menu) is not restarted at all until every viewer has left and one returns. Reason: the attempt counter was reset by every start, so a stream that died at once restarted forever, and the owner's "stop" was overridden within a second.
- **Test command for the mask refresh**: `POST /api/test/source?do=mask-refresh` (`--test-hooks` only) takes the refresh picture at once, and `/api/test/stats` reports `maskRefreshes` and `maskRefreshMisses`. Reason: whether a screen is ever still enough to need the refresh depends on what else runs on the Mac (on the development host the stream never was), and the path has to run for its one assumption to be checked: that a screenshot through the stream's filter and configuration has the stream's size and placement. Tier 2 checks that.
- **A failed stall probe is retried after 30 s**, and no stall is counted while the display sleeps.
- **Rate state does not survive a session**: when the last H.264 client leaves, the adaptation state and the bitrate credit are cleared.
- **Rate adaptation on queueing delay.** `AckDelayEstimator` keeps the lowest delay of the last two minutes as the baseline of the path; `RateAdapt` gets `ewma - baseline`, only when new samples arrived or frames are unacknowledged. The browser acknowledges a lone frame at once (5.4 says "within 100 ms"). Reason: with absolute thresholds a healthy 240 ms path plus the 100 ms ack hold read as congestion and the stream sank to the floor; a stale estimate kept cutting a stream that had stopped.

Input:

- **Releases bypass every gate** (rate lanes, chord policy, gates A to D, queue capacity and age, a kind of action that was switched off): a key or button that went down gets its up. When a kind is switched off after a side effect, what it holds is released first. The tier 1 test that fixed "the up is not delivered after the kind was switched off" was changed to the opposite.
- **Key-up on the pid route carries no Command flag**, and background text is posted with the same authentication envelope as keys.
- **No defocus record is posted to a target that became frontmost**, and `FocusSession` re-reads the front process before it restores.
- **`KeyPolicy.decide` takes the modifiers the event will carry** (`eventMods`, after `LayoutMap` added Shift): a hard-deny chord cannot be built from a character whose key needs Shift on the Mac's layout. The intent (what the user meant) is still what the allowlist is matched on.
- **`LayoutMap` reads the NoDeadKeys state correctly** (bit mask instead of bit number).
- **Takeover idle check** allows for the idle counter being reset by Keyhole's own HID posts: the time of its last post is remembered, and "idle" means idle before that post and no local activity since. Whether such posts reset the counter is still unmeasured (`HostProfile.hidPostsResetIdle` is written by nothing).
- **Key repeat**: a repeat that loses a gate (the controller left during the focus check) no longer forgets that the key is held, so the release that follows still posts its key-up. An up for a key whose down was never accepted is dropped.

Browser client:

- **Liveness by ping age**: the page closes a connection when a ping has been unanswered for 20 s, not when no message came (a still picture sends nothing).
- **IME**: the `input` event after `compositionend` is swallowed only when it is the composition's own (by `inputType`, or by equal text where there is no `inputType`); a character typed in the same turn is sent.
- **Text coalescing**: queued text is merged into pieces up to the chunk size, so a held key is not delivered seconds late.
- `caps.drag` is honoured (no moves while a button is held when it is false); `k.ch` uses the same acceptance rule as the server (`isKeyCharacter`, with a vector shared by both test suites).

Packaging and command line:

- **`sign.sh` with a one-time identity**: when the key is gone it checks that the bundle carries that identity's signature and leaves it; otherwise it fails with the reason. It no longer tries to unlock a deleted keychain. `make-signing-identity.sh --mode once` is the only step that signs with such an identity.
- **`install.sh`** signs a staging copy before it touches the installed app or the agent, creates `~/Library/Logs/Keyhole`, and loads the agent only when `auth.json` and `config.json` exist.
- **LaunchAgent**: `StandardErrorPath`/`StandardOutPath` point to `agent.log` in the log directory. **`serve` under launchd ends a start failure with exit code 0** after writing the reason and the `kickstart` command; the design's `KeepAlive {SuccessfulExit: false}` otherwise respawned it every 10 s. A crash still restarts it. "Under launchd" is `getppid() == 1`.
- **`--allow-pasteboard-text` and `--wake-display-on-connect`** produce a warning and are marked "NOT IMPLEMENTED" in the help; `allow-pasteboard-text` is no longer a risk flag in the audit log.
- `scripts/gen-web-assets.sh` no longer splits file names at spaces.

Documents:

- `docs/protocol.md` is section 5 of the design with the implementation's changes folded in, not a second independent text; where they differ, `protocol.md` describes the code.
- The design's appendix about the research host was removed, and its header now says that `R/` paths refer to unpublished research notes.

Review suggestions not adopted, or adopted in part:

- Command- and Control-layer tables in `LayoutMap` (only the NoDeadKeys mask was fixed).
- The self-test extensions, except the chunk-boundary text sample and the two recording rules (see "Current status").
- Masking overlays on negative layers.
- Feeding device-lane failures into the global and daily lanes.
- Implementing the display wake: declared instead, because it could not be observed on the development host without putting the owner's display to sleep.

Tests of this stage: the reproductions written by the reviews now pass and stay as regression tests (`Tests/KeyholeCoreTests/ReviewFixTests.swift`, `Tests/KeyholeHostTests/*ReviewTests.swift`, `e2e/security-review.test.mjs`, `e2e/review-*.test.mjs`, `e2e/scripts.test.mjs`). `e2e/server.test.mjs` expects the `v2` device marker; `ConfigTests.testRiskFlags` no longer expects `allow-pasteboard-text`; the client tests for the H.264 acker and for paced text were rewritten for the new rules.


## README and documents (final pass)

- The task text for this pass names the option `--app`; the option that exists is `--target` (design section 11, `keyhole help`). The READMEs use `--target`.
- `README.zh-CN.md` is a translation of `README.md`, not of the other documents: `docs/*.md` and `SECURITY.md` exist in English only, and the Chinese README says so.
- The READMEs lead with the use case (reach your own Mac's native apps from another computer's browser), which the design does not state. Because no real application has been captured or driven by this project, the same READMEs open with that fact, answer "does it work with WeChat or the Claude desktop app" with "unknown, untested", and put all input delivery in the "implemented, not yet verified" column.
- The comparison table (remote desktop, an app in a container, Mac-to-Mac window tools) compares categories from public descriptions; no other product was installed or measured, and the table says so. Section 17 rules out "first single-app streamer"; the READMEs say other such projects exist.
- `docs/images/fixture-in-browser.png` is the tier-2 browser test's screenshot of headless Chrome showing `KeyholeFixture` (copied from `e2e/artifacts/browser-h264.png`). It shows no other application.
- `e2e/scripts.test.mjs` gained a test that holds both READMEs to section 17: the three "does not" statements, the three-column status table, the same options in both languages, and a list of words neither may contain.
- `swift build -c release` was run for the first time in this pass and succeeds; the quick start uses the release binary. Nothing else about the release configuration was tested (the test tiers run the debug build).

## Measured with a real target (WeChat 4.x for macOS, Qt) after the first release

- **Qt text path.** The design sent text to Qt targets through Accessibility (`kAXSelectedText`).
  WeChat exposes no focused element through Accessibility, so every chunk was refused with
  `outside_target`. Unicode key events routed to the pid do arrive (ASCII and Chinese typed into
  the search field, then deleted with Backspace and Escape). Qt targets now use the Unicode path;
  the Accessibility path is unused.
- **`act restore` reopens a closed window.** A chat client keeps running after its last window is
  closed; un-hide and un-minimise find nothing. `restore` now also asks LaunchServices to reopen
  the application without activating it (measured: the WeChat window comes back, the system front
  application does not change).
- **Background input on WeChat, as measured on one Mac (macOS 27, WeChat 4.x):** clicks on the
  sidebar tabs and the search field, wheel scrolling of the chat list, keys and text work on the
  background path; the real cursor did not move and the system front application did not change.
  Not exercised: the message composer, sending, context menus, file panels, drags, mini programs.
- **One unexplained observation.** Once during these runs the WeChat window zoomed to the full
  display width right after a click near the lower edge of the search field. A double click on
  the title strip restored it. Five further attempts with the same click, on fresh and on running
  servers and with both target kinds, did not reproduce it; the Mac's owner may also have been at
  the machine. Recorded here because it is not understood.

## File and clipboard transfer (`--allow-upload`, `--allow-clipboard-out`)

- The feature extends the design rather than deviating from it; its normative text is
  `docs/transfer.md`, and every difference between that text and the code, including the changes
  made after review, is recorded in the "Deviations" section at its end (browser client, server,
  integration, review fixes), not repeated here.
- Design 12.3 "`serve` never prompts" has one exception with `--allow-clipboard-out`: opening a
  copied file below a protected folder can raise a consent prompt for Keyhole (transfer T2.2, F4);
  at most 2 such opens may be outstanding, and a folder that blocked is not tried again for 600 s.
- Design 9.4's pasteboard text fallback (`--allow-pasteboard-text`) is still not implemented;
  transfer never puts remote text on the Mac's pasteboard.
- `doctor` gained the checks `pasteboard-access` and `transfer-dir`; `pasteboard-access` reports
  the process that runs `doctor`, which can differ from the installed app.
- Tier 3 part 2 ran `e2e/transfer-input.test.mjs` on the development host with the signed
  development build; the manual checklist of transfer T11.5 has not been run.

## Panel-service signal counts only a service with an on-screen window (measured with WeChat 4.x)

- The second, AX-independent file-panel signal (design 9.3) held every newly seen target window
  `unknown` whenever a `com.apple.appkit.xpc.openAndSavePanelService` process answered for the target.
  On macOS 27 that process outlives its panel: after a WeChat file panel was closed it stayed for
  more than 90 minutes with only an off-screen window, and every click and key to WeChat was
  refused with `blocked_window` (each new capture start re-admits the windows, so they were all
  "first seen" after the service started). The signal now counts such a process only while it owns
  an on-screen window (`CGWindowListCopyWindowInfo` with `optionOnScreenOnly`). The Accessibility
  classification of the panel itself is unchanged, and tier 3 "an open panel takes no pointer input
  and only Escape" still passes. A panel on another Space no longer triggers this second signal;
  the AX verdict still applies there.

## Pointer input to tracking menus

- On button down, menus absent from the application's AX window list can now receive a click on
  CG popup-menu layer 101. Other layers require an AX menu or menu item at the click with the same
  owning pid and CG window ID. Both paths require a successful AX window and sheet lookup,
  operable listed windows and no active open/save panel service. A large masked unknown window
  remains blocked. The router checks the window again after the AX query. Under takeover an
  unknown menu also needs a fresh point verdict and topmost-window check before each HID post.
- Point-specific admission applies to pointer presses. It does not cache a menu classification
  for other controls or expose the window in the capture. The native menu role and window layer
  for a particular WeChat version still need measurement on that version.
