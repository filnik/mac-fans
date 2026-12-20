# Fan Monitor documentation

Start with the [README](../README.md) to install Fan Monitor. Something not working? See the [FAQ](FAQ.md).

## User guide

- [The menu bar and the panel](guide/menu-bar-and-panel.md) explains the menu bar item's colours and the panel tabs
  Overview, Energy, Battery, History and Processes.
- [Profiles and the curve](guide/fans.md): Apple, Moderate and Aggressive, the curve's levels, how the fans come down,
  Max cooling, sleep and Power Nap, and setting the fans by hand.
- [Settings](guide/settings.md): the four tabs, General, Fans, Processes and About, every control and its
  default.
- [What Fan Monitor does on its own](guide/behaviours.md): calls, Keep awake, keeping the Mac awake while it's hot,
  the energy mode, the charger, power history, runaway processes, notifications, updates, donations and problem reports.
- [The fan service](guide/service.md): first launch and approval, Update, Repair, Remove, and what happens to the fans
  when the service stops.
- [Which Macs it works on](guide/compatibility.md): what is tested, what is known from research, and the known limits.
- [FAQ](FAQ.md): problems by what you see, each with its solution.

## Developer docs

- [Building and installing from source](BUILDING.md): `install.sh`, `uninstall.sh` and a local build of the app.
- [The `fans` command](CLI.md): read the fans or set them by hand from the terminal.
- [Reading the logs](LOGS.md): what the service and the app write, and where.
- [Releasing](RELEASE.md): signing, notarization, the disk image and Sparkle. What each release changed:
  [CHANGELOG](../CHANGELOG.md).
- [Security policy](../SECURITY.md): how to report a vulnerability privately, and what is in scope.
- [Contributing](../CONTRIBUTING.md): the files, the tests, the checks before a commit and the documentation's images.
- [Design canvas](https://claude.ai/artifact/QnimyNPJvqD1SqAMrP2jaQ): every screen and state of the app, light and dark.
- [`PROTOCOL.md`](../PROTOCOL.md): how the service and the app talk: socket commands, the status file, the history
  files and the settings.
