# Keyhole

**One Mac app, in a browser tab.** Keyhole streams the windows of **one** macOS application to a
plain web browser and sends the remote user's pointer, wheel, keys and text to that application
only. One HTTP port (HTTP + WebSocket), nothing to install on the viewing side. MIT licensed,
Swift, zero third-party dependencies.

[简体中文](README.zh-CN.md)

The [Rust Windows client](platform/windows/README.md) opens multiple Keyhole applications in independent windows, with optional saved credentials and per-app desktop shortcuts.

> **Status: 0.1, early.** Viewing and background input both work on the author's Mac: against the
> project's own test app (automated), and in a short manual run against the native WeChat 4.x
> window (tab clicks, wheel, keys, Chinese text into the search field, with the real cursor and the
> front application left alone). One Mac, one macOS version, a handful of actions: read
> [Status](#status) before you plan around it.

![The Keyhole page in a browser, showing the project's own test app](docs/images/fixture-in-browser.png)

*The page in headless Chrome, streaming `KeyholeFixture`, the test app in this repository.*

## What it is for

You have a Mac at home with your real desktop apps on it: the native WeChat with its full history
and your own signed-in session, the Claude desktop app, anything else. You sit at a work PC and
want to use one of them.

With Keyhole the app keeps running on the Mac and the PC only shows it, in a browser tab:

| On the viewing PC | On your Mac |
|---|---|
| No software is installed; a browser tab is the whole client | The app is the real native app, not a copy in a container |
| No account sign-in happens there: the app's credentials and session never leave the Mac | No second device login, so the session on the Mac is not replaced or signed out |
| No message store, chat database or file of the app is written there (unless you turn on file transfer, [below](#what-stays-on-the-viewing-computer-and-what-does-not)) | History, files and settings stay where they already are |
| Close the tab and what remains is listed [below](#what-stays-on-the-viewing-computer-and-what-does-not) | Only that app's windows are streamed, and only that app receives input |

### What stays on the viewing computer, and what does not

Stated exactly, because this is easy to oversell:

- **Nothing is installed.** The client is the page the server sends.
- **No account credentials and no app data reach the PC.** It receives pictures of the app's
  windows and sends pointer, key and text events. The app's login, its database and its files stay
  on the Mac.
- **File transfer is off unless you turn it on.** `--allow-upload` and `--allow-clipboard-out` are
  off by default. Turned on, they let clipboard content and files move between the two machines:
  files and pictures pasted or dropped on the page are stored on the Mac, and what the app copies
  right after the remote user's input (text, a picture, files) can be put on the PC's clipboard or
  saved there, where Keyhole has no say over it.
- **Pages are served with `Cache-Control: no-store`**, and the page uses no local storage, no
  IndexedDB and no service worker.
- **The session cookie is deleted when the browser closes.** A small non-secret device marker stays
  for up to 30 days (it only selects a sign-in rate limit); your browser may additionally offer to
  save the password and keeps history. Sign out, decline the password prompt and clear the site's
  data if you want those gone too.

And what Keyhole does **not** do:

- **It is not hidden from software on that PC.** Screen-capture, monitoring, endpoint-security or
  remote-support software there sees the picture in the tab and everything you type, including
  the Keyhole password. The browser itself, its extensions and its history see the address.
- **It is not hidden from the network.** The network operator sees a connection from the PC to
  your host: with HTTPS its content is encrypted, but the host name, the timing and the volume are
  visible, and a network that inspects TLS with its own certificate authority sees the content too.
- **It does not make anything allowed.** Use it only where you are permitted to: check the rules
  of the network and the computer you sit at, and the terms of the apps you reach.

## How it differs from remote desktop

A remote desktop hands over the whole Mac. Keyhole streams one app's windows and addresses input
to that app's process.

| | Keyhole | Full remote desktop (VNC, macOS Screen Sharing, RustDesk) | The app in a container (for example a Linux build streamed to the web) | Mac-to-Mac window sharing tools |
|---|---|---|---|---|
| What the viewer sees | the windows of one app, cropped to them | the whole desktop, every app and notification | that container's desktop | one window or app |
| What receives input | that app only (by design; see [Status](#status)) | everything, including Finder and Terminal | the container | varies by tool |
| Client | any browser tab | a native client, or a web client in some setups | a browser tab | a Mac app |
| Which app runs | your real native Mac app, with its existing session and history | the same | a second installation: another device login, its own (empty) history; where an account allows one desktop session, the one on your Mac is replaced | your real app |
| Ports | one HTTP port behind your own TLS proxy | product-specific ports or a relay service | one HTTP port | varies |

This table compares categories from their public documentation; nothing in it was benchmarked, and
individual products differ. Other projects that stream a single app or window exist; Keyhole does
not claim to be the first or the only one.

"One app" is a statement about **input routing**, not about what that app can do:

> If the target app can run commands, browse the web or read files, the remote user can too; for
> such apps the password is equivalent to your macOS account.

Terminals, browsers, Finder, IDEs, agent apps (the Claude desktop app is one) and apps with an
embedded browser (WeChat's in-app browser and mini-programs) are such apps. `serve` refuses the
ones on its built-in list, and every Chromium-based app, unless you pass
`--i-understand-full-access`; the list is a convenience, not a boundary.

## Architecture

```mermaid
flowchart LR
  subgraph PC["Viewing computer: a browser tab"]
    page["Page served by Keyhole<br/>canvas, WebCodecs or JPEG<br/>pointer, keys, IME text"]
  end
  subgraph MAC["Your Mac"]
    proxy["TLS reverse proxy<br/>(Caddy, optional)"]
    subgraph KH["keyhole serve, 127.0.0.1:8787"]
      net["HTTP + WebSocket server<br/>password, session, Host and Origin rules"]
      hub["Hub<br/>one controller, viewers"]
      cap["Capture<br/>ScreenCaptureKit, filtered to one app"]
      enc["Encode<br/>H.264 (VideoToolbox) or JPEG"]
      inp["Input router<br/>window admission, chord policy,<br/>file-panel guard"]
    end
    app["The target app<br/>(its windows only)"]
    rest["Everything else on the Mac"]
  end
  page -- "HTTPS + WSS" --> proxy
  proxy -- "HTTP + WS, loopback" --> net
  net <--> hub
  app -- "window pixels" --> cap --> enc --> hub
  hub -- "input messages" --> inp
  inp -- "events addressed to the app's pid" --> app
  inp -. "never addressed" .-> rest
```

The server is hand-written on Network.framework; the client is 14 dependency-free files embedded in
the binary. The wire protocol is in [docs/protocol.md](docs/protocol.md), the design in
[docs/design.md](docs/design.md).

## Status

Version 0.1.0. One development host: a Mac mini (Apple silicon), macOS 27, one display, Swift 6.4,
Node 26, headless Chrome. Screen Recording, Accessibility and event posting are granted to the signed app there.

| Verified by automated tests on the author's host | Implemented, not yet verified | Not implemented |
|---|---|---|
| HTTP/WebSocket server: strict parser, deadlines, connection limits | Input delivery beyond what the first column lists: drags, takeover hover, context menus, long text, held keys under load | Audio |
| Sign-in, PBKDF2 password store, sessions, limiter lanes, device marker, `unlock-logins` | The file-panel guard's Accessibility calls, and with them window classification on a real app | Drag out of the stream; directories and more than 16 files at once |
| Host allowlist (`421`), Origin rule, CSP and `no-store` on every response | Takeover mode (`--allow-takeover`) against the real system | Continuous clipboard sync; rich text and HTML on the clipboard |
| Request classes (proxied HTTPS, loopback, plain HTTP) behind the in-repo test proxy | Real target apps other than the one manual WeChat run below: Claude desktop and other Chromium/Electron apps are untried | Background hover; drag in Chromium-based and Qt apps |
| Capture of one app's windows with ScreenCaptureKit, against the test app | Signing identity, `install.sh`, the LaunchAgent, the permission prompts of `setup`, grants surviving a rebuild | Status-bar item, "Pause input" menu, setup window |
| H.264 and JPEG to a Node client and to headless Chrome, with pixel checks | Screen lock, display sleep, fast user switching (fail-closed code, never run against a real lock) | Power assertion, `--wake-display-on-connect` |
| Geometry changes, idle stream sends nothing, full-display overlay masking | A second display; a target with helper processes | Pasteboard text fallback (`--allow-pasteboard-text`) |
| Rate adaptation through a throttled test proxy (1 Mbit/s, 100 ms) | Firefox, Safari, any browser on Windows or Linux, a real IME | Second input layer for apps that ignore background events |
| Browser client in headless Chrome: pointer, wheel, keyboard and IME capture, both codecs | Caddy, real TLS, a VPN path | Multi-display, other Spaces, native full screen |
| Input **rules** with a recorder in place of the system call: key and chord policy, window admission, queue, releases | `--bind-all` and LAN binding | Background cursor shapes, touch input, multi-line text |
| Debug and release builds; `swift test`; `node --test e2e/` | | In-process TLS |
| File upload and paste, clipboard out (`--allow-upload`, `--allow-clipboard-out`): against the test app, with real events, on a private named clipboard | File transfer with real target apps (Finder, TextEdit, Qt apps, files inside another app's container, consent prompts for protected folders); pictures over about 8 megapixels pasted into a real app; clipboard writes in Firefox and Safari; uploads and downloads through Caddy or another real proxy; the Windows system clipboard and physical Explorer drag-and-drop; the installed app's clipboard privacy setting | |

Also verified on that host, with real events (tier 3, `scripts/test-input.sh` part 2, 19 tests, and
`keyhole selftest --input`): click, double click, right click, wheel, keys, an allowed chord,
ASCII/Chinese/emoji text and the file-panel block reach `KeyholeFixture` on the background path,
from a Node client and from headless Chrome; the real cursor did not move and the system front
application did not change. The application that receives a background click does consider itself
active afterwards (`NSApp.isActive`), as the design predicted. The permission grants survived a
rebuild signed with the same local identity.

With the transfer options on, the same kind of run (tier 3, `e2e/transfer-input.test.mjs`) pasted
an uploaded file and an uploaded picture into `KeyholeFixture` through Keyhole's own Cmd+V, and
offered to the client what the fixture's Copy button and Cmd+C wrote. Those tests use a private
named clipboard shared by the server and the fixture, never the Mac's general clipboard, so how the
feature behaves with the real clipboard and real apps is not verified.

One manual run against a real app, the native WeChat 4.x for macOS (Qt): the window streamed to a
Firefox-engine browser; clicks on the sidebar tabs and the search field, wheel scrolling, Backspace
and Escape, and Chinese text typed in the page arrived on the background path, again without
moving the cursor or changing the front application. The message composer, sending, context menus,
file panels and mini programs were deliberately not touched. See
[docs/deviations.md](docs/deviations.md) for the details and for one unexplained observation.

Measurements from that one host (loopback, 1280x960 stream; single-host numbers, not guarantees):
an idle window sends 0 frames; H.264 with a small animation runs at about 28 fps and under
30 kbit/s; command-to-canvas latency in headless Chrome has a median of about 60 ms.

[docs/deviations.md](docs/deviations.md) begins with the full list of what is missing or different
from the design. [docs/testing.md](docs/testing.md) says how to run each tier and what each proves.

## Requirements

- The Mac: macOS 14 or later; a Swift 6 toolchain to build.
- The other side: a browser. H.264 needs WebCodecs and a secure context (HTTPS, or
  `http://localhost`); everywhere else Keyhole sends JPEG frames. Only headless Chrome has been
  tested.
- For the tests only: Node 22 or later; for the capture tests also `ffmpeg`/`ffprobe` and Chrome.

## Quick start

```sh
git clone <this repository> keyhole && cd keyhole
swift build -c release

.build/release/keyhole set-password            # typed twice, at least 12 characters;
                                               # --generate prints a random one
.build/release/keyhole list-apps               # running apps with windows, and their bundle ids
.build/release/keyhole serve --target <bundle id>
```

Open `http://127.0.0.1:8787/` on the same Mac and sign in. `--target` takes a bundle id, an app
name or `pid:N`.

Started like this, Keyhole borrows the permissions of the terminal that started it: Screen
Recording, and for input also Accessibility, must be granted to **that terminal**.
`keyhole doctor` reports what is missing and which program macOS holds responsible. Without
Accessibility the page shows the picture and says that input is off. Add `--view-only` if watching
is all you want.

Two processes started from the same executable path can disturb each other's capture (macOS
identifies a command-line capture client by its path); run one server per installed copy.

### Install as an app (own permissions, starts at login)

```sh
scripts/make-signing-identity.sh     # once: a self-signed identity in its own keychain
scripts/make-app.sh                  # build/Keyhole.app, signed
scripts/install.sh                   # ~/Applications/Keyhole.app and the LaunchAgent
```

`install.sh` prints the remaining steps: set the password, write
`~/Library/Application Support/Keyhole/config.json` (for example `{"target": "<bundle id>"}`), grant
the permissions, then load the agent. A server that cannot start under the agent writes the reason
to `~/Library/Logs/Keyhole/agent.log` and is not restarted; fix the cause and run
`launchctl kickstart -k gui/$(id -u)/dev.keyhole.app`. `scripts/uninstall.sh` removes the app, the
agent, the signing identity and the permission grants (`--purge` also removes passwords,
configuration and logs).

This path has only been run with `--dry-run`. Details:
[docs/permissions.md](docs/permissions.md).

## Reaching it from another machine

By default Keyhole listens on `127.0.0.1` only and has no TLS of its own. The supported way out is
a TLS reverse proxy on the same Mac (or a VPN that ends on it):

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

```sh
keyhole serve --target <bundle id> --behind-proxy --allowed-host keyhole.example.com
```

Every host name a browser uses must be on the allowlist (`--allowed-host`); anything else is
answered with `421`. The file is [packaging/Caddyfile.example](packaging/Caddyfile.example); the
reasons for each line and the rules for other proxies are in [docs/caddy.md](docs/caddy.md). Real
Caddy and real TLS have not been run by this project.

Binding a LAN address (`--bind 192.0.2.10`, or `--bind-all`) gives plain HTTP:

> Plain-HTTP access is readable and modifiable by anyone on that network path.

That path has its own password (`keyhole set-password --lan`), its own cookie, a permanent
"unencrypted connection" notice, and is view-only unless you pass `--lan-allow-input`.

## Permissions

| Permission (System Settings, Privacy & Security) | Needed for | Without it |
|---|---|---|
| Screen Recording | the picture | no stream; the page says so |
| Accessibility | recognising file dialogs, and sending input | the picture works, all input is off |
| Event posting (listed under Accessibility) | sending input | input is off |
| Paste from Other Apps (macOS 15.4 and later; only with a transfer option) | reading the clipboard for `--allow-clipboard-out`, and saving your clipboard before a remote paste | nothing copied is offered; after a remote paste your clipboard is cleared instead of restored |

1. Run `keyhole doctor`. It prints the state of each permission and the "responsible process".
2. From a terminal: grant Screen Recording (and Accessibility, for input) to the terminal app in
   System Settings, then start `serve` again. Those grants then belong to everything that terminal
   starts.
3. As an installed app: `open -n -W -a ~/Applications/Keyhole.app --args setup` asks for what is
   missing; restart the server after granting Screen Recording.
4. macOS shows an alert about programs that capture without the system window picker roughly
   every 30 days. A self-signed build cannot remove it; answer it on the Mac.

`serve` itself never shows a permission prompt, with one exception: with `--allow-clipboard-out`,
a file the app copies from a folder macOS protects (Downloads, Documents and the like) can make
macOS ask whether Keyhole may open it. Signing, and what the signing key is worth:
[docs/permissions.md](docs/permissions.md).

## Using the page

- Click the picture, then type. Text, including IME text, is sent when it is committed.
- On Windows and Linux, Ctrl stands for Command; the full table is in [docs/keys.md](docs/keys.md).
- Only one browser controls at a time; others watch. "Take control" moves it. The page is in English or Simplified
  Chinese, following the browser language.
- Copy and paste use the clipboard of the machine you sit at: your paste arrives as typed text,
  without line breaks. The Mac's own clipboard is not reachable unless the owner allowed it.
- Files and pictures (only when the server runs `--allow-upload`): paste them or drop them on the
  picture; they are uploaded to the Mac and pasted into the app there with a Cmd+V. With
  `--allow-clipboard-out`, what the app copies right after your input (text, a picture, files) is
  offered on the page: text and pictures go to your clipboard, files are links to save. Both
  directions are explained in [docs/transfer.md](docs/transfer.md). In the Windows client, click
  an offered file name or a PNG’s **Save** button to choose a local path in **Save As**. Windows
  verification and its limits are recorded in [T13.6](docs/transfer.md#t136-the-windows-client-today).

## Security model

Summary; the actor table is in [docs/threat-model.md](docs/threat-model.md), residual risks and
reporting in [SECURITY.md](SECURITY.md).

### Defaults

| Default | Meaning |
|---|---|
| Bind `127.0.0.1` | not reachable from the network until you add a proxy, a VPN or `--bind` |
| No password, no start | `serve` refuses to run without a main password; 12 characters minimum; stored as PBKDF2 (600,000 iterations), mode 0600 |
| Host allowlist, Origin rule | requests for any other host name get `421`; cross-site form posts and WebSocket opens are refused |
| Sign-in limits | 5 failures lock a client for 30 s, doubling; global and daily ceilings (200 failed attempts per day) |
| Sessions | in memory; 10 minutes idle, 12 hours absolute; at most 8; a password change ends all of them |
| Plain HTTP is view-only | and uses a separate password and cookie that open nothing on the HTTPS path |
| Full-access targets refused | terminals, browsers, Finder, IDEs, agent apps, Chromium-based apps need `--i-understand-full-access` |
| Right click, clipboard chords, Command/Option on clicks | off |
| File upload, clipboard out | off; each one is a risk flag when on (logged, listed at start and by `doctor`) |
| Key combinations | default deny; a short allowlist of editing chords; system shortcuts on a list no option opens |
| File dialogs, full-display overlays, unclassified windows | no pointer, only Escape; overlays are blacked out in the picture |
| Takeover of the real cursor | off |
| Logs | never contain passwords, cookies, typed text, key codes, coordinates or window titles; nor clipboard or file contents, file names, upload ids or download tokens |

### What it does not protect

- **The app is the boundary, not the Mac.** See the statement above. An app that opens links,
  runs scripts or shows a file dialog gives that to the remote user.
- **System shortcuts:** best-effort blocking of known default shortcuts. Shortcuts you customised
  are not known to Keyhole.
- **Confinement is by event addressing on the background path**: events are addressed to the
  target's process, and the pointer is accepted only on windows Keyhole has classified. **Under
  takeover it is best-effort**: the real cursor is moved, the check happens just before each
  event, and a window that appears in the few milliseconds between check and event can receive it.
- **The target can display other apps' content inside its own windows** (its own screenshot
  overlay, a screen-share picker, picture-in-picture). Only full-display overlays are hidden;
  smaller cases cannot be detected.
- **The remote user can tell whether someone is at the Mac** (the page says when the screen is
  locked or asleep, and takeover input is refused while you use the Mac), unless you pass
  `--hide-presence`.
- **"view" is a UI role, not a privilege boundary**, unless the server runs `--view-only`. Anyone
  who can sign in can take control.
- **Plain HTTP** (above).
- **The viewing computer and the network** see what the section
  [above](#what-stays-on-the-viewing-computer-and-what-does-not) says they see.
- **Background input uses undocumented macOS interfaces.** A system update can change their
  behaviour without notice; each one is optional and its absence switches the capability off.

### What each switch gives away

| Option | What the remote user gains, what you lose |
|---|---|
| `--i-understand-full-access` | lets you choose a target that amounts to your macOS account (terminal, browser, Finder, IDE, agent app) |
| `--bind <address>`, `--bind-all` | the plain-HTTP path exists; everything on it can be read and changed by the network |
| `--lan-allow-input` | input over plain HTTP: whoever is on that network path can also inject clicks and keys |
| `--allow-right-click` | right click, Control+click and Ctrl+Return: context menus, with whatever the app puts in them (Services, "Open With", "Show in Finder") |
| `--allow-pointer-mods` | Command and Option on clicks and wheel: Command+click opens links in other apps, Option+click has app-specific meanings |
| `--allow-paste` | Cmd+V: the remote user can paste, and so read, whatever your Mac's clipboard holds |
| `--allow-copy` | Cmd+C and Cmd+X: the remote user overwrites your Mac's clipboard; your next paste may insert text they chose |
| `--allow-clipboard-out` | what your Mac's clipboard receives within 3 s of remote input, while nobody uses the Mac's keyboard or pointer, is sent to the remote user: text, a picture, or files (any regular file the app can be made to copy and Keyhole can read, outside its own state and hidden folders; Keyhole reads with its own rights, not the app's). Content marked concealed or transient by password managers is never read; another program that writes the clipboard in that window is offered too. A copied file in a protected folder can raise a macOS prompt for Keyhole. Do not set it when the target is a file manager |
| `--allow-upload` | the remote user stores files and pictures on your Mac (private folder, quota, kept up to 24 h, quarantine attribute) and pastes them into the app; your clipboard is replaced for about 2 s during each paste, and a Cmd+V you type at the Mac in that time pastes their file |
| `--transfer-max-mb <n>`, `--transfer-quota-mb <n>` | the largest single file (default 100 MiB, at most 900) and the disk space for stored uploads (default 1024 MiB); refused unless one of the two transfer switches is on |
| `--allow-chord <chord>` | one more key combination reaches the app, with whatever it does there |
| `--allow-window-resize` | The active controller may match the target’s standard main window to the local viewer and restore its size. [Single-app controls](docs/single-app.md) |
| `--allow-takeover` | the controller can select Takeover mode to bring the app forward and send real pointer movement and hover while the Mac is idle. See the confinement limits above |
| `--unsafe-takeover-hid-keys` | takeover keys go through the system-wide event tap: if focus changes mid-typing, the keys land in another app |
| `--unsafe-no-panel-guard` | input without file-dialog detection: open and save panels become operable, which is file access |
| `--test-hooks`, `--test-password-from-env` | testing only; refused inside the app bundle and under launchd |

Two options are accepted and do nothing in this build (`serve` warns): `--allow-pasteboard-text`
and `--wake-display-on-connect`.

## Features and browsers

| | 0.1 |
|---|---|
| Video | H.264 (VideoToolbox, low latency) to WebCodecs on secure contexts; JPEG frames everywhere else; frames only when the picture changes |
| Windows | the app's on-screen windows on the current Space of one display, including its pop-ups and sheets |
| Input (implemented, unverified) | left click, double click, wheel, keys, allow-listed chords, Unicode and IME text; right click and clipboard chords with their options |
| Transfer (off by default) | files and pictures from the browser into the app (paste or drop, up to 16 at a time, 100 MiB each by default, a pasted picture up to 32 MiB); text, a picture or files the app copies, back to the browser. One gesture at a time, no folders, no resuming |
| Roles | one controller, up to 3 more viewers; `--view-only` for a server that never accepts input |
| Not in 0.1 | audio, dragging out of the stream, continuous clipboard sync, background cursor shapes, background hover, multi-display, other Spaces, native full screen, touch input, multi-line text, in-process TLS |
| Known app limits (from the design's sources, untested) | no right click on web content of Chromium-based apps and no drag in them; Qt apps (WeChat 4 is one) may not accept background input at all |

| Browser | State |
|---|---|
| Chrome (headless, on macOS) | tested: both codecs, input capture, sign-in, file transfer (with the clipboard API stubbed) |
| Chrome and Edge on Windows or Linux | expected to work; not run |
| Firefox | not run; the client has its event order in unit tests only |
| Safari | not run |
| Phones and tablets | no touch input in 0.1 |

## Roadmap

First, before anyone relies on input: run tier 3 on a Mac with the grants, the lock-screen check,
and the install path end to end. Then the missing parts of the 0.1 design (status item, power
assertion, second input layer, pasteboard fallback), wider browser and proxy testing, and later
audio, continuous clipboard sync, multi-display. In order, with reasons:
[docs/roadmap.md](docs/roadmap.md).

## FAQ

**Will it work with WeChat, or with the Claude desktop app?**
Unknown, and untested on purpose: the project's tests may only touch its own test app. Viewing
should work for any app with ordinary windows. For input, WeChat 4 is a Qt app and may ignore
background events; the Claude desktop app is Chromium-based and an agent app, so it needs
`--i-understand-full-access` and counts as access to your macOS account. Both are yours to try on
your own Mac.

**Does the app have to be in front on the Mac?**
Its windows have to be on screen: not minimised, not hidden, on the current Space. They can be
behind other windows. By default input is sent in the background, without moving the Mac's cursor
or activating the app.

**Can someone use the Mac at the same time?**
That is the intent of the background path. An app that opens a pop-up menu in the background can
take key focus from the window the local user is typing in.

**What happens when the Mac locks or the display sleeps?**
The stream is meant to stop and input to be refused until it is unlocked, without streaming the
lock screen. That code fails closed but has never been run against a real lock; check it once on
your Mac before relying on it. Keyhole does not keep the Mac awake in this build, so set the Mac's own sleep settings accordingly.

**Why is the picture JPEG and not H.264?**
The page is not in a secure context (plain HTTP on something other than `localhost`), or the
browser lacks WebCodecs. Put the TLS proxy in front.

**Can I copy text from the Mac app to the PC?**
Only when the server runs `--allow-clipboard-out`: then what the app copies right after your input
is offered on the page (text, a picture or files). There is no continuous clipboard sync;
`--allow-copy` alone only lets Cmd+C act on the Mac's own clipboard.

**Can I send a file from the PC to the Mac app?**
Only when the server runs `--allow-upload`: paste the file or drop it on the picture, and Keyhole
stores it on the Mac and pastes it into the app with a Cmd+V. Whether a given app accepts a pasted
file has been checked for the project's test app only.

**Is a password enough?**
It is the only credential, so make it long (`set-password --generate`), keep the default bind, and
prefer a VPN or a proxy that adds its own access control in front if the host name is public.

**Does anyone at the PC's company or network see that I use it?**
They can. See [what Keyhole does not do](#what-stays-on-the-viewing-computer-and-what-does-not).
It is a remote-access tool; use it only where remote access to your own machine is permitted.

**Why not just screen-share the Mac?**
Because that exposes the whole desktop and accepts input everywhere. Keyhole shows and drives one
app, with the limits listed under [What it does not protect](#what-it-does-not-protect).

## Documents

| | |
|---|---|
| [docs/design.md](docs/design.md) | the design, with the evidence level of every claim |
| [docs/deviations.md](docs/deviations.md) | where the code differs from it; starts with the current status |
| [docs/protocol.md](docs/protocol.md) | the wire protocol |
| [docs/threat-model.md](docs/threat-model.md), [SECURITY.md](SECURITY.md) | who can do what; reporting a vulnerability |
| [docs/permissions.md](docs/permissions.md) | macOS permissions, signing, the LaunchAgent |
| [docs/keys.md](docs/keys.md) | keys, chords and the Windows/Linux translation |
| [docs/transfer.md](docs/transfer.md) | file and clipboard transfer (`--allow-upload`, `--allow-clipboard-out`) |
| [docs/caddy.md](docs/caddy.md) | reverse proxy |
| [docs/testing.md](docs/testing.md) | the test tiers and what each one may touch |
| [docs/roadmap.md](docs/roadmap.md) | what is next |

## License

MIT, see [LICENSE](LICENSE).
