# Transfer: clipboard and files in both directions

This file is the normative specification of the *transfer* feature: getting what the remote user
copied in the target app to the browser ("clipboard out"), and getting files and images from the
browser into the target app ("upload"). It extends `docs/protocol.md` (wire protocol),
`docs/design.md` sections 9 to 13 (input gates, security, CLI, logging) and `docs/threat-model.md`.
Section numbers here are prefixed `T` so that they cannot be confused with the design's.

Words: the *owner* runs Keyhole on the Mac; the *remote user* is the signed-in browser user; the
*controller* is the one WebSocket connection that may send input (protocol 5.7); the *target* is the
app Keyhole streams. "Must", "never" and tables of limits are binding on the implementation;
sentences marked *(unverified)* are assumptions that section T2 says were not measured.

If the implementation has to differ from this file, the difference is recorded in "Deviations" at
the end, with the reason.

## T1. Scope and switches

Both directions are off by default, independent of each other, and each is a risk flag.

| Option | Direction | What it allows |
|---|---|---|
| `--allow-clipboard-out` | Mac -> browser | When the Mac's clipboard changes right after the controller's input reached the target, its new content (text, one image, or files) is offered to the controller |
| `--allow-upload` | browser -> Mac | The controller can upload files and images; they are stored on the Mac and pasted into the target with an internal Cmd+V |
| `--transfer-max-mb <n>` | both | Largest single file or image, in MiB. Default 100, range 1 to 900 (the HTTP parser accepts at most 9 digits of `Content-Length`) |
| `--transfer-quota-mb <n>` | upload | Total size of stored uploads, in MiB. Default 1024; must be at least `--transfer-max-mb`; at most 102400 |

Rules:

- `allow-clipboard-out` and `allow-upload` are appended to `Config.riskFlags` (audit `unsafe_flag`,
  start-up summary, `doctor` "risk flags on").
- Both need input: with `--view-only` they are listed in the existing "ignored" warning, and a
  session whose request class may not send input (`Config.inputAllowed(for:)`) never gets either
  capability.
- `--allow-clipboard-out` without `--allow-copy` is valid but produces a configuration warning:
  `Cmd+C is still refused (--allow-copy is off); only copies made with the pointer are offered`.
- `--allow-upload` does not need `--allow-paste`. The internal Cmd+V is not a chord the remote user
  sent; it pastes content Keyhole put on the pasteboard itself (T6). `--allow-paste` keeps its
  meaning: the remote user may paste whatever the Mac's clipboard holds.
- The two size options are refused (configuration error) when neither allow flag is set.
- Plain text from the browser keeps using the existing typed `text` message. This feature never
  puts remote text on the Mac's pasteboard (`--allow-pasteboard-text` stays unimplemented).
- "Upload without pasting" is **not** provided: a stored file the remote user cannot reach through
  the target is of no use to them, and it would turn the Mac into a drop box.
- Hidden, command line only, needs `--test-hooks`: `--test-pasteboard <name>` makes every pasteboard
  call of this feature use the named pasteboard `<name>` instead of the general one (T10).

Not in this version: directories, more than 16 items per gesture, resumable transfers, HTML or rich
text, drag out of the stream, streaming the Mac's clipboard in general, a per-directory allowlist
for clipboard-out files.

## T2. Platform facts

Measured on macOS 27.0.1 (build 26A434, Apple silicon) with throw-away Swift probes, ad-hoc signed.
Evidence levels: **M** measured in this run; **S** read in first-party source or documentation;
**U** unverified. The probes ran from a development shell whose responsible process is a terminal
application without Full Disk Access, and from fresh ad-hoc-signed `LSUIElement` bundles started
with `open` (their own responsible process). **None of this was measured for the installed,
self-signed Keyhole.app started by launchd**; `doctor` (T9) reports the values that matter for the
process it runs in.

### T2.1 Pasteboard privacy

| # | Observation | Level |
|---|---|---|
| P1 | Default configuration: `NSPasteboard.general.accessBehavior` is `.alwaysAllow` (raw 2) for a command-line tool and for a fresh self-responsible bundle, with and without `NSApplication`. Reading text another process wrote (`string(forType:)`, `data(forType:)`, item data, `readObjects`) returns in 0.3 to 13 ms on the main thread or a background thread. No alert window; the value stays 2 | M |
| P2 | With the developer preview switched on for the reading bundle (`defaults write <bundle id> EnablePasteboardPrivacyDeveloperPreview -bool yes`), `accessBehavior` is `.default` (0). The first call takes 85 to 108 ms | M |
| P3 | In that state, calling `accessBehavior` **off the main thread aborts the process** (assertion in `-[HIRunLoopSemaphore wait:]`, SIGABRT). Other pasteboard calls off the main thread are fine | M |
| P4 | In that state, a process **with** a running `NSApplication` that reads content blocks in the read (2.7 to 7 s observed, until the alert is answered or the process ends) and shows an alert window owned by the reading process (layer 8, about 260 x 176 points). Afterwards `accessBehavior` is `.ask` (1). The alert goes away when the process exits | M |
| P5 | In that state, a process **without** `NSApplication` (as `keyhole serve` is) reads content without an alert, in states 0 and 1 | M |
| P6 | Free of the alert in state `.ask`: `changeCount`, `types`, `availableType(from:)`, `canReadItem(withDataConformingToTypes:)`, `canReadObject(forClasses:)`, `pasteboardItems` and each item's `types`, `detectedPatterns(for:)`, `detectedMetadata(for:)` | M |
| P7 | `changeCount`: `clearContents()` adds 1; `setString`, `setData` and `writeObjects` after it add nothing. Reading it costs 0.05 to 0.3 ms | M |
| P8 | There is no usable "who wrote this" API. The private `-[NSPasteboard _sourceSigningIdentifier]` returned nil for every writer tried. The public `org.nspasteboard.source` marker is voluntary | M |
| P9 | A named pasteboard (`NSPasteboard(name:)`) is shared between processes, has its own `changeCount`, survives the writer's exit until `releaseGlobally()`, and reports `.alwaysAllow` | M |
| P10 | The access API (`accessBehavior`, `detectedPatterns`, ...) exists from macOS 15.4. The package's deployment target is macOS 14 | S |
| P11 | What `.alwaysDeny` returns to a reader; whether a later macOS enables the prompts by default; the behaviour of the installed app | U |

Consequences, binding:

1. Content is read from the pasteboard **only when `accessBehavior == .alwaysAllow`** (or the API
   does not exist, before macOS 15.4). P5 is not relied on: it is an observation about a developer
   preview, not a contract. In any other state the feature degrades as T5.4 and T6.4 say and never
   reads content, so `serve` never causes an alert.
2. `accessBehavior` is read on the main thread only (P3), cached, and refreshed at most every 10 s.
3. Deciding *whether* something will be offered uses only alert-free calls (P6); content is read
   only for an offer that will be sent.

### T2.2 Reading files another app refers to

| # | Observation | Level |
|---|---|---|
| F1 | A non-sandboxed, self-responsible bundle can `stat` and list `~/Library/Containers` and a container's top level, but `opendir` of `<container>/Data` and `open` / `access(R_OK)` of a file inside it (an Apple app's container, a third-party one, and a group container) fail with `EPERM` in 10 to 46 ms. No prompt, no hang | M |
| F2 | Apple describes this as intended in macOS 27: other apps' data is protected by a mandatory access control without a prompt; Full Disk Access is said to lift it | S (developer forum answer by Apple staff); not measured |
| F3 | The container of an ad-hoc-signed sandboxed probe app was **not** protected (a direct `open` from outside succeeded), so the probes could not tell whether a file URL that a properly signed sandboxed app puts on the pasteboard becomes readable to the reader. Reading such a URL through `NSPasteboard` logged `sandbox_extension_consume failed` in some runs | M, inconclusive |
| F4 | `opendir` of the user's Downloads folder from a fresh bundle **blocked** (longer than the 4 s watchdog) behind a consent prompt owned by the system notification agent. The prompt stayed on screen after the requesting process had exited | M |
| F5 | `open(path, O_RDONLY \| O_NOFOLLOW)` on a symbolic link fails with `ELOOP`. `O_NOFOLLOW` does not cover links in parent directories: opening through a linked directory succeeds, and `fcntl(F_GETPATH)` then returns the real path. Directories and FIFOs can be opened with `O_NONBLOCK` and must be told apart with `fstat` | M |
| F6 | `setxattr("com.apple.quarantine", "0081;<hex time>;Keyhole;")` on a file Keyhole created succeeds | M |

Consequences, binding:

1. Every `open` of a file named by the pasteboard runs on a transfer I/O thread with a deadline
   (T5.3). A denied or blocked open ends in `note clip clip_unreadable`; the server never hangs and
   never retries in a loop.
2. **Main limitation.** Files that live inside the container of a sandboxed target are expected to
   be unreadable for Keyhole (F1), so "copy a received file in the target, download it in the
   browser" may fail closed for such targets until the owner gives Keyhole access (F2,
   *unverified*). Text and images are not affected: they travel as pasteboard data, not as paths.
3. Clipboard-out for files can put a consent prompt for Keyhole on the Mac's screen (F4). This is
   the one exception to "serve never prompts" (design 12.3); it exists only with
   `--allow-clipboard-out`, and T5.3 limits how often it can happen.

### T2.3 What to write so that Cmd+V works

| # | Observation | Level |
|---|---|---|
| W1 | Three ways of writing two files (`writeObjects([NSURL, NSURL])`; one `NSPasteboardItem` per file holding only `public.file-url`; the legacy `NSFilenamesPboardType` list) produce the same pasteboard: types `public.file-url`, `NSFilenamesPboardType`, `Apple URL pasteboard type` and legacy/dynamic aliases, with one `public.file-url` per item. `readObjects(forClasses: [NSURL.self])` returns 2 URLs, `NSFilenamesPboardType` 2 paths | M |
| W2 | A rich `NSTextView` (graphics allowed) pastes these as 2 attachments; a plain one inserts the first URL as text | M |
| W3 | `setData(png, forType: .png)` alone makes the system offer `public.png` and `public.tiff` (and their legacy aliases); `NSImage(pasteboard:)` works; a rich `NSTextView` gets one attachment, a plain one nothing. One item with both `public.png` and `public.tiff` written explicitly reads back the same PNG bytes. `writeObjects([NSImage])` offers TIFF only | M |
| W4 | Through the Carbon Pasteboard Manager (which Qt reads), the two-file pasteboard is two items with `public.file-url` each, and a PNG-only item also exposes `public.tiff` | M |
| W5 | Qt (qtbase, `qutimimeconverter.mm`) maps `public.file-url` to `text/uri-list` per item, and of the image types only `public.tiff` to its image type; it knows neither `public.png` nor `NSFilenamesPboardType` | S |
| W6 | Saving every item's (type, data) pairs of the general pasteboard, replacing the content and writing the pairs back restores each pair byte for byte; each step costs one `changeCount` | M |
| W7 | A real Cmd+V of these forms into Finder, TextEdit or a Qt application | U (tier 3 covers the fixture; the manual checklist in T11.5 covers real apps) |

