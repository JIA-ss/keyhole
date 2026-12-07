# Deviations from docs/design.md

One bullet per deviation, with the reason. Appended by each work package.

## Browser client and Node tests (`Web/`, `e2e/`)

- `e2e/proto.test.mjs` covers the client codec only (frame header, client messages, server message parsing against hand-built vectors). The server cases the design lists under that name (slow-header deadline, smuggling shapes, foreign Host -> 421, security headers of the real server) are not written: this work package had no server to run against.
- `e2e/proxy.test.mjs`, `e2e/stream.test.mjs`, `e2e/browser-input.test.mjs`, `e2e/input.test.mjs`, `e2e/lib/bidi.mjs` and `e2e/lib/fixture.mjs` are not written. Instead: `e2e/lib.test.mjs` tests the helpers (`wsframe`, `wsclient`, `decode`, `proxy`) against a scripted fake server, and `e2e/client-browser.test.mjs` (opt-in, `KEYHOLE_BROWSER=1`) drives the real page in headless Chrome against that fake server. Reason: same as above; the real-server versions have to be added once the Host exists. Real-form login/logout, restart -> `/login` and `__Host-kh` are therefore only exercised against the fake server's stand-ins.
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

- `KeyholeHost` contains only `App/AppMain.swift` (`keyholeMain`): it parses the command line with Core's `ArgParser`, answers `version` and `help`, exits 4 on a usage error and exits 1 with "not implemented" for every other command. No server, capture, encoder or input code exists yet.
- `KeyholeFixture` is a placeholder executable that prints one line and exits; it opens no window.
- `KeyholeHostTests` holds one placeholder test. The tier 1 items that need Host code are not written: encoders on synthetic buffers (increasing PTS across refreshes), record-getter agreement, listener port-in-use exit path, asset drift.
- `README.md`, `SECURITY.md`, `docs/` other than this file and the design, `scripts/` and `packaging/` are not written.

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
- `SessionStore` evicts the session with the oldest user activity when 8 exist and a ninth is created. The design gives the cap, not the victim.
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
