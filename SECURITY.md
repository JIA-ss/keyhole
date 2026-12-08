# Security

Keyhole lets a person with a password see and operate one application on your Mac from a browser.
This file says what that password is worth, which risks remain by design, and how to report a
problem. The full actor table is in [docs/threat-model.md](docs/threat-model.md).

## What the password is worth

Keyhole confines input routing. It is not a sandbox.

- If the target app can run commands, browse the web or read files, the remote user can too; for
  such apps the password is equivalent to your macOS account.
- For any other target the password is worth everything that app can do, including what it shows
  of other apps inside its own windows.
- A plain-HTTP (LAN) session can be read and modified by anyone on that network path. It has its
  own password for that reason; never reuse the main password there.

## Residual risks, by design

| Risk | Why it remains | What limits it |
|---|---|---|
| **The signing key.** Whoever can sign with the "Keyhole Local Signing" identity can sign any program as `dev.keyhole.app`, and macOS then gives that program Keyhole's Screen Recording and Accessibility grants without asking | macOS ties grants to the code-signing requirement, and a self-signed identity lives on the same Mac | The key is in its own keychain, outside the search list, with a password that is never stored; the keychain locks after 60 s and on sleep. Same-user malware that captures that password while you type it, or that acts while the keychain is unlocked, still gains the grants. Mode `once` deletes the key after one signing; a Developer ID identity avoids the local key altogether. `scripts/uninstall.sh` deletes the identity and resets the grants |
| Same-user software on the Mac can read `config.json`, replace the app in `~/Applications`, or read the log directory | Keyhole runs as you, without a sandbox | A replaced app has a different signature and loses the grants (unless the attacker has the key, above). Logs never contain passwords, cookies, typed text, key codes, coordinates or window titles |
| Online guessing | The sign-in page is reachable by whoever reaches the port | 12 characters minimum; per-client, global and daily limits (200 failed attempts per day without a device marker); PBKDF2 with 600,000 iterations |
| Lock-out by an attacker | The global and daily limits can be filled on purpose | A browser that signed in before carries a device marker with its own limit and is not affected; `keyhole unlock-logins` on the Mac clears locks |
| System shortcuts | Blocking is a list of known default shortcuts | Events are addressed to the target process, where system shortcuts should not fire; customised shortcuts are unknown to Keyhole |
| Takeover race | The real cursor is used and the window check precedes the event by a few milliseconds | Off unless `--allow-takeover`; only while the Mac is idle; keys stay addressed to the target process |
| Other apps' pixels inside the target's windows | Not detectable below a full-display overlay | Full-display overlays are blacked out |
| Presence | Input is refused while you use the Mac, and lock and display sleep are reported | `--hide-presence` |
| File transfer (`--allow-upload`, `--allow-clipboard-out`, both off by default) | Turned on, clipboard content and files move between the two machines. Keyhole reads a copied file with its own rights, not the target's; it cannot tell who wrote the clipboard; a remote paste replaces your clipboard for about 2 s | Only the controlling session; clipboard changes within 3 s of its input and without local input; concealed and transient content never read; path rules (no state, log or hidden folders, no Keychains folder); single-use download tokens; private upload folder with quota, 24 h retention and the quarantine attribute. Details in [docs/transfer.md](docs/transfer.md) and the threat model |
| Private system interfaces | Background input uses undocumented SkyLight symbols, looked up at run time | Each one is optional; a missing symbol switches the capability off. A macOS update can change behaviour without notice |

**Input delivery has been run on one Mac only: automated against the repository's test app**
(tier 3, `scripts/test-input.sh`) **and in one short manual run against a real app** (see the
status table in the README). On any other Mac, macOS version or
target app, treat every statement about where events go, and where transferred files and clipboard
content go, as a design claim until it has been checked there.

## The viewing computer and the network

Keyhole keeps the target app's credentials, session and data on the Mac: nothing is installed on
the viewing computer, responses are `no-store`, and the session cookie goes when the browser
closes. A device marker (up to 30 days, not a secret), a password the browser was allowed to save
and the browser history can remain.

It does not conceal its use and is not designed to. Software on the viewing computer (screen
capture, monitoring, endpoint security, browser extensions) sees the picture and everything typed,
including the password. The network sees an encrypted connection to your host, and its content
where TLS is inspected. Use it only where you are permitted to.

## Hardening choices you can make

- Keep the default bind (`127.0.0.1`) and publish through a TLS reverse proxy or a VPN.
- Use `--view-only` when watching is all that is needed.
- Choose a target that cannot open links, run scripts or show file dialogs, if such a choice exists.
- Leave every `--allow-*` and `--unsafe-*` option off unless you have read what it gives away
  (README, "What each switch gives away").
- Prefer signing mode `once` or a Developer ID identity if you do not rebuild often.
- Set a long, unique password (`keyhole set-password --generate`).

## Reporting a vulnerability

Please report privately, not in a public issue: use the "Report a vulnerability" function
(private security advisory) of the repository that hosts this project. Include the macOS version,
the Keyhole version (`keyhole version`), the options `serve` ran with, and the steps. Do not
include passwords, cookies or pictures of other people's data.

In scope: reaching frames or input without a session; getting input to a window or process other
than the target on the background path; bypassing the Host or Origin rules; bypassing the file-panel
guard, the chord policy or a default-off option; obtaining a transferred file or clipboard content
with another session, a used or expired token, or past the path rules of `docs/transfer.md`; secrets
in logs; anything that lets the page run
script from another origin.

Not a vulnerability, because it is the documented design: what an authenticated user can do through
the target app itself; the plain-HTTP path being readable; the takeover race; presence disclosure;
the residual risks in the table above.

There is no bounty. This is a small project; expect an answer, not a guaranteed time.