Consequences, binding: files are written as one `NSPasteboardItem` per file with `public.file-url`
(the absolute `file://` URL string); an image as one item with `public.png` (the uploaded bytes) and
`public.tiff` (made from it), so that AppKit, Carbon and Qt readers all find a form they know.

### T2.4 Marker types

The types below (nspasteboard.org and vendors) are honoured. A pasteboard that carries any type of
the first group is never read and never offered.

| Group | Types |
|---|---|
| Never offered | `org.nspasteboard.ConcealedType`, `org.nspasteboard.TransientType`, `org.nspasteboard.AutoGeneratedType`, `de.petermaurer.TransientPasteboardType`, `com.typeit4me.clipping`, `Pasteboard generator type`, `com.agilebits.onepassword`, `com.apple.is-remote-clipboard` (content that arrived from another device), `dev.keyhole.transfer` (Keyhole's own write) |
| Informational | `org.nspasteboard.source` (bundle id of the writer; when present it must be the target's or a helper's, T5.2), `org.nspasteboard.RestoredType` (Keyhole sets it when it restores, T6.3) |

## T3. Capabilities in `hello`

The server's `hello` gains two members of `caps` and one of `limits`, appended after the existing
ones:

| Member | Value |
|---|---|
| `caps.clipOut` | `--allow-clipboard-out` and the session's request class may send input |
| `caps.upload` | `--allow-upload` and the session's request class may send input |
| `limits.maxTransfer` | `--transfer-max-mb` in bytes; present always (the default when neither flag is on) |

They describe configuration, not the current state: a view-only moment, a hidden target or a
pasteboard that may not be read are reported per event (T4.3, T4.4).

## T4. Wire protocol

Everything in `docs/protocol.md` applies unless this section says otherwise: Host check, request
classes, the response headers, the Origin rule, cookies, message framing, `err` handling.

### T4.1 HTTP routes

| Route | Auth | Behaviour |
|---|---|---|
| `POST /transfer/put?kind=<file\|image>&name=<name>` | session, controller | Stores one upload (below). The route exists only with `--allow-upload`; otherwise `404` |
| `GET /transfer/get/<token>` | session, token | Sends one offered image or file (below). The route exists only with `--allow-clipboard-out`; otherwise `404` |

**Head-first parsing.** The HTTP parser gains a mode in which the head is delivered before any body
byte is consumed, and the router answers with how the body is to be taken: *buffered* (at most 8192
bytes, the existing behaviour and the answer for every existing route) or *streamed* (only for
`POST /transfer/put`). The strictness rules of protocol 5.1 are unchanged; the 8192-byte limit is
unchanged for every other route, and a test proves it for at least `/login`, `/logout` and an
unknown path.

**`POST /transfer/put`.** Checks, in this order, all before a body byte is read; the first failure
answers and closes the connection (no 4xx/5xx connection is kept alive):

| Check | Failure |
|---|---|
| Route enabled | `404` |
| Session cookie valid for the request class | `401` `no_session` |
| Origin rule (as for `POST /login`) | `403` `origin` |
| Request class may send input; server not view-only | `403` `view_only` |
| The session is the session of the controlling connection | `403` `not_controller` |
| `Content-Length` header present | `411` `length_required` |
| `Content-Length` >= 1; `kind` is `file` or `image`; `name` present for `file`, valid percent-encoded UTF-8, 1 to 255 bytes decoded; no unknown query parameter | `400` `bad_request` |
| `Content-Length` <= `maxTransfer` (and <= 33554432 for `kind=image`) | `413` `too_large` |
| Fewer than 2 uploads in progress for this session and fewer than 4 in total | `429` `busy`, `Retry-After: 2` |
| Quota (T7) and free space (volume has `Content-Length` + 1 GiB available) | `507` `quota` |

Error bodies are JSON `{"error":"<code>"}`. After an error answer to a request with a body the
server should keep reading and discarding for up to 1 s or 1 MiB before closing, so that a browser
that is still sending sees the status instead of a reset; this is best effort.

Accepted uploads:

- The body is streamed to `<state>/transfer/<id>/.part` (T7). The `net` queue never does file I/O:
  it pulls one chunk from the socket (at most 65536 bytes), hands it to the upload's I/O queue, and
  asks for the next chunk only when the previous one is written. Memory per upload is bounded by one
  chunk.
- Exactly `Content-Length` bytes are taken. A connection that ends early, a write error, or a
  session that ends during the upload deletes the partial file.
- Deadlines: absolute `30 s + Content-Length / 65536 s` (a floor of 64 KiB/s); no byte for 30 s.
  Either one answers `408` `timeout` if nothing was sent yet, closes, and deletes the partial file.
- `Expect: 100-continue` is ignored (no interim response).
- Success: the file is renamed to its final name, and the answer is `200` JSON
  `{"id":"<id>","size":<bytes>}`. `<id>` is 16 random bytes, base64url without padding (22
  characters). The connection may be kept alive.
- An upload in progress counts as session activity (it refreshes the idle timer at most once per
  30 s).
- `kind=image` requires the stored bytes to start with the PNG signature; otherwise the upload is
  deleted and the answer is `400` `bad_request`. `name` is ignored for images.

**`GET /transfer/get/<token>`.** `<token>` is 32 random bytes, base64url without padding (43
characters), from a `clip` offer (T4.3).

| Check | Failure |
|---|---|
| Route enabled; path is exactly `/transfer/get/` + 43 base64url characters; no query | `404` |
| Method GET (HEAD is refused: it would consume nothing and reveal the size) | `405` |
| Session cookie valid for the request class | `401` |
| `Sec-Fetch-Site` absent or `same-origin` | `403` |
| Token known, not used, not expired, and issued to this session | `404` |

All token failures look the same (`404`, same body) whether the token never existed, was used,
expired or belongs to another session. Comparison is constant-time.

A valid request consumes the token **when the response starts**; a second request gets `404`. The
response is `200` with:

```
Content-Type: image/png                      (kind image)
Content-Type: application/octet-stream       (kind files)
Content-Length: <size announced in the offer>
Content-Disposition: attachment; filename="<ASCII fallback>"; filename*=UTF-8''<percent-encoded name>
```

plus the headers every response carries. The ASCII fallback replaces every byte outside
`[A-Za-z0-9._ -]` with `_`; `filename*` percent-encodes everything outside RFC 5987 `attr-char`. The
name is the sanitised last path component (T7.2), or `image.png` for an image. `Range` is ignored.

The body is streamed from the file descriptor the offer holds (T5.3), 65536 bytes at a time, the
next chunk read only when the previous one has left the send buffer; the file is never read into
memory as a whole. If the file is shorter than announced, or a read fails, the connection is closed
without a terminating byte count (the browser reports a failed download); bytes beyond the announced
size are not sent. Deadlines: the existing 30 s write stall, and absolute `30 s + size / 65536 s`.
At most 2 downloads at a time.

**CSP and other headers: unchanged.** Uploads are same-origin `POST`s (`connect-src 'self'`).
Downloads are same-origin navigations of an `<a download>` or same-origin `fetch`es. The client
never displays transferred content: no thumbnails, no `blob:` or `data:` in `img-src`, no new
`Permissions-Policy` entry. `X-Content-Type-Options: nosniff` and `Content-Disposition: attachment`
keep a transferred file from ever being rendered in the Keyhole origin.

### T4.2 Client -> server messages

| `t` | Fields | Notes |
|---|---|---|
| `paste` | `n`: u32 chosen by the client, echoed in the answer; `ids`: array of 1 to 16 distinct upload ids (22 base64url characters each) | Controller only. Asks the server to paste these uploads into the target (T6). At most 1 per second per connection. Counts as a gesture of the user for the idle timer. Always answered with exactly one server `paste` message |

A `paste` that fails the range checks (no `ids`, more than 16, a malformed or repeated id, `n` out
of range) is `err bad_msg` like any other malformed message. On a server without `--allow-upload`
the message is answered with `paste` `ok:false` `why:"view_only"`.

### T4.3 Server -> client messages

| `t` | Fields |
|---|---|
| `paste` | `n` (echo), `ok`: bool, and when `ok` is false `why` |
| `clip` | `id`: u32, increasing per server run; `kind`: `"text"` \| `"image"` \| `"files"`; then by kind: `s` (text); `size`, `tok` (image); `files`: array of 1 to 16 `{name, size, tok}` and `skipped`: number of items that were not offered (files) |

`paste.why` is one of: `not_controller`, `view_only`, `locked`, `no_permission`, `outside_target`
(target not visible), `blocked_window`, `local_user_active`, `secure_input`, `side_effect`,
`rate`, `input_overflow` (existing reasons, with the `--hide-presence` substitution of protocol
5.5), and the new `bad_upload` (an id is unknown, incomplete, expired or belongs to another
session), `bad_image` (the image cannot be decoded), `paste_busy` (the pasteboard could not be
taken in time).

`ok:true` means the content was on the pasteboard and both events of the Cmd+V were delivered; it
does not prove that the target did anything with it.

`clip` goes to the controller connection only. `clip.id` identifies the offer in logs and toasts.
A new offer replaces the previous one: the server revokes the previous offer's unused tokens before
it sends the new message, and the client drops the previous offer's controls.

New `note` kind `clip` (the client must accept unknown kinds and reasons as it does today):

| `why` | Meaning |
|---|---|
| `clip_concealed` | The new content is marked concealed, transient or generated (T2.4). Nothing was read |
| `clip_denied` | macOS does not let Keyhole read the pasteboard without asking (T2.1). Nothing was read |
| `clip_too_large` | Text over 262144 UTF-8 bytes, an image over 33554432 bytes, or every file over `maxTransfer` |
| `clip_unreadable` | The content could not be read in time, or no file could be opened (denied, blocked by a prompt, vanished) |
| `clip_refused` | Every file was refused by the path rules (T5.3) |
| `clip_unsupported` | The content has no text, image or file form (for example only a directory) |
| `rate` | More offers than the limit (T4.4) |

A clipboard change that is not plausibly the remote user's (T5.2) produces **no** message at all:
a note would tell the remote user that the local user copied something.

### T4.4 Limits and rates (`WireLimits.swift`)

| Constant | Value |
|---|---|
| Upload/download size, default / min / max | 100 / 1 / 900 MiB |
| Upload quota default | 1024 MiB |
| Free-space reserve | 1 GiB |
| Uploads in progress, per session / total | 2 / 4 |
| Downloads in progress | 2 |
| Transfer chunk | 65536 bytes |
| Transfer deadline | 30 s + size / 65536 s; stall 30 s |
| Upload name | 1 to 255 UTF-8 bytes |
| Image upload, image offer | 33554432 bytes (32 MiB) |
| `paste` ids / rate | 16 / 1 per second |
| Paste job age limit | 5 s (the `text` job limit) |
| Pasteboard take deadline | 2 s |
| Pasteboard save bounds | 64 items, 64 types per item, 33554432 bytes in total, 2 s |
| Restore delay | 2.0 s |
| Clip window after delivered input | 3.0 s |
| Clip poll / settle | 100 ms / 150 ms |
| Clip content read deadline | 5 s |
| Clip file open deadline | 2 s per file |
| Clip text | 262144 UTF-8 bytes |
| Clip files per offer | 16 |
| Clip token lifetime | 300 s |
| Clip offers | 1 per second and 20 per minute per connection |
| Blocked opens outstanding | 2 |
| Blocked-prefix memory | 600 s |
| Upload retention / prune interval / pasted grace | 86400 s / 3600 s / 600 s |

`paste` over its rate is answered `ok:false` `why:"rate"` (never silently dropped). Offers over
their rate are replaced by one `note clip rate`. `clip` notes share the existing 2 notes per second
limit.

### T4.5 Wire vectors

Both codecs (`Sources/KeyholeCore/Wire/`, `Web/proto.js`) must produce and accept exactly these
strings; they are the shared artifact of the two implementers (T12). `<`, `>` and `&` are escaped
by the server's JSON writer as in every other message.

```
C->S  {"t":"paste","n":7,"ids":["AAAAAAAAAAAAAAAAAAAAAA"]}
C->S  {"t":"paste","n":4294967295,"ids":["AAAAAAAAAAAAAAAAAAAAAA","BBBBBBBBBBBBBBBBBBBBBB"]}
S->C  {"t":"paste","n":7,"ok":true}
S->C  {"t":"paste","n":7,"ok":false,"why":"bad_upload"}
S->C  {"t":"clip","id":3,"kind":"text","s":"a \u003cb\u003e \u0026 c\nd"}
S->C  {"t":"clip","id":4,"kind":"image","size":68,"tok":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}
S->C  {"t":"clip","id":5,"kind":"files","files":[{"name":"a b.txt","size":12,"tok":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},{"name":"报告.pdf","size":3,"tok":"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"}],"skipped":1}
S->C  {"t":"note","kind":"clip","why":"clip_concealed","n":1}
```

The `hello` vector of `e2e/proto.test.mjs` and the Core tests becomes (only `caps` and `limits`
change):

```
"caps":{"input":true,"rightClick":false,"hover":false,"takeover":false,"drag":true,"pointerMods":false,"paste":false,"copy":false,"clipOut":false,"upload":false},"limits":{"maxText":4096,"maxFps":30,"maxKbps":12000,"maxScale":2,"maxTransfer":104857600}
```

Client validation of server messages (`SERVER_CHECKS`): `paste` needs numeric `n` and boolean `ok`;
`clip` needs numeric `id` and a known `kind` with its members of the right type (`s` string; `size`
non-negative number and `tok` 43 base64url characters; `files` a non-empty array of at most 16
objects with string `name`, non-negative `size`, 43-character `tok`). A `clip` that fails is
dropped like any malformed message. A `hello` without `clipOut`, `upload` or `maxTransfer` is read
as both off.

## T5. Clipboard out (Mac -> browser)

### T5.1 Arming

The Mac's clipboard is not watched in general. A watcher exists only with
`--allow-clipboard-out`, and it looks at the pasteboard only while *armed*.

- The input stage calls the watcher immediately **before** it posts a button-down, a key-down or
  text for the controller (not for moves, wheel, releases, or the internal Cmd+V of T6). With the
  recording sink of `--test-hooks` the call happens when the event is accepted.
- If the watcher is not armed it records `baseline = changeCount` (P7: cheap, alert-free) and
  becomes armed for the connection and control epoch of that event. Every later call extends
  `armedUntil = now + 3.0 s`.
- Pasteboard calls of this feature are serialised by one lock. Arming never waits for it: if the
  lock is held (a read is in progress), the window is extended and the baseline becomes the
  `changeCount` seen when that operation ends. A change made in that gap is not offered.
- While armed, `changeCount` is polled every 100 ms. When `armedUntil` passes without a change, the
  watcher disarms and stops polling.
- The watcher disarms at once, and revokes the current offer, when the controller connection
  closes, control moves, the session ends, input becomes unavailable, or the server shuts down.
- Keyhole's own writes (T6) set `baseline` to the `changeCount` they produced, so they are never
  offered.

### T5.2 Plausibility

When a poll sees `changeCount != baseline`, the watcher waits 150 ms for the writer to finish,
takes the then-current `changeCount` as the new baseline, and offers the content only if all of the
following hold. A failed condition ends the attempt silently unless a note is named.

1. The connection that armed the watcher still controls, with the same control epoch.
2. The target is visible and the host session is `ok` (not locked, off console or asleep).
3. No local hardware input happened since 1 s before the last poll that still saw the old
   `changeCount`: the idle source the takeover backend already uses (hardware events, not Keyhole's
   own posts) must report an idle time longer than that interval. A person at the Mac who copies
   something while the remote user is active is never offered.
4. The pasteboard's types contain none of the "never offered" markers of T2.4. Otherwise: `note
   clip clip_concealed`, nothing is read.
5. If `org.nspasteboard.source` is present (reading this small marker counts as metadata), its
   value is the bundle identifier of the target or of one of the target's helper processes.
6. `accessBehavior` is `.alwaysAllow` (T2.1). Otherwise: `note clip clip_denied`, nothing is read.
7. The offer rate allows it. Otherwise: `note clip rate`.

There is no API that names the writer (P8), so "the target is the plausible source" means: the
change followed delivered remote input within the window, nobody touched the Mac's own keyboard or
pointer, and no marker says otherwise. Another process that writes the pasteboard by itself in that
window (a clipboard utility, a script) would be offered; T8 lists this as a residual risk.

### T5.3 Classification and reading

The kind is decided from the type list alone, in this order:

1. **Files**: at least one pasteboard item has `public.file-url`.
2. **Text**: `public.utf8-plain-text` (or the string type) is present.
3. **Image**: `public.png` or `public.tiff` is present.
4. Otherwise `note clip clip_unsupported`.

Files win over text because a file copy also carries its name as text; text wins over an image
because applications that copy text often add a picture of it. A files pasteboard whose files are
all rejected is not retried as text.

Content reads run under the pasteboard lock with a 5 s watchdog; a read that does not return in
time ends in `clip_unreadable`, the lock is given up when the read finally returns, and no second
read is started while one is outstanding.

**Text.** Read as UTF-8 data; over 262144 bytes `clip_too_large`; empty `clip_unsupported`; sent
unchanged as `s`.

**Image.** PNG data is used as it is when present and it starts with the PNG signature; otherwise
the TIFF form is converted to PNG with ImageIO. Over 33554432 bytes in either form
`clip_too_large`. The PNG is written to a spool file `<state>/transfer/out/<random>` (0600), which
the offer's token holds open; the path is unlinked as soon as the descriptor is open.

**Files.** At most the first 16 items with `public.file-url` are considered; the rest count as
`skipped`. For each one, on a transfer I/O thread:

1. The URL must be a `file://` URL with an absolute path. File reference URLs are resolved first.
2. `open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` with a 2 s deadline. A call that
   has not returned by then is abandoned (its thread stays blocked until the system answers; the
   descriptor is closed when it does) and the file counts as unreadable. At most 2 abandoned opens
   may be outstanding; beyond that files are unreadable at once. The directory prefix of an
   abandoned open (the first two components below the home directory, or the volume root
   otherwise) is remembered for 600 s and files under it are unreadable without a new attempt, so a
   remote user cannot stack consent prompts.
3. `fstat`: a regular file (`S_ISREG`), owned by the effective user, size at most `maxTransfer`.
   Directories, devices, FIFOs and sockets are skipped; an oversized file is too large.
4. The real path from `fcntl(F_GETPATH)` is checked against the path rules: not inside Keyhole's
   state directory or log directory; no component that starts with a dot; not inside
   `~/Library/Keychains`. A violation is `refused`.
5. Accepted: the descriptor stays open and belongs to the token. The name offered is the sanitised
   last component of the real path (T7.2); the size is `st_size` at this moment.

If at least one file is accepted the offer is sent with `skipped` = the number of items not
offered. If none is, the note is, in this order of preference: `clip_unreadable` (any file was
unreadable), `clip_refused`, `clip_too_large`, `clip_unsupported`.

Serving uses the held descriptor only, so a later swap of the path (rename, link replacement)
cannot change which file is sent; a file that shrinks ends the download early (T4.1).

### T5.4 Offers, tokens and their end

- One offer is alive at a time. Its tokens (one per image or file) are bound to the session and the
  controller connection that received the `clip`.
- A token dies when it is used, after 300 s, when a new offer is made, when its connection closes
  or stops being the controller, when the session ends (logout, expiry, eviction, password change)
  and at shutdown. Dying closes the descriptor; a download already in progress is aborted when the
  session ends and otherwise allowed to finish.
- When `accessBehavior` is not `.alwaysAllow`, no content is read; the remote user sees
  `clip_denied` and `doctor` explains the setting (T9).

### T5.5 Client behaviour

`caps.clipOut` false: `clip` messages are ignored.

| Kind | Behaviour |
|---|---|
| text | Try `navigator.clipboard.writeText(s)`. Success: toast "Copied from the Mac" (no content shown). Failure or no API (cleartext origin, no focus, browser wants a gesture): a toast that stays, with a **Copy** button whose click handler calls `writeText` again and, if that is unavailable, copies through a temporary off-screen `textarea` and `document.execCommand('copy')` |
| image | With `ClipboardItem` available: `fetch` the token (this consumes it), require `200` and `image/png`, keep the `Blob`, try `navigator.clipboard.write([new ClipboardItem({'image/png': blob})])`. Success: toast. Failure: a toast that stays, with **Copy image** (retries in the click handler with the kept `Blob`) and **Save** (an `<a download="image.png">` on an object URL of the kept `Blob`, revoked when the toast goes). Without `ClipboardItem`: no fetch; a toast with **Save** linking to `/transfer/get/<tok>` |
| files | A toast that stays, listing each file as name and size with a link `<a href="/transfer/get/<tok>" download="<name>">`; `skipped` > 0 adds "N items were not offered". A link is disabled after its click (the token is single-use) |

Rules for all three: content and names enter the DOM through `textContent` and `setAttribute` only;
nothing transferred is rendered (no `<img>`, no preview); a new `clip` removes the previous offer's
toast; an offer's toast removes its controls 300 s after arrival, on `bye` and on reconnect; the
kept `Blob` is dropped with the toast. Browser rules about when a page may write the clipboard
differ and were not measured: every rejection takes the fallback path, and the fallback is always a
real click of the user.

*(unverified)* An `<a download>` navigation to a `blob:` URL is not subject to the page's
`default-src 'self'`. The headless-Chrome test for the image fallback checks it; if it fails, the
**Save** control for an already fetched image is left out and the fact recorded under Deviations.

## T6. Upload and paste (browser -> Mac)

### T6.1 Client behaviour

`caps.upload` true and the page controls:

- **Paste.** The existing `paste` listener decides with a pure function `classifyPaste({text,
  files})`: no files -> the existing text path; files and (`text` empty, or `text` equal to the
  files' names joined by newlines) -> upload; any file that is not `image/*` -> upload; otherwise
  (text plus only images: a spreadsheet cell, a word processor selection) -> the existing text
  path. This applies only when the browser delivers a `paste` event, that is when Cmd/Ctrl+V is
  handled as a local paste; with `caps.paste` and paste mode "mac" the chord goes to the Mac as
  today and nothing is uploaded.
- **Drop.** Files dropped on the stage are uploaded. `dragover` and `drop` carrying files are
  always `preventDefault`ed on the whole document, also without `caps.upload`, so that a dropped
  file never navigates the page away. Directory entries (`webkitGetAsEntry().isDirectory`) are
  skipped with a toast.
- **Kind.** `image` when the gesture is a paste of exactly one file of type `image/png`; `file`
  otherwise.
- **Before sending.** More than 16 files: the first 16 are taken and a toast says so. A file larger
  than `limits.maxTransfer` (or a clipboard image over 32 MiB), or of size 0, is not sent; a toast
  names the reason. Nothing is sent when the page does not control.
- **Sending.** One request at a time, `XMLHttpRequest` `POST /transfer/put?kind=...&name=<encodeURIComponent(name)>`
  with the `File` as body (the browser sets `Content-Length`), `Content-Type:
  application/octet-stream`. One toast shows progress as "Sending n of m" with a percentage and a
  **Cancel** button (aborts the request and the rest of the batch). Each `200` yields an id.
- **Pasting.** After the last upload of the gesture: `{"t":"paste","n":<counter>,"ids":[...]}` with
  the ids that succeeded, in order. The answer replaces the progress toast: `ok` -> "Pasted on the
  Mac"; otherwise the text for `why`. No answer within 10 s -> "No answer from the Mac".
- A failed request (status or network error) ends the batch; files already uploaded are not pasted
  and the toast says how many were sent. The server prunes them (T7).

`caps.upload` false: a paste or drop that carries files shows the hint "File transfer is off on
this Mac" at most once per 10 s; a paste that also has text keeps the existing text path.

### T6.2 The paste job

A `paste` message that passes gate A (controller, input allowed, rate) becomes one job in the
existing input queue (it counts as one of the 64 pending jobs; age limit 5 s), so it is ordered
with the keys and clicks around it. On the input queue:

1. The usual checks for a key event at processing time: the job's connection still controls, the
   target is visible, input is available, the panel guard and focus verdict allow keys to the
   target's key window, takeover policy for local activity where it applies. The first failure
   answers `paste` `ok:false` with that reason.
2. Every id must name a complete upload of the same session that still exists; otherwise
   `bad_upload`. An id can be pasted more than once.
3. Form: exactly one id of kind `image` -> image; anything else -> files (an image upload among
   several ids is pasted as its `.png` file).
4. The pasteboard is taken (T6.3). `paste_busy` if the lock is not obtained within 2 s.
5. Cmd+V is delivered through the same backend call as an allowed Command chord: the key code of
   "v" in the Mac's current layout (ANSI 9 as fallback), Command flag, the menu-shortcut route,
   key-down then key-up. Only the `--allow-paste` policy check is bypassed; nothing else is. A
   refusal of the key-down puts the pasteboard back at once and answers with the refusal's reason.
6. Answer `paste` `ok:true`, and arm the restore (T6.3).

With the recording sink the job is recorded as `{"kind":"paste","ids":<count>}` and answered
`ok:true`; with `--test-dry-input` steps 1 to 6 run and the Cmd+V appears in `/api/test/posted`.

### T6.3 Taking and restoring the pasteboard

All steps run under the pasteboard lock.

**Save.** If no earlier paste is waiting for its restore: when `accessBehavior` is `.alwaysAllow`,
read every item's (type, data) pairs, within the save bounds of T4.4. If a bound is exceeded or the
access behaviour is anything else, nothing is saved (state *unsaved*). If an earlier paste is still
waiting, its saved content is kept and nothing is read: the owner's original content is what gets
restored, not Keyhole's previous upload.

**Write.** `prepareForNewContents(with: .currentHostOnly)` (the upload must not travel to the
owner's other devices), then:

- files: one `NSPasteboardItem` per upload with `public.file-url` = the file's absolute URL string;
- image: one item with `public.png` = the stored bytes and `public.tiff` = an ImageIO conversion of
  them (`bad_image` if the PNG cannot be decoded; then the saved content is written back at once);

and on the first item the markers `org.nspasteboard.TransientType`,
`org.nspasteboard.AutoGeneratedType` and `dev.keyhole.transfer` (empty data), so that clipboard
managers and Keyhole's own watcher leave it alone. Record `ours = changeCount` after the write and
set the watcher's baseline to it.

**Restore.** 2.0 s after the last paste job's Cmd+V (the server's tick drives the timer, so the
test clock can advance it): if `changeCount == ours`, write the saved pairs back with
`clearContents()` plus the marker `org.nspasteboard.RestoredType`, or, in state *unsaved*, just
`clearContents()`. If `changeCount != ours` somebody else wrote in the meantime and nothing is
touched. Either way the saved content is dropped from memory. The same restore runs at shutdown
and when input is flushed because control moved.

The delay is a trade-off and is fixed: restored too early, a slow target would paste the owner's
previous clipboard (T8); in the meantime a Cmd+V typed at the Mac pastes the upload.

### T6.4 Degraded states

| State | Behaviour |
|---|---|
| `accessBehavior` not `.alwaysAllow` | Uploads and pastes work (writing is not restricted). Nothing is saved; after the delay the pasteboard is cleared. `doctor` warns that the owner's clipboard is lost on every remote paste |
| Save bounds exceeded | The same, for that paste only |
| Server killed between write and restore | The upload's file URL (or image) stays on the Mac's clipboard and the previous content is lost. The uploaded file stays until pruned |

## T7. Transfer directory

### T7.1 Layout and lifetime

```
<state>/transfer/            0700, created at start when either flag is on
<state>/transfer/<id>/       0700, one upload
<state>/transfer/<id>/.part  0600, while receiving
<state>/transfer/<id>/<name> 0600, complete (the only file; this path is what is pasted)
<state>/transfer/out/        0700, spool for offered images (files are unlinked while open)
```

- One directory per upload keeps the user's file name intact for the target (a chat application
  shows it) without collisions.
- A complete upload gets the quarantine attribute of F6, so that opening it on the Mac later asks
  as for any downloaded file. Failure to set it is logged at debug level and is not an error.
- **Prune** at start, then hourly, and when a session ends: everything in `out/`; every `.part`
  that has no upload in progress; every upload older than 24 h; every upload of an ended session
  that was never pasted. Entries that are not a directory named like an id, or are symbolic links,
  are removed without being followed. The directory itself must be a real directory owned by the
  user with mode 0700; if it is not, both flags are switched off for this run with an error log
  line, and `doctor` fails the `transfer-dir` check.
- **Quota.** Before accepting an upload: `Content-Length` plus the size of all stored uploads
  (complete and in progress, by `Content-Length`) must fit in `--transfer-quota-mb`. If it does
  not, uploads that were pasted more than 600 s ago are deleted, oldest first, until it fits;
  if it still does not, `507`. Uploads that were never pasted are not deleted to make room (they
  belong to a batch in progress).
- Pasted uploads are kept (up to 24 h): the target may read the file only when the remote user
  confirms sending it.

### T7.2 Name sanitising

One pure function in `KeyholeCore`, used for upload names and for offered names, with shared test
vectors:

1. Unicode NFC.
2. Remove control characters (U+0000 to U+001F, U+007F to U+009F), the bidirectional controls
   (U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069) and U+FEFF.
3. Replace `/`, `\` and `:` with `_`.
4. Trim white space; strip leading dots; trim again.
5. If longer than 255 UTF-8 bytes, shorten the part before the last extension (an extension is at
   most 16 bytes after the last dot) on a character boundary.
6. Empty result: `upload`.

Image uploads are named `image-<UTC yyyyMMdd-HHmmss>.png` by the server.

Vectors (input -> output): `a.txt` -> `a.txt`; `../../etc/passwd` -> `_.._etc_passwd`; `.bashrc` ->
`bashrc`; `  x  ` -> `x`; `a\u202Egnp.exe` -> `agnp.exe`; `C:\dir\f.txt` -> `C__dir_f.txt`; empty or
`...` -> `upload`; 300 times `é` plus `.pdf` -> 125 times `é` plus `.pdf` (254 bytes).

## T8. Security

Additions to `docs/threat-model.md` (the integrator folds them in):

| Risk | Treatment |
|---|---|
| The remote user reads files of the Mac | With `--allow-clipboard-out` the remote user can obtain any regular file that the target can be made to copy as a file and that Keyhole (not the target) can read and the path rules allow. Keyhole reads with its own rights: a sandboxed target does not limit it. The panel guard keeps open and save panels out of reach; an owner whose target is a file manager should not set this flag |
| The remote user reads the owner's clipboard | Only content that changed within 3 s of delivered remote input, with no local hardware input, without concealed/transient/remote markers. Residual: a process that writes the pasteboard on its own in that window is offered |
| Passwords | Concealed and transient content is never read. Content a password manager does not mark is not recognisable |
| Consent prompts raised by the remote user | A file below a protected folder can raise one prompt for Keyhole; at most 2 blocked opens, and a blocked folder is not tried again for 10 min |
| Stored uploads | Private directory, quota, 24 h, quarantine attribute, never executed or opened by Keyhole. The remote user decides the bytes and the (sanitised) name; the target and the owner decide what happens to the file, exactly as with a file received in the target itself |
| The owner's clipboard during a remote paste | Replaced for about 2 s. A Cmd+V at the Mac in that time pastes the upload. A target that handles the Cmd+V later than the restore pastes the owner's previous clipboard into the target, where the remote user sees it; this is the exposure `--allow-paste` describes, here limited to a target that stalls for 2 s. A crash in the window loses the previous clipboard |
| Cross-site requests | Upload: SameSite=Strict session cookie, Origin rule, controller session only. Download: session cookie, unguessable single-use token bound to the session, `Sec-Fetch-Site`, attachment disposition, `nosniff` |
| Other signed-in clients | Viewers and non-controlling tabs get no `clip`, cannot upload and cannot use a token |
| Resource exhaustion | Sizes, counts, concurrency, deadlines and rates of T4.4; nothing transferred is held in memory beyond one chunk, except text offers (256 KiB), image conversion (32 MiB) and the saved pasteboard (32 MiB) |
| Logs | T9 |

The client grows by one module, `Web/transfer.js`; the file count in the threat model changes with
it.

## T9. Logging, audit, doctor

**Never logged at any level:** clipboard content, file content, file names, paths, upload ids,
tokens, the `name` query parameter. The request log line for `/transfer/put` records the path
without its query, and for `/transfer/get/` the path without the token.

Info lines (session by its log id):

| Line | Fields |
|---|---|
| `transfer upload` | kind, bytes, ms, ok, and on failure the error code |
| `transfer paste` | kind (`files`/`image`), count, bytes, ok, why, saved (bool), ms |
| `transfer restore` | restored / cleared / skipped (pasteboard changed) |
| `clip offer` | kind, count, bytes, skipped |
| `clip dropped` | reason (a T4.3 note reason, or the silent ones: `not_plausible`, `local_input`, `source_mismatch`) |
| `transfer download` | kind, bytes sent, complete (bool), ms |
| `transfer prune` | uploads removed, bytes freed |

Audit events (one line each, same field rules): `transfer_upload` (logId, kind, bytes),
`transfer_paste` (logId, kind, count, bytes), `clip_offer` (logId, kind, count, bytes),
`transfer_download` (logId, kind, bytes, complete). Refused pastes and dropped offers that produced
a note are aggregated into the existing `blocked` event under the note kinds `paste` and `clip`
(`paste` exists as a kind for this purpose only; it is never sent as a `note`).

**doctor** gains two checks, shown always, with a warning level only when a transfer flag is
configured:

| Check | Report |
|---|---|
| `pasteboard-access` | The access behaviour for the process that runs doctor: `allowed` (ok); `asks first` / `denied` (warning: "clipboard-out is inactive and the previous clipboard is not restored after a remote paste; allow Keyhole under Privacy & Security > Paste from Other Apps"); `not available on this macOS` (ok, before 15.4). When doctor does not run from the installed bundle it adds: "measured for this process; the installed app can differ" |
| `transfer-dir` | Whether `<state>/transfer` is absent (ok), or a private directory of the user (ok, with the number and total size of stored uploads), or anything else (failure) |

`serve` logs the access behaviour once at start (info) when a transfer flag is on, and again when
it changes.

`README.md` and `README.zh-CN.md` explain the two allow options (the existing test requires every
`--allow-*` option of `keyhole help` to be explained in both). Help texts:

- `allow-clipboard-out`: "offer what the target copies to the remote user: text, images and files
  the Mac's clipboard receives right after remote input"
- `allow-upload`: "let the remote user upload files and images and paste them into the target"
- `transfer-max-mb`: "largest transferred file in MiB (default 100)"
- `transfer-quota-mb`: "disk space for uploads in MiB (default 1024)"

## T10. Fixture and test hooks

### T10.1 KeyholeFixture

| Addition | Behaviour |
|---|---|
| `--pasteboard <name>` | Use the named pasteboard `<name>` for everything below; without it, the general pasteboard |
| `--clip <mode>` and stdin command `clip <mode>` | What Cmd+C writes: `text`, `image`, `file`, `files`, `concealed`, `unreadable`, `none` (default `none`: Cmd+C logs and writes nothing) |
| Menu item "Copy" (Cmd+C) | Writes the content of the current mode and logs `clipWrite` with `mode` and the resulting `changeCount` |
| Menu item "Paste" (Cmd+V) | Reads the pasteboard and logs `paste` (below). Never inserts anything anywhere |
| A button "Copy" in the content view | The same action as the menu item, for copies made with the pointer. Its frame is logged at start as `clipButton` |

Both menu items use custom selectors on the fixture's controller (like the existing "Ping" item),
so that the text view's own copy and paste do not interfere.

Known content:

| Mode | Content |
|---|---|
| `text` | The string `Keyhole fixture text ✓ <tag>&` (UTF-8, 31 bytes) |
| `image` | A 2 x 2 PNG generated at start; its SHA-256 is logged as `clipImage` |
| `file` | One file `fixture-clip.txt` (content `fixture file\n`) created in a temporary directory the fixture makes and removes at exit |
| `files` | That file, a second file `报告 2.bin` (256 bytes 0x00 to 0xFF), a directory and a symbolic link to the first file: 4 items, of which 2 are offerable |
| `concealed` | The text plus `org.nspasteboard.ConcealedType` |
| `unreadable` | A file URL whose file has mode 000 |

`paste` log entry: `kinds` (subset of `files`, `image`, `text`), `types` (the type list), `items`
(count), and per kind: `files`: array of `{name, size, sha256}` read through each URL; `image`:
`{bytes, sha256}` of the `public.png` data and `tiff: true|false`; `text`: `{bytes, sha256}`; plus
`markers` (which of the T2.4 types are present).

### T10.2 Server test hooks (`--test-hooks`)

| Route | Effect |
|---|---|
| `POST /api/test/pasteboard?do=<text\|image\|file\|files\|concealed\|remote\|source-other\|clear>` | Only with `--test-pasteboard`. Writes known content to the named pasteboard as a foreign writer would (not marked as Keyhole's own, baseline untouched). `remote` adds `com.apple.is-remote-clipboard`; `source-other` adds `org.nspasteboard.source` with a foreign bundle id. Files are created under `<state>/test-clip/` |
| `POST /api/test/pasteboard?access=<allow\|default\|ask\|deny>` | Overrides the cached access behaviour |
| `POST /api/test/pasteboard?local-idle=<seconds>` | Overrides the local idle time (default with `--test-hooks`: 3600, so that a person using the development Mac does not make tests flaky) |
| `GET /api/test/pasteboard` | `{"changeCount":n,"kinds":[...],"items":n,"files":[{"name","size","sha256"}],"image":{"bytes","sha256","tiff"},"text":{"bytes","sha256"},"markers":[...],"pendingRestore":bool}` for the named pasteboard |
| `GET /api/test/transfer` | `{"uploads":[{"size","kind","pasted","complete"}],"bytes":n,"tokens":n,"openFiles":n}` (no ids, names or tokens) |

`/api/test/clock?advance=` drives the restore delay, token expiry, the clip window, the hourly
prune and upload retention. With `--test-pasteboard` the server calls `releaseGlobally()` on the
named pasteboard at shutdown. Tests choose a unique name per server (`dev.keyhole.test.<random>`).

**No test reads or writes the general pasteboard**, at any tier. Tier 3 gives the same name to the
server (`--test-pasteboard`) and the fixture (`--pasteboard`).

## T11. Test plan

Safety rules of `docs/testing.md` apply unchanged: random ports, `KEYHOLE_STATE_DIR` in a temporary
directory, only `KeyholeFixture` is started, nothing asks for a permission.

### T11.1 Tier 1, `swift test`

| Area | Cases |
|---|---|
| Wire | The vectors of T4.5 both ways; `paste` range checks (0, 17, repeated, malformed ids; `n` bounds); `hello` with the new members; note kind and reasons round-trip; `--hide-presence` substitution in `paste.why` |
| Config | Flags, defaults, ranges, quota >= max, size options without a flag, view-only "ignored" list, the `--allow-copy` warning, `riskFlags`, `--test-pasteboard` needs `--test-hooks`, help text present |
| Names | The vectors of T7.2; ASCII fallback and `filename*` encoding; percent-decoding of `name` (invalid escapes, invalid UTF-8, overlong) |
| HTTP parser | Head-first mode; streamed body with exact length, early close, extra bytes belonging to the next request; 8192 limit unchanged for buffered routes; `Content-Length` rules |
| Router | Every row of the two check tables in order (status and error code), with fake auth and hub; route absent without its flag; token lifecycle (single use, expiry, new offer, connection close, control change, session end, wrong session, wrong class); concurrency limits |
| Store | Layout and modes; `.part` handling; quota arithmetic and eviction order; prune rules with a fake clock; hostile directory content (symlink, file where a directory is expected) |
| Watcher | With a fake pasteboard and clock: arming only on delivered down/text events; window extension; settle; each plausibility condition alone; own writes ignored; classification order; text/image/file caps; file rules against a temporary tree (symlink, directory, FIFO, hidden component, state directory, foreign owner simulated, vanished file); blocked-open accounting with an injected opener; offer replacement; rates |
| Swap | Against a uniquely named real pasteboard: save and restore byte-identical (several items and types), markers present, `ours` logic (restore skipped when changed), unsaved state clears, second paste before restore keeps the original, bounds, `prepareForNewContents` adds one `changeCount` (if it does not, the algorithm must still pass) |
| Hub / input | `paste` from a viewer, on view-only, over rate; job ordering with keys; job age; refusal reasons; restore on control move and shutdown; clip only to the controller with several clients |
| Logs | No name, path, id or token in any line produced by the above (a log sink that fails the test on a match) |

### T11.2 Tier 1b, `node --test e2e/` against the real server

New file `e2e/transfer.test.mjs`, server started with `--test-hooks --test-pattern` or
`--test-dry-input` as the existing tests do, plus `--test-pasteboard`:

- `hello` carries the capabilities per flag combination and request class.
- Upload: success and stored size; each failure status; body shorter than announced; slow body past
  the deadline (test clock); 8192 limit still enforced on `/login`; two tabs of one session;
  second session refused; quota and eviction; prune with the clock; no partial file left behind.
- Paste (recording sink): answer for each failure; `/api/test/pasteboard` shows file URLs or
  PNG+TIFF and markers; restore after `clock?advance=2`; restore skipped when the pasteboard
  changed; original restored after two pastes.
- Clip-out: click, then `pasteboard?do=text` -> `clip` text; the same without preceding input ->
  nothing; after the window -> nothing; `local-idle=0` -> nothing; `concealed`, `remote`,
  `source-other`, `access=ask` -> the right note or silence; `files` -> 2 offered, 2 skipped,
  downloads byte-identical with the right headers; token reuse, expiry, other session, logout,
  control move -> `404`; viewer connection receives no `clip`.
- Download of a file replaced or truncated after the offer.
- Proxy class: the same upload and download through the in-repo proxy (`proxiedHTTPS` cookie and
  Origin).
- A log scan at the end of the file: no names, ids or tokens.

### T11.3 Tier 1b, client with fakes and headless Chrome

Node, with the fake DOM (`e2e/client-transfer.test.mjs`): `classifyPaste` decision table; kind
selection; the 16-file and size rules; upload sequencing, cancel and failure against the scripted
server; `paste` message and answer handling including the 10 s timeout; `clip` handling for each
kind with a stubbed clipboard that accepts or rejects; toast replacement and expiry; behaviour with
the capabilities off; `proto.test.mjs` vectors; the client source guard covers `transfer.js`.

Headless Chrome (`e2e/client-transfer-browser.test.mjs`, `KEYHOLE_BROWSER=1`) against the scripted
server, which gains `/transfer/put` (records method, query, headers, length, hash of the body) and
`/transfer/get/<tok>` (serves fixed bytes with the real headers):

- A synthetic `paste` event with a `DataTransfer` holding files, and a synthetic `drop`: the
  requests the server sees, then the `paste` message.
- `navigator.clipboard` and `document.execCommand` are **stubbed in the page before any script
  runs** (headless Chrome shares the system clipboard of the Mac it runs on); the test asserts on
  the stub's calls.
- Toasts: success, the click-to-copy fallback when the stub rejects, the image fallback with
  **Copy image** and **Save**, the files list with working links (the download is observed through
  the DevTools protocol with downloads directed to a temporary directory), disabled link after use.
- No CSP violation is reported during any of it; the WebSocket stays open across a download click;
  a file dropped outside the stage does not navigate the page.

### T11.4 Tier 3, `scripts/test-input.sh`

New file `e2e/transfer-input.test.mjs`, fixture started with `--pasteboard <name> --log <file>`:

- Part 1 (dry input): upload a file and an image, `paste`; the named pasteboard holds the expected
  forms; `/api/test/posted` shows Cmd+V down and up for the fixture's process and nothing else;
  restore after the delay. Click on the fixture's "Copy" button for each mode with dry input and
  `pasteboard?do=...`: the offer logic against a real window and gate set.
- Part 2 (real delivery, skipped with exit code 77 without the grants): the fixture logs `paste`
  with the uploaded file's name, size and SHA-256, and for an image the PNG hash and `tiff: true`;
  Cmd+C (with `--allow-copy`) and a click on "Copy" in each mode produce the matching `clip`
  offer, and the downloads equal the fixture's known content; `concealed` and `unreadable` produce
  their notes; a paste while the fixture's window is hidden is refused.

### T11.5 Manual checklist (not automated; results go to `docs/deviations.md`)

1. Installed app: `keyhole doctor` shows `pasteboard-access`.
2. Upload one file and one image and paste into Finder, TextEdit (rich and plain) and a Qt
   application (W7).
3. Copy text, an image and a received file in a real sandboxed target; note whether the file is
   offered or `clip_unreadable` (F3), and whether granting Full Disk Access changes it (F2).
4. Copy a file below a protected folder; note the prompt and its attribution (F4).
5. Safari and Firefox: clipboard write with and without the fallback.

## T12. Ownership and shared artifacts

| Owner | Files |
|---|---|
| IMPLEMENTER-SWIFT | `Sources/**` (server, Core, fixture), `Tests/**`, `e2e/transfer.test.mjs`, `e2e/transfer-input.test.mjs`, additions to `e2e/lib/server.mjs` and `e2e/lib/fixture.mjs`, `scripts/test-input.sh`, the option paragraphs in `README.md` and `README.zh-CN.md` |
| IMPLEMENTER-WEB | `Web/**` (new `Web/transfer.js`; changes to `proto.js`, `input.js`, `ui.js`, `app.js`, `index.html`, `app.css`), `e2e/proto.test.mjs`, `e2e/client-*.test.mjs` (new `e2e/client-transfer.test.mjs`, `e2e/client-transfer-browser.test.mjs`), `e2e/lib/fakeserver.mjs`, `e2e/lib/fakedom.mjs`, `e2e/lib/cdp.mjs` |
| Integration (after both) | `docs/protocol.md`, `docs/threat-model.md`, `docs/testing.md`, `docs/permissions.md`, `docs/keys.md`; adding `docs/transfer.md` to the document list of `e2e/scripts.test.mjs`; running the whole suite |

Shared artifacts, which both sides must match exactly and neither may change alone:

1. **Wire vectors** of T4.5, asserted literally in `Tests/KeyholeCoreTests/WireTests.swift` (SWIFT)
   and `e2e/proto.test.mjs` (WEB), including the changed `hello`.
2. **HTTP contract** of T4.1: paths, query parameter names, status codes and `{"error":...}` codes,
   the success body `{"id","size"}`, the response headers of the download. The scripted server in
   `e2e/lib/fakeserver.mjs` (WEB) implements the same contract as the real router (SWIFT).
3. **Reason strings** of T4.3 and the capability names of T3.
4. **The client file list.** The new module is named `Web/transfer.js` and nothing else is added.
   `Sources/KeyholeHost/Generated/WebAssets.generated.swift` is produced only by
   `scripts/gen-web-assets.sh`; WEB runs the script as its last step (the one file under `Sources/`
   WEB changes, and never by hand); SWIFT does not edit it. Until that step the "embedded client
   matches `Web/`" test may fail on a tree that holds only one side's work.
5. **Limits the client needs** come from `hello.limits.maxTransfer`; the client hard-codes only 16
   files per gesture, 32 MiB for a clipboard image, 300 s offer lifetime and the 10 s wait for a
   `paste` answer.

Client strings (keys in `STRINGS`, English and Chinese): `clip_copied`, `clip_copy`,
`clip_copy_image`, `clip_save`, `clip_files`, `clip_skipped`, `clip_expired`, one per note reason
of T4.3, `up_sending`, `up_cancel`, `up_done`, `up_failed`, `up_too_large`, `up_empty`,
`up_too_many`, `up_dir`, `up_off`, `up_not_controller`, `up_no_answer`, one per `paste.why` that
has no text yet (`bad_upload`, `bad_image`, `paste_busy`).

## T13. Embedding hosts (Windows client)

A native client that shows the Keyhole page in a WebView (the Windows client in
`platform/windows/`, Tao and Wry over WebView2) is the browser for this feature. This section says
what such a host must let through for transfer to work, and what the page does when it does not.
Nothing here changes the server or the wire; the page is the same one a browser loads.

Evidence levels as in T2: **M** measured, **S** read in source or documentation, **U** not measured.
The browser measurements use headless Chrome against the real server. T13.6 records the separate
Windows WebView2 measurements against a loopback test server.

### T13.1 Requests the page makes

Every request of this feature goes to the page's own origin (scheme, host and port of the page),
with the session cookie. `<origin>` below is that origin; the host compares it the way its own
same-origin check does.

| Request | Made by | What the host does with it |
|---|---|---|
| `POST <origin>/transfer/put?kind=file\|image&name=<percent-encoded>` | `XMLHttpRequest`, body the file's bytes, `Content-Type: application/octet-stream`, up to `hello.limits.maxTransfer` (at most 900 MiB) | Lets it through unchanged. A resource filter must neither answer it nor read, buffer or rewrite the body *(U: WebView2's `WebResourceRequested` with a `*` filter, as the Windows client has, was not measured with large request bodies)* |
| `GET <origin>/transfer/get/<tok>` for an image offer | `fetch` (`credentials: 'same-origin'`); the bytes go to the clipboard, not to a file | Lets it through; it is not a download |
| `GET <origin>/transfer/get/<tok>` for a file, or an image when the page has no `ClipboardItem` | click on `<a href="/transfer/get/<tok>" download="<name>">` | A download (T13.2) |
| `blob:<origin>/<uuid>` | click on **Save** of an image the page already fetched, `<a download="image.png">` on an object URL | A download (T13.2) |

### T13.2 Downloads

The page uses two kinds of download URL:

- `<origin>/transfer/get/` followed by 43 characters of `[A-Za-z0-9_-]`, with no query and no
  fragment;
- `blob:<origin>/` followed by anything (object URLs the page made itself).

The Windows client binds the download to a user click on the active offer and a destination
selected in the native save dialog (T13.6). Other downloads are cancelled.

What arrives (T4.1): `200` with `Content-Type: application/octet-stream` (files) or `image/png`
(images), `Content-Length`, `Content-Disposition: attachment; filename="<ASCII fallback>";
filename*=UTF-8''<percent-encoded name>`, `X-Content-Type-Options: nosniff`. The name has been
sanitised by the server (T7.2: no `/`, `\`, `:` or control characters, no leading dot, at most 255
bytes); a `blob:` download is named `image.png` by the page. A host that chooses the path itself
must still take only the last component of the suggested name and must not open or run the file.
A third download while two are running is answered `429` `busy` and its token stays valid
(Deviations, Server): the host sees a failed download; the page marks the link used on its click
but keeps it clickable (Deviations, Review fixes), so a second click a moment later downloads the
file.

**Timing.** The server consumes a token when the response starts (T4.1). WebView2 raises
`DownloadStarting` once the download exists, with a proposed file name. Cancelling at that point
can consume the token. The Windows client opens Save As *before* starting the GET; cancelling
there leaves the token unused (**M**, T13.6). The page gets no event for a cancelled download (the DOM
has none), which is why it marks a single-use link used after its click and shows `clip_used` ("Each
link works once. If no file was saved, copy it again on the Mac."). Copying again on the Mac makes a
new offer. **M** for the same order of events in headless Chrome (cancel at the DevTools
`downloadWillBegin` event): the token was used, nothing was saved, the page stayed.

The page starts a download only from a click on one of its links, one per click. *(U: whether
WebView2 asks the host for `MultipleAutomaticDownloads` when two links are clicked in a row; a
host that denies that permission would then refuse the second download.)*

### T13.3 Permissions

The page requests no permission through the Permissions API, and the server's
`Permissions-Policy: camera=(), microphone=(), geolocation=()` is unchanged. For this feature:

| Use | API | Needs from the host |
|---|---|---|
| Copy an offered text | `navigator.clipboard.writeText` when the offer arrives (no click); on failure, from the **Copy** button (a click), then `document.execCommand('copy')` on an off-screen `textarea` in the same click | Clipboard **write** for `<origin>`. WebView2 has no permission kind for clipboard writes, only `ClipboardRead` **(S)**, so a host that denies every permission request does not refuse them; whether WebView2 lets `writeText` run without a click is **U** |
| Copy an offered image | `navigator.clipboard.write([new ClipboardItem({'image/png': blob})])`, same order | As above |
| Paste files and images into the target | the DOM `paste` event of Ctrl+V (`clipboardData.files`) | Nothing: a paste event needs no permission. Ctrl+V must reach the page; Wry's `with_browser_accelerator_keys(false)` leaves the editing keys (copy, cut, paste) enabled **(S)**. Files copied in Explorer appearing in `clipboardData.files` is **U** in WebView2 |
| Read the clipboard | never: the page does not call `navigator.clipboard.read` or `readText` | Keep denying `ClipboardRead`; nothing is lost |

If a host grants anything, it grants it only to `<origin>`. Wry's permission handler is given the
kind but not the requesting origin **(S)**; a Wry host that grants must therefore keep the WebView
on the one origin, as the Windows client's navigation checks do.

### T13.4 Drag and drop

A drop is an upload only when the DOM `drop` event reaches the page with `Files` in
`dataTransfer.types` and lands on the stage (`#viewport`); the page `preventDefault`s every file
drag on the whole document, so a drop elsewhere neither uploads nor navigates. The host must let
external file drops reach the page as DOM events. In WebView2 that is the default
(`AllowExternalDrop` is true) **(S)**. In Wry, setting `with_drag_drop_handler` makes Wry call
`SetAllowExternalDrop(false)` and take drops natively, so the page never sees one **(S: Wry 0.57,
`src/webview2/mod.rs`)**: a host that wants native drops for its own purposes loses upload by drop
(paste still works). Folders are counted and refused by the page, not sent.

### T13.5 When the host refuses

The page degrades; it never reloads, navigates away or closes its WebSocket because of a refusal.
**M** in headless Chrome for the first four rows (clipboard writes refused by a stub, downloads
cancelled at their start), with no CSP violation and the WebSocket open throughout.

| Refused | What the page does |
|---|---|
| Clipboard write of a text | A card "Text was copied on the Mac." with **Copy**; the click retries `writeText`, then the copy command. If both fail: toast `clip_failed`, the card stays until it is closed or 300 s pass |
| Clipboard write of an image | A card with **Copy image** (retries with the kept bytes) and **Save** (`blob:` download) |
| The `blob:` download | Nothing visible; the card and both controls stay |
| A `/transfer/get/` download | The link is marked used after the click and `clip_used` is shown; a second click gets `404` (a failed download, no navigation); the other links of the offer still work |
| File drops not delivered as DOM events | No upload by drop; Ctrl+V of files still uploads |
| `POST /transfer/put` blocked by the host | Toast `up_failed` with the count sent; nothing is pasted, the server prunes what arrived (T7) |

### T13.6 The Windows client today

The Windows client uses the page's existing upload and clipboard code. File and image offer
links open a native **Save As** dialog on a trusted click in the active controller's offer
card. Confirming the dialog lets WebView2 download that offer to the selected path using
the current session. The host checks the origin, document, offer and content type again
before accepting the download. Cancelling the dialog leaves an unused file token available.
For an image already fetched into a PNG blob, Save uses the cached bytes.

**M (Windows)**: the release EXE and a loopback fixture exchanged a dropped test file and a
pasted PNG via DOM input, checked upload bytes and the paste acknowledgement, and refused a
viewer upload. Clicking a file offer, cancelling, and clicking again saved the original bytes.
Saving a cached PNG reproduced the image without a second GET. A token GET refused with
`429` could be retried immediately by clicking the same card, with one successful save.
Withdrawing control while the dialog was open prevented both the GET and the file write.
Ordinary downloads, cross-origin
downloads and disabled capabilities were also checked. Clipboard copy retries use a synthetic
clipboard sink. Physical Explorer drag, system clipboard interoperability and a transfer into
a real Mac application are separate checks. See [the Windows regression](../platform/windows/tools/verify/transfer.py).

## Deviations

### Browser client (`Web/`, client tests)

Nothing on the wire differs from T4. The entries below are additions and choices of the client where
this file was silent or left a point open.

| Section | What was done | Why |
|---|---|---|
| T5.5 *(unverified)* | Resolved: **Save** on an object URL of the fetched image works under the unchanged CSP. Measured in headless Chrome 158 (`e2e/client-transfer-browser.test.mjs`): the download completes with the right bytes, no `securitypolicyviolation` event, the WebSocket stays open. Not measured in Firefox or Safari | The spec asked for the measurement |
| T5.5 text | The **Copy** click calls `writeText`, and falls back to the off-screen field and `document.execCommand('copy')` both when the API is absent and when the call is rejected again (the spec names only "unavailable"). When neither works the card stays and a toast (`clip_failed`) says so | A browser that rejects inside a click would otherwise leave the user without any way to copy |
| T5.5 image | An image offer whose announced `size` exceeds 32 MiB is not fetched; it gets the **Save** link on the token, like a browser without `ClipboardItem`. A fetch that does not answer `200` `image/png` ends the offer with `clip_expired` | Keeps the client's memory bound even if a server announces more than T4.4 allows |
| T5.5 end of an offer | The offer's card is also removed when the page stops being the controller or a later `hello` lacks `caps.clipOut` | T5.4: the tokens die with the control, so the links would only answer `404` |
| T6.1 "does not control" | Two cases: not the controller -> `up_not_controller`; controller whose input is not forwarded right now (paused, locked: the state that also disables keys) -> `up_input_off`. In both nothing is sent and the drop overlay is not shown | A paste could not be delivered anyway; uploading first would waste the transfer |
| T6.1 sending | A gesture that arrives while another is being sent is queued and gets its own `paste`. The client keeps 1.1 s between two `paste` messages. After the last upload the progress card shows `up_pasting` without **Cancel** until the answer | The server accepts one upload batch per `paste` and one `paste` per second |
| T6.1 failure toast | `up_failed` is followed by a reason for the error codes `too_large`, `quota`, `not_controller`, `view_only`, `busy` | The counts alone do not tell the user what to change |
| T6.1 drop | A drop overlay (`#drop-overlay` in `index.html`, text `up_drop`) is shown while files are dragged over the page and the page could upload. `dropEffect` is `copy` over the stage and `none` elsewhere | Makes the drop target visible; not specified |
| T6.1 names | A file without a name is sent as `upload`; a name that cannot be percent-encoded (lone surrogate) likewise | `name` is required for `kind=file` |
| T12 strings | Keys beyond the list: `clip_text`, `clip_image`, `clip_failed`, `up_drop`, `up_pasting`, `up_input_off`, `up_err_too_large`, `up_err_quota`, `btn.close`, and `note.clip_rate` (the text for `note` kind `clip`, reason `rate`; the existing `note.rate` speaks of dropped input). Note reasons and `paste.why` values use the existing `note.<reason>` keys | Texts the cards and the cases above need |
| T11.3 scripted server | `e2e/lib/fakeserver.mjs` has no sessions: it performs the Origin, `Content-Length`, query, size and PNG-signature checks of `POST /transfer/put` and all checks of `GET /transfer/get/` except the cookie; `401`, `not_controller`, `view_only`, `429`, `507` and `408` are scripted by the test (`transfer.refuse`) | It stands in for the HTTP contract, not for the session layer |

### Server (`Sources/`, `Tests/`)

Nothing on the wire differs from T4.5, and the HTTP contract of T4.1 is as written except for the
rows marked *contract* below. The other entries are choices where this file was silent, or places
where the implementation is stricter than the text.

| Section | What was done | Why |
|---|---|---|
| T4.1 `Content-Length` *(contract)* | A `Content-Length` of more than 9 digits is refused by the HTTP parser with a plain `413` before the route sees the request, so before the session check; the body is not JSON | The parser's existing digit bound; 900 MiB (the largest `--transfer-max-mb`) has 9 digits, so no acceptable upload is affected |
| T4.1 downloads *(contract)* | A third concurrent download is answered `429` `{"error":"busy"}` with `Retry-After: 2`, and its token is **not** consumed | The table names the limit but no answer; consuming the token would lose the file for the user |
| T4.1 upload failures *(contract)* | A write error while the body arrives answers `507` `quota` (the disk is the only realistic cause). A session that ends during the upload makes the next write fail and the connection closes without an answer; if it ends after the last byte the answer is `401` `no_session` | Not specified |
| T4.1 reservation | Creating the upload directory and the `.part` file, and the `statfs` for free space, run on the `net` queue when the request is accepted; only body bytes go to the upload's I/O queue | The decision must be made before a body byte is read, and is synchronous in the router; three metadata calls per upload |
| T4.1 error drain | After an error answer the connection lingers with the existing rule of every refused request (2 s or 1 MiB, whichever comes first), not 1 s | One mechanism for all refusals; the item is "best effort" |
| T5.3 files | A symbolic link in the last path component is reported as *refused* (`clip_refused` when nothing else is offerable); a FIFO or directory as *unsupported*. A read of the pasteboard that outlives its watchdog keeps the lock until it returns, and no other read starts meanwhile | Classification detail the text leaves open |
| T5.3 path rule, `--test-pasteboard` | With `--test-pasteboard`, files below `<state>/test-clip/` are exempt from the rule that nothing inside the state directory is offered | T10.2 puts the test files there; without the exemption `do=file` could never be offered. The exemption does not exist without the hidden test option |
| T6.2 job age | A paste job that is older than 5 s when its turn comes is answered `input_overflow` | The reason is not named in T6.2; this is the reason the same condition produces for other input |
| T6.2 flushed jobs | A paste still queued when input is flushed is answered at the flush: `locked` (host locked), `not_controller` (control moved, controller gone, session ended), `view_only` (released, silent controller, shutdown) | "Always answered with exactly one message" needs an answer for jobs that never run |
| T6.3 `bad_image` | The PNG is decoded **before** anything is written; a picture that cannot be decoded leaves the pasteboard untouched (no write and no write-back) | Same observable result with two fewer `changeCount` steps |
| T6.3 restore on control move | Runs on a work queue right after the change (it may wait up to 2 s for the pasteboard lock), not inside the Hub's handler; at shutdown it runs synchronously | The `net` queue must not block on the lock |
| T7.1 pasted uploads | "Pasted" is recorded as an extended attribute (`dev.keyhole.pasted`) on the upload's directory, so that the prune at start can keep uploads pasted less than 24 h ago; after a restart they belong to no session, cannot be pasted again, are evictable for the quota at once and go with the 24 h rule (by directory mtime) | T7.1 keeps pasted uploads up to 24 h; without a mark on disk a restart would have to delete or keep all |
| T7.2 step 4 | "Trim, strip leading dots, trim" is repeated until the name starts with neither white space nor a dot (`. .x` becomes `x`, not `.x`) | One pass can leave a hidden name; all vectors of T7.2 are unchanged |
| T9 `transfer upload` | The failure codes in the log line are `disconnected`, `timeout`, `quota`, `no_session`, `bad_request` | The line needs a word for a connection that went away |
| T10.1 fixture | Also: stdin commands `copy` and `paste` (the two menu actions without an input event), `clip` in the state reply, the `Copy` button under `controls.copy`, `bytes` in `clipImage` and `wrote` in `clipWrite`. For a path that cannot be read, `paste` reports `size: -1` and an empty hash. The fixture's own directory/link names are `fixture-folder` and `fixture-link.txt` | Lets a test drive the fixture without posting events; the rest is detail |
| T10.2 hooks | `POST /api/test/pasteboard` accepts `do`, `access` and `local-idle` together in one request. `GET /api/test/pasteboard` omits `image` and `text` when the pasteboard has none | Convenience; absent members instead of `null` |
| T11.1 | Tier-1 tests use an in-memory pasteboard for the watcher, router and Hub cases and a uniquely named real pasteboard (`dev.keyhole.test.<uuid>`, released at the end) only for the swap cases. Added beyond the plan: uploads and downloads over the real listener on a random loopback port (`TransferLiveTests`) | No test touches the general pasteboard |
| T12 ownership | Not done by the server implementer in this pass (the task was limited to `Sources/**` and `Tests/**`): `e2e/transfer.test.mjs`, `e2e/transfer-input.test.mjs`, the additions to `e2e/lib/server.mjs` and `e2e/lib/fixture.mjs`, `scripts/test-input.sh`, and the option paragraphs in `README.md` and `README.zh-CN.md` (the existing `e2e/scripts.test.mjs` requires every `--allow-*` option to be explained in both) | Left for integration |

### Integration

| Section | What was done | Why |
|---|---|---|
| T4.1 `name` | A `name` whose decoded bytes contain NUL (`%00`) is `400` `bad_request`; other control characters are accepted and removed by sanitising (T7.2). The text says "valid percent-encoded UTF-8", which NUL is | A NUL byte has no legitimate source (no file system allows it in a name) and is a classic truncation vector; browsers never produce it, so the client is unaffected |
| T4.1, T7.2 | Fixed while integrating: the strict UTF-8 decoder (`String(validatingUTF8Bytes:)`) rejected valid input that starts with U+FEFF, because `String(bytes:encoding:)` drops a leading byte order mark. A name such as `%EF%BB%BF...` was refused; a WebSocket text message starting with U+FEFF was closed with 1007. Both are accepted now | A bug, found by the hostile-name cases of `e2e/transfer.test.mjs` |
| T12 vectors | Both sides now read the block of T4.5 from this file (`TransferWireTests.testTheVectorsAreTheSpecificationsBlock`, `e2e/proto.test.mjs`): the Swift encoders must produce the `S->C` lines exactly and parse the `C->S` lines; `Web/proto.js` must produce the `C->S` lines exactly and accept the `S->C` lines | Makes the shared artifact a file instead of two copies |
| T11.3 | Added `e2e/transfer-browser.test.mjs`: the real page in headless Chrome against the real server (paste of a file and of a PNG, a text, image and files offer with downloads). The client and the router had each been tested only against a stand-in for the other | Contract check between the two implementations |
| T11.4 part 1 | After the (recorded, not delivered) click on the fixture's **Copy** button, the fixture's own copy is run through its standard input (`copy`), in place of `pasteboard?do=...`, so that the offer logic sees the fixture's real content in every mode | The click is not delivered in the dry part; this keeps the content identical to part 2 |
| T11.4 part 2 | Cmd+C is exercised for the modes `text`, `image`, `file` and `files`; `concealed` and `unreadable` through the **Copy** button only. Both parts compare the general pasteboard's change count before and after and report a difference as a diagnostic, not a failure (a person copying at the Mac would also change it) | The chord and the button reach the same action; the change count is the only alert-free evidence that the general pasteboard was not written |
| T12 ownership | The files left open by the server pass (`e2e/transfer.test.mjs`, `e2e/transfer-input.test.mjs`, the additions to `e2e/lib/server.mjs` and `e2e/lib/fixture.mjs`, `scripts/test-input.sh`, the README paragraphs) were written at integration | See the server table |
| T11.4 run | Part 2 ran on the development host with a development build signed by the local signing identity (which holds the Screen Recording, Accessibility and event-posting grants) and started through a wrapper that makes it responsible for itself. Not run: the installed app under launchd | The grants belong to the signing identity |
| T5.5 files, T12 strings | A used single-use link (a file, or an image's **Save** on its token) adds the note `clip_used` to its card: "Each link works once. If no file was saved, copy it again on the Mac." (new string key, English and Chinese; card option `usedNote` in `Web/ui.js`) | A browser that refuses the download, or an embedding host that cancels it (T13), uses the token without saving anything, and the page cannot tell; the note gives the way out in both cases |
| T13 | At transfer integration, the final test of `e2e/transfer-browser.test.mjs` exercised clipboard refusal and cancelled downloads in headless Chrome against the real server | The Windows host at that revision cancelled every download. T13.6 documents the later Windows adaptation and WebView2 measurements. |

### Review fixes

Changes made after review of the integrated feature. Where they differ from the sections above,
this table is what the implementation does.

| Section | What was done | Why |
|---|---|---|
| T6.3, T8 image conversion | The decoded size of a picture (width x height x 4 x bytes per component) is read from its header with `CGImageSourceCopyPropertiesAtIndex` before anything is decoded. A pasted PNG of at most 32 MiB decoded (`WireLimits.maxImageConvertBytes`, about 8.4 megapixels at 8 bits) is written as PNG and TIFF as T2.3 says; up to 256 MiB decoded (`maxPasteImageDecodedBytes`, about 67 megapixels) it is written as **PNG only**, and the system offers the TIFF form to readers (W3, W4: measured for a PNG-only item, also through the Carbon Pasteboard Manager that Qt uses); beyond that, or without readable dimensions, `bad_image`. Clipboard-out converts a TIFF only up to the same 32 MiB decoded; beyond it `clip_too_large`. Peak memory of a conversion is about twice the bound (the bitmap and the uncompressed TIFF or the PNG) | A PNG of a few MB under the 32 MiB upload limit can declare a bitmap of many GiB, and the conversion ran on the input queue with the pasteboard lock held. A plain 32 MiB refusal would have refused every 5K or 6K screenshot; writing PNG only above it keeps those working without Keyhole decoding them. A PNG-only paste is checked by its header only: a picture whose body is corrupt is no longer refused with `bad_image` but pasted, and the reader fails on it |
| T5.2 condition 3 | The local idle time of clipboard-out comes from `LocalIdle`: the live poster is wrapped (`IdleTrackingPoster`) so that the system's HID idle counter is sampled right before each of Keyhole's own posts and warps, and when the counter shows no input since Keyhole's last post the idle period established before it continues (the rule `TakeoverBackend` already used for itself). Before, the raw counter was read, so a takeover click on the target's Copy button could reset it and the change was dropped as `local_input` | Whether Keyhole's own HID posts (or pid-routed posts, or cursor warps) reset the counter is unverified; the rule is correct either way. Not covered by tier 3 (`--test-hooks` overrides the idle time); unit-tested with a scripted counter |
| T6.3 restore on control move | The restore queued at a control change runs only if no paste wrote the pasteboard after the change (`PasteboardSwap.generation`). A paste of the next controller that got the lock first keeps the owner's saved content and restores it itself after its own Cmd+V | Otherwise the queued restore could put the owner's clipboard back between that paste's write and its Cmd+V, and the target would receive the owner's clipboard |
| T5.1 input unavailable | When the Mac session leaves `ok` or the input sink leaves `on` (paused on the Mac, permission lost), the watcher disarms and the current offer's unused tokens die. Downloads already running finish (T5.4) | T5.1 required it; only control changes, session ends and shutdown did it |
| T5.3 blocked opens | The count of abandoned opens is raised before the attempt is marked abandoned, and lowered again if the open returned in time after all | An open that returned between the two steps left the count raised for good; after two such races every file was unreadable until restart |
| T4.4 stall | The tests of the 30 s no-byte rule (`TransferLiveTests`, `e2e/transfer.test.mjs`) use the largest upload their server accepts, so that its absolute deadline is far from the 31 s the clock advances | Both tests were also satisfied by the absolute deadline; removing the stall rule left them green |
| T6.1 names | A file name longer than 255 UTF-8 bytes is shortened by the page before it is sent, the way T7.2 step 5 does (the part before an extension of at most 16 bytes, on a code point boundary; `fitName` in `Web/transfer.js`) | The server refuses a longer `name` with `400`; APFS and NTFS allow longer names (90 CJK characters plus `.pdf` is 274 bytes), and the whole gesture failed without a reason |
| T5.5 image, T13 | An image fetch answered `429` `busy` (two downloads running, the token untouched) is tried again after `Retry-After` (1 to 10 s, default 2), at most 3 times; if it stays busy the card offers **Save** on the still valid token instead of `clip_expired` | The token is valid; dropping the offer lost the image |
| T5.5 files, T13 | A single-use link is marked used after its click (class `used`, `clip_used` note) but keeps its `href` and stays clickable. A second click of a used token gets `404`, which the browser shows as a failed download; the page does not navigate (measured in headless Chrome) | A download refused with `429` `busy` left its token valid, and the page cannot see the status of an `<a download>`; a disabled link made that file unreachable |
| T12 client | The upload progress bar is named by the card text (`aria-labelledby`) | A `progressbar` needs an accessible name; the card is `aria-live="off"` while it shows progress |
