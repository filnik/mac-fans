# Settings

Click the gear at the bottom of the panel, or press ⌘, while the panel is open. Settings has four tabs, **General**, **Fans**, **Processes** and
**About**; ⌘1 to ⌘4 switch between them and **Back** returns to the panel. The gear opens the tab you used last,
**Set up…** in the footer opens **About**, and **Settings…** in the profile menu opens **Fans**.
Back to the [guide](../README.md#user-guide).

Where each choice is kept matters when you update or remove the app: the service keeps its own in
`/Library/Application Support/fancurve/settings`, the app keeps the rest in its preferences,
`dev.neednerd.fanmonitor`. Both survive updates and reinstalls ([FAQ](../FAQ.md#do-my-settings-survive-an-update-or-a-reinstall)).

**Stay awake on power** and **Sleep above** are in **Energy › Lid closed and safeguards**. With **Stay awake on
power** ready, the Mac stays awake on power even with the lid open. The display can still turn off. See
[Lid closed and safeguards](behaviours.md#lid-closed-and-safeguards).
On MacBooks, **Energy › Lid closed and safeguards › Other apps › Step in when a closed Mac gets hot** is on by
default. It protects the Mac when another app keeps it awake with the lid closed and no external display connected.
Turning it off restores the previous energy mode right away if it had enabled Low Power.

## General

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/settings-general-dark.png">
  <img src="../img/settings-general-light.png" width="400" alt="Settings, General tab: Open at login switched on, Language set to System, Quiet the fans during calls set to Ask, and the switch Notify when the charger isn't enough, on">
</picture>

| Section | Control | Choices | Default | Kept by |
|---|---|---|---|---|
| **Startup** | **Open at login** | on, off | on | macOS (Login Items) |
| **Language** | **Fan Monitor** | **System**, English, Italiano, Français, Deutsch | **System** | the app |
| **During calls** | **Quiet the fans** | **Ask**, **Always**, **Off** | **Ask** | the app |
| **Notifications** | **Notify when the charger isn't enough** | on, off | on | the app |

- **Open at login** opens Fan Monitor when you log in. It is on by default: the first launch of the first version
  with this switch turns it on once, for new installs and updates alike, if it is the Developer ID release in
  Applications. After that only you change it. The switch shows what macOS has, so turning Fan Monitor off in
  **System Settings › General › Login Items & Extensions** turns it off here too, and it stays off. The fan service
  starts with the Mac either way; without the app open, the menu bar shows no temperature and nothing quiets the fans
  during calls, stops runaway commands or installs updates. **Login Items…** appears while macOS waits for you to
  turn Fan Monitor on there; the switch then turns it off. **Remove** in **Settings › About** turns it off too, and
  the default never turns it back on. Outside Applications, from the disk image or Downloads, the switch is off and
  greyed, with *Move Fan Monitor to the Applications folder to open it at login.*
- **Language**: Fan Monitor restarts to change language. **System** follows the Mac's languages, as the per-app
  language in System Settings does.
- **Quiet the fans**: see [calls](behaviours.md#calls). Fan Monitor only checks whether the microphone is in use,
  never what it hears.
- **Notify when the charger isn't enough**: one notification, once each time you plug in, after 2 minutes in which
  the battery drains although the Mac is plugged in, unless macOS itself chose the battery. See
  [the charger](behaviours.md#the-charger). The menu bar plug and the line on Overview show either way. A Mac without a battery has no **Notifications** section.

## Fans

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/settings-fans-dark.png">
  <img src="../img/settings-fans-light.png" width="400" alt="Settings, Fans tab: Profile by power source with Moderate on the power adapter and Apple on battery">
</picture>

| Section | Control | Choices | Default | Kept by |
|---|---|---|---|---|
| **Profile by power source** | **Power adapter**, **Battery** | **Apple**, **Moderate**, **Aggressive** | **Moderate** on both | the service |

- `fancurve` switches profile when you plug in or unplug. The screenshot shows Apple chosen for the battery.
  [Profiles and the curve](fans.md) explains each profile. A profile sets the temperatures, the same on every Mac;
  its speeds follow each fan's limits ([each fan's speeds](fans.md#each-fans-speeds)).
- A Mac without a battery shows only the **Power adapter** row.

**Keep awake**, **Keep the Mac awake while it's hot** and **Energy mode** are in the panel's **Energy** tab, and **Power** is
in its **Battery** tab, not in Settings: see [the Energy tab](menu-bar-and-panel.md#energy),
[the Battery tab](menu-bar-and-panel.md#battery), [Keep the Mac awake](behaviours.md#keep-the-mac-awake),
[the hot rule](behaviours.md#keep-the-mac-awake-while-its-hot) and [energy mode](behaviours.md#energy-mode).
The hot rule requires more than 20% charge when a Mac with a battery runs on battery. **Energy mode**
shows only **Power adapter** on a desktop.

## Processes

<img src="../img/settings-processes-light.png" width="400" alt="Settings, Processes tab: Runaway processes with Stop runaway commands off, Commands to stop set to Only commands from AI agents, and Warn about any process whose memory explodes off">

| Section | Control | Choices | Default | Kept by |
|---|---|---|---|---|
| **Runaway processes** | **Stop runaway commands** | on, off | off | the app |
| | **Commands to stop** | **Only commands from AI agents**, **Any command** | **Only commands from AI agents** | the app |
| | **Warn about any process whose memory explodes** | on, off | off | the app |

See [runaway processes](behaviours.md#runaway-processes).

## About

<img src="../img/settings-about-light.png" width="400" alt="Settings, About tab: Fan Monitor Version 0.1.0 (1) with Check for Updates…, Fan service Running with a Remove button, Updates with Automatic updates and Notify after an automatic update, Donations with a Donate 1 € button, and Help with Report a Problem…">

- **Fan Monitor**, its **Version** with the build in brackets, and **Check for Updates…**.
- **Fan service** shows the state of `fancurve` and the buttons that apply: **Install…**, **Login Items…**,
  **Repair** or **Remove**. See [the fan service](service.md).
- **Updates**: **Automatic updates**, off until you allow update checks; see [updates](behaviours.md#updates).
  **Notify after an automatic update**, on by default, shows a notification at the first launch after an update
  installed by itself; it is grey while **Automatic updates** is off. A build that isn't the Developer ID release
  says **Updates are available in the Developer ID release.**
- **Donations**: **Donate 1 €** opens PayPal in your browser. See [donations](behaviours.md#donations).
- **Help**: **Report a Problem…** prepares a report you read before anything is sent. See
  [reporting a problem](behaviours.md#reporting-a-problem).

## When a control is grey

- **Needs fancurve running.** The service isn't running: see [the fan service](service.md).
- **Needs a newer fancurve.** The service is older than the app, and the app updates it by itself
  ([update](service.md#update)).
- **This build of Fan Monitor is not authorized to change settings.** Only the Developer ID release, or a build a
  source install names with `--trust-app`, may change the service's settings ([building](../BUILDING.md)).
- **Energy mode**, in the **Energy** tab: **This Mac does not report an energy mode for this power source.**
