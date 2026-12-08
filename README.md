# Keyhole

Keyhole streams the windows of **one** macOS application to a plain web browser and sends the
remote user's pointer, wheel, keys and text to that application only. One HTTP port, HTTP and
WebSocket, nothing to install on the viewing side. MIT licensed, Swift, no third-party
dependencies.

```
 browser (any OS)  <---- HTTP + WebSocket, one port ---->  keyhole serve  ---->  one app's windows
   canvas, keyboard                                         capture, encode,       (ScreenCaptureKit,
   H.264 or JPEG                                            input routing           events addressed to its pid)
```

**Read this first.** Keyhole confines *input routing*, it is not a sandbox:

> If the target app can run commands, browse the web or read files, the remote user can too; for
> such apps the password is equivalent to your macOS account.

Terminals, browsers, Finder, IDEs, agent apps and apps with an embedded browser are such apps.
`serve` refuses the ones it knows about unless you pass `--i-understand-full-access`; the list is a
convenience, not a boundary. More under [What it does not protect](#what-it-does-not-protect).

## Status

Version 0.1. What has been run, and what has not, matters more than usual here:

| Part | State |
|---|---|
| HTTP/WebSocket server, sign-in, limiter, sessions | run by the unit tests and the Node tests |
| Capture and video (H.264 and JPEG) | run against the repository's own test app on one Mac (macOS 27, one display) |
| Browser client | run in headless Chrome only; no Firefox run, no Windows browser run, no real IME |
| **Input delivery to an application** | **never run.** It compiles and is tested up to the point where an event would leave the process. The development host had no Accessibility grant. `scripts/test-input.sh` is the test that decides it, on a Mac with the grants |
| Signed app, LaunchAgent, permission prompts | scripts and code exist; never run end to end |

`docs/deviations.md` begins with the list of what is missing or different from the design.
`docs/testing.md` says how to run each tier and what each one proves.

## Requirements

- macOS 14 or later on the Mac that runs the app you want to reach; Swift 6 toolchain to build.
- A browser on the other side. H.264 needs WebCodecs and a secure context (HTTPS, or
  `http://localhost`); everywhere else Keyhole sends JPEG frames.
- For the tests only: Node 22 or later, and for the capture tests `ffmpeg`/`ffprobe` and Chrome.

## Quick start (try it from the build directory)

```sh
swift build
.build/debug/keyhole set-password            # at least 12 characters; --generate prints one
.build/debug/keyhole list-apps               # bundle ids of the running apps
.build/debug/keyhole serve --target <bundle id>
```

Open `http://127.0.0.1:8787/` on the same Mac and sign in.

Started like this, Keyhole borrows the permissions of the terminal that started it: Screen
Recording, and for input also Accessibility, must be granted to **that terminal**. `keyhole doctor`
reports what is missing and which program macOS holds responsible. Without Accessibility the page
shows the picture and says that input is off.

## Install (own permissions, starts at login)

```sh
scripts/make-signing-identity.sh     # once: a self-signed identity in its own keychain
scripts/make-app.sh                  # build/Keyhole.app, signed
scripts/install.sh                   # ~/Applications/Keyhole.app and the LaunchAgent
```

`install.sh` prints the remaining steps: set the password, write
`~/Library/Application Support/Keyhole/config.json` (for example `{"target": "<bundle id>"}`), grant
the permissions with `open -n -W -a ~/Applications/Keyhole.app --args setup`, then load the agent.
The agent is loaded by the script itself only when a password and a `config.json` already exist.

A server that cannot start under the agent writes the reason to
`~/Library/Logs/Keyhole/agent.log` and is not restarted; fix the cause and run
`launchctl kickstart -k gui/$(id -u)/dev.keyhole.app`.

`scripts/uninstall.sh` removes the app, the agent, the signing identity and the permission grants
(`--purge` also removes passwords, configuration and logs). Signing and what the signing key is
worth: [SECURITY.md](SECURITY.md) and [docs/permissions.md](docs/permissions.md).

## Reaching it from another machine

By default Keyhole listens on `127.0.0.1` only. The supported way out is a TLS reverse proxy on the
same Mac (or a VPN that ends on it):

```sh
keyhole serve --target <bundle id> --behind-proxy --allowed-host keyhole.example.com
```

with [packaging/Caddyfile.example](packaging/Caddyfile.example); see [docs/caddy.md](docs/caddy.md).
Every host name a browser uses must be on the allowlist (`--allowed-host`); anything else is
answered with `421`.

Binding a LAN address (`--bind 192.0.2.10`, or `--bind-all`) gives plain HTTP:

> Plain-HTTP access is readable and modifiable by anyone on that network path.

That path has its own password (`keyhole set-password --lan`), its own cookie, a permanent
"unencrypted connection" notice, and is view-only unless you pass `--lan-allow-input`.

## Using the page

- Click the picture, then type. Text, including IME text, is sent when it is committed.
- On Windows and Linux, Ctrl stands for Command; the full table is in [docs/keys.md](docs/keys.md).
- Only one browser controls at a time; others watch. "Take control" moves it.
- Copy and paste use the clipboard of the machine you sit at: your paste arrives as typed text.
  The Mac's own clipboard is not reachable unless the owner allowed it (below).

## What it does not protect

- **The app is the boundary, not the Mac.** See the statement at the top. An app that opens links,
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
- **The remote user can tell whether someone is at the Mac** (input is refused while you use it,
  and the page says when the screen is locked or asleep), unless you pass `--hide-presence`.
- **"view" is a UI role, not a privilege boundary**, unless the server runs `--view-only`. Anyone
  who can sign in can take control.
- **Plain HTTP** (above).
- Software on the *viewing* computer sees the picture and everything typed, including the password.

What each switch gives away:

| Option | What the remote user gains, what you lose |
|---|---|
| `--i-understand-full-access` | lets you choose a target that amounts to your macOS account (terminal, browser, Finder, IDE, agent app) |
| `--bind <address>`, `--bind-all` | the plain-HTTP path exists; everything on it can be read and changed by the network |
| `--lan-allow-input` | input over plain HTTP: whoever is on that network path can also inject clicks and keys |
| `--allow-right-click` | right click, Control+click and Ctrl+Return: context menus, with whatever the app puts in them (Services, "Open With", "Show in Finder") |
| `--allow-pointer-mods` | Command and Option on clicks and wheel: Command+click opens links in other apps, Option+click has app-specific meanings |
| `--allow-paste` | Cmd+V: the remote user can paste, and so read, whatever your Mac's clipboard holds |
| `--allow-copy` | Cmd+C and Cmd+X: the remote user overwrites your Mac's clipboard; your next paste may insert text they chose |
| `--allow-chord <chord>` | one more key combination reaches the app, with whatever it does there |
| `--allow-takeover` | while the Mac is idle the remote user may move the real cursor and bring the app to the front; confinement is best-effort (above) |
| `--unsafe-takeover-hid-keys` | takeover keys go through the system-wide event tap: if focus changes mid-typing, the keys land in another app |
| `--unsafe-no-panel-guard` | input without file-dialog detection: open and save panels become operable, which is file access |
| `--test-hooks`, `--test-password-from-env` | testing only; refused inside the app bundle and under launchd |

Two options are accepted and do nothing in this build (`serve` warns): `--allow-pasteboard-text`
and `--wake-display-on-connect`.

## What stays behind on the viewing computer

Nothing is installed. Pages are sent with `no-store`. The session cookie is deleted when the
browser closes. A small non-secret device marker stays for up to 30 days; your browser may
additionally offer to save the password and keeps history.

## Limits of 0.1

No audio, file transfer, drag and drop, clipboard sync, cursor shapes, multi-display, other Spaces
or native full screen, touch input, in-process TLS, or multi-line text. No hover. No right click on
web content of Chromium-based apps and no drag in them. The macOS alert about bypassing the system
window picker returns about every 30 days and cannot be removed by a self-signed build. Plans:
[docs/roadmap.md](docs/roadmap.md).

## Documents

| | |
|---|---|
| [docs/design.md](docs/design.md) | the design, with the evidence level of every claim |
| [docs/deviations.md](docs/deviations.md) | where the code differs from it; starts with the current status |
| [docs/protocol.md](docs/protocol.md) | the wire protocol |
| [docs/threat-model.md](docs/threat-model.md), [SECURITY.md](SECURITY.md) | who can do what; reporting a vulnerability |
| [docs/permissions.md](docs/permissions.md) | macOS permissions, signing, the LaunchAgent |
| [docs/keys.md](docs/keys.md) | keys, chords and the Windows/Linux translation |
| [docs/caddy.md](docs/caddy.md) | reverse proxy |
| [docs/testing.md](docs/testing.md) | the test tiers and what each one may touch |
| [docs/roadmap.md](docs/roadmap.md) | what is next |

## License

MIT, see [LICENSE](LICENSE).
