# Which Macs it works on

Fan Monitor needs a Mac with Apple Silicon and macOS 14 or later. Two Macs have been tested: 16-inch MacBook Pros with
M5 Pro (Mac17,8) on macOS 26.5 and with M1 Pro (MacBookPro18,1) on macOS 27.2. Back to the
[guide](../README.md#user-guide).

The rest comes from SMC dumps of other Macs ([iSMC](https://github.com/dkorunic/iSMC)) and from the code of tools that
drive their fans ([Stats](https://github.com/exelban/stats), [macos-smc-fan](https://github.com/agoodkind/macos-smc-fan),
the Asahi Linux `macsmc-hwmon` driver), read in December 2026. `fancurve` asks the SMC what the Mac has instead of
assuming it, and when the SMC refuses it leaves the fans to Apple and says so.

| Mac | Status | Notes |
|-----|--------|-------|
| MacBook Pro 14"/16" M5 Pro, M5 Max | tested (16" M5 Pro) | mode key `F0md`, written directly |
| MacBook Pro 14" M5, Mac Studio M4 Max | by research | same keys as the tested M5 Pro |
| MacBook Pro M6, M6 Pro, M6 Max, Mac mini M6, iMac M6 | by research | Stats (the only source) treats them like the M5: `F0md`, no `Ftst`. Their sensors (super, performance and efficiency cores, GPU) are all covered. Simulated, never run on one |
| MacBook Neo (A18 Pro) | by research | 8 chip sensors, all covered. Nobody says whether it has a fan: with one it is driven like the M5's, without it is like a MacBook Air. Both simulated |
| MacBook Pro 14"/16" M1 Pro, M1 Max | tested (16" M1 Pro) | mode key `F0Md`, written directly. The 16" M1 Pro's fans reach 4,296 and 4,744 rpm, below the curves' 5,777, so each runs the upper levels at its own speeds ([each fan's speeds](fans.md#each-fans-speeds)); it has no High Power, only Low Power Mode |
| MacBook Pro M1, M2 Pro | by research | mode key `F0Md`, written directly, as on the tested M1 Pro |
| MacBook Pro M3 Pro/Max, M4, M4 Pro/Max | by research | macOS holds the fans: unlocked with the key `Ftst`, about 5 s each time `fancurve` takes them. Others do it on M4 Pro/Max; on M3 nobody has confirmed it |
| Mac mini M4, M4 Pro | by research | `F0Md`, no `Ftst`: a direct write is expected to work |
| Mac mini M1/M2, Mac Studio M1/M2/M3, MacBook Pro M2 and M3 (base), iMac (M1 to M4), Mac Pro | unknown | no dump of their fan keys; the sensors of their chips are covered, except M2 Ultra and M3 Ultra |
| any Mac with 3 to 10 fans | by research | every fan is driven and recorded (the limit was 4, and the history kept the first two); only simulated: the tested Macs have two |
| MacBook Air | by research | no fans: the app says **This Mac has no fans**. **Step in when a closed Mac gets hot** uses both chip and battery temperature limits, with no **Stay awake on power** option |
| Intel | not supported | other value formats (`fpe2`), mode keys (`FS! `) and sensors |

**Lid closed and safeguards** is available on MacBooks. **Stay awake on power** requires fans.

## What is known not to be perfect

- On M3 and M4 laptops macOS may refuse to let go under heavy load, and with macOS 27 on an M4 Pro it was seen
  taking the fans back after a few seconds. `fancurve` then stops for 10 minutes and the fans stay with Apple;
  during max cooling it doesn't stop and keeps trying.
- On those laptops, while `Ftst` is 1 macOS drives no fan, so `fancurve` keeps every fan in manual: a fan it cannot
  drive there (mode or target unreadable, manual refused) sends all of them back to macOS at once. A read of `Ftst`
  that fails is never taken for 0. If `Ftst` won't go back to 0 when the fans should return to Apple, they stay in
  manual at full speed (`Ftst does NOT return to 0` in the log) until it does or the Mac restarts: no profile, no
  manual setting and no restart of `fancurve` lowers them meanwhile. A fan that cannot be held at full speed in
  that state is named in the log every minute (`is NOT held at maximum`), and the Mac is kept from idle sleep
  while it lasts; closing the lid still sleeps it, after 10 s of retries.
- The curves are in rpm of a fan that reaches 5,777 rpm, as on the 16" MacBook Pro with M2 to M5 Pro or Max. Since
  9 Dec 2026 each fan runs them on its own limits, read from the SMC ([each fan's speeds](fans.md#each-fans-speeds)):
  a slower fan keeps every level below its maximum and spreads the others below it, so on a Mac mini (maximum
  4,900 rpm) Moderate is unchanged and Aggressive's top level, which was the maximum, is 4,600 rpm, and on a 14"
  whose fans reach 7,826 rpm every level is faster. Limits that look wrong are not taken: the fan keeps the last good
  ones, and one that never had any stays with Apple; on a Mac with `Ftst` (M3 and M4 laptops) all its fans do, since
  there `fancurve` drives all of them or none.
- History shows each recorded fan, up to ten. Older history contains speeds for the first two.
- `Tm0P`, which Stats calls "Mainboard", counts as a chip sensor where it exists (it does not on the M5 Pro): the
  temperature used is the highest sensor, so it can only make the fans louder, and a board is cooler than the cores.

## Trying it on another Mac

Without installing anything, a [source checkout](../BUILDING.md) can show what `fancurve` would do on your Mac: see
[On a Mac that has never been tried](../CLI.md#on-a-mac-that-has-never-been-tried). With the app installed,
**Settings › About › Report a Problem…** collects the same facts in a report you read before sending.
