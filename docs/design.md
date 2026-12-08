# Keyhole v0.1 — Architecture and Implementation Design (revision 2)

Status: the design that the code in this repository implements. Where the code differs, `docs/deviations.md` says so and wins: its "Current status" section lists what is missing or different at HEAD. What has been run and what has not is in `docs/testing.md`. Date of the design: 2026-12-07. Research host: Mac mini M4, macOS 27.0.1, Swift 6.4.2, Node 26.13.1, Google Chrome installed.

Evidence tags: **[V]** verified-by-local-test, **[V2]** verified-by-local-test in this revision, **[S]** confirmed-in-source-or-official-docs, **[A]** author-claim, **[I]** inference, **[U]** unverified. `R/` means `research/`: the spike sources and logs written while this design was researched. **They are not part of this repository and are not published.** An `R/...` reference therefore names where a result came from, not a file a reader can open; the results that matter for the product are re-checked by the tests listed in `docs/testing.md`.

New local evidence in this revision (capture-only or compile-only; nothing clicked or typed; the only capture target was the self-made spike window):

| Finding | Evidence |
|---|---|
| Per-target `.swiftLanguageMode(.v6/.v5)` in `swiftSettings` builds with tools 6.0; a `struct` parser with `mutating feed` crosses modules | `R/revise/pkg` [V2] |
| SCK 420f buffers carry `YCbCrMatrix = ITU_R_709_2`, primaries and transfer 709, with and without `colorMatrix` set | `R/revise/cap2.swift` [V2] |
| `SCStreamFrameInfo.dirtyRects` are **output-surface pixels relative to the stage**: 600x400 at k=1, 900x600 at k=1.5, 1200x800 at k=2 for a 600x400 pt window; `(100,50,600,400)` when the stage starts 100/50 pt before the window at k=1 | `R/revise/cap2.swift` [V2] |
| `k = scaleFactor * contentScale` (2 x 0.5 = 1, 2 x 0.75 = 1.5) | same [V2] |
| `NWListener(using:)` with `requiredLocalEndpoint` reports a busy port asynchronously as `.failed(EADDRINUSE)` within milliseconds, with `allowLocalEndpointReuse` true or false | `R/revise/nw.swift` [V2] |
| `CGWindowListCopyWindowInfo(onScreenOnly)` costs 0.31 ms median, 2.5 ms p95, one 65 ms outlier (22 windows, 200 calls) | `R/revise/nw.swift` [V2] |
| `+[SLSEventAuthenticationMessage messageWithEventRecord:pid:version:]` responds; `SLSConnectionGetPID`, `SLEventSetIntegerValueField`, `SLEventGetEventRecord`, `responsibility_get_pid_responsible_for_pid`, `GetProcessForPID` resolve | `R/revise/chk.swift`, `R/review/sym.swift` [V2, presence only] |
| Compiles against the 27 SDK: `NSRunningApplication.activate(from:options:)`, `AXUIElementSetMessagingTimeout`, block-based `VTCompressionSessionEncodeFrame(... outputHandler:)` on a session created with a nil callback, `CVBufferCopyAttachments`, `SCFrameStatus.idle`, `DistributedNotificationCenter`, `IsSecureEventInputEnabled` (needs `import Carbon.HIToolbox`) | `R/revise/chk.swift` [V2, compile only] |

---

## 0. What v0.1 is, and the honest limits

Keyhole streams the windows of ONE chosen macOS application to a plain browser over one HTTP port (HTTP + WebSocket only) and routes the remote user's pointer, wheel, keys and IME-committed text to that application only.

| Area | v0.1 |
|---|---|
| Video | One ScreenCaptureKit stream, app-filtered, cropped to the app's on-screen windows; H.264 (VideoToolbox low-latency, AVCC) to WebCodecs on secure contexts; JPEG frames everywhere else |
| Input | Left click, double click, wheel, keys, allow-listed chords, Unicode text; background delivery (no cursor move, no activation) by default; visible "takeover" pointer fallback the Mac owner must enable |
| Confinement | Pointer only on admitted windows of the target process group; server-rebuilt modifier flags; default-deny chord policy; file panels and full-display overlays blocked, fail-closed; right-click, clipboard chords and pointer modifiers off by default; view-only mode |
| Auth | Password (PBKDF2, 12+ characters) -> in-memory session cookie; mandatory Host allowlist; per-client, global and daily limiter with device cookie; separate LAN password |
| Packaging | SwiftPM, zero third-party dependencies; signed `Keyhole.app` with a stable self-signed identity; per-user LaunchAgent |

Limits, stated up front:

1. **Nothing about input delivery has been run on this host** (no Accessibility/PostEvent grant). Every delivery statement is [A]/[S] from cua, mac-cua, yabai and Qt sources. Each is isolated behind `InputBackend`, a capability table and a self-test.
2. Background path: no hover, no reliable drag in Chromium/Electron, no right-click on Chromium web content [A]. Pop-up menus opened in a background app take key focus from the local user's window [A].
3. WeChat 4.x (static Qt + Skia [V by string inspection]) may not accept background input [U], and its windows may not be classifiable through Accessibility [U]. Then the owner's choices are takeover mode (real cursor moves, app is activated, only while the Mac is locally idle) and `--unsafe-no-panel-guard` (file panels become operable). Both are opt-in and both are named for what they cost.
4. The focus record makes the target believe it is key while another app is frontmost (second caret, possible read receipts) [A].
5. Confinement holds on the **background path** by construction (events are addressed to a pid). Under **takeover** it is best-effort: pointer events go through the HID tap after a synchronous check, and a race of a few milliseconds remains (9.4).
6. The "bypass the system private window picker" alert returns about every 30 days and cannot be removed by a self-signed build [V existence, A entitlement].
7. **Confinement is input routing, not a sandbox.** If the target app can run commands, browse the web or read files, the remote user can too; for such apps the password is equivalent to the owner's macOS account (10.6).
8. Known default system shortcuts are blocked on a best-effort basis; user-customised hotkeys are not covered.
9. The target app can show other apps' pixels inside its own windows (its own screenshot overlay, a screen-share picker, picture-in-picture). Full-display overlays are blacked out; smaller cases are not detectable (6.6).
10. Plain-HTTP LAN access is view-only unless the owner passes `--lan-allow-input`, because an on-path LAN attacker can read and inject.

Out of scope for v0.1: audio, file transfer, drag and drop, clipboard sync, cursor-shape sync, multi-display, other Spaces / native full screen, dirty-rect JPEG, touch input, in-process TLS, multi-line text.

---

## 1. Decisions and the alternatives they beat

| Decision | Chosen | Strongest alternative and why not |
|---|---|---|
| Capture | One `SCStream`, `SCContentFilter(display:including:[app]+helpers, exceptingWindows:[])`, `sourceRect` = union of the app's on-screen windows [V: pixel-exact, covered windows captured, occluder absent, popups/menus/open panel join — `R/spike`] | One stream per window: N encoders, JS compositing, reported blank for some apps on macOS 26 [A]. Roadmap only |
| HTTP/WS server | Hand-written HTTP/1.1 + RFC 6455 on one `NWListener` [V: 29/29 protocol tests] | `NWProtocolWebSocket` cannot answer plain HTTP on the same port [V]. SwiftNIO: third-party dependency |
| Primary codec | H.264 High, low-latency rate control, AVCC + avcC [V in Chrome 158 and a Firefox-152 engine on macOS] | Annex B (debug switch); standard rate control (compatibility switch) |
| Fallback codec | Full-frame JPEG via ImageIO, cumulative ack window of 2 | MSE/fMP4 (muxer, buffering); WASM decoder (violates vanilla-client rule) |
| Pixel format | `420f`, matrix 709 [V2], for both encoders | Second BGRA stream: doubles capture cost |
| Window truth per frame | Fresh `CGWindowList` snapshot for every forwarded frame and every button-down (0.31 ms median [V2]) | 5 Hz polled snapshot: stale geometry, late overlay/panel detection (review findings) |
| Input default | Pid-routed events with window stamping; target-only focus record [S cua; delivery U] | HID tap as default: always moves the cursor. yabai-style focus: changes front process [S] |
| Takeover | HID tap for pointer only, checked before every post; keys and text stay pid-routed | HID tap for keys too: a focus change mid-burst types into another app. Kept only as `--unsafe-takeover-hid-keys` |
| Chord policy | Default-deny on character semantics + allowlist + non-overridable hard-deny; pointer/wheel flags rebuilt on the server | Blocklist only; trusting client modifier bits |
| File-panel guard | Fail-closed admission: a window receives input only after it is classified | Layer-only degradation with input still on (review blocker) |
| Host check | Mandatory allowlist, `421` before routing; Origin compared against the list | Origin == Host: no DNS-rebinding protection |
| Clipboard | Mac clipboard chords off by default; the browser's own paste becomes a `text` message | Cmd+V/C/X on by default: leaks and overwrites the owner's clipboard |
| Identity | Signed `.app`, self-signed certificate in a dedicated keychain whose password is never stored | Ad-hoc signing (requirement = cdhash, changes each build [V]); password file on disk (silent TCC-bypass primitive) |
| Web assets | Generated Swift source with a drift test, plus `--web-root` | `Bundle.module`: fragile lookup inside a hand-assembled `.app` [I] |

---

## 2. Repository layout

```
keyhole/
  Package.swift  LICENSE (MIT)  README.md  SECURITY.md  Makefile
  docs/        design.md  protocol.md (normative, section 5)  threat-model.md  permissions.md  testing.md  caddy.md  keys.md  roadmap.md
  packaging/   Info.plist.in  dev.keyhole.app.plist.in  Caddyfile.example
  scripts/     gen-web-assets.sh  make-signing-identity.sh  make-app.sh  sign.sh  install.sh  uninstall.sh  dev-run.sh  test-capture.sh  test-input.sh
  Sources/
    KeyholeCore/      pure logic (Foundation, CryptoKit, CommonCrypto, Security). No AppKit, no permissions.
    KeyholeHost/      macOS frameworks (Network, ScreenCaptureKit, VideoToolbox, CoreGraphics, ApplicationServices, AppKit, IOKit, Carbon.HIToolbox).
    keyhole/          executable, main.swift only
    KeyholeFixture/   executable, self-made test window app
  Web/         login.html login.css index.html app.css app.js proto.js video.js layout.js input.js keymap.js winkeys.js ui.js favicon.svg
  Tests/       KeyholeCoreTests/  KeyholeHostTests/
  e2e/         lib/  proto.test.mjs  proxy.test.mjs  stream.test.mjs  browser.test.mjs  browser-input.test.mjs  input.test.mjs
```

`Package.swift` (`// swift-tools-version: 6.0`, `platforms: [.macOS(.v14)]`, no dependencies). Language mode is stated **per target** in `swiftSettings` [V2 that this builds]:

| Target | Kind | `swiftSettings` | Why |
|---|---|---|---|
| `KeyholeCore` | library | `[.swiftLanguageMode(.v6)]` | pure value types; all public types `Sendable` |
| `KeyholeHost` | library, depends on Core | `[.swiftLanguageMode(.v5)]` | SCK/VT/CG/AX callback types are not Sendable; state is queue-confined (section 4) |
| `keyhole` | executable, depends on Host | `[.swiftLanguageMode(.v5)]` | top-level code calling into Host |
| `KeyholeFixture` | executable, AppKit only, no dependency on Core/Host | `[.swiftLanguageMode(.v5)]` | AppKit + background stdin reader; `CommandReader` hops to `DispatchQueue.main.async` before touching any window or the log |
| `KeyholeCoreTests` | test | `[.swiftLanguageMode(.v6)]` | |
| `KeyholeHostTests` | test | `[.swiftLanguageMode(.v5)]` | touches CGEvent/CVPixelBuffer/VT types |

Private symbols are resolved at run time with `dlsym`; nothing links a private framework at build time.

---

## 3. Source files

### 3.1 KeyholeCore

Stateful codecs are `struct`s with `mutating` methods and are owned by exactly one object on one queue (`mutating` on a class method does not compile [V]). No class in Core needs `@unchecked Sendable`.

