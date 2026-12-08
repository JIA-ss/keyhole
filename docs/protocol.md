# Keyhole wire protocol, version 1

This is the protocol between the Keyhole server and its browser client **as this repository
implements it**: section 5 of `docs/design.md` with the additions and corrections made while
building it folded in. The section numbers are those of the design, so that "5.4" means the same
thing in both documents and in code comments. The numeric limits are constants in
`Sources/KeyholeCore/Wire/WireLimits.swift`; the codecs are `Sources/KeyholeCore/Wire/` and
`Web/proto.js`, and `e2e/proto.test.mjs` and the Core tests hold vectors that both sides must agree
on.

Where this file and `docs/design.md` differ, this file describes the code. The differences are
listed at the end.

The transfer feature (`--allow-upload`, `--allow-clipboard-out`: two HTTP routes, the `paste` and
`clip` messages, a `note` kind) is specified in `docs/transfer.md`, section T4, which extends this
file; the rows below that belong to it only point there.

The client is the page the server itself serves; there is no promise of compatibility between a
client and a server from different builds beyond the `v` field of `hello`.

### 5.1 HTTP

HTTP/1.1, keep-alive, `Content-Length` bodies only. Head at most 16384 bytes, body at most 8192 bytes (`431` / `413`); the one exception is `POST /transfer/put`, whose body is streamed to disk after the head was checked (transfer T4.1). A `Content-Length` of more than 9 digits is `413` for every route. Methods GET, HEAD, POST; any other method `405`.

**Parser strictness.** Answer `400` and close the connection on: any `Transfer-Encoding` header; more than one `Content-Length`; a length that is not ASCII digits only; bare LF line endings; obsolete line folding; whitespace before the colon; a body or `Content-Length > 0` on GET/HEAD; a request line that is not `METHOD SP target SP HTTP/1.1`. A connection is never kept alive after any 4xx/5xx response.

