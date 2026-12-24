# The `fans` command

`fans` reads the fans or sets them by hand from the terminal. It comes with a [source install](BUILDING.md); the disk
image has no `fans` tool. Back to the [documentation](README.md).

```sh
cc -O2 -framework IOKit -o fans fans.c
./fans              # speed, target, limits and mode of each fan, and which SMC keys this Mac uses
sudo ./fans max     # all fans to maximum
sudo ./fans 3000    # all fans to 3000 rpm (kept between each fan's minimum and maximum)
sudo ./fans auto    # back to Apple's automatic control
```

While the service is running it takes the fans back within 5 seconds, so uninstall it before setting them by hand.
On M3 and M4 laptops `fans` asks macOS to let go (`Ftst`) and waits up to 30 s: it reports success only with every
fan in manual at the speed asked, and otherwise, or when interrupted (Ctrl-C, SIGTERM), hands all of them back to
macOS before it ends. If `Ftst` cannot be cleared it leaves them at full speed and says which fan, if any, it
could not put there.

If anything is ever left in a strange state, `sudo ./fans auto` or a restart of the Mac puts the fans back with macOS.

## On a Mac that has never been tried

Look first at `./fans` (fans, limits, mode key, `Ftst`) and at `./fancurve` without `sudo`, which reads everything
and writes nothing: it prints the fans, how many chip sensors it found and how many give a value, the hottest one and
what it would do. After installing, the same facts are in the second line of the log (`SMC: …`); `macOS does not give
up the fans` and `write failed` are the lines that say the fans stayed with Apple. See
[Compatibility](guide/compatibility.md) for what is known about each Mac.

## Closed-lid settings

The fan service owns the closed-lid sleep assertion. It goes away when the service exits. Use **Energy › Lid
closed and safeguards › Sleep** to turn the saved setting off. The source-install socket commands
`lid-awake` and `lid-trip` are documented in [the protocol](../PROTOCOL.md#socket-varrunfancurvesock).
The guard for other apps is enabled by default on notebooks. The same socket accepts `lid-guard on` or
`lid-guard off`, `lid-guard-answer keep` or `lid-guard-answer sleep`, and `lid-guard-display <30..180> <0|1>`.
Use an authorized client or a root shell. Answers and display reports also require the console session or root.
Read `lid_guard` in `/var/run/fancurve.json` for the current question and the most recent action.
The [separate development build](../PROTOCOL.md#the-dev-build) has five `dev` commands for owner tests.
