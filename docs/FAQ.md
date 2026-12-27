# FAQ

Each entry is titled by what you see. Back to the [documentation](README.md).

- [The menu bar shows a triangle and the panel says "fancurve isn't running"](#the-menu-bar-shows-a-triangle-and-the-panel-says-fancurve-isnt-running)
- [Install… says "macOS did not register the fan service"](#install-says-macos-did-not-register-the-fan-service)
- [Settings are grey: "Needs fancurve running" or "not authorized"](#settings-are-grey-needs-fancurve-running-or-not-authorized)
- [The panel says "Waiting for approval"](#the-panel-says-waiting-for-approval)
- [The fans stay at a fixed speed after Remove or a crash](#the-fans-stay-at-a-fixed-speed-after-remove-or-a-crash)
- [The panel says "Fans held at maximum"](#the-panel-says-fans-held-at-maximum)
- [The panel says "No one is driving the fans"](#the-panel-says-no-one-is-driving-the-fans)
- [The fans are louder than I expected](#the-fans-are-louder-than-i-expected)
- [The fans stay fast after the chip cooled down](#the-fans-stay-fast-after-the-chip-cooled-down)
- [The fans don't spin, or spin slowly](#the-fans-dont-spin-or-spin-slowly)
- [The panel says "The fans stay with Apple"](#the-panel-says-the-fans-stay-with-apple)
- [The levels show different rpm than on another Mac](#the-levels-show-different-rpm-than-on-another-mac)
- [A fan row says "not turning"](#a-fan-row-says-not-turning)
- [A fan row says "limits look wrong"](#a-fan-row-says-limits-look-wrong)
- [The chip is hot but the fans are slow](#the-chip-is-hot-but-the-fans-are-slow)
- [The Mac is slower and the screen dimmer during a call](#the-mac-is-slower-and-the-screen-dimmer-during-a-call)
- [The energy mode shows "—", or has no High Power](#the-energy-mode-shows--or-has-no-high-power)
- [The Mac slept with Keep awake on](#the-mac-slept-with-keep-awake-on)
- [The battery drains while the Mac is plugged in](#the-battery-drains-while-the-mac-is-plugged-in)
- [macOS is using the battery before the charger](#macos-is-using-the-battery-before-the-charger)
- [Keep awake says paused](#keep-awake-says-paused)
- [Keep awake came back after a restart](#keep-awake-came-back-after-a-restart)
- [My Mac no longer sleeps by itself on the charger](#my-mac-no-longer-sleeps-by-itself-on-the-charger)
- [My Mac went to sleep with the lid closed](#my-mac-went-to-sleep-with-the-lid-closed)
- [Fan Monitor shut down my Mac](#fan-monitor-shut-down-my-mac)
- [My Mac went to sleep or shut down while another app kept it awake](#my-mac-went-to-sleep-or-shut-down-while-another-app-kept-it-awake)
- [Another app turned sleep off](#another-app-turned-sleep-off)
- [The fans run after sleep, or with the lid closed](#the-fans-run-after-sleep-or-with-the-lid-closed)
- [macOS says Fan Monitor is damaged or can't be checked](#macos-says-fan-monitor-is-damaged-or-cant-be-checked)
- ["Fan Monitor would like to access files in your Documents folder"](#fan-monitor-would-like-to-access-files-in-your-documents-folder)
- [A runaway command is reported but not stopped](#a-runaway-command-is-reported-but-not-stopped)
- [Opening Fan Monitor again shows no window, or I see two icons](#opening-fan-monitor-again-shows-no-window-or-i-see-two-icons)
- [Fan Monitor doesn't open at login](#fan-monitor-doesnt-open-at-login)
- [The language doesn't change](#the-language-doesnt-change)
- [How do I uninstall everything?](#how-do-i-uninstall-everything)
- [Do my settings survive an update or a reinstall?](#do-my-settings-survive-an-update-or-a-reinstall)
- [What does Fan Monitor send over the network?](#what-does-fan-monitor-send-over-the-network)
- [Does Fan Monitor listen to my calls?](#does-fan-monitor-listen-to-my-calls)
- [Why does it need a service that runs as root?](#why-does-it-need-a-service-that-runs-as-root)
- [Does it work on an Intel Mac?](#does-it-work-on-an-intel-mac)
- [Can it damage my Mac, or void the warranty?](#can-it-damage-my-mac-or-void-the-warranty)
- [Does it drain the battery?](#does-it-drain-the-battery)
- [Something is wrong: how do I report it?](#something-is-wrong-how-do-i-report-it)

## The menu bar shows a triangle and the panel says "fancurve isn't running"

The service that runs the fans is not running, so it doesn't drive them: the card says who has them, as the Mac
reads them, such as **Apple controls the fans.**, **The fans are set manually: by another app, or left by fancurve.**,
**macOS can't take the fans back right now: something holds them.** or **Can't tell who has the fans.** Without the
service Fan Monitor can't tell whether a fan is driven, so this card is never red. **Settings › About › Fan
service** says why the service isn't running.

**Solution:** open **Settings › About** and press the button it offers: **Install…** when it says **Not
installed**, **Login Items…** when it says **Waiting for approval**, **Repair** when it says
**Installed, not running**, or when an update of the service failed. If the app is not in the Applications folder,
move it there and open it again: macOS starts the service only from there.

## Install… says "macOS did not register the fan service"

macOS registers the service only from the notarized release, run from the Applications folder. Another copy says
**Move Fan Monitor to the Applications folder and open it from there: macOS starts the service from where the app
is.** or fails to register.

**Solution:** download the release from [GitHub Releases](https://github.com/filnik/mac-fans/releases/latest), move it
to Applications, open it from there and press **Settings › About › Install…** again. If it still fails,
**Settings › About › Help › Report a Problem…**.

## Settings are grey: "Needs fancurve running" or "not authorized"

- **Needs fancurve running.** The service isn't running: see the [entry above](#the-menu-bar-shows-a-triangle-and-the-panel-says-fancurve-isnt-running).
- **Needs a newer fancurve.** The service is older than the app.
- **This build of Fan Monitor is not authorized to change settings.** Only the release from GitHub, or a build a
  source install names, may change the service's settings.

**Solution:** an older service is updated by the app itself after an update, once no call is on, the fans aren't
set by hand and the chip has cooled down, or after 15 minutes of heat (**Update pending**); if that fails,
**Settings › About › Repair**. For the others, install the release from
[GitHub Releases](https://github.com/filnik/mac-fans/releases/latest) and approve its service.

## The panel says "Waiting for approval"

macOS registered the service and waits for an administrator to allow it.

**Solution:** press **Login Items…** in the panel's footer, or open **System Settings › General › Login Items &
Extensions** (on macOS 14, **Login Items**), and turn Fan Monitor on. It takes an administrator's password.
**Settings › About** then says **Running**.

## The fans stay at a fixed speed after Remove or a crash

When `fancurve` stops by any means it hands the fans back to Apple first, and if the SMC refuses it leaves them at
maximum rather than low. If the app crashes, the service goes on running the fans; if the service crashes, macOS
starts it again. A fixed speed after **Remove** comes with a message that says who has them and when to restart the
Mac, such as **Removed. The fans are set manually: by another app, or left by fancurve. If no app of yours is running
the fans, restart the Mac: …**

**Solution:** restart the Mac: macOS takes the fans back at boot. With a [source checkout](BUILDING.md),
`sudo ./fans auto` does the same without a restart. On M3 and M4 laptops a stuck `Ftst` can keep them at full speed
until a restart ([compatibility](guide/compatibility.md#what-is-known-not-to-be-perfect)).

## The panel says "Fans held at maximum"

On M3 and M4 laptops `fancurve` unlocks the fans with the SMC key `Ftst` and gives them back by clearing it. When `Ftst`
doesn't clear, macOS can't take the fans back, so `fancurve` holds every fan at its maximum rather than leave it to
nobody, whatever the profile, **By hand** or a call ask. The card is red, the menu bar number too, and the row of
each fan it holds says **maximum**; a fan macOS still drives itself says **Apple**, **automatic**. `fancurve` keeps
trying to clear `Ftst`. If it stops meanwhile, its **fancurve isn't running** card says who has the fans, as the Mac
reads them, such as **The fans are set manually: by another app, or left by fancurve. …**

**Solution:** wait: once `Ftst` clears the fans go back to Apple and the profile goes on. If the card stays, restart
the Mac: macOS takes the fans back at boot.

## The panel says "No one is driving the fans"

The same as [Fans held at maximum](#the-panel-says-fans-held-at-maximum), but a fan doesn't stay at its maximum either:
nobody drives it, and the card names it: **Fan 2 isn't held at its maximum, and macOS can't take it back.** Its row says
**No one**, **not at maximum**. It is a cooling failure, and the card says it at **Max cooling** and with the sensors
silent too. `fancurve` keeps trying while it runs, and keeps the Mac from idle sleep meanwhile. Only it can tell that
nobody drives a fan: if it stops, the card becomes **fancurve isn't running**, amber, with who has the fans as the
Mac reads them, such as **The fans are set manually: by another app, or left by fancurve. …**

**Solution:** save your work and restart the Mac: macOS takes the fans back at boot. If it happens again,
**Settings › About › Help › Report a Problem…**.

## The fans are louder than I expected

The card on **Overview** says who is running the fans and why. The usual reasons:

- the profile is **Aggressive**, which starts at 62 °C;
- the fans are set **By hand** (blue number with a hand);
- **Max cooling** (red number): the chip read 105 °C or more twice, and the fans stay at full speed until it is below
  100 °C;
- the sensors don't answer (red **—°**): full speed until they do;
- the energy mode is **High Power**, which uses the fans for performance.

**Solution:** **Settings › Fans › Profile by power source**: choose **Moderate**, or **Apple** to leave the fans to
macOS. To end By hand, press **Back to** the profile on the card.

## The fans stay fast after the chip cooled down

`fancurve` brings the fans down one level at a time, never in one jump, and gives up a level only once the average
is at least 4 °C below where that level starts. The bands on the **Profile** curve show where each level starts on
the way up, so the marker can sit in a lower band than where the fans will stop: with Aggressive at 64.3 °C it sits in
2,800's band, and the fans come down from 4,300 to 3,500 rpm and stay there until the average is below 64 °C. The
pace depends on who made the heat: a level every 20 seconds once the process behind it has finished, every 30
seconds once the chip has been cool for a minute or with nobody to name, every 3 minutes while the process is still
at work, and 90 seconds at the lowest speed before Apple takes the fans back
([coming down](guide/fans.md#going-up-and-coming-down)). The card says the next step and where the way down stops:
**Down to 3,500 rpm in 0:14** and **One level every 20 s down to 3,500 rpm, then 2,800 rpm once the average is below
64 °C.** The curve tints the next level and puts an orange dashed border where the fans stop.

**Solution:** nothing is wrong: the fans come down as the average does. To let them come down sooner, end the work
the card names (**Holding while** it **is busy**). To run them slower at the same temperature, **Settings › Fans ›
Profile by power source**: choose **Moderate**, which starts at 68 °C, or **Apple**.

## The fans don't spin, or spin slowly

Below 68 °C (62 °C with Aggressive) `fancurve` leaves the fans to Apple, which keeps them at their minimum or stops
them. Other reasons: the profile is **Apple**; a call is quiet (**Quiet for your call**) or **Quiet Fans** is on (**Fans kept quiet**); the service isn't running
(a triangle in the menu bar); on M3 and M4 laptops macOS refused to give up the fans, and `fancurve` waits 10
minutes before trying again. A MacBook Air has no fans: the panel says **This Mac has no fans**.

**Solution:** read the card on **Overview**; for **The fans stay with Apple**, see the
[next answer](#the-panel-says-the-fans-stay-with-apple). To end a quiet call press **End Now** or turn **Quiet Fans** off; to start the curve earlier,
**Settings › Fans › Profile by power source › Aggressive**.

## The panel says "The fans stay with Apple"

`fancurve` would drive the fans, but it leaves every fan to macOS, and the amber card says why:

- **macOS is driving the fans: fancurve tries again at 14:28.** Under heavy load macOS can refuse to give the fans up.
  `fancurve` doesn't fight it: it leaves them to macOS for 10 minutes, then tries again.
- **Fan 2's limits look wrong, so fancurve leaves the fans to Apple.** The Mac reported a speed range no fan has for
  that fan, such as a maximum of 65,535 rpm. On M3 and M4 laptops `fancurve` drives every fan or none, so all of them
  stay with macOS until the limits read right.

The profile's level is dashed on the **Profile** bar, and the fan rows say **Apple**. At **Max cooling** and with the
sensors silent the red card says it in its title, **Max cooling: the fans stay with Apple**, and in manual mode the card
adds **Manual resumes when fancurve can.** macOS protects the chip meanwhile.

**Solution:** for macOS, wait for the time on the card, or choose a profile or press **Back to …**: any change from the
app makes `fancurve` try again at once. For limits, see [A fan row says "limits look wrong"](#a-fan-row-says-limits-look-wrong).

## The levels show different rpm than on another Mac

Each level's speed depends on the fans, whose limits `fancurve` reads from the Mac. A fan runs every level below its
maximum at the same speed on every Mac, the levels above spread evenly below its maximum, and on fans faster than the
16-inch's every level is faster in proportion. Moderate runs 2,500, 3,200, 4,000 and 4,800 rpm on fans that
reach 5,777 rpm (16-inch MacBook Pro with M2 to M5 Pro or Max); on a 16-inch with M1 Pro (4,296 and 4,744 rpm) the
same up to 4,000, then 4,148 rpm on Fan 1 and 4,372 rpm on Fan 2; and 3,387 to 6,502 rpm on fans that reach
7,826 rpm ([every level](guide/fans.md#each-fans-speeds)). The two fans of one Mac can differ too: the **Profile** bar
shows Fan 1's speeds, the pointer on a level shows each fan's, and the card gives the slowest and the fastest:
**fancurve holds the fans at 3,765–4,300 rpm**. Until 9 Dec 2026 every Mac ran the same rpm, cut at its fans'
maximum, so on a Mac with smaller fans the upper levels were all full speed.

**Solution:** nothing is wrong: on every Mac the levels start at the same temperatures and come down after the same
waits. For fans that start sooner, **Settings › Fans › Profile by power source › Aggressive**; for a speed of your
own, the **By hand** slider on **Overview**.

## A fan row says "not turning"

`fancurve` drives that fan, but it has read under about 100 rpm for 10 seconds or more. Its row on **Overview** says
**not turning** in amber, and a line under the card names the fan and the speed it is asked for: **Fan 2 isn't
turning: fancurve asks for 5,777 rpm** (**…is driving it at its maximum** when the SMC reports neither the fan's
target nor its maximum). `fancurve` asks it for its maximum until it turns, and keeps driving it.
When **Quiet Fans** goes on and off within seconds, the fans go to Apple and straight back while they still coast,
and a fan can then stand still for about 13 seconds (seen on a 16-inch MacBook Pro with M1 Pro): the line goes away
once it turns. A fan that is still climbing to a new speed says **spinning up…** instead.

**Solution:** wait a few seconds. If the fan stays still, test it with Apple Diagnostics: shut the Mac down, press and
hold the power button until the startup options appear, then press ⌘D. If Apple Diagnostics finds nothing,
**Settings › About › Help › Report a Problem…**. macOS keeps protecting the chip meanwhile, and **Max cooling** still
applies.

## A fan row says "limits look wrong"

The Mac reported a minimum or maximum speed for that fan that no fan has (its **Max** column shows it, such as
65,535), so `fancurve` doesn't drive that fan: it has no speed it can trust. The fan stays with Apple. On Macs without
`Ftst`, all but the M3 and M4 laptops, `fancurve` drives the other fans as usual, and the card names the one left to Apple: **Fan 2's
limits look wrong, so it stays with Apple.**; **By hand** says **Manual: fan 1 at 60%**. On M3 and M4 laptops it leaves
every fan to Apple: [The panel says "The fans stay with Apple"](#the-panel-says-the-fans-stay-with-apple).

**Solution:** `fancurve` takes the fan as soon as its limits read right. If the row stays, restart the Mac; if it is
still there after the restart, **Settings › About › Help › Report a Problem…**.

## The chip is hot but the fans are slow

That is the **Apple** profile: macOS waits until the chip is around 99 °C before it speeds the fans up. With Apple the
menu bar number stays plain, not orange.

**Solution:** **Settings › Fans › Profile by power source**: choose **Moderate** (from 68 °C) or **Aggressive**
(from 62 °C) for the power source you use. There is one setting for the power adapter and, on a Mac with a battery, one for the battery.

## The Mac is slower and the screen dimmer during a call

During a quiet call the energy mode never goes up: **High Power** becomes **Automatic**. If the chip gets hot (the
average at 90 °C, or a reading at 100 °C) it goes to **Low Power** until the call ends, which slows the Mac and dims
the screen, instead of making the fans louder. The card on **Overview** says **Low Power since** the time, and
the **Energy** tab says **Low Power for the call**.

**Solution:** to get the performance back, end the quiet: **End Now**, or **Quiet Fans** off on **Overview**. To keep
fans and energy mode as they are during calls, **Settings › General › During calls › Quiet the fans › Off**.

## The energy mode shows "—", or has no High Power

On a Mac without High Power, such as a 16-inch MacBook Pro with M1 Pro, macOS has only Low Power Mode. Fan Monitor
then offers **Automatic** and **Low Power** in **Energy › Energy mode**, and **High Power** only on a Mac
that has it, as System Settings › Battery does. A fan service older than 9 December 2026 could not read the mode of
these Macs at all: both menus showed **—** and were grey, and a call could not lower the mode.

**Solution:** for **—**, update Fan Monitor: the new version brings its fan service and installs it by itself
([update](guide/service.md#update)); **Settings › About › Fan service** says **Update pending** until then. A service
installed from source is updated with `sudo ./install.sh` from the new source. If the note under the menus then says
**This Mac does not report an energy mode for this power source.**, macOS has no energy mode there: there is nothing
to set. No **High Power** in the menu is not a fault: this Mac has none.

## The Mac slept with Keep awake on

**Keep awake** stops idle sleep. Closing the lid follows **Energy › Lid closed and safeguards** and macOS.
Choosing Sleep in the Apple menu puts the Mac to sleep. Keep awake lets go when its time is up, at **Turn Off**,
and while it is paused or waiting. The cup shows while it holds the Mac awake.

**Solution:** keep the lid open (the display can still turn off). Look for the cup in the menu bar, and in **Energy ›
Keep awake** for the time it ends and for **Keep awake paused** or **Will keep the Mac awake once you lock the
screen.** ([Keep the Mac awake](guide/behaviours.md#keep-the-mac-awake)).

## The battery drains while the Mac is plugged in

The menu bar has a small plug after the number, **Overview** says **The charger isn't enough: the battery is draining**,
and the **Battery** tab says **Not enough: the battery drains while plugged in.** The Mac uses more than the charger
gives: the battery makes up the rest, so it empties slowly even while plugged in. Usual causes are a charger of too few
watts, a cable rated for less than the charger, or a port that gives less. **Power** shows **Charger gives** against
what the charger and the cable agreed on, for example **30 W of 30 W** while the **Mac** uses 45 W.
**Power history** highlights the times the battery drained while plugged in.

If they say **The charger gives no power** instead, the charger is connected but gives about 0 W and the charge is under
75%: a bigger charger would not help.

**Solution:** use a charger of at least the size **Battery › Power** names, for example **Use a charger of at least
60 W, and a cable rated for it.**, and a cable rated for that power, in a port that supplies it. A MacBook's own USB-C
charger and cable are the safe choice. Or use less: quit the app that makes the Mac work hard. For **The charger gives no
power**, check the charger, the cable and the port: try another cable or port first. **Not enough** clears 60
seconds after the battery stops draining; **The charger gives no power** as soon as the charger gives power again (after
20 seconds of it if the plug or cable keeps losing contact). To stop the notification, turn off **Settings › General › Notifications ›
Notify when the charger isn't enough** ([the charger](guide/behaviours.md#the-charger)).

## macOS is using the battery before the charger

The **Battery** tab says **macOS is using the battery before the charger (Optimized Battery Charging).**, **Charger gives**
is about 0 W and the charge goes down although the Mac is plugged in. **Power history** marks it with grey stripes. This
is macOS's choice, not a fault: to reduce battery wear it brings the charge down, usually to 80%, and then goes back to
the charger by itself.

**Solution:** nothing to do. To charge fully this time, choose **Charge to Full Now** in macOS's battery menu. To stop it
from happening, open **System Settings › Battery**, click the info button next to **Charging** (or **Battery Health**) and
turn off **Optimized Battery Charging** ([Apple's page](https://support.apple.com/102338)). If the charge falls under 75%,
Fan Monitor warns that the charger gives no power ([the charger](guide/behaviours.md#the-charger)).

## Keep awake says paused

**Keep awake paused: battery at 20% or less** (or the limit you chose in **On battery, stop at**): the Mac is on
battery at that charge or less, so Keep awake lets the Mac sleep as usual to save what is left. It goes on again by
itself when you plug in. It also pauses while another user's session is on the screen, if **Only while I'm the user
on screen** is on, and goes on when you are back. **Will keep the Mac awake once you lock the screen.** is not a pause:
**Only while the screen is locked** is on, and Keep awake starts when you lock the screen.

**Solution:** plug in the power adapter. To keep it going lower on battery, choose a lower charge, or **Off**, in
**Energy › Keep awake › On battery, stop at**; for the user, switch **Only while I'm the user on screen** off.

## Keep awake came back after a restart

**Until I turn it off** is kept: it comes back after an update of Fan Monitor, a crash, **Quit** and a restart of the
Mac, with the same limits, as soon as Fan Monitor is open again. After a restart that means at login with **Settings ›
General › Open at login** on, otherwise the first time you open the app. A time (**15 minutes**, **1 hour**, **2
hours**) comes back only for what was left of it. The limits still apply: on battery at or below the limit it starts
paused.

**Solution:** **Energy › Keep awake › Turn Off**, or choose **Off**: it is forgotten and does not come back. To have
it end by itself, choose a time instead of **Until I turn it off**
([Keep the Mac awake](guide/behaviours.md#keep-the-mac-awake)).

## My Mac no longer sleeps by itself on the charger

When **Stay awake on power** is ready, it prevents idle sleep on power even with the lid open. The display can
still turn off.

**Solution:** Choose **Energy › Lid closed and safeguards › Sleep** to let macOS manage sleep on the charger.

## My Mac went to sleep with the lid closed

**Solution:** Open **Energy › Lid closed and safeguards**. Check **Stay awake on power**, connect power and open
the lid until the Mac is ready to stay awake. When the closed Mac gets hot, Fan Monitor turns on Low Power first. It can
ask for sleep if the Mac is still too hot a minute later, stays hot for ten minutes, was already in Low Power when it
got too hot, gets dangerously hot or loses a reading. Give it room to cool: a Mac that cools in Low Power stays awake.
Sleep can also follow unplugging, Fast User Switching or the app or fan service stopping.

## Fan Monitor shut down my Mac

**Solution:** Open the lid and give the Mac room to cool. A dangerously hot closed Mac can shut down after sleep
fails. If you were using **Stay awake on power**, Fan Monitor turns it off. Turn it back on for another session in
**Energy › Lid closed and safeguards › Stay awake on power**. If another app was keeping the Mac awake, see
[My Mac went to sleep or shut down while another app kept it awake](#my-mac-went-to-sleep-or-shut-down-while-another-app-kept-it-awake).

## My Mac went to sleep or shut down while another app kept it awake

When another app keeps a closed Mac awake with no external display connected, Fan Monitor can turn on Low Power
or put the Mac to sleep. It waits 30 seconds after the lid closes or the Mac wakes with the lid closed. If the Mac
gets dangerously hot and sleep fails, it can shut down. If sleep is off for the whole Mac, the last step is a shutdown
and the safeguard stays on. Fan Monitor shows the shutdown notice once at the next login.

**Solution:** Open the lid and give the Mac room to cool. Check **Energy › Lid closed and safeguards › Other apps ›
Step in when a closed Mac gets hot**. If sleep is off for the whole Mac, quit the app that disabled it or undo
that setting if you changed it yourself.

## Another app turned sleep off

**Solution:** When **Energy › Lid closed and safeguards** says that another app turned sleep off, quit the app
that changed the system sleep setting. If you changed it from the terminal, undo that change before turning on
**Stay awake on power**.

## The fans run after sleep, or with the lid closed

During Power Nap (DarkWake), Fan Monitor runs the fans if the chip is hot. If the Mac stays in DarkWake on
the power adapter with `PreventSystemSleep` active, control resumes about 10 seconds after the sleep warning.
When macOS signals that the CPU will power down, `fancurve` hands the fans back to Apple and resumes control
when macOS reports that the CPU is back. If macOS sends no warning, the service detects the sleep from the
system clocks on waking and starts measuring again.

**Solution:** leave **Energy › Keep the Mac awake while it's hot** on to prevent idle sleep while the chip is hot.
Closing the lid can still put the Mac to sleep. See [Sleep, Power Nap and wake](guide/fans.md#sleep-power-nap-and-wake).
On the power adapter, `sudo pmset -c sleep 0` stops idle sleep altogether during long builds. The display still
turns off.

## macOS says Fan Monitor is damaged or can't be checked

The release is signed with a Developer ID and notarized by Apple, so macOS opens it without asking. A warning means
another copy: a test build (`Fan-Monitor-<version>-adhoc-UNSIGNED.dmg`), which opens only on the Mac that built it
and has no updater, or a broken download.

**Solution:** delete that copy and download `Fan-Monitor-<version>.dmg` again from
[GitHub Releases](https://github.com/filnik/mac-fans/releases/latest).

## "Fan Monitor would like to access files in your Documents folder"

macOS asks this, or the same about Desktop, Downloads, a cloud folder or another disk, when an app opens a file there.
Up to version 0.1.8 the **Processes** tab did: for each app in the list it opened the app's own files to get its icon,
name and version, and an app of yours was running from that folder. It did nothing else there, and nothing left the
Mac. Later versions don't open the files of an app kept in one of those places: its row has a letter instead of the
icon, and its details have no version.

**Solution:** click **Don't Allow**. Only the icons and the details of the apps kept there change; the fans, the
temperatures and the rest work the same. To change the answer later, **System Settings › Privacy & Security ›
Files & Folders** (on macOS 14, **Files and Folders**) › **Fan Monitor**.

## A runaway command is reported but not stopped

On macOS 27.3, Fan Monitor 0.1.8 takes many commands, such as `git`, Node and Python, for apps: it doesn't stop them,
and only warns about them if **Warn about any process whose memory explodes** is on. Up to 0.1.8 it also never stopped
Homebrew's, python.org's or Xcode's Python, on any macOS. Java and commands that can open windows are never stopped:
quit them in **Processes**.

**Solution:** update to 0.1.9 or later, then check **Settings › Processes › Runaway processes › Stop runaway
commands**. For commands you start yourself, set **Commands to stop** to **Any command**.

## Opening Fan Monitor again shows no window, or I see two icons

Fan Monitor is a menu bar app: it has no Dock icon and no window. Opening it again from Finder or Spotlight opens its
panel under the temperature in the menu bar. Only one copy runs at a time: a second copy opens the first one's panel
and quits.

**Solution:** click the temperature in the menu bar. If two temperatures show, quit both with **Quit** (⌘Q) in the
panel and open the copy in Applications.

## Fan Monitor doesn't open at login

The fan service starts with the Mac, but the app is a login item of its own. It is on by default, once; after
that, turning it off in the app or in System Settings keeps it off. **Remove** turns it off too. Without the app,
the menu bar shows no temperature and nothing quiets the fans during calls, stops runaway commands or installs
updates.

**Solution:** **Settings › General › Startup › Open at login**. If **Login Items…** shows next to it, press it and
turn Fan Monitor on under **Open at Login** in **System Settings › General › Login Items & Extensions** (on macOS
14, **Login Items**). If the switch is greyed, move Fan Monitor to the Applications folder and open it from there.
If you added Fan Monitor there by hand with **+** and it now shows twice, remove one of the two under **Open at
Login**.

## The language doesn't change

Fan Monitor speaks English, Italian, French and German. **System** follows the Mac's languages; a language set for
Fan Monitor in System Settings › General › Language & Region › Applications is the same setting as the app's own.

**Solution:** **Settings › General › Language › Fan Monitor**, then pick the language. The app restarts itself; if it
says **Fan Monitor couldn't restart itself.**, quit it with ⌘Q and open it again.

## How do I uninstall everything?

**Solution:**

1. **Settings › About › Remove**, and wait until the section says **Not installed**. With no note that starts
   **Removed.**, the fans and the energy mode are back with macOS. A **Removed.** note says what isn't confirmed and
   what to do: who has the fans and when to restart the Mac, or to check the energy mode
   ([Remove](guide/service.md#remove)). If the power history remains, **Power history is still on this Mac.** points
   to this FAQ. Step 3 deletes it.
2. Quit Fan Monitor and move it from Applications to the Trash.
3. To delete what stays on disk too (the service's settings, the history, the logs, the app's preferences and its own
   files):

   ```sh
   sudo rm -rf "/Library/Application Support/fancurve" /var/db/fancurve /var/log/fancurve.log* /var/log/fancurve.err*
   rm -rf ~/Library/Logs/FanMonitor ~/Library/Application\ Support/FanMonitor
   defaults delete dev.neednerd.fanmonitor
   ```

Installed with Homebrew, `brew uninstall --zap --cask fan-monitor` does steps 2 and 3 after step 1.
With a service [installed from source](BUILDING.md#uninstall-a-source-install), run `sudo ./uninstall.sh` from the
checkout instead of step 1.

## Do my settings survive an update or a reinstall?

Yes. The service keeps its settings (profiles, keep awake, energy mode) in `/Library/Application Support/fancurve/`,
and the app keeps its own (language, calls, runaway processes, Keep awake) in its preferences, `dev.neednerd.fanmonitor`. Both
survive updates, reinstalls, **Remove** and deleting the app. Only `uninstall.sh`, for a source install, deletes the
service's settings.

After **Remove**, Fan Monitor never installs the service by itself again, even after you delete and reinstall the app.

**Solution:** to install it again, **Settings › About › Install…**. To start over from the defaults, delete the
files listed in [How do I uninstall everything?](#how-do-i-uninstall-everything).

## What does Fan Monitor send over the network?

Nothing on its own, and there are no analytics. It connects only:

- to `updates.neednerd.dev` and GitHub Releases, to check for and download updates, once you have allowed update
  checks or pressed **Check for Updates…**. No profile of the Mac is sent;
- to `paypal.me`, in your browser, when you press **Donate 1 €**;
- to `github.com`, in your browser, when you press **Open GitHub Issue** in a problem report or follow the cleanup
  FAQ link after **Remove**.

The service makes no network connections. Temperatures, fan speeds, process names and power history stay on your Mac.

**Solution:** for no connection at all, choose not to check in the window Sparkle shows on the first launch, and
keep **Settings › About › Updates › Automatic updates** off.

## Does Fan Monitor listen to my calls?

No. Fan Monitor only checks whether the microphone is in use, and by which browser or call app, from what macOS's
Core Audio lists. It never opens the microphone, never records and never hears anything: macOS asks for no
microphone permission and shows no orange dot for it. Its log keeps only the app's name and when the microphone was
in use, on your Mac.

**Solution:** to stop the questions during calls, **Settings › General › During calls › Quiet the fans › Off**. The
app still checks whether the microphone is in use, so that the service update and the donation request wait for the
end of a call.

## Why does it need a service that runs as root?

Only root can write to the SMC, the chip that drives the fans, and the fans need someone at the wheel when the app is
closed and during Power Nap. So `fancurve` is a small service that macOS starts at boot, after an administrator
approves it. Reading temperatures needs no rights; changing a setting is accepted only from the Developer ID release
of the app ([who may change what](guide/service.md#who-may-change-what)).

**Solution:** without the service, don't approve it, or **Settings › About › Remove**: the app still shows the
temperatures, the sensors and the fans, and macOS runs the fans.

## Does it work on an Intel Mac?

No. Intel Macs use other SMC formats, fan keys and sensors, and the code does not compile for them. It needs Apple
Silicon and macOS 14 or later. Two Macs have been tested so far, 16-inch MacBook Pros with M5 Pro and M1 Pro: see
[compatibility](guide/compatibility.md).

**Solution:** none for Intel. On an Apple Silicon Mac that isn't listed as tested, a report from **Settings › About ›
Report a Problem…** helps.

## Can it damage my Mac, or void the warranty?

What the code does to stay safe: it only ever runs the fans between their own minimum and maximum speeds; when in
doubt it runs them faster, not slower; it gives them back to Apple before sleep, when it stops and when something
fails, and sets them to maximum if the SMC refuses. macOS's own thermal protection keeps working regardless. It is
free software under the MIT license, provided as is: see the [disclaimer](../README.md#disclaimer) and the
[license](../LICENSE). For your warranty, ask Apple.

**Solution:** if the fans ever look wrong, restart the Mac: macOS takes them back at boot.

## Does it drain the battery?

Little. The service reads the sensors every 5 seconds and the app redraws the menu bar only when what it shows
changes. Fans spinning faster than Apple's use some power: on battery, **Apple** or **Moderate** spins them least.
On Macs with a battery, **Keep the Mac awake while it's hot** works on battery only above 20% charge.

**Solution:** **Settings › Fans › Profile by power source › Battery**: pick **Apple** for the quietest battery use.

## Something is wrong: how do I report it?

**Solution:** **Settings › About › Help › Report a Problem…**. It prepares a report on your Mac, without your user and
computer names, serial numbers or UUIDs, and sends nothing until you press **Open GitHub Issue**, **Copy** or
**Save…**. Read it first. You can also open an [issue](https://github.com/filnik/mac-fans/issues) by hand.
