# Building and installing from source

For people who build `fancurve`, `fans` and Fan Monitor themselves. To use the app, install the disk image instead:
see [Installation](../README.md#installation). Back to the [documentation](README.md).

## Requirements

- A Mac with Apple Silicon. Intel Macs are not supported: the code does not compile for them.
- macOS 14 or later for the menu bar app.
- The Xcode Command Line Tools, for the C compiler: `xcode-select --install`.
- Administrator rights: writing to the SMC needs root.

## Install the service from source

```sh
git clone https://github.com/filnik/mac-fans.git
cd mac-fans
cc -O2 -framework IOKit -o fancurve fancurve.c && ./fancurve   # optional: without sudo it only reads and says what it would do
sudo ./install.sh
```

Source installs accept changes only from root by default. To enable the local app, build it first, then name
the build you reviewed. Run these commands from the repository root:

```sh
app/scripts/run.sh
sudo ./install.sh --trust-app "app/dist/Fan Monitor.app"
```

The installer pins the designated code requirement in a root-owned file. For an ad-hoc app this is the hash
of that specific build. Repeat the install after rebuilding. Running `sudo ./install.sh` without the option
revokes the pin. Reading temperatures, fan speeds and history remains available to everyone. Without the pin, the app
says **This build of Fan Monitor is not authorized to change settings.**

`install.sh` does five things, in order:

1. Checks the way to the programs: `/`, `/usr`, `/usr/local` and `/usr/local/libexec` (those that exist) must each
   be a real folder, not a symbolic link, owned by root, that neither its group nor everyone can write to, with no
   access control list that lets somebody else change it. Whoever can change one of them could swap the program
   launchd runs as root. If one is not, it says which and why and stops: nothing is built, stopped or changed.
2. Compiles the programs and runs the unit tests. If anything fails it stops before touching the running system.
3. Stops the installed version, if there is one.
4. Installs the programs in `/usr/local/libexec`, owned by root, the service in
   `/Library/LaunchDaemons/dev.neednerd.fancurve.plist` and the log rotation in `/etc/newsyslog.d`, and creates
   `/var/db/fancurve` (history) and `/Library/Application Support/fancurve` (settings).
5. Starts the service. From then on it starts at every boot.

Check that it is running with `tail -f /var/log/fancurve.log`; [the logs](LOGS.md) say what each line means.

Once installed, the settings and the history survive updates; the chosen profiles are in
`/Library/Application Support/fancurve/settings`.

To update, `git pull` and run `sudo ./install.sh` again. When the running service is older than the app, Fan Monitor
says so and shows the install command to run from the updated source tree.

### One install at a time

Use the disk image or the source, not both: the two services share the label `dev.neednerd.fancurve`, and a second
`fancurve` refuses to start. With the `install.sh` service in place, Fan Monitor from the disk image shows **Installed
with install.sh** and leaves it alone; to let the app install its own, run `sudo ./uninstall.sh` first. The other
way round, `install.sh` refuses to replace a service installed by the app, also one that is registered and not
running yet (waiting for approval in Login Items, or turned off there; it reads `sfltool dumpbtm` for that): remove
it from the app's **Settings › About › Remove** first. If the app is gone and only its entry is left,
`sudo ./install.sh --ignore-app`.

## Uninstall a source install

```sh
sudo ./uninstall.sh
```

It stops the service and at once puts the fans back in automatic (`fans auto`), whatever happens next. Then it puts
back the energy mode if `fancurve` had changed it and could not put it back itself (the mode you chose in Settings,
if any, else the one it found), reading it back to check, and removes the programs, the service, the log rotation, the
settings and the history. On a Mac without High Power it writes `lowpowermode`, as `fancurve` does, and Automatic
where High Power was saved or chosen. If the energy mode cannot be put back it stops before removing anything: run it again. If
the fans do not read as automatic it says that too, and exits with an error. It runs `fans` as root only if it and
every folder on the way to it are root's alone, as `install.sh` checks. A `fans` that isn't root's alone, isn't
executable or has another name (a hard link) it deletes without running it (its folder is root's alone). In a folder
others can change it runs nothing from that folder and removes nothing in it: `fancurve` and `fans` stay. When
`install.sh`'s plist (`/Library/LaunchDaemons`) or log rotation (`/etc/newsyslog.d`) is on the Mac it still removes
them, the status file and the socket in `/var/run`, the settings and the history; with neither (only `fancurve`, in
that folder) it removes nothing. It says how to fix that folder, as `install.sh` does, then to delete
`fans` without running it, build a new one, put it there and run it again: that run gives the fans back and removes
the rest. If the fix was replacing a symbolic link, the run after finds only the new `fans`: the old `fancurve` and
`fans` stay in the folder the link pointed to, for you to delete. A `fans` it cannot delete (a
folder) it asks you to remove, then the same. Each time, and with `fans` missing, it says how to give the fans back
from the project folder, or to restart the Mac. It does not touch a service installed
by the app, nor the settings and the history when nothing of `install.sh` is on the Mac. The logs stay in
`/var/log/fancurve.log*`, and the lock file `/var/run/fancurve.lock` stays too (removing it would let a second copy
start next to one started by hand).

## Build the menu bar app

`app/` holds Fan Monitor (Swift, macOS 14 or later).

```sh
cd app
scripts/run.sh --open     # builds dist/Fan Monitor.app (without fancurve inside), signs it for this Mac and starts it
swift test                # unit tests
```

The build shares the bundle id of the installed app: if that one is running, the new copy opens its panel and quits,
so quit the installed one first. No Apple account is needed: the signature is ad-hoc. A local build has no updater,
and Sparkle is not in its bundle: `fancurve` takes commands only from an app under the hardened runtime, where an
ad-hoc signed app cannot load a framework. It cannot register the service either: macOS registers a launch daemon only
from a notarized app, so it works with a source install of `fancurve`, and changes its settings once `--trust-app`
names it ([above](#install-the-service-from-source)). Without `fancurve` the app still shows the fans and the sensors.

`app/scripts/release.sh --adhoc` builds the bundle with `fancurve` inside and its disk image without Apple, for the
Mac that built them; that build has no updater either: see [Releasing](RELEASE.md#a-test-build-without-apple).

## More

- [The `fans` command](CLI.md): read the fans or set them by hand.
- [The logs](LOGS.md): what the service and the app write, and where.
- [`PROTOCOL.md`](../PROTOCOL.md): how the daemon and the app talk.
- [Contributing](../CONTRIBUTING.md): tests and the checks a change must pass.
