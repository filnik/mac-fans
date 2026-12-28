# What Fan Monitor does on its own

Calls, the charger, power history, keeping the Mac awake, the energy mode, runaway processes, notifications,
updates, donations and problem reports. Back to the [guide](../README.md#user-guide).

## Calls

A fan at 4,000 rpm is loud on a call. While a browser or a call app uses the microphone, Fan Monitor can hand the fans
to Apple and keep the energy mode of the power source in use from going above **Automatic**, then put everything back
when the call ends. Choose in **Settings › General › During calls › Quiet the fans**:

- **Ask** (the default): the menu bar shows a red **1**, a card at the top of the panel and a notification ask
  **Quiet the fans until the call ends?** with **Quiet Fans** and **Not Now**. Not Now is not asked again for the
  same call, but the **Quiet Fans** switch still turns quiet on. With a Focus on, only the badge and the card ask.
- **Always**: the fans go quiet as soon as the call starts, without asking.
- **Off**: calls change nothing.

<img src="../img/call-ask-light.png" width="400" alt="The panel asking during a call: a card saying Google Chrome is using the microphone, Quiet the fans until the call ends?, with Quiet Fans and Not Now buttons, above the Overview tab">

The apps that count are Chrome and its installed web apps, Safari, Arc, Firefox, Edge and Brave, and Zoom, FaceTime,
Teams, Slack, Discord, Webex and WhatsApp.

During a quiet call:

- the card says **Quiet for your call**, with **End Now** to give the fans back to the profile at once;
- the profile's curve and **By hand** wait; By hand resumes after the call if its time hasn't run out;
- **Max cooling** and sensors that stop answering still send the fans to maximum;
- the energy mode never goes up: **High Power** becomes **Automatic**, **Automatic** and **Low Power** stay as they are.
  A Low Power that macOS already has stays too, also after a restart of the service during the call, whoever chose it.
  The exception is the Low Power that the call before left on that source, while its mode was still being put back:
  a new call does not keep it;
- if the chip gets hot, the average at 90 °C or a reading at 100 °C, the energy mode goes to **Low Power** until the
  call ends, instead of the fans getting louder, and the card says **Low Power since** the time. That is why the Mac is
  slower and the screen dimmer. **Max cooling** still sends the fans to maximum on top of it. The card and Settings
  say **Low Power** only once macOS reports it on that power source; until then they say the mode is being applied, or
  why it was not. If you change the mode in System Settings › Battery meanwhile, the call lets that source go and the
  other power source does not take Low Power from it;
- an energy mode you pick in the Energy tab for the power source in use waits until the call ends, except **Low Power**,
  which applies at once. Changing it in System Settings › Battery instead takes effect at once, and the call leaves
  that power source alone from then on.

When the microphone has been free for 15 seconds, the call seems over, and Fan Monitor asks before it lets go: the
red **1** and a card, **The call seems over**, with **Stay Quiet** and **Back to Normal**. With the panel closed a
notification asks instead, with **Stay Quiet**; if you close the panel while its card is asking, the notification takes
over for the seconds that are left. A notification an earlier run left behind is removed when the app starts. A pause counts from the moment the microphone went free, even when the
panel is closed.

- **Back to Normal**, or no answer within 10 seconds: quiet ends, and the profile, By hand and the energy mode come
  back by themselves.
- **Stay Quiet**: the fans stay quiet until you turn **Quiet Fans** off or press **End Now**. The card then says
  **Fans kept quiet**. While it is held, the automatic update of the service waits and says why in the log.
- While the question is open the app asks `fancurve` for a 30 second lease, so if Fan Monitor crashes then, quiet ends
  within 30 seconds. **Stay Quiet** or the call going on bring the normal lease back at once.
- The microphone in use again within those 10 seconds: it is the same call going on, the question goes away and the
  fans stay quiet.
- If the Mac slept through the call and `fancurve` let go by itself (the lease ran out), the question is not asked when
  the Mac wakes: there is nothing left to keep quiet, and asking would start a new quiet.

### Quiet Fans

The **Quiet Fans** switch on **Overview**, under **By hand**, does the same by hand, at any time:

- on during a call, it quiets that call, which then ends like any other (with the question above). This is how you
  bring quiet back after **Not Now** or **End Now**. Changing **During calls** afterwards, to **Off** for one, does not
  end it: that setting governs a quiet started for a call, not one you turned on;
- on without a call, or with **During calls** set to **Off**, the fans stay quiet until you turn it off;
- it shows on whenever the fans are quiet, and turning it off is the same as **End Now**;
- it needs a running `fancurve` that knows quiet, like the rest of this section.

While the fans are quiet, the **By hand** slider waits, and the switch under it says why. The menu bar shows a small
tortoise beside the temperature, in the place of the hand.

If the Mac slept through a call and a new one starts with **During calls** on **Always**, the app just renews the
quiet: the energy mode is not given back for a moment and lowered again.

A quiet kept with **Stay Quiet**, or turned on with **Quiet Fans** and no call, survives quitting and opening Fan
Monitor again, as long as `fancurve` still reports it: the app goes on renewing it. If `fancurve` no longer reports it,
the app forgets it.

The quiet state is a lease the app renews every minute: if Fan Monitor quits or crashes, `fancurve` puts everything
back by itself within 150 seconds. The energy mode from before the call is saved on disk first, so a crash or a
restart of the service still restores it, also after Low Power.

Fan Monitor only reads which apps Core Audio lists as recording (macOS 14.2 or later; on 14.0 and 14.1 it only knows
that some app is recording). It never opens the microphone, so macOS asks for no permission and shows no orange dot
for it. Safari records in a shared WebKit process: a web page recording inside another app also counts, and is
called Safari.

How long the notification stays on screen, and whether its buttons show without pointing at it, is the alert style
you chose for Fan Monitor in System Settings › Notifications: **Persistent** keeps it until you answer.

## The charger

**Battery › Power** shows what the Mac uses, what the charger gives and what the battery takes or gives. Fan Monitor
reads whole watts from the battery's own registry entry. The live card works without the fan service or
additional permissions.

| The line says | When |
|---|---|
| **The charger covers the Mac with room to spare.** | plugged in, and nothing below applies |
| **Charging paused at 80% (Optimized Battery Charging). The charger covers the Mac.** | the battery is not charging on purpose, for example held at 80%. Not a warning. At another charge it says **Charging paused at 70%.** |
| **Charged. The charger covers the Mac.** | the battery is full |
| **The charger is near its maximum.** | for 60 seconds the charger has given at least 90% of what it and the cable agreed on, and the battery is not draining |
| **Not enough: the battery drains while plugged in.** | plugged in, the charger gives power, and the battery gives more than 1 W, averaged over the last 60 seconds; the average needs at least 20 seconds of readings. It clears after 60 seconds without draining |
| **macOS is using the battery before the charger (Optimized Battery Charging).** | plugged in, the battery gives more than 1 W and the charger 1 W or less, with the same averages, and the charge is 75% or more. Not a warning |
| **The charger gives no power: the battery is draining.** | the same with the charge under 75%, or unknown |
| **On battery: the Mac uses 12 W.** | not plugged in |
| **Power reading unavailable.** | the Mac gave no usable numbers |

When two hold at once the worse wins: a line about the battery draining, then **The charger is near its maximum**, then the rest. A Mac
with no battery power telemetry hides **Battery**, the plug and the notification.

**Not enough** adds **Use a charger of at least 60 W, and a cable rated for it.** The size is the next standard one
(30, 35, 45, 60, 65, 70, 96, 100 or 140 W) at or above the Mac's highest use in the last 10 minutes plus 10%; above
140 W it says 140 W. A cable that is rated for less than the charger limits the charger: **of 30 W** is what they agreed
on, not what is printed on the box.

**macOS is using the battery before the charger** is macOS's choice, not a fault. With Optimized Battery Charging, macOS
can run a plugged-in Mac on its battery to bring the charge down, usually to 80%, and then goes back to the charger by
itself. Fan Monitor sees only the watts and the charge: a charge limit you set in macOS may look the same. There is no
plug, no line on **Overview** and no notification. To avoid it once, choose **Charge to Full Now** in macOS's battery menu.
To turn it off, open **System Settings › Battery**, click the info button next to **Charging** (or **Battery Health**) and
turn off **Optimized Battery Charging** ([Apple's page](https://support.apple.com/102338)).

macOS's charge limits start at 80%, so under 75% a charger that gives nothing isn't macOS's choice any more. **The
charger gives no power** then adds **Check the charger, the cable and the port.**

The average starts again whenever the charger starts or stops giving power, so plugging in or the charger taking over
again doesn't show a warning. After a sleep everything starts again: what was on screen before it, and the time the
charger spent near its maximum, don't count.

**The charger gives no power** goes as soon as the charger gives power again and the battery stops draining. If the
charger loses power again within 3 minutes, as with a loose plug or a bad cable, the warning stays until it has given
power for 20 seconds.

While **Not enough** or **The charger gives no power** holds, a small plug shows in the menu bar after the number, **Overview** says **The charger
isn't enough: the battery is draining**, and after 2 minutes of it a notification says **The charger isn't enough**
with the real numbers: **The battery drains while the Mac is plugged in: it uses 45 W and the charger gives 30 W. Use a
charger of at least 60 W.** When the charger gives nothing, **Overview** and the notification say **The charger gives no
power** instead. The notification comes once each time you plug in. The notification, menu bar plug and charger line
on **Overview** open **Battery**. **Settings › General › Notifications › Notify when the charger isn't enough**
turns the notification off. It is on by default.

The live card reads every 2 seconds while the Battery tab is on screen. Otherwise it reads every 30 seconds while
plugged in. It also reads whenever the power source changes. Fan Monitor never keeps or shares the charger’s
serial number, maker, model or name.

## Power history

**Battery › Power history** compares charger delivery (solid blue) with Mac draw (dashed grey) in watts. The second
trace shows battery charge. **Battery** makes the charge trace larger and **Power** makes the watts trace larger.
Amber stripes mark when the battery supplied more than 1 W while the Mac was plugged in. Grey stripes mark when it did so
because macOS chose the battery: the charger gave 1 W or less and the charge was 75% or more, **macOS uses the battery,
plugged in**. The minute or two in which the charger starts or stops giving count with the grey stretch beside them.
Green marks charging.

Point at the chart to see the time, the charger's watts, the Mac's watts, battery charge and signed battery watts.
Positive battery watts mean charging and negative watts mean the battery supplied power. While plugged in, a loss of
1 W or less shows as 0 W. The charger line reads 0 W on battery. **Now** shows the latest recorded sample when the pointer leaves the chart. Missing readings leave
gaps, including while the Mac sleeps. Drain and recovery calculations use contiguous readings. The change from
first to last compares the endpoints, and **pp** means percentage points.

The fan service samples about every 10 seconds while the Mac is awake. It skips Power Nap. Each minute it stores
average charger watts, Mac watts and signed battery watts, plus the latest battery percentage, plug state and
negotiated charger rating. If the plug state changes during a minute, the average uses readings from the last
state. The service keeps 10,080 readings in a fixed-size file, enough for seven days of continuous recording.
History starts when the service starts recording and stays on your Mac. The **Power** card shows live
readings even while history is empty or unavailable. Choose **Retry** if the chart says **Power history unavailable.**

## Keep the Mac awake

The **Energy** tab, **Keep awake**, **Keep the Mac awake**: **Off**, **15 minutes**, **1 hour**, **2 hours** or **Until I
turn it off**. It is the app's own, in the style of `caffeinate -i`, and it needs no fan service. While it is on, a
cup shows in the menu bar and the panel's menu says **Turn Off** beside it. The Mac does not go to idle sleep; the
display can still turn off. Closing the lid follows **Lid closed and safeguards** and macOS. You can still choose Sleep in the Apple menu.
The fans are not touched: nothing here writes to the SMC. If Fan Monitor quits or crashes, macOS lets go of what it was
holding by itself.

The limits, in the same group while Keep awake is on:

- **Only while the screen is locked**: it waits (**Will keep the Mac awake once you lock the screen.**) until you lock
  the screen, and lets go when you unlock. It is off by default.
- **Keep the display on too**: the display stays on as well, so on battery it drains faster. Hidden while **Only while
  the screen is locked** is on. It is off by default.
- **Only while I'm the user on screen**, on by default: with Fast User Switching it pauses while another user's session
  is on the screen, and goes on when you are back.
- **On battery, stop at**: **Off**, **10%**, **20%**, **30%** or **50%**, **20%** by default. On battery at that
  charge or less Keep awake pauses (**Keep awake paused: battery at 20% or less**) and goes on again on power. A
  desktop Mac has no battery, so this row and the battery sentences are left out there.

Keep awake says that it **uses more battery**; the cost depends on the Mac and on what runs, so there is no
percentage. **Overview** says what it is doing in one line under the card, which opens the Energy tab: **Keeping the Mac
awake until 14:40** (or just **Keeping the Mac awake**), **Will keep the Mac awake once you lock the screen.** or **Keep
awake paused: battery at 20% or less**. It comes after a fan that stands still and before the one about the hot rule.

It ends at the time, at **Turn Off**, or when you choose **Off**. A time lasts a fixed time from when you chose it:
the clock is read again when the Mac wakes.

**Until I turn it off** is kept: it comes back after the app is updated, quits or crashes, and after the Mac
restarts, with the limits and **Keep the display on too** as you left them. After a restart it comes back when
Fan Monitor opens: at login with **Open at login** on (the default in Applications), otherwise the first time you open
it. A time comes back only for what is left of it, never longer than the time you chose; one that ended stays off. The
limits apply to what comes back: on battery at or below the limit it starts paused.

A Mac that restarts with the lid open, for example after an overnight update with automatic login, stays awake until
you turn Keep awake off, with the display on if you chose that. The battery limit and macOS's own low-battery sleep
stop it on battery; the cup and the line on Overview show that it is on. If you would rather it didn't come back after
a restart, choose a time, or **Turn Off** before you shut the Mac down.

## Lid closed and safeguards

Open **Energy › Lid closed and safeguards**. **Sleep** follows macOS. **Stay awake on power** is available on
MacBooks with fans and the fan service. Plug in power, open the lid and let the Mac cool before closing it.
Once the option is ready, the Mac stays awake on power even with the lid open, also through short peaks of heat.
If the chip's average stays at 85 °C or more for 30 seconds (80 °C with **Sleep above** at 80 °C), the option waits
until the Mac cools. The display can still turn off. A power bank counts as power. The Mac can sleep when the power
is unplugged, your session leaves the screen, or Fan Monitor or its service stops. Keep the Mac on a desk where it can
cool.

While closed, the fans follow a stronger curve and Quiet Fans pauses. **By hand** stays in effect when it asks
for more cooling than the closed-lid curve and gives way when the curve asks for more. For sustained heat, or a chip
that reaches 100 °C, Fan Monitor requests Low Power. If that cools the Mac, it stays awake in Low Power. With an
external display connected, the previous energy mode comes back once the Mac has been cool for a minute, longer if the
heat keeps coming back.

Fan Monitor puts the Mac to sleep if, after a minute of Low Power, the chip is still at 100 °C or its average stays at
**Sleep above** (90 °C by default, or 80 or 85 °C). During that minute the fans run at their maximum if the chip reached
100 °C or its average is at **Sleep above**; otherwise they follow the closed-lid curve. If Low Power was already on, or
macOS doesn't turn it on, there is no such minute: the Mac goes to sleep as soon as it is that hot. A single brief peak
never puts it to sleep. It also goes to sleep if it stays hot for ten minutes after Fan Monitor asked for Low Power.
Shorter spells of heat close together add up, and can put it to sleep before that minute is over. Max cooling, high
battery temperature and a missing temperature reading put it to sleep right away. Open the lid to clear that stop.
Without an external display, the previous energy mode comes back once the lid is open and the Mac has cooled.

If the Mac gets dangerously hot and cannot sleep, Fan Monitor can shut it down. Save your work before leaving
the Mac running closed. The service retries the shutdown request every 30 seconds if the Mac remains awake
at that safety level and the earlier helper has exited. At the next login Fan Monitor shows
**Fan Monitor requested a shutdown** once. **Stay awake on power** is off until you turn it on again.

Under **Other apps**, **Step in when a closed Mac gets hot** is on by default. It runs when another app
keeps the Mac awake with the lid closed and no external display connected. It also works on fanless MacBook Airs,
using both chip and battery temperature limits. It needs a current fan service. The guard waits 30 seconds
after the lid closes or the Mac wakes with the lid closed, and needs a valid chip average. As with **Stay awake on
power**, each fan keeps a higher **By hand** target and gives way to the safeguard if its target is lower.

When the chip averages 85 °C for a minute or the battery reaches 40 °C, the service opens a 20-second question.
Fan Monitor shows **The closed Mac is getting hot** with **Keep Awake** and **Let It Sleep**. Click the
notification itself to open **Energy › Lid closed and safeguards**. With no answer, the service turns on Low
Power after 20 seconds, even if notifications are off or Fan Monitor is closed. **Keep Awake** holds until you
open the lid, with the battery temperature limits still in effect. **Let It Sleep** requests sleep right away,
as does reaching the sleep limits (90 °C on the chip or 45 °C on the battery). Battery limits use two readings
10 seconds apart. If sleep does not come and temperatures stay normal for a minute, the guard steps back to
Low Power or idle and the old question stays closed. A confirmed sleep also
returns the guard to idle and keeps the record of what happened.

If the Mac gets dangerously hot and sleep fails, the last step is a shutdown. When sleep is turned off for the
whole Mac, sleep always fails, so the last step is a shutdown. The safeguard stays on. At the next login after
shutdown, Fan Monitor shows **Fan Monitor requested a shutdown** once.

Fan Monitor restores the previous energy mode when temperatures are normal and the lid is open or an external
display is connected. Turning **Step in when a closed Mac gets hot** off restores it right away. Overview and
**Energy › Lid closed and safeguards** distinguish a sleep request from a confirmed sleep.

## Keep the Mac awake while it's hot

The **Energy** tab, **Keep the Mac awake while it's hot**, on by default.

A Mac that goes to idle sleep in the middle of a long build wakes for Power Nap, where macOS keeps the fans quiet,
and overheats. So once the average temperature has been 68 °C or more for 30 seconds, `fancurve` keeps the Mac from
going to idle sleep; Overview says **Keeping the Mac awake while it's hot**. A shorter spike doesn't count: it used
to keep the Mac awake for 3 minutes. The display still sleeps. With **Stay awake on power** active and the lid closed, the hot rule lets go when there is no external display. It
lets go once the temperature has been below 64 °C for 3 minutes, or when you turn the setting off. It applies with
every profile.

On Macs with a battery, the hot rule works on battery only while the charge is above 20%. At 20% or less, or when the
charge can't be read, it pauses and the panel says why. The hot rule uses a fixed threshold. **On battery, stop at**
sets the limit for **Keep awake**.

## Energy mode

The **Energy** tab, **Energy mode**, sets **Automatic**, **Low Power** or **High Power** for the power adapter and, on
Macs with a battery, for the battery. On those Macs it is the same setting as in System Settings › Battery. Nothing
changes until you pick a mode. Each menu shows the mode macOS reports: a change made in System Settings shows up within
a few seconds, or within a minute if macOS does not announce it. A choice that is still being applied shows as pending,
and if macOS refuses a mode, the tab says so.

**High Power** is there only on a Mac that has it. On the others, for example a 16-inch MacBook Pro with M1 Pro, macOS
has just Low Power Mode, on or off, and each menu offers **Automatic** and **Low Power**: everything below works the
same with those two.

- A profile changes the fans only; switching profile leaves the energy mode alone.
- During a quiet call `fancurve` keeps the mode on the power source in use no higher than Automatic, and Low Power if
  the chip gets hot, and puts your mode back after. The Energy tab says **Automatic for the call** or **Low Power for the
  call**, and what comes back when it ends, once macOS reports that mode on that source (until then it says it is
  applying, or says nothing).
- High Power mode uses the fans for performance, not cooling: in tests the chip stayed around 102 °C even with the
  fans at maximum. Choose **Apple** to let macOS set the fan speed, or a curve to use its speeds in this energy mode.

Earlier versions had Low Power and High Power fan profiles. An update turns them into **Apple**, with that energy mode
as the choice for that power source, unless a choice was already saved.

## Runaway processes

A build or an AI agent's command can eat all the memory in seconds and freeze the Mac. **Settings › Processes ›
Runaway processes** can stop or report it. Both switches are off by default.

- **Stop runaway commands** checks once a second and stops a command at once when it reaches 20 GB of memory with 6
  GB more than 5 seconds earlier, or 30 GB at any speed. **Commands to stop**:
  - **Only commands from AI agents**, the default: commands started by Claude Code or Codex. They stay watched after
    their agent exits.
  - **Any command**: also the commands started by your shell or terminal.

  Apps, system processes, other users' processes, Fan Monitor itself and the agents are protected. Inside Xcode, the
  command-line tools in `Contents/Developer/usr/bin`, `Toolchains` and `Platforms` (`git`, `clang`, `swift-frontend`,
  `ld`, `xcodebuild`) count as commands, not as part of the app. So does Python run from a terminal or by an agent
  (Homebrew's, python.org's, Xcode's and the Command Line Tools'), even though it runs from a `Python.app`. A Python
  inside another app stays protected, and so does a command that owns a window or has loaded AppKit, macOS's interface
  library, as Java and Python with `tkinter` do. When Fan Monitor can't tell that a process may be stopped, it leaves it
  alone. A notification says **Stopped** and the command's name. Fan Monitor must be running.
- **Warn about any process whose memory explodes**: the same limits, for any process, and only a notification
  (**… is using … of memory**) after two readings in a row. Nothing is stopped: you can quit it in **Processes**.

While memguard, a separate tool, is running, it handles the agents' commands and the section says **memguard is
already watching AI-agent commands**. You can still choose **Any command** to cover the others.

Each stop is written to `~/Library/Logs/FanMonitor/guard.log`, with the memory, the growth, the full command and the
processes that started it. Past 5 MB it becomes `guard.log.old`, in place of the one before. Only you can read both.

## Notifications

At its first launch Fan Monitor asks to send notifications. It sends them for:

- **Max cooling on**, when Max cooling turns By hand off;
- a call, when **During calls** is **Ask**;
- a quiet call that seems over, while the panel is closed (**Stay Quiet**; back to normal in 10 seconds otherwise);
- runaway processes, when one of those switches is on;
- **Fan Monitor updated**, after an automatic update ([updates](#updates)).

Max cooling and runaway-process notices keep the last 10 in Notification Center. Without the permission, the badge
and the card in the panel still ask about calls.

## Updates

The Developer ID release, the one on GitHub Releases, updates itself with Sparkle.

- On its first launch it asks whether it may check for updates. Until you agree, only **Settings › About ›
  Check for Updates…** starts a check. That button shows the new release and lets you choose when to
  install it.
- **Automatic updates** checks every 6 hours and downloads a new release in the background. Fan Monitor then
  installs it and relaunches by itself as soon as nothing would be cut short: the panel has stayed closed for 2
  minutes (each opening starts them again), the microphone is free and no call is quiet, and the fans aren't set by
  hand. It also waits while the chip is hot or the fans run
  above Apple's own speed, for 15 minutes at most. If you quit first, it installs on quit. Until then,
  **Check for Updates…** installs the downloaded release at once. After any update, automatic or not, the app then
  updates the fan service too ([update](service.md#update)). Turned off, there are no checks and no downloads in the
  background, and a release already downloaded installs only when you quit. If you chose checks alone in Sparkle's
  window, Settings shows **Checks only**: select the box to allow installing too, clear it to stop all checks.
- After an update installed by itself, the relaunch shows a notification:
  **Fan Monitor updated**, **Version 0.1.4 is installed.** It shows once per version, never after the first
  install or after an update you installed yourself with **Install and Relaunch**. **Don't Show Again** on the
  notification turns it off; **Settings › About › Updates › Notify after an automatic update** turns it back on.
- Checks contact `updates.neednerd.dev`, which redirects to GitHub Releases. The servers see the usual connection
  information, including the IP address. No profile of the Mac is sent, nor sensor readings, process names or logs.
  Sparkle checks the disk image's signature before it installs it.

A build you make yourself has no updater: **Updates are available in the Developer ID release.**

## Donations

Fan Monitor is free. Seven days after the first launch, when you open the panel, it asks once: **Enjoying Fan
Monitor?**

- **Donate 1 €** opens PayPal (`paypal.me`) in your browser. Fan Monitor asks again 6 months later.
- **Not Now**, or closing the panel, asks again in a week.
- **Don't Ask Again** never shows it again.

It never asks during Max cooling, on a call, in full screen, while an app keeps the display awake (a video, a
presentation) or with a Focus on. You can donate any time from **Settings › About › Donations › Donate 1 €**.

## Reporting a problem

**Settings › About › Help › Report a Problem…** prepares a report on your Mac: the app's version, the Mac's model,
chip, macOS and power source, the service's state, settings and last log lines, what the SMC reports (read only) and
recent crashes. Your home folder's path, user and computer names, serial numbers and UUIDs are removed. Nothing is
sent until you choose; read it first.

- **Open GitHub Issue** opens a new issue in your browser with the report in it. A long report goes to the clipboard
  instead: paste it into the issue.
- **Copy** puts it on the clipboard; **Save…** saves it to a file.

Describe what happened in **Describe what happened (optional)**.

### After a crash

At launch Fan Monitor looks for new crash reports of Fan Monitor or `fancurve` that macOS saved on this Mac. When you
are not busy it offers each one once: **Fan Monitor quit unexpectedly. Send a report?** **Review Report…** opens the
same report for that crash; **Don't Ask Again** turns the offers off. It remembers the last 200 reports it offered in
`~/Library/Application Support/FanMonitor/`.