**Deadlines** (absolute, not idle-based): request head complete within 5 s of its first byte; body within 10 s (`408`, then close); response write stalled 30 s closes. Idle keep-alive between requests: 15 s for direct peers, 150 s for trusted-proxy peers (longer than the proxy's own upstream keep-alive).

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
| `GET /api/app-icon.png` | session | The configured target application's 128 × 128 PNG. Returns `401` before login and `404` when its icon is unavailable. Supports HEAD. |
| `GET /api/status` | session | `200` JSON `{"state":{...},"clients":n}` (`state` as in the `state` message); `401` without session; `503` `too_many_clients` when the client limit is reached |
| `GET /ws` | session | upgrade. `401`, `403` (Origin), `426`, `503` (4 clients) |
| `POST /transfer/put?kind=&name=` | session, controller, Origin rule | only with `--allow-upload`, else `404`. Stores one upload; `200` `{"id","size"}`, or `401`, `403`, `411`, `400`, `413`, `429` (`Retry-After: 2`), `507`, `408` with `{"error":code}` (transfer T4.1) |
| `GET /transfer/get/<token>` | session, single-use token, `Sec-Fetch-Site` absent or `same-origin` | only with `--allow-clipboard-out`, else `404`. Sends one offered image or file as an attachment; `404` for every token failure; `405` for HEAD; `429` `busy` with `Retry-After: 2` while two downloads run, and the token stays valid (transfer T4.1) |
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

`<H>` is the canonical text of the allowlist entry that matched, never the raw header. `Referrer-Policy: same-origin` is required: under `no-referrer` a form POST carries `Origin: null` (Fetch, "append a request Origin header") and the login would be rejected. No inline script anywhere.

**Origin rule** for `POST /login`, `POST /logout`, `GET /ws`, `POST /transfer/put`: `Origin` must be `<scheme>://<allowlisted host>` with scheme `https` for `proxiedHTTPS` and `http` otherwise; or `Origin: null` together with `Sec-Fetch-Site: same-origin`. Anything else `403`.

WebSocket handshake: `Upgrade: websocket`, `Connection` containing `upgrade`, `Sec-WebSocket-Version: 13`, 16-byte base64 key; `101` with the RFC 6455 accept value. Extensions and subprotocols are never echoed.

### 5.2 WebSocket framing rules

- Client frames masked, RSV zero (1002). Message cap 16384 bytes, enforced from the length header (1009). Valid UTF-8 (1007). Client binary closes 1003.
- Fragments reassembled; control frames may interleave; ping answered (at most one pong waits to be written; a newer ping replaces it); close echoed, then TCP closed after flush.
- Server frames unfragmented, unmasked. Server ping every 15 s; a client silent 45 s is closed.
- More than 300 client messages in one second closes 1008; so do more than 300 ping/pong frames in one second (`flood`). A connection with more than 8 MiB waiting to be written (a peer that does not read) is closed at once. Per-kind rates: 5.6.
- Close codes: `4001` session expired/revoked/password changed, `4003` shutdown, `4004` version unsupported. For `bye expired`, the close reason `session_timeout` identifies a confirmed idle or absolute timeout and `evicted` identifies a quota eviction. The generic reason `expired`, also used by older hosts, does not distinguish them. Graceful shutdown sends `bye shutdown` and closes with reason `shutdown`.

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

Unknown fields ignored. Unknown `t` -> `err unknown_type`. Invalid JSON, JSON containers nested more than 8 deep, or a failed range check -> `err bad_msg`; three in ten seconds closes 1008. First message `hello` within 5 s.

| `t` | Fields | Notes |
|---|---|---|
| `hello` | `v`:1, `codec`:"h264"\|"jpeg", `role`:"control"\|"view", `dpr`, `vw`, `vh` | viewport in CSS px (0 is accepted and read as 1) |
| `set` | per connection: `codec`, `vw`, `vh`, `dpr`, `paused`:bool. Controller only: `fps` (5–60), `scale` (0 auto, 1, 2), `kbps` (200–20000), `quality`:"host"\|"saver"\|"detail", `mode`:"background"\|"takeover" | controller values are clamped to the owner's ceilings; rejected with `note view_only` on a view-only server |
| `idr` | — | rate-limited to 1/s |
| `ack` | `seq`:u32 | **cumulative**: acknowledges every frame with seq <= N (modulo 2^32). Must not exceed the last sent seq nor go backwards (`bad_msg`). H.264: every 2nd frame and within 100 ms of any unacked frame; a frame that arrives when the previous ack is at least 100 ms old is acknowledged at once (the server reads the age of every ack as path delay, so a lone frame must not be held). JPEG: when the client has finished with a frame, drawn or discarded |
| `ping` | `c`:number | every 2 s |
| `ua` | — | "a human touched this page": at most one per 30 s, sent on real pointer/keyboard gestures; refreshes the idle timer |
| `m` | `g`, `x`,`y` in [0,1], `b` (buttons bitmask), `mods` | coalesced per animation frame; droppable |
| `b` | `g`, `x`, `y`, `btn`:0\|2, `down`, `n` (click count; server clamps to 1–3), `mods` | never dropped by the client |
| `w` | `g`, `x`, `y`, `dx`,`dy` ints, each within ±2000, `mods` | |
| `k` | `vk`:0–127, `down`, `mods`, `rep`, optional `ch` (one Unicode scalar, lower case) | `ch` is present when `event.key` is a single character; the server resolves the key code from it (9.2) |
| `text` | `s`: 1–4096 UTF-16 units | committed text or local paste |
| `act` | `a`:"release"\|"restore" | controller only. `release` lets go of every held key and button |
| `ctl` | `a`:"take"\|"release" | at most one `take` per 10 s per session. See "Controller" below |
| `paste` | `n`:u32, `ids`: 1–16 distinct upload ids | controller only, 1/s; always answered by one server `paste` (transfer T4.2) |

`mods` bits: 1 Shift, 2 Control, 4 Option, 8 Command. Bits 16 and 32 are reserved and ignored: CapsLock and Fn are never taken from the wire.

### 5.5 Text messages: server -> client

| `t` | Fields |
|---|---|
| `hello` | `v`, `server`, `role`, `target`:{`name`,`bundle`}, `conn`:"https"\|"loopback"\|"cleartext", `caps`:{`input`,`rightClick`,`hover`,`takeover`,`drag`,`pointerMods`,`paste`,`copy`,`clipOut`,`upload`}, `limits`:{`maxText`, `maxFps`, `maxKbps`, `maxScale`, `maxTransfer`}, `chords`:[allowed chord strings] |
| `config` | `epoch`, `codec`:"avc1.XXXXXX"\|"jpeg", `w`,`h` px, `desc` base64 avcC (H.264) |
| `geom` | `g`, `w`,`h` (stage size, points), `k` (px per point), `ox`,`oy` (stage origin minus the origin of the first stage of this connection, points) |
| `state` | `target`:"visible"\|"hidden"\|"no_window"\|"not_running", `session`:"ok"\|"locked"\|"off_console"\|"display_asleep", `perm`:{`capture`,`input`}, `capture`:"running"\|"starting"\|"failed"\|"paused", `input`:"on"\|"view_only"\|"paused"\|"no_permission"\|"no_panel_guard"\|"cleartext_view_only", `mode`, `hover` (boolean, updates `hello.caps.hover` for the current mode), `controller` (boolean: true when the receiving connection is the controller), `viewers` (connected clients that are not the controller) |
| `pong` | `c`, `s` |
| `attention` | No additional fields. Opt-in (`serve --notify-badges`): a new unread Dock indicator for the configured app, or an explicit local `keyhole notify` event in that service's state directory. Active authenticated viewers can receive this while video is paused. Events are transient and contain no title, sender, text or count. |
| `note` | `kind`:"key"\|"pointer"\|"wheel"\|"text"\|"mode"\|"control"\|"clip", `why`, `n`, optional `by` (logId). At most 2/s. Reasons include `policy_chord`, `policy_key`, `outside_target`, `blocked_window`, `right_click_off`, `not_controller`, `view_only`, `locked`, `no_permission`, `stale_geom`, `local_user_active`, `newline_removed`, `text_rejected`, `drag_unsupported`, `rate`, `input_overflow`, `secure_input`, `control_taken`, the input-protection reasons below and the transfer reasons of T4.3. |
| `paste` | `n` (echo), `ok`, `why` when not ok (transfer T4.3) |
| `clip` | `id`, `kind`:"text"\|"image"\|"files" and its members; controller connection only (transfer T4.3) |
| `bye` | `why`:"logout"\|"expired"\|"shutdown"\|"password_changed" |
| `err` | `code`:"unknown_type"\|"bad_msg", `msg` |

With `--hide-presence`, `session` is only `ok` or `unavailable`, and `local_user_active` is reported as `busy`. The absolute position of the stage on the Mac is never sent.

The controlling connection's `state` may include `backgroundInputOff`, an object with the affected `pointer`, `wheel`, `key` or `text` entries. Each value is `background_profile_off` when the target profile lacks that background route, or `background_focus_changed` when the host observed a front-process change following that input and disabled it for the current service process. The same reasons may arrive as notes. A controller handoff carries these restrictions in state. Asynchronous notes from the old input generation are discarded.

`takeover_not_front` describes a single refusal to start or continue an action because the host could not establish the required foreground process. A failure to restore the prior front application disables takeover for the rest of the service run. The controller then receives `takeoverOff: "takeover_restore_failed"` in state. A host started with `--allow-takeover` can accept an explicit switch to its separately guarded pointer and scroll path. Key, text and paste keep their existing background restrictions. Reconnecting never clears a recorded restriction. Older hosts may send the single ambiguous reason `side_effect` and omit both state fields.

Hosts with quality presets include `quality` in every `state`. It is `host`, `saver`, `detail`, or `custom` after a controller sends raw `fps`, `scale`, or `kbps`. Clients show the host's selection on join and reconnect. Older hosts omit this field. A controller can send a preset or raw quality fields in a `set` message. Combining them returns `err bad_msg`.

- `host` restores the owner's starting frame rate, scale and bitrate, including the picture-size-derived bitrate when the owner left it automatic.
- `saver` uses 1× scale and half the starting frame rate, down to 5 fps. It halves an explicitly configured H.264 bitrate down to 200 kbps. With automatic bitrate, the host calculates it from the resulting picture size and frame rate.
- `detail` requests the owner's maximum scale with the starting frame rate and bitrate settings. Capture remains limited by the display's native scale and output pixel bounds. JPEG retains its own encoder limits.

### 5.6 Limits (`WireLimits.swift`)

With `--allow-window-resize` and a working panel guard, `state.windowMatched` exposes one-shot Mac window sizing. The controller sends `{"t":"resize","a":"match","g":1,"w":1280,"h":720}` for its drawn geometry, or `{"t":"resize","a":"restore"}`. Requested sizes are 320–3840 by 180–2160 Mac points, limited by available space on the window's display. Each connection may request one size per second. Restore can end the session immediately. The host verifies the target process instance, the normal main window, its focus and size through Accessibility. On explicit restore or when control ends, the host verifies the recorded PID and process start time and looks up the exact CGWindowID in AXWindows. Another window may remain focused. A changed origin or size, an attached sheet, loss of window identity or a locked session cancels restoration.

Hosts offering continuous size updates include `windowFollowing` in the same state. With the controller's explicit consent, `resize.a="follow"` binds the original window once. `resize.a="update"` requires that receipt, the same standard window and a drawn geometry matching its current bounds. Both carry the same `g`, `w` and `h` fields as `match`. A `resizeResult` contains the action and an optional refusal `why`. While following, clients retain only the latest requested size, keep one request in flight and retry a throttled update or stale geometry. Hiding the page, stopping or disconnecting ends the follow session. Windows shells must suppress their own automatic aspect-ratio adjustments while following.

Client message 16 KiB; text 4096 units; geometry history 64; WS clients 4. Per-kind rates per connection: `m` 120/s, `w` 60/s, `b` 30/s, `k` 120/s, `text` 30 messages/s and 2000 units/s (a token bucket that may go into debt, so one 4096-unit message is possible), `ack` 120/s, `idr` 1/s, everything else 10/s; excess is dropped with `note rate` (`m` silently). Input queue: 64 pending pointer/key jobs, 8192 pending text units; overflow -> `note input_overflow`, three overflows in 10 s close 1008. JPEG ack window 2. H.264 backstop: stop above 512 KiB pending or 45 unacked frames. IDR at most 1/s; flow-control resumptions at most one per 2 s.

Transfer (only with its options): sizes, counts, concurrency, deadlines and rates are in transfer
T4.4. The ones a client sees: 1 to 900 MiB per file (`hello.limits.maxTransfer`, default 100 MiB),
32 MiB per image upload or image offer, 16 files per `paste` and per offer, one `paste` per second,
2 uploads in progress per session and 4 in total, 2 downloads at a time, offer tokens valid for
300 s.

### 5.7 Rules that are not in a table

**Releases are never refused.** A key-up (`k` with `down:false`), a button-up (`b` with `down:false`) and `act release` are not dropped by a full per-kind rate lane, the chord policy, the input gates (target hidden, local user active, a kind of action switched off) or the queue's age limit: whatever went down must be able to come up. They count towards the 300 messages per second limit, they are accepted from the controller only and only where input is allowed at all (not on a view-only server), and a release for something that is not held is ignored.

**Controller.** The first connection that says `role: "control"` in `hello` controls. `ctl take` moves control (one per 10 s per session); the displaced controller gets `note control_taken`, its held keys and buttons are released and the input queue is flushed. `ctl release` gives control up. When the controller's connection ends, control goes to the newest other live connection **of the same session** that asked for it (`role: "control"` in `hello`, or `ctl take`) and has not released it; otherwise nobody controls until the next `control` hello or `ctl take`. A `control` hello on a session whose controlling connection has been silent for 10 s (a connection that died without a close) takes control at once. Control never passes to another session without that session asking.

**Codec changes.** `hello.codec` in the server's `hello` reply is the codec in use, which is JPEG when H.264 is asked for and not available. The codec can change during a connection (the encoder failed repeatedly and the server falls back to JPEG for a minute, or H.264 came back): a new `config` with the next `epoch` precedes the first frame of the new codec, as for any other change of configuration.

**Cookies.**

| Cookie | Class | Attributes | Content |
|---|---|---|---|
| `__Host-kh` | proxiedHTTPS | `Secure; HttpOnly; SameSite=Strict; Path=/`, no `Max-Age` | session token (32 random bytes, base64url) |
| `kh` | loopback | `HttpOnly; SameSite=Strict; Path=/`, no `Max-Age` | session token |
| `khl` | cleartext | `HttpOnly; SameSite=Strict; Path=/`, no `Max-Age` | session token |
| `__Host-khd` (proxiedHTTPS), `khd` (other classes) | | `HttpOnly; SameSite=Strict; Max-Age=2592000` | device marker `v2.<deviceId>.<issuedAt>.<scope>.<HMAC-SHA256>`; `scope` is `h`, `o` or `c` for the class it was issued on, and the marker is valid on that class only. It authenticates nothing; it selects a limiter lane |

A session is valid only for requests of the class it was created in.


## Differences from section 5 of the design

The optional `state.cursor` reports a recognized standard cursor to the controlling connection
during an active takeover. Its values are `text`, `pointer`, `crosshair`, `grab`, `grabbing`,
`ew-resize`, `ns-resize` and `not-allowed`. Absence restores the viewer's default. The host
checks the frontmost app, local activity, real pointer and exact topmost target window before and
after classifying the cursor. Cursor images, hotspots and positions stay on the Mac.

- `405` for other methods, `408` on a missed deadline; a missing `Host` is `421`, a repeated one `400`.
- A request counts as proxied only when the peer is a trusted proxy **and** at least one `X-Forwarded-*` header is present; a repeated `X-Forwarded-Proto` or `X-Forwarded-Host` is treated as absent.
- JSON nesting limit (8) for client messages; at most one pending pong; ping/pong flood limit; 8 MiB limit on bytes waiting for a peer that does not read.
- `ack` and `idr` have their own rate lanes; the `text` unit limit is a token bucket.
- A lone H.264 frame is acknowledged at once instead of after up to 100 ms.
- `state.controller` is a boolean and `state.viewers` is defined; `err.code` has two values.
- Releases bypass rates, policy and gates (5.7).
- Control is inherited within a session when the controller's connection ends, and a silent controller of the same session is replaced on reconnect (5.7); the design promotes nobody.
- The codec can change during a connection (5.7).
- The device marker is version 2 and bound to the request class it was issued on; version 1 markers are not accepted.
- Test-only routes under `/api/test/` exist when the server runs with `--test-hooks`; they are not part of the protocol.
- Transfer, which the design does not have (`docs/transfer.md`): the routes `POST /transfer/put` and `GET /transfer/get/<token>`, the `paste` message in both directions, the `clip` message, the `note` kind `clip`, `caps.clipOut`, `caps.upload` and `limits.maxTransfer`. `POST /transfer/put` is the one route whose body is not limited to 8192 bytes; it is streamed to disk after the head was checked.
- Where the transfer implementation differs from `docs/transfer.md` itself, the "Deviations" section of that file says so. The points a client or proxy can see: a `Content-Length` of more than 9 digits is `413` from the parser, before any session check; a third concurrent download is `429` `busy` and does not use its token; a write error during an upload is `507` `quota`; a `name` that decodes to a NUL byte is `400`; a name or WebSocket text that starts with U+FEFF is accepted.
