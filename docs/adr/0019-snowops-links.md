# ADR 0019: snowops:// links start a fault in the local lab, after the learner confirms

**Status:** Accepted
**Date:** 2026-12-18

## Context

A page that describes a fault (a catalog entry, a tutorial, a chat message)
can only tell the reader to copy a command into a terminal. A link that opens
the reader's own lab and starts that fault removes the copy step, but a link
is something any web page can show, so it is untrusted input that reaches a
command able to build a cluster and change it.

Three platform facts shape the handler:

- On macOS a URL scheme belongs to an app bundle, and the URL arrives as an
  Apple Event (`open location`), not as a command-line argument. A Go binary
  without cgo cannot receive Apple Events.
- On Linux a desktop entry with `MimeType=x-scheme-handler/<scheme>` receives
  the URL as `%u`, and `Terminal=true` runs it in the default terminal.
- Under WSL the browser runs in Windows and cannot reach a Linux handler.

`labctl start <fault>` already does everything a link needs: it builds a lean
lab if none answers, deploys the app, injects the fault, and refuses an
unknown fault before it touches the cluster. It uses the clone install.sh
recorded in `~/.snowops/lab-dir`, like every command run outside a clone.

## Decision

- A link has one form: `snowops://start/<fault>`. `labctl open-link <url>`
  accepts nothing else: no query, fragment, port, user or deeper path, and a
  fault name of lowercase letters, digits and inner hyphens only. The fault
  must be in the lab's catalog. The name is passed to `labctl start` as a
  value, never through a shell.
- `labctl open-link` prints the command the link runs and waits for Enter.
  The browser's own "open this app?" prompt is not enough on its own: one
  click on it must not start a cluster.
- The handler only routes the link to `labctl open-link`, so every check
  lives in Go and is tested there.
  - macOS: `install.sh` builds `~/Applications/SnowOps Lab Link.app` with
    `osacompile`. Its `open location` handler runs
    `labctl open-link --new-window <url>`, which checks the link, writes
    `~/.snowops/link/start.command` (labctl's own path and a link rebuilt
    from the checked name) and opens it, so the run shows in a Terminal
    window. The applet is built on the learner's machine, so it needs no
    signing or notarization; it is signed ad hoc after its Info.plist is
    edited.
  - Linux: `install.sh` writes `snowops-lab-link.desktop` with
    `Terminal=true` and makes it the `x-scheme-handler/snowops` default with
    `xdg-mime`.
  - WSL, and Linux with no desktop (`xdg-mime` missing), register nothing.
- `install.sh` registers the handler on every run; `SNOWOPS_NO_LINK=1` skips
  it. A failed registration warns and leaves the install working.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| Ship a signed app bundle in the release | Needs Apple signing and notarization in CI, and handling Apple Events from Go needs cgo, which the lab does not use. |
| Run the link as soon as the browser hands it over | Any page could start a cluster after one click on the browser prompt. |
| Accept any `labctl` command in the link | Turns the link into a remote command line. Starting a fault is the one action a page needs. |
| Let the website reach the lab on `localhost` | The lab would have to listen for requests from web pages, which is a larger and riskier surface than a link the learner confirms. |
| Opt-in registration only | The link would not work for most learners, and removing it is one documented command. |

## Consequences

- A link starts at most one fault, and only after the learner presses Enter
  in a terminal that shows the command.
- The handler is per user. Removing it: delete the applet (macOS) or the
  desktop entry (Linux), as the getting-started guides show.
- Scenarios cannot be started from a link. Adding them means a second action
  in `parseLink` and in this record.
- `open-link` behaviour is tested in Go; the registration script is tested
  with the OS tools stubbed. Whether a browser hands the link to the applet
  is checked by hand on a Mac and a Linux desktop before a release.
