# Profiles and the curve

How `fancurve`, the service behind Fan Monitor, drives the fans: the three profiles, the curve's levels, how the fans
come down, what overrides everything, and setting the fans by hand. Back to the [guide](../README.md#user-guide).

## Why

macOS's own fan curve is very defensive. On a 16-inch MacBook Pro with M5 Pro under full load the fans stay at their
minimum until the hottest chip sensor reaches about 99 °C, and the chip settles around 102-103 °C with the fans at
about 2,500 rpm out of 5,300-5,700.

Worse, during Power Nap (DarkWake) macOS keeps the fans quiet. If a long build was running when the Mac went to idle
sleep, it resumes in DarkWake at full load with silent fans, and within seconds the Mac falls into a thermal sleep
loop: the screen keeps turning off and on. `pmset -g log` shows it.

`fancurve` keeps Apple's automatic control while the chip is cool and takes over earlier when it heats up: it spins
the fans up earlier and in smaller steps than macOS does, so the chip runs cooler at low fan speeds, and uses full
speed only under heavy, sustained load.

## The profiles

| Profile | Fans |
|---|---|
| **Apple** | Apple's automatic control |
| **Moderate** | the curve below, from 68 °C on a 30 s average. The default on both power sources |
| **Aggressive** | from 62 °C on a 15 s average: sooner, louder |

There is one profile for the power adapter and one for the battery, and the active one follows the power source.
The **Profile** menu on **Overview** changes the one for the power source in use; **Settings › Fans › Profile by
power source** sets both (a Mac without a battery has only the power adapter's). A profile changes the fans only: the [energy mode](behaviours.md#energy-mode) is set apart.

With **Apple**, `fancurve` leaves the fans to macOS while the Mac is awake, with two exceptions that hold with every
profile: **Max cooling** and sensors that stop answering (below). In Power Nap the fans follow Moderate with all its
rules, because that is where macOS keeps them quiet under load; the panel says **macOS runs the fans; Moderate in
Power Nap.** When you pick Apple while `fancurve` has the fans up, it first brings them down a level at a time
([below](#going-up-and-coming-down)).

## The curve

Every 5 s `fancurve` reads the hottest chip sensor from the SMC (CPU cores, GPU, SoC hot spots: 138 sensors on an M5
Pro) and smooths it. Moderate averages over about 30 s:

| Smoothed temperature | Fans |
|---|---|
| below 68 °C | Apple's automatic control |
| 68-75 °C | 2,500 rpm |
| 75-82 °C | 3,200 rpm |
| 82-88 °C | 4,000 rpm |
| 88-94 °C | 4,800 rpm |
| 94 °C and above | maximum |

Aggressive averages over about 15 s and runs 2,800 rpm from 62 °C, 3,500 from 68 °C, 4,300 from 74 °C, 5,000 from
80 °C and maximum from 86 °C.

### Each fan's speeds

The speeds above are those of a fan that reaches 5,777 rpm, as on the 16-inch MacBook Pro with M2 to M5 Pro or Max.
On other fans:

- a fan that reaches 5,777 rpm or more runs each level as the same share of its maximum, so faster on a faster fan;
- a slower fan runs every level below its maximum at the speed above, as before, never slower; the levels it can't
  reach, and the maximum, are spread evenly between the last level it keeps and its maximum, so every level is still
  a speed of its own;
- no level is ever below the fan's minimum or above its maximum.

So the two fans of one Mac can turn at different speeds:

| Fan's maximum | Moderate | Aggressive |
|---|---|---|
| 5,777 rpm (or 5,349) | 2,500 · 3,200 · 4,000 · 4,800 | 2,800 · 3,500 · 4,300 · 5,000 |
| 4,900 rpm (Mac mini) | 2,500 · 3,200 · 4,000 · 4,800 | 2,800 · 3,500 · 4,300 · 4,600 |
| 4,744 rpm (16-inch M1 Pro, Fan 2) | 2,500 · 3,200 · 4,000 · 4,372 | 2,800 · 3,500 · 4,300 · 4,522 |
| 4,296 rpm (16-inch M1 Pro, Fan 1) | 2,500 · 3,200 · 4,000 · 4,148 | 2,800 · 3,500 · 3,765 · 4,031 |
| 7,826 rpm | 3,387 · 4,335 · 5,419 · 6,502 | 3,793 · 4,741 · 5,825 · 6,773 |

Before 9 Dec 2026 every fan got the speeds of the first row: on the M1 Pro, Aggressive's 4,300 and 5,000 were both
Fan 1's maximum, so two levels sounded the same as the third.

The **Profile** bar on **Overview** shows this Mac's speeds, those of Fan 1; when the fans differ, the pointer on a
level shows each fan's, and the card gives the slowest and the fastest: **fancurve holds the fans at 3,765–4,300
rpm**. Thresholds, averages and waits are the same on every Mac. **By hand** was already a share of each fan's range.

### Going up and coming down

The fans go up at once, to the level the average calls for. Only the first step, from Apple's control to the curve,
waits for a second reading in a row that calls for it (5 seconds), so one hot reading doesn't start the fans for a
minute and a half; the second reading takes them straight to its level. In Power Nap that step doesn't wait either.

They come down one level at a time, never from full speed
to off in one step, once the temperature has been at least 4 °C below the level's threshold for a while and the
current reading allows the lower level too. How long that while is depends on who made the heat:

- `fancurve` notes the process using the most CPU when the fans go up (all the processes with the same name together,
  at least a core and a half: a build, an export). While it is still at work the upper levels descend one every 3
  minutes, also through a build's cooler phases; the card says **Holding while** it **is busy**;
- once it has finished or exited, the fans start coming down at once, one level every 20 seconds (**Slowing down:**
  it **has finished.**). Finished means under 1.2 cores: a single thread left spinning doesn't hold the fans;
- if it is still at work but the chip has been cool for a minute (an average low enough for Apple's control: below
  64 °C with Moderate, 58 °C with Aggressive), the fans come down anyway, one level every 30 seconds (**Coming down:
  the chip has cooled.**). If the chip heats up again they go up at once and hold again;
- with nobody to name (many small loads, Power Nap) the first level goes after 3 minutes, or 1 minute when the
  temperature has dropped by two levels or more; then one level every 30 seconds;
- the lowest speed is kept for 90 seconds before the fans go back to Apple, so they don't start again a minute later.

The card on **Overview** says what the fans are waiting for: **Down to** the next speed **in** the time left, or **Back
to Apple in** the time left. Under it, where the way down stops if the temperature stays where it is, and what takes
the fans lower: with Aggressive at 64.3 °C and the fans at 4,300 rpm after a build (fans that reach 5,777 rpm),
**Down to 3,500 rpm in 0:14** and **One level every 20 s down to 3,500 rpm, then 2,800 rpm once the average is below
64 °C.** The curve under
**Profile** shows the same path: the next level tinted, the levels after it paler, and an orange dashed border where
the fans stop. Its bands are the way up, so at 64.3 °C the marker sits in 2,800's band (from 62 °C) while the fans
stop at 3,500: going down to 2,800 needs the average under 68 − 4 = 64 °C. When the way down stops at the lowest
speed the card adds the 90 seconds kept there: **…then back to Apple once the average has been below 58 °C for
90 s.** The panel gets the average to a tenth of a degree, so right at a limit (64.0 °C here) it names the louder
stop.

A change of profile, by hand or because the power source changed, comes down the same way when the new profile wants
less: the fans start from the new curve's level at or just below their speed, never a louder one (from Aggressive to
Moderate 5,000 rpm becomes 4,800, and on a fan that reaches 4,296 rpm 4,031 becomes 4,000), and descend from there by
the rules above. The level is one that is no louder on any fan, so when two fans have different speeds one of them can
lose more: on a 16-inch M1 Pro, from Aggressive's 3,765 and 4,300 rpm Moderate starts at 3,200 on both. Going up is still immediate. With the Apple profile you chose macOS, so `fancurve` only avoids the
sudden drop: on Moderate's speeds, one level every 20 seconds down to Apple's control, whatever the temperature and
whoever made the heat (under 2 minutes from maximum); meanwhile the card counts down and says **This profile leaves
them to macOS.**

## When in doubt, louder

- `fancurve` takes a fan's limits only when they are plausible (a maximum from 1,000 to 20,000 rpm). With a maximum
  that looks wrong, or a read that fails, the fan keeps the last good limits, for its speeds, **Max cooling** and **By
  hand** alike; a fan that never had good ones stays with Apple, its row saying **limits look wrong**, rather than run
  on a wrong number (a maximum read as 65,535 rpm used to be written at **Max cooling**). On a MacBook Pro with M3 or
  M4, where `fancurve` drives all the fans or none, they all stay with Apple until the limits read right. The log says
  which ([logs](../LOGS.md#fancurve)).
- `fancurve` doesn't take a fan below Apple: if Apple already spins it at least as fast as the curve wants, the fan
  stays with Apple (**Apple is spinning the fans faster**). Once a fan is on the curve, what Apple would do is no
  longer visible (the SMC doesn't say), so from then on the curve decides until it gives the fan back.
- **Max cooling**: a reading of 105 °C or more twice in a row means full speed until the chip is below 100 °C, with
  every profile, by hand and during a call. The one exception: a fan whose limits never read right stays with Apple
  (and on an M3 or M4 MacBook Pro so do the others, above), as there is no maximum to set; macOS still cools the Mac.
- Three failed sensor readings in a row also mean full speed, until the sensors answer again, with the same
  exception. A reading fails when more than a quarter of the sensors don't answer or give impossibly high values, or
  when fewer than a third give a value at all; a sensor at 10 °C or less is one that is switched off, as idle cores
  are on some chips. The switched-off ones are always the same, so a reading also fails when the sensors that give a
  value drop below half of those `fancurve` found when it started: an SMC that answers 0 for part of the sensors
  doesn't go unnoticed.
- A fan `fancurve` drives that reads under about 100 rpm for 10 seconds is **not turning**: its row on **Overview**
  says so in amber, a line under the card names it and the speed it is asked for, and `fancurve` asks it for its
  maximum until it turns, never letting go of it. With **Quiet Fans** turned on and off within seconds a fan still
  coasting can stand still for about 13 seconds before it starts ([FAQ](../FAQ.md#a-fan-row-says-not-turning)).

## Sleep, Power Nap and wake

- **Before sleep**, at the first warning, `fancurve` hands the fans back to Apple. If the Mac goes from Power
  Nap (DarkWake) to sleep, a second notification (`IOPMConnection`) lets `fancurve` hand them back before the
  CPU powers down.
- **During Power Nap**, macOS can keep the fans quiet under load with the display off. After a CPU power-down
  warning, `fancurve` resumes control when macOS reports that the CPU is back, even after a very brief sleep.
  If the Mac stays in DarkWake on the power adapter with a `PreventSystemSleep` assertion active, `fancurve`
  resumes control about 10 seconds after the sleep warning. The clocks can detect sleep without a callback.
  Without confirmation the fallback is 60 seconds. A full wake ends the wait.
- **If neither warning arrives**, the fans can keep their last speed during sleep.
  On waking, `fancurve` detects the sleep by comparing two system clocks and starts measuring again. It keeps
  **Max cooling** or full speed for unreadable sensors until a new reading clears the condition.
- **After starting or waking**, `fancurve` takes 5 readings one second apart and uses their average
  (**Measuring after wake**). Meanwhile it never goes above the level it had before sleep, so a short spike doesn't
  turn the fans on, and it goes below only as far as the highest of those readings allows, so a single low reading
  doesn't turn them off.

What happens when the service itself stops is in [the fan service](service.md#when-the-service-stops).

## By hand

<img src="../img/overview-by-hand-light.png" width="400" alt="Overview while set by hand: a blue card saying Manual: both fans at 60%, Moderate comes back in 58:12, with a Back to Moderate button; the curve shows Moderate's level dashed; both fans under Manual control; the By hand slider at 60% for 1 hour, back at 15:18, and the Quiet Fans switch off">

Drag the **By hand** slider on **Overview** to pin both fans at a percentage of their range: 0% is each fan's
minimum, 100% its maximum. Pick how long in **For**: **15 minutes**, **1 hour**, **2 hours** or **Until I switch
back**. While it lasts the menu bar number is blue with a hand, the card says **Manual: both fans at** the percentage
you chose, the profile shows **paused** and its level is dashed on the curve.

By hand ends:

- when the time runs out, or when you press **Back to** the profile on the card or pick a profile;
- when **Max cooling** starts: the fans go to maximum, By hand stays off and a notification says **Max cooling on**.
  You can take over again once the chip reads below 100 °C;
- not when the sensors stop answering: the fans go to maximum until they are back, then to your setting.

By hand survives sleep, but not a restart of the service. During Power Nap it is suspended and the profile runs
instead, so the fans are never left pinned in a closed Mac (**Manual resumes when the Mac wakes up fully.**). During a
quiet call it waits too (**Manual resumes after the call.**, or **Manual resumes afterwards.** when Quiet Fans was turned on by hand).
When a closed-lid safeguard controls the fans, **By hand** keeps control if it asks for more cooling than the
safeguard. The safeguard takes over when it asks for more.