| File | Responsibility |
|---|---|
| `Wire/VideoFrameHeader.swift` | 20-byte header encode/decode |
| `Wire/ClientMessage.swift` | `enum ClientMessage` (hello, set, idr, ack, ping, ua, m, b, w, k, text, act, ctl); `parse(_:) throws(WireError)`; strict ranges, NaN/inf rejected; `mods` masked to bits 0–3 |
| `Wire/ServerMessage.swift` | `enum ServerMessage` (hello, config, geom, state, pong, note, bye, err); deterministic JSON |
| `Wire/WireLimits.swift` | every numeric limit (5.6) |
| `HTTP/HTTPParser.swift` | `struct HTTPRequestParser { mutating func feed(_: Data) -> ParseResult }`; strict rules of 5.1 |
| `HTTP/HTTPResponse.swift` | serialisation; `SecurityHeaders.build(host:requestClass:)` |
| `HTTP/WebSocketCodec.swift` | `wsAcceptKey`; `struct WSFrameEncoder`; `struct WSFrameDecoder { mutating feed }`; close codes |
| `HTTP/HostPolicy.swift` | `struct HostPolicy` (allowlist); `RequestClass` (.proxiedHTTPS, .loopback, .cleartext); `classify(peer:headers:)`; `originAllowed` |
| `HTTP/RequestSecurity.swift` | `clientKey(peer:xff:trusted:)` (IPv4 /32 or IPv6 /64), cookie parse/build per class |
| `HTTP/ConnectionAdmission.swift` | `struct ConnectionAdmission`: pools, per-client caps, eviction choice, deadlines |
| `Auth/PasswordHash.swift` | PBKDF2 records (`main`, `lan`), verify, strength floor, generator |
| `Auth/SessionStore.swift` | `struct SessionStore` (owned by `net`): create, lookup(token, class), userActivity, revoke, revokeAll, sweep |
| `Auth/LoginLimiter.swift` | `struct LoginLimiter` (owned by `net`): per-key, global, daily and device lanes |
| `Auth/DeviceCookie.swift` | sign/verify device marker (HMAC-SHA256), denylist |
| `Input/KeyCodes.swift` | `VK` constants; `Mods` (wire bits 1/2/4/8 only); `cgFlags(mods:vk:)` derives SecondaryFn/NumericPad from the vk alone |
| `Input/KeyPolicy.swift` | `KeyIntent { key: .char(Character) / .named(VK), mods }`; `decide`; hard-deny, default allowlist, gated chords, context rule |
| `Input/PointerPolicy.swift` | `pointerFlags(wire:options:)`, `wheelFlags(wire:options:)`, button policy |
| `Input/TextPlan.swift` | sanitise (9.2), chunk to 16 UTF-16 units without splitting pairs |
| `Input/InputEvent.swift` | validated events; `InputValidator` with per-kind rates |
| `Input/InputBudget.swift` | `struct InputBudget`: bounded pending counts (64 events, 8192 text units), staleness TTL, overflow accounting |
| `Input/PointerGrab.swift`, `Input/KeyState.swift` | grab and pressed-key state machines, `releaseAll()` |
| `Geometry/StageGeometry.swift` | `WindowRect { id, pid, layer, rect, alpha, cls }`; `StageGeometry`; `GeomKey`; `mapNormalized`; `hitTest`; `reanchor`; `fromFrame` |
| `Geometry/StagePlanner.swift` | stage decisions; `outputSize(stage:scaleMode:viewport:ceilings:)` |
| `Geometry/WindowRules.swift` | CG-only class rules: overlay test, popup layers, coverage maths |
| `Stream/FlowControl.swift` | `H264Flow`, `JPEGFlow` (cumulative ack validation) |
| `Stream/RateAdapt.swift` | ack-delay estimator, AIMD bitrate and fps decisions |
| `Stream/DirtyRectFilter.swift` | `windowRectPx`, `shouldEncode`, large-dirty test |
| `Stream/SettlePlan.swift` | refresh schedule after the last real frame / forced keyframe |
| `Stream/AVC.swift` | codec string, avcC parse, AVCC -> Annex B |
| `Config/Config.swift`, `Config/ArgParser.swift`, `Config/RiskyTargets.swift` | config with precedence and validation; built-in list of full-access bundle ids |
| `Log/Log.swift`, `Log/Audit.swift` | `LogValue`-only logging, `Redacted<T>`, sinks; audit JSON lines |
| `Util/Clock.swift`, `Util/Base64URL.swift`, `Util/Locked.swift` | injectable clock; base64url; unfair-lock box |

### 3.2 KeyholeHost

| File | Responsibility |
|---|---|
| `Net/HTTPWSServer.swift` | one `NWListener`; `final class Peer` (owns its `HTTPRequestParser` and `WSFrameDecoder` structs; HTTP then WS on one connection; deadlines; `pendingBytes`) |
| `Net/AppRouter.swift` | host check, routes, login/logout, WS upgrade, status JSON |
| `Net/WebAssets.swift`, `Generated/WebAssets.generated.swift` | static lookup; generated table |
| `Net/TestHooks.swift` | `--test-hooks` only: `/api/test/input-log`, fake clock advance; refused inside an app bundle |
| `Session/ClientSession.swift` | per-WebSocket state: role, codec, epoch, seq, flow, rate estimator, paused, viewport |
| `Session/Hub.swift` | clients, controller arbitration, fan-out, state broadcasts, expiry, input epoch |
| `Target/TargetResolver.swift` | target group, `TargetKind`, launch/terminate watch |
| `Target/WindowTracker.swift` | `snapshotNow()` (synchronous CGWindowList) + 5 Hz timer; publishes `WindowSnapshot` |
| `Target/PanelGuard.swift` | serial `ax` queue; AX classification, admission table, focused-window verdict, panel-service signal |
| `Target/SystemState.swift` | permission preflights; lock (session dictionary + distributed notifications), on-console, display asleep; Secure Input; responsible-process diagnostic |
| `Capture/SCKShim.swift` | preflight guard + first-answer-wins + timeout wrappers for every SCK call, including the screenshot probe |
| `Capture/CaptureEngine.swift` | stream lifecycle, `makeConfig`, sample handler, bounded restart |
| `Capture/FrameStore.swift` | last complete frame, luma hash, retained-surface counter |
| `Capture/StallProbe.swift` | screenshot probe through `SCKShim` |
| `Capture/MaskPainter.swift` | pooled copy with black rectangles for blocked windows |
| `Encode/H264Encoder.swift`, `Encode/JPEGEncoder.swift`, `Encode/VideoPipeline.swift` | encoders; latest-wins slot, geometry ids, settle refreshes, per-client delivery |
| `Input/InputRouter.swift` | the only input entry point: gates A–D |
| `Input/InputQueue.swift` | bounded job queue with epoch and gate-A re-check before every post |
| `Input/InputBackend.swift` | protocol, `ResolvedPointer`, `KeyRoute` |
| `Input/SkyLight.swift` | dlsym bridge with the signature table of 9.7; capability availability |
| `Input/EventFactory.swift` | build and stamp events and focus records; no posting |
| `Input/LayoutMap.swift` | character <-> key code under the Mac's current layout (`UCKeyTranslate`), US fallback |
| `Input/BackgroundBackend.swift`, `Input/AppKitSynthBackend.swift`, `Input/TakeoverBackend.swift` | layers 1–3 |
| `Input/Activation.swift` | activation ladder with verification |
| `Input/FocusSession.swift`, `Input/SideEffectMonitor.swift`, `Input/EffectObserver.swift`, `Input/CapabilityProfile.swift`, `Input/TextInjector.swift` | as named |
| `App/AppMain.swift`, `ServeCommand.swift`, `SetupCommand.swift`, `DoctorCommand.swift`, `SetPasswordCommand.swift`, `SelfTestCommand.swift`, `StatusItem.swift`, `PowerAssertion.swift` | commands and UI |
| `App/ControlWatcher.swift` | watches the support directory: `auth.json` change, `control/unlock-logins` |

### 3.3 Executables, web client, e2e

| File | Responsibility |
|---|---|
| `Sources/keyhole/main.swift` | `keyholeMain(CommandLine.arguments)` |
| `Sources/KeyholeFixture/*` | `main.swift`, `FixtureWindow.swift` (quadrants, corner markers, counter strip, button, text view, secure text field, scroll view, menu item, popup inside and outside the window, full-display overlay, open panel as window and as sheet), `EventLog.swift`, `CommandReader.swift` |
| `Web/login.html`, `login.css` | script-less form |
| `Web/index.html`, `app.css` | viewport, canvas, IME field, toolbar, banners |
| `Web/app.js` | connect, reconnect with status probe, wiring |
| `Web/proto.js` | header decode, builders, clock sync |
| `Web/video.js` | codec choice, `H264Path`, `JpegPath`, decoder epochs, acks, pause |
| `Web/layout.js` | fixed CSS-per-point layout anchored on the stage offset |
| `Web/input.js` | pointer, click counting, wheel, keyboard, IME, coalescing |
| `Web/keymap.js` | `KeyboardEvent.code` -> virtual key for non-character keys |
| `Web/winkeys.js` | non-Mac chord translation table |
| `Web/ui.js` | banners, toggles, stats, take-control confirm |
| `e2e/lib/wsclient.mjs`, `decode.mjs`, `fixture.mjs`, `cdp.mjs`, `bidi.mjs`, `proxy.mjs` | helpers; `proxy.mjs` is a pooling reverse proxy with X-Forwarded-*, latency and throttle |
| `e2e/*.test.mjs` | section 16 |

---

## 4. Process and concurrency model

One process. `NSApplication.shared` on the main thread with activation policy `.accessory`.

| Queue (serial) | Owns |
|---|---|
| main | NSApplication, status item, setup window, NSWorkspace notifications, AXObserver (if any) |
| `net` | listener, every `Peer`, HTTP/WS parsing, `ConnectionAdmission`, `SessionStore`, **`LoginLimiter`**, `Hub`, `ClientSession` |
| `auth` | PBKDF2 only (about 85 ms [V]); pure function, at most 4 pending jobs |
| `capture` | SCStream sample handler, frame gate, `WindowTracker.snapshotNow()` |
| `pipeline` | encoders, `FrameStore`, geometry ids, latest-wins slot consumer |
| `tracker` | 5 Hz window timer when no frames arrive, stage planning |
| `ax` | every AX client call (`PanelGuard`), with `AXUIElementSetMessagingTimeout(appElement, 0.25)` set once per target |
| `input` | `InputQueue`, `InputRouter`, backends (they sleep 15–100 ms between events), `SideEffectMonitor` |

Login flow across queues: `net` checks the limiter and rejects locked requests without queuing; `net` -> `auth` (verify) -> `net` (record result, create session). The limiter and the session store are therefore touched by `net` only.

AX rules: no AX call on main or `input` directly. `input` asks `PanelGuard` synchronously (bounded by the 0.25 s messaging timeout). After one timeout the target is marked `axUnresponsive` for 1 s and every verdict in that second is `unknown` without waiting, so the UI never freezes and input never proceeds on a guess.

Cross-queue data is immutable value types. Published state (`WindowSnapshot`, `SystemState`, `InputGateState`) goes through `Locked<T>`. VideoToolbox output closures capture the session generation **by value** and hop to `pipeline` before touching state (7.1).

---

## 5. Wire protocol (normative, version 1)

### 5.1 HTTP

HTTP/1.1, keep-alive, `Content-Length` bodies only. Head at most 16384 bytes, body at most 8192 bytes (`431` / `413`). Methods GET, HEAD, POST.

**Parser strictness.** Answer `400` and close the connection on: any `Transfer-Encoding` header; more than one `Content-Length`; a length that is not ASCII digits only; bare LF line endings; obsolete line folding; whitespace before the colon; a body or `Content-Length > 0` on GET/HEAD; a request line that is not `METHOD SP target SP HTTP/1.1`. A connection is never kept alive after any 4xx/5xx response.

