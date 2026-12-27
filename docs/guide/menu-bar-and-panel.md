# The menu bar and the panel

Click the temperature in the menu bar to open the panel. Its tabs are **Overview**, **Energy**, **Battery**,
**History** and **Processes**. The **Battery** tab appears on Macs that provide battery power readings. Opening
Fan Monitor again from Finder or Spotlight opens the same panel.
A second click on the temperature closes it, and so do a click anywhere else and Esc.
Back to the [guide](../README.md#user-guide).

## The menu bar item

The number is the chip's temperature: the average of the hottest chip sensor over the profile's window (about 30 s
for Moderate, 15 s for Aggressive). Right after a start or a wake, while `fancurve` is still measuring, it is the
hottest sensor's reading. Its colour says who runs the fans.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/menu-bar-dark.png">
  <img src="../img/menu-bar-light.png" width="900" alt="Six menu bar items: 63° in black for Apple runs the fans, 84° in orange for fancurve runs the fans, 101° in red for Max cooling, 80° in blue with a hand for By hand, 84° with a red 1 for An app is using the microphone, and 84° with a triangle for fancurve isn't running">
</picture>

| The menu bar shows | Meaning |
|---|---|
| a plain number | Apple runs the fans: the Apple profile, a chip below the curve, macOS already spinning them faster than the curve would, or **The fans stay with Apple** |
| an orange number | `fancurve` runs the fans above Apple's speed |
| a red number, or a red **—°** | full speed: **Max cooling**, or the sensors don't answer (**—°**); also **Fans held at maximum** and **No one is driving the fans** |
| a blue number and a hand | **By hand**: you set the fans |
| a small tortoise | the fans are quiet, for a call, **Stay Quiet** or **Quiet Fans**, and the energy mode is no higher than Automatic. It takes the hand's place: manual mode waits during quiet |
| a small cup | **Keep awake** is holding the Mac awake. It comes after the hand or the tortoise and before the red **1**; not while it waits for the screen to lock or is paused on battery. The tooltip and VoiceOver say **Keeping the Mac awake until 14:40**. The hot rule adds no symbol |
| a small plug | **The charger isn't enough** or **The charger gives no power**: the Mac is plugged in and the battery drains, and not because macOS chose the battery. It comes after the cup and before the red **1**. The tooltip and VoiceOver add the same words. Clicking the menu bar item with the plug opens **Battery**. [More](behaviours.md#the-charger) |
| a red **1** | a browser or a call app uses the microphone, and **During calls** is **Ask**: the panel asks **Quiet the fans until the call ends?**; or a quiet call seems over: **The call seems over** |
| a triangle | `fancurve` isn't running: the card says who has the fans. It wins over every other symbol |

The item is redrawn only when what it shows changes. VoiceOver and the tooltip read the same state in words.

## The panel

The panel is 420 × 640 points, the same for every tab. Its footer has:

- the state of the service, such as **fancurve running, last reading 2 s ago**, or **Waiting for approval** with a
  **Login Items…** button, or **Set up…** while the service needs installing, approving or updating;
- the gear, which opens [Settings](settings.md) on the tab you used last;
- **Quit** (⌘Q), which quits the app. The service keeps running the fans without it.

## Overview

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/overview-dark.png">
  <img src="../img/overview-light.png" width="400" alt="The Overview tab: 84.1 °C average over the last 30 seconds, 85.0 °C now on sensor TVD0, a card saying fancurve holds the fans at 4,000 rpm, the Moderate profile with its six levels, two fans at about 4,000 rpm, the By hand slider and the Quiet Fans switch">
</picture>

From the top:

- **The temperature.** On the left the average (**Average, last 30 s**), on the right the current reading and its
  sensor's key (**Now on** TVD0).
- **The card** says what is happening and what comes next. For example **fancurve holds the fans at 4,000 rpm**
  (**3,765–4,300 rpm**, the slowest and the fastest, where the fans run different speeds), with
  the band it is in and how the fans will come down; **Down to 3,500 rpm in 0:14**, with where the way down stops at
  the average of now (**One level every 20 s down to 3,500 rpm, then 2,800 rpm once the average is below 64 °C.**,
  see [coming down](fans.md#going-up-and-coming-down)); **Apple runs the fans**; **Max cooling**; **Measuring after
  wake**; **Quiet for your call** or **Fans kept quiet**, which also says the energy mode (**Low Power since 10:01** when the chip got hot); **Manual: both fans at 60%** (**Manual: fan 1 at 60%** when a fan's limits look wrong and it stays with Apple); **fancurve isn't running**. When `fancurve`
  says it doesn't drive the fans it would, the card says what it decided:
  - **The fans stay with Apple** (amber), with why: **macOS is driving the fans: fancurve tries again at 14:28.**, or
    a fan's limits look wrong on a Mac where `fancurve` drives every fan or none (M3 and M4 laptops), or on any Mac
    when no fan's limits read right. The curve's level
    is dashed, as one it would use. At max cooling and with the sensors silent the red card says so in its title:
    **Max cooling: the fans stay with Apple** ([what to do](../FAQ.md#the-panel-says-the-fans-stay-with-apple)).
  - **Fans held at maximum** (red): macOS can't take the fans back, so `fancurve` keeps them at full speed, whatever
    the profile or **By hand** ask ([what to do](../FAQ.md#the-panel-says-fans-held-at-maximum)).
  - **No one is driving the fans** (red), the same with a fan that isn't held at its maximum either: a cooling failure,
    also at max cooling and with the sensors silent ([what to do](../FAQ.md#the-panel-says-no-one-is-driving-the-fans)).
  - **fancurve isn't running** (amber) says who has the fans, as the Mac reads them (each fan's mode and `Ftst`):
    **Apple controls the fans.**, **This Mac has no fans.**, **macOS drives the fans for now.** (every fan held by
    macOS, `Ftst` still set) or **Can't tell who has the fans. If they stay at a fixed speed, restart the Mac.** (also
    when `Ftst` reads a value it never has). With **The fans are set manually: by another app, or left by fancurve.**
    (**A fan is set manually: …** when not all of them are) or **macOS can't take the fans back right now: something
    holds them.** (a fan macOS has let go while `Ftst` is still set) it adds **If no app of yours is running the fans,
    restart the Mac: …**. When the fans aren't back with macOS after **Remove**, Settings says who has them the same
    way, with the same advice, except that every fan on automatic with an `Ftst` that can't be read gives **Can't tell
    who has the fans.** there (after **Update** or **Repair** too), and that **macOS drives the fans for now.** and
    **Can't tell who has the fans.** are followed there by **Restart the Mac: …**. Only a running `fancurve` knows
    whether a fan is driven (another app holds the fans as it does), so this card and the menu bar are never red, and
    the fan rows say what the Mac reads.

  A card that needs a decision carries its button, such as **Back to Moderate** while you set the fans by hand.
- **One line under the card.** First, with a triangle, a fan `fancurve` drives that stands still: **Fan 2 isn't
  turning: fancurve asks for 5,777 rpm** ([what to do](../FAQ.md#a-fan-row-says-not-turning)). Then, with a plug,
  **The charger isn't enough: the battery is draining** or **The charger gives no power: the battery is draining**, which
  opens the [Battery tab](#battery)
  ([what to do](../FAQ.md#the-battery-drains-while-the-mac-is-plugged-in)). Otherwise, for [Keep awake](behaviours.md#keep-the-mac-awake), **Keeping the Mac awake until 14:40**, **Will keep the Mac awake once
  you lock the screen.** or **Keep awake paused: battery at 20% or less**. Otherwise **Keeping the Mac awake while it's
  hot**, when [that setting](behaviours.md#keep-the-mac-awake-while-its-hot) is holding off sleep, or **Not keeping the
  Mac awake: battery at 20% or less**, when it would but the battery is low. The Keep awake and hot-rule lines
  open the [Energy tab](#energy) when you click them.
- **Profile**, with the power source in use and the profile menu: **Apple** under **Apple runs the fans**,
  **Moderate** and **Aggressive** under **fancurve runs the fans**, then **Settings…**, which opens **Settings › Fans**.
  On Macs with a battery, **Settings…** also shows the other power source's profile. [Profiles and the curve](fans.md)
  explains each one.
- **The curve**: the profile's six levels, from **Apple** to **Max**, with the temperature where each starts and
  Fan 1's speed on this Mac; where the fans differ, the pointer on a level shows each fan's
  ([each fan's speeds](fans.md#each-fans-speeds)). The filled segment is the level in use and the marker is where the average is. A dashed segment is the level the
  profile would use while something else has the fans: **By hand**, a quiet call, macOS (**The fans stay with Apple**),
  nobody (**No one is driving the fans**), or a service that isn't running.
  While the fans come down, the next level is tinted orange, the levels after it paler, and the one where they stop
  at the average of now has an orange dashed border. The bands are where each level starts on the way up: coming
  down, a level is given up only once the average is 4 °C under its start, so the marker can sit in a lower band than
  the level where the fans stop.
- **The fans**: for each fan its minimum, current and maximum speed (**Min — Current — Max rpm**) and who has it
  under **Control**: `fancurve` with the curve's speed for that fan, **Apple** (automatic, or **limits look wrong** for a
  fan `fancurve` can't drive, [what to do](../FAQ.md#a-fan-row-says-limits-look-wrong)), **Manual** with its target, or
  **No one** (**not at maximum**) with **No one is driving the fans**. A fan
  still climbing to a new speed says **spinning up…**; one that `fancurve` drives and that has stood still for 10
  seconds says **not turning**, in amber. One whose minimum or maximum reads wrong from the start says **limits look
  wrong**: `fancurve` leaves it to Apple ([when in doubt](fans.md#when-in-doubt-louder)). At full speed a fan's sensor
  reads a few rpm over the maximum: less than 1% over shows as the maximum, more shows as read.
- **By hand**: drag the slider to set both fans yourself, and pick how long in **For**. See
  [By hand](fans.md#by-hand).
- **Quiet Fans**: a switch under By hand that hands the fans to Apple, as a quiet call does, until you turn it off.
  See [Quiet Fans](behaviours.md#quiet-fans).

A Mac without fans shows **This Mac has no fans** and no fan rows or slider.

## Energy

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/energy-dark.png">
  <img src="../img/energy-light.png" width="400" alt="The Energy tab showing Keep awake and its options, Lid closed and safeguards, the switch Keep the Mac awake while it's hot, and Energy mode for the power adapter and battery">
</picture>

- **Keep awake**: **Keep the Mac awake** for **15 minutes**, **1 hour**, **2 hours** or **Until I turn it off**, with
  **Turn Off** beside it while it is on, and under it **Only while the screen is locked**, **Keep the display on
  too**, **Only while I'm the user on screen** and **On battery, stop at**. It is the app's own and works without the
  fan service. See [Keep the Mac awake](behaviours.md#keep-the-mac-awake).
- **Lid closed and safeguards**: opens **Other apps › Step in when a closed Mac gets hot** on MacBooks, and the
  **Sleep**, **Stay awake on power** and **Sleep above** choices on MacBooks with fans. Recent protective actions
  also appear in Overview, which distinguishes a sleep request from a confirmed sleep. See [Lid closed and safeguards](behaviours.md#lid-closed-and-safeguards).
- **Keep the Mac awake while it's hot**, on by default: while the chip is hot the Mac doesn't go to idle sleep, so the
  fans can keep cooling it. The note under the switch says when (**At 68 °C or more**, and on battery above 20%); the
  info button beside it opens the full explanation. At 20% or less on
  battery the note starts with **Paused: the battery is at 20% or less.** See
  [keep awake](behaviours.md#keep-the-mac-awake-while-its-hot).
- **Energy mode**: **Automatic**, **Low Power** or **High Power** for the power adapter and for the battery, the same
  setting as in System Settings › Battery. See [energy mode](behaviours.md#energy-mode).

On desktop Macs, **Energy mode** shows only **Power adapter**. The tab leaves out the battery threshold, battery
messages and **Lid closed and safeguards**.

The hot rule and Energy mode need the fan service: without it their controls are dimmed and the note says **Needs
fancurve running.** Keep awake does not.

## Battery

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/battery-dark.png">
  <img src="../img/battery-light.png" width="400" alt="The Battery tab showing 69 W delivered by a 100 W charger, and one hour of charger delivery, Mac draw and battery charge. The chart marks when the battery drained while plugged in and when it recharged.">
</picture>

- **Power** shows what the charger gives against its rating, for example **69 W of 100 W**. The bar shows what the
  **Mac** uses, what goes into the **Battery** and what is **Spare**. The line underneath says how it is going.
  [The charger](behaviours.md#the-charger)
- **Power history** defaults to **6 h**. Choose **10 min**, **1 h**, **6 h**, **24 h** or **7 days**. **Power**
  enlarges the watts chart and **Battery** enlarges the charge chart. Point at either chart to read the values at
  that time. The summary shows how much charge drained and recovered, the change from first to last, and the recorded
  span when it covers less than the chosen range. [Power history](behaviours.md#power-history)

## History

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/history-dark.png">
  <img src="../img/history-light.png" width="400" alt="The History tab over 7 days: chip temperature with its average and min–max band, markers for By hand, Max cooling and profile changes, grey bands while the Mac slept, the speed of each fan, and a summary with the peak, Max cooling twice, 2 h 30 min by hand and 3 days asleep">
</picture>

Pick a range: **10 min**, **1 h**, **6 h**, **24 h** or **7 days**.

- **Chip °C**: the **Average**, with the **Reading** over 10 minutes and the **Min–max** band over longer ranges.
  The left axis shows the curve's levels and the right axis their temperatures; over 10 minutes the band of the level
  in use is shaded.
- Below it, the events: **By hand**, **Max cooling** and **Profile change**; grey bands are **Asleep**.
- **Fans, rpm**: the speed of each fan.
- Point at the chart to read the values at that time, including whether the Mac was in Power Nap.
- At the bottom: the **Peak** temperature, how many times **Max cooling** ran, the time **By hand** and the time
  **Asleep**.

The history comes from `fancurve`: temperatures and fan speeds every 5 s for the last 24 hours and every minute for 7
days, plus events and the processes that used the most power each minute. The app reads new samples from fixed-size
files in `/var/db/fancurve`.

## Processes

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../img/processes-dark.png">
  <img src="../img/processes-light.png" width="400" alt="The Processes tab, Over time, last 24 hours: stacked bars of power by process with the chip's temperature as a coloured strip above, and a table of energy, peak power and time on top for java, clang, Google Chrome, WindowServer and Xcode">
</picture>

What uses the power that heats the chip.

- **Now**: every process with its **Power**, **CPU** and **Memory**, and **All processes** in watts. Click a column
  to sort by it. Select a process to see how long it has been running, what started it, and its arguments. Your own processes have
  **Quit…**, which asks first and offers **Force Quit** if one doesn't stop; a system process says **System process:
  only macOS can stop it**. An app that runs from Documents, Desktop, Downloads, a cloud folder or another disk has a
  letter instead of its icon, and no version: macOS asks you before an app opens files there, so Fan Monitor doesn't.
- **Over time**: **Power by process** for the range you pick, from **10 min** to **7 days**, with the chip's
  temperature as a coloured strip above and the time asleep shaded. The table gives each process's **Energy**, its
  **Peak** power and how long it was **On top**.

The processes come from `fancurve`'s history and stay on your Mac.
