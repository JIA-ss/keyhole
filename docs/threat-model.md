# Threat model

What Keyhole is meant to stop, what it is not, and how sure anyone can be. Source: section 10.6
of `docs/design.md`, updated for the code in this repository. [SECURITY.md](../SECURITY.md) has the
short version and the reporting address.

## The one sentence

Keyhole confines **input routing** to one application. It is not a sandbox: if the target app can
run commands, browse the web or read files, the remote user can too, and for such apps the password
is equivalent to the owner's macOS account.

```
            trust boundary 1                    trust boundary 2
  network ----------------------> keyhole serve ------------------> target app ----> the rest of the Mac
            password, Host and                    events addressed                    (NOT a boundary:
            Origin rules, limiter,                to the target's pid;                 whatever the app
            session cookie                        window classes; chord policy         can do, its user can)
```

## Actors

| Actor | Can | Cannot, by design | Residual |
|---|---|---|---|
| Unauthenticated network client | reach the sign-in page, static files, `/healthz` | get frames, send input, open `/ws`; hold more than the pool of unproven connections | 200 guesses per day against a password of 12 or more characters; can lock sign-ins that carry no device marker (browsers that signed in before are not affected) |
| On-path attacker on the plain-HTTP path | read the LAN password, the cookie and the video; inject into a plain-HTTP session | use any of it on the HTTPS path (separate password, cookie and device marker per request class); send input unless `--lan-allow-input` | full view of the app on that path; with `--lan-allow-input`, full control of it |
| Web attacker (another origin, DNS rebinding) | make a browser send requests | pass the Host allowlist (`421` before routing) or the Origin rule; read cookies (`HttpOnly`, `SameSite=Strict`); frame the page | none known |
| Authenticated remote user | see and operate the target app's windows | click other apps' windows; operate file panels while the guard is available; right-click, use the Mac's clipboard, hold Command or Option on clicks (defaults) | **everything the app itself can do**; best-effort blocking of known default system shortcuts; a race of a few milliseconds under takeover; learns whether someone is at the Mac unless `--hide-presence` |
| A second authenticated user ("view" role) | watch | nothing: "view" is a UI role | can take control at any time unless the server runs `--view-only` |
| Same-user software on the Mac | read `config.json` and the logs, replace the app, talk to the loopback port | sign as Keyhole without the keychain password | with that password, or while the signing keychain is unlocked: Keyhole's Screen Recording and Accessibility grants (`docs/permissions.md`) |
| Software on the viewing computer | see pixels and keystrokes, including the password | | out of scope |

## What confines input, and how strong each piece is

| Mechanism | What it does | Strength |
|---|---|---|
| Events addressed to the target's process (background path) | an event cannot arrive in another application | by construction, **if the private delivery path behaves as the sources it was taken from say**. Never run on any Mac yet (`docs/testing.md`, tier 3) |
| Window classes, fail closed | the pointer is accepted only on a window that was classified; file panels, full-display overlays and unclassified windows get no pointer and only Escape | depends on Accessibility answers; the identifiers of file panels were never checked against a live panel. Without Accessibility all input is off |
| Server-rebuilt modifiers | modifier bits from the browser are advisory; Command, Option and Control on pointer events exist only with the matching option | by construction |
| Chord policy | default deny; an allowlist of editing chords; a hard-deny list for system shortcuts that no option can open | the hard-deny list is a list of known defaults: best effort |
| Process pinning | a `pid:N` target that exits is never re-attached to a recycled pid | start time of the process is compared |
| Full-access rule | known full-access targets and Chromium-based apps need `--i-understand-full-access`, checked every time the target is resolved (also when it starts later) | the list is a convenience; an unlisted app can be just as powerful |
| Takeover (`--allow-takeover`) | the real cursor, only while the Mac is idle, checked before each event | best effort: a window that appears between check and event can receive a click |

## What the stream can show

Only windows of the target's process group are captured, cropped to them. But the target can put
other applications' pixels into its own windows: an in-app screenshot tool, a screen-share picker,
picture-in-picture. A target-owned window above the normal layer that covers most of the display is
blacked out (and stays black until a fresh picture without it exists). Smaller cases, and overlays
below the normal window layer, are not detected.

## Things that look like protection and are not

- The "view" role, unless the server runs `--view-only`.
- The built-in list of risky targets.
- The blocked-shortcut list for shortcuts the owner customised.
- A LAN address: plain HTTP on a LAN is readable and modifiable by anyone on the path.
- `--hide-presence` hides lock, sleep and "someone is at the Mac" from the page; timing can still
  suggest it.

## Evidence level

Everything about the network side (sign-in, limiter, sessions, Host and Origin rules, parser
strictness) is covered by unit tests and by Node tests against the real server. Capture and masking
are tested against the repository's own test app. **Input delivery is untested**: every rule above
it is tested with a recorder in place of the system call that posts an event. Lock-screen handling
was never run against a real lock. See `docs/testing.md` for the exact list.
