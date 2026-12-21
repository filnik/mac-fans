# Security policy

Fan Monitor installs a service, `fancurve`, that runs as root and writes to the Mac's SMC. A flaw in it, in the
socket the app talks to it through, or in how updates are checked and installed, can matter more than an ordinary
bug. Please report one privately.

## Report a vulnerability

Use **[Report a vulnerability](https://github.com/filnik/mac-fans/security/advisories/new)** (GitHub's private
vulnerability reporting). Only the maintainer sees it. Please don't open a public issue, pull request or discussion
about it until a fix is out.

Say what an attacker can do and from where (another local user, any local process, the network), the steps or a
proof of concept, and the Fan Monitor version and macOS version you tried. A report from **Settings › About › Help ›
Report a Problem…** helps too; read it before attaching it.

Fan Monitor has one maintainer, working on it in spare time: expect an answer within a week. A confirmed problem
is fixed in a new release, which reaches users through the app's automatic updates; the advisory is published
with it, crediting you unless you'd rather not.

## Supported versions

Only the latest release gets fixes. The app updates itself, and **Check for Updates…** in Settings › About gets the
latest at once.

## In scope

- `fancurve`: the root service, its socket `/var/run/fancurve.sock` and how it checks who is talking to it, the files
  it writes (`/var/run/fancurve.json`, `/var/db/fancurve`, `/var/log/fancurve.log`), its settings and its SMC writes.
- The app: the commands it sends, what it asks macOS for (the service registration, notifications, the
  microphone's state during calls) and the diagnostic report.
- Updates: the Sparkle feed, the EdDSA signature check, the Developer ID signature and notarization of the disk
  image, and the app updating the service.
- `install.sh` and `uninstall.sh` for source installs, and the `fans` command.

How the pieces trust each other is in [PROTOCOL.md](PROTOCOL.md); how releases are signed is in
[docs/RELEASE.md](docs/RELEASE.md).

## Closed-lid protection

The fan service accepts lid commands from root acting for the console user or the authenticated Fan Monitor
running in that user's session. It bounds and expires the lease in memory and owns the power assertion. The app's
watchdog can release its own Keep awake assertions. The service uses IOKit for verified sleep and, only at the last
thermal step, spawns the fixed system executable `/sbin/shutdown -h now` with an empty environment. The socket
supplies no paths or arguments to that program. The service writes one fixed-size local shutdown record under
`/var/db/fancurve`.

## Out of scope

Anything that needs an administrator's password or root already, a Mac with System Integrity Protection turned off,
or a modified copy of the app.
