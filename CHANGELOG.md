# Changelog

What changed in each release of Fan Monitor, newest first. Downloads and the full notes are on
[GitHub Releases](https://github.com/filnik/mac-fans/releases).

Versions are 0.x while the app is young: the second number is for new behaviour, the third for fixes. The build number
in each heading only goes up, and it is what Sparkle compares to offer an update.

## 0.1.14 (build 15), 28 Dec 2026

- A change of the energy mode made in System Settings now shows in the **Energy** tab within a few seconds. Before, it
  could take up to a minute.

## 0.1.13 (build 14), 28 Dec 2026

- With the manual banner and another line under it, the **Overview** tab no longer cuts the second fan's row in half. It
  happened mostly in Italian, French and German.
- After a sleep, Fan Monitor no longer says **The charger isn't enough** when the Mac has charged in the meantime.
- **The charger gives no power** goes as soon as the charger gives power again. Before, it stayed for about 20 seconds,
  and its notification could still arrive.

## 0.1.12 (build 13), 27 Dec 2026

- Fan Monitor no longer warns when macOS uses the battery on purpose. With Optimized Battery Charging, macOS can run a
  plugged-in Mac on its battery to bring the charge down, usually to 80%. The **Battery** tab now says so, with no
  notification and no plug in the menu bar, and **Power history** marks it with grey stripes instead of amber.
- When the charger is connected but gives nothing and the charge is under 75%, Fan Monitor says **The charger gives no
  power** and asks you to check the charger, the cable and the port. Before, it said the charger wasn't enough.
- **Stay awake on power** with an external display: after a closed Mac got hot and went to Low Power, the previous
  energy mode now comes back with the lid still closed, once the Mac has been cool for a minute, longer if the heat
  keeps coming back. Before, it stayed in Low Power until you opened the lid.

## 0.1.11 (build 12), 26 Dec 2026

- **Stay awake on power**: a closed Mac that gets hot now gets Low Power first, and goes to sleep only if it is still
  too hot a minute later. Before, two readings of 100 °C put it to sleep at once. There is no such minute if Low Power
  was already on or macOS doesn't turn it on, and Max cooling, a very hot battery or a missing temperature reading still
  put it to sleep right away.
- A closed Mac that cools down in Low Power stays awake: only the time it spends hot counts toward the ten minutes that
  put it to sleep.
- A short peak of heat with the lid open no longer makes the Mac sleep when you close it.
- The hint in the description box of **Report a Problem** is fainter, so it no longer looks like text you typed.

## 0.1.10 (build 11), 25 Dec 2026

- An empty Settings window no longer opens when Fan Monitor starts, as it could in 0.1.9.
- **⌘,** opens Settings while the panel is open, and **⌘H** closes the panel.
- The names in the tab bar and in the other segmented controls keep their margins in every language. Some filled their
  segment, such as "Panoramica" in Italian.
- A fan at full speed no longer shows a few rpm more than its maximum: less than 1% over is the sensor's noise and shows
  as the maximum. **Report a Problem** keeps the reading.

## 0.1.9 (build 10), 25 Dec 2026

- **Keep awake**, in the new **Energy** tab: the Mac doesn't go to idle sleep for 15 minutes, 1 hour, 2 hours or
  **Until I turn it off**. It needs no fan service, and a cup shows in the menu bar.
- **Stay awake on power**, in **Energy › Lid closed and safeguards**, off by default: a MacBook with fans stays awake
  on power with the lid closed, with the fans on a stronger curve. If it gets hot, Fan Monitor turns on Low Power, then
  puts it to sleep; if it is dangerously hot and can't sleep, it shuts it down.
- **Step in when a closed Mac gets hot** is **on by default** on MacBooks, for when another app keeps a closed Mac
  awake with no external display. Fan Monitor asks first and, with no answer in 20 seconds, turns on Low Power; at the
  sleep limits it puts the Mac to sleep; it shuts it down only if sleep fails and the Mac is dangerously hot. Turn it
  off in **Energy › Lid closed and safeguards › Other apps**.
- New **Battery** tab on Macs with a battery: **Power** shows what the Mac uses and what the charger gives, and **Power
  history** shows up to 7 days of it.
- When the battery drains while plugged in, a plug shows in the menu bar and, after 2 minutes, a notification says
  **The charger isn't enough**.
- **Keep the Mac awake while it's hot** and **Energy mode** move from Settings to the **Energy** tab, **Settings ›
  Energy** is now **Settings › Fans**, and the **Sensors** tab is gone.
- The fan service takes the fans back sooner: after about 10 seconds instead of 60 when a closed Mac on power is kept
  awake in Power Nap, and right away after a very short sleep or one that never completed.
- **Stop runaway commands** works again on macOS 27.3, where it took `git`, Node and Python for apps and stopped
  nothing. It now also stops Python from Homebrew, python.org, Xcode and the Command Line Tools, which was protected as
  an app.
- **Processes** no longer opens the files of an app kept in Documents, Desktop, Downloads, a cloud folder or another
  disk, so macOS doesn't ask for access to them. Such an app shows a letter in place of its icon.
- On macOS 27, a second click on the menu bar item closes the panel again.

## 0.1.8 (build 9), 10 Dec 2026

- Fan Monitor opens at login. Before, only the fan service started with the Mac, so after a restart nothing quieted
  calls, stopped runaway commands or installed updates until you opened the app. **Open at login**, in Settings ›
  General, is on by default: this version turns it on once, if Fan Monitor is in Applications. After that only you
  change it, and **Remove** turns it off.
- Each fan gets its own speeds. On fans that top out below 5,777 rpm, the maximum the profiles are written for, such
  as a 16-inch MacBook Pro with M1 Pro or a Mac mini, the upper levels no longer all run at the fan's maximum and sound
  the same: the levels a fan reaches keep their speed, and the others are spread evenly below its maximum. Faster fans
  run every level faster. Where the two fans differ, the card on Overview gives the slowest and the fastest:
  **fancurve holds the fans at 3,765–4,300 rpm**.
- A fan whose minimum or maximum reads wrong keeps its last good limits instead of running on a wrong number (a
  maximum read as 65,535 rpm was written at **Max cooling**). A fan that never had good limits stays with Apple, and
  its row says **limits look wrong**.
- When the fan service can't hold the fans, the card on Overview says who has them, where it said **fancurve holds the
  fans at …** with a curve speed. **The fans stay with Apple**, in amber, when macOS is driving them (**macOS is
  driving the fans: fancurve tries again at 14:28.**) or fan limits look wrong (one fan's on an M3 or M4 MacBook Pro,
  every fan's on other Macs), and the **Profile** curve shows the level dashed. With **Max cooling** or failed sensors
  the red card says so: **Max cooling: the fans stay with Apple**.
- Two red cards for when macOS can't take the fans back: **Fans held at maximum**, while the fan service keeps them at
  full speed (**Restart the Mac if this lasts.**), and **No one is driving the fans**, a cooling failure, when a fan
  isn't held at its maximum either. When the fan service isn't running, its amber card says who has the fans, as the
  Mac reads them (**The fans are set manually: by another app, or left by fancurve.**), and **Remove** says who has
  them too.
- When the fan service isn't running, **Remove** waits up to about 10 seconds for the fans, not 95.
- On a Mac without High Power, such as a 16-inch MacBook Pro with M1 Pro, Settings › Energy offers **Automatic** and
  **Low Power** instead of showing **—**, and a call lowers the energy mode there too. **High Power** shows only on a
  Mac that has it.
- A fan that stands still while the fan service drives it is asked for its maximum after 10 seconds, until it turns.
  Its row on Overview says **not turning** in amber, and a line under the card names it: **Fan 2 isn't turning:
  fancurve asks for 5,777 rpm**.
- While the fans come down, the card on Overview says where they will stop: **One level every 20 s down to 3,500 rpm,
  then 2,800 rpm once the average is below 64 °C.** The **Profile** curve tints the next level and puts an orange
  dashed border on the one where the fans stop. At the lowest speed the card no longer says 3 minutes while a program
  is busy: the fans wait 90 seconds there.
- **Stop runaway commands** also stops Xcode's command-line tools, such as `git`, `clang` and `swift-frontend`, when
  they run away. They counted as part of Xcode and only got a warning; Xcode itself and its extensions stay protected.
- Clearer logs for **Report a Problem…**: each fan's limits and speeds, a fan that isn't turning, and the energy mode
  on Macs without High Power.

## 0.1.7 (build 8), 8 Dec 2026

- A new call no longer keeps a Low Power left over from the previous one when macOS is slow to change the energy mode.
- A Low Power you turned off for one power source no longer moves to the other one when you plug in or unplug.
- The question at the end of a call is no longer asked when the fan service had already ended the quiet, for example
  after it restarted.
- Settings › Energy says the call holds Automatic only once macOS has switched to it.
- Clearer logs for **Report a Problem…**: why the quiet of a call ended.

## 0.1.6 (build 7), 8 Dec 2026

- Automatic updates arrive by themselves: a check every 6 hours, and a downloaded update installs once the panel has
  been closed for 2 minutes, with no call, no fans set by hand and the chip cool. Before, it installed only on quit.
- **Quiet Fans**, a new switch under **By hand**, keeps the fans quiet at any time, also after **End Now**.
- During a call the energy mode is lowered, never raised: High Power becomes Automatic, and a chip that still gets hot
  puts the Mac in Low Power until the call ends, instead of spinning the fans up. **Max cooling** still applies. The
  previous mode comes back afterwards, also after a restart.
- When a call seems over, Fan Monitor asks: **Stay Quiet** or **Back to Normal**, back to normal by itself after 10 s.
- Two calls with more than 15 seconds between them are no longer taken for one, also with the panel closed.
- A tortoise beside the temperature in the menu bar shows that the fans are kept quiet.

## 0.1.5 (build 6), 7 Dec 2026

- The fans no longer start for a single hot reading: they leave macOS's control once the average stays at the
  profile's first threshold for two readings in a row, about 5 s more. From the first step up, and Max cooling, nothing
  waits longer than before.
- **Keep the Mac awake while it's hot** waits until the chip has been hot for half a minute.
- Updating the fan service after an app update also waits for the chip to cool down, up to 15 minutes of heat.
- After the Mac wakes, the panel no longer says for a few seconds that the fan service isn't running.
- Clearer logs for **Report a Problem…**: the program behind the heat, power source changes, and calls (only whether
  the microphone is in use, never what it hears).

## 0.1.4 (build 5), 7 Dec 2026

- After Fan Monitor updates itself, it tells you with a notification, once per version. **Don't Show Again** on the
  notification, or **Notify after an automatic update** in Settings › About, turns it off. Nothing shows after an
  update you installed yourself. It starts from the next automatic update after this one.
- Settings › About: shorter texts for the fan service and donations.

## 0.1.3 (build 4), 7 Dec 2026

- The fans come down sooner after heavy work. Once the chip has been cool for a minute, they step down every 30
  seconds even if the program that heated it is still running (**Coming down: the chip has cooled.**). A program left
  spinning on a single thread no longer keeps them up.
- Switching to a quieter profile brings the fans down one step at a time, never straight to off, and never louder
  than they were. Switching to **Apple** steps them down every 20 seconds before macOS takes over.
- History: the legend under the chart fits in Italian and French.
- Settings › General: the note under **Keep the Mac awake while it's hot** says in plain words what it does.
- Install with Homebrew: `brew install --cask filnik/tap/fan-monitor`.

## 0.1.2 (build 3), 6 Dec 2026

- One update: updating Fan Monitor updates its fan service too, whether automatic updates are on or off. It waits only
  while a call is on or the fans are set by hand, and Settings › About says **Update pending** meanwhile.
- If macOS refuses the new fan service for a moment right after the old one stops, Fan Monitor tries again for about
  10 seconds. If the update still fails, Settings › About says why and offers **Repair**.

## 0.1.1 (build 2), 6 Dec 2026

- Settings has four tabs: the fan service is now in **About**, with **Check for Updates…** beside the version.
- At the first launch Fan Monitor asks whether it may check for updates automatically.
- The first launch no longer logs the wait for approval as an error.

## 0.1.0 (build 1), 6 Dec 2026

The first release: the chip temperature in the menu bar, and fans that start earlier than macOS starts them, also in
Power Nap.
