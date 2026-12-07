# What Fan Monitor does on its own

Calls, keeping the Mac awake, the energy mode, runaway processes, notifications, updates, donations and problem
reports. Back to the [guide](../README.md#user-guide).

## Calls

A fan at 4,000 rpm is loud on a call. While a browser or a call app uses the microphone, Fan Monitor can hand the fans
to Apple and set the energy mode of the power source in use to **Automatic**, then put everything back when the call
ends. Choose in **Settings › General › During calls › Quiet the fans**:

- **Ask** (the default): the menu bar shows a red **1**, a card at the top of the panel and a notification ask
  **Quiet the fans until the call ends?** with **Quiet Fans** and **Not Now**. Not Now is not asked again for the
  same call. With a Focus on, only the badge and the card ask.
- **Always**: the fans go quiet as soon as the call starts, without asking.
- **Off**: calls change nothing.

<img src="../img/call-ask-light.png" width="400" alt="The panel asking during a call: a card saying Google Chrome is using the microphone, Quiet the fans until the call ends?, with Quiet Fans and Not Now buttons, above the Overview tab">

The apps that count are Chrome and its installed web apps, Safari, Arc, Firefox, Edge and Brave, and Zoom, FaceTime,
Teams, Slack, Discord, Webex and WhatsApp.

During a quiet call:

- the card says **Quiet for your call**, with **End Now** to give the fans back to the profile at once;
- the profile's curve and **By hand** wait; By hand resumes after the call if its time hasn't run out;
- **Max cooling** and sensors that stop answering still send the fans to maximum;
- an energy mode you pick in Settings for the power source in use waits until the call ends. Changing it in System
  Settings › Battery instead takes effect at once, and the call leaves that power source alone from then on.

The call ends 15 seconds after the microphone is free. The profile, By hand and the energy mode come back by themselves.

The quiet state is a lease the app renews every minute: if Fan Monitor quits or crashes, `fancurve` puts everything
back by itself within 150 seconds. The energy mode from before the call is saved on disk first, so a crash or a
restart of the service still restores it.

Fan Monitor only reads which apps Core Audio lists as recording (macOS 14.2 or later; on 14.0 and 14.1 it only knows
that some app is recording). It never opens the microphone, so macOS asks for no permission and shows no orange dot
for it. Safari records in a shared WebKit process: a web page recording inside another app also counts, and is
called Safari.

How long the notification stays on screen, and whether its buttons show without pointing at it, is the alert style
you chose for Fan Monitor in System Settings › Notifications: **Persistent** keeps it until you answer.

## Keep the Mac awake while it's hot

**Settings › General › Sleep › Keep the Mac awake while it's hot**, on by default.

A Mac that goes to idle sleep in the middle of a long build wakes for Power Nap, where macOS keeps the fans quiet,
and overheats. So once the average temperature has been 68 °C or more for 30 seconds, `fancurve` keeps the Mac from
going to idle sleep; Overview says **Keeping the Mac awake while it's hot**. A shorter spike doesn't count: it used
to keep the Mac awake for 3 minutes. The display still sleeps, and closing the lid still puts the Mac to sleep. It
lets go once the temperature has been below 64 °C for 3 minutes, or when you turn the setting off. It applies with
every profile.

On battery it works only while the charge is above 20%. At 20% or less, or when the charge can't be read, it pauses
and the panel says why.

## Energy mode

**Settings › Energy › Energy mode** sets **Automatic**, **Low Power** or **High Power** for the power adapter and for
the battery. It is the same setting as in System Settings › Battery. Nothing changes until you pick a mode: each menu
shows the mode macOS reports, read again every minute. A choice that is still being applied
shows as pending, and if macOS refuses a mode, Settings says so.

- A profile changes the fans only; switching profile leaves the energy mode alone.
- During a quiet call `fancurve` uses Automatic on the power source in use, and puts your mode back after.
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

  Apps, system processes, other users' processes, Fan Monitor itself and the agents are protected. When Fan Monitor
  can't tell that a process may be stopped, it leaves it alone. A notification says **Stopped** and the command's
  name. Fan Monitor must be running.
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
