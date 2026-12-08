# Permissions, signing and the LaunchAgent

macOS decides per program whether it may record the screen and control other applications.
"Per program" means per **code-signing identity**: that is why Keyhole is packaged as a signed app,
and why the signing key matters.

## Which permission does what

| Permission (System Settings, Privacy & Security) | Needed for | Without it |
|---|---|---|
| Screen Recording | the picture | no stream; `state.perm.capture` is false and the page says so |
| Accessibility | classifying windows (file-panel guard) and sending input | the picture works, all input is off (`input: no_permission` or `no_panel_guard`) |
| Event posting (`CGRequestPostEventAccess`; macOS lists the grant under Accessibility) | sending input | input is off |
| Paste from Other Apps (macOS 15.4 and later; only with a transfer option) | reading the clipboard: `--allow-clipboard-out`, and saving the owner's clipboard before a remote paste | clipboard-out reports `clip_denied`; after a remote paste the clipboard is cleared instead of restored. `doctor` shows it as `pasteboard-access` |

Which of the last two gates the background input path is not known yet (uncertainty register,
item 8 of the design); both are requested.

Keyhole reads the clipboard only while macOS reports "allow" for it, so the clipboard setting never
raises a prompt. The one exception to "no prompt from `serve`" is `--allow-clipboard-out` for
files: opening a copied file below a folder macOS protects (Downloads, Documents and the like) can
show a consent prompt for Keyhole (`docs/transfer.md` T2.2).

`keyhole serve` never shows a permission prompt otherwise. Prompts come only from `setup`:

```sh
open -n -W -a ~/Applications/Keyhole.app --args setup
```

`-n` is required: without it `open` only reaches the server that is already running. In this build
`setup` is a command without a window (the setup window of the design does not exist): it prints
the three states and, when it runs inside the app bundle or with `--request-permissions`, triggers
the system prompts for what is missing. A program started through `open` has no visible output; add
`--stdout <file> --stderr <file>` to `open` to read it. After granting Screen Recording, restart the server:
`launchctl kickstart -k gui/$(id -u)/dev.keyhole.app`.

macOS shows an alert about bypassing the system window picker roughly every 30 days for programs
that capture without it. A self-signed build cannot remove it. Until it is answered on the Mac the
page reports that screen permission needs re-approval.

`keyhole doctor` prints the state of all three and the "responsible process".

## Whose permission is it? (development runs)

For a `keyhole` started from a terminal, macOS holds the **terminal** responsible: grant the
permissions to the terminal, and know that they then belong to everything that terminal starts.
The installed app is responsible for itself. `keyhole doctor` exits with 3 when Keyhole is not the
responsible process.

## Signing

`scripts/make-signing-identity.sh` creates a self-signed certificate "Keyhole Local Signing" in a
keychain of its own under `~/Library/Application Support/Keyhole/signing/`. The keychain is not
added to the search list and nothing is marked as trusted; the login keychain is not touched. The
app's designated requirement becomes

```
identifier "dev.keyhole.app" and certificate leaf = H"<hash of that certificate>"
```

which stays the same across rebuilds, so the grants survive a rebuild. (Whether they do in
practice, and under the LaunchAgent, has not been run yet.)

| Mode | What happens | For whom |
|---|---|---|
| `interactive` (default) | you choose a keychain password; it is asked for on the terminal at every signing and stored nowhere. The keychain locks after 60 s and on sleep | people who rebuild |
| `once` | the script signs `build/Keyhole.app` and `build/KeyholeFixture.app` itself and deletes the private key. `scripts/sign.sh` and `scripts/install.sh` afterwards only check that a bundle still carries that signature. A rebuild needs a new identity and new grants | people who build once |
| `developer-id` | an Apple Developer ID identity from your own keychain | whenever you have one |

Without an identity `scripts/make-app.sh` signs ad hoc. That works for a first look; macOS then
treats every rebuild as a new program and the grants do not carry over.

### What the key is worth

Whoever can sign with that identity can sign **any** program as `dev.keyhole.app`. macOS compares
the signature with the requirement above and gives that program Keyhole's Screen Recording and
Accessibility grants without a prompt. So:

- the keychain password is never written to disk, and you should not put it in a script;
- software running as you that captures the password while you type it, or that signs something
  while the keychain is unlocked (up to 60 s after a signing), gains those grants;
- mode `once` removes the key, and a Developer ID identity keeps it out of this keychain;
- `scripts/uninstall.sh` deletes the identity and resets the grants of `dev.keyhole.app`
  (`tccutil reset`).

## Install and the LaunchAgent

`scripts/install.sh`:

1. copies `build/Keyhole.app` next to its place in `~/Applications`, signs or verifies the copy,
   and only then replaces the installed app (a failed signing changes nothing);
2. writes `~/Library/LaunchAgents/dev.keyhole.app.plist`;
3. loads the agent if `auth.json` (the password) and `config.json` exist in
   `~/Library/Application Support/Keyhole/`; otherwise it prints the command to load it later.

The agent runs `Keyhole.app/Contents/MacOS/Keyhole serve` in your graphical login session only
(capture and input exist nowhere else), at login.

| Exit of `serve` | launchd |
|---|---|
| crash, signal, non-zero exit code | restarts it, at most once per 10 s |
| exit code 0: a clean stop, **or a server that could not start** (no password, no target, a mistake in `config.json`, a busy port, a full-access target without the acknowledgement) | does not restart it |

A server that cannot start under launchd writes the reason to
`~/Library/Logs/Keyhole/agent.log`, ends with code 0 on purpose and waits for you:

```sh
launchctl kickstart -k gui/$(id -u)/dev.keyhole.app      # after fixing the cause
launchctl print gui/$(id -u)/dev.keyhole.app             # is it loaded, did it exit?
```

Started from a terminal the same failure exits with code 4.

## Files

| Path | Content |
|---|---|
| `~/Library/Application Support/Keyhole/config.json` | options of `serve` (long option names without dashes) |
| `.../auth.json`, `device.key`, `limiter.json` | password hashes (PBKDF2), the key of the device marker, the daily sign-in count; mode 0600 |
| `.../signing/` | the signing keychain and `identity.env` (mode, identity name, certificate hash; no secret) |
| `.../transfer/` | with `--allow-upload` or `--allow-clipboard-out` only: uploads (one private directory each, kept up to 24 h) and the spool of offered images; mode 0700 (`docs/transfer.md` T7) |
| `~/Library/Logs/Keyhole/keyhole.log`, `audit.log` | server log and audit log, 5 MB x 3 |
| `~/Library/Logs/Keyhole/agent.log` | what `serve` printed under launchd before its own log existed |

Never logged: passwords, cookie or token values, typed text, key codes, pointer coordinates, window
titles, frame contents, clipboard contents, transferred file contents and names, upload ids and
download tokens.

## Not run yet

The signing scripts were exercised with `--dry-run` and, for the `once` checks, against a
throw-away bundle; no real identity was created on the development host. `install.sh` was only
run with `--dry-run`. No launchd start, no permission prompt and no grant has been observed.
