# The fan service

Fan Monitor shows the temperatures; `fancurve`, a small background service, runs the fans. It runs as root because
only root can write to the SMC, the chip that drives the fans, and it keeps running when the app is closed. This page
covers installing it, approving it, updating, repairing and removing it, and what happens to the fans when it stops.
Back to the [guide](../README.md#user-guide).

## First launch

1. Open Fan Monitor from Applications. The chip temperature appears in the menu bar, and the app registers the fan
   service by itself.
2. macOS shows **Background item added** and waits for an administrator. Meanwhile the panel's footer says
   **Waiting for approval**; its **Login Items…** button opens the right page.
3. Turn Fan Monitor on in **System Settings › General › Login Items & Extensions** (on macOS 14, **Login Items**).
   `fancurve` starts, and **Settings › About** says **Running**.

<img src="../img/first-launch-approval-light.png" width="400" alt="Overview while the service waits for approval: a yellow card saying fancurve isn't running and Apple controls the fans, the By hand slider greyed out with Needs fancurve running, and the footer showing Waiting for approval with a Login Items… button">

The app registers the service on its own only when all of these hold:

- it is the Developer ID release, the one on GitHub Releases;
- it runs from the Applications folder;
- no service installed from source (`install.sh`) is on the Mac, and no service is registered yet;
- you have never pressed **Remove** on this Mac. After a Remove it waits for **Install…** in **Settings › About**,
  even if you delete the app and install it again.

`fancurve` lives inside the app (`Contents/MacOS/fancurve`), and macOS starts it from there at every boot. Keep the app
in Applications: moved elsewhere, it says **Move Fan Monitor to the Applications folder and open it from there: macOS
starts the service from where the app is.**

## The states

**Settings › About › Fan service** shows the state and the buttons that apply.

| State | What it means | Buttons |
|---|---|---|
| **Not installed** | No service. Install, then an administrator approves it in Login Items & Extensions | **Install…** |
| **Waiting for approval** | Registered, not allowed yet. It takes an administrator | **Login Items…**, **Remove** |
| **Running** | `fancurve` starts with the Mac | **Remove** |
| **Installed, not running** | It should start within seconds. If it doesn't, macOS may have lost it after the app was moved or updated | **Repair**, **Remove** |
| **Update pending** | The service that is running is older than this app, which updates it by itself | **Remove**; **Repair** if the update failed |
| **Installed with install.sh** | A service built from source. Fan Monitor leaves it alone; see [building](../BUILDING.md#one-install-at-a-time) | none |

While the app works on the service the section says **Installing…**, **Updating…**, **Repairing…** or **Removing…**.

## Update

A new version of the app usually brings a new `fancurve`, and updating the app updates it too: there is no second
update to press. Once per launch the updated app stops the old service and starts the one inside it; macOS has the
fans in between. It does this whether **Automatic updates** is on or off, since you installed the app and the
service is part of it, and it waits while the microphone is in use or a call is quiet, and while the fans are set by
hand, so neither is cut short. It also waits while the chip is hot or the service runs the fans above Apple's own
speed, so that macOS doesn't have them during a build or a render, for 15 minutes at most: then it updates anyway.
Meanwhile the section says **Update pending**.

Right after the old service goes, macOS may refuse the new one for a few seconds: the app tries again for about
10 seconds. If the update still fails, the section says why, in the words listed under [Remove](#remove), and offers
**Repair**, which does the same step again, while the old service is still registered, or **Install…** when none is.
If the new service waits for approval in Login Items instead, the section says **Waiting for approval** with **Login
Items…** and **Remove**, without **Report…**: approving it gives the fans to the new `fancurve`.

A service installed from source is updated from the source tree: the app shows the command, `sudo ./install.sh`.

## Repair

**Repair** registers the service inside this app again. Use it when the state stays **Installed, not running**, for
example after moving or replacing the app. A `fancurve` that is still running first hands the fans back to macOS,
which can take up to 95 seconds.

## Remove

**Remove** stops `fancurve`. It hands the fans back to macOS first, then puts back the energy mode if a call had
changed it. The section says **Waiting for macOS to take the fans back from fancurve. This can take up to 95
seconds.** When `fancurve`'s status isn't fresh (not running, or just woken) it waits up to about 10 seconds. The
fans count as back with macOS only on proof, after Update and Repair too: every fan on automatic with `Ftst` reading 0
or missing on that Mac, or no fans at all. An `Ftst` that can't be read proves nothing (**Can't tell who has the
fans.**). The app then checks both results and tells you when something is off:

- **Removed.** and, when the fans aren't back with macOS, who has them, as the panel's **fancurve isn't running** card
  says (except every fan on automatic with an `Ftst` that can't be read, which after Remove, Update or Repair gives
  **Can't tell who has the fans.**), and when to restart the Mac: **The fans are set manually: by another app, or
  left by fancurve.** (or **A fan is set manually: …**) and **macOS can't take the fans back right now: something
  holds them.** are followed by **If no app of yours is running the fans, restart the Mac: macOS takes the fans back
  when it starts.**, as on the panel; **macOS drives the fans for now.** and **Can't tell who has the fans.** by
  **Restart the Mac: macOS takes the fans back when it starts.** An **Update** or **Repair** that fails with the fans
  not back doesn't start with **Removed.**: it says who has them and that advice, then macOS's answer, such as
  **macOS did not register the fan service.** While the new service waits for approval it says **The fan service
  waits for approval in Login Items: approving it gives the fans to the new fancurve.** and who has the fans, without a
  restart and without **Report…**. That note goes once the service no longer waits for approval (approved, or gone
  from Login Items), when you press **Login Items…** or **Remove**, or when you close the panel.
- **Removed. Check the energy mode in System Settings › Battery.** `fancurve` could not confirm the final mode.

**Remove** turns off **Open at login** in **Settings › General**. It asks the running service to delete power history
before it stops. If the service was stopped or could not delete the history, the **Not installed** note also says
**Power history is still on this Mac.** and links to [the cleanup FAQ](../FAQ.md#how-do-i-uninstall-everything). The app
keeps the other history, settings and logs, and waits for you to install the service again.

## When the service stops

Whatever stops it (Remove, an update, a shutdown, `uninstall.sh`, Ctrl-C on a copy started by hand), `fancurve`
hands the fans back to Apple before it ends. If the SMC refuses, it sets them to maximum rather than leaving them low.
Only then does it put back the energy mode a call had changed, so stopping the service by any means leaves the Mac as
it was found, or in the energy mode you chose in Settings. macOS gives it 90 seconds to do this.

If `fancurve` crashes, macOS starts it again; a clean stop is not restarted. With no service running, macOS's own
fan control and thermal protection run the Mac as they would without Fan Monitor; the menu bar shows a triangle and
the panel says **fancurve isn't running**. A restart of the service ends By hand; a quiet call starts again at the
app's next renewal, within a minute; the profiles, the energy mode you chose and keep awake are kept on disk.

If the fans are ever left in a strange state, restart the Mac: macOS takes them back at boot.

## Who may change what

Anyone on the Mac can read the status. Only root and the Developer ID release of Fan Monitor, signed by team
`V82MZ523W9`, can change settings; the app proves its identity over `/var/run/fancurve.sock`. A source install
also accepts a local build it names ([building](../BUILDING.md)). The details are in
[`PROTOCOL.md`](../../PROTOCOL.md).

## Where things are

| What | Where | Removed by Remove |
|---|---|---|
| The service | inside the app; registered with macOS | yes |
| Its settings: profiles, keep awake, energy mode | `/Library/Application Support/fancurve/settings` | no |
| Temperature, fan, event and process history | `/var/db/fancurve`, about 5.4 MB (6.7 MB with more than two fans), fixed size | no |
| Power history | `/var/db/fancurve/power-1m.ring`, 322,592 bytes on supported Macs | yes, when the running service can remove it |
| Status, for the app | `/var/run/fancurve.json` | no |
| Logs | `/var/log/fancurve.log`, `/var/log/fancurve.err` ([logs](../LOGS.md)) | no |
| The app's settings: language, calls, runaway processes, notices | the app's preferences, `dev.neednerd.fanmonitor` | no |