**Deadlines** (absolute, not idle-based): request head complete within 5 s of its first byte; body within 10 s; response write stalled 30 s closes. Idle keep-alive between requests: 15 s for direct peers, 150 s for trusted-proxy peers (longer than Caddy's 2-minute upstream keep-alive [S, from memory]).

**Connection admission** (`ConnectionAdmission`): 128 connections in total. A connection is *unproven* until a request on it carried a valid session cookie. At most 48 unproven connections; when the pool is full a new connection evicts the oldest unproven one that is not mid-response. Direct peers: at most 8 unproven connections per client key, enforced at accept. Trusted-proxy peers are exempt from the raw per-peer cap; the per-client cap (8) is applied after the head is parsed, on the derived client key (`429` + close). Idle pooled proxy connections do not count as unproven. WebSocket clients: 4.

**Host check, before routing.** `Host` (or `X-Forwarded-Host` when the peer is a trusted proxy) must match the allowlist, else `421 Misdirected Request` and close. Allowlist = `localhost`, `127.0.0.1`, `[::1]`, the literal bind address(es) (with `--bind-all`: every interface address, re-read on `NWPathMonitor` updates), each with the configured port, plus every `--allowed-host host[:port]`.

**Request class** (decides password, cookie and input rights; 10.2): `proxiedHTTPS` (peer in `trustedProxies` and `X-Forwarded-Proto: https`), `loopback` (peer is loopback, not proxied), `cleartext` (everything else).

| Route | Auth | Behaviour |
|---|---|---|
| `GET /healthz` | none | `200 ok` |
| `GET /login` | none | login page; the cleartext class gets the "unencrypted connection" notice variant |
| `POST /login` | none | urlencoded `password` (at most 1024 bytes). Origin rule. Success `303 /` + `Set-Cookie` (session, device). Wrong password `401` + login page. Limited `429` + `Retry-After` |
| `POST /logout` | session | Origin rule; revoke; clear cookie; `303 /login` |
| `GET /` | session | app page; without session `303 /login` |
| static files (exact-match table) | none | |
| `GET /api/status` | session | `200` JSON (state + clients); `401` without session; `503` when the client limit is reached |
| `GET /ws` | session | upgrade. `401`, `403` (Origin), `426`, `503` (4 clients) |
| other | — | `404` |

Every response carries:

```
Cache-Control: no-store
Content-Security-Policy: default-src 'self'; connect-src 'self' ws://<H> wss://<H>; img-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'
X-Content-Type-Options: nosniff
X-Frame-Options: DENY
Referrer-Policy: same-origin
Cross-Origin-Resource-Policy: same-origin
Permissions-Policy: camera=(), microphone=(), geolocation=()
Strict-Transport-Security: max-age=31536000        (proxiedHTTPS only)
```

`<H>` is the canonical text of the allowlist entry that matched, never the raw header. `Referrer-Policy: same-origin` is required: under `no-referrer` a form POST carries `Origin: null` (Fetch, "append a request Origin header" [S, spec from memory]) and the login would be rejected. No inline script anywhere.

**Origin rule** for `POST /login`, `POST /logout`, `GET /ws`: `Origin` must be `<scheme>://<allowlisted host>` with scheme `https` for `proxiedHTTPS` and `http` otherwise; or `Origin: null` together with `Sec-Fetch-Site: same-origin`. Anything else `403`.

WebSocket handshake: `Upgrade: websocket`, `Connection` containing `upgrade`, `Sec-WebSocket-Version: 13`, 16-byte base64 key; `101` with the RFC 6455 accept value. Extensions and subprotocols are never echoed.

### 5.2 WebSocket framing rules

- Client frames masked, RSV zero (1002). Message cap 16384 bytes, enforced from the length header (1009). Valid UTF-8 (1007). Client binary closes 1003.
- Fragments reassembled; control frames may interleave; ping answered; close echoed, then TCP closed after flush.
- Server frames unfragmented, unmasked. Server ping every 15 s; a client silent 45 s is closed.
- More than 300 client messages in one second closes 1008. Per-kind rates: 5.6.
- Close codes: `4001` session expired/revoked/password changed, `4003` shutdown, `4004` version unsupported.

### 5.3 Binary message: video frame (server -> client)

20-byte little-endian header, then payload.

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 1 | `type` | `0x01` H.264 access unit, AVCC; `0x02` JPEG full frame |
| 1 | 1 | `flags` | bit 0 `KEY`; bit 1 `REFRESH` (re-encode of unchanged content); bit 2 `MASKED` (part of the picture was blacked out); bits 3–7 zero |
| 2 | 2 | `epoch` u16 | `config` this frame decodes under |
| 4 | 4 | `seq` u32 | per-connection, first frame 1, +1 per binary message, wraps |
| 8 | 8 | `captureTsMs` f64 | capture time of the **content**, server monotonic ms; for latency display only. Non-decreasing; strictly increasing between non-REFRESH frames |
| 16 | 4 | `geomId` u32 | the `geom` describing this frame |

Three clocks are deliberately separate: the encoder's presentation time (7.1), `captureTsMs`, and the client's decode timestamp (7.4). `config` for `epoch` and `geom` for `geomId` always precede the first frame that references them.

### 5.4 Text messages: client -> server

Unknown fields ignored. Unknown `t` -> `err unknown_type`. Invalid JSON or failed range check -> `err bad_msg`; three in ten seconds closes 1008. First message `hello` within 5 s.

| `t` | Fields | Notes |
|---|---|---|
| `hello` | `v`:1, `codec`:"h264"\|"jpeg", `role`:"control"\|"view", `dpr`, `vw`, `vh` | viewport in CSS px |
| `set` | per connection: `codec`, `vw`, `vh`, `dpr`, `paused`:bool. Controller only: `fps` (5–60), `scale` (0 auto, 1, 2), `kbps` (200–20000), `mode`:"background"\|"takeover" | controller values are clamped to the owner's ceilings; rejected with `note view_only` on a view-only server |
| `idr` | — | rate-limited to 1/s |
| `ack` | `seq`:u32 | **cumulative**: acknowledges every frame with seq <= N (modulo 2^32). Must not exceed the last sent seq nor go backwards (`bad_msg`). H.264: every 2nd frame and within 100 ms of any unacked frame. JPEG: when the client has finished with a frame, drawn or discarded |
| `ping` | `c`:number | every 2 s |
| `ua` | — | "a human touched this page": at most one per 30 s, sent on real pointer/keyboard gestures; refreshes the idle timer |
| `m` | `g`, `x`,`y` in [0,1], `b` (buttons bitmask), `mods` | coalesced per animation frame; droppable |
| `b` | `g`, `x`, `y`, `btn`:0\|2, `down`, `n` (click count; server clamps to 1–3), `mods` | never dropped by the client |
| `w` | `g`, `x`, `y`, `dx`,`dy` ints, each within ±2000, `mods` | |
| `k` | `vk`:0–127, `down`, `mods`, `rep`, optional `ch` (one Unicode scalar, lower case) | `ch` is present when `event.key` is a single character; the server resolves the key code from it (9.2) |
| `text` | `s`: 1–4096 UTF-16 units | committed text or local paste |
| `act` | `a`:"release"\|"restore" | controller only |
| `ctl` | `a`:"take"\|"release" | at most one `take` per 10 s per session |

`mods` bits: 1 Shift, 2 Control, 4 Option, 8 Command. Bits 16 and 32 are reserved and ignored: CapsLock and Fn are never taken from the wire.

### 5.5 Text messages: server -> client

| `t` | Fields |
|---|---|
| `hello` | `v`, `server`, `role`, `target`:{`name`,`bundle`}, `conn`:"https"\|"loopback"\|"cleartext", `caps`:{`input`,`rightClick`,`hover`,`takeover`,`drag`,`pointerMods`,`paste`,`copy`}, `limits`:{`maxText`, `maxFps`, `maxKbps`, `maxScale`}, `chords`:[allowed chord strings] |
| `config` | `epoch`, `codec`:"avc1.XXXXXX"\|"jpeg", `w`,`h` px, `desc` base64 avcC (H.264) |
| `geom` | `g`, `w`,`h` (stage size, points), `k` (px per point), `ox`,`oy` (stage origin minus the origin of the first stage of this connection, points) |
| `state` | `target`:"visible"\|"hidden"\|"no_window"\|"not_running", `session`:"ok"\|"locked"\|"off_console"\|"display_asleep", `perm`:{`capture`,`input`}, `capture`:"running"\|"starting"\|"failed"\|"paused", `input`:"on"\|"view_only"\|"paused"\|"no_permission"\|"no_panel_guard"\|"cleartext_view_only", `mode`, `controller`, `viewers` |
| `pong` | `c`, `s` |
| `note` | `kind`:"key"\|"pointer"\|"text"\|"mode"\|"control", `why`, `n`, optional `by` (logId) — at most 2/s. Reasons: `policy_chord`, `policy_key`, `outside_target`, `blocked_window`, `right_click_off`, `not_controller`, `view_only`, `locked`, `no_permission`, `stale_geom`, `local_user_active`, `newline_removed`, `text_rejected`, `drag_unsupported`, `side_effect`, `rate`, `input_overflow`, `secure_input`, `control_taken` |
| `bye` | `why`:"logout"\|"expired"\|"shutdown"\|"password_changed" |
| `err` | `code`, `msg` |

With `--hide-presence`, `session` is only `ok` or `unavailable`, and `local_user_active` is reported as `busy`. The absolute position of the stage on the Mac is never sent.

### 5.6 Limits (`WireLimits.swift`)

Client message 16 KiB; text 4096 units; geometry history 64; WS clients 4. Per-kind rates per connection: `m` 120/s, `w` 60/s, `b` 30/s, `k` 120/s, `text` 30 messages/s and 2000 units/s, everything else 10/s; excess is dropped with `note rate` (`m` silently). Input queue: 64 pending pointer/key jobs, 8192 pending text units; overflow -> `note input_overflow`, three overflows in 10 s close 1008. JPEG ack window 2. H.264 backstop: stop above 512 KiB pending or 45 unacked frames [U thresholds]. IDR at most 1/s; flow-control resumptions at most one per 2 s.

---

## 6. Capture pipeline

### 6.1 Target resolution

`--target` accepts a bundle id, an app name or `pid:<n>`. The **target process group** is the main pid plus helper pids whose bundle URL lies inside the target's `.app` (`--no-helpers` disables). Recomputed on launch/terminate; `updateContentFilter` when it changes. `TargetKind`: `chromium` (Electron/CEF framework inside the bundle), `qt` (QtCore framework or built-in table), else `appkit`; `--target-kind` overrides.

`serve` refuses to start without `--i-understand-full-access` when the bundle id is in `RiskyTargets` (terminals, browsers, Finder, IDEs, agent apps, System Settings, Script Editor, Keychain Access) or `TargetKind` is `chromium`; it prints and audits the warning of 10.6 either way.

### 6.2 Stream

- **Permission guard.** Every SCK entry point in `serve` goes through `SCKShim`, which first requires `CGPreflightScreenCaptureAccess() == true`. If false: `perm.capture = false`, no SCK call is made, so `serve` never triggers a TCC prompt.
- Shareable content: `SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false)` (5 s timeout, first answer wins, serialised).
- Filter: `SCContentFilter(display:including: groupApps, exceptingWindows: [])` on the display holding most of the target's window area.
- `CaptureEngine.makeConfig`: `pixelFormat = 420f`; `colorSpaceName = sRGB`; `colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2`; `showsCursor = false`; `capturesAudio = false`; `queueDepth = 6` (header: at most 8 [S]); `minimumFrameInterval = 1/fps`.
- `backgroundColor`: the property is `unowned(unsafe)`; assigning a temporary deallocates it at once [V]. `CaptureEngine` therefore keeps `static let stageBackground: CGColor` (#1E1E1E, opaque) and assigns only from it.
- `sourceRect`, `width`, `height` from `StagePlanner`; changes through `updateConfiguration` (43–67 ms, no restart [V]).
- Restart: up to 3 with 0.5/1/2 s backoff, then `capture: failed`, retry every 30 s. Before a restart all retained frames are released.

### 6.3 Stage planning

Desired stage = union of the group's admitted, non-overlay on-screen windows (size >= 2 pt, alpha > 0) intersected with the display, origin floored and size ceiled to 8 pt, minimum 64x64. Rules: same size -> translate; not contained -> grow now; strictly inside -> shrink after 1.0 s of stability; at most 4 size changes per second.

Output scale: `--scale` 2, 1 or auto, capped by `--max-scale`. Auto picks k = 2 only if `Sw*2 <= 3840`, `Sh*2 <= 2160`, `Sw*Sh*4 <= 5,000,000` **and** the controller's `vw*dpr` or `vh*dpr` exceeds the k = 1 output; otherwise k = 1 (a 1x Windows display does not receive 4x the pixels). Above 3840x2160 at k = 1, k = min(3840/Sw, 2160/Sh). Output dimensions are even.

### 6.4 Frame gate (capture queue)

For each sample buffer:

1. `lastSampleAt = now` for **every** status.
2. Status: `.idle` -> drop, no state change. `.blank`, `.suspended`, `.stopped` -> `capture: paused`, drop. `.complete`, `.started` -> require a non-nil image buffer, else drop.
3. `snapshot = WindowTracker.snapshotNow()`: a fresh window list for this frame. New target window ids enter the admission table as `unknown` and are classified (9.3); CG-only rules (overlay) apply immediately.
4. Mask: if any target window intersecting the stage is `overlay`, `filePanel`-masked by option, or `unknown` and larger than the popup rule allows, the frame goes through `MaskPainter` (pooled copy, black rectangles; a cached all-black buffer when the mask covers 95% or more) and gets the `MASKED` flag. An overlay that just disappeared keeps its mask for 2 further frames, because the frame may predate the list.
5. Dirty gate: `windowRectPx = (win.rect − stage.origin) × k_output`, outset 2 px [V2 that dirty rects are output pixels relative to the stage]. Encode when a dirty rect intersects a target window, when a refresh is forced, or when `dirtyRects` is missing or empty on a `.complete` frame (fail open). This drops frames caused by excluded apps redrawing under the crop.
6. Geometry: `GeomKey = (stage, k, ordered [(wid, rect, class)] of target windows)`. A key different from the previous frame's allocates a new `geomId`; so a popup inside the main window, a z-order change or a class change all produce a new id.
7. Put `CapturedFrame { pixelBuffer, contentTsMs, geometry, masked }` into the pipeline's **latest-wins slot** (replacing any frame still waiting).

Retained-surface invariant: at most one frame in the slot, one being processed (the same buffer is what VideoToolbox and the JPEG encoder hold), and `FrameStore.last`. That is at most 3 SCK surfaces against `queueDepth` 6. `FrameStore` counts retained surfaces and exposes the number in stats; a debug assertion fires above 3.

Liveness and stalls:
- Client liveness comes from `pong` and WS pings, never from frames.
- `StallProbe` (through `SCKShim`: 2 s timeout, single flight, result ignored if the stream generation changed) runs when (a) a client is connected and **no sample of any status** arrived for 10 s, or (b) no **complete** frame arrived within 400 ms after an injected click. It compares a 32x32 luma hash with `FrameStore`; a difference restarts the stream. At most one probe per 5 s and at most 3 probe-triggered restarts per 10 minutes, then `capture: failed`.

### 6.5 Coordinate mapping

Space: CoreGraphics global points, origin top-left of the main display.

- `sourceRect = (Sx − Dx, Sy − Dy, Sw, Sh)`; `stage = D.origin + frame.screenRect`; `k = scaleFactor × contentScale` [V2], cross-checked as `outW / Sw`. Second-display behaviour of `screenRect` is [U]; isolated in `StageGeometry.fromFrame`.

Browser (`input.js`), for a pointer event:

```
r  = canvas.getBoundingClientRect()
nx = (clientX − r.left) / r.width      ny = (clientY − r.top) / r.height
button down, or move with no button held:  discard unless 0 <= nx < 1 and 0 <= ny < 1
while a button is held (pointer capture):   clamp nx, ny into [0, 1 − 1e-6]; an up is ALWAYS sent
g  = geomId of the frame currently drawn
```

Server, with `G = geometry[g]` (unknown `g` -> `stale_geom`):

```
P_then = G.stage.origin + (nx, ny) × G.stage.size
hit    = first window in G.windows (front to back) containing P_then          -> (wid, local)
live   = snapshotNow() for a button down; newest published snapshot for moves and wheel
P_now  = live[wid].origin + local          (window gone, or local outside it -> drop)
front  = first TARGET window in live containing P_now
require front.wid == hit.wid               else drop `stale_geom` and force a refresh frame
require class(hit.wid) allows pointer      (9.3)
```

The `front` rule covers a popup that opened, or a z-order change, after the frame the user saw. Foreign windows above the target do not matter on the background path; on takeover the global hit-test of 9.4 applies in addition.

### 6.6 Overlays showing other apps' pixels

A target-owned window on a non-zero layer covering 60% or more of the display frame is class `overlay` (`WindowRules`, CG facts only, no AX): masked in the stream, no pointer, Escape only, `note blocked_window`. This is aimed at in-app screenshot tools (for example WeChat's, [I, unverified here]) that put a frozen picture of the whole desktop into the app's own windows. Not detectable: a normal-layer window showing a screen-share thumbnail, picture-in-picture, an Electron `desktopCapturer` preview. `doctor` warns when the target bundle id appears in `ScreenCaptureApprovals.plist` (best effort [I]) and recommends revoking the target's Screen Recording permission. README lists this limit.

---

## 7. Video encoding and delivery

### 7.1 H.264

Session: `VTCompressionSessionCreate` with `EnableLowLatencyRateControl: true` and a **nil output callback**; frames are submitted with the block-based `VTCompressionSessionEncodeFrame(..., outputHandler:)` [V2 compiles]. The closure captures `generation` by value, and its first statement is a hop to `pipeline`, where a stale generation is discarded. No refcon, so no use-after-free. Teardown on `pipeline`: `VTCompressionSessionCompleteFrames(untilPresentationTimeStamp: .invalid)`, then `VTCompressionSessionInvalidate`.

Properties: `RealTime`, `AllowFrameReordering = false`, `ProfileLevel = H264_High_AutoLevel`, `MaxKeyFrameInterval = 100000`, `ExpectedFrameRate`, `AverageBitRate`. Colour properties (`ColorPrimaries`, `TransferFunction`, `YCbCrMatrix`) are copied from the captured buffer's attachments (`CVBufferCopyAttachments`), which are 709 here [V2]; never constants. `MaxFrameDelayCount` is not set (-12900 [V]). Default bitrate `clamp(round(w*h*fps*0.045/1000), 800, 12000)` kbps [I], capped by `--max-kbps`.

Presentation time: a per-session counter in a fixed 90000 timescale, `pts += 90000 / currentFps` per submitted frame, strictly increasing whatever the content timestamp is. Re-encoding the stored frame therefore never repeats a PTS.

Refresh requests (join, `idr`, resume, settle) are jobs on `pipeline`. If a live frame is waiting in the slot, the request only sets `forceKey` on that frame; `FrameStore.last` is re-encoded only when the slot is empty. Content never goes backwards.

**Settle refreshes** (`SettlePlan`): after the last real frame (slot empty for 200 ms) and after every forced keyframe, `FrameStore.last` is re-encoded 5 more times at 5 Hz with `REFRESH`, so the rate controller can spend bits on a still picture and text sharpens [I that quality converges; asserted in tier 2]. A real frame cancels the remaining refreshes.

Other points: AVCC payload unchanged; `config.desc` = avcC; `config.codec` = `avc1.` + SPS bytes 1–3 [V]. The encoder may drop a frame itself [V]; ignored. Size change: teardown as above, new session, generation + 1, new `config` (epoch + 1) and keyframe. `--encoder standard` and `--annexb` remain as switches.

### 7.2 JPEG

`VTCreateCGImageFromCVPixelBuffer` on the 420f buffer (matrix attachment 709 [V2]) -> `CGImageDestination` (`public.jpeg`, quality 0.6, max pixel size = min(`--jpeg-max-edge`, viewport long edge × dpr from `hello`/`set`)). One encode per frame per distinct size cap. Rate cap 12 fps.

### 7.3 Per-client delivery

**JPEG:** at most 2 frames beyond the cumulative ack; otherwise the tick is skipped.

**H.264:**
- Primary signal: ack delay. The server stamps each sent seq (ring of 256). On `ack N`: `d = now − sentAt[N]`; `ewma = 0.75·ewma + 0.25·d`. `RateAdapt` runs every 500 ms on the **controller's** estimate (or the best client when nobody controls):
  - `ewma > 300 ms` or more than 20 unacked frames: `AverageBitRate × 0.7` (floor 300 kbps); at the floor, halve the delivered fps (frame skipping in the pipeline, minimum 5).
  - `ewma < 150 ms` for 3 s: restore fps first, then add 5% of the ceiling per step up to the configured/`set` bitrate.
- Backstop: above 512 KiB pending or 45 unacked frames the client is stopped and marked `needKey`; it resumes with an IDR, at most once per 2 s. Non-controller clients that cannot keep up live on this backstop only (documented limitation).
- Behind a proxy `pendingBytes` reflects only the loopback hop, which is why ack delay leads. All thresholds are [U] until the throttled-proxy test (section 16).

**Paused clients** (`set {paused:true}`, sent when the tab is hidden): no video is sent; pings continue. When every client is paused, capture stops as if nobody were connected. Resume sends `KEY|REFRESH`.

### 7.4 Client (`video.js`, `layout.js`)

Codec choice: `?codec=` override; `!isSecureContext || !window.VideoDecoder` -> `jpeg`; else `VideoDecoder.isConfigSupported(...)`; on each `config` re-check, and after 3 decoder errors in 10 s send `set {codec:"jpeg"}`.

H.264 path:
- Each `config` creates a new `VideoDecoder` tagged with that `epoch`. Output callbacks of a retired epoch close their frame and return.
- `EncodedVideoChunk.timestamp` is a **local counter** (+1 per chunk fed to that decoder). A map `counter -> {seq, geomId, captureTsMs}` is filled at feed time and pruned to entries at or below the last output; entries of skipped frames are pruned the same way.
- The canvas backing store is resized **only when the first frame of a new epoch is drawn**, and `currentGeomId` is updated in that same step. Between `config` and that frame the old picture, old size and old geomId stay consistent, so pointer events keep mapping against what is visible.
- `decodeQueueSize > 4` or an error: skip deltas, send `idr`.
- Ack: cumulative, every 2nd frame and within 100 ms.

JPEG path: `createImageBitmap(new Blob([payload]))`, one decode in flight, latest wins; after a frame is drawn **or discarded**, `ack` the highest finished seq. Acks are sent from the message/decode path, not from `requestAnimationFrame`.

Layout (`layout.js`): the canvas CSS size is `geom.w × s` by `geom.h × s`, where `s` (CSS px per point) is fixed at the first `geom` to fit the stage into the viewport (at most 1.0 unless the user zooms). The canvas is positioned at `base + (geom.ox, geom.oy) × s`. A stage that grows for a menu therefore extends the picture without rescaling or moving what was already under the pointer. `s` is recomputed only on the Fit button, a browser resize (debounced, also sends `set {vw,vh,dpr}`), or when the stage no longer fits.

Hidden tab: `visibilitychange` hidden -> `act release` + `set {paused:true}`; visible -> `set {paused:false}` and the last decoded frame is redrawn immediately.

Reconnect (`app.js`): the WebSocket API does not expose the handshake status [S, WHATWG]. When a socket closes before `open`, or with 1006, or with 4001/`bye`: `fetch('/api/status', {credentials:'same-origin', cache:'no-store'})`. `401` -> navigate to `/login`; `503` -> "too many clients" banner, retry in 10 s; `200` -> reconnect; network error -> backoff 0.5/1/2/4/8 s (cap 10 s, jitter).

Windows decode behaviour is untested [U].

---

## 8. Window tracking and target state

`WindowTracker.snapshotNow()` = `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)`, front to back, no permission needed for pid/layer/bounds/alpha; titles are never read. Called per forwarded frame, per button down, per takeover pointer post, and by a 5 Hz timer when no frames arrive.

| Target state | Condition | Banner |
|---|---|---|
| `not_running` | no process | "App is not running on the Mac" |
| `hidden` | no on-screen window and the app is hidden | "App is hidden" + Restore |
| `no_window` | running, no on-screen window | "No visible window" + Restore |
| `visible` | at least one on-screen window | — |

`visible` vs not is derived from the window list (WindowServer truth). `NSRunningApplication.isHidden` is read on main only to choose between `hidden` and `no_window`. `act restore` (controller only, never on a view-only server, needs input permission): `unhide()`, then AX `AXMinimized = false` on the first minimized window; it does not activate the app.

**Lock detection, fail-closed.** Locked when **either** signal says so: `CGSSessionScreenIsLocked` present in `CGSessionCopyCurrentDictionary` (absent while unlocked [V], presence while locked [A]) polled each second, **or** the distributed notification `com.apple.screenIsLocked` was received without a later `com.apple.screenIsUnlocked`. `off_console` from `kCGSSessionOnConsoleKey`; `display_asleep` from `CGDisplayIsAsleep`. In `locked` and `off_console` the stream stops and input is refused; in `display_asleep` input is refused. `doctor` prints "lock detection unverified" until one lock/unlock cycle has been observed by both signals (stored in `host-profile.json`). "Lock screen stops stream and input" is a release-blocking manual check.

**Secure Input** (`IsSecureEventInputEnabled()`): shown by `doctor`; a hard gate (`note secure_input`) for the AX text fallback and for `--unsafe-takeover-hid-keys`. It is not a gate for pid-routed keys (see section 20).

---

## 9. Input pipeline

### 9.1 Queue and gates

`InputQueue` (bounded by `InputBudget`): jobs carry `{inputEpoch, kind, payload, enqueuedAt}`. Limits: 64 pending pointer/key jobs, 8192 pending text units; a job older than 1.5 s (text 5 s) at dequeue is dropped. `Hub` bumps `inputEpoch` and flushes the queue on: Pause input, controller change, WS close, session revoke/expiry, `Disconnect all`, password change, lock. A flush is followed by `releaseAll()`.

| Gate | When | Check | On failure |
|---|---|---|---|
| A. Role and state | at arrival **and again immediately before every post** (and between text chunks) | job epoch == current; sender is the controller; not `--view-only`; not paused; session valid and of an input-capable class; `session == ok`; `target == visible`; `perm.input`; panel guard available | drop, `note` |
| B. Policy | at arrival | keys: `KeyPolicy`; text: `TextPlan`; pointer/wheel: `PointerPolicy` | drop, `note` |
| C. Confinement | before post | mapping and hit-test (6.5); window admitted and class allows; keys: focused-window verdict (9.3) | drop, `note` |
| D. Backend | post | capability available; side-effect monitor | `note`, possible downgrade |

With `--view-only`, `InputRouter` is never constructed, and `act`, `ctl` and controller-only `set` are rejected with `note view_only`. "view" as a client role is a UI choice, not a privilege boundary.

**PointerPolicy (server-side flag rebuild).** The wire `mods` on `m`/`b`/`w` are advisory. The flags placed on the event are:

| Event | Kept by default | Opt-in |
|---|---|---|
| pointer (`m`, `b`) | Shift | Control with `--allow-right-click` (Control+left is a context click in AppKit); Command and Option with `--allow-pointer-mods` |
| wheel (`w`) | Shift | Command and Option with `--allow-pointer-mods`; Control never (system screen zoom) |

`btn: 2` is refused unless `--allow-right-click`. Middle and side buttons do not exist in the protocol.

`PointerGrab`: an accepted down on W starts a grab; while grabbed, moves and the up go to W with the point clamped to W inset 1 pt. An up without an accepted down is dropped. Moves without a grab are forwarded only with `caps.hover`. `KeyState`: an up without an accepted down is dropped. Held keys and buttons are released on controller change, WS close, `act release`, flush, or 10 s without any message from the controller.

### 9.2 Key and text policy

**Key identity.** Policy is evaluated on character semantics, because macOS matches key equivalents by character under the Mac's layout. For a `k` message the router builds `KeyIntent`:
- `ch` present: `.char(ch)`; the key code is found with `LayoutMap.keyCode(for: ch)` (reverse `UCKeyTranslate` table of the Mac's current layout over the unshifted and shifted planes; falls back to the US table). If the character needs Shift on the Mac layout, Shift is added.
- `ch` absent: if the vk produces a printable character under the Mac layout, `.char(thatCharacter)`; else `.named(vk)`.

**Decision order.**
1. vk unknown, a modifier key code (54–63), or never-allowed -> deny. Never-allowed: CapsLock (57), Fn/Globe (63), ISO section (10), keypad Clear (71), volume (72–74), JIS Eisu (102) and Kana (104), ContextMenu (110), Help/Insert (114), F1–F20.
2. No Command, Control or Option -> allow, route `typed`. Only Shift can accompany; Fn and CapsLock cannot arrive (5.4), and `cgFlags` sets SecondaryFn/NumericPad from the vk alone (arrows, navigation keys, keypad).
3. **Hard-deny**, not overridable, matched on the character/named intent **and** on the US-position reading of the resolved vk (deny if either matches): Cmd+Space, Cmd+Opt+Space, Ctrl+Space, Ctrl+Opt+Space, Ctrl+Cmd+Space; Cmd+Tab, Cmd+Shift+Tab, Cmd+`, Cmd+Shift+`; Cmd+Opt+Esc; Ctrl+Cmd+Q, Cmd+Shift+Q, Cmd+Opt+Shift+Q; Cmd+Shift+3/4/5/6 and Ctrl variants; Ctrl+arrows; Ctrl+digits; Cmd+Opt+D; Ctrl+Cmd+F; every chord containing an F-key.
4. **Allowlist** -> allow (`menuShortcut` if it contains Command, else `typed`). Default: Cmd+A, Cmd+Z, Cmd+Shift+Z, Cmd+F, Cmd+G, Cmd+Return, Opt+Return, Cmd+arrows, Cmd+Shift+arrows, Opt+arrows, Opt+Shift+arrows, Opt+Backspace, Cmd+Backspace, Opt+Delete, Cmd+=, Cmd+-, Cmd+0. `--allow-chord` adds entries.
5. **Gated chords**: Cmd+V only with `--allow-paste` (the remote user can then dump whatever the owner last copied into the app). Cmd+C, Cmd+X only with `--allow-copy` (the remote user then overwrites the owner's clipboard; a later paste by the owner may insert remote-chosen text). Ctrl+Return only with `--allow-right-click` (system "show contextual menu" shortcut on recent macOS [I, unverified on 27]).
6. Anything else -> deny (`policy_chord`).

Context rule: when the focused-window verdict is `filePanel`, `overlay` or `unknown`, only Escape passes; all other keys and all text are denied (`blocked_window`).

The hard-deny list is drafted from general macOS knowledge [I]; it is "best-effort blocking of known default shortcuts". On the pid-routed path WindowServer shortcuts should not fire at all [I]; keys stay on that path even under takeover (9.4).

**Text** (`TextPlan.sanitize`): reject above 4096 units. Remove: C0 and C1 controls including U+007F; `\n`, `\r`, `\t` (with `note newline_removed`); U+2028, U+2029; U+F700–U+F8FF (AppKit function-key code points, which act as arrows/F-keys/Delete when they arrive as key-event characters); U+FFF9–U+FFFB; lone surrogates. A message that is empty after sanitising is **rejected** (`note text_rejected`), not sent as nothing. Chunks of at most 16 UTF-16 units, never splitting a surrogate pair.

### 9.3 Window classes and the admission rule (`PanelGuard`, `WindowRules`)

| Class | Rule | Pointer | Keys |
|---|---|---|---|
| `standard` | target window found in AX, role AXWindow, not a file panel | yes | yes |
| `popup` | target window on layer 101 (pop-up menu), or found in AX as menu/popover/tooltip-like | yes | yes |
| `filePanel` | AX identifier `open-panel`/`save-panel`; or subrole `AXSystemDialog`; or a window/sheet whose subtree (depth <= 6, <= 400 nodes) contains `AXBrowser` or `AXOutline` together with a path/search text field; or a window with a sheet child that is one | no | Escape |
| `overlay` | 6.6 | no (masked) | Escape |
| `unknown` | not classified yet, classification failed or timed out, or not found in AX and not layer 101 | no | Escape |
| `foreign` | not in the target group | no | — |

**Admission (fail closed).** A target window id that has never been seen receives no pointer and counts as `unknown` for keys until `PanelGuard` has classified it. Classification is requested when the id first appears in a snapshot and, synchronously, when a button down or a key needs the answer (bounded by the 0.25 s AX timeout). Classes are cached per window id and dropped when the id disappears.

**Per-event focus verdict.** Before **every** key event and every text chunk: `AXUIElementCreateApplication(targetPid)` -> `kAXFocusedWindowAttribute` -> `_AXUIElementGetWindow` -> class; the verdict is the worst of that window, its sheet children, and the window containing `kAXFocusedUIElementAttribute`. This is a live answer, so a panel opened by the remote user's own click is blocked for keys without waiting for a poll; for pointer, the button-down path takes a fresh snapshot and classifies before delivering.

**Second, AX-independent signal** [U]: if a process named `com.apple.appkit.xpc.openAndSavePanelService` exists whose responsible pid is in the target group, every target window first seen since it started is held `unknown`, whatever AX says. Tier 3 checks this on the sandboxed and unsandboxed fixture.

**When the guard is unavailable** (Accessibility not granted, `_AXUIElementGetWindow` missing, or the target exposes no AX windows): `state.input = "no_panel_guard"` and **all input is off**. The owner may pass `--unsafe-no-panel-guard`: classification is then CG-only (layer and overlay rules), the chord denials and right-click-off remain, and the README consequence applies: an open/save panel is operable, so the remote user can read or attach any file the owner can read. Whether WeChat's Qt windows are classifiable is [U].

The AX identifiers are from general knowledge [U]; open panels are owned by the app's own pid, also when sandboxed [V]. Right click is off by default (`--allow-right-click`).

### 9.4 Backends

```swift
protocol InputBackend {
  var id: BackendID { get }                 // .bgSkyLight, .bgPublic, .bgAppKit, .takeover
  func press(_ p: ResolvedPointer, button: Button, down: Bool, count: Int, flags: CGEventFlags) throws
  func drag(_ p: ResolvedPointer, flags: CGEventFlags) throws
  func scroll(_ p: ResolvedPointer, dx: Int32, dy: Int32, flags: CGEventFlags) throws
  func key(vk: UInt16, down: Bool, flags: CGEventFlags, route: KeyRoute, repeat: Bool) throws
  func text(chunk: [UInt16]) throws         // one chunk; the router re-checks gates between chunks
  func idle()
}
```

**Layer 1 — `BackgroundBackend` (default).** Transport `SLEventPostToPid`, else `CGEvent.postToPid`.

- Stamp on mouse/scroll events (set and read back locally [V], delivery [U]): explicit flags; field 1 click state; 3 button; 40 target pid; 42 user data marker; private 51 window number, 58 click group; 91, 92 CGWindowID; `location` global; `CGEventSetWindowLocation` window-local.
- AppKit recipe: stamped `mouseMoved` primer, 15 ms, down, 28 ms, up [S cua]. Chromium recipe: subtype 3, off-window primer click, 100 ms, down/up, no auth message [S/A].
- Focus (`FocusSession`): focus record to the target window before the first event of a burst (`SLPSPostEventRecordTo`, 0xF8 bytes, [0x04]=0xF8, [0x08]=0x0D, [0x8A]=1, window id at 0x3C [S yabai `window_manager.c:1303–1322`]). Never a record to the local user's app, never `_SLPSSetFrontProcessWithOptions` on this path. After 5 s idle the defocus record ([0x8A]=2) goes to the target's own window [U effect].
- Scroll: `CGEvent(scrollWheelEvent2Source:units:.pixel,...)`, explicit `location` [V that a new scroll event carries the real cursor position].
- Keys: `typed` with the authentication message when the `authEnvelope` capability is available; `menuShortcut` without [S/A cua]. Modifiers only in the flags; no separate modifier events.
- Text: key code 0, `keyboardSetUnicodeString`, flags cleared, down + up per chunk, 2 ms apart. Fallbacks, in order:
  1. AX: `AXUIElementCreateApplication(targetPid)` -> `kAXFocusedUIElementAttribute`; require `AXUIElementGetPid(element)` in the target group, its window's class to allow keys, role not `AXSecureTextField`, Secure Input off; then set `kAXSelectedTextAttribute`. The system-wide element is never used.
  2. Pasteboard + Cmd+V with restore, only with `--allow-pasteboard-text`.

**Layer 2 — `AppKitSynthBackend`.** `NSEvent`-built events, preceded by an AppKit application-activated event to the pid and followed by the deactivated subtype [S cua]. Per profile for Qt-style targets.

**Layer 3 — `TakeoverBackend`.** Only with `--allow-takeover` and controller mode `takeover`. It changes the **pointer** path only; keys and text keep using the pid-routed path (the target is active, so plain pid posting is the best case), so a focus change cannot redirect typing into another app.

1. Refuse (`local_user_active`) unless local HID idle time is at least `takeoverIdleSec` (default 3).
2. Save cursor position, front process, and that app's focused window id; status item turns red.
3. Activate the target with the **activation ladder** (below).
4. Before **every** HID pointer post, synchronously: (a) abort flag clear (set by `NSWorkspace.didActivateApplicationNotification` for any app other than the target, and by local HID activity); (b) front process == target (`_SLPSGetFrontProcess` compared with the target PSN); (c) fresh `snapshotNow()` over all layers: the topmost window of **any** app containing the point belongs to the target group and its class allows pointer; (d) the real cursor is within 2 pt of the last warped position. Any failure aborts the burst.
5. Post: `localEventsSuppressionInterval = 0`, `CGWarpMouseCursorPosition`, post at `.cghidEventTap`.
6. Abort or 2 s without remote input or local HID activity: release held buttons, warp back, restore the previous app with the ladder.

Residual, stated in the README: between check 4 and the post there is a window of well under a millisecond per event, plus WindowServer's own delivery latency, in which another window can appear under the point. Releasing a held button after an abort is posted at the HID tap at the last in-target position without warping; whether WindowServer routes that up to the window that got the down is [U] (tier 3).

`--unsafe-takeover-hid-keys` (off; for targets that ignore pid-routed keys even when active): keys go through the HID tap with checks (a), (b) and Secure Input off before each key; text stays pid-routed/AX. The README states that a focus change between check and post types into another app.

**Activation ladder** (`Activation.activate(app, window)`), used by takeover step 3, the restore in step 6 and `SideEffectMonitor`'s revert. Keyhole is an `.accessory` app that is never active, and under cooperative activation (macOS 14+) a request from a non-active app may be ignored [I, AppKit release notes]. Steps, each followed by polling the front process for up to 100 ms:
1. `NSRunningApplication.activate(from: .current, options: [])` (macOS 14+), else `activate()`.
2. AX: `kAXFrontmostAttribute = true` on the app element, `kAXRaiseAction` on the window.
3. Takeover/restore only: `_SLPSSetFrontProcessWithOptions(&psn, wid, 0x200)` followed by the yabai make-key records ([0x08]=1 then 2, [0x3A]=0x10, `window_manager.c:1271–1296`).
Total budget 300 ms; on failure abort with `note side_effect`, and takeover is disabled for the run if a restore fails.

### 9.5 Profiles and uncertainty handling

`HostProfile` (`host-profile.json`, keyed by OS build): `primerMoveLeaksCursor`, `modifierEventsLeak`, `authEnvelopeOK`, `defocusRestores`, `hidPostsResetIdle`, `unicodeUnits`, `activationRung`, `lockObserved`; `null` = untested = conservative. Written by `keyhole selftest --input`.

`TargetProfile` (`profiles/<bundle-id>.json`): layer per capability; defaults by kind: appkit all L1; chromium L1 with the Chromium recipe, drag off; qt L1 with L2 on user toggle, drag off.

`SideEffectMonitor`: reads the cursor and the **front process from WindowServer** (`_SLPSGetFrontProcess`; fallback: owner pid of the first layer-0 entry of a fresh window list; `NSWorkspace` only as last resort) before each action and again 50 ms and 200 ms after it. A cursor delta above 1 pt while local HID was idle is attributed to Keyhole: warp back, disable the primer, store `primerMoveLeaksCursor = true`. A front-process change is reverted with the activation ladder and the action kind is downgraded to `off` with `note side_effect`.

`EffectObserver` gives a hint only. No automated probe ever clicks or types into a real target application.

### 9.6 Client input capture (`input.js`, `winkeys.js`, `keymap.js`)

**Pointer.**
- Pointer Events with `setPointerCapture`. `PointerEvent.detail` is 0 on pointerdown [S], so the click count is computed locally: same button, within 500 ms and 4 CSS px of the previous down -> count + 1, clamped to 1–3.
- Out-of-range rule as in 6.5: a down outside the canvas is discarded; while a button is held coordinates are clamped and the up is always sent; `pointercancel` and `lostpointercapture` send a synthetic up.
- Buttons 1, 3, 4: `preventDefault()` on `pointerdown`, `mousedown`, `mouseup`, `auxclick` over the canvas and ignore (no autoscroll, no history navigation). `contextmenu` suppressed.
- Moves only while a button is held, unless `caps.hover`. `m` is dropped while `ws.bufferedAmount > 65536`; `b`, `k`, `text` never.

**Wheel.** Listener registered `{passive:false}`, always `preventDefault()` (Ctrl+wheel must not zoom the page). `deltaMode` 0 px, 1 lines × 16, 2 pages × canvas height. Deltas accumulate as floats. The first whole pixel is sent immediately. Subsequent events within 17 ms accumulate at the latest wheel position, keeping the send rate below the server's 60 messages/s limit. Each send carries the fractional remainder forward and clamps each integer delta to ±2000. When the browser already turned Shift+wheel into `deltaX`, the Shift bit is cleared on `w`.

**Keyboard.**
- A focusable textarea (the IME field) holds focus whenever the canvas was clicked.
- `keydown`: if `isComposing` or `keyCode === 229` -> nothing. If `key` is `Dead`, `Process` or `Unidentified` -> let it reach the textarea. If `code` is a modifier key (Control*, Alt*, Shift*, Meta*, CapsLock) -> never sent. If the key is non-printable, or carries Ctrl/Meta/Alt and is not AltGraph: translate (below), send `k`, `preventDefault()`. Otherwise let it reach the textarea.
- `k` carries `ch` = `event.key.toLowerCase()` when `event.key` is a single character; `vk` comes from `code` via `keymap.js` and is authoritative only for non-character keys. So AZERTY Ctrl+A is "a" (select all), not the Q position.
- Clipboard: unless `caps.paste`, Ctrl/Cmd+V is **not** sent as a key; the browser pastes its own clipboard into the textarea and the text travels as `text`. With `caps.paste` a toolbar toggle chooses "paste this PC's clipboard" (default) or "paste the Mac's clipboard" (Cmd+V). Unless `caps.copy`, Ctrl/Cmd+C/X show a one-line hint and send nothing.

**Non-Mac translation table** (`winkeys.js`, applied before the generic swap; documented in `docs/keys.md`):

| Windows/Linux input | Sent as |
|---|---|
| Home / End (+Shift) | Cmd+Left / Cmd+Right (+Shift) |
| Ctrl+Home / Ctrl+End (+Shift) | Cmd+Up / Cmd+Down (+Shift) |
| Ctrl+Left / Ctrl+Right (+Shift) | Opt+Left / Opt+Right (+Shift) |
| Ctrl+Backspace / Ctrl+Delete | Opt+Backspace / Opt+Delete |
| Ctrl+Y | Cmd+Shift+Z |
| any other Ctrl+key | Cmd+key (Ctrl+Enter becomes Cmd+Return; documented) |
| Alt+key | Opt+key; the Windows key is never sent; AltGr is never a chord |

On Mac clients modifiers map 1:1. Browser-reserved combinations (Ctrl+W/T/N, Alt+F4) cannot be intercepted; documented.

**IME and text, one commit path.**
- `compositionstart`: the textarea becomes visible at the last click position, auto-sized to its content, so the user sees the uncommitted string (Windows IMEs draw it inline in the focused field). It is not moved while `isComposing`. Documented: the in-app caret does not show the composition.
- `compositionend`: if `event.data` is non-empty send `text`; clear the textarea; set `swallowNextInput = true` and reset it on a 0 ms timer; hide the textarea.
- `input` with `!event.isComposing`: if `swallowNextInput` -> clear the flag, clear the field, return (this is Firefox's trailing `input` after `compositionend`). Else if the value is non-empty send `text` and clear.
- An empty `text` is never sent.

**Other.** On `blur`, hidden, and `beforeunload`: `act release`. On real gestures: `ua` at most once per 30 s.

### 9.7 Private symbol bridge (`SkyLight.swift`)

Resolved with `dlsym(RTLD_DEFAULT, …)` after `dlopen` of SkyLight. `struct PSN { var high: UInt32; var low: UInt32 }`. All resolve on 27.0.1 [V/V2, presence only]; none has been called with live events here.

| Symbol | C prototype | Swift type (`@convention(c)`) | Source |
|---|---|---|---|
| `SLSMainConnectionID` | `int SLSMainConnectionID(void)` | `() -> Int32` | yabai `src/misc/extern.h:9`, used `src/yabai.c:144` |
| `SLSGetWindowOwner` | `CGError (int cid, uint32_t wid, int *wcid)` | `(Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32` | `extern.h:77` |
| `SLSGetConnectionPSN` | `CGError (int cid, ProcessSerialNumber *psn)` | `(Int32, UnsafeMutablePointer<PSN>) -> Int32` | `extern.h:78` |
| `SLSConnectionGetPID` | `CGError (int cid, pid_t *pid)` | `(Int32, UnsafeMutablePointer<pid_t>) -> Int32` | `extern.h:79` |
| `SLPSPostEventRecordTo` | `CGError (ProcessSerialNumber *psn, uint8_t *bytes)` | `(UnsafeMutablePointer<PSN>, UnsafeMutablePointer<UInt8>) -> Int32` | `extern.h:82` |
| `_SLPSSetFrontProcessWithOptions` | `CGError (ProcessSerialNumber *psn, uint32_t wid, uint32_t mode)`; mode `0x200` = user generated | `(UnsafeMutablePointer<PSN>, UInt32, UInt32) -> Int32` | `extern.h:81`, `window_manager.h:5` |
| `_SLPSGetFrontProcess` | `OSStatus (ProcessSerialNumber *psn)` | `(UnsafeMutablePointer<PSN>) -> Int32` | `extern.h:76` |
| `_AXUIElementGetWindow` | `AXError (AXUIElementRef, uint32_t *wid)` | `(AXUIElement, UnsafeMutablePointer<UInt32>) -> Int32` | `extern.h:8` |
| `GetProcessForPID` | `OSStatus (pid_t, ProcessSerialNumber *)` | `(pid_t, UnsafeMutablePointer<PSN>) -> Int32` | cua `input/skylight.rs` (typedef comment near line 450) |
| `SLEventPostToPid` | `void (pid_t, CGEventRef)` | `(pid_t, CGEvent) -> Void` | cua `skylight.rs:29` |
| `SLEventSetAuthenticationMessage` | `void (CGEventRef, id)` | `(CGEvent, AnyObject) -> Void` | `skylight.rs:32` |
| `CGEventSetWindowLocation` | `void (CGEventRef, CGPoint)` | `(CGEvent, CGPoint) -> Void` | `skylight.rs:35` |
| `SLEventSetIntegerValueField` | `void (CGEventRef, uint32_t field, int64_t value)` | `(CGEvent, UInt32, Int64) -> Void` | `skylight.rs:41` |
| `SLEventGetEventRecord` | assumed `void *(CGEventRef)` [U prototype] | `(CGEvent) -> UnsafeMutableRawPointer?` | resolves [V]; cua instead reads the pointer at event offsets 24/32/16 (`skylight.rs:665`) |
| `+[SLSEventAuthenticationMessage messageWithEventRecord:pid:version:]` | `id objc_msgSend(Class, SEL, void *record, int32_t pid, uint32_t version)`, version 0 | `unsafeBitCast(dlsym("objc_msgSend"), to: (@convention(c) (AnyClass, Selector, UnsafeMutableRawPointer, Int32, UInt32) -> AnyObject?).self)` | `skylight.rs:454`, `715–726`; selector responds [V2] |
| `responsibility_get_pid_responsible_for_pid` | `pid_t (pid_t)` [I prototype] | `(pid_t) -> pid_t` | resolves [V] |

Event record for the envelope: call `SLEventGetEventRecord`, and independently read cua's offsets; use the value only when both agree and are non-null (checked once at start on a locally built, never-posted event). Otherwise `authEnvelope` is unavailable and typed keys go without it (cua's own macOS 14 behaviour).

Capabilities — each is `unavailable` when **any** symbol of its recipe fails to resolve, and `doctor` prints the table:

| Capability | Requires | When unavailable |
|---|---|---|
| `bg.post` | `SLEventPostToPid` | public `CGEvent.postToPid` |
| `bg.windowLocation` | `CGEventSetWindowLocation` | location-only stamping |
| `bg.focusRecord` | `SLSMainConnectionID`, `SLSGetWindowOwner`, `SLSGetConnectionPSN`, `SLPSPostEventRecordTo` | Layer 2 activation events |
| `bg.authEnvelope` | class, selector, `SLEventSetAuthenticationMessage`, agreeing record getter | keys without envelope |
| `front.read` | `_SLPSGetFrontProcess` + (`GetProcessForPID` or the window-owner route) | window-list fallback |
| `front.set` | `_SLPSSetFrontProcessWithOptions` + `bg.focusRecord` | ladder stops at rung 2 |
| `ax.windowId` | `_AXUIElementGetWindow` | bounds matching; if ambiguous, panel guard unavailable |
| `doctor.responsible` | `responsibility_get_pid_responsible_for_pid` | "unknown" in `doctor` |

---

## 10. Auth, sessions, web hardening, threat model

### 10.1 Passwords

`keyhole set-password` (no-echo tty, or stdin) writes `auth.json` (0600): `{v:2, main:{kdf, iter:600000, salt, hash}, lan:{…}?}`. `set-password --lan` sets the separate LAN password. Passwords shorter than 12 characters are rejected; `--generate` prints a random 20-character password in four groups (100 bits). `serve` refuses to start without a main password.

Password change takes effect at once: `ControlWatcher` (directory `DispatchSource` plus a 5 s stat) sees the new `auth.json`, reloads it, calls `revokeAll()`, closes every WebSocket with 4001 / `bye password_changed`, and audits `password_changed`.

`KEYHOLE_PASSWORD` is honoured only with `--test-password-from-env`, is `unsetenv`'d immediately after reading, is refused when the executable runs inside an `.app` bundle or under launchd, and shows as "test password in use" in `doctor` and the status item.

### 10.2 Request classes

| Class | Condition | Password | Session cookie | Input |
|---|---|---|---|---|
| `proxiedHTTPS` | peer in `trustedProxies`, `X-Forwarded-Proto: https` | main | `__Host-kh` (`Secure; HttpOnly; SameSite=Strict; Path=/`) | yes |
| `loopback` | loopback peer, not proxied | main | `kh` (`HttpOnly; SameSite=Strict; Path=/`) | yes |
| `cleartext` | any other peer, or proxied without HTTPS | LAN password only | `khl` | view-only unless `--lan-allow-input` |

A session is valid only for requests of the class it was created in (`__Host-kh` is ignored on non-proxied requests, `kh`/`khl` on proxied ones). A LAN password sniffed on the cleartext path therefore opens nothing on the HTTPS path. Cleartext sessions show a permanent "unencrypted connection" banner in the page and the status item. If no LAN password is set, cleartext logins are refused with an explanatory page.

`trustedProxies` is **empty by default**; `--behind-proxy` sets `127.0.0.1,::1`. Client key: the TCP peer, or behind a trusted proxy the right-most `X-Forwarded-For` entry that is not a trusted proxy; reduced to IPv4 /32 or IPv6 /64.

### 10.3 Limiter

All state lives on `net`. Table capped at 4096 keys (LRU).

| Lane | Rule |
|---|---|
| Per client key (no valid device cookie) | 5 consecutive failures lock the key 30 s, doubling to 1 h; success resets |
| Global untrusted | more than 20 failures in 10 min lock all cookie-less logins for 5 min, doubling to 1 h |
| Daily untrusted | at most 200 failed cookie-less attempts per rolling 24 h (count persisted in `limiter.json`) |
| Device lane | a request with a valid **device cookie** has its own bucket (5 failures -> 30 s, doubling) and is immune to key, global and daily locks; 10 consecutive failures revoke that device id |
| Verification queue | at most 4 pending PBKDF2 jobs; excess `429` |

Device cookie (OWASP device-cookie scheme): issued after a successful login, `khd` / `__Host-khd` = `v1.<deviceId>.<issuedAt>.<HMAC-SHA256>` under a key in `device.key` (0600), `HttpOnly; SameSite=Strict; Max-Age=2592000`. It authenticates nothing; it only selects a limiter lane, so an owner who has logged in from a browser before cannot be locked out by an attacker sharing the same NAT or VPN address, and survives a server restart. The owner can clear locks on the Mac with `keyhole unlock-logins` or the status item.

### 10.4 Sessions

32 random bytes, base64url; the server keeps SHA-256(token) -> `{logId, class, clientKey, created, lastUserActivity}` in memory. Session cookies carry **no `Max-Age`** (deleted when the browser closes); lifetime is enforced by the server: absolute 12 h, idle 10 min. The idle timer is refreshed only by user-originated messages (`m`, `b`, `w`, `k`, `text`, `ctl`, `act`, `ua`) and page loads, not by `ping`/`ack`/status polls. At most 8 sessions. The login form's password field has `autocomplete="off"`; browsers may still offer to save it (documented).

Controller: first `control` client gets it. `ctl take` (one per 10 s per session, after a confirm dialog) moves control; the displaced controller receives `note control_taken` with the taker's `logId`, its held keys are released, the input queue is flushed. Owner ceilings `--max-fps`, `--max-kbps`, `--max-scale` clamp every `set`.

### 10.5 Binding

Default `127.0.0.1`. `--bind <address>` binds one specific address; `0.0.0.0`/`::` is refused without `--bind-all`. There is no `--lan` flag. A non-loopback bind prints, audits and shows in the status item that the cleartext class is reachable.

### 10.6 Threat model

| Actor | Can | Cannot (by design) | Residual |
|---|---|---|---|
| Unauthenticated network client | reach login page, static files, `/healthz` | get frames, send input, open `/ws`; hold more than the unproven-connection pool | 200 guesses/day against a 12+ character password; can lock cookie-less logins (owner devices with a device cookie unaffected) |
| On-path LAN attacker (cleartext class) | read the LAN password, cookie and video; inject into a cleartext session | use any of it on the HTTPS path; send input unless `--lan-allow-input` | full view of the app on the LAN path; with `--lan-allow-input`, full control |
| Web attacker (other origin, DNS rebinding) | make a browser send requests | pass the Host allowlist (`421`) or the Origin rule; read cookies | — |
| Authenticated remote user | see and operate the target app's windows | click other apps' windows; operate file panels (with the guard available); right-click, use the Mac clipboard, pointer modifiers (defaults) | **everything the app itself can do** (below); best-effort blocking of known default system shortcuts; a millisecond race under takeover; learns whether someone is at the Mac (`local_user_active`, `locked`, `display_asleep`) unless `--hide-presence` |
| Same-user software on the Mac | read config, replace the app | sign as Keyhole without the keychain password | 12.2 |
| Software on the client PC | see pixels and keystrokes, including the password | — | out of scope |

**What "that one app" means.** If the target can run commands, browse the web or read files, the remote user can too. Claude desktop (agent with file, shell, MCP and computer-use tools), any terminal, browser, Finder, IDE, or an app with an embedded browser (WeChat's in-app browser and mini-programs) turns a typed prompt or a clicked link into file access, code execution, or requests to the Mac's loopback and home-LAN services, including Keyhole's own port. For such apps the password is equivalent to the owner's macOS account. `serve` enforces the acknowledgement flag of 6.1.

---

## 11. CLI and configuration

```
keyhole serve [options]
keyhole set-password [--lan] [--generate]
keyhole unlock-logins
keyhole setup                  must be started through LaunchServices
keyhole doctor [--json]        exit 0 ok, 2 permission missing, 3 not self-responsible, 4 config/bind error
keyhole list-apps
keyhole selftest [--capture] [--input] [--takeover] [--report <path>]   fixture only
keyhole version
```

`serve` options (precedence: flag, `KEYHOLE_*` environment, config file, default):

| Flag | Default |
|---|---|
| `--config <path>` | `~/Library/Application Support/Keyhole/config.json` |
| `--target <bundle-id \| name \| pid:N>`, `--target-kind`, `--no-helpers`, `--i-understand-full-access` | target required |
| `--port <n>` | 8787 |
| `--bind <addr>`, `--bind-all` | 127.0.0.1 |
| `--behind-proxy`, `--trusted-proxy <ip,...>` | off, empty |
| `--allowed-host <host[:port]>` (repeatable) | loopback names and bind addresses only |
| `--view-only`, `--lan-allow-input` | off |
| `--fps`, `--scale auto\|1\|2`, `--kbps`, `--max-fps`, `--max-kbps`, `--max-scale` | 30, auto, formula, 30, 12000, 2 |
| `--encoder lowlatency\|standard`, `--annexb`, `--jpeg-quality`, `--jpeg-fps`, `--jpeg-max-edge` | lowlatency, 0.6, 12, 1920 |
| `--allow-right-click`, `--allow-pointer-mods`, `--allow-paste`, `--allow-copy`, `--allow-chord <chord>` | off |
| `--allow-takeover`, `--takeover-idle-sec`, `--unsafe-takeover-hid-keys` | off, 3, off |
| `--unsafe-no-panel-guard`, `--allow-pasteboard-text` | off |
| `--hide-presence`, `--wake-display-on-connect` | off |
| `--idle-timeout-min`, `--session-hours`, `--max-clients` | 10, 12, 4 |
| `--web-root`, `--log-level`, `--log-dir`, `--test-hooks`, `--test-password-from-env` | embedded, info, `~/Library/Logs/Keyhole`, off, off |

Startup order: parse config; single-instance lock (`flock` on `serve.lock`); load passwords; preflight permissions (never prompt); resolve target and apply the full-access rule; build the listener — `NWParameters.tcp` with `requiredLocalEndpoint = .hostPort(bind, port)` and `allowLocalEndpointReuse = true`, `NWListener(using:)`, `start`, then **block on a semaphore until `.ready`**; `.failed` (EADDRINUSE arrives here [V2]), `.waiting`, or 3 s without `.ready` is fatal with exit code 4; only then start the tracker and report healthy. Capture starts with the first unpaused client and stops with the last.

---

## 12. App bundle, signing, permissions, persistence

### 12.1 Bundle

`build/Keyhole.app/Contents/{Info.plist, MacOS/Keyhole, Resources/AppIcon.icns}`; `CFBundleIdentifier dev.keyhole.app`, `LSUIElement`, minimum 14.0. No entitlements, hardened runtime on, no sandbox. `KeyholeFixture.app` (`dev.keyhole.fixture`) is assembled the same way.

### 12.2 Signing

Self-signed certificate "Keyhole Local Signing" in a dedicated keychain under `~/Library/Application Support/Keyhole/signing/`, not in the search list, not trusted [V sequence, `R/platsec`]. The designated requirement is `identifier "dev.keyhole.app" and certificate leaf = H"…"`, stable across rebuilds [V].

**The keychain password is never written to disk.** Whoever can use that key can sign any binary as `dev.keyhole.app` and inherit Keyhole's Screen Recording and Accessibility grants without a prompt [I from how TCC evaluates requirements]. Modes of `make-signing-identity.sh`:

| Mode | Behaviour |
|---|---|
| `interactive` (default) | the owner chooses a keychain password; `sign.sh` runs `security unlock-keychain` (prompts on the tty), signs, then `security lock-keychain`; keychain settings lock on sleep and after 60 s |
| `once` | sign, then delete the private key. For people who do not rebuild; a rebuild needs a new identity and new grants |
| `developer-id` | recommended whenever available |

`sign.sh` runs `codesign` under a 30 s timeout (a locked keychain blocks on a GUI dialog and a killed run leaves the bundle invalid [V]), then asserts the requirement string equals the stored one. `uninstall.sh` deletes the identity and keychain and runs `tccutil reset ScreenCapture|Accessibility|PostEvent dev.keyhole.app`. SECURITY.md and `permissions.md` state the residual: same-user malware that captures the keychain password, or that acts while the keychain is unlocked, gains Keyhole's grants.

### 12.3 Permission flow

1. `open -n -W -a ~/Applications/Keyhole.app --args setup`. `-n` is required: without it `open` only targets the already running `serve` instance and `setup` never runs. `setup` tolerates a concurrent `serve` (it takes no instance lock and binds nothing).
2. The setup window shows Screen Recording, Accessibility and Event posting with live status, Request and Open Settings buttons.
3. Screen Recording needs a restart of `serve` after granting: the Relaunch button runs `launchctl kickstart -k gui/<uid>/dev.keyhole.app` when the agent is loaded.
4. `serve` never prompts (6.2 guard). Missing permissions appear in `state`, the status item, `doctor`, the log.

Diagnostics launched through `open` have no visible stdout: use `--report <file>` or `open -n -W --stdout <file> --stderr <file>`.

Which TCC service gates the pid route is [U]; both are requested. The 30-day capture alert cannot be suppressed [V/S]; the page and status item say "screen permission needs re-approval on the Mac".

### 12.4 Persistence

`install.sh`: `ditto` to `~/Applications/Keyhole.app`, re-sign, LaunchAgent with `ProgramArguments = [<app>/Contents/MacOS/Keyhole, serve]`, `AssociatedBundleIdentifiers`, `LimitLoadToSessionType = Aqua`, `ProcessType = Interactive`, `RunAtLoad`, `KeepAlive {SuccessfulExit: false}`, `ThrottleInterval 10` [V attribution only]. Whether grants hold under the agent and across rebuilds is [U]: first acceptance test of M4; fallback `open -g -n -W -a Keyhole.app --args serve`. Power assertion only while a client is connected.

---

## 13. Logging policy

`~/Library/Logs/Keyhole/keyhole.log` and `audit.log` (5 MB × 3), stderr on a tty.

Never logged: passwords, cookie/token/device-cookie values, header values of `Cookie`/`Set-Cookie`/`Authorization`, text input, key codes, pointer coordinates, window titles, frame contents, clipboard contents, the `/login` body.

Audit events: `login_ok`, `login_fail`, `login_locked`, `session_start`, `session_end`, `ws_open`, `ws_close`, `control_taken`, `mode_change`, `blocked(kind, why, count)` per 10 s, `capture_state`, `permission_state`, `password_changed`, `full_access_target`, `cleartext_bind`, `unsafe_flag(name)`, `host_rejected(count)`.

Enforcement: `Redacted<T>`; `Log` accepts only `LogValue` types, so a raw wire `String` does not compile; a tier 1 canary test.

---

## 14. Reverse proxy

```
keyhole.example.com {
    reverse_proxy 127.0.0.1:8787 {
        stream_close_delay 5m
        transport http {
            keepalive 60s
        }
    }
}
```

Run Keyhole with `--behind-proxy --allowed-host keyhole.example.com`. Caddy upgrades WebSockets, sets `X-Forwarded-For/-Proto/-Host`, passes `Host` [S]. Keyhole keeps idle proxy connections for 150 s, longer than the proxy's keep-alive, so the proxy never reuses a connection Keyhole is closing (which would turn `POST /login` into an intermittent 502, since Go retries only idempotent requests [I]). Real Caddy was not run [U]; the in-repo Node proxy test covers the same behaviours.

---

## 15. Uncertainty register

| # | Unverified item | Isolated behind | Verification |
|---|---|---|---|
| 1 | Any pid-routed event is delivered | `BackgroundBackend` | tier 3 matrix |
| 2 | Primer move moves the real cursor | `HostProfile`, `SideEffectMonitor` | tier 3 |
| 3 | Auth envelope needed/harmless; `SLEventGetEventRecord` prototype | `bg.authEnvelope` capability with the two-way record check | tier 1 (agreement), tier 3 (delivery) |
| 4 | Unicode chunk size receivers accept | `TextPlan.chunks` | tier 3 |
| 5 | Defocus record restores the inactive look | `FocusSession` | tier 3 |
| 6 | WeChat/Qt accepts background input and exposes AX windows | `TargetProfile`, panel guard, unsafe flag | manual by the owner only |
| 7 | Chromium recipe on macOS 27 | recipe switch | manual; fixture only in automation |
| 8 | TCC service for the pid route | `SystemState` | tier 3 with each grant toggled |
| 9 | Grant survives rebuild and LaunchAgent start | `sign.sh`, `install.sh` | M4 acceptance |
| 10 | `screenRect` on a second display | `StageGeometry.fromFrame` | `doctor`; roadmap |
| 11 | 420f rendering of the empty crop area | `CaptureEngine.makeConfig` | tier 2 pixel probe |
| 12 | Lock, display sleep, other Space | `SystemState` | release-blocking manual check for lock |
| 13 | File-panel AX identifiers; `openAndSavePanelService` signal | `PanelGuard` | tier 3 panel cases, sandboxed and not |
| 14 | Activation from an accessory app; which ladder rung works | `Activation`, `HostProfile.activationRung` | tier 3 takeover |
| 15 | HID mouse-up routing after a takeover abort; HID posts and idle counters | `TakeoverBackend` | tier 3 takeover |
| 16 | Ctrl+Return opens a context menu; Control+left click | gated chords, `PointerPolicy` | tier 3 |
| 17 | WeChat screenshot overlay shape (layer, coverage) | `WindowRules.overlay` | manual by the owner |
| 18 | Settle refreshes improve sharpness | `SettlePlan` | tier 2 sharpness assertion |
| 19 | Rate-adaptation and backstop thresholds | `RateAdapt`, `H264Flow` | throttled-proxy test |
| 20 | H.264 decode on Windows Chrome/Edge/Firefox | client gates | manual matrix |
| 21 | Firefox: explicit `connect-src` accepted, WebDriver BiDi automation available | CSP builder, `e2e/lib/bidi.mjs` | Firefox-engine run |
| 22 | Real Windows IME (inline composition, candidate window position) | `input.js` commit path | manual matrix |
| 23 | Real Caddy/HTTPS/VPN path | — | manual |
| 24 | Bundle ids in `RiskyTargets` | `Config/RiskyTargets.swift` | implementer checks each with `mdls` |

---

## 16. Test plan (summary; the full plan is delivered alongside and goes to `docs/testing.md`)

Safety: the only capture and input targets are `KeyholeFixture` instances the test starts; nothing of any other app is saved; `selftest` refuses other targets.

- **Tier 1** (`swift test`, no permissions): wire codecs; WS framing; strict HTTP parser cases; host allowlist and request classes; limiter lanes and device cookie; `KeyPolicy` sweep including Fn/CapsLock bits and layout cases; `PointerPolicy` table; `TextPlan` including U+F700–F8FF and U+2028/2029; `InputBudget` (pause with a full queue yields zero further backend calls, using a recording backend); geometry and `GeomKey`; `DirtyRectFilter` at k = 1, 1.5, 2; flow control with cumulative acks; `RateAdapt`; encoders on synthetic buffers including increasing PTS across refreshes; record-getter agreement; listener port-in-use (exit path); log redaction; asset drift.
- **Tier 1b** (Node, no permissions, server with `--view-only --test-hooks` and a dummy target): `proto.test.mjs` (protocol, slow-header deadline, smuggling shapes, foreign Host with matching Origin on `/login` and `/ws` -> 421, security headers), `proxy.test.mjs` (pooling proxy with X-Forwarded-*, idle > 60 s, `__Host-kh`), `browser-input.test.mjs` (real page in headless Chrome driven by CDP input at device scale factors 1, 1.25, 2: exact nx/ny, click counts, release outside the canvas, wheel remainders, layout chords, Windows translation table, IME commit exactly once; real-form login and logout; restart -> `/login`; expiry -> 4001 -> `/login`). Firefox-engine run of login, CSP/WebSocket open and the synthetic composition ordering.
- **Tier 2** (Screen Recording): both codecs with pixel assertions; default-on insecure-context test (`http://keyhole.test` via `--host-resolver-rules`, `isSecureContext === false`, JPEG chosen); popup inside the main window -> new `geomId`; overlay masked; static-screen sharpness after settle; 20 rapid resizes with zero decoder errors; throttled proxy (1 Mbit/s, 100 ms) with bounded latency and IDR count; ack edge cases; hidden-tab pause.
- **Tier 3** (Accessibility/PostEvent, signed app): delivery matrix; side-effect assertions; Control+left produces no right-mouse event; panel opened and keys sent within 50 ms -> nothing arrives; AX text fallback leaves the bystander's field unchanged; takeover with a bystander activating mid-burst -> bystander receives nothing; activation ladder rung recorded.

---

## 17. README wording rules

Must state:
- "If the target app can run commands, browse the web or read files, the remote user can too; for such apps the password is equivalent to your macOS account."
- System shortcuts: "best-effort blocking of known default shortcuts".
- Confinement is by event addressing on the background path and best-effort under takeover; the takeover race.
- The target can display other apps' content inside its own windows; only full-display overlays are hidden.
- The remote user can tell whether someone is at the Mac, unless `--hide-presence`.
- "view" is a UI role, not a privilege boundary, unless the server runs `--view-only`.
- Plain-HTTP access is readable and modifiable by anyone on that network path.
- What each `--allow-*` and `--unsafe-*` flag gives away.

May claim: nothing is installed on the client; pages are `no-store`; the session cookie is deleted when the browser closes; "a small non-secret device marker stays for up to 30 days; your browser may additionally offer to save the password and keeps history".

Must not claim: "sandboxed", "cannot reach the rest of the Mac", "cannot send system shortcuts", "no traces", invisibility to monitoring, or "first single-app streamer" (Castpane, Glass, Reminal, PocketDesk, paneshare exist; the gap statement must be re-checked against their code [README-level survey only]).

---

## 18. Milestones and roadmap

| Milestone | Content | Acceptance |
|---|---|---|
| M0 | Package skeleton, KeyholeCore, tier 1 | `swift test` green |
| M1 | HTTP/WS server, auth, host policy, client shell, client input code | tier 1b green (Chrome); Firefox-engine run recorded |
| M2 | Capture, both codecs, view-only usable | tier 2 green on this host |
| M3 | Input: queue, gates, panel guard, Layer 1, fixture, self-test | tier 3 green (needs the owner's grants) |
| M4 | App bundle, signing modes, setup, LaunchAgent, doctor | register item 9 passes |
| M5 | Layer 2, takeover, profiles, StallProbe, rate adaptation tuning | tier 3 takeover green; manual checklist including the lock check |

Roadmap: audio; file transfer; clipboard sync with owner-clipboard preservation; multi-line paste; cursor shapes; hover on the background path; dirty-rect JPEG; multi-display; other Spaces; reading the symbolic-hotkey table; touch input; Developer ID release; Keyboard Lock API; per-client encoders.

---

## 19. Sources

- Capture: `R/spike/cap.swift`, `target.swift`, logs `t3`–`t7`; `R/revise/cap2.swift`; teleport and mac-screen-cast clones under `R/repos`; `SCStream.h`, `SCScreenshotManager.h` (macOS 27 SDK).
- Transport: `R/transport/srv/HTTPWS.swift`, `test/wstest.mjs`, `out/*.log`; `R/revise/nw.swift`; https://www.w3.org/TR/webcodecs/ ; https://www.w3.org/TR/webcodecs-avc-codec-registration/ ; https://fetch.spec.whatwg.org/#append-a-request-origin-header ; https://websockets.spec.whatwg.org/ ; https://caddyserver.com/docs/caddyfile/directives/reverse_proxy
- Input: `R/input/yabai/src/misc/extern.h`, `src/window_manager.c`, `src/window_manager.h`, `src/yabai.c`; `R/input/cua/libs/cua-driver/rust/crates/platform-macos/src/input/{skylight,mouse,keyboard,appkit_activation}.rs`; `R/input/mac-cua`; `R/review/sym.swift`, `R/revise/chk.swift`; https://developer.apple.com/forums/thread/730441 ; https://developer.apple.com/forums/thread/724603
- Platform and auth: `R/platsec`; https://owasp.org/www-community/Slow_Down_Online_Guessing_Attacks_with_Device_Cookies ; https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.persistent-content-capture
- Build: `R/revise/pkg` (per-target language modes).

---

## 20. Rejected review points

Every blocker and major finding was adopted. Four suggestions were adopted in a different form or declined:

| Review point | Decision | Reason |
|---|---|---|
| Save and restore the general pasteboard around a remote burst when copy is allowed | Declined for v0.1 | A burst-scoped restore breaks the purpose of copy (copy in one burst, paste in the next), and a faithful restore of lazily provided pasteboard items is not reliable. `--allow-copy` is off by default and its cost is documented; preservation is on the roadmap |
| Run all AX calls on the `tracker` queue | Dedicated `ax` queue instead | Same intent (off main, bounded 0.25 s timeout, 1 s negative cache). A separate queue keeps a slow target from delaying window polling and stage planning |
| Tier-1 check that the first real frame's matrix attachment is 709 | Placed in tier 2 | A real frame needs Screen Recording, which tier 1 must not require. The value was also verified in this revision [V2] |
| Gate text injection on Secure Input (or remove the field) | Partial gate | Secure Input is a global flag that the Mac owner's own apps can hold for hours (terminal "secure keyboard entry", a focused password field elsewhere). Gating all pid-routed typing on it would block the remote user for reasons unrelated to the target. It gates the two paths where it matters: the AX text fallback (together with the `AXSecureTextField` role check) and `--unsafe-takeover-hid-keys` |

Deviations that go further than the review asked: takeover keys stay pid-routed, with HID keys available only as an explicitly named unsafe flag; LAN cleartext is its own request class with its own password and cookie; every forwarded frame and button-down uses a fresh window list instead of forcing extra polls.
