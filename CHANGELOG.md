# Changelog

What changed in each release of Fan Monitor, newest first. Downloads and the full notes are on
[GitHub Releases](https://github.com/filnik/mac-fans/releases).

Versions are 0.x while the app is young: the second number is for new behaviour, the third for fixes. The build number
in each heading only goes up, and it is what Sparkle compares to offer an update.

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
