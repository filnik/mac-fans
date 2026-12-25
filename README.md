# <img src="docs/img/icon.png" width="40" align="absmiddle" alt=""> Fan Monitor

A menu bar fan control for Apple Silicon Macs: the fans start earlier than macOS starts them, also in Power Nap.

[![Donate with PayPal](https://img.shields.io/badge/Donate-PayPal-0070BA?style=for-the-badge&logo=paypal&logoColor=white)](https://paypal.me/screenunix)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/hero-dark.jpg">
  <img src="docs/img/hero-light.jpg" alt="The menu bar showing 84° in orange, with three Fan Monitor panels below it: History over 7 days, Processes by power over 24 hours, and Overview with the fans held at 4,000 rpm by the Moderate profile">
</picture>

> [!NOTE]
> Early days: tested on two Macs, 16-inch MacBook Pros with M5 Pro and M1 Pro. [Reports](#support) from other Macs
> are welcome. Provided as is, at your own risk: see the [disclaimer](#disclaimer).

## Installation

1. Download `Fan-Monitor-<version>.dmg` from [GitHub Releases](https://github.com/filnik/mac-fans/releases/latest),
   open it and drag **Fan Monitor** to Applications. It is signed with a Developer ID and notarized by Apple.
2. Open Fan Monitor from Applications. The chip temperature appears in the menu bar, and the app registers its fan
   service by itself. From then on it opens at login (**Settings › General › Open at login**).
3. macOS shows **Background item added**. Turn Fan Monitor on in **System Settings › General › Login Items &
   Extensions** (on macOS 14, **Login Items**); it takes an administrator. Until then the panel says **Waiting for
   approval**, and its **Login Items…** button opens that page.

With [Homebrew](https://brew.sh), `brew install --cask filnik/tap/fan-monitor` takes the place of step 1.

Needs a Mac with Apple Silicon and macOS 14 or later. Updates come through Sparkle (**Settings › About ›
Updates**). To uninstall, **Settings › About › Remove**, which hands the fans back to macOS, then move the app to
the Trash (with Homebrew, `brew uninstall --cask fan-monitor`); [to remove everything](docs/FAQ.md#how-do-i-uninstall-everything).

## Features

- **Fans earlier, in small steps.** **Moderate** starts them at 68 °C and raises them a level at a time,
  **Aggressive** at 62 °C; **Apple** leaves them to macOS. Each fan gets its own speeds: the levels below its maximum
  as on every Mac, the others spread below it, and every level faster on a faster fan.
- **Power Nap covered.** macOS keeps the fans quiet when the Mac wakes for Power Nap, even under load. Fan Monitor
  runs them there too and [hands them back to Apple](docs/guide/fans.md#sleep-power-nap-and-wake) when macOS
  signals that the CPU is about to sleep. The service resumes control when macOS reports that the CPU is back.
- **When in doubt, louder.** **Max cooling** at 105 °C, full speed when the sensors stop answering, and the fans back
  to Apple before sleep and whenever [the service](docs/guide/service.md) stops.
- **A profile and an energy mode per power source**: one for the power adapter, plus one for the battery on Macs that
  have one. The energy mode is Automatic, Low Power, or High Power on the Macs that have it.
- **By hand**: both fans at the percentage you choose, for a while or until you switch back.
- **Quiet during calls**, also by hand with **Quiet Fans**: the fans go to Apple and the energy mode never goes up, and
  drops to Low Power if the chip gets hot.
- **Keep awake**: the Mac stays awake for 15 minutes, 1 or 2 hours, or until you turn it off, with a cup in the menu
  bar and no fan service needed. **Keep the Mac awake while it's hot**, 7 days of **history**, the
  **processes** that used the power, and **runaway processes** stopped if you want.
- **Stay awake on power** keeps a fan-equipped MacBook awake with the lid closed and a power adapter connected.
  Fan Monitor can lower power, put the Mac to sleep or shut it down to protect it.
  **Step in when a closed Mac gets hot** also protects MacBooks, including fanless MacBook Airs, when another app
  keeps them awake with the lid closed and no external display connected. Both chip and battery temperature limits apply.
  See [Lid closed and safeguards](docs/guide/behaviours.md#lid-closed-and-safeguards).
- On Macs with a battery, **Battery** shows what the Mac uses and what the charger gives, with a plug in the menu bar
  and a notification when the battery drains while plugged in. **Power history** shows up to 7 days of charger power,
  Mac draw and battery charge.

Every tab and setting, with screenshots, is in the [user guide](docs/README.md#user-guide).

## What it doesn't do

- Run on Intel Macs, or come from the Mac App Store, where an app may not drive the fans.
- Let you draw a curve: there are three profiles, and By hand sets both fans to the same percentage.
- Take a fan below Apple's speed, or replace macOS's thermal protection, which keeps working regardless.

## FAQ

### The menu bar shows a triangle and the panel says "fancurve isn't running"

The service that runs the fans is not running, so it doesn't drive them: the card says who has them, as the Mac
reads them, such as **Apple controls the fans.**, **The fans are set manually: by another app, or left by fancurve.**,
**macOS can't take the fans back right now: something holds them.** or **Can't tell who has the fans.** Without the
service Fan Monitor can't tell whether a fan is driven, so this card is never red. **Settings › About › Fan
service** says why the service isn't running.

**Solution:** open **Settings › About** and press the button it offers: **Install…** when it says **Not
installed**, **Login Items…** when it says **Waiting for approval**, **Repair** when it says
**Installed, not running**, or when an update of the service failed. If the app is not in the Applications folder,
move it there and open it again: macOS starts the service only from there.

### The fans stay at a fixed speed after Remove or a crash

When `fancurve` stops by any means it hands the fans back to Apple first, and if the SMC refuses it leaves them at
maximum rather than low. If the app crashes, the service goes on running the fans; if the service crashes, macOS
starts it again. A fixed speed after **Remove** comes with a message that says who has them and when to restart the
Mac, such as **Removed. The fans are set manually: by another app, or left by fancurve. If no app of yours is running
the fans, restart the Mac: …**

**Solution:** restart the Mac: macOS takes the fans back at boot. With a [source checkout](docs/BUILDING.md),
`sudo ./fans auto` does the same without a restart. On M3 and M4 laptops a stuck `Ftst` can keep them at full speed
until a restart ([compatibility](docs/guide/compatibility.md#what-is-known-not-to-be-perfect)).

### The chip is hot but the fans are slow

That is the **Apple** profile: macOS waits until the chip is around 99 °C before it speeds the fans up. With Apple the
menu bar number stays plain, not orange.

**Solution:** **Settings › Fans › Profile by power source**: choose **Moderate** (from 68 °C) or **Aggressive**
(from 62 °C) for the power source you use. There is one setting for the power adapter and, on a Mac with a battery, one for the battery.

### My Mac went to sleep or shut down while another app kept it awake

When another app keeps a closed Mac awake with no external display connected, Fan Monitor can turn on Low Power
or put the Mac to sleep. It waits 30 seconds after the lid closes or the Mac wakes with the lid closed. If the Mac
gets dangerously hot and sleep fails, it can shut down. If sleep is off for the whole Mac, the last step is a shutdown
and the safeguard stays on. Fan Monitor shows the shutdown notice once at the next login.

**Solution:** Open the lid and give the Mac room to cool. Check **Energy › Lid closed and safeguards › Other apps ›
Step in when a closed Mac gets hot**. If sleep is off for the whole Mac, quit the app that disabled it or undo
that setting if you changed it yourself.

More answers, by symptom, are in the [FAQ](docs/FAQ.md).

## Privacy

No analytics, no telemetry. Fan Monitor connects only to check for and download updates (`updates.neednerd.dev` and
GitHub Releases). It opens your browser when you press **Donate 1 €**, **Open GitHub Issue** or the cleanup FAQ link
after **Remove**. The service makes no network connections. Temperatures, fan speeds, process names and power
history stay on your Mac.
For calls, Fan Monitor only checks whether the microphone is in use. It never opens the microphone.
[Details](docs/FAQ.md#what-does-fan-monitor-send-over-the-network).

## Disclaimer

Fan Monitor is provided "as is", without warranty of any kind, express or implied. It controls your Mac's fans and,
depending on your settings, its energy mode, sleep and shutdown: you install and use it at your own risk and under your
sole responsibility.

To the fullest extent permitted by applicable law, the authors and contributors accept no liability for any damage
arising from the use of the software or the inability to use it, including hardware failure, loss of data and loss of
warranty coverage. The [MIT license](LICENSE) sets out the full terms.

Fan Monitor is an independent project, neither affiliated with nor endorsed by Apple Inc.

## Support

Something wrong? **Settings › About › Help › Report a Problem…** prepares a report you read before anything is sent,
and opens a [GitHub issue](https://github.com/filnik/mac-fans/issues) with it. Fan Monitor is free; if it helps you,
you can [donate with PayPal](https://paypal.me/screenunix), any amount, or 1 € from **Settings › About › Donations**.
A security problem goes [privately](SECURITY.md), not in an issue. What changed in each version:
[CHANGELOG](CHANGELOG.md).

In English, Italian, French and German. Building from source, the `fans` command, the logs and releasing are in the
[developer docs](docs/README.md#developer-docs). [MIT](LICENSE) license.
