<p align="center">
  <a href="https://github.com/filnik/mac-fans/releases/latest"><img src="docs/img/icon.png" width="128" alt="Fan Monitor's icon: an orange ring around a fan"></a>
</p>

# Fan Monitor

A menu bar fan control for Apple Silicon Macs: the fans start earlier than macOS starts them, also in Power Nap.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/hero-dark.jpg">
  <img src="docs/img/hero-light.jpg" alt="The menu bar showing 84° in orange, with three Fan Monitor panels below it: History over 7 days, Processes by power over 24 hours, and Overview with the fans held at 4,000 rpm by the Moderate profile">
</picture>

> [!NOTE]
> Early days: tested on one Mac, a 16-inch MacBook Pro with M5 Pro. The control logic has unit tests and a simulator,
> but the service has not yet run for long on real hardware. [Reports](#support) from other Macs are welcome.

## Installation

1. Download `Fan-Monitor-<version>.dmg` from [GitHub Releases](https://github.com/filnik/mac-fans/releases/latest),
   open it and drag **Fan Monitor** to Applications. It is signed with a Developer ID and notarized by Apple.
2. Open Fan Monitor from Applications. The chip temperature appears in the menu bar, and the app registers its fan
   service by itself.
3. macOS shows **Background item added**. Turn Fan Monitor on in **System Settings › General › Login Items &
   Extensions** (on macOS 14, **Login Items**); it takes an administrator. Until then the panel says **Waiting for
   approval**, and its **Login Items…** button opens that page.

Fan Monitor also asks to send notifications: for Max cooling, calls and runaway processes. It works without them.

**Updates** come through Sparkle: on its second launch the app asks whether it may check for them, and **Settings ›
Service › Updates** turns on **Automatic updates** or checks by hand.

**Uninstall:** **Settings › Service › Remove**, which hands the fans back to macOS, then move the app to the Trash. A
service installed from source goes with `sudo ./uninstall.sh`. To delete the settings and the history too, see
[How do I uninstall everything?](docs/FAQ.md#how-do-i-uninstall-everything)

## Requirements

- A Mac with Apple Silicon. Intel Macs are not supported.
- macOS 14 or later. Beta releases of macOS are not tested.
- An administrator, once, to approve the fan service.

Only one Mac has been tested; what is known about the others is in [compatibility](docs/guide/compatibility.md).

## Features

- **Fans earlier, in small steps.** The **Moderate** profile starts the fans at 68 °C and raises them a level at a
  time, so the chip runs cooler at low fan speeds; full speed only under heavy, sustained load. **Aggressive** starts
  at 62 °C, **Apple** leaves the fans to macOS.
- **Power Nap covered.** macOS keeps the fans quiet when the Mac wakes for Power Nap, even under load. Fan Monitor
  runs them there too.
- **When in doubt, louder.** **Max cooling** at 105 °C, full speed when the sensors stop answering, and the fans back
  to Apple before sleep and whenever the service stops.
- **A profile per power source**, one for the power adapter and one for the battery, and the energy mode for each.
- **By hand**: both fans at a percentage you choose, for 15 minutes, an hour, two hours or until you switch back.
- **Quiet during calls**: while a browser or a call app uses the microphone, the fans go back to Apple until the call
  ends, if you want.
- **Keep the Mac awake while it's hot**, so a long build doesn't go to sleep and overheat in Power Nap.
- **History** of temperatures, fan speeds and events over 7 days, and the **Processes** that used the power.
- **Runaway processes**: optionally stop an AI agent's command, or any command, whose memory explodes.

## The menu bar

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/menu-bar-dark.png">
  <img src="docs/img/menu-bar-light.png" width="900" alt="Six menu bar items: 63° in black for Apple runs the fans, 84° in orange for fancurve runs the fans, 101° in red for Max cooling, 80° in blue with a hand for By hand, 84° with a red 1 for An app is using the microphone, and 84° with a triangle for fancurve isn't running">
</picture>

The number is the chip's temperature. Plain, Apple runs the fans; orange, Fan Monitor runs them faster than Apple
would; red, full speed; blue with a hand, you set them **By hand**; a red **1**, a call asks whether to quiet the fans;
a triangle, the fan service isn't running. Click it for the panel: [the menu bar and the panel](docs/guide/menu-bar-and-panel.md).

## Screenshots

| Overview | Sensors | History | Processes |
|---|---|---|---|
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/img/overview-dark.png"><img src="docs/img/overview-light.png" width="200" alt="Overview: the temperature, the profile's curve, both fans and By hand"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/img/sensors-dark.png"><img src="docs/img/sensors-light.png" width="200" alt="Sensors: every chip sensor, hottest first"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/img/history-dark.png"><img src="docs/img/history-light.png" width="200" alt="History: temperature, events and fan speeds over 7 days"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/img/processes-dark.png"><img src="docs/img/processes-light.png" width="200" alt="Processes: power by process over 24 hours"></picture> |

## If the service stops

Fan Monitor's service, `fancurve`, runs the fans as root and starts with the Mac. Whatever stops it, it hands the
fans back to Apple first, and if the SMC refuses it sets them to maximum rather than leaving them low. Then it puts
back an energy mode a call had changed. If it crashes, macOS starts it again. Without it, macOS's own fan control and
thermal protection run the Mac as they always do. Details: [the fan service](docs/guide/service.md).

## What it doesn't do

- It doesn't run on Intel Macs, and it isn't on the Mac App Store, where an app may not drive the fans.
- It has three profiles, not a curve you draw. By hand sets both fans to the same percentage.
- It doesn't take a fan below Apple's speed: if macOS already spins it faster, macOS keeps it.
- It doesn't replace macOS's thermal protection, which keeps working regardless.
- It has been tested on one Mac only.

## FAQ

The commonest questions. More, by symptom, in the [FAQ](docs/FAQ.md).

### The menu bar shows a triangle and the panel says "fancurve isn't running"

The service that runs the fans is not running, so macOS has the fans. **Settings › Service › Fan service** says why.

**Solution:** open **Settings › Service** and press the button it offers: **Install…** when it says **Not
installed**, **Login Items…** when it says **Waiting for approval**, **Repair** when it says
**Installed, not running**, **Update** when it says **Update needed**. If the app is not in the Applications folder,
move it there and open it again: macOS starts the service only from there.

### The panel says "Waiting for approval"

macOS registered the service and waits for an administrator to allow it.

**Solution:** press **Login Items…** in the panel's footer, or open **System Settings › General › Login Items &
Extensions** (on macOS 14, **Login Items**), and turn Fan Monitor on. It takes an administrator's password.
**Settings › Service** then says **Running**.

### The fans stay at a fixed speed after Remove or a crash

When `fancurve` stops by any means it hands the fans back to Apple first, and if the SMC refuses it leaves them at
maximum rather than low. If the app crashes, the service goes on running the fans; if the service crashes, macOS
starts it again. A fixed speed after **Remove** comes with a message:
**Removed, but the fans are still held at a fixed speed: …**

**Solution:** restart the Mac: macOS takes the fans back at boot. With a [source checkout](docs/BUILDING.md),
`sudo ./fans auto` does the same without a restart. On M3 and M4 laptops a stuck `Ftst` can keep them at full speed
until a restart ([compatibility](docs/guide/compatibility.md#what-is-known-not-to-be-perfect)).

### The chip is hot but the fans are slow

That is the **Apple** profile: macOS waits until the chip is around 99 °C before it speeds the fans up. With Apple the
menu bar number stays plain, not orange.

**Solution:** **Settings › Energy › Profile by power source**: choose **Moderate** (from 68 °C) or **Aggressive**
(from 62 °C) for the power source you use. There is one setting for the power adapter and one for the battery.

### Do my settings survive an update or a reinstall?

Yes. The service keeps its settings (profiles, keep awake, energy mode) in `/Library/Application Support/fancurve/`,
and the app keeps its own (language, calls, runaway processes) in its preferences, `dev.neednerd.fanmonitor`. Both
survive updates, reinstalls, **Remove** and deleting the app. Only `uninstall.sh`, for a source install, deletes the
service's settings.

After **Remove**, Fan Monitor never installs the service by itself again, even after you delete and reinstall the app.

**Solution:** to install it again, **Settings › Service › Install…**. To start over from the defaults, delete the
files listed in [How do I uninstall everything?](docs/FAQ.md#how-do-i-uninstall-everything).

## Privacy

There are no analytics and no telemetry. Fan Monitor connects only:

- to `updates.neednerd.dev` and GitHub Releases, to check for and download updates, once you have allowed update
  checks or pressed **Check for Updates…**. No profile of the Mac is sent;
- to `paypal.me`, in your browser, when you press **Donate 1 €**;
- to `github.com`, in your browser, when you press **Open GitHub Issue** in a problem report.

The service makes no network connections. Temperatures, fan speeds and process names stay on your Mac.

## Supported languages

English, Italian, French and German. **Settings › General › Language** changes it.

## Documentation

The [user guide](docs/README.md#user-guide) covers every tab, setting and behaviour; the
[developer docs](docs/README.md#developer-docs) cover building from source, the `fans` command, the logs, releasing
and [contributing](CONTRIBUTING.md).

## Support

Something wrong? **Settings › About › Help › Report a Problem…** prepares a report you read before anything is sent,
and opens a [GitHub issue](https://github.com/filnik/mac-fans/issues) with it.

Fan Monitor is free. If it helps you, you can [donate 1 €](https://paypal.me/screenunix/1EUR) from **Settings › About
› Donations**.

## License

[MIT](LICENSE).
