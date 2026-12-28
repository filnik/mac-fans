// fancurve: leaves the fans on automatic while the chip is lukewarm and raises them before Apple does when it heats up,
// in small steps. Goal: a chip cooler than Apple keeps it, with the lowest rpm possible;
// maximum only under heavy, sustained load. When in doubt, louder.
//
//   sudo ./install.sh        builds, tests and installs it as a service that starts at boot
//   sudo ./uninstall.sh      removes it and puts the fans back on automatic
//   sudo ./fancurve          by hand, until you stop it (Ctrl-C or Ctrl-Z); --log FILE writes to a file.
//                            It exits if the service is already running: two copies would fight over the fans.
//   ./fancurve               without sudo: reads and says what it would do, writes nothing
//   cc -DTEST -o fancurve-test fancurve.c && ./fancurve-test     runs the logic tests
//
// How it talks to the Fan Monitor app (profiles, manual, socket, state and history files): PROTOCOL.md.
//
// Temperature used: the highest of the chip sensors (CPU cores, GPU, SoC hot spots), as a moving average
// over ~30 s. "moderate" profile curve: <68 °C Apple automatic · 68-75 2500 · 75-82 3200 · 82-88 4000 ·
// 88-94 4800 · from 94 maximum. Those rpm are for a fan whose maximum is 5777 (the 16" MacBook Pro M2 to M5): a faster
// fan gets the same share of its own maximum, a slower one keeps the rpm under its maximum and spreads the others
// below it (level_rpm). The "aggressive" profile starts
// earlier and runs harder (average over ~15 s); the Apple profile leaves the fans to macOS. One profile for the
// charger, one for the battery.
// It steps up at once; only the first step out of Apple's control waits for a second reading in a row that asks for it
// (FIRST_READS; not in DarkWake). It steps down one level at a time, when the average is at least 4 °C under the
// threshold and the reading itself allows the lower level, and how fast depends on who made the heat (the process
// name using the most CPU when the curve climbed, if that is a core and a half or more): while it is still at work,
// one level every 3 minutes; once it is done, at once and then one level every 20 s; with nobody to name the first
// level after the wait there has always been (3 minutes, or 1 when the average dropped two levels or more), then one
// every 30 s. The lowest speed is kept 90 s before the fans go back to Apple. A process still at work stops holding
// the fans once the chip has been cool for a minute. A change of profile that asks for less comes down the same way;
// to the Apple profile, one level every 20 s.
// Never below Apple: if on automatic Apple already spins a fan at least as fast as the curve, it stays with Apple. (Once
// in manual the curve no longer sees what Apple would want: from then on only the curve counts.)
// Emergency (for the user "max cooling"): if the instant reading stays ≥105 °C for two readings in a row, maximum
// until it drops below 100.
// If the sensors do not answer (or more than a quarter do not answer or give absurd values) for 3 readings in a row:
// maximum until they come back.
// Start, wake and gaps of more than 30 s without readings: 5 readings at 1 s, and the level comes from their average; in the
// meantime it stays at most at the level from before sleep, and drops only if even the highest reading allows it: a
// wake-up spike does not turn the fans on, a single low reading does not turn them off. After 10 s it closes with the
// readings it has anyway. After a shorter pause without sleep the reading weighs in proportion to the time passed.
// Before the Mac goes to sleep it gives the fans back to Apple, so they do not spin in a bag. On wake, also in DarkWake
// where only the clocks may tell us that a sleep went through, it resumes on the next cycle.
// When it stops it puts the fans back on automatic. If the SMC does not accept that, it sets their target to maximum.
// Quiet during calls (the app's "quiet" command): fans to Apple and a power mode no higher than Automatic as long as
// the app renews it, Low Power once the chip gets hot; emergency and silent sensors still go to maximum.
// Energy choices are queued independently of fan control. Only quiet can temporarily use another mode instead.
#include "smc.h"
#include <math.h>
#include <errno.h>
// The service's version and build, for the app to tell an old service from its own. The build passes them
// (install.sh and the app's release script read them from app/scripts/bundle.sh); built by hand it is "dev", build 0.
#ifndef FANCURVE_VERSION
#define FANCURVE_VERSION "dev"
#endif
#ifndef FANCURVE_BUILD
#define FANCURVE_BUILD 0
#endif
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// --- Profiles and curves ----------------------------------------------------------------------------------------
// The order is the one in PROTOCOL.md: the index ends up in the history files.
enum { P_APPLE = 1, P_MODERATE = 3, P_AGGRESSIVE = 4, NPROFILES = 5 };  // 0 and 2 are retired ring IDs
static const char *const PROFILE_ID[NPROFILES] = {[P_APPLE]="apple", [P_MODERATE]="moderate", [P_AGGRESSIVE]="aggressive"};
int profile_index(const char *id) {
  for (int p = 0; p < NPROFILES; p++) if (PROFILE_ID[p] && !strcmp(id, PROFILE_ID[p])) return p;
  return -1;
}

enum { NLEVELS = 6, LEVEL_MAX = NLEVELS, HYST = 4, HOLD = 180, HOLD_FAR = 60, HOLD_LAST = 90, STEP = 20, STEP_SLOW = 30, GAP = 30,
       COOL = 60, MAX_FAILS = 3, HOT_READS = 2, FIRST_READS = 2, WARM = 5, WARM_MAX_S = 10 };
// FIRST_READS: the first step out of Apple's control (level 0 to any level) needs the average to ask for it on this
// many readings in a row; the second one goes straight to the level it asks for. A short average follows one hot
// reading too closely: with the aggressive one (~15 s) a 5 s spike moves it by a third of the jump. On 6-7 Dec 2026,
// 15 hours on that profile, 11 of 23 fan starts came from one or two hot readings (07/12 11:23:37: average 63.5 °C
// after a reading of 86.1 °C, 11 °C up in one step; the next reading 57.7 °C, the average never back at 62), each
// with 100-170 s at 2800 rpm and often another start within 5 minutes: four on/off cycles in 20 minutes with the Mac
// at 1-3 W. Replayed on that history, the 5 starts where the average asked for a single reading do not happen. The
// price is one reading (5 s) and only there: from level 1 up, the 105 °C rule, silent sensors, the restart and a
// change of profile react as before, and in DarkWake (State.dark) nothing waits, because that is where macOS leaves
// the fans still.
// Who is behind the heat, for the way down (down_wait). DOWN_SLOW: nobody to name (diffuse load, DarkWake, a process
// that could not be told); DOWN_HOLD: the responsible process is still at work; DOWN_FAST: it is done. DOWN_COOL is
// never the caller's: it is DOWN_HOLD once the chip has been cool for COOL seconds (down_mode).
enum { DOWN_SLOW, DOWN_HOLD, DOWN_FAST, DOWN_COOL };
// rpm: 0 = Apple automatic, -1 = the fan's maximum; the others are a fan's with a maximum of REF_MAX, and on each fan
// level_rpm makes them its own. keep: how much of the old average is left after a 5 s sample (5/6 = average
// over ~30 s, 2/3 = over ~15 s).
typedef struct { float thresh[NLEVELS - 1], rpm[NLEVELS], keep; } Curve;
static const Curve MODERATE = {{68, 75, 82, 88, 94}, {0, 2500, 3200, 4000, 4800, -1}, 5.0f / 6.0f};
static const Curve AGGRESSIVE = {{62, 68, 74, 80, 86}, {0, 2800, 3500, 4300, 5000, -1}, 2.0f / 3.0f};
static const float EMERG_ON = 105, EMERG_OFF = 100;

// --- Levels on each fan's limits --------------------------------------------------------------------------------
// The curves' rpm are those of the reference fan: the 16" MacBook Pro M2 to M5 Pro/Max, both fans 5777 rpm at most.
// With the same rpm on every fan a 16" M1 Pro (fans 1499 to 4296 and 4744 rpm) had only 3 real levels of Aggressive's
// 5: 5000 was the maximum, and 4300 fan 0's maximum; a 14" M4 Pro (7826 rpm) ran every level quieter than the 16".
// The rule, per fan (chosen by the maintainer on 9 Dec 2026, "never slower than before"):
// - a fan with the reference maximum or a higher one gets every level as the same share of its own maximum: the 14"
//   M4 Pro runs each level louder, as the 16" does at the same share;
// - a slower fan keeps every level under its maximum at the curve's rpm, as it ran them before 9 Dec: never slower
//   than before; the levels at or above its maximum, which all ran it at its maximum, and the maximum share what is
//   left above the last level kept, up to the maximum, in equal steps: on the M1 Pro Aggressive is 2800, 3500, 3765,
//   4031 and 4296 on fan 0, five speeds where there were three. A fan that keeps none spreads them all from its
//   minimum;
// - never below the fan's minimum, never above its maximum; the thresholds, the hysteresis, the waits, max cooling and
//   the sensor rules do not change.
// The rule of the morning of 9 Dec, the same share on every fan, made the M1 Pro slower than before at every level
// (Aggressive's 2800 was 2082). Apple runs the two fans of a Mac at different speeds too: each fan has its own.
// Only plausible limits are ever kept (smc.h, fan_limits_plausible: a maximum from 1000 to 20000 rpm above a minimum
// above 0); with others the last good ones stay, and a fan that never had any is not driven, as one whose limits cannot
// be read. So every fan fancurve drives has limits for its levels.
enum { REF_MAX = 5777 };
// The rpm level asks of a fan with limits mn..mx: the one place the rule lives (the app's twin is Curve.levelRpm). It
// needs the whole curve: where a slower fan's levels stop being under its maximum. 0 (Apple) and -1 (the maximum) stay;
// so does the curve's rpm on limits that are not plausible, which no fan that fancurve drives has.
float level_rpm(const Curve *c, int level, float mn, float mx) {
  float ref = c->rpm[level];
  if (!(ref > 0) || !fan_limits_plausible(mn, mx)) return ref;
  double r = ref;
  if (mx >= REF_MAX) r = round((double)ref * mx / REF_MAX);
  else {
    // fit: the first level not under the maximum; it and those above, then the maximum (top), share what is left
    // above the last level kept (or the minimum), in equal steps. The curve rises, so the ones before it are all under.
    int top = NLEVELS - 1, fit = 1;
    while (fit < top && c->rpm[fit] > 0 && c->rpm[fit] < mx) fit++;
    if (level >= fit) {
      double base = fit > 1 && c->rpm[fit - 1] > mn ? c->rpm[fit - 1] : mn;
      r = round(base + (mx - base) * (level - fit + 1) / (top - fit + 1));
    }
  }
  return r < mn ? mn : r > mx ? mx : (float)r;
}

// The profile's curve; NULL for the Apple profile.
const Curve *profile_curve(int p) { return p == P_MODERATE ? &MODERATE : p == P_AGGRESSIVE ? &AGGRESSIVE : NULL; }
// The curve used to keep the average even when the profile has none: the average is still needed (keeping the Mac
// awake, manual, history).
const Curve *tracking_curve(int p) { return p == P_AGGRESSIVE ? &AGGRESSIVE : &MODERATE; }
// The curve that drives the fans now. In DarkWake (Power Nap, dark = 1) the Apple profile uses the moderate one with
// all its safeguards: that is exactly where macOS keeps the fans still under load, until Thermal Emergency Sleep.
// And after a change to the Apple profile with the fans up (land, see use_curve) the moderate one brings them down.
const Curve *running_curve(int p, int dark, int land) {
  const Curve *c = profile_curve(p);
  return !c && (dark || land) ? &MODERATE : c;
}

static int level_for(const Curve *c, float t) {
  int l = 0;
  while (l < NLEVELS - 1 && t >= c->thresh[l]) l++;
  return l;
}

// New level given the current one: steps up at once, steps down with hysteresis.
int next_level(const Curve *c, int cur, float t) {
  int up = level_for(c, t), down = level_for(c, t + HYST);
  if (up > cur) return up;
  if (down < cur) return down;
  return cur;
}

// Exponential moving average: about 30 s for "moderate" (with a sample every 5 s the new one weighs 1/6), about
// 15 s for "aggressive" (weighs 1/3). If dt seconds have passed since the last one (pause, failed readings) it weighs
// as much as the missed samples would have.
float smooth(const Curve *c, float avg, float t, double dt) { return avg + (t - avg) * (1 - powf(c->keep, (float)(dt / 5))); }

typedef struct {
  const Curve *c;    // curve in use (never NULL: with the Apple profile it is only for the average)
  int level;         // curve level, 0..NLEVELS-1
  float avg;         // moving average (valid once the restart is over)
  double low_since;  // since when the average has been asking for a lower level (0 = it is not)
  double last_down;  // when the last level was given up (0 = none since the last climb)
  double cool_since; // since when, in that request, the average has been low enough for level 0 (0 = it is not)
  int cool;          // it has been for COOL seconds in a row: a process still at work no longer holds the fans
  int land;          // 1 = the profile has no curve (Apple): c only brings the fans down to automatic (use_curve)
  int mode;          // DOWN_*: set by the caller before step()
  int dark;          // 1 = DarkWake: the first step does not wait for a second reading; set by the caller before step()
  int rising;        // readings in a row whose average asked to leave level 0 (the first step: FIRST_READS)
  int climbed;       // step() raised the level, or took it from a new curve: the caller looks for who is responsible
  double last;       // time of the last good reading (monotonic clock, counts during sleep too)
  int warm;          // readings collected since the last restart; from WARM on the average is ready
  float wsum, wmax;  // sum and maximum of those readings
  int wfrom;         // level at the start of the restart: during the restart it never goes above it
  double wstart;     // time of the first reading of the restart
  int hot;           // consecutive readings above EMERG_ON
  int emergency;     // 1 = maximum because of temperature
  int fails;         // consecutive failed readings
} State;

// Start: level 0 (Apple automatic) until the restart has its WARM readings.
void start(State *s, const Curve *c, double now) { memset(s, 0, sizeof *s); s->c = c; s->last = now; }

// CLOCK_MONOTONIC counts sleep, CLOCK_UPTIME_RAW does not. A busy cycle advances both.
// Keep the same half-second tolerance for both announced and unannounced sleeps.
typedef struct { double mono, up; } SleepClock;
static double sleep_gap(SleepClock before, SleepClock after) {
  double gap = (after.mono - before.mono) - (after.up - before.up);
  return gap > 0.5 ? gap : 0;
}

// A fresh average and descent even after a short sleep. Keep the existing warm-up ceiling and safety
// overrides: only a good, cool reading may end max cooling, and a sleep does not fix a failed sensor.
static void restart_curve(State *s, double now) {
  *s = (State){.c = s->c, .last = now, .wfrom = s->level, .level = s->level,
               .emergency = s->emergency, .fails = s->fails};
}

enum { DARK_CHECK = 10, SLEEP_TIMEOUT = 60 };
enum { WAIT_FOR_WAKE, CHECK_DARK, RESUME_TIMEOUT };
static int sleep_wait(double elapsed, int may_check) {
  if (elapsed >= SLEEP_TIMEOUT) return RESUME_TIMEOUT;
  return elapsed >= DARK_CHECK && may_check ? CHECK_DARK : WAIT_FOR_WAKE;
}
static int dark_on_ac(int source, int caps) { return source == 0 && caps == 9; }

// 1 while it collects the restart readings: the loop reads every second instead of every 5.
int warming(const State *s) { return s->warm < WARM; }

// Nothing asks to step down any more: the wait and the count of the cool chip start over.
static void settled(State *s) { s->low_since = 0; s->cool_since = 0; s->cool = 0; }

// 1 if level l of c is no faster than level from of was on any fan with plausible limits in lim (each fan's levels:
// level_rpm); with none (lim NULL, no limits read yet) on the reference fan, the curves' own rpm. Per fan: a slower fan
// keeps the levels under its maximum and spreads the others (level_rpm), so the curves' rpm do not keep their order there
// (Aggressive's 4300 is 3765 on a fan of 4296 rpm, Moderate's 4000 stays 4000).
static int no_louder(const Curve *c, int l, const Curve *was, int from, const float (*lim)[2]) {
  int fans = 0;
  for (int f = 0; lim && f < FAN_MAX_COUNT; f++) {
    if (!fan_limits_plausible(lim[f][0], lim[f][1])) continue;
    fans++;
    if (level_rpm(c, l, lim[f][0], lim[f][1]) > level_rpm(was, from, lim[f][0], lim[f][1])) return 0;
  }
  return fans || c->rpm[l] <= was->rpm[from];
}

// Profile change. The new curve's level comes from the current average, with no hysteresis or wait (the thresholds
// are different: the previous level means nothing). But the fans do not drop to it in one step: they are at level
// from of curve was (0 = it does not drive them, NLEVELS - 1 = maximum), and when the new one asks for less they start
// from its highest level that is at or below that speed on every fan (the maximum stays the maximum, a speed under its
// lowest starts there) and come down from there by the usual rules (come_down). Never above on any fan: whoever picks
// a quieter profile must not hear the fans get louder. On the table's rpm what is lost at once is less than a level;
// where the fans' levels differ one fan can lose more, since the level must suit the other too: on the 16" M1 Pro,
// Aggressive's level 3 (3765 and 4300) becomes Moderate's level 2 (3200 on both), as its 4000 is louder on fan 0.
// lim: each fan's limits (fan_limits), for its speeds (no_louder); NULL: the curves' own rpm.
// land: the new profile has no curve of its own (Apple). c then only brings the fans down from that level to
// automatic, at any temperature; without a speed to come down from there is nothing to do, as before.
void use_curve(State *s, const Curve *c, const Curve *was, int from, const float (*lim)[2], int land) {
  land = land && from != 0;
  if (s->c == c && !land && !s->land) return;
  s->c = c; settled(s); s->last_down = 0; s->climbed = 1; s->land = 0;
  if (warming(s)) return;
  int want = land ? 0 : level_for(c, s->avg), at = from >= NLEVELS - 1 ? NLEVELS - 1 : from > 0;
  while (from > 0 && from < NLEVELS - 1 && at < NLEVELS - 2 && no_louder(c, at + 1, was, from, lim)) at++;
  s->level = at > want ? at : want;
  s->land = land;
}

// Since when the wait for the next step down has been running (0 = no step is pending): from the request, or from
// the previous step if that came later.
double down_since(const State *s) { return s->low_since == 0 ? 0 : s->low_since > s->last_down ? s->low_since : s->last_down; }

// The level the fans are asked to come down to: the one the average calls for, with its hysteresis, or automatic at
// any temperature while the Apple profile is bringing them down (land).
static int wanted(const State *s) { return s->land ? 0 : next_level(s->c, s->level, s->avg); }
// The way down in force (DOWN_*): the caller's, except that a process still at work does not hold a cool chip's fans,
// and that on the way down to Apple (land) nobody is waited for.
int down_mode(const State *s) { return s->land ? DOWN_SLOW : s->mode == DOWN_HOLD && s->cool ? DOWN_COOL : s->mode; }

// How long the request to step down must have lasted before one level is given up (never more than one at a time: no
// jump from maximum to off). The wait is there to avoid oscillating near a threshold, not to keep the maximum on a
// cold chip once the load is gone.
// - DOWN_HOLD, the responsible process is still at work: HOLD above the lowest speed, however far the average has dropped.
//   Long builds have cool phases, and the fans should still be there when the next hot one starts; but a process that
//   is busy without heating the chip (one thread, efficiency cores) must not pin them for ever, so they still come
//   down, at the pace of the old wait and never faster than before.
// - DOWN_COOL, it is still at work but the chip has been cool for COOL seconds (the average low enough for level 0
//   all that time): as DOWN_SLOW. On 7 Dec 2026 a build that had finished its heavy work held the maximum on a chip
//   at 54 °C, 3 minutes a level. If the average rises again the hold is back, and above a threshold the fans go up.
// - the last level, the lowest speed before the fans go back to Apple: HOLD_LAST, whoever made the heat.
// - DOWN_FAST, the responsible process is done: the first level at once, then one every STEP seconds.
// - DOWN_SLOW, nobody to name: the first level after the wait there has always been (HOLD for a single level,
//   HOLD_FAR when the average asks two or more lower), so until then the fans are never quieter than they used to
//   be; then one level every STEP_SLOW seconds for the rest of that descent (the request has not stopped since the
//   level before was given up).
// - on the way down to Apple (land): STEP at every level, the lowest speed too, whoever made the heat. The user chose
//   macOS: this only keeps the fans from dropping in one step.
int down_wait(const State *s) {
  int far = s->level - wanted(s) >= 2, mode = down_mode(s);
  int going = s->low_since > 0 && s->low_since <= s->last_down;
  if (s->land) return STEP;
  if (s->level == 1) return HOLD_LAST;
  if (mode == DOWN_HOLD) return HOLD;
  if (mode == DOWN_FAST) return s->last_down > 0 ? STEP : 0;
  return going ? STEP_SLOW : far ? HOLD_FAR : HOLD;
}

// The level after this reading, with the average already updated. Up at once, to wherever the average asks; from
// level 0 on the second reading in a row that asks (FIRST_READS), straight to that reading's level. Down one
// level, when the average has asked for less (next_level, with its hysteresis) for the whole wait (down_wait) and the
// reading of this cycle allows the lower level too: never below what the chip asks for right now. If the average
// climbs back above the threshold minus the hysteresis the request is over, and a new one starts from scratch.
// While the request lasts it also counts for how long the average has been low enough for level 0 (cool). On the
// way down to Apple (land) the reading is not asked: no curve of that profile wants a level for it.
static int come_down(State *s, float t, double now) {
  int cand = wanted(s), first = s->level == 0 && cand > 0 && !s->dark;
  s->rising = first ? s->rising + 1 : 0;
  if (first && s->rising < FIRST_READS) { settled(s); return 0; }
  if (cand > s->level) { settled(s); s->last_down = 0; s->climbed = 1; return cand; }
  if (cand == s->level) { settled(s); return cand; }
  if (s->low_since == 0) s->low_since = now;
  if (level_for(s->c, s->avg + HYST) > 0) s->cool_since = 0;
  else if (s->cool_since == 0) s->cool_since = now;
  s->cool = s->cool_since > 0 && now - s->cool_since >= COOL;
  if (now - down_since(s) < down_wait(s)) return s->level;
  if (!s->land && level_for(s->c, t) >= s->level) return s->level;
  s->last_down = now;
  return s->level - 1;
}

// One step per reading. t = highest temperature read now (< 0 if the sensors did not answer).
// Returns the level to apply: 0..NLEVELS-1, or LEVEL_MAX for the maximum.
int step(State *s, float t, double now) {
  if (t < 0) {
    // A gap in readings interrupts the 3 minutes before stepping down; the 105 °C streak and the first step's stay.
    settled(s);
    if (++s->fails >= MAX_FAILS) return LEVEL_MAX;
    return s->emergency ? LEVEL_MAX : s->level;
  }
  s->fails = 0;
  if (now - s->last > GAP) {  // wake, or a long gap in readings: restart
    s->warm = 0; s->wsum = 0; s->wmax = 0; s->wfrom = s->level; s->hot = 0; s->land = 0; s->rising = 0;
  }
  if (s->warm < WARM) {
    // Restart: the level comes from the average of the first WARM readings. Meanwhile it stays at most at the previous
    // one (a wake-up spike does not turn the fans on) and drops only as much as the highest reading allows (if the chip
    // cooled down during sleep it goes straight back down, but a single low reading does not turn the fans off).
    if (s->warm == 0) s->wstart = now;
    s->wsum += t; s->warm++;
    if (t > s->wmax) s->wmax = t;
    if (s->warm == WARM || now - s->wstart >= WARM_MAX_S) {  // intermittent readings: it does not wait forever
      s->avg = s->wsum / s->warm; s->level = level_for(s->c, s->avg); settled(s); s->last_down = 0; s->warm = WARM;
      s->climbed = 1;
    } else {
      int l = level_for(s->c, s->wmax);
      s->level = l < s->wfrom ? l : s->wfrom;
    }
  } else {
    s->avg = smooth(s->c, s->avg, t, now - s->last);
    s->level = come_down(s, t, now);
    if (s->level == 0) s->land = 0;  // the way down to Apple is over
  }
  s->last = now;
  if (t >= EMERG_ON) { if (++s->hot >= HOT_READS) s->emergency = 1; }
  else { s->hot = 0; if (t < EMERG_OFF) s->emergency = 0; }
  return s->emergency ? LEVEL_MAX : s->level;
}

// What to do with a fan in mode `mode` (0 auto, 1 manual, -1 not read) with target tg, if the curve wants `want`:
// 0 = already fine, 2 = stays with Apple, which on automatic already spins it at least as fast as the curve (when in
// doubt, louder), 1 = must be written. An unreadable target (NaN, infinity) proves nothing: write it.
// unlocked: Ftst is not proven 0 (it is 1, or cannot be read: see take_step). macOS may have let go of the fans, so
// none stays on automatic, and a mode that cannot be read is written again instead of trusted.
int fan_decision(int mode, float tg, float want, int unlocked) {
  if (!isfinite(tg)) return 1;
  // Apple or us, it already spins at least this fast: not lowered blindly
  if (mode < 0 && tg >= want - 50 && !unlocked) return 0;
  if (mode == 1 && fabsf(tg - want) <= 50) return 0;
  if (mode == 0 && tg >= want - 50 && !unlocked) return 2;
  return 1;
}

// --- Fans that do not turn -----------------------------------------------------------------------------------------
// 9 Dec 2026, 16" M1 Pro (fans 1499 to 4296 and 4744 rpm): Quiet Fans on and off two seconds apart, right after a stress
// test. The fans went to Apple (mode 0, target 0) from about 4500 rpm and came back to us at 5000: the SMC confirmed
// mode and target, and both fans read 0 rpm for about 13 s before they spun up, past the target. fan_decision looks at
// mode and target only, so nothing was written or logged and the state said level 4 with no error. (Maybe the
// controller does not start a fan still coasting after a stop: an inference, not verified.) From a long stop a fan is
// past 3000 rpm within 6 s.
// A fan we hold in manual (held), with a target at or above its minimum, that reads under STALL_RPM for STALL_AFTER
// seconds in a row is not turning. A reading that cannot be taken (rpm < 0, or not a number), or a mode that cannot be
// read (held < 0), proves nothing: the count goes on, and a fan not turning stays so. More than GAP seconds between two
// cycles of a run ends it, whatever the cycle after says, and the count starts again: the daemon was not watching
// (the Mac slept or the SMC hung) and its last reading is too old to go on from.
enum { STALL_RPM = 100, STALL_AFTER = 10 };
// since: the first slow reading of the run (> 0 while there is one); last: the latest cycle of the run; on: not turning.
typedef struct { int on; double since, last; } Stall;
// STALL_END: it turns again, or the fan is no longer ours; STALL_GAP: ended by a gap of more than GAP seconds.
enum { STALL_SAME, STALL_START, STALL_END, STALL_GAP };
// One cycle of one fan. held: 1 we hold it in manual, 0 we do not, -1 its mode could not be read (not a let-go).
int stall_step(Stall *s, int held, float target, float min, float rpm, double now) {
  int gap = s->on && now - s->last > GAP;
  if (s->since > 0 && now - s->last > GAP) *s = (Stall){0};  // first: a reading after a gap goes on from nothing
  int watched = held != 0 && min > 0 && target >= min, ended = gap ? STALL_GAP : STALL_SAME;
  if (watched && (held < 0 || !(rpm >= 0))) { if (s->since > 0) s->last = now; return ended; }
  if (!watched || rpm >= STALL_RPM) {
    if (s->on) ended = STALL_END;
    *s = (Stall){0};
    return ended;
  }
  if (s->since == 0) s->since = now;
  s->last = now;
  if (!s->on && now - s->since >= STALL_AFTER) { s->on = 1; return STALL_START; }
  return ended;
}

// --- Fans that macOS does not give up ----------------------------------------------------------------------------
// On M3 and M4 laptops macOS (thermalmonitord) holds the fans: manual is written only after setting the key Ftst to 1
// and waiting a few seconds for it to let go. If within UNLOCK_MAX seconds it does not let go (under heavy load it may
// not), or if a fan we were driving is taken back more than LOST_MAX times in LOST_WINDOW seconds, the fans stay with
// Apple for YIELD_FOR seconds: we do not fight macOS over the fans. Except when they are needed at maximum (top): there
// the pause is never taken, everything is given back and it tries again on the next cycle.
// A refused fan shows as an error in the state: at once if Ftst is missing, after UNLOCK_GRACE seconds if it is there
// (a normal unlock takes about 4).
enum { UNLOCK_MAX = 30, UNLOCK_GRACE = 10, YIELD_FOR = 600, LOST_MAX = 3, LOST_WINDOW = 300 };
enum { TAKE_NONE, TAKE_UNLOCK, TAKE_WAIT, TAKE_YIELD };
// fast: the Mac has Ftst, it retries every second (macOS lets go within a few seconds); without it, every normal cycle.
// asked: Ftst was set to 1 in this wait (the caller sets it when the write went through).
// lost_at: when the last fans were taken back by macOS, at most LOST_MAX of them (lost).
typedef struct { int waiting, lost, fast, asked; double since, until, lost_at[LOST_MAX]; } Take;
// After trying to drive the fans. refused: at least one did not accept manual; ftst: value of the key (fan_ftst).
// TAKE_UNLOCK: set Ftst to 1; TAKE_WAIT: retry on the next cycle; TAKE_YIELD: give everything back to Apple.
// The unlock is asked for whenever Ftst reads 0 and was not set in this wait: also after a first read that failed,
// or a write that did not go through. Once set it is not set again in the same wait, even if the fans were given back.
int take_step(Take *t, int refused, int ftst, int top, double now) {
  if (!refused) { t->waiting = 0; return TAKE_NONE; }
  if (!t->waiting) { t->waiting = 1; t->asked = 0; t->fast = ftst != FTST_ABSENT; t->since = now; }
  else if (now - t->since >= UNLOCK_MAX) { t->waiting = 0; t->until = top ? 0 : now + YIELD_FOR; return TAKE_YIELD; }
  return ftst == 0 && !t->asked ? TAKE_UNLOCK : TAKE_WAIT;
}
// A fan we were driving went back to automatic by itself. 1 if it is the fourth time within LOST_WINDOW seconds,
// counted back from now (not from the first one): give everything back to Apple.
int take_lost(Take *t, double now) {
  int recent = 0;
  for (int i = 0; i < t->lost; i++) recent += now - t->lost_at[i] <= LOST_WINDOW;
  if (recent >= LOST_MAX) { t->lost = 0; t->waiting = 0; t->until = now + YIELD_FOR; return 1; }
  if (t->lost == LOST_MAX) { memmove(t->lost_at, t->lost_at + 1, (LOST_MAX - 1) * sizeof *t->lost_at); t->lost--; }
  t->lost_at[t->lost++] = now;
  return 0;
}

// --- Lines that would repeat ----------------------------------------------------------------------------------
// An event that can come back many times while nothing else changes (macOS refusing the fans every 10 minutes, idle
// sleep refused at every request) is logged the first time, then at most once every `every` seconds, and that line
// says how many were not logged since the one before (repeat_more). repeat_end closes the run: the total and how long
// it lasted, for a last line.
typedef struct { int on, total, unsaid; double first, said; } Repeat;
static int repeat_hit(Repeat *r, double now, double every) {
  if (!r->on) { *r = (Repeat){1, 1, 0, now, now}; return 1; }
  r->total++;
  if (now - r->said < every) { r->unsaid++; return 0; }
  return 1;
}
// After a hit that is logged: " (N more times in the last M min)" when some were not, else "". Then counts from here.
static void repeat_more(Repeat *r, double now, char *buf, size_t n) {
  if (r->unsaid) snprintf(buf, n, " (%d more times in the last %.0f min)", r->unsaid, (now - r->said) / 60);
  else if (n) buf[0] = 0;
  r->unsaid = 0; r->said = now;
}
// 0 if no run was open; else how many hits it had (*minutes: how long since the first), and it is closed.
static int repeat_end(Repeat *r, double now, double *minutes) {
  int total = r->on ? r->total : 0;
  if (minutes) *minutes = r->on ? (now - r->first) / 60 : 0;
  *r = (Repeat){0};
  return total;
}

// The writes of one power mode that did not take at once (6 Dec, E01): a pmset that times out is tried again at every
// minute's read for as long as the mode is wanted, and only the first attempt and the first timeout are logged; the
// end of the run says how many there were. target -1: no run.
typedef struct { int target, tries, timeouts; double since; } PmTries;
enum { PM_KEEP, PM_DONE, PM_DROPPED };
// A write of target starts: 1 if it is the first of its run, the one to log.
static int pm_tries_write(PmTries *t, int target, double now) {
  if (t->target == target) { t->tries++; return 0; }
  *t = (PmTries){target, 1, 0, now};
  return 1;
}
// The write was killed at its deadline: 1 for the first timeout of the run.
static int pm_tries_timeout(PmTries *t) { return t->target >= 0 && ++t->timeouts == 1; }
// A completed read: cur is the mode macOS has, pending the one still to be written (-1: none). PM_DONE when the target
// is in effect, PM_DROPPED when it is no longer to be written: the run is closed and *ended holds it. *ended->tries > 1
// or a timeout make it worth a line. PM_KEEP while it waits for the next attempt.
static int pm_tries_read(PmTries *t, int cur, int pending, PmTries *ended) {
  if (t->target < 0 || (cur != t->target && pending == t->target)) return PM_KEEP;
  *ended = *t;
  *t = (PmTries){-1, 0, 0, 0};
  return cur == ended->target ? PM_DONE : PM_DROPPED;
}

// Sensor reading, one value at a time: keeps the hottest among the plausible ones (10-130 °C). A sensor that does not
// answer, or gives 130 °C or more or a non-number (NaN, plus or minus infinity), counts as faulty. One at 10 °C or less
// is off: on M2 Pro/Max, M3 and M4 the sensors of idle cores sit at 0 or a few degrees above or below, even a third of
// them at once. The reading fails (-1) with more than a quarter faulty, because the hottest might be exactly those,
// or with fewer than a third of the sensors alive.
typedef struct { float max; int idx, bad, off, n; } Reading;
static const Reading READING_START = {-1, -1, 0, 0, 0};
void reading_add(Reading *r, int ok, float x, int i) {
  r->n++;
  if (!ok || !isfinite(x) || !(x < 130)) { r->bad++; return; }
  if (!(x > 10)) { r->off++; return; }
  if (x > r->max) { r->max = x; r->idx = i; }
}
int reading_live(const Reading *r) { return r->n - r->bad - r->off; }
float reading_result(const Reading *r) {
  int live = reading_live(r);
  return live == 0 || r->bad * 4 > r->n || live * 3 < r->n ? -1 : r->max;
}
// The off sensors of a Mac are always the same ones. base = the live ones at the first good reading: if they then fall
// below half, the SMC is giving 0 on sensors that used to answer, maybe the hottest, and the reading is not valid.
int reading_lost(const Reading *r, int base) { return reading_live(r) * 2 < base; }

// Sensor list after a scan: those found now and, if the scan had errors, also those of the old list that are missing
// this time, so a passing error does not remove a sensor. out: nnew + nold slots.
int merge_keys(const uint32_t *old, int nold, const uint32_t *found, int nfound, int errors, uint32_t *out) {
  int n = 0;
  for (int i = 0; i < nfound; i++) out[n++] = found[i];
  if (!errors) return n;
  for (int i = 0; i < nold; i++) {
    int seen = 0;
    for (int j = 0; j < nfound && !seen; j++) seen = old[i] == found[j];
    if (!seen) out[n++] = old[i];
  }
  return n;
}

// --- Manual -----------------------------------------------------------------------------------------------------
// The user pins the fans to a percentage of each one's travel, for a time or until they go back.
// until: expiry on the monotonic clock, which counts sleep too (0 = none); until_wall: the same, as Unix time, for the
// app.
typedef struct { int active, percent; double until, until_wall; } Manual;
enum { ACT_APPLE, ACT_CURVE, ACT_MAX, ACT_MANUAL };
// Events, in PROTOCOL.md order: the number ends up in events.ring. A wake with argument WAKE_NO_SLEEP closes a
// sleep notice for which no sleep was observed.
enum { WAKE_NO_SLEEP = 1 };
enum { EV_NONE = -1, EV_PROFILE, EV_MANUAL_ON, EV_MANUAL_OFF, EV_MANUAL_OFF_MAX, EV_MAX_ON, EV_MAX_OFF, EV_SLEEP,
       EV_WAKE, EV_QUIET_ON, EV_QUIET_OFF, NEVENTS };
static const char *const EVENT_ID[NEVENTS] = {"profile", "manual_on", "manual_off", "manual_off_max_cooling",
                                              "max_cooling_on", "max_cooling_off", "sleep", "wake", "quiet_on", "quiet_off"};

void manual_on(Manual *m, int percent, int seconds, double now, double wall) {
  m->active = 1; m->percent = percent;
  m->until = seconds > 0 ? now + seconds : 0;
  m->until_wall = seconds > 0 ? wall + seconds : 0;
}
// 1 if it was active.
int manual_off(Manual *m) { int was = m->active; m->active = 0; return was; }

float manual_rpm(float mn, float mx, int percent) { return mn + (float)percent / 100 * (mx - mn); }

// A fan's rpm as the SMC gives it: a number no fan reaches (or not a number) is a broken reading, not a speed.
int rpm_plausible(float rpm) { return rpm >= 0 && rpm < 100000; }
// The fans' rpm for the log, "a/b/c" (always the first two): never past the n bytes of buf, whatever the values.
void rpm_text(char *buf, size_t n, const float *rpm, int fans) {
  size_t at = 0;
  if (n) buf[0] = 0;
  for (int f = 0; f < (fans < 2 ? 2 : fans); f++) {
    int w = at < n ? snprintf(buf + at, n - at, "%s%.0f", f ? "/" : "", rpm[f]) : -1;
    if (w < 0 || (size_t)w >= n - at) { if (at < n) buf[at] = 0; return; }  // no room for this one: it stops here
    at += (size_t)w;
  }
}

static int needs_max(const State *s) { return s->emergency || s->fails >= MAX_FAILS; }

// After step(): what to do with the fans in this cycle (ACT_*). has_curve: there is a curve in charge (running_curve).
// *ended = EV_MANUAL_OFF if manual ends here because its time ran out, EV_MANUAL_OFF_MAX if emergency closes it;
// otherwise it stays as it is. Emergency is looked at first: if the time runs out in the same cycle as the second
// reading at 105 °C, emergency wins, with its maximum. Silent sensors in manual: maximum until they come back, then
// manual again. In DarkWake (dark) manual is suspended: the curve drives at any temperature. A missed sleep
// warning could otherwise leave a fixed speed in force in a bag, or too little cooling under load.
// It resumes at full wake, if its time has not run out.
// Emergency and silent sensors lead to maximum whatever else is going on: with a curve, with manual, in quiet (where
// curve and manual are suspended and the fans go to Apple) and with an Apple profile too, which has no curve of ours
// (decided on 5 Dec 2026: before, an Apple profile had no maximum of its own). In DarkWake quiet does not count:
// the curve drives there. The caller leaves a Mac without fans out of all this.
int decide(Manual *m, const State *s, int has_curve, int dark, int quiet_active, double now, int *ended) {
  if (m->active && s->emergency && !dark) { m->active = 0; *ended = EV_MANUAL_OFF_MAX; }
  if (m->active && m->until > 0 && now >= m->until) { m->active = 0; *ended = EV_MANUAL_OFF; }
  if (needs_max(s)) return ACT_MAX;
  if (m->active && !dark && !quiet_active) return ACT_MANUAL;
  if (!has_curve || (quiet_active && !dark)) return ACT_APPLE;
  return s->c->rpm[s->level] == 0 ? ACT_APPLE : ACT_CURVE;
}

// --- Quiet during calls --------------------------------------------------------------------------------------------
// The app asks for it for a time (QUIET_MIN..QUIET_MAX seconds) and renews it while the call lasts: if the app dies
// nobody renews it, and at expiry everything goes back as it was. It is not a profile and is not saved: after a reboot
// it is gone. until: expiry on the monotonic clock (counts sleep too); until_wall: the same as Unix time, for the app.
// low: quiet's Low Power step is on, since low_wall (Unix time); it lasts until quiet ends (quiet_low_due).
enum { QUIET_MIN = 30, QUIET_MAX = 600 };
typedef struct { int active, low; double until, until_wall, low_wall; } Quiet;
// 1 if it starts here, 0 if it was already active and is only renewed.
int quiet_on(Quiet *q, int seconds, double now, double wall) {
  int was = q->active;
  if (!was) { q->low = 0; q->low_wall = 0; }
  q->active = 1; q->until = now + seconds; q->until_wall = wall + seconds;
  return !was;
}
// 1 if it was active.
int quiet_off(Quiet *q) { int was = q->active; q->active = 0; q->low = 0; q->low_wall = 0; return was; }
// 1 if it expires here.
int quiet_expired(Quiet *q, double now) { return q->active && now >= q->until ? quiet_off(q) : 0; }
// What decide() takes from quiet. The Low Power step is not in it: it changes the energy mode, never the fan rules,
// so Max cooling and the sensor failure hold with it on (the unit test passes it through here).
int quiet_for_rules(const Quiet *q) { return q->active; }
// 1 if in this cycle it is quiet that leaves the fans to Apple: without it, the curve or manual would drive.
int quiet_rules(int quiet_active, int dark, int act, int has_curve, int manual_active) {
  return quiet_active && !dark && act == ACT_APPLE && (has_curve || manual_active);
}
// Quiet's Low Power step (8 Dec 2026). In quiet the fans stay with Apple, and Automatic does not cool a heavy load: on
// 8 Dec a call ran at 97-108 °C with six bursts of max cooling, and Low Power set by hand took the chip from 108 to
// 62 °C in 45 s at the fans' lowest speed. So from an average of QUIET_LOW_AVG or one reading of QUIET_LOW_READ the
// call's power mode becomes Low Power instead of the fans getting louder, until quiet ends: the same load in Automatic
// was back over 100 °C within a minute. Not in DarkWake, where quiet does not count. Max cooling is untouched (decide).
// 1 when it starts at this reading (t < 0: failed; avg_ok: the average is ready).
static const float QUIET_LOW_AVG = 90, QUIET_LOW_READ = 100;
int quiet_low_due(const Quiet *q, int dark, float t, int avg_ok, float avg) {
  return q->active && !q->low && !dark && t >= 0 && (t >= QUIET_LOW_READ || (avg_ok && avg >= QUIET_LOW_AVG));
}

// --- Keeping the Mac awake while it is hot ------------------------------------------------------------------------
// Once the average has been at AWAKE_ON or more for AWAKE_AFTER seconds in a row it keeps the Mac awake; it lets go
// when the average stays under AWAKE_OFF for HOLD seconds in a row. allowed (awake_allowed): without, it lets go at once.
// AWAKE_AFTER: taken at the first reading at AWAKE_ON, a spike held the Mac awake for the whole HOLD. On 6-7 Dec 2026
// it was taken 11 times in 15 hours, 6 of them for an average that stayed there 5 to 25 s (06/12 22:07:15, one
// reading at 70.7 °C, let go at 22:10:32). Idle sleep comes after minutes of idle: 30 s do not let a build slip into it.
static const float AWAKE_ON = 68, AWAKE_OFF = 64;
enum { AWAKE_AFTER = 30 };
// On battery only while the charge is above AWAKE_BATTERY percent (percent < 0 = not known, which is not above): a
// build must be able to finish with the fans running, but not to empty the battery. Never in DarkWake.
enum { AWAKE_BATTERY = 20 };
int awake_allowed(int enabled, int dark, int on_battery, int percent) {
  return enabled && !dark && (!on_battery || percent > AWAKE_BATTERY);
}
// hot_since: since when the average has been at AWAKE_ON or more without a break (0 = it is not). It is counted also
// while not allowed: when the setting or the charger comes back on a chip that has been hot all along, nothing waits.
typedef struct { int active; double low_since, hot_since; } Awake;
int awake_step(Awake *a, int allowed, int avg_ok, float avg, double now) {
  if (!avg_ok || avg < AWAKE_ON) a->hot_since = 0;  // a restart breaks the row: its average starts over
  else if (a->hot_since == 0) a->hot_since = now;
  if (!allowed) { a->active = 0; a->low_since = 0; return 0; }
  if (!avg_ok) return a->active;  // restart: the average is not there yet, stays as it is
  if (avg >= AWAKE_ON) { a->low_since = 0; if (now - a->hot_since >= AWAKE_AFTER) a->active = 1; }
  else if (a->active && avg < AWAKE_OFF) {
    if (a->low_since == 0) a->low_since = now;
    if (now - a->low_since >= HOLD) { a->active = 0; a->low_since = 0; }
  } else a->low_since = 0;
  return a->active;
}

// --- The lid closed: the ladder and the guard --------------------------------------------------------------------
// "Stay awake on power" with the lid closed (lid_step) and the guard for a closed Mac that another app keeps awake
// (guard_step), as pure decisions.
// They only ever make the fans louder (lid_profile, lid_act): Max cooling and failed sensors keep their maximum.
enum { LID_UNKNOWN = -1, LID_OPEN, LID_CLOSED };
enum { LID_L0, LID_L1, LID_L2, LID_L3 };
enum { LID_ACT_NONE, LID_ACT_LOW_POWER, LID_ACT_SLEEP, LID_ACT_SHUTDOWN, LID_ACT_RESTORE, LID_ACT_RELEASE };
enum { BATT_EVERY = 10 };  // seconds between battery readings
enum { LID_L1_AVG_S = 60, LID_L1_FAN_S = 120, LID_L2_TRIP_S = 60, LID_L2_FAN_S = 300, LID_L2_FROM_L1_S = 600, LID_L3_MAX_S = 180 };
// How long the average at disarm_avg leaves the Mac armed; how long normal temperatures last before L1's count runs back
// and, with an external display, before L1 ends for the first time.
enum { LID_DISARM_S = 30, LID_L1_COOL_S = 60 };
// The heat that comes back once L1 has ended is mostly the same load, and the mode would go up and down with it: every L1
// that begins less than LID_APART_S after the last one ended wants twice the normal seconds, LID_COOL_MAX_S at most.
enum { LID_COOL_MAX_S = 3600, LID_APART_S = 1800 };
// L1's Low Power as the last pass over the energy modes left it. LOW_OFF: it can be asked for (not on, or still fancurve's
// own from an L1 that is over). LOW_NO: nothing to wait for (on before the heat, refused, timed out, read back off; before
// L1 also not known). LID_LOW_WAIT_S: how long an answer may take. LID_LOW_S: how long Low Power has, once in effect,
// before a spike or the average leads to L2.
enum { LOW_OFF, LOW_ASKED, LOW_ON, LOW_NO };
enum { LID_LOW_WAIT_S = 10, LID_LOW_S = 60 };
// °C. The battery limits are fixed, never settings; each counts on two readings BATT_EVERY s apart (BattPair).
// disarm_avg: in the release limits, never above L1's or L2's average.
// cool_*: under both, L1 is no longer hot (as in lid_temperatures_normal).
typedef struct {
  float arm_chip, arm_batt, l1_avg, l1_batt, l1_fan_chip, l2_trip, l2_spike, l2_batt, l2_fan_chip, l3_batt, l3_rising;
  float guard_ask_avg, guard_sleep_avg;
  float disarm_avg, cool_chip, cool_batt;
} LidLimits;
// trip: the threshold chosen for L2 (80, 85 or 90). test: owner test R6's limits ("dev thresholds test").
LidLimits lid_limits(int trip, int test) {
  LidLimits l = {80, 38, 85, 40, 80, (float)trip, 100, 45, 85, 55, 50, 85, 90, trip < 85 ? (float)trip : 85, 80, 38};
  if (test) {
    l.l1_batt = 30; l.l2_batt = 31; l.l2_trip = 60; l.l3_batt = 32; l.l3_rising = 32;
    l.guard_ask_avg = 55; l.guard_sleep_avg = 60;
    l.cool_chip = 60; l.cool_batt = 30;
  }
  return l;
}
// The last two battery readings: a limit counts once both reach it. A reading that is not plausible starts over.
typedef struct { float last, prev; int n; } BattPair;
void batt_push(BattPair *b, int ok, float v) {
  if (!ok) { b->n = 0; return; }
  b->prev = b->last; b->last = v;
  if (b->n < 2) b->n++;
}
int batt_over(const BattPair *b, float limit) { return b->n == 2 && b->prev >= limit && b->last >= limit; }
int batt_rising(const BattPair *b) { return b->n == 2 && b->last > b->prev; }
static const char *lid_l3_reason(const BattPair *b, const LidLimits *l, double maxc_s) {
  if (batt_over(b, l->l3_batt)) return "battery";
  if (batt_over(b, l->l3_rising) && batt_rising(b)) return "battery_rising";
  return maxc_s >= LID_L3_MAX_S ? "max_cooling" : NULL;
}
// Seconds cond has held without a break, -1 when it does not hold; *since keeps when it started (0 = it does not hold).
static double lasting(double *since, int cond, double now) {
  if (!cond) { *since = 0; return -1; }
  if (*since == 0) *since = now;
  return now - *since;
}

// One cycle's readings. lease: the app's lease is alive; console: its user is the console user. sleep_disabled and
// batt as read (-1, BATT_ODD: not readable). batt_new: the battery was read in this cycle. can_assert: hardware and wake state allow arming. sleep_l3: the sleep path is ready for L3 (sleep_l3_ready). sleep_asking:
// a sleep try is under way (sleep_asking); none at L2 with the lid closed (it went through and the Mac woke still closed,
// sleep_went): the ladder asks again.
typedef struct {
  double now;
  int lid, enabled, on_ac, lease, console, sleep_disabled, can_assert;
  int chip_ok, avg_ok, sensors_failed, max_cooling, fans_max;
  float chip, avg;  // this cycle's hottest reading and the moving average
  int batt, batt_new;
  float batt_c;
  int sleep_l3, sleep_asking;
  int low;  // LOW_*: with L1 the answer to its request, before it whether there is one to make
  // external: the live lease reports an external display. low_left: L1's Low Power has not been given back yet (lid_low).
  int external, low_left;
} LidIn;
// armed: with the lid open, everything is there to stay awake once it closes. regime: the lid closed while armed.
// latched: L2 fired; nothing arms again until the lid opens. reason: why the last level came (an English code).
// hot: a heat limit of L2 or Max cooling holds now, whatever tripped the ladder (sleep_heat).
// over_since: since when the average has been at disarm_avg, the lid open or closed. l1_hot: L1's count, hot seconds up
// and, once normal for LID_L1_COOL_S (cooled), normal seconds down, also after an L1 that ended with the lid closed;
// l1_last: when it was last moved.
// owed: the heat ("spike", "trip") that waits for Low Power instead of being L2. full: the fans at their maximum for that
// wait, from the first reading at l2_spike, which alone is never owed. low_asked, low_since: when L1 asked for Low Power
// and when it was first seen in effect.
// ended_at: when L1 last ended with the lid closed (0: never, or LID_APART_S ago). cool_wait: the normal seconds this L1
// wants before it ends (0: LID_L1_COOL_S). drain: it ends only with the count back at 0.
typedef struct {
  int armed, regime, level, latched, spikes, hot, cooled, full, drain;
  const char *reason, *owed;
  double avg_since, trip_since, fans_since, fans_hot_since, maxc_since, over_since, normal_since, l1_hot, l1_last;
  double low_asked, low_since, ended_at, cool_wait;
  BattPair b;
} Lid;
// 1 while a spike or the average waits for Low Power instead of being L2: LID_LOW_WAIT_S for it to be in effect, then
// LID_LOW_S, which never start over at L1.
static int lid_low_waits(Lid *s, const LidIn *in) {
  if (s->level == LID_L0) return in->low == LOW_OFF;
  if (s->level != LID_L1) return 0;
  if (in->low == LOW_ASKED) return in->now - s->low_asked < LID_LOW_WAIT_S;
  if (in->low != LOW_ON) return 0;
  if (!s->low_since) s->low_since = in->now;
  if (in->now - s->low_since < LID_LOW_S) return 1;
  s->owed = NULL;  // it had its minute: from here only the heat there is now counts
  return 0;
}
// Seconds in a row of normal temperatures with the lid certainly closed, -1 when they are not, or are not known.
static double lid_normal(Lid *s, const LidIn *in, const LidLimits *l) {
  return lasting(&s->normal_since, in->lid == LID_CLOSED && in->chip_ok && in->avg_ok && in->avg < l->cool_chip &&
                                   in->batt == BATT_OK && in->batt_c < l->cool_batt, in->now);
}
// With an external display (in doubt, none) Low Power gives way with the lid closed too: nobody opens it to get the Mac
// back to speed. Not while the fans are still at their maximum for it, nor on a reading at l2_spike.
static int lid_gives_way(const Lid *s, const LidIn *in, double normal_s) {
  return in->external && normal_s >= fmax(LID_L1_COOL_S, s->cool_wait) && !(s->drain && s->l1_hot > 0) && !s->full && !s->spikes;
}
// The ladder, once per cycle: the action to take now (LID_ACT_*), only when the level changes, or to give back the Low
// Power of an L1 from before (low_left). L1 Low Power, L2 sleep (fans at maximum until it sleeps, lid_hold_max), L3
// /sbin/shutdown, only after the sleep path failed.
int lid_step(Lid *s, const LidIn *in, const LidLimits *l) {
  double now = in->now;
  if (in->batt_new) batt_push(&s->b, in->batt == BATT_OK, in->batt_c);
  double over_s = lasting(&s->over_since, in->avg_ok && in->avg >= l->disarm_avg, now);
  s->spikes = in->chip_ok && in->chip >= l->l2_spike ? (s->spikes < 2 ? s->spikes + 1 : 2) : 0;
  if (in->lid == LID_OPEN) {
    int was = s->level > LID_L0 || s->latched, armed = s->armed && !was;
    s->regime = s->latched = s->hot = s->cooled = 0; s->level = LID_L0; s->reason = NULL;
    s->avg_since = s->trip_since = s->fans_since = s->fans_hot_since = s->maxc_since = 0;
    s->normal_since = s->l1_hot = s->l1_last = s->low_asked = s->low_since = 0;
    s->owed = NULL; s->full = s->drain = 0; s->ended_at = s->cool_wait = 0;
    s->armed = in->enabled && in->on_ac && in->lease && in->console && in->sleep_disabled == 0 && in->can_assert &&
               in->chip_ok && in->avg_ok && !in->sensors_failed && in->batt == BATT_OK && !in->max_cooling &&
               in->batt_c < l->arm_batt &&
               (armed ? (s->spikes < 2 || in->low == LOW_OFF) && over_s < LID_DISARM_S : in->chip < l->arm_chip && in->avg < l->arm_chip);
    return was ? LID_ACT_RESTORE : LID_ACT_NONE;
  }
  if (!s->regime && (!s->armed || in->lid == LID_UNKNOWN)) {  // macOS decides
    s->armed = 0;
    return lid_gives_way(s, in, lid_normal(s, in, l)) && in->low_left ? LID_ACT_RELEASE : LID_ACT_NONE;
  }
  s->regime = 1;
  int lost = in->lid == LID_UNKNOWN || !in->chip_ok || in->sensors_failed || in->batt != BATT_OK || in->sleep_disabled < 0;
  int waits = lid_low_waits(s, in);
  int hot = in->avg_ok && in->avg >= fminf(l->l1_avg, l->l2_trip), over = in->avg_ok && in->avg >= l->l2_trip;
  double avg_s = lasting(&s->avg_since, hot, now), trip_s = lasting(&s->trip_since, over, now);
  double fans_s = lasting(&s->fans_since, in->fans_max && in->avg_ok && in->avg >= l->l1_fan_chip, now);
  double fans_hot_s = lasting(&s->fans_hot_since, in->fans_max && in->avg_ok && in->avg >= l->l2_fan_chip, now);
  double maxc_s = lasting(&s->maxc_since, in->max_cooling, now);
  double normal_s = -1;
  if (s->level == LID_L1 || (s->level == LID_L0 && s->l1_hot > 0)) {
    double dt = now - s->l1_last;
    normal_s = lid_normal(s, in, l);
    s->cooled = s->level == LID_L1 && normal_s >= LID_L1_COOL_S;
    s->l1_hot = fmax(0, s->l1_hot + (normal_s >= LID_L1_COOL_S ? -dt : normal_s < 0 && s->level == LID_L1 ? dt : 0));
    s->l1_last = now;
    // Half of the ten minutes is gone: another L1 as long as this one, on top of what is left, would be L2 for a load that
    // Low Power does cool.
    if (s->level == LID_L1 && s->l1_hot >= LID_L2_FROM_L1_S / 2) s->drain = 1;
  }
  if (s->level == LID_L0 && s->ended_at && now - s->ended_at >= LID_APART_S) s->ended_at = s->cool_wait = 0;
  const char *load = s->spikes >= 2 ? "spike" : trip_s >= LID_L2_TRIP_S ? "trip" : NULL;
  if (waits && load) s->owed = load;
  s->full = waits && (s->full || load || s->spikes);
  const char *late = waits ? NULL : load ? load : s->owed;
  const char *heat = in->max_cooling ? "max_cooling" : late ? late : batt_over(&s->b, l->l2_batt) ? "battery"
                     : fans_hot_s >= LID_L2_FAN_S ? "fans_at_max" : NULL;
  s->hot = heat != NULL;
  if (s->level >= LID_L2) {
    if (s->level == LID_L2 && in->lid == LID_CLOSED && !in->sleep_asking) return LID_ACT_SLEEP;
    if (s->level > LID_L2 || !in->sleep_l3) return LID_ACT_NONE;
    const char *r = lid_l3_reason(&s->b, l, maxc_s);
    if (!r) return LID_ACT_NONE;
    s->level = LID_L3; s->reason = r;
    return LID_ACT_SHUTDOWN;
  }
  const char *r = in->lid == LID_UNKNOWN ? "lid_unknown" : lost ? "reading_lost" : !in->enabled ? "turned_off"
                  : !in->on_ac ? "unplugged" : !in->lease ? "lease_expired" : !in->console ? "console_left"
                  : in->sleep_disabled ? "sleep_disabled" : heat ? heat
                  : s->level == LID_L1 && s->l1_hot >= LID_L2_FROM_L1_S ? "l1_too_long" : NULL;
  if (r) { s->level = LID_L2; s->armed = 0; s->latched = 1; s->reason = r; s->owed = NULL; return LID_ACT_SLEEP; }
  if (s->level == LID_L1) {
    if (!lid_gives_way(s, in, normal_s)) return LID_ACT_NONE;
    s->level = LID_L0; s->reason = NULL; s->cooled = s->drain = 0; s->low_asked = s->low_since = 0; s->ended_at = now;
    return LID_ACT_RELEASE;
  }
  r = waits && s->spikes ? "spike" : avg_s >= LID_L1_AVG_S ? "average" : batt_over(&s->b, l->l1_batt) ? "battery"
      : fans_s >= LID_L1_FAN_S ? "fans_at_max" : NULL;
  if (!r) return LID_ACT_NONE;
  s->level = LID_L1; s->normal_since = 0; s->l1_last = s->low_asked = now; s->reason = r;
  if (s->ended_at) s->cool_wait = fmin(LID_COOL_MAX_S, 2 * fmax(LID_L1_COOL_S, s->cool_wait));
  return LID_ACT_LOW_POWER;
}
// After slept s of sleep: nothing was observed meanwhile, so every condition starts over; L1's count and what was used of
// Low Power's minute keep their value. A sleep of LID_APART_S also sets the heat before it apart from the one after it.
void lid_slept(Lid *s, double slept) {
  s->avg_since = s->trip_since = s->fans_since = s->fans_hot_since = s->maxc_since = s->over_since = s->normal_since = 0;
  s->spikes = s->cooled = 0; s->b = (BattPair){0}; s->owed = NULL; s->full = 0;
  if (s->l1_last > 0) s->l1_last += slept;
  if (s->low_asked > 0) s->low_asked += slept;
  if (s->low_since > 0) s->low_since += slept;
  if (slept >= LID_APART_S) s->ended_at = s->cool_wait = 0;
}
// While Low Power is tried against 100 °C or the average at L2's limit, and from L2 until the Mac sleeps, with the lid not
// known open: the fans at their maximum.
int lid_hold_max(const Lid *s, int lid) { return (s->level >= LID_L2 || s->full) && lid != LID_OPEN; }
// D6: in the regime the heat rule lets go only without an external display (external_display: in doubt, none).
int lid_heat_released(const Lid *s, int lid, int external) { return s->regime && lid == LID_CLOSED && !external; }
// In the regime Apple and Moderate run the aggressive curve.
int lid_profile(int profile, int regime) { return regime && (profile == P_APPLE || profile == P_MODERATE) ? P_AGGRESSIVE : profile; }
// After decide(), the sleep path only raises the target, to ACT_MAX.
int lid_act(int act, int hold_max) { return hold_max ? ACT_MAX : act; }
static int lid_temperatures_normal(int avg_ok, float avg, int batt, float batt_c) {
  return avg_ok && avg < 80 && (batt == BATT_NONE || (batt == BATT_OK && batt_c < 38));
}
// The mode Low Power replaced comes back with the lid open and normal temperatures (decision 4). With it closed, see
// lid_gives_way.
int lid_restore_due(int lid, int avg_ok, float avg, int batt, float batt_c) {
  return lid == LID_OPEN && lid_temperatures_normal(avg_ok, avg, batt, batt_c);
}

// The verified sleep path: after a request the Mac must be asleep within SLEEP_VERIFY s, or it asks again. While another
// process holds PreventSystemSleep macOS accepts a plain request and drops it; one with the reason "Dark Wake Thermal
// Emergency" goes through (macOS 27.3, 25 Dec 2026). So two failures within SLEEP_FAIL_WINDOW s make L3 possible
// (sleep_l3_ready) only when they are of thermal requests or bounces (back within SLEEP_BOUNCE s); one request not
// permitted (sleep off for the whole Mac) does at once, whatever its reason.
enum { SLEEP_VERIFY = 15, SLEEP_FAIL_WINDOW = 90, SLEEP_BOUNCE = 1 };
enum { SLEEP_NONE, SLEEP_NORMAL, SLEEP_THERMAL };
enum { SLEEP_ACCEPTED, SLEEP_REFUSED, SLEEP_NOT_PERMITTED };
// How a try asks: always plain, thermal from the second request (the ladder's heat), thermal from the first (the guard).
enum { TRY_PLAIN, TRY_HEAT, TRY_THERMAL };
// how: the last request (SLEEP_*). failed: when the last failure that counts for L3 came.
typedef struct { double first, last, failed, bounced; int heat, how, pending, tries, fails, ready; } SleepTry;
void sleep_start(SleepTry *t, int heat, double now) { *t = (SleepTry){.first = now, .heat = heat}; }
// A plain try under way on a Mac that got hot: thermal from the next request.
void sleep_heat(SleepTry *t) { if (t->first != 0 && t->heat == TRY_PLAIN) t->heat = TRY_HEAT; }
static void sleep_fail(SleepTry *t, int counts, double now) {
  t->fails++;
  if (!counts) return;
  if (t->failed > 0 && now - t->failed <= SLEEP_FAIL_WINDOW) t->ready = 1;
  t->failed = now;
}
// Whether to ask now, and how (SLEEP_*). first = 0: no sleep is wanted.
int sleep_due(SleepTry *t, double now) {
  if (t->first == 0 || (t->last > 0 && now - t->last < SLEEP_VERIFY)) return SLEEP_NONE;
  if (t->pending) { t->pending = 0; sleep_fail(t, t->how == SLEEP_THERMAL, now); }  // accepted, and still awake
  t->how = t->heat == TRY_THERMAL || (t->heat == TRY_HEAT && t->tries) ? SLEEP_THERMAL : SLEEP_NORMAL;
  t->last = now; t->tries++;
  return t->how;
}
void sleep_returned(SleepTry *t, int result, double now) {
  if (result == SLEEP_ACCEPTED) { t->pending = 1; return; }
  if (result == SLEEP_NOT_PERMITTED) t->ready = 1;
  sleep_fail(t, t->how == SLEEP_THERMAL, now);
}
int sleep_l3_ready(const SleepTry *t) { return t->ready; }
int sleep_asking(const SleepTry *t) { return t->first != 0; }
// The Mac is going to sleep: the try is over. At wake, still closed at L2, the ladder starts a new one (lid_step).
void sleep_went(SleepTry *t) { *t = (SleepTry){0}; }
// The CPU was announced off and came back within SLEEP_BOUNCE s, or never went off. It may have slept: only bounces
// count from before it, never refusals.
void sleep_bounced(SleepTry *t, double now) {
  if (!sleep_asking(t)) return;
  t->ready = t->pending = 0; t->failed = t->bounced;
  sleep_fail(t, 1, now);
  t->bounced = now;
}

// The guard (S14): the lid closed, the Mac awake because of another app (others), no external display. It asks at
// the asking average for 60 s or at the battery's L1 limit; GUARD_ASK_S s later, unanswered, Low Power even if nobody
// shows the question; sleep at the sleep average or the battery's L2 limit, or
// on the answer "sleep"; L3 as the ladder's. "Keep" holds it until the lid opens, but the battery limits always count.
// A lid that cannot be read is not closed: the guard does not act.
enum { GUARD_NONE, GUARD_ASK, GUARD_LOW_POWER, GUARD_SLEEP, GUARD_SHUTDOWN, GUARD_COOLED };
enum { ANSWER_NONE, ANSWER_KEEP, ANSWER_SLEEP };
enum { GUARD_CLOSED_S = 30, GUARD_ASK_S = 20, GUARD_HOT_S = 60, GUARD_COOL_S = 60, BATT_RESTORE_MISSING_S = 300 };
static const char *const GUARD_STATE[] = {"idle", "asking", "low_power", "sleep", "shutdown"};
typedef struct {
  double now;
  int lid, others, external, enabled, answer, avg_ok, batt, batt_new, max_cooling, sleep_l3, sleep_asking;
  int normal, low_power;
  float avg, batt_c;
} GuardIn;
// acted: GUARD_* reached in this closing of the lid; held: the answer was "keep".
typedef struct {
  int acted, held;
  double closed_since, asking_since, hot_since, maxc_since, cool_since;
  const char *reason;
  BattPair b;
} Guard;
typedef struct { int action, low_power; const char *reason; double time, woke_at; unsigned episode; } GuardAct;
static int guard_asking(const Guard *g) {
  return !g->held && (g->acted == GUARD_ASK || (g->acted == GUARD_LOW_POWER && g->asking_since > 0));
}
int guard_step(Guard *g, const GuardIn *in, const LidLimits *l) {
  double now = in->now;
  if (!in->enabled || in->lid != LID_CLOSED || !in->others || in->external) {
    *g = (Guard){.held = in->lid != LID_OPEN && g->held};
    return GUARD_NONE;
  }
  if (in->batt_new) batt_push(&g->b, in->batt == BATT_OK, in->batt_c);
  double closed_s = lasting(&g->closed_since, 1, now);
  double hot_s = lasting(&g->hot_since, in->avg_ok && in->avg >= l->guard_ask_avg, now);
  double maxc_s = lasting(&g->maxc_since, in->max_cooling, now);
  if (closed_s < GUARD_CLOSED_S || (!g->acted && !in->avg_ok)) return GUARD_NONE;
  if (g->acted >= GUARD_SLEEP) {
    if (g->acted == GUARD_SLEEP && lasting(&g->cool_since, in->normal, now) >= GUARD_COOL_S) {
      *g = (Guard){.acted = in->low_power ? GUARD_LOW_POWER : GUARD_NONE, .held = g->held, .closed_since = g->closed_since};
      return GUARD_COOLED;
    }
    if (g->acted > GUARD_SLEEP || !in->sleep_asking || !in->sleep_l3) return GUARD_NONE;
    const char *r = lid_l3_reason(&g->b, l, g->held ? -1 : maxc_s);
    if (!r) return GUARD_NONE;
    g->acted = GUARD_SHUTDOWN; g->reason = r;
    return GUARD_SHUTDOWN;
  }
  int asked = guard_asking(g);
  if (asked && in->answer == ANSWER_KEEP) g->held = 1;
  const char *r = batt_over(&g->b, l->l2_batt) ? "battery" : g->held ? NULL : asked && in->answer == ANSWER_SLEEP ? "answer"
                  : in->avg_ok && in->avg >= l->guard_sleep_avg ? "average" : NULL;
  if (r) { g->acted = GUARD_SLEEP; g->asking_since = 0; g->reason = r; return GUARD_SLEEP; }
  int batt_hot = batt_over(&g->b, l->l1_batt);
  if (g->acted < GUARD_LOW_POWER && (g->acted == GUARD_ASK || g->held) &&
      (!g->held || batt_hot) && now - g->asking_since >= GUARD_ASK_S) {
    if (g->held) g->reason = "battery";
    g->acted = GUARD_LOW_POWER;
    return GUARD_LOW_POWER;
  }
  if (g->held) return GUARD_NONE;
  if (g->acted) return GUARD_NONE;
  r = batt_hot ? "battery" : hot_s >= GUARD_HOT_S ? "average" : NULL;
  if (!r) return GUARD_NONE;
  g->acted = GUARD_ASK; g->asking_since = now; g->reason = r;
  return GUARD_ASK;
}

// The record L3 leaves before /sbin/shutdown, for the notification after the next login: one text line of exactly
// L3_RECORD bytes, "shutdown <unix seconds> <reason>", padded with spaces, '\n' last, no NUL. The file is overwritten.
enum { L3_RECORD = 128 };
void l3_record(char out[L3_RECORD], long long when, const char *reason) {
  int n = snprintf(out, L3_RECORD, "shutdown %lld ", when);
  if (n < 0 || n >= L3_RECORD) n = 0;
  for (const char *p = reason; p && *p && n < L3_RECORD - 1; p++)
    out[n++] = (*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') ? *p : '_';
  memset(out + n, ' ', (size_t)(L3_RECORD - 1 - n));
  out[L3_RECORD - 1] = '\n';
}

// --- Settings and power mode ---------------------------------------------------------------------------------------
// Index 0 = charger, 1 = battery.
// A saved mode belongs to a call. A user choice belongs to macOS once confirmed.
// pending distinguishes a durable, unconfirmed command from a choice changed in System Settings while we were down.
// call_powermode: the mode the call holds on a source whose saved mode it keeps (0 or 1, -1 none), written before
// pmset is: after a restart quiet's Low Power is not taken for somebody's choice.
typedef struct {
  int profile[2], keep_awake, saved_powermode[2], user_powermode[2], pending[2], call_powermode[2];
  int lid_awake, lid_trip, lid_saved_ac, lid_guard, lid_guard_saved[2];
} Settings;
#ifdef DEV_PROBES
enum { KEEP_AWAKE_DEFAULT = 0 };  // the dev build: the heat rule off, not to confuse the owner's tests
#else
enum { KEEP_AWAKE_DEFAULT = 1 };
#endif
static const Settings SETTINGS_DEFAULT = {{P_MODERATE, P_MODERATE}, KEEP_AWAKE_DEFAULT, {-1, -1}, {-1, -1}, {0, 0},
                                         {-1, -1}, 0, 90, -1, 1, {-1, -1}};

static void settings_set(Settings *s, const char *key, const char *val, int legacy[2]) {
  int src = !strcmp(key, "profile_battery") || !strcmp(key, "saved_powermode_battery") || !strcmp(key, "user_powermode_battery") ||
            !strcmp(key, "pending_powermode_battery") || !strcmp(key, "call_powermode_battery") ||
            !strcmp(key, "lid_guard_saved_powermode_battery");
  int user = !strncmp(key, "user_", 5);
  if (!strcmp(key, "profile_ac") || !strcmp(key, "profile_battery")) {
    int p = profile_index(val);
    int old = !strcmp(val, "low-power") ? 1 : !strcmp(val, "high-power") ? 2 : 0;
    if (p >= 0 || old) { s->profile[src] = old ? P_APPLE : p; legacy[src] = old; }
  } else if (!strcmp(key, "keep_awake")) {
    if (!strcmp(val, "1") || !strcmp(val, "0")) s->keep_awake = val[0] == '1';
  } else if (!strcmp(key, "lid_awake")) {
    if (!strcmp(val, "1") || !strcmp(val, "0")) s->lid_awake = val[0] == '1';
  } else if (!strcmp(key, "lid_guard")) {
    if (!strcmp(val, "1") || !strcmp(val, "0")) s->lid_guard = val[0] == '1';
  } else if (!strcmp(key, "lid_trip")) {
    if (!strcmp(val, "80") || !strcmp(val, "85") || !strcmp(val, "90")) s->lid_trip = atoi(val);
  } else if (!strcmp(key, "lid_saved_powermode_ac")) {
    if (!strcmp(val, "-1") || !strcmp(val, "0") || !strcmp(val, "1") || !strcmp(val, "2")) s->lid_saved_ac = atoi(val);
  } else if (!strcmp(key, "lid_guard_saved_powermode_ac") || !strcmp(key, "lid_guard_saved_powermode_battery")) {
    if (!strcmp(val, "-1") || !strcmp(val, "0") || !strcmp(val, "1") || !strcmp(val, "2")) s->lid_guard_saved[src] = atoi(val);
  } else if (!strcmp(key, "pending_powermode_ac") || !strcmp(key, "pending_powermode_battery")) {
    if (!strcmp(val, "1") || !strcmp(val, "0")) s->pending[src] = val[0] == '1';
  } else if (!strcmp(key, "saved_powermode_ac") || !strcmp(key, "saved_powermode_battery") ||
             !strcmp(key, "user_powermode_ac") || !strcmp(key, "user_powermode_battery")) {
    int *mode = user ? &s->user_powermode[src] : &s->saved_powermode[src];
    if (!strcmp(val, "-1")) *mode = -1;
    else if (val[0] >= '0' && val[0] <= '2' && !val[1]) *mode = val[0] - '0';
  } else if (!strcmp(key, "call_powermode_ac") || !strcmp(key, "call_powermode_battery")) {
    if (!strcmp(val, "-1")) s->call_powermode[src] = -1;
    else if ((val[0] == '0' || val[0] == '1') && !val[1]) s->call_powermode[src] = val[0] - '0';
  }
}
// Settings file: key=value lines. Whatever is missing or invalid stays at the default.
int settings_parse(const char *text, Settings *out) {
  int legacy[2] = {0, 0};
  *out = SETTINGS_DEFAULT;
  out->pending[0] = out->pending[1] = -1;  // older files had no confirmation flag
  while (*text) {
    const char *end = strchr(text, '\n');
    size_t n = end ? (size_t)(end - text) : strlen(text);
    char line[64], *eq;
    if (n < sizeof line) {
      memcpy(line, text, n); line[n] = 0;
      if ((eq = strchr(line, '='))) { *eq = 0; settings_set(out, line, eq + 1, legacy); }
    }
    text += n + (end ? 1 : 0);
  }
  for (int i = 0; i < 2; i++) {
    if (out->pending[i] < 0) out->pending[i] = out->user_powermode[i] >= 0;
    if (legacy[i]) {
      if (out->user_powermode[i] < 0) out->user_powermode[i] = legacy[i];
      out->saved_powermode[i] = out->call_powermode[i] = -1;
    }
  }
  return legacy[0] || legacy[1];
}
int settings_format(char *buf, size_t n, const Settings *s) {
  int w = snprintf(buf, n, "profile_ac=%s\nprofile_battery=%s\nkeep_awake=%d\nsaved_powermode_ac=%d\n"
                   "saved_powermode_battery=%d\nuser_powermode_ac=%d\nuser_powermode_battery=%d\n"
                   "pending_powermode_ac=%d\npending_powermode_battery=%d\ncall_powermode_ac=%d\ncall_powermode_battery=%d\n"
                   "lid_awake=%d\nlid_trip=%d\nlid_saved_powermode_ac=%d\nlid_guard=%d\n"
                   "lid_guard_saved_powermode_ac=%d\nlid_guard_saved_powermode_battery=%d\n",
                   PROFILE_ID[s->profile[0]], PROFILE_ID[s->profile[1]], s->keep_awake, s->saved_powermode[0],
                   s->saved_powermode[1], s->user_powermode[0], s->user_powermode[1], s->pending[0],
                   s->pending[1], s->call_powermode[0], s->call_powermode[1], s->lid_awake, s->lid_trip, s->lid_saved_ac,
                   s->lid_guard, s->lid_guard_saved[0], s->lid_guard_saved[1]);
  return w < 0 || (size_t)w >= n ? -1 : w;
}

// The mode a call holds on source i (decided on 8 Dec 2026): a call never raises performance. High Power becomes
// Automatic, Automatic stays and Low Power stays Low Power, whether it is the mode found before the call (saved, or
// what macOS has when nothing is saved) or the user's choice; and whatever Low Power macOS has now (cur), whoever set
// it, stays: even a stale saved mode after a restart never raises it. low: quiet's Low Power step is on (quiet_low_due).
// cur: the mode macOS has now, -1 if not known. call_stale: the call before ended here with its own Low Power still in
// macOS, its restore not written yet: that Low Power is not the user's, the saved mode decides until a read shows it gone
// or the new call chooses Low Power itself (its own write of Automatic timing out leaves it in place).
static int call_stale[2];
static int call_mode(const Settings *set, int i, int cur, int low) {
  int before = set->saved_powermode[i] >= 0 ? set->saved_powermode[i] : cur;
  int leftover = call_stale[i] && set->saved_powermode[i] >= 0;
  return low || (cur == 1 && !leftover) || before == 1 || set->user_powermode[i] == 1;
}
// A mode a call may have left in macOS on source i: Automatic, or the one it recorded (call_powermode).
static int call_left(const Settings *set, int i, int cur) { return cur == 0 || (cur >= 0 && cur == set->call_powermode[i]); }

// Only a call may change the mode temporarily. A confirmed choice on its own never triggers a write.
static int desired_mode(const Settings *set, int i, int call, int cur, int low) {
  if (call) return call_mode(set, i, cur, low);
  if (set->pending[i] || set->saved_powermode[i] >= 0) {
    if (set->user_powermode[i] >= 0) return set->user_powermode[i];
    return set->saved_powermode[i];
  }
  return -1;
}

// From the output of "pmset -g custom" the energy mode of charger [0] and battery [1], in powermode's numbers (0
// Automatic, 1 Low Power, 2 High Power): -1 if the section or the line is missing. A missing line does not mean 0: it is
// not known, and a mode that is not known is not touched. top[]: the highest mode that source takes, which says the key
// pmset writes it with. macOS has powermode (0, 1, 2) only on the Macs with High Power: 2. The others have only
// lowpowermode (0 Automatic, 1 Low Power: the same numbers), as a 16" M1 Pro on macOS 27.2 (9 Dec 2026): 1. With
// neither, -1. A section with any powermode line is a Mac with High Power, whatever the line's value and wherever the
// other line is: powermode wins, and a value it cannot read leaves the mode unknown (-1, top 2), never lowpowermode's.
// The last line with a value read wins, as %d reads it. (pmset -g cap cannot say this instead: it lists only the
// power source in use.)
void parse_powermode(const char *text, int mode[2], int top[2]) {
  int sec = -1, low[2] = {-1, -1}, any[2] = {0, 0};
  mode[0] = mode[1] = -1;
  while (*text) {
    const char *end = strchr(text, '\n');
    size_t n = end ? (size_t)(end - text) : strlen(text);
    char line[128], key[32]; int v, at = 0;
    if (n < sizeof line) {
      memcpy(line, text, n); line[n] = 0;
      if (line[0] != ' ' && line[0] != '\t') {
        sec = !strcmp(line, "AC Power:") ? 0 : !strcmp(line, "Battery Power:") ? 1 : -1;
      } else if (sec >= 0 && sscanf(line, " %31s%n", key, &at) == 1) {
        int value = sscanf(line + at, "%d", &v) == 1;
        if (!strcmp(key, "powermode")) { any[sec] = 1; if (value && v >= 0 && v <= 2) mode[sec] = v; }
        else if (!strcmp(key, "lowpowermode") && value && (v == 0 || v == 1)) low[sec] = v;
      }
    }
    text += n + (end ? 1 : 0);
  }
  for (int i = 0; i < 2; i++) {
    top[i] = any[i] ? 2 : low[i] >= 0 ? 1 : -1;
    if (!any[i]) mode[i] = low[i];
  }
}

// The mode to plan on a source from the kind its last read found (top): a 2 where there is only lowpowermode is
// Automatic, the nearest mode, never the one macOS has. Decided on 9 Dec 2026: the settings keep the 2, so a later read
// that finds powermode there (a Mac whose pmset left the line out once) plans High Power again; writes and their checks
// use this value. A top not known (0, or -1) leaves the mode as it is: nothing is written before a read.
static int fit_mode(int mode, int top) { return mode == 2 && top == 1 ? 0 : mode; }
// desired_mode, fitted to the source's kind.
static int planned_mode(const Settings *set, int i, int call, int cur, int low, int top) {
  return fit_mode(desired_mode(set, i, call, cur, low), top);
}

// --- Socket commands -----------------------------------------------------------------------------------------------
// One ASCII line per connection, at most REQ_MAX bytes including the newline. Anything that is not exactly an
// expected command is refused: whoever writes here can be any process on the Mac.
enum { REQ_MAX = 256 };
enum { CMD_PROFILE, CMD_MANUAL, CMD_AUTO, CMD_KEEP_AWAKE, CMD_PROCS, CMD_QUIET, CMD_ENERGY, CMD_PURGE_POWER,
       CMD_LID_AWAKE, CMD_LID_TRIP, CMD_LID_GUARD, CMD_LID_GUARD_ANSWER, CMD_LID_GUARD_DISPLAY
#ifdef DEV_PROBES
       , CMD_DEV
#endif
};
enum { TOK_MAX = 4, LID_LEASE_MIN = 30, LID_LEASE_MAX = 180 };
enum { LID_OFF, LID_ENABLE, LID_RENEW };
// source: 0 charger, 1 battery, 2 both ("energy-mode all"), the lid lease operation, or the dev command (DEV_*).
typedef struct { int kind, source, profile, percent, seconds, on, mode; } Command;

// From the bytes received so far: 1 = complete line, *n long without the newline; 0 = more needed; -1 = refuse
// (*err says why): too long, or more bytes after the newline.
int request_scan(const char *buf, size_t len, size_t *n, const char **err) {
  const char *nl = memchr(buf, '\n', len);
  if (!nl) { *err = "too long"; return len >= REQ_MAX ? -1 : 0; }
  if (nl + 1 != buf + len) { *err = "malformed"; return -1; }
  *n = (size_t)(nl - buf);
  return 1;
}

// Unsigned decimal integer, no leading zeros, between 0 and max.
static int parse_uint(const char *s, int max, int *out) {
  long v = 0;
  if (!*s || (s[0] == '0' && s[1])) return -1;
  for (int i = 0; s[i]; i++) {
    if (s[i] < '0' || s[i] > '9' || i >= 6) return -1;
    v = v * 10 + (s[i] - '0');
  }
  if (v > max) return -1;
  *out = (int)v;
  return 0;
}

#ifdef DEV_PROBES
// The dev build's commands (PROTOCOL.md, "The dev build"): "dev lid ac N|off", "dev sleep [emergency]", and the switches
// below, with on = their second word. 0 if fine.
enum { DEV_LID, DEV_SLEEP, DEV_THRESHOLDS, DEV_REFUSED, DEV_L3 };
static int dev_parse(char **t, int n, Command *c) {
  static const char *const two[][3] = {{"thresholds", "normal", "test"}, {"sleep-refused", "off", "on"}, {"l3", "log", "real"}};
  if (n == 3 && !strcmp(t[0], "lid") && !strcmp(t[1], "ac")) {
    c->source = DEV_LID;
    return strcmp(t[2], "off") && (parse_uint(t[2], 86400, &c->seconds) || !c->seconds);
  }
  if (n >= 1 && n <= 2 && !strcmp(t[0], "sleep")) { c->source = DEV_SLEEP; c->on = n == 2; return n == 2 && strcmp(t[1], "emergency"); }
  for (int i = 0; n == 2 && i < 3; i++)
    if (!strcmp(t[0], two[i][0]) && (!strcmp(t[1], two[i][1]) || !strcmp(t[1], two[i][2]))) {
      c->source = DEV_THRESHOLDS + i; c->on = !strcmp(t[1], two[i][2]);
      return 0;
    }
  return -1;
}
#endif

// The line (without newline) into a command. NULL if fine, otherwise the reason for refusing. Words separated by a
// single space, no spaces at the start or end, printable ASCII only.
const char *parse_command(const char *line, size_t len, Command *c) {
  char buf[REQ_MAX], *tok[TOK_MAX];
  int n = 0;
  if (len >= REQ_MAX) return "too long";
  for (size_t i = 0; i < len; i++) if ((unsigned char)line[i] < 0x20 || (unsigned char)line[i] > 0x7e) return "malformed";
  memcpy(buf, line, len); buf[len] = 0;
  tok[n++] = buf;
  for (char *p = buf; *p; p++)
    if (*p == ' ') {
      if (n == TOK_MAX) return "malformed";
      *p = 0; tok[n++] = p + 1;
    }
  for (int i = 0; i < n; i++) if (!*tok[i]) return "malformed";
  memset(c, 0, sizeof *c);
  if (!strcmp(tok[0], "profile")) {
    if (n != 3) return "malformed";
    if (strcmp(tok[1], "ac") && strcmp(tok[1], "battery")) return "unknown power source";
    if ((c->profile = profile_index(tok[2])) < 0) return "unknown profile";
    c->kind = CMD_PROFILE; c->source = tok[1][0] == 'b';
  } else if (!strcmp(tok[0], "manual")) {
    if (n != 3) return "malformed";
    if (parse_uint(tok[1], 100, &c->percent) || parse_uint(tok[2], 86400, &c->seconds)) return "bad value";
    c->kind = CMD_MANUAL;
  } else if (!strcmp(tok[0], "keep-awake")) {
    if (n != 2) return "malformed";
    if (strcmp(tok[1], "on") && strcmp(tok[1], "off")) return "bad value";
    c->kind = CMD_KEEP_AWAKE; c->on = tok[1][1] == 'n';
  } else if (!strcmp(tok[0], "energy-mode")) {  // pmset's own numbers: 0 automatic, 1 low power, 2 high power
    if (n != 3) return "malformed";
    if (strcmp(tok[1], "ac") && strcmp(tok[1], "battery") && strcmp(tok[1], "all")) return "unknown power source";
    if (parse_uint(tok[2], 2, &c->mode)) return "bad value";
    c->kind = CMD_ENERGY; c->source = tok[1][0] == 'b' ? 1 : tok[1][1] == 'l' ? 2 : 0;
  } else if (!strcmp(tok[0], "quiet")) {  // seconds = 0: "quiet off"
    if (n != 2) return "malformed";
    if (strcmp(tok[1], "off") && (parse_uint(tok[1], QUIET_MAX, &c->seconds) || c->seconds < QUIET_MIN)) return "bad value";
    c->kind = CMD_QUIET;
  } else if (!strcmp(tok[0], "lid-awake")) {
    c->kind = CMD_LID_AWAKE;
    if (n == 2 && !strcmp(tok[1], "off")) return NULL;
    if (n < 3) return "malformed";
    if (!strcmp(tok[1], "ac")) c->source = LID_ENABLE;
    else if (!strcmp(tok[1], "renew")) c->source = LID_RENEW;
    else return "bad value";
    if (parse_uint(tok[2], LID_LEASE_MAX, &c->seconds) || c->seconds < LID_LEASE_MIN) return "bad value";
    if (n == 4) {
      if (parse_uint(tok[3], 1, &c->on)) return "bad value";
      c->on++;  // 0 omitted, 1 no external display, 2 external display
    }
  } else if (!strcmp(tok[0], "lid-trip")) {
    if (n != 2) return "malformed";
    if (parse_uint(tok[1], 90, &c->mode) || (c->mode != 80 && c->mode != 85 && c->mode != 90)) return "bad value";
    c->kind = CMD_LID_TRIP;
  } else if (!strcmp(tok[0], "lid-guard")) {
    if (n != 2) return "malformed";
    if (strcmp(tok[1], "on") && strcmp(tok[1], "off")) return "bad value";
    c->kind = CMD_LID_GUARD; c->on = tok[1][1] == 'n';
  } else if (!strcmp(tok[0], "lid-guard-answer")) {
    if (n != 2) return "malformed";
    if (strcmp(tok[1], "keep") && strcmp(tok[1], "sleep")) return "bad value";
    c->kind = CMD_LID_GUARD_ANSWER; c->mode = tok[1][0] == 'k' ? ANSWER_KEEP : ANSWER_SLEEP;
  } else if (!strcmp(tok[0], "lid-guard-display")) {
    if (n != 3) return "malformed";
    if (parse_uint(tok[1], LID_LEASE_MAX, &c->seconds) || c->seconds < LID_LEASE_MIN ||
        parse_uint(tok[2], 1, &c->on)) return "bad value";
    c->kind = CMD_LID_GUARD_DISPLAY;
  } else if (!strcmp(tok[0], "purge-power-history")) {
    if (n != 1) return "malformed";
    c->kind = CMD_PURGE_POWER;
  } else if (!strcmp(tok[0], "auto") || !strcmp(tok[0], "procs")) {
    if (n != 1) return "malformed";
    c->kind = tok[0][0] == 'a' ? CMD_AUTO : CMD_PROCS;
#ifdef DEV_PROBES
  } else if (!strcmp(tok[0], "dev")) {
    if (dev_parse(tok + 1, n - 1, c)) return "bad value";
    c->kind = CMD_DEV;
#endif
  } else return "unknown command";
  return NULL;
}

// A valid command that must be refused right now: the reason, or NULL. Manual is not turned on while the chip is in
// emergency (≥105 °C twice, not yet under 100): it would end at the first cycle, with the maximum. Nor on a Mac with
// no fans.
const char *command_refusal(const Command *c, const State *s, int fans) {
  if (c->kind != CMD_MANUAL) return NULL;
  return fans == 0 ? "no fans" : s->emergency ? "max-cooling" : NULL;
}

// Who may change something: root, or Fan Monitor (see "Command socket" in the daemon part). That a process
// is Fan Monitor is remembered for PEER_TTL seconds, because asking reads its program from disk. Only the yes
// answers are kept, by pid and pid version: the pair names one program in one process, and an exec changes it.
enum { PEER_SLOTS = 8, PEER_TTL = 300 };
typedef struct { unsigned pid, version; double until; } PeerSlot;  // until = 0: free slot
typedef struct { PeerSlot e[PEER_SLOTS]; int next; } PeerCache;
int peer_cached(const PeerCache *c, unsigned pid, unsigned version, double now) {
  for (int i = 0; i < PEER_SLOTS; i++)
    if (c->e[i].until > now && c->e[i].pid == pid && c->e[i].version == version) return 1;
  return 0;
}
void peer_remember(PeerCache *c, unsigned pid, unsigned version, double now) {
  c->e[c->next] = (PeerSlot){pid, version, now + PEER_TTL};
  c->next = (c->next + 1) % PEER_SLOTS;
}
// The answer to "challenge <nonce>" is "response <nonce>", byte for byte.
enum { NONCE_LEN = 16 };
int response_ok(const char *line, size_t len, const char *nonce) {
  return len == 9 + NONCE_LEN && !memcmp(line, "response ", 9) && !memcmp(line + 9, nonce, NONCE_LEN);
}
// Result of the nonblocking one-byte read immediately after checking the peer token.
static int response_finished(long count, int error) {
  return count == 0 || (count < 0 && (error == EAGAIN || error == EWOULDBLOCK));
}
// The file that names one more program to accept (install.sh --trust-app) counts only if nobody but root can have
// written it: a regular file of root's, not writable by group or others, that fits in max bytes.
int requirement_file_ok(int regular, unsigned uid, unsigned mode, long long size, long long max) {
  return regular && uid == 0 && !(mode & 022) && size > 0 && size < max;
}

// 1 if it is time for a cycle: at expiry (next), or earlier if a command asks for it (kick), but never less than 1 s
// after the previous cycle (last). Every cycle counts as a reading: a burst of commands must not be able to make a single
// spike into the "two readings at 105 °C", nor close the restart in a few milliseconds.
int cycle_due(double now, double next, double last, int kick) { return now >= next || (kick && now - last >= 1); }

// --- Ring history files ----------------------------------------------------------------------------------------------
// Fixed size, written in place one record at a time (PROTOCOL.md). Fields are packed by hand, byte by byte in
// little endian: the format does not depend on how the compiler aligns structs.
enum { RING_HEADER = 32, TEMP_REC = 48, FANS_REC = 48, EVENT_REC = 16, PROCS_REC = 400, PROCS_TOP = 8, PROCS_NAME = 32 };
static uint8_t *put_u16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); return p + 2; }
static uint8_t *put_u32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); return p + 4; }
static uint8_t *put_f32(uint8_t *p, float f) { uint32_t v; memcpy(&v, &f, 4); return put_u32(p, v); }
static uint8_t *put_f64(uint8_t *p, double d) {
  uint64_t v; memcpy(&v, &d, 8);
  for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
  return p + 8;
}
static uint32_t get_u32(const uint8_t *p) { return p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static double get_f64(const uint8_t *p) {
  uint64_t v = 0; double d;
  for (int i = 0; i < 8; i++) v |= (uint64_t)p[i] << (8 * i);
  memcpy(&d, &v, 8);
  return d;
}

void ring_header_pack(uint8_t h[RING_HEADER], const char *magic, uint32_t rec, uint32_t cap, uint32_t next, uint32_t count) {
  memset(h, 0, RING_HEADER);
  memcpy(h, magic, 4);
  put_u32(put_u32(put_u32(put_u32(put_u32(h + 4, 1), rec), cap), next), count);
}
// 0 if the header belongs to this ring and is consistent; otherwise the file must be rebuilt. Until the ring is full
// the next record goes right after the last one (next = count): readers take the first count records as the history,
// and with any other next the new ones would land where nobody looks.
int ring_header_parse(const uint8_t h[RING_HEADER], const char *magic, uint32_t rec, uint32_t cap, uint32_t *next,
                      uint32_t *count) {
  if (memcmp(h, magic, 4) || get_u32(h + 4) != 1 || get_u32(h + 8) != rec || get_u32(h + 12) != cap) return -1;
  *next = get_u32(h + 16); *count = get_u32(h + 20);
  return *next < cap && (*count == cap || *count == *next) ? 0 : -1;
}

enum { POWER_REC = 32, POWER_CAP = 10080, POWER_MISSING = 255,
       POWER_MINUTE = 60, POWER_CLOCK_STEP = 3, POWER_SAMPLES = POWER_MINUTE / BATT_EVERY };
enum { POWER_IN, POWER_LOAD, POWER_BATT, POWER_FIELDS };
typedef struct { float watts[POWER_FIELDS], rating; uint8_t percent, plugged; } PowerReading;
typedef struct { double end; double sum[POWER_FIELDS]; unsigned count[POWER_FIELDS], samples; PowerReading last; } PowerMinute;

// On a source change, use the readings from the new source so the W values describe the recorded plug state.
static PowerReading power_values(float in, float load, float batt, float rating, int percent, int plugged) {
  if (plugged == 0) in = 0;
  if (plugged == 1 && isnan(in) && isfinite(load) && isfinite(batt)) in = load + batt;
  else if (isnan(load) && isfinite(in) && isfinite(batt)) load = in - batt;
  else if (isnan(batt) && isfinite(in) && isfinite(load)) batt = in - load;
  return (PowerReading){{in, load, batt}, rating, percent >= 0 && percent <= 100 ? (uint8_t)percent : POWER_MISSING,
                        plugged == 0 || plugged == 1 ? (uint8_t)plugged : POWER_MISSING};
}

static void power_pack(uint8_t raw[POWER_REC], double end, const PowerReading *v) {
  memset(raw, 0, POWER_REC);
  put_f64(raw, end);
  for (int i = 0; i < POWER_FIELDS; i++) put_f32(raw + 8 + 4 * i, v->watts[i]);
  put_f32(raw + 20, v->rating);
  raw[24] = v->percent;
  raw[25] = v->plugged;
}

// Complete only the preceding minute. Skipped minutes receive no records, and a sleep resets the accumulator.
static int power_step(PowerMinute *m, double now, PowerReading v, uint8_t raw[POWER_REC]) {
  if (!isfinite(now) || now <= 0) return 0;
  double end = (floor(now / POWER_MINUTE) + 1) * POWER_MINUTE;
  int ready = m->samples && end == m->end + POWER_MINUTE;
  if (ready) {
    for (int i = 0; i < POWER_FIELDS; i++)
      m->last.watts[i] = m->count[i] ? (float)(m->sum[i] / m->count[i]) : NAN;
    power_pack(raw, m->end, &m->last);
  }
  if (end != m->end || v.plugged != m->last.plugged) *m = (PowerMinute){.end = end};
  m->last = v;
  if (m->samples < POWER_SAMPLES) {
    m->samples++;
    for (int i = 0; i < POWER_FIELDS; i++) if (isfinite(v.watts[i])) { m->sum[i] += v.watts[i]; m->count[i]++; }
  }
  return ready;
}

// A sample or a record of temps-*.ring. flags: bit 0 manual, 1 emergency, 2 Mac kept awake, 3 silent sensors,
// 4 DarkWake (Power Nap). level_max: the highest level of the interval (level is the last one).
// As a one-cycle sample: rmin = rmax = reading; reading, average and rpm < 0 = not available.
enum { TEMP_DARK = 16 };
typedef struct { double time; float avg, rmin, rmax, rpm[FAN_MAX_COUNT], target; uint8_t level, profile, flags, level_max; } TempRec;
void temp_pack(uint8_t out[TEMP_REC], const TempRec *r) {
  memset(out, 0, TEMP_REC);
  uint8_t *p = put_f32(put_f32(put_f32(put_f64(out, r->time), r->avg), r->rmin), r->rmax);
  p = put_f32(put_f32(put_f32(p, r->rpm[0]), r->rpm[1]), r->target);
  p[0] = r->level; p[1] = r->profile; p[2] = r->flags; p[3] = r->level_max;
}
// A record of fans-*.ring, written next to the one of temps-*.ring (same time) on Macs with more than two fans: the
// rpm of every fan, which the temps record has no room for. The first two are the same as there.
void fans_pack(uint8_t out[FANS_REC], const TempRec *r) {
  uint8_t *p = put_f64(out, r->time);
  for (int i = 0; i < FAN_MAX_COUNT; i++) p = put_f32(p, r->rpm[i]);
}

void event_pack(uint8_t out[EVENT_REC], double time, uint32_t seq, int type, int arg) {
  put_u16(put_u16(put_u32(put_f64(out, time), seq), (uint16_t)type), (uint16_t)arg);
}
void event_unpack(const uint8_t in[EVENT_REC], double *time, uint32_t *seq, int *type) {
  *time = get_f64(in); *seq = get_u32(in + 8); *type = in[12] | (in[13] << 8);
}

// The highest number among the n records of events.ring in recs (0 if none are valid), with the type and time of
// that event: after a restart the numbering continues from there. A never-written record has time zero.
uint32_t events_last(const uint8_t *recs, uint32_t n, int *type, double *time) {
  uint32_t best = 0;
  for (uint32_t i = 0; i < n; i++) {
    double t; uint32_t seq; int ty;
    event_unpack(recs + (size_t)i * EVENT_REC, &t, &seq, &ty);
    if (!(t > 0) || ty >= NEVENTS || seq <= best) continue;
    best = seq; *type = ty; *time = t;
  }
  return best;
}

typedef struct { char name[PROCS_NAME]; float watts, cpu, memory_mb; uint16_t count; } ProcsEntry;
typedef struct { double time; float other_watts, total_watts; ProcsEntry top[PROCS_TOP]; } ProcsRec;
void procs_pack(uint8_t out[PROCS_REC], const ProcsRec *r) {
  memset(out, 0, PROCS_REC);
  uint8_t *p = put_f32(put_f32(put_f64(out, r->time), r->other_watts), r->total_watts);
  for (int i = 0; i < PROCS_TOP; i++) {
    const ProcsEntry *e = &r->top[i];
    memcpy(p, e->name, PROCS_NAME); p[PROCS_NAME - 1] = 0;
    p = put_u16(put_f32(put_f32(put_f32(p + PROCS_NAME, e->watts), e->cpu), e->memory_mb), e->count) + 2;
  }
}

// Collects the cycle samples and makes a record every span seconds (5 s and 1 minute): average of the average, minimum
// and maximum of the readings, average of the rpm; target, level and profile are the last ones; flags are OR-ed and
// level_max is the highest level.
typedef struct {
  double since, avg, rpm[FAN_MAX_COUNT];
  int n, navg, nread, nrpm[FAN_MAX_COUNT];
  float rmin, rmax;
  TempRec last;
  uint8_t flags, level_max;
} TempAcc;
void temp_acc_reset(TempAcc *a, double now) { memset(a, 0, sizeof *a); a->since = now; }
void temp_acc_add(TempAcc *a, const TempRec *x) {
  a->n++; a->last = *x; a->flags |= x->flags;
  if (x->level > a->level_max) a->level_max = x->level;
  if (x->avg >= 0) { a->avg += x->avg; a->navg++; }
  if (x->rmin >= 0) {
    if (!a->nread || x->rmin < a->rmin) a->rmin = x->rmin;
    if (!a->nread || x->rmax > a->rmax) a->rmax = x->rmax;
    a->nread++;
  }
  for (int i = 0; i < FAN_MAX_COUNT; i++) if (x->rpm[i] >= 0) { a->rpm[i] += x->rpm[i]; a->nrpm[i]++; }
}
// 1 if the interval is over (half a second of tolerance on the loop step) and there is a record to write in *out.
int temp_acc_close(TempAcc *a, double now, double span, double wall, TempRec *out) {
  if (now - a->since < span - 0.5) return 0;
  int n = a->n;
  if (n) {
    *out = a->last; out->time = wall; out->flags = a->flags; out->level_max = a->level_max;
    out->avg = a->navg ? (float)(a->avg / a->navg) : 0;
    out->rmin = a->nread ? a->rmin : 0; out->rmax = a->nread ? a->rmax : 0;
    for (int i = 0; i < FAN_MAX_COUNT; i++) out->rpm[i] = a->nrpm[i] ? (float)(a->rpm[i] / a->nrpm[i]) : 0;
  }
  temp_acc_reset(a, now);
  return n > 0;
}

// --- Processes ---------------------------------------------------------------------------------------------------
// A process at one sampling. start, energy_nj, cpu_ns and memory come from proc_pid_rusage; watts and cpu (%) are
// computed over the interval since the previous sampling.
typedef struct {
  int pid; unsigned uid;
  uint64_t start, energy_nj, cpu_ns, memory;
  char name[33];
  const char *hint;  // "" or a known description (java_hint)
  float watts, cpu;
  uint8_t counted;   // already counted among the pids of its name in this minute
} Proc;

// Power and CPU of cur over an interval of dt seconds. prev = the same pid at the previous sampling (NULL if it was not
// there), prev_abs = the time of that sampling in start's unit. A pid reused by another process is recognised by a
// different start; a process born inside the interval counts in full; for an older one never seen before it is not
// known how much it used in this interval: zero.
void proc_rate(Proc *cur, const Proc *prev, uint64_t prev_abs, double dt) {
  uint64_t e0 = 0, c0 = 0;
  cur->watts = cur->cpu = 0;
  if (dt <= 0) return;
  if (prev && prev->start == cur->start) { e0 = prev->energy_nj; c0 = prev->cpu_ns; }
  else if (cur->start < prev_abs) return;
  if (cur->energy_nj > e0) cur->watts = (float)((double)(cur->energy_nj - e0) / 1e9 / dt);
  if (cur->cpu_ns > c0) cur->cpu = (float)((double)(cur->cpu_ns - c0) / 1e9 / dt * 100);
}

// v is sorted by pid.
const Proc *proc_find(const Proc *v, int n, int pid) {
  int lo = 0, hi = n - 1;
  while (lo <= hi) {
    int mid = (lo + hi) / 2;
    if (v[mid].pid == pid) return &v[mid];
    if (v[mid].pid < pid) lo = mid + 1; else hi = mid - 1;
  }
  return NULL;
}

// The indices of the k processes that use the most, from the largest. Returns how many it put.
int top_procs(const Proc *v, int n, int *idx, int k) {
  int m = 0;
  for (int i = 0; i < n; i++) {
    int j = m;
    while (j > 0 && v[idx[j - 1]].watts < v[i].watts) j--;
    if (j >= k) continue;
    if (m < k) m++;
    for (int x = m - 1; x > j; x--) idx[x] = idx[x - 1];
    idx[j] = i;
  }
  return m;
}

// --- The responsible process ---------------------------------------------------------------------------------------
// Who made the heat: the name using the most CPU while the curve is up, all its processes together (a build is a
// swarm of short-lived compilers, and the Gradle and Kotlin daemons are both "java": the name is what lasts), if
// that is at least BUSY_CPU percent of a core. It is looked for when the curve climbs and, while nobody is named, at
// every sampling. pid and start identify the process for the app.
// BUSY_CPU is a core and a half, from a week of the owner's history: the busiest name of an idle minute reaches it
// 2 times in 100, at the top level it is over it 86 times in 100 (the rest are minutes a build only partly filled).
// A single thread stuck at 100 % must not qualify: it never ends, and the fans would wait for it for ever (that week
// one such process ran for over an hour).
// As long as the name stays at work (STAY_CPU: a build has lighter phases) the fans hold (DOWN_HOLD); when it is not,
// they start coming down (DOWN_FAST): at once if no process has its name any more, after IDLE_SAMPLES samplings in
// a row under STAY_CPU if one is still there (a pause between two tasks is not the end). If it gets busy again before
// the fans are back with Apple, they hold again. A name seen at work for fewer than BUSY_MIN samplings was a burst,
// not the cause: when it stops there is nobody to name (DOWN_SLOW).
// STAY_CPU is under BUSY_CPU for those lighter phases, and over one core: a thread left spinning at 100 % when the
// work is over would hold the fans for as long as it runs. At 80 it did: on 7 Dec 2026 a Gradle daemon with one
// such thread held the maximum for minutes on a chip at 54 °C. With the rest of its process that thread reads 100
// to 105 %: 120 is clear of it, and still 30 under BUSY_CPU.
enum { BUSY_CPU = 150, STAY_CPU = 120, PICK_CPU = 5, IDLE_SAMPLES = 2, BUSY_MIN = 3 };
enum { RESP_NONE, RESP_BUSY, RESP_IDLE, RESP_ENDED };
typedef struct { int state, pid, idle, seen; uint64_t start; char name[33]; const char *hint; float cpu; } Resp;

// CPU of all the processes called name; *top = the one using the most (-1 if there is none).
static float name_cpu(const Proc *v, int n, const char *name, int *top) {
  float sum = 0;
  *top = -1;
  for (int i = 0; i < n; i++) {
    if (strcmp(v[i].name, name)) continue;
    sum += v[i].cpu;
    if (*top < 0 || v[i].cpu > v[*top].cpu) *top = i;
  }
  return sum;
}
static void resp_point(Resp *r, const Proc *p) {
  r->pid = p->pid; r->start = p->start; r->hint = p->hint;
  snprintf(r->name, sizeof r->name, "%s", p->name);
}
// Who is responsible now: 1 if a name is busy enough to be it. If none is, the one from before stays while it is
// still at work; otherwise there is nobody to name (RESP_NONE). Only processes over PICK_CPU are tried as names, so
// the cost stays a few passes over the list.
int resp_pick(Resp *r, const Proc *v, int n) {
  int best = -1; float best_cpu = 0;
  for (int i = 0; i < n; i++) {
    if (v[i].cpu < PICK_CPU) continue;
    int top; float cpu = name_cpu(v, n, v[i].name, &top);
    if (cpu > best_cpu) { best_cpu = cpu; best = top; }
  }
  if (best < 0 || best_cpu < BUSY_CPU) {
    if (r->state != RESP_BUSY) r->state = RESP_NONE;
    return 0;
  }
  if (r->state == RESP_NONE || strcmp(r->name, v[best].name)) r->seen = 0;
  if (r->seen == 0) r->seen = 1;
  resp_point(r, &v[best]);
  r->state = RESP_BUSY; r->idle = 0; r->cpu = best_cpu;
  return 1;
}
// After every sampling (v sorted by pid): is the responsible still at work?
void resp_sample(Resp *r, const Proc *v, int n) {
  if (r->state == RESP_NONE) return;
  int top; float cpu = name_cpu(v, n, r->name, &top);
  const Proc *p = proc_find(v, n, r->pid);
  r->cpu = cpu;
  if (top >= 0 && !(p && p->start == r->start)) resp_point(r, &v[top]);  // it is gone: another with its name stands in
  if (cpu >= BUSY_CPU || (r->state == RESP_BUSY && cpu >= STAY_CPU)) {
    r->state = RESP_BUSY; r->idle = 0;
    if (r->seen < BUSY_MIN) r->seen++;
    return;
  }
  if (r->state != RESP_BUSY) { if (top < 0) r->state = RESP_ENDED; return; }
  if (top >= 0 && ++r->idle < IDLE_SAMPLES) return;
  r->state = r->seen < BUSY_MIN ? RESP_NONE : top < 0 ? RESP_ENDED : RESP_IDLE;
}
// How the fans come down with this responsible (DOWN_*). In DarkWake nobody is named: the Mac goes back to sleep
// without notice, and a process must not hold the fans in a bag.
int resp_mode(const Resp *r, int dark) {
  return dark || r->state == RESP_NONE ? DOWN_SLOW : r->state == RESP_BUSY ? DOWN_HOLD : DOWN_FAST;
}

// From the sysctl KERN_PROCARGS2 buffer (argc, executable path, padding, arguments, environment) of a java process:
// what is running, if it is one of the known classes. It looks only at the arguments, not the environment.
const char *java_hint(const char *b, size_t len) {
  int argc;
  if (len < sizeof argc) return "";
  memcpy(&argc, b, sizeof argc);
  size_t i = sizeof argc;
  while (i < len && b[i]) i++;
  while (i < len && !b[i]) i++;
  for (int a = 0; a < argc && i < len; a++) {
    size_t n = strnlen(b + i, len - i);
    if (n == len - i) break;  // argument cut off by the buffer
    if (a > 0 && memmem(b + i, n, "KotlinCompileDaemon", 19)) return "Kotlin daemon";
    if (a > 0 && memmem(b + i, n, "GradleDaemon", 12)) return "Gradle daemon";
    i += n + 1;
  }
  return "";
}

// Claude Code, installed with its installer, runs from ~/.local/share/claude/versions/<version>, so the process
// is just called "2.1.334". If path is that file, name becomes "Claude Code 2.1.334"; otherwise it stays as it is.
void claude_name(char name[33], const char *path) {
  static const char dir[] = "/.local/share/claude/versions/";
  const char *v = strstr(path, dir);
  if (!v || strcmp(v + sizeof dir - 1, name)) return;
  char out[33];
  snprintf(out, sizeof out, "Claude Code %s", name);
  memcpy(name, out, sizeof out);
}

// Name for procs-1m.ring: the process name plus " (description)" if there is one, in printable ASCII, at most 31 characters.
void proc_label(char out[PROCS_NAME], const char *name, const char *hint) {
  snprintf(out, PROCS_NAME, hint && *hint ? "%s (%s)" : "%s", name, hint);
  for (char *p = out; *p; p++) if ((unsigned char)*p < 0x20 || (unsigned char)*p > 0x7e) *p = '?';
}

// The minute of procs-1m.ring: energy, CPU and memory per name (short-lived processes with the same name are summed).
enum { NAMES_MAX = 1024 };  // on this Mac ~600 different names running
typedef struct { char name[PROCS_NAME]; double joules, cpu_s, mem_s; int count; } NameAcc;
typedef struct { NameAcc e[NAMES_MAX]; int n; double total_j, seconds; } MinuteAcc;

// One process over an interval of dt seconds. first = this pid has not been counted yet in the minute. Beyond
// NAMES_MAX different names the consumption goes only into the total, that is into "other".
void minute_add(MinuteAcc *m, const char *label, double watts, double cpu, double memory, double dt, int first) {
  int i = 0;
  m->total_j += watts * dt;
  while (i < m->n && strcmp(m->e[i].name, label)) i++;
  if (i == m->n) {
    if (m->n == NAMES_MAX) return;
    memset(&m->e[i], 0, sizeof m->e[i]);
    snprintf(m->e[i].name, PROCS_NAME, "%s", label);
    m->n++;
  }
  m->e[i].joules += watts * dt; m->e[i].cpu_s += cpu * dt; m->e[i].mem_s += memory * dt;
  if (first) m->e[i].count++;
}
// Closes the minute: the PROCS_TOP names that used the most, on average over the minute, and the rest in other_watts.
void minute_close(MinuteAcc *m, double wall, ProcsRec *out) {
  double sec = m->seconds > 0 ? m->seconds : 1, top_j = 0;
  memset(out, 0, sizeof *out);
  out->time = wall; out->total_watts = (float)(m->total_j / sec);
  for (int k = 0; k < PROCS_TOP; k++) {
    int best = -1;
    for (int i = 0; i < m->n; i++)
      if (m->e[i].count >= 0 && m->e[i].joules > 0 && (best < 0 || m->e[i].joules > m->e[best].joules)) best = i;
    if (best < 0) break;
    NameAcc *e = &m->e[best];
    memcpy(out->top[k].name, e->name, PROCS_NAME);
    out->top[k].watts = (float)(e->joules / sec); out->top[k].cpu = (float)(e->cpu_s / sec);
    out->top[k].memory_mb = (float)(e->mem_s / sec / 1048576);
    out->top[k].count = (uint16_t)(e->count > 65535 ? 65535 : e->count);
    top_j += e->joules;
    e->count = -1;  // already taken
  }
  out->other_watts = (float)((m->total_j > top_j ? m->total_j - top_j : 0) / sec);
  memset(m, 0, sizeof *m);
}

// --- JSON --------------------------------------------------------------------------------------------------------
#define ADD(...) do { int w_ = snprintf(buf + len, n - len, __VA_ARGS__); \
                      if (w_ < 0 || (size_t)w_ >= n - len) return -1; len += (size_t)w_; } while (0)

// Length of the valid UTF-8 sequence starting at s (1-4), 0 if it is not one.
static int utf8_len(const unsigned char *s) {
  int n = s[0] < 0x80 ? 1 : s[0] >= 0xc2 && s[0] <= 0xdf ? 2 : s[0] >= 0xe0 && s[0] <= 0xef ? 3 : s[0] >= 0xf0 && s[0] <= 0xf4 ? 4 : 0;
  for (int i = 1; i < n; i++) if ((s[i] & 0xc0) != 0x80) return 0;
  if ((s[0] == 0xe0 && s[1] < 0xa0) || (s[0] == 0xed && s[1] > 0x9f) || (s[0] == 0xf0 && s[1] < 0x90) || (s[0] == 0xf4 && s[1] > 0x8f)) return 0;
  return n;
}
// s in quotes as a JSON string. Process names and paths are chosen by whoever launches them: control characters
// are written as \u00XX and bytes that are not valid UTF-8 as '?', so the line stays one line and stays readable.
int json_string(char *buf, size_t n, const char *str) {
  size_t len = 0;
  const unsigned char *s = (const unsigned char *)str;
  ADD("\"");
  while (*s) {
    int u = utf8_len(s);
    if (*s == '"' || *s == '\\') ADD("\\%c", *s);
    else if (*s < 0x20 || *s == 0x7f) ADD("\\u%04x", *s);
    else if (u == 0) ADD("?");
    else if (u > 1) ADD("%.*s", u, (const char *)s);
    else ADD("%c", *s);
    s += u > 1 ? u : 1;
  }
  ADD("\"");
  return (int)len;
}

// Reply to the "procs" command: one line of JSON. paths[i] = executable path of v[i] ("" if unknown).
int procs_json(char *buf, size_t n, double updated, double interval, double total, const Proc *const *v,
               const char *const *paths, int count) {
  size_t len = 0;
  ADD("{\"updated\":%.1f,\"interval\":%.1f,\"total_watts\":%.2f,\"processes\":[", updated, interval, total);
  for (int i = 0; i < count; i++) {
    int w;
    ADD("%s{\"pid\":%d,\"uid\":%u,\"name\":", i ? "," : "", v[i]->pid, v[i]->uid);
    if ((w = json_string(buf + len, n - len, v[i]->name)) < 0) return -1;
    len += (size_t)w;
    ADD(",\"path\":");
    if ((w = json_string(buf + len, n - len, paths[i])) < 0) return -1;
    len += (size_t)w;
    ADD(",\"hint\":\"%s\",\"watts\":%.2f,\"cpu\":%.1f,\"memory\":%llu}", v[i]->hint ? v[i]->hint : "",
        v[i]->watts, v[i]->cpu, (unsigned long long)v[i]->memory);
  }
  ADD("]}\n");
  return (int)len;
}

// State for the Fan Monitor app, as JSON on one line, version 2 (reader: app/Sources/FanMonitor/FancurveStatus.swift).
// state: "running", "asleep", "stopped"; act: what is applied (ACT_*); t < 0: failed reading; manual_rpm: rpm
// requested in manual on fan 0; limits: each fan's minimum and maximum (fan_limits), for the levels in rpm of each fan
// (status_level; NULL: the curve's rpm as they are). reason says who is in charge: "curve", "manual", "apple" (profile
// without a curve),
// "sensors" (maximum because of silent sensors), "emergency" (maximum because of temperature: the name stays the one from
// version 1), "quiet" (quiet for a call: fans to Apple instead of the curve or manual); energy: powermode read
// for charger and battery (-1 not read), energy_error: "" if all is well; ev_seq = 0: no event yet.
// Who has the fans while fancurve does not drive the ones its profile, manual mode or max cooling hand it ("fans_by",
// 10 Dec 2026), from what the daemon decided, never guessed: BY_LIMITS, with Ftst a fan never had plausible limits and
// every fan stays with Apple (unfit), or (with or without Ftst) no fan ever had any, so none is driven; BY_MACOS, macOS does not give them up and they stay with it until take.until
// (yielded); BY_MAX_HELD, Ftst cannot be cleared and the fans are held in manual at their maximum (ftst_stuck);
// BY_NOBODY, the same with a fan that cannot be held there, which nobody drives (unheld). BY_NONE: fancurve drives
// them, or is not asked to (the Apple profile, level 0, quiet): the key is absent, as in the daemons before it. On a
// Mac without Ftst a fan without plausible limits stays with Apple alone while others are driven: its own no_limits
// says so, not this.
enum { BY_NONE, BY_LIMITS, BY_MACOS, BY_MAX_HELD, BY_NOBODY, NBY };
static const char *const FANS_BY[NBY] = {"", "limits", "macos", "max_held", "nobody"};
typedef struct {
  const State *s; const char *state; int act; float t; const char *sensor; double now, wall; int pid;
  int nfans; const int *by_apple, *error;
  float manual_rpm;
  int on_battery, profile; const Settings *set;
  int energy[2]; const char *energy_error;
  const Manual *man;
  const Quiet *quiet;
  int awake, dark;  // dark: DarkWake (Power Nap), manual suspended and the Apple profile on the moderate curve
  unsigned ev_seq; int ev_type; double ev_time;
  const Resp *resp;      // the responsible process (NULL = none)
  int battery_low;       // the setting would keep the Mac awake, but the battery is at AWAKE_BATTERY percent or less
  int energy_yield[2];   // call released this source after an external change
  const int *pending;    // latest target awaiting verification, -1 if none
  int energy_top[2];     // what the last read found: 2 High Power, 1 none (lowpowermode only), anything else not known
  const int *not_turning;  // per fan, held by us and not turning (stall_step); NULL: none
  const float (*limits)[2];  // per fan, minimum and maximum; NULL: none known
  int fans_by;           // BY_*: who has the fans while fancurve does not drive the ones it would
  double fans_by_until;  // BY_MACOS: Unix time the pause ends (take.until); 0: not known
  unsigned nobody;       // BY_NOBODY: the fans nobody drives, one bit each (unheld)
  int batt; float batt_c;  // the battery's temperature (BATT_*): published only when BATT_OK
  const Lid *lid_awake;
  const Guard *lid_guard;
  const GuardAct *lid_guard_act;
  double lid_guard_asked;
  const char *lid_blocked, *shutdown_reason;
  double lid_trip_time, lid_slept_time, lid_woke_time;
  int lid_slept_heat;
  long long shutdown_time;
  int lid_shown, lid, causes_sleep, sleep_disabled;  // lid_shown: the Mac has a lid; the others 1, 0 or -1 not readable
} Status;

// What level asks of fan f in the state: the curve's rpm on that fan's limits (level_rpm), as apply writes it. NAN for
// a fan without plausible limits: fan_clamp never read any, so fancurve does not drive it (the status says null).
// limits NULL: the curve's rpm as they are.
static float status_level(const Status *st, const Curve *c, int f, int level) {
  if (!st->limits) return c->rpm[level];
  float mn = st->limits[f][0], mx = st->limits[f][1];
  return fan_limits_plausible(mn, mx) ? level_rpm(c, level, mn, mx) : NAN;
}
// Fan 0's, for rpm, target_rpm and down_to_rpm: the curve's rpm when fancurve does not drive fan 0, as before rpm_fans.
static float status_fan0(const Status *st, const Curve *c, int level) {
  float v = status_level(st, c, 0, level);
  return isnan(v) ? c->rpm[level] : v;
}

static const char *json_tri(int v) { return v < 0 ? "null" : v ? "true" : "false"; }
// Returns the length, -1 if buf is too small. write_status gives it 4 KB: the longest status, ten fans not turning, in
// error and driven by nobody, with five-digit levels (rpm_fans), a responsible process whose name is all escapes, the
// battery, lid state, guard and shutdown record, is tested below. A fan with no_limits is shorter: null levels. On a Mac without fans (nfans = 0) no curve is in charge: "curve"
// null, "reason" "apple", "fans" empty.
int status_json(char *buf, size_t n, const Status *st) {
  const State *s = st->s;
  int regime = (st->lid_awake && st->lid_awake->regime) || (st->lid_guard && st->lid_guard->acted);
  const Curve *c = st->nfans ? running_curve(lid_profile(st->profile, regime), st->dark, s->land) : NULL;
  size_t len = 0;
  char key[5] = "";
  for (int i = 0; st->t >= 0 && st->sensor && i < 4 && st->sensor[i]; i++) {  // SMC key: only letters and digits in the JSON
    char ch = st->sensor[i];
    key[i] = (ch >= '0' && ch <= '9') || ((ch | 32) >= 'a' && (ch | 32) <= 'z') ? ch : '?';
    key[i + 1] = 0;
  }
  // level: the applied one (LEVEL_MAX = safety maximum). With an Apple profile there is no curve: level 0; in
  // quiet too, and curve_level says where the curve would be.
  int max = st->act == ACT_MAX, warm = warming(s), level = c ? s->level : 0;
  int hush = quiet_rules(st->quiet->active, st->dark || regime, st->act, c != NULL, st->man->active);
  int waiting = c && !warm && !hush && s->low_since > 0 && (st->act == ACT_CURVE || st->act == ACT_APPLE);
  // the curve's rpm are fan 0's: what the daemon writes to it (rpm_fans has every fan's)
  float rpm = max ? -1 : st->act == ACT_MANUAL ? st->manual_rpm : st->act == ACT_CURVE && c ? status_fan0(st, c, level) : 0;
  ADD("{\"version\":2,\"pid\":%d,\"updated\":%.1f,\"state\":\"%s\",\"warming\":%s,\"warm_readings\":%d,",
      st->pid, st->wall, st->state, warm ? "true" : "false", s->warm);
  if (warm) ADD("\"average\":null,"); else ADD("\"average\":%.1f,", s->avg);
  if (st->t < 0) ADD("\"reading\":null,"); else ADD("\"reading\":%.1f,", st->t);
  ADD("\"sensor\":\"%s\",\"failed_readings\":%d,\"level\":%d,\"curve_level\":%d,\"target_rpm\":%.0f,\"reason\":\"%s\",",
      key, s->fails, max ? LEVEL_MAX : hush ? 0 : level, level, rpm,
      max ? (s->fails >= MAX_FAILS ? "sensors" : !s->emergency && regime ? "lid" : "emergency") : st->act == ACT_MANUAL ? "manual" : hush ? "quiet" : c ? "curve" : "apple");
  if (waiting) {  // one level at a time: the next one down, and the wait that applies to it now
    int hold = down_wait(s);
    double left = hold - (st->now - down_since(s));
    ADD("\"down_in\":%.0f,\"down_to_rpm\":%.0f,\"down_hold\":%d,", left > 0 ? left : 0, status_fan0(st, c, s->level - 1), hold);
  } else ADD("\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,");
  if (c) {
    // rpm: fan 0's levels, as the apps before rpm_fans read them (down_to_rpm and target_rpm are fan 0's too);
    // rpm_fans: every fan's, in the order of "fans", null for a fan fancurve does not drive
    ADD("\"curve\":{\"thresholds\":[");
    for (int i = 0; i < NLEVELS - 1; i++) ADD("%s%.0f", i ? "," : "", c->thresh[i]);
    ADD("],\"rpm\":[");
    for (int i = 0; i < NLEVELS; i++) ADD("%s%.0f", i ? "," : "", status_fan0(st, c, i));
    ADD("],\"rpm_fans\":[");
    for (int f = 0; f < st->nfans; f++) {
      if (isnan(status_level(st, c, f, 1))) { ADD("%snull", f ? "," : ""); continue; }
      ADD("%s[", f ? "," : "");
      for (int i = 0; i < NLEVELS; i++) ADD("%s%.0f", i ? "," : "", status_level(st, c, f, i));
      ADD("]");
    }
    ADD("],\"hysteresis\":%d,\"hold\":%d,\"hold_far\":%d,\"emergency_on\":%.0f,\"emergency_off\":%.0f,"
        "\"step\":%d,\"step_slow\":%d,\"hold_last\":%d,\"busy_cpu\":%d},", HYST, HOLD, HOLD_FAR, EMERG_ON, EMERG_OFF, STEP, STEP_SLOW,
        HOLD_LAST, BUSY_CPU);
  } else ADD("\"curve\":null,");
  // by_nobody, not_turning and no_limits only when true: absent is false, as in the daemons before them. no_limits (10 Dec
  // 2026): the fan never had plausible limits (fan_limits_plausible), so fancurve does not drive it; with Ftst, no fan at
  // all. by_nobody (10 Dec 2026): with "fans_by" "nobody", a fan that is not held at its maximum (unheld)
  int by = st->nfans && st->fans_by > BY_NONE && st->fans_by < NBY ? st->fans_by : BY_NONE;
  ADD("\"fans\":[");
  for (int f = 0; f < st->nfans; f++)
    ADD("%s{\"by_apple\":%s,\"error\":%s%s%s%s}", f ? "," : "", st->by_apple[f] ? "true" : "false", st->error[f] ? "true" : "false",
        by == BY_NOBODY && f < 32 && (st->nobody >> f & 1) ? ",\"by_nobody\":true" : "",
        st->limits && f < FAN_MAX_COUNT && !fan_limits_plausible(st->limits[f][0], st->limits[f][1]) ? ",\"no_limits\":true" : "",
        st->not_turning && st->not_turning[f] ? ",\"not_turning\":true" : "");
  ADD("],");
  if (by) ADD("\"fans_by\":\"%s\",", FANS_BY[by]);
  if (by == BY_MACOS && st->fans_by_until >= 1 && st->fans_by_until < 1e11) ADD("\"fans_by_until\":%.1f,", st->fans_by_until);
  ADD("\"power_source\":\"%s\",\"profile\":\"%s\",\"profile_ac\":\"%s\",\"profile_battery\":\"%s\",",
      st->on_battery ? "battery" : "ac", PROFILE_ID[st->profile], PROFILE_ID[st->set->profile[0]],
      PROFILE_ID[st->set->profile[1]]);
  ADD("\"energy_mode\":{\"ac\":%d,\"battery\":%d,\"error\":", st->energy[0], st->energy[1]);
  if (st->energy_error && *st->energy_error) {
    int w = json_string(buf + len, n - len, st->energy_error);
    if (w < 0) return -1;
    len += (size_t)w;
  } else ADD("null");
  // Whether each source has High Power (powermode) or not (only lowpowermode): the modes the app offers there.
  ADD("},\"energy_high_power\":{");
  for (int i = 0; i < 2; i++)
    ADD("%s\"%s\":%s", i ? "," : "", i ? "battery" : "ac",
        st->energy_top[i] == 2 ? "true" : st->energy_top[i] == 1 ? "false" : "null");
  ADD("},\"manual\":{\"active\":%s,\"percent\":%d,\"until\":", st->man->active ? "true" : "false",
      st->man->active ? st->man->percent : 0);
  if (st->man->active && st->man->until > 0) ADD("%.1f", st->man->until_wall); else ADD("null");
  ADD("},\"keep_awake\":{\"enabled\":%s,\"active\":%s},\"dark\":%s,", st->set->keep_awake ? "true" : "false",
      st->awake ? "true" : "false", st->dark ? "true" : "false");
  // low_power_since: quiet's Low Power step, while the call holds the source in use
  if (st->quiet->active) ADD("\"quiet\":{\"active\":true,\"until\":%.1f,\"low_power_since\":", st->quiet->until_wall);
  else ADD("\"quiet\":{\"active\":false,\"until\":null,\"low_power_since\":");
  if (st->quiet->active && st->quiet->low && !st->energy_yield[st->on_battery ? 1 : 0]) ADD("%.1f},", st->quiet->low_wall);
  else ADD("null},");
  // Who the fans are waiting for on the way down: only while the curve itself drives them above Apple.
  if (c && !warm && !max && st->act == ACT_CURVE && level > 0) {
    int mode = resp_mode(st->resp ? st->resp : &(Resp){0}, st->dark);
    // as down_mode, on the responsible of this cycle
    if (s->land) mode = DOWN_SLOW;
    else if (mode == DOWN_HOLD && s->cool) mode = DOWN_COOL;
    ADD("\"descent\":{\"reason\":\"%s\",\"process\":", mode == DOWN_HOLD ? "process_busy" : mode == DOWN_FAST ? "process_done"
                                                         : mode == DOWN_COOL ? "chip_cool" : "no_process");
    if (mode == DOWN_SLOW) ADD("null},");
    else {
      int w;
      ADD("{\"pid\":%d,\"name\":", st->resp->pid);
      if ((w = json_string(buf + len, n - len, st->resp->name)) < 0) return -1;
      len += (size_t)w;
      ADD(",\"hint\":\"%s\",\"cpu\":%.0f}},", st->resp->hint ? st->resp->hint : "", st->resp->cpu);
    }
  } else ADD("\"descent\":null,");
  ADD("\"energy_override\":{");
  for (int i = 0; i < 2; i++) {
    ADD("%s\"%s\":", i ? "," : "", i ? "battery" : "ac");
    if (st->energy[i] >= 0 && st->quiet->active && !regime && i == st->on_battery) {
      // A 2 on a source without High Power is shown as the Automatic it is planned as (fit_mode)
      int user = fit_mode(st->set->user_powermode[i], st->energy_top[i]), saved = fit_mode(st->set->saved_powermode[i], st->energy_top[i]);
      int released = st->energy_yield[i];
      int after = released ? st->energy[i] : user >= 0 ? user : saved >= 0 ? saved : st->energy[i];
      ADD("{\"by\":\"quiet\",\"after\":%d,\"released\":%s", after, released ? "true" : "false");
      if (user >= 0) ADD(",\"choice\":%d", user);
      if (!released) ADD(",\"mode\":%d", call_mode(st->set, i, st->energy[i], st->quiet->low));
      ADD("}");
    } else ADD("null");
  }
  ADD("},\"keep_awake_blocked\":%s,", st->battery_low ? "\"battery_low\"" : "null");
  if (st->pending) {
    ADD("\"energy_mode_pending\":{");
    for (int i = 0; i < 2; i++) {
      ADD("%s\"%s\":", i ? "," : "", i ? "battery" : "ac");
      if (st->pending[i] < 0) ADD("null"); else ADD("%d", st->pending[i]);
    }
    ADD("},");
  }
  if (st->batt == BATT_OK) ADD("\"battery_temp\":%.1f,", st->batt_c);
  if (st->lid_shown)
    ADD("\"lid\":{\"closed\":%s,\"causes_sleep\":%s,\"sleep_disabled\":%s},", json_tri(st->lid), json_tri(st->causes_sleep),
        json_tri(st->sleep_disabled));
  if (st->lid_awake) {
    const Lid *lid = st->lid_awake;
    ADD("\"lid_awake\":{\"enabled\":%s,\"armed\":%s,\"regime\":%s,\"level\":%d,\"latched\":%s,\"threshold\":%d,\"trip\":",
        json_tri(st->set->lid_awake), json_tri(lid->armed), json_tri(lid->regime), lid->level, json_tri(lid->latched), st->set->lid_trip);
    if (lid->reason) ADD("{\"reason\":\"%s\",\"time\":%.1f}", lid->reason, st->lid_trip_time);
    else ADD("null");
    if (st->lid_slept_time > 0) ADD(",\"slept_at\":%.1f,\"woke_at\":%.1f,\"slept_for_heat\":%s", st->lid_slept_time,
                                     st->lid_woke_time, json_tri(st->lid_slept_heat));
    if (st->lid_blocked) ADD(",\"blocked\":\"%s\"},", st->lid_blocked);
    else ADD(",\"blocked\":null},");
  }
  if (st->lid_guard) {
    const Guard *g = st->lid_guard;
    const GuardAct *a = st->lid_guard_act;
    ADD("\"lid_guard\":{\"enabled\":%s,\"state\":\"%s\",\"asking_since\":",
        json_tri(st->set->lid_guard), GUARD_STATE[g->acted]);
    if (guard_asking(g)) ADD("%.1f", st->lid_guard_asked);
    else ADD("null");
    ADD(",\"held\":%s,\"sleep_disabled\":%s,\"acted\":", json_tri(g->held), json_tri(st->sleep_disabled == 1));
    if (a && a->action) {
      ADD("{\"action\":\"%s\",\"reason\":\"%s\",\"low_power\":%s,\"time\":%.1f,\"woke_at\":",
          GUARD_STATE[a->action], a->reason, json_tri(a->low_power), a->time);
      if (a->woke_at > 0) ADD("%.1f}", a->woke_at);
      else ADD("null}");
    } else ADD("null");
    ADD("},");
  }
  if (st->shutdown_time > 0) ADD("\"last_shutdown\":{\"time\":%lld,\"reason\":\"%s\"},", st->shutdown_time, st->shutdown_reason);
  char version[48];
  if (json_string(version, sizeof version, FANCURVE_VERSION) < 0) return -1;
  ADD("\"service\":{\"version\":%s,\"build\":%d},", version, (int)(FANCURVE_BUILD));
  ADD("\"event\":{\"seq\":%u,\"type\":\"%s\",\"time\":%.1f}}\n", st->ev_seq,
      st->ev_seq && st->ev_type >= 0 && st->ev_type < NEVENTS ? EVENT_ID[st->ev_type] : "", st->ev_seq ? st->ev_time : 0);
  return (int)len;
}
#undef ADD

#ifdef TEST
#include <assert.h>

static int run(State *s, float t, int n, double *now) {  // n readings 5 s apart at the same temperature
  int l = 0;
  for (int i = 0; i < n; i++) { *now += 5; l = step(s, t, *now); }
  return l;
}
static int warm_up(State *s, float t, double *now) {  // the WARM readings, 1 s apart, of a restart
  int l = 0;
  for (int i = 0; i < WARM; i++) { *now += 1; l = step(s, t, *now); }
  return l;
}
// A change of profile to curve to, with the fans at the level of the curve in use (s->c) that asks rpm of the reference
// fan (0: the curve does not drive them, -1: maximum), on the curves' own rpm (use_curve with no limits).
static void change(State *s, const Curve *to, float rpm, int land) {
  int from = 0;
  while (rpm != 0 && from < NLEVELS - 1 && s->c->rpm[from] != rpm) from++;
  assert(s->c->rpm[from] == rpm);
  use_curve(s, to, s->c, from, NULL, land);
}

// The first step out of Apple's control takes two readings in a row (FIRST_READS); everything else reacts as before.
static void test_first_step(void) {
  const Curve *m = &MODERATE, *a = &AGGRESSIVE;
  State s; double now = 0;
  // 7 Dec 2026, 11:23:37, aggressive: a reading of 86.1 °C takes the average from 52.2 to 63.5 °C, over the first
  // threshold (62); the next one, 57.7 °C, takes it back under. That started the fans for 106 s: now it does not
  start(&s, a, now); warm_up(&s, 52.2f, &now); s.climbed = 0;
  assert(step(&s, 86.1f, now += 5) == 0 && s.avg > 63.4f && s.avg < 63.6f && !s.climbed);
  assert(step(&s, 57.7f, now += 5) == 0 && s.avg < 62 && FIRST_READS == 2);
  // a spike, a cool reading, a spike: never two in a row
  assert(step(&s, 80, now += 5) == 0 && s.avg >= 62 && step(&s, 40, now += 5) == 0 && s.avg < 62);
  assert(step(&s, 80, now += 5) == 0 && s.avg >= 62 && !s.climbed);
  // two readings in a row with the average over the threshold: the fans start on the second, and the caller looks
  // for who is responsible
  start(&s, a, now); warm_up(&s, 55, &now); s.climbed = 0;
  assert(step(&s, 80, now += 5) == 0 && s.avg >= 62 && step(&s, 66, now += 5) == 1 && s.climbed);
  // a big jump: the second reading goes straight to the level it asks for (68.3 °C asked for 3500 rpm, 77.2 for 4300)
  start(&s, a, now); warm_up(&s, 55, &now);
  assert(step(&s, 95, now += 5) == 0 && s.avg >= 68 && step(&s, 95, now += 5) == 3);
  // from the first level up nothing waits: one reading, as always
  assert(step(&s, 104, now += 5) == 5);
  start(&s, a, now); warm_up(&s, 63, &now);
  assert(s.level == 1 && step(&s, 90, now += 5) == 2);
  // a failed reading between the two does not start the count over (when in doubt, louder)
  start(&s, a, now); warm_up(&s, 55, &now);
  assert(step(&s, 80, now += 5) == 0 && step(&s, -1, now += 5) == 0 && step(&s, 70, now += 5) == 1);
  // in DarkWake nothing waits: that is where macOS leaves the fans still
  start(&s, m, now); warm_up(&s, 66, &now); s.dark = 1;
  assert(s.level == 0 && step(&s, 80, now += 5) == 1);
  // the restart takes the level from its own average, a change of profile from the current one: at once, as before
  start(&s, m, now);
  assert(warm_up(&s, 85, &now) == 3);
  start(&s, m, now); warm_up(&s, 65, &now);
  assert(s.level == 0);
  change(&s, a, 0, 0);
  assert(s.level == 1);
  // Max cooling and silent sensors do not wait for the average at all
  start(&s, m, now); warm_up(&s, 50, &now);
  assert(step(&s, 106, now += 5) == 0 && step(&s, 106, now += 5) == LEVEL_MAX && s.level == 0);
  start(&s, m, now); warm_up(&s, 50, &now);
  assert(step(&s, -1, now += 5) == 0 && step(&s, -1, now += 5) == 0 && step(&s, -1, now += 5) == LEVEL_MAX);
}

static void test_profiles(void) {
  const Curve *m = &MODERATE, *a = &AGGRESSIVE;
  assert(profile_index("low-power") == -1 && profile_index("apple") == 1 && profile_index("high-power") == -1);
  assert(profile_index("moderate") == 3 && profile_index("aggressive") == 4 && profile_index("Apple") == -1);
  assert(!profile_curve(P_APPLE));
  assert(profile_curve(P_MODERATE) == m && profile_curve(P_AGGRESSIVE) == a && tracking_curve(P_APPLE) == m);
  // aggressive: lower thresholds and higher rpm at every level; same hysteresis
  float rpm[] = {0, 2800, 3500, 4300, 5000, -1}, at[] = {61, 62, 68, 74, 80, 86};
  for (int l = 0; l < NLEVELS; l++) assert(a->rpm[l] == rpm[l] && next_level(a, 0, at[l]) == l);
  assert(next_level(a, 2, 66) == 2 && next_level(a, 2, 63.9f) == 1);
  // the aggressive average follows quickly: a 5 s sample weighs 1/3 instead of 1/6
  assert(fabsf(smooth(a, 60, 90, 5) - 70) < 0.01f && fabsf(smooth(m, 60, 90, 5) - 65) < 0.01f);
  assert(fabsf(smooth(a, 60, 90, 10) - (90 - 30 * 4.0f / 9)) < 0.01f);  // two missed samples: (2/3)^2 stays
  // at a steady 75 °C: moderate goes to 3200 when the average gets there, aggressive to 4300 and gets there sooner
  State s, g; double now = 1000, gnow = 1000;
  start(&s, m, now); start(&g, a, gnow);
  warm_up(&s, 50, &now); warm_up(&g, 50, &gnow);
  int sn = 0, gn = 0;
  while (sn < 100 && run(&s, 76, 1, &now) < 2) sn++;
  while (gn < 100 && run(&g, 76, 1, &gnow) < 3) gn++;
  assert(gn < sn && sn < 100 && g.c->rpm[g.level] == 4300 && s.c->rpm[s.level] == 3200);
  // profile change while hot, to a curve that asks for more: its level comes from the average at once
  start(&s, m, now); warm_up(&s, 70, &now);
  assert(s.level == 1);
  change(&s, a, 2500, 0); assert(s.level == 2 && s.low_since == 0);
  // ...and to one that asks for less. It used to be the same: use_curve(&s, m) gave level 1 here, and on 7 Dec 2026
  // a change from aggressive to moderate took the fans from 5000 rpm to automatic in one step. Now they start from
  // the new curve's level at or just below the speed they have (3500 rpm: moderate's 3200), never a louder one, and
  // come down from there
  change(&s, m, 3500, 0); assert(s.level == 2 && s.low_since == 0 && !s.land);
  run(&s, 50, 3, &now); assert(s.level == 2 && s.low_since > 0);  // waiting to step down: a change resets the wait
  change(&s, a, 3200, 0); assert(s.low_since == 0 && level_for(a, s.avg) == 0 && s.level == 1);
  change(&s, m, 0, 0); assert(s.level == level_for(m, s.avg));  // a curve that was not driving the fans: as before
  // every speed of aggressive on moderate, and back: the maximum stays the maximum, and a speed under the new
  // curve's lowest starts at its lowest
  { static const int to_m[NLEVELS] = {0, 1, 2, 3, 4, 5}, to_a[NLEVELS] = {0, 1, 1, 2, 3, 5};
    for (int l = 1; l < NLEVELS; l++) {
      s.avg = 40; change(&s, a, 0, 0); change(&s, m, a->rpm[l], 0); assert(s.level == to_m[l]);
      s.avg = 40; change(&s, m, 0, 0); change(&s, a, m->rpm[l], 0); assert(s.level == to_a[l]);
    } }
  // that case: aggressive at 5000 rpm, the chip back at 58 °C, and the profile changed to moderate, which wants
  // automatic there. From moderate's level at or below 5000 rpm (4800), one level at a time by the usual waits:
  // nobody to name here, so 1 minute, then one every 30 s, and 90 s at the lowest speed. With land it is the
  // Apple profile that brings the fans down: one level every 20 s, the lowest speed too
  for (int land = 0; land < 2; land++) {
    start(&s, a, now); warm_up(&s, 82, &now);
    assert(s.level == 4 && a->rpm[s.level] == 5000);
    s.avg = 58;
    change(&s, m, 5000, land);
    assert(m->rpm[s.level] == 4800 && s.c == m && s.land == land && s.climbed && level_for(m, s.avg) == 0);
    double t0 = now, when[NLEVELS] = {0}; int prev = s.level;
    for (int n = 0; n < 100 && s.level > 0; n++) {
      step(&s, 58, now += 5);
      assert(s.level == prev || s.level == prev - 1);
      if (s.level != prev) when[s.level] = now;
      prev = s.level;
    }
    int first = land ? STEP : HOLD_FAR, next = land ? STEP : STEP_SLOW, last = land ? STEP : HOLD_LAST;
    assert(when[3] - t0 == 5 + first && when[2] - when[3] == next && when[1] - when[2] == next);
    assert(s.level == 0 && when[0] - when[1] == last && !s.land);
  }
  // The Apple profile has no curve: it used to be Apple at once. The user chose macOS, so the way down only avoids
  // that drop: on moderate's speeds, one level every 20 s down to automatic, whatever the temperature (nothing in
  // that profile asks for a level) and with no wait at the lowest speed. At 85 °C, from 4000 rpm
  Manual man = {0}; int ended = EV_NONE;
  start(&s, m, now); warm_up(&s, 85, &now);
  assert(s.level == 3 && !running_curve(P_APPLE, 0, s.land));
  change(&s, m, 0, 1); assert(!s.land && s.level == 3);  // the curve was not driving the fans: nothing to bring down
  change(&s, m, 4000, 1);
  assert(s.land && s.level == 3 && running_curve(P_APPLE, 0, s.land) == m && running_curve(P_AGGRESSIVE, 0, 1) == a);
  assert(decide(&man, &s, 1, 0, 0, now, &ended) == ACT_CURVE);
  { double t0 = now;
    while (now - t0 < STEP) assert(step(&s, 85, now += 5) == 3);
    assert(step(&s, 85, now += 5) == 2 && run(&s, 85, 3, &now) == 2 && step(&s, 85, now += 5) == 1 && down_wait(&s) == STEP);
    assert(run(&s, 85, 3, &now) == 1 && s.land && step(&s, 85, now += 5) == 0 && !s.land); }
  // then the fans are Apple's; the level is again only what moderate would do, for Power Nap and for the app
  assert(!running_curve(P_APPLE, 0, s.land) && decide(&man, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  // (it used to say 3 at the first reading: leaving level 0 now takes two readings in a row, FIRST_READS)
  assert(step(&s, 85, now += 5) == 0 && step(&s, 85, now += 5) == 3 && !s.land);
  assert(decide(&man, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  // a process still at work does not hold that way down (it did, 3 minutes a level, in the first version of it):
  // 20 s a level all the same. With a curve profile chosen halfway the temperature counts again (85 °C is
  // moderate's 4000 rpm: up at once; on a cool chip, down from where they are)
  change(&s, m, 4000, 1); s.mode = DOWN_HOLD;
  { double t0 = now;
    while (now - t0 < STEP) assert(step(&s, 85, now += 5) == 3 && down_mode(&s) == DOWN_SLOW && down_wait(&s) == STEP);
    assert(step(&s, 85, now += 5) == 2 && s.land); }
  change(&s, m, 3200, 0);
  assert(!s.land && s.level == 3);
  change(&s, m, 4000, 1); s.avg = 60; change(&s, m, 4000, 0);
  assert(!s.land && s.level == 3 && s.low_since == 0 && step(&s, 60, now += 5) == 3 && s.low_since == now);
  // from aggressive the average moves to moderate, and the speed to moderate's level at or below it (2800: 2500)
  start(&s, a, now); warm_up(&s, 64, &now);
  assert(s.level == 1);
  change(&s, m, 2800, 1); assert(s.land && s.c == m && s.level == 1);
  // a wake ends it: after sleep the fans are with Apple already
  now += 3600;
  assert(step(&s, 64, now) == 0 && !s.land);
}

static void test_manual(void) {
  State s; Manual m = {0}; double now = 1000; int ended = EV_NONE;
  start(&s, &MODERATE, now); warm_up(&s, 85, &now);
  // without manual: the curve, or Apple if the profile has none
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_CURVE && decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  assert(manual_rpm(1200, 5700, 0) == 1200 && manual_rpm(1200, 5700, 100) == 5700 && manual_rpm(1000, 5000, 25) == 2000);
  // timed manual: holds until it expires, then the profile comes back and it says so once
  manual_on(&m, 40, 600, now, 5000);
  assert(m.until == now + 600 && m.until_wall == 5600);
  assert(decide(&m, &s, 1, 0, 0, now + 599, &ended) == ACT_MANUAL && ended == EV_NONE);
  assert(decide(&m, &s, 1, 0, 0, now + 600, &ended) == ACT_CURVE && ended == EV_MANUAL_OFF && !m.active);
  ended = EV_NONE;
  assert(decide(&m, &s, 1, 0, 0, now + 605, &ended) == ACT_CURVE && ended == EV_NONE);
  // with no expiry it stays; "auto" turns it off
  manual_on(&m, 0, 0, now, 5000);
  assert(m.until == 0 && decide(&m, &s, 0, 0, 0, now + 1e6, &ended) == ACT_MANUAL);
  assert(manual_off(&m) == 1 && manual_off(&m) == 0 && decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  // silent sensors in manual: maximum while they are missing, then manual again
  manual_on(&m, 30, 0, now, 5000);
  step(&s, -1, now += 5); step(&s, -1, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL);
  step(&s, -1, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MAX && m.active && ended == EV_NONE);
  step(&s, 85, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL);
  // emergency: a single spike does not touch manual, two in a row close it for good and set the maximum
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL && ended == EV_NONE);
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && !m.active);
  ended = EV_NONE;
  step(&s, 102, now += 5);
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MAX && ended == EV_NONE);
  step(&s, 98, now += 5);  // over: the curve resumes, manual does not come back by itself
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_CURVE && !m.active);
  // the same with an Apple profile: maximum until the emergency is over, then back to Apple
  manual_on(&m, 10, 0, now, 5000);
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  // (Manual.hold_max is gone: since 5 Dec 2026 the maximum does not need manual to hold it, see below)
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && !m.active);
  step(&s, 103, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  // Apple profile without manual: the maximum of ours applies there too, at 106 °C twice and with silent sensors.
  // (It used to expect ACT_APPLE: the Apple profiles had no maximum of their own until the owner decided otherwise
  // on 5 Dec 2026, finding F09 of the Ftst review.)
  step(&s, 106, now += 5);
  assert(!s.emergency && decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);  // one spike is not enough
  step(&s, 106, now += 5);
  assert(s.emergency && decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  for (int i = 0; i < MAX_FAILS - 1; i++) step(&s, -1, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_APPLE);
  step(&s, -1, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX && decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MAX);
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  // requested with the emergency already under way: it ends at once, with the maximum
  ended = EV_NONE; manual_on(&m, 50, 0, now, 5000);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX);
  // time ran out in the same cycle as the second reading at 106 °C, with an Apple profile: the emergency wins, with its
  // maximum and its event (before, the fans went back to Apple at 106 °C)
  start(&s, &MODERATE, now); warm_up(&s, 90, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 30, 10, now, 5000);
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MANUAL && ended == EV_NONE);
  step(&s, 106, now += 5);
  assert(now >= m.until && decide(&m, &s, 0, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && !m.active);
  // DarkWake: manual is suspended at any temperature and the curve drives; at full wake it resumes
  start(&s, &MODERATE, now); warm_up(&s, 50, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 100, 0, now, 5000);
  assert(decide(&m, &s, 1, 1, 0, now, &ended) == ACT_APPLE && m.active && ended == EV_NONE);  // cold chip: fans to Apple, not at 100 %
  assert(decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL);
  manual_on(&m, 0, 0, now, 5000); run(&s, 90, 30, &now);                                   // manual at minimum and load in DarkWake
  assert(decide(&m, &s, 1, 1, 0, now, &ended) == ACT_CURVE && s.level == 4 && m.active);
  step(&s, 106, now += 5); step(&s, 106, now += 5);                                        // emergency in DarkWake: maximum from the curve,
  assert(decide(&m, &s, 1, 1, 0, now, &ended) == ACT_MAX && m.active && ended == EV_NONE);    // manual stays suspended, not closed
  step(&s, 90, now += 5);
  assert(decide(&m, &s, 1, 1, 0, now, &ended) == ACT_CURVE && decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL);
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);                              // silent sensors in DarkWake: maximum
  assert(decide(&m, &s, 1, 1, 0, now, &ended) == ACT_MAX);
  manual_on(&m, 50, 60, now, 5000);                                                        // the time runs out while suspended too
  assert(decide(&m, &s, 1, 1, 0, now + 59, &ended) == ACT_MAX && m.active && decide(&m, &s, 1, 1, 0, now + 60, &ended) == ACT_MAX);
  assert(!m.active && ended == EV_MANUAL_OFF);
  // in DarkWake the Apple profile has the moderate curve; awake, none (but for the way down: test_profiles)
  assert(running_curve(P_APPLE, 1, 0) == &MODERATE);
  assert(!running_curve(P_APPLE, 0, 0) && running_curve(P_AGGRESSIVE, 1, 0) == &AGGRESSIVE && running_curve(P_MODERATE, 0, 0) == &MODERATE);
  // after sleep (the monotonic clock counts that too): it resumes if the time has not run out
  start(&s, &MODERATE, now); warm_up(&s, 50, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 60, 3600, now, 5000);
  assert(decide(&m, &s, 1, 0, 0, now + 1800, &ended) == ACT_MANUAL);
  assert(decide(&m, &s, 1, 0, 0, now + 7200, &ended) == ACT_APPLE && ended == EV_MANUAL_OFF);
}

static const char *cmd_err(const char *line, Command *c);
static void test_quiet(void) {
  State s; Manual m = {0}; Quiet q = {0}; double now = 1000; int ended = EV_NONE;
  // the loan: starts, is renewed without restarting, expires by itself if nobody renews it
  assert(!quiet_expired(&q, now) && !quiet_off(&q));
  assert(quiet_on(&q, 150, now, 5000) == 1 && q.active && q.until == now + 150 && q.until_wall == 5150);
  assert(quiet_on(&q, 150, now + 60, 5060) == 0 && q.until == now + 210 && q.until_wall == 5210);
  assert(!quiet_expired(&q, now + 209) && q.active && quiet_expired(&q, now + 210) == 1 && !q.active);
  assert(!quiet_expired(&q, now + 300) && quiet_on(&q, 30, now, 5000) == 1 && quiet_off(&q) == 1 && quiet_off(&q) == 0);
  // curve at 4000 rpm: in quiet the fans go to Apple; without quiet, the curve
  start(&s, &MODERATE, now); warm_up(&s, 85, &now);
  assert(s.level == 3 && decide(&m, &s, 1, 0, 1, now, &ended) == ACT_APPLE && decide(&m, &s, 1, 0, 0, now, &ended) == ACT_CURVE);
  assert(quiet_rules(1, 0, ACT_APPLE, 1, 0) && !quiet_rules(0, 0, ACT_APPLE, 1, 0) && !quiet_rules(1, 0, ACT_MAX, 1, 0));
  assert(!quiet_rules(1, 0, ACT_APPLE, 0, 0) && quiet_rules(1, 0, ACT_APPLE, 0, 1) && !quiet_rules(1, 1, ACT_APPLE, 1, 0));
  // manual suspended, not closed: it resumes when quiet ends, and its time runs out while suspended too
  manual_on(&m, 80, 600, now, 5000);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_APPLE && m.active && ended == EV_NONE);
  assert(decide(&m, &s, 0, 0, 1, now, &ended) == ACT_APPLE && decide(&m, &s, 1, 0, 0, now, &ended) == ACT_MANUAL);
  assert(decide(&m, &s, 1, 0, 1, now + 600, &ended) == ACT_APPLE && !m.active && ended == EV_MANUAL_OFF);
  // silent sensors in quiet: maximum, with the curve and with manual (also on an Apple profile); then Apple again
  ended = EV_NONE; manual_on(&m, 80, 0, now, 5000);
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_MAX && decide(&m, &s, 0, 0, 1, now, &ended) == ACT_MAX && m.active);
  manual_off(&m);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_MAX);
  step(&s, 85, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_APPLE);
  // emergency in quiet: one spike is not enough, two in a row give the maximum until it drops below 100
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_APPLE);
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_MAX && ended == EV_NONE);
  step(&s, 101, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 1, 0, 1, now, &ended) == ACT_APPLE);
  // emergency with manual suspended by quiet: it closes it as usual, and the maximum holds on an Apple profile too
  manual_on(&m, 20, 0, now, 5000);
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  assert(decide(&m, &s, 0, 0, 1, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && !m.active);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 0, 0, 1, now, &ended) == ACT_APPLE);
  // Apple profile without manual, in quiet: the maximum applies as everywhere else (it used to expect ACT_APPLE,
  // "quiet does not add a maximum the profile does not have": now the profile has it, F09)
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  assert(decide(&m, &s, 0, 0, 1, now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 0, 0, 1, now, &ended) == ACT_APPLE);
  // DarkWake: quiet does not count, the curve drives
  start(&s, &MODERATE, now); warm_up(&s, 85, &now);
  assert(decide(&m, &s, 1, 1, 1, now, &ended) == ACT_CURVE);

  // The call's mode never raises performance (8 Dec 2026). It used to be Automatic in every case, the user's Low
  // Power included (asserted here as desired_mode(&set, 0, 1) == 0 with user_powermode 1).
  Settings set = SETTINGS_DEFAULT;
  assert(desired_mode(&set, 0, 1, 2, 0) == 0 && desired_mode(&set, 0, 1, 0, 0) == 0);  // High Power -> Automatic; Automatic stays
  assert(desired_mode(&set, 0, 1, 1, 0) == 1 && desired_mode(&set, 0, 1, -1, 0) == 0);  // Low Power stays; not known: Automatic
  set.saved_powermode[0] = 2;
  assert(desired_mode(&set, 0, 1, 0, 0) == 0 && desired_mode(&set, 0, 0, 0, 0) == 2);
  set.saved_powermode[0] = 1;  // what was found counts, not what the call left in macOS
  assert(desired_mode(&set, 0, 1, 0, 0) == 1);
  set.saved_powermode[0] = 2; set.user_powermode[0] = 1;  // the user's Low Power holds during the call too
  assert(desired_mode(&set, 0, 1, 0, 0) == 1 && desired_mode(&set, 0, 0, 1, 0) == 1);
  set.user_powermode[0] = 2;  // a choice of High Power waits for the end of the call
  assert(desired_mode(&set, 0, 1, 0, 0) == 0 && desired_mode(&set, 0, 0, 0, 0) == 2);
  // the step: Low Power whatever was found or chosen, on the source in use only (call)
  assert(desired_mode(&set, 0, 1, 0, 1) == 1 && desired_mode(&set, 0, 0, 1, 1) == 2 && desired_mode(&set, 1, 0, 0, 1) == -1);
  // once the call holds Low Power it keeps it until the end: a later choice of High Power does not raise it back
  set.call_powermode[0] = 1;
  assert(desired_mode(&set, 0, 1, 1, 0) == 1 && desired_mode(&set, 0, 1, 0, 0) == 0 && desired_mode(&set, 0, 0, 1, 0) == 2);
  assert(desired_mode(&set, 1, 0, -1, 0) == -1);
  // what a call may have left in macOS: Automatic always, Low Power only when recorded
  assert(call_left(&set, 0, 0) && call_left(&set, 0, 1) && !call_left(&set, 0, 2) && !call_left(&set, 0, -1));
  set.call_powermode[0] = 0;
  assert(call_left(&set, 0, 0) && !call_left(&set, 0, 1) && call_left(&set, 1, 0) && !call_left(&set, 1, 1));
  // a restart during a call, Low Power chosen meanwhile, the call renewed before the first read: macOS has Low Power
  // while a stale saved mode (2) and the call's Automatic are on disk. The call never raises it.
  set = SETTINGS_DEFAULT; set.saved_powermode[0] = 2; set.call_powermode[0] = 0;
  assert(call_mode(&set, 0, 1, 0) == 1 && desired_mode(&set, 0, 1, 1, 0) == 1 && call_mode(&set, 0, 2, 0) == 0);
  // the Low Power the call before left (saved 2, call 1, restore not written yet) is not kept by a new call: the saved
  // mode decides, unless the step is on or the user chose Low Power; with no mode saved, macOS's Low Power stays
  set.call_powermode[0] = 1;
  assert(call_mode(&set, 0, 1, 0) == 1);  // a restart during the call: the call's own Low Power stays
  call_stale[0] = 1;
  assert(call_mode(&set, 0, 1, 0) == 0 && desired_mode(&set, 0, 1, 1, 0) == 0 && call_mode(&set, 0, 1, 1) == 1);
  assert(call_mode(&set, 1, 1, 0) == 1);  // the other source has no leftover
  set.call_powermode[0] = 0;  // the new call's own mode on disk (its write timed out): the leftover is still not the user's
  assert(call_mode(&set, 0, 1, 0) == 0);
  set.call_powermode[0] = 1;
  set.user_powermode[0] = 1;
  assert(call_mode(&set, 0, 1, 0) == 1);
  set = SETTINGS_DEFAULT; set.saved_powermode[0] = 1; set.call_powermode[0] = 1;
  assert(call_mode(&set, 0, 1, 0) == 1 && call_mode(&set, 0, 2, 0) == 1);
  set = SETTINGS_DEFAULT; set.call_powermode[0] = 1;
  assert(call_mode(&set, 0, 1, 0) == 1);  // nothing saved: macOS's Low Power is not the call's
  call_stale[0] = 0;

  // the step starts from an average of 90 °C or one reading of 100 °C, in quiet, not in DarkWake, once per quiet
  Quiet lq = {0};
  assert(!quiet_low_due(&lq, 0, 101, 1, 95));  // no quiet, no step
  quiet_on(&lq, 150, now, 5000);
  assert(!quiet_low_due(&lq, 0, 89.9f, 1, 89.9f) && !quiet_low_due(&lq, 0, 99.9f, 1, 89.9f));
  assert(quiet_low_due(&lq, 0, 85, 1, 90) && quiet_low_due(&lq, 0, 100, 1, 80) && quiet_low_due(&lq, 0, 100, 0, 0));
  assert(!quiet_low_due(&lq, 0, 85, 0, 95) && !quiet_low_due(&lq, 1, 106, 1, 95) && !quiet_low_due(&lq, 0, -1, 1, 95));
  lq.low = 1; lq.low_wall = 5010;
  assert(!quiet_low_due(&lq, 0, 106, 1, 95));
  assert(quiet_on(&lq, 150, now + 60, 5060) == 0 && lq.low && lq.low_wall == 5010);  // a renewal keeps it
  assert(quiet_off(&lq) && !lq.low && quiet_on(&lq, 150, now, 5000) && !lq.low);     // the end, and the next quiet, start over
  lq.low = 1; assert(quiet_expired(&lq, now + 150) && !lq.low);
  // the ceiling is unchanged: with the step on, 105 °C twice still gives the maximum, and the fans go back to Apple under 100
  quiet_on(&lq, 150, now, 5000); lq.low = 1;
  start(&s, &MODERATE, now); warm_up(&s, 95, &now);
  assert(quiet_for_rules(&lq) == 1 && decide(&m, &s, 1, 0, quiet_for_rules(&lq), now, &ended) == ACT_APPLE);
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, quiet_for_rules(&lq), now, &ended) == ACT_MAX);
  assert(decide(&m, &s, 0, 0, quiet_for_rules(&lq), now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 1, 0, quiet_for_rules(&lq), now, &ended) == ACT_APPLE && lq.low);

  // the command: "quiet <seconds>" between 30 and 600, "quiet off"
  Command c;
  assert(!cmd_err("quiet 150", &c) && c.kind == CMD_QUIET && c.seconds == 150);
  assert(!cmd_err("quiet 30", &c) && c.seconds == 30 && !cmd_err("quiet 600", &c) && c.seconds == 600);
  assert(!cmd_err("quiet off", &c) && c.kind == CMD_QUIET && c.seconds == 0);
  const char *bad[] = {"quiet", "quiet 29", "quiet 601", "quiet 0", "quiet on", "quiet -30", "quiet 030", "quiet 150 x", "quiet  150", "quiet OFF"};
  for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) assert(cmd_err(bad[i], &c));
  assert(!strcmp(cmd_err("quiet 29", &c), "bad value") && !strcmp(cmd_err("quiet", &c), "malformed"));
  State hot = {.emergency = 1};
  assert(!cmd_err("quiet 150", &c) && !command_refusal(&c, &hot, 2) && !command_refusal(&c, &hot, 0));  // never refused
  assert(EV_QUIET_ON == 8 && EV_QUIET_OFF == 9 && !strcmp(EVENT_ID[EV_QUIET_ON], "quiet_on") && !strcmp(EVENT_ID[EV_QUIET_OFF], "quiet_off"));
}

static void test_awake(void) {
  Awake a = {0}, b = {0};
  // from 68 up, once the average has been there 30 s in a row. It used to be at the first reading (68 at 105 turned
  // it on): a spike of one reading then kept the Mac awake for the 3-minute minimum
  assert(!awake_step(&a, 1, 1, 67.9f, 100) && !awake_step(&a, 1, 1, 68, 105) && AWAKE_AFTER == 30);
  for (int t = 110; t <= 130; t += 5) assert(!awake_step(&a, 1, 1, 70, t));
  assert(awake_step(&a, 1, 1, 68, 135));
  // a spike of 20 s does not take it, and one reading under 68 starts the 30 s over
  for (int t = 0; t <= 20; t += 5) assert(!awake_step(&b, 1, 1, 80, t + 1000));
  assert(!awake_step(&b, 1, 1, 67.9f, 1025));
  for (int t = 1030; t < 1060; t += 5) assert(!awake_step(&b, 1, 1, 80, t));
  assert(awake_step(&b, 1, 1, 80, 1060));
  assert(awake_step(&a, 1, 1, 65, 140) && a.low_since == 0);                   // between 64 and 68 it stays, with no count
  assert(awake_step(&a, 1, 1, 63, 200) && awake_step(&a, 1, 1, 63, 379));      // under 64: 3 minutes in a row
  assert(awake_step(&a, 1, 1, 64.5f, 380) && a.low_since == 0);                // climbs back over 64: the count restarts
  assert(awake_step(&a, 1, 1, 60, 400) && awake_step(&a, 1, 1, 60, 579) && !awake_step(&a, 1, 1, 60, 580));
  assert(!awake_step(&a, 1, 1, 66, 600));                                      // off, 66 is not enough to turn it on again
  assert(!awake_step(&a, 1, 1, 90, 605) && !awake_step(&a, 1, 1, 90, 630) && awake_step(&a, 1, 1, 90, 635));
  assert(awake_step(&a, 1, 0, 0, 640));                                        // during a restart it stays as it is
  assert(!awake_step(&a, 0, 1, 90, 645) && !a.active);                         // battery or setting off: at once
  // the 30 s count also while not allowed: allowed again on a chip hot all along, it is taken at once
  assert(!awake_step(&a, 0, 1, 90, 675) && awake_step(&a, 1, 1, 90, 680));
  // a restart breaks the 30 s: the average starts over
  a = (Awake){0};
  assert(!awake_step(&a, 1, 1, 90, 700) && !awake_step(&a, 1, 1, 90, 725) && !awake_step(&a, 1, 0, 0, 726));
  assert(!awake_step(&a, 1, 1, 90, 730) && !awake_step(&a, 1, 1, 90, 755) && awake_step(&a, 1, 1, 90, 760));
  // on battery too, but only above 20 %; never in DarkWake or with the setting off; a charge that is not known is not above
  assert(awake_allowed(1, 0, 0, -1) && awake_allowed(1, 0, 1, 21) && awake_allowed(1, 0, 1, 100));
  assert(!awake_allowed(1, 0, 1, 20) && !awake_allowed(1, 0, 1, 0) && !awake_allowed(1, 0, 1, -1));
  assert(!awake_allowed(0, 0, 0, 80) && !awake_allowed(1, 1, 0, 80) && !awake_allowed(1, 1, 1, 80));
}

// A Mac ready to arm: on the charger, a live lease from the console user, cool, with sane readings.
static LidIn lid_ready(double now) {
  return (LidIn){.now = now, .lid = LID_OPEN, .enabled = 1, .on_ac = 1, .lease = 1, .console = 1, .can_assert = 1,
                 .chip_ok = 1, .avg_ok = 1, .chip = 60, .avg = 60, .batt = BATT_OK, .batt_new = 1, .batt_c = 29};
}
// Armed with the lid open at time 0, then closed at 10: the regime.
static void lid_closed(Lid *s, LidIn *in, const LidLimits *l) {
  memset(s, 0, sizeof *s);
  *in = lid_ready(0);
  assert(lid_step(s, in, l) == LID_ACT_NONE && s->armed && !s->regime);
  in->now = 10; in->lid = LID_CLOSED;
  assert(lid_step(s, in, l) == LID_ACT_NONE && s->regime && s->level == LID_L0);
}
// Steps of 5 s from in->now up to until, the battery read every BATT_EVERY s; the first action that is not NONE. Low
// Power is in effect one step after L1 asks for it, as on a real Mac.
static int lid_run(Lid *s, LidIn *in, const LidLimits *l, double until) {
  int act = LID_ACT_NONE;
  while (in->now < until && act == LID_ACT_NONE) {
    in->now += 5; in->batt_new = (long long)in->now % BATT_EVERY == 0;
    act = lid_step(s, in, l);
  }
  if (act == LID_ACT_SLEEP) in->sleep_asking = 1;  // as the caller does: sleep_start
  if (act == LID_ACT_RESTORE) in->sleep_asking = 0;
  if (act == LID_ACT_LOW_POWER || act == LID_ACT_RESTORE || act == LID_ACT_RELEASE) in->low = act == LID_ACT_LOW_POWER ? LOW_ON : LOW_OFF;
  return act;
}

// At L1 because of the average, at 75 s, with a count of 0.
static void lid_at_l1(Lid *s, LidIn *in, const LidLimits *l) {
  lid_closed(s, in, l); in->avg = 85;
  assert(lid_run(s, in, l, 75) == LID_ACT_LOW_POWER && s->level == LID_L1 && s->l1_hot == 0);
}
// Rounds of hot s at avg and normal s at 60 °C, from L1: the time until it sleeps, or -1 when it is awake after 6 hours.
static double lid_rounds(const LidLimits *l, float avg, double hot, double normal) {
  Lid s; LidIn in;
  lid_at_l1(&s, &in, l);
  for (double from = in.now; in.now < from + 6 * 3600;) {
    in.avg = avg; if (lid_run(&s, &in, l, in.now + hot) == LID_ACT_SLEEP) return in.now - from;
    in.avg = 60; if (lid_run(&s, &in, l, in.now + normal) == LID_ACT_SLEEP) return in.now - from;
  }
  assert(s.level == LID_L1 && s.armed && !s.latched);
  return -1;
}

// L1 leads to sleep only for the time it was hot.
static void test_lid_cooled(void) {
  LidLimits l = lid_limits(90, 0), t = lid_limits(90, 1);
  Lid s; LidIn in;
  assert(l.cool_chip == 80 && l.cool_batt == 38 && t.cool_chip <= t.l2_trip && t.cool_batt <= t.l1_batt);
  // cooled by Low Power: awake for hours, at L1. When the heat is back, 80 °C is enough, ten minutes from there
  lid_at_l1(&s, &in, &l); in.avg = 79.9f; in.batt_c = 37.9f;
  assert(lid_run(&s, &in, &l, 75 + 60) == LID_ACT_NONE && !s.cooled && lid_run(&s, &in, &l, 75 + 65) == LID_ACT_NONE && s.cooled);
  assert(lid_run(&s, &in, &l, 75 + 4 * 3600) == LID_ACT_NONE && s.level == LID_L1 && s.armed && !s.latched && s.l1_hot == 0);
  double from = in.now;
  in.avg = 80;
  assert(lid_run(&s, &in, &l, from + 595) == LID_ACT_NONE && !s.cooled && lid_run(&s, &in, &l, from + 600) == LID_ACT_SLEEP);
  assert(s.level == LID_L2 && s.latched && !strcmp(s.reason, "l1_too_long"));
  // cooled just before the ten minutes: awake, the count still for 60 s and then back at the same pace
  lid_at_l1(&s, &in, &l); in.avg = 84;
  assert(lid_run(&s, &in, &l, 75 + 595) == LID_ACT_NONE && s.l1_hot == 595);
  in.avg = 60; from = in.now;
  assert(lid_run(&s, &in, &l, from + 60) == LID_ACT_NONE && s.l1_hot == 595);
  assert(lid_run(&s, &in, &l, from + 160) == LID_ACT_NONE && s.l1_hot == 495);
  assert(lid_run(&s, &in, &l, from + 700) == LID_ACT_NONE && s.l1_hot == 0);
  // the battery alone keeps it hot, with the chip at 60 °C: at 38 °C from the start, or getting there slowly
  lid_closed(&s, &in, &l); in.batt_c = 40;
  assert(lid_run(&s, &in, &l, 30) == LID_ACT_LOW_POWER);
  in.batt_c = 38;
  assert(lid_run(&s, &in, &l, 30 + 595) == LID_ACT_NONE && lid_run(&s, &in, &l, 30 + 600) == LID_ACT_SLEEP);
  lid_at_l1(&s, &in, &l); in.avg = 60; in.batt_c = 35; from = in.now;
  while (in.batt_c < 38) { assert(lid_run(&s, &in, &l, in.now + 60) == LID_ACT_NONE); in.batt_c += 0.05f; }
  assert(in.now > from + 3000 && s.l1_hot == 0);
  from = in.now;
  assert(lid_run(&s, &in, &l, from + 595) == LID_ACT_NONE && lid_run(&s, &in, &l, from + 600) == LID_ACT_SLEEP);
  // dips under 80 °C too short to count as cooled never take the count back: it sleeps on the sum of the hot time
  assert(lid_rounds(&l, 84, 30, 30) == 19 * 60 + 30 && lid_rounds(&l, 84, 60, 60) == 19 * 60);
  // hot for most of the time: it sleeps, however long the rounds; hot for less than half: awake
  assert(lid_rounds(&l, 84, 300, 120) == 2 * 420 + 120 && lid_rounds(&l, 84, 300, 300) == 5 * 600 + 300);
  assert(lid_rounds(&l, 84, 540, 65) > 0 && lid_rounds(&l, 84, 120, 300) == -1);
  // an average that is not ready is not normal: the count goes on, and the 60 s start over
  lid_at_l1(&s, &in, &l); in.avg = 60;
  assert(lid_run(&s, &in, &l, in.now + 100) == LID_ACT_NONE && s.cooled);
  in.avg_ok = 0; assert(lid_run(&s, &in, &l, in.now + 10) == LID_ACT_NONE && !s.cooled && s.l1_hot == 10);
  in.avg_ok = 1; assert(lid_run(&s, &in, &l, in.now + 60) == LID_ACT_NONE && !s.cooled && s.l1_hot == 10);
  // cooled or not, every other trip is there: a lost reading at once, the chosen threshold in 60 s
  Lid cooled = s; LidIn was = in;
  in.batt = BATT_ODD; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && !strcmp(s.reason, "reading_lost") && !s.cooled);
  s = cooled; in = was; in.avg = 90;
  assert(lid_run(&s, &in, &l, was.now + 60) == LID_ACT_NONE && lid_run(&s, &in, &l, was.now + 65) == LID_ACT_SLEEP && !strcmp(s.reason, "trip"));
  // a sleep in the middle: not counted, and the 60 s start over
  lid_at_l1(&s, &in, &l); in.avg = 84; lid_run(&s, &in, &l, in.now + 300);
  in.avg = 60; lid_run(&s, &in, &l, in.now + 100);
  double hot = s.l1_hot;
  assert(s.cooled && hot == 260);
  lid_slept(&s, 3600); in.now += 3600; assert(!s.cooled);
  assert(lid_run(&s, &in, &l, in.now + 60) == LID_ACT_NONE && s.l1_hot == hot && lid_run(&s, &in, &l, in.now + 65) == LID_ACT_NONE && s.l1_hot < hot);
}

// Armed with the lid open: only lasting heat disarms.
static void test_lid_armed(void) {
  LidLimits l = lid_limits(90, 0), l80 = lid_limits(80, 0);
  Lid s; LidIn in;
  // never above what the ladder takes for heat, and never under what arms
  for (int trip = 80; trip <= 90; trip += 5) {
    LidLimits x = lid_limits(trip, 0);
    assert(x.disarm_avg <= x.l1_avg && x.disarm_avg <= x.l2_trip && x.disarm_avg >= x.arm_chip && LID_DISARM_S < LID_L1_AVG_S);
  }
  // 24 Dec 2026, 18:16:52 to 18:18:32: the average every 5 s, with a reading over 80 °C each time it had disarmed
  static const float avg[] = {68.1f, 73.8f, 74.5f, 78.4f, 81.7f, 82.8f, 83.9f, 81.5f, 79.1f, 80.8f, 80.5f,
                              82.0f, 77.7f, 74.9f, 73.1f, 74.3f, 77.5f, 77.8f, 79.7f, 79.0f, 76.7f};
  memset(&s, 0, sizeof s); in = lid_ready(0);
  for (size_t i = 0; i < sizeof avg / sizeof *avg; i++) {
    in.now = 5 * (double)i; in.avg = avg[i]; in.chip = i ? avg[i] + 10 : 70;
    assert(lid_step(&s, &in, &l) == LID_ACT_NONE && s.armed);
  }
  // 85 °C for 30 s disarms, not 25; then it arms again only with both under 80 °C. With Sleep above at 80, from 80
  for (int c = 0; c < 2; c++) {
    const LidLimits *x = c ? &l80 : &l;
    memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, x);
    in.avg = c ? 79.9f : 84.9f; in.chip = 95; assert(lid_run(&s, &in, x, 3600) == LID_ACT_NONE && s.armed);
    in.avg = c ? 80 : 85; assert(lid_run(&s, &in, x, 3600 + 30) == LID_ACT_NONE && s.armed);
    in.avg = 79; lid_run(&s, &in, x, 3600 + 35); in.avg = 85;  // a break: the 30 s start over
    assert(lid_run(&s, &in, x, 3600 + 65) == LID_ACT_NONE && s.armed && lid_run(&s, &in, x, 3600 + 70) == LID_ACT_NONE && !s.armed);
    in.avg = 80; in.chip = 70; lid_run(&s, &in, x, in.now + 60); assert(!s.armed);
    in.avg = 79; in.chip = 80; lid_run(&s, &in, x, in.now + 60); assert(!s.armed);
    in.chip = 79; lid_run(&s, &in, x, in.now + 5); assert(s.armed);
  }
  // at once: everything that is not the chip's average or a single reading
  for (int c = 0; c < 14; c++) {
    memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
    assert(s.armed);
    switch (c) {
    case 0: in.enabled = 0; break;
    case 1: in.on_ac = 0; break;
    case 2: in.lease = 0; break;
    case 3: in.console = 0; break;
    case 4: in.sleep_disabled = 1; break;
    case 5: in.sleep_disabled = -1; break;
    case 6: in.can_assert = 0; break;
    case 7: in.chip_ok = 0; break;
    case 8: in.avg_ok = 0; break;
    case 9: in.batt = BATT_ODD; break;
    case 10: in.batt_c = 38; break;
    case 11: in.max_cooling = 1; break;
    case 12: in.sensors_failed = 1; break;
    // the second one, and only with Low Power already on: since 26 Dec 2026 a closed Mac gets Low Power first
    case 13: in.low = LOW_NO; in.chip = 100; in.now = 5; assert(lid_step(&s, &in, &l) == LID_ACT_NONE && s.armed); break;
    }
    in.now += 5; assert(lid_step(&s, &in, &l) == LID_ACT_NONE && !s.armed);
  }
  // one reading at 100 °C with the lid open and one with it closed are two in a row: L1 since 26 Dec 2026, it was L2.
  // Under 100 °C once closed, the one with the lid open counts for nothing
  for (int c = 0; c < 2; c++) {
    memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
    in.chip = 100; in.now = 5; assert(lid_step(&s, &in, &l) == LID_ACT_NONE && s.armed && !lid_hold_max(&s, LID_OPEN));
    in.lid = LID_CLOSED; in.now = 10; if (c) in.chip = 99;
    assert(lid_step(&s, &in, &l) == (c ? LID_ACT_NONE : LID_ACT_LOW_POWER) && (s.owed == NULL) == c && lid_hold_max(&s, LID_CLOSED) == !c);
  }
  // a burst with the lid open: still armed. Closed in the middle of it: L1 at the first reading; closed after it: L0
  for (int c = 0; c < 2; c++) {
    memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
    in.chip = 104; in.avg = 84; assert(lid_run(&s, &in, &l, 30) == LID_ACT_NONE && s.armed && s.spikes == 2);
    if (c) { in.chip = 90; lid_run(&s, &in, &l, 35); }
    in.lid = LID_CLOSED; in.now += 5;
    assert(lid_step(&s, &in, &l) == (c ? LID_ACT_NONE : LID_ACT_LOW_POWER) && s.level == (c ? LID_L0 : LID_L1) && s.armed);
  }
  // closed after 25 s at 85 °C: L0, and the ladder's own times start at the closing
  memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
  in.avg = 85; lid_run(&s, &in, &l, 25); assert(s.armed);
  in.lid = LID_CLOSED; assert(lid_run(&s, &in, &l, 85) == LID_ACT_NONE && s.level == LID_L0 && lid_run(&s, &in, &l, 90) == LID_ACT_LOW_POWER);
  // a lid that flaps at 85 °C cannot start the 30 s over
  memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
  in.avg = 85;
  for (int i = 0; i < 4; i++) { in.lid = i % 2 ? LID_OPEN : LID_CLOSED; lid_run(&s, &in, &l, in.now + 10); }
  assert(in.lid == LID_OPEN && !s.armed && s.level == LID_L0);
  // a sleep starts the 30 s over, with the average ready and at 85 °C on both sides of it
  memset(&s, 0, sizeof s); in = lid_ready(0); lid_step(&s, &in, &l);
  in.avg = 85; lid_run(&s, &in, &l, 25); assert(s.armed && s.over_since > 0);
  lid_slept(&s, 3600); in.now += 3600;
  double woke = in.now;
  assert(lid_run(&s, &in, &l, woke + 30) == LID_ACT_NONE && s.armed && lid_run(&s, &in, &l, woke + 35) == LID_ACT_NONE && !s.armed);
  // from L0 the lid opens at 82 °C and stays armed; from L1 not until it is cool, or a short opening would clear L1's count
  lid_closed(&s, &in, &l); in.avg = 82; lid_run(&s, &in, &l, 60);
  in.lid = LID_OPEN; lid_run(&s, &in, &l, 65); assert(s.armed && !s.regime);
  lid_at_l1(&s, &in, &l); in.avg = 82; lid_run(&s, &in, &l, in.now + 300);
  in.lid = LID_OPEN; in.now += 5; assert(lid_step(&s, &in, &l) == LID_ACT_RESTORE && !s.armed && !s.l1_hot);
  lid_run(&s, &in, &l, in.now + 60); assert(!s.armed);
  in.avg = 79; lid_run(&s, &in, &l, in.now + 5); assert(s.armed);
}

// Two readings of 104 °C on a closed Mac: L1 at the first, at 15 s, and the second at 20 s, still without an answer about
// Low Power; low: what the next steps see.
static void lid_spiked(Lid *s, LidIn *in, const LidLimits *l, int low) {
  lid_closed(s, in, l); in->chip = 104;
  assert(lid_run(s, in, l, 15) == LID_ACT_LOW_POWER && in->now == 15 && !s->owed && lid_hold_max(s, LID_CLOSED));
  in->low = LOW_ASKED;
  assert(lid_run(s, in, l, 20) == LID_ACT_NONE && s->owed && lid_hold_max(s, LID_CLOSED));
  assert(s->level == LID_L1 && s->armed && !s->latched && !strcmp(s->reason, "spike"));
  in->low = low;
}

// Low Power comes before sleep: a spike and the average wait for it, once, and nothing else does.
static void test_lid_low(void) {
  LidLimits l = lid_limits(90, 0);
  Lid s; LidIn in;
  // the load test of 26 Dec 2026, 19:47:34 to 19:47:50 (it slept at the last reading), then what the owner's Mac read 5 s
  // after Low Power on 23 Dec (107.7 to 81.7 °C) and under load with it (61 °C)
  static const float load[][2] = {{62.9f, 55.4f}, {71.2f, 86.2f}, {83.1f, 104.6f}, {91.7f, 107.6f}, {88.4f, 81.7f}};
  lid_closed(&s, &in, &l);
  for (int i = 0; i < 5; i++) {
    in.now += 5; in.avg = load[i][0]; in.chip = load[i][1];
    assert(lid_step(&s, &in, &l) == (i == 2 ? LID_ACT_LOW_POWER : LID_ACT_NONE));  // at 19:47:45
    if (i == 2) in.low = LOW_ON;
  }
  in.avg = in.chip = 61;
  assert(lid_run(&s, &in, &l, in.now + 50) == LID_ACT_NONE && lid_hold_max(&s, LID_CLOSED));  // the fans, for the minute
  assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_NONE && !lid_hold_max(&s, LID_CLOSED) && lid_run(&s, &in, &l, 4 * 3600) == LID_ACT_NONE);
  assert(s.level == LID_L1 && s.armed && !s.latched && s.l1_hot == 0);
  // hours later, in Low Power: it had its minute, two readings are L2 at once
  in.chip = 100; double from = in.now;
  assert(lid_run(&s, &in, &l, from + 5) == LID_ACT_NONE && lid_run(&s, &in, &l, from + 10) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  // still at 104 °C: L2 60 s after Low Power is in effect, 70 s after the first reading
  lid_spiked(&s, &in, &l, LOW_ON);
  assert(lid_run(&s, &in, &l, 80) == LID_ACT_NONE && lid_run(&s, &in, &l, 85) == LID_ACT_SLEEP && !strcmp(s.reason, "spike") && s.hot);
  // one reading under 100 °C at the end of the minute is not enough to sleep, and two at 100 °C after it are
  lid_spiked(&s, &in, &l, LOW_ON);
  lid_run(&s, &in, &l, 80); in.chip = 99; assert(lid_run(&s, &in, &l, 85) == LID_ACT_NONE);
  in.chip = 100; assert(lid_run(&s, &in, &l, 90) == LID_ACT_NONE && lid_run(&s, &in, &l, 95) == LID_ACT_SLEEP);
  // the average, at each Sleep above: L1 always first. At the threshold through the minute: L2 when it ends. Under it for
  // one reading: 60 s in a row from there, as ever. One degree under it: no L2 but for the ten minutes
  for (int trip = 80; trip <= 90; trip += 5) {
    LidLimits x = lid_limits(trip, 0);
    for (int c = 0; c < 3; c++) {
      lid_closed(&s, &in, &x); in.avg = (float)trip;
      assert(lid_run(&s, &in, &x, 70) == LID_ACT_NONE && lid_run(&s, &in, &x, 75) == LID_ACT_LOW_POWER);
      assert(!strcmp(s.reason, "average") && lid_hold_max(&s, LID_CLOSED));
      if (c == 1) { lid_run(&s, &in, &x, 100); in.avg = 79; lid_run(&s, &in, &x, 105); in.avg = (float)trip; }
      if (c == 2) in.avg = (float)trip - 1;
      double at = c == 0 ? 140 : c == 1 ? 170 : 75 + 600;
      if (c == 2 && trip == 80) { assert(lid_run(&s, &in, &x, 7200) == LID_ACT_NONE); continue; }  // 79 °C: normal
      assert(lid_run(&s, &in, &x, at - 5) == LID_ACT_NONE && lid_run(&s, &in, &x, at) == LID_ACT_SLEEP);
      assert(!strcmp(s.reason, c == 2 ? "l1_too_long" : "trip"));
    }
  }
  // 85 °C under a Sleep above of 90: L1 without a heat of L2, so the fans follow the curve. A spike then waits as well
  lid_at_l1(&s, &in, &l);
  assert(!s.owed && !lid_hold_max(&s, LID_CLOSED));
  in.chip = 100; assert(lid_run(&s, &in, &l, 85) == LID_ACT_NONE && lid_hold_max(&s, LID_CLOSED) && lid_run(&s, &in, &l, 140) == LID_ACT_SLEEP && in.now == 140);
  // Low Power already on: nothing to wait for, L2 as before 26 Dec 2026
  lid_closed(&s, &in, &l); in.low = LOW_NO; in.chip = 100; assert(lid_run(&s, &in, &l, 20) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  for (int trip = 80; trip <= 90; trip += 5) {
    LidLimits x = lid_limits(trip, 0);
    lid_closed(&s, &in, &x); in.low = LOW_NO; in.avg = (float)trip;
    int act = lid_run(&s, &in, &x, 75);
    assert(act == LID_ACT_SLEEP && in.now == 75 && !strcmp(s.reason, "trip"));
  }
  lid_closed(&s, &in, &l); in.low = LOW_NO; in.avg = 85; assert(lid_run(&s, &in, &l, 75) == LID_ACT_LOW_POWER);
  in.low = LOW_ASKED; in.chip = 100; assert(lid_run(&s, &in, &l, 80) == LID_ACT_NONE && lid_run(&s, &in, &l, 85) == LID_ACT_SLEEP);
  // refused, timed out or read back off: L2 at the next step, whatever the chip reads by then
  lid_spiked(&s, &in, &l, LOW_NO); in.chip = 60;
  assert(lid_run(&s, &in, &l, 25) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  lid_spiked(&s, &in, &l, LOW_ON); in.chip = 60; lid_run(&s, &in, &l, 50); in.low = LOW_NO;
  assert(lid_run(&s, &in, &l, 55) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  // read back off after the minute, and cool: it stays awake
  lid_spiked(&s, &in, &l, LOW_ON); in.chip = 60; lid_run(&s, &in, &l, 90); in.low = LOW_NO;
  assert(lid_run(&s, &in, &l, 3600) == LID_ACT_NONE && s.level == LID_L1);
  // no answer: 10 s and no more. In effect just in time, the minute starts there: 70 s after the first reading, the longest
  lid_spiked(&s, &in, &l, LOW_ASKED); in.chip = 60;
  assert(lid_run(&s, &in, &l, 25) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  lid_spiked(&s, &in, &l, LOW_ON);
  assert(lid_run(&s, &in, &l, 80) == LID_ACT_NONE && s.low_since == s.low_asked + LID_LOW_WAIT_S && lid_run(&s, &in, &l, 85) == LID_ACT_SLEEP);
  // one reading at 100 °C: L1 with the fans at their maximum for the minute, and never sleep, however Low Power answers
  for (int low = LOW_ASKED; low <= LOW_NO; low++) {
    lid_closed(&s, &in, &l); in.chip = 100;
    assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER && !strcmp(s.reason, "spike") && lid_hold_max(&s, LID_CLOSED));
    in.low = low; in.chip = 99;
    double loud = low == LOW_ON ? 20 + 60 : low == LOW_ASKED ? 15 + 10 : 20;
    if (low != LOW_NO) assert(lid_run(&s, &in, &l, loud - 5) == LID_ACT_NONE && lid_hold_max(&s, LID_CLOSED));
    assert(lid_run(&s, &in, &l, loud) == LID_ACT_NONE && !lid_hold_max(&s, LID_CLOSED) && !s.owed);
    for (int i = 0; i < 700; i++) { in.chip = i % 2 ? 99 : 100; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_NONE); }
    assert(s.level == LID_L1 && s.armed);
    in.chip = 100; assert(lid_run(&s, &in, &l, in.now + 10) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  }
  // with Low Power already on one reading does nothing
  lid_closed(&s, &in, &l); in.low = LOW_NO; in.chip = 100; assert(lid_run(&s, &in, &l, 15) == LID_ACT_NONE);
  in.chip = 99; assert(lid_run(&s, &in, &l, 3600) == LID_ACT_NONE && s.level == LID_L0 && !lid_hold_max(&s, LID_CLOSED));
  // the first at 105 °C or more: Low Power has one cycle before Max cooling
  lid_closed(&s, &in, &l); in.chip = 108; assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER);
  in.max_cooling = 1; assert(lid_run(&s, &in, &l, 20) == LID_ACT_SLEEP && !strcmp(s.reason, "max_cooling"));
  // in effect late, with nothing waiting for it: a spike after that still gives it its minute, from when it is in effect
  lid_at_l1(&s, &in, &l); in.low = LOW_ASKED; assert(lid_run(&s, &in, &l, 100) == LID_ACT_NONE);
  in.low = LOW_ON; lid_run(&s, &in, &l, 105); in.chip = 100;
  assert(lid_run(&s, &in, &l, 160) == LID_ACT_NONE && lid_run(&s, &in, &l, 165) == LID_ACT_SLEEP);
  // L1 for the battery and no Low Power: no heat of L2 is waiting, so it stays at L1
  lid_closed(&s, &in, &l); in.batt_c = 40; assert(lid_run(&s, &in, &l, 30) == LID_ACT_LOW_POWER && !lid_hold_max(&s, LID_CLOSED));
  in.low = LOW_NO; assert(lid_run(&s, &in, &l, 60) == LID_ACT_NONE && s.level == LID_L1);
  // what never waits, asked for or in effect
  for (int c = 0; c < 20; c++) {
    if (c % 2) lid_spiked(&s, &in, &l, LOW_ON);
    else { lid_closed(&s, &in, &l); in.chip = 104; assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER); in.low = LOW_ASKED; }
    const char *want = NULL;
    switch (c / 2) {
    case 0: in.max_cooling = 1; want = "max_cooling"; break;
    case 1: in.batt = BATT_ODD; want = "reading_lost"; break;
    case 2: in.chip_ok = 0; want = "reading_lost"; break;
    case 3: in.on_ac = 0; want = "unplugged"; break;
    case 4: in.lease = 0; want = "lease_expired"; break;
    case 5: in.console = 0; want = "console_left"; break;
    case 6: in.sleep_disabled = 1; want = "sleep_disabled"; break;
    case 7: in.enabled = 0; want = "turned_off"; break;
    case 8: in.lid = LID_UNKNOWN; want = "lid_unknown"; break;
    case 9: in.batt_c = 45; batt_push(&s.b, 1, 45); batt_push(&s.b, 1, 45); want = "battery"; break;
    }
    assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && s.latched && !strcmp(s.reason, want));
    if (c < 6 || c >= 18) continue;
    in.chip = 60; lid_run(&s, &in, &l, in.now + 5); assert(!s.hot);  // cooled: the sleep is not for heat
  }
  // a sleep in the minute: what was used of it stays used, and the two readings start over. The same while it waits
  lid_spiked(&s, &in, &l, LOW_ON); lid_run(&s, &in, &l, 55);
  lid_slept(&s, 3600); in.now += 3600;
  assert(s.level == LID_L1 && !s.owed && !lid_hold_max(&s, LID_CLOSED));
  assert(lid_run(&s, &in, &l, 3600 + 80) == LID_ACT_NONE && lid_run(&s, &in, &l, 3600 + 85) == LID_ACT_SLEEP && !strcmp(s.reason, "spike"));
  lid_spiked(&s, &in, &l, LOW_ASKED);
  lid_slept(&s, 3600); in.now += 3600;
  Lid woke = s; LidIn fast = in;  // cycles of 1 s after the wake: the two readings come before the 10 s are over
  for (int i = 0; i < 4; i++) { fast.now += 1; fast.batt_new = 0; assert(lid_step(&woke, &fast, &l) == LID_ACT_NONE); }
  fast.now += 1; assert(lid_step(&woke, &fast, &l) == LID_ACT_SLEEP);
  assert(lid_run(&s, &in, &l, 3600 + 25) == LID_ACT_NONE && lid_run(&s, &in, &l, 3600 + 30) == LID_ACT_SLEEP);
  // the lid opens in the minute: L0, not armed until it is cool; the next closing has a minute of its own
  lid_spiked(&s, &in, &l, LOW_ON); lid_run(&s, &in, &l, 50); in.lid = LID_OPEN; in.avg = 84;
  assert(lid_run(&s, &in, &l, 55) == LID_ACT_RESTORE && !s.armed && !s.owed && !s.low_since && !lid_hold_max(&s, LID_UNKNOWN));
  in.lid = LID_CLOSED; assert(lid_run(&s, &in, &l, 60) == LID_ACT_NONE && !s.regime);
  in.lid = LID_OPEN; in.avg = in.chip = 60; lid_run(&s, &in, &l, 65); assert(s.armed);
  in.lid = LID_CLOSED; in.chip = 104; assert(lid_run(&s, &in, &l, 70) == LID_ACT_LOW_POWER && lid_run(&s, &in, &l, 130) == LID_ACT_NONE);
  assert(lid_run(&s, &in, &l, 135) == LID_ACT_SLEEP);
  // the bound, whatever comes before and however Low Power answers: a closed Mac that stays at 100 °C is at L2 70 s after
  // the first of those readings, 75 if Low Power could not be asked for at that one and could at the second, and one that
  // stays at Sleep above 130 s after the average got there
  unsigned seed = 26122026;
  int released = 0;
  #define RND(n) ((int)((seed = seed * 1103515245u + 12345u) >> 16 & 0x7fff) % (n))
  for (int run = 0; run < 20000; run++) {
    int trip = 80 + 5 * RND(3), spikes = RND(2), delay = run % 4 ? RND(5) : RND(21), answer = RND(4), off = RND(40), steps = 0;
    int calm = RND(run % 2 ? 15 : 60), before = calm + (run % 2 ? RND(60) : 0), display = RND(4);  // from calm to the heat: normal
    double cool = -1;
    LidLimits x = lid_limits(trip, 0);
    lid_closed(&s, &in, &x); in.low = RND(8) ? LOW_OFF : LOW_NO;
    double hot = -1;
    int longest = 130;
    for (int i = 0; s.level < LID_L2; i++) {
      if (i >= before && hot < 0) hot = in.now + 5;
      in.now += 5; in.batt_new = i % 2;
      in.lid = hot < 0 && !RND(i >= calm ? 60 : 12) ? LID_OPEN : LID_CLOSED;
      int normal = i >= calm && hot < 0;
      in.chip = hot >= 0 && spikes ? (float)(100 + RND(5)) : (float)(60 + RND(hot < 0 && !normal ? 45 : 40));
      in.avg = hot >= 0 && !spikes ? (float)(trip + RND(15)) : (float)(55 + RND(normal ? 25 : 50));
      in.external = display && RND(30);
      in.avg_ok = (hot >= 0 && !spikes) || RND(20);
      if (hot < 0 && !RND(100)) { lid_slept(&s, LID_APART_S); in.now += LID_APART_S; cool = -1; }
      if (s.level == LID_L1) {
        steps++;
        in.low = steps <= delay || answer == 0 ? LOW_ASKED : answer == 1 || (answer == 2 && steps > off) ? LOW_NO : LOW_ON;
      } else { steps = 0; if (in.low != LOW_NO || s.level == LID_L0) in.low = RND(8) ? LOW_OFF : LOW_NO; }
      if (in.now == hot && spikes) longest = s.level == LID_L0 && in.low != LOW_OFF ? 75 : 70;
      if (in.lid == LID_OPEN || !in.avg_ok || in.avg >= 80) cool = -1;
      else if (cool < 0) cool = in.now;
      if (lid_step(&s, &in, &x) == LID_ACT_RELEASE) {
        // only with a display and 60 normal seconds, back to L0 and still armed
        assert(in.external && cool >= 0 && in.now - cool >= LID_L1_COOL_S && in.chip < 100 && s.level == LID_L0 && s.armed && s.regime && !s.latched);
        assert(!s.owed && !s.full && !s.low_since && !s.reason);
        released++;
      }
      if (hot >= 0 && !s.regime) break;  // it was not armed: macOS puts it to sleep
      assert(hot < 0 || s.level >= LID_L2 || in.now - hot < longest);
    }
  }
  assert(released > 500);
  #undef RND
}

// With an external display L1 ends once the closed Mac is cool: L0, Low Power given back, and later heat starts over.
static void test_lid_display(void) {
  LidLimits l = lid_limits(90, 0);
  Lid s; LidIn in;
  // one reading of 100 °C, then cool: the fans keep their minute of Low Power, then L1 is over
  lid_closed(&s, &in, &l); in.external = 1; in.chip = 100;
  assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER); in.chip = 60;
  assert(lid_run(&s, &in, &l, 75) == LID_ACT_NONE && s.level == LID_L1 && s.regime && s.armed);
  assert(lid_run(&s, &in, &l, 300) == LID_ACT_RELEASE && in.now == 80 && s.level == LID_L0 && !s.reason && !s.cooled && !s.latched);
  assert(s.regime && s.armed && !lid_hold_max(&s, LID_CLOSED) && lid_run(&s, &in, &l, 4 * 3600) == LID_ACT_NONE && s.level == LID_L0);
  // later heat: a Low Power and a minute of its own, inside the same 70 s, and 60 more normal seconds to end it
  in.chip = 100; double from = in.now + 5;
  assert(lid_run(&s, &in, &l, from) == LID_ACT_LOW_POWER && lid_run(&s, &in, &l, from + 60) == LID_ACT_NONE && s.owed);
  assert(lid_run(&s, &in, &l, from + 65) == LID_ACT_SLEEP && !strcmp(s.reason, "spike") && s.latched);
  // L2 is not for the display to end
  in.chip = 60; assert(lid_run(&s, &in, &l, in.now + 3600) == LID_ACT_NONE && s.level == LID_L2 && s.latched);
  // peaks as often as they can come: a minute of L1 at first, then twice as long each time, an hour at most (it was a
  // minute each until 27 Dec 2026: the mode of a Mac under a steady load went up and down every 80 s)
  lid_closed(&s, &in, &l); in.external = 1;
  for (int i = 0; i < 50; i++) {
    double wait = i < 6 ? 60 << i : LID_COOL_MAX_S;
    in.chip = 101; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_LOW_POWER); from = in.now;
    in.chip = 60; assert(lid_run(&s, &in, &l, from + wait) == LID_ACT_NONE && s.level == LID_L1);
    assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RELEASE);
  }
  // a minute again after LID_APART_S without L1, awake or not, after a sleep that long at L1, and once the lid opens
  for (int c = 0; c < 6; c++) {
    lid_closed(&s, &in, &l); in.external = 1;
    for (int i = 0; i < 3; i++) {
      in.chip = 101; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_LOW_POWER); in.chip = 60;
      if (i < 2) assert(lid_run(&s, &in, &l, in.now + 300) == LID_ACT_RELEASE);
    }
    if (c < 4) assert(lid_run(&s, &in, &l, in.now + 300) == LID_ACT_RELEASE);
    from = in.now;
    double slept = c == 2 ? 900 : c == 3 || c == 4 ? LID_APART_S : c == 5 ? LID_APART_S - 5 : 0;
    if (slept) { lid_slept(&s, slept); in.now += slept; }
    if (c < 3) lid_run(&s, &in, &l, from + LID_APART_S - (c ? 5 : 10));
    in.chip = 101; assert(c > 3 || lid_run(&s, &in, &l, in.now + 5) == LID_ACT_LOW_POWER);
    in.chip = 60; from = in.now;
    int longer = c == 0 || c == 5;
    assert(lid_run(&s, &in, &l, from + (c == 0 ? 480 : c == 5 ? 240 : 60)) == LID_ACT_NONE && s.level == LID_L1);
    assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RELEASE && (s.cool_wait > 0) == longer);
    in.lid = LID_OPEN; lid_run(&s, &in, &l, in.now + 5); assert(s.armed && !s.cool_wait && !s.ended_at);
    in.lid = LID_CLOSED; in.chip = 101; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_LOW_POWER);
    in.chip = 60; assert(lid_run(&s, &in, &l, in.now + 65) == LID_ACT_RELEASE);
  }
  // a load that comes back at once, whatever time Low Power takes to cool it: as without a display, it never leads to
  // sleep, and L1 comes back a few times, not all the time
  for (int hot = 5; hot < LID_L2_FROM_L1_S; hot += 5) {
    lid_closed(&s, &in, &l); in.external = 1;
    int rounds = 0;
    while (in.now < 6 * 3600) {
      in.avg = 85; assert(lid_run(&s, &in, &l, in.now + 65) == LID_ACT_LOW_POWER); rounds++;
      in.avg = 84; assert(lid_run(&s, &in, &l, in.now + hot) == LID_ACT_NONE);
      in.avg = 60; assert(lid_run(&s, &in, &l, in.now + 2 * LID_COOL_MAX_S) == LID_ACT_RELEASE);
    }
    assert(rounds >= 7 && rounds <= 12);
  }
  // no display, or in doubt: L1 until the lid opens. One that comes later, on a Mac already cool: at once
  lid_at_l1(&s, &in, &l); in.avg = 60;
  assert(lid_run(&s, &in, &l, 75 + 3600) == LID_ACT_NONE && s.level == LID_L1 && s.cooled);
  in.external = 1; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RELEASE && !s.cooled);
  // 60 s in a row, of everything: an average at 80 °C, one not ready, a battery at 38 °C start them over. A reading of
  // 100 °C holds L1 for as long as it lasts
  for (int c = 0; c < 4; c++) {
    lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 60;
    assert(lid_run(&s, &in, &l, 75 + 60) == LID_ACT_NONE);
    LidIn was = in;
    if (c == 0) in.avg = 80;
    if (c == 1) in.avg_ok = 0;
    if (c == 2) in.batt_c = 38;
    if (c == 3) in.chip = 100;
    assert(lid_run(&s, &in, &l, was.now + 5) == LID_ACT_NONE && s.level == LID_L1);
    was.now = in.now; in = was;
    assert(c == 3 || lid_run(&s, &in, &l, was.now + 60) == LID_ACT_NONE);
    assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RELEASE);
  }
  // cool for 60 s with the fans still at their maximum for Low Power, in effect 10 s after it was asked: L1 lasts as long
  lid_closed(&s, &in, &l); in.external = 1; in.chip = 100;
  assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER); in.low = LOW_ASKED; in.chip = 60;
  assert(lid_run(&s, &in, &l, 20) == LID_ACT_NONE); in.low = LOW_ON;
  assert(lid_run(&s, &in, &l, 80) == LID_ACT_NONE && s.cooled && s.full && lid_run(&s, &in, &l, 85) == LID_ACT_RELEASE && !s.full);
  // L1's count goes on past L0: 290 hot seconds and 60 normal ones, then L2 comes after 315 more. It goes back only while
  // normal, and stands still at L0 while hot
  lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 84;
  assert(lid_run(&s, &in, &l, 75 + 290) == LID_ACT_NONE && s.l1_hot == 290); in.avg = 60;
  assert(lid_run(&s, &in, &l, in.now + 65) == LID_ACT_RELEASE && s.l1_hot == 285); in.avg = 85;
  assert(lid_run(&s, &in, &l, in.now + 65) == LID_ACT_LOW_POWER && s.l1_hot == 285); in.avg = 84;
  assert(lid_run(&s, &in, &l, in.now + 310) == LID_ACT_NONE && lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && !strcmp(s.reason, "l1_too_long"));
  lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 84; lid_run(&s, &in, &l, 75 + 290); in.avg = 60;
  assert(lid_run(&s, &in, &l, in.now + 65) == LID_ACT_RELEASE && lid_run(&s, &in, &l, in.now + 90) == LID_ACT_NONE && s.l1_hot == 195 && !s.cooled);
  // a lone peak there with Low Power refused: the normal seconds count from the peak all the same
  in.chip = 100; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_LOW_POWER); in.chip = 60; in.low = LOW_NO; from = in.now;
  assert(lid_run(&s, &in, &l, from + 120) == LID_ACT_NONE && lid_run(&s, &in, &l, from + 125) == LID_ACT_RELEASE);
  assert(lid_run(&s, &in, &l, in.now + 600) == LID_ACT_NONE && s.l1_hot == 0);
  // from five hot minutes at one L1 it ends with the count at 0 (since 27 Dec 2026; before, 500 hot seconds left 495, and
  // the same load again was L2 after 105)
  lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 84;
  assert(lid_run(&s, &in, &l, 75 + 500) == LID_ACT_NONE && s.l1_hot == 500); in.avg = 60; from = in.now;
  assert(lid_run(&s, &in, &l, from + 555) == LID_ACT_NONE && s.level == LID_L1 && lid_run(&s, &in, &l, from + 560) == LID_ACT_RELEASE && s.l1_hot == 0);
  // a sleep starts the 60 s over
  lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 60; lid_run(&s, &in, &l, 75 + 60);
  lid_slept(&s, 3600); in.now += 3600;
  assert(lid_run(&s, &in, &l, in.now + 60) == LID_ACT_NONE && lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RELEASE);
  // the lease ends first: L2 as ever, at L1 and after it
  for (int c = 0; c < 2; c++) {
    lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 60; lid_run(&s, &in, &l, 75 + (c ? 65 : 60)); assert(s.level == (c ? LID_L0 : LID_L1));
    in.lease = in.external = 0; assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && !strcmp(s.reason, "lease_expired"));
  }
  // not armed (the daemon started with the lid closed, or the lid closed again while hot) with Low Power still to give
  // back: on the same conditions, once, and nothing arms
  for (int c = 0; c < 6; c++) {
    memset(&s, 0, sizeof s); in = lid_ready(10); in.lid = LID_CLOSED; in.low_left = in.external = 1;
    if (c == 1) in.external = 0;
    if (c == 2) in.low_left = 0;
    if (c == 3) in.lid = LID_UNKNOWN;
    if (c == 4) in.avg = 80;
    if (c == 5) in.batt = BATT_ODD;
    assert(lid_step(&s, &in, &l) == LID_ACT_NONE && lid_run(&s, &in, &l, 65) == LID_ACT_NONE);
    assert(lid_run(&s, &in, &l, c ? 3600 : 70) == (c ? LID_ACT_NONE : LID_ACT_RELEASE) && !s.regime && !s.armed && s.level == LID_L0);
    if (!c) { in.low_left = 0; assert(lid_run(&s, &in, &l, 3600) == LID_ACT_NONE); }
  }
  lid_at_l1(&s, &in, &l); in.external = 1; in.avg = 84; in.lid = LID_OPEN;
  assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_RESTORE && !s.armed); in.lid = LID_CLOSED; in.low_left = 1;
  assert(lid_run(&s, &in, &l, in.now + 600) == LID_ACT_NONE && !s.regime); in.avg = 60; from = in.now;
  assert(lid_run(&s, &in, &l, from + 60) == LID_ACT_NONE && lid_run(&s, &in, &l, from + 65) == LID_ACT_RELEASE);
}

static void test_lid(void) {
  LidLimits l = lid_limits(90, 0), t = lid_limits(90, 1);
  Lid s; LidIn in;
  // arming wants every condition at once; any one missing keeps it off
  for (int c = 0; c < 15; c++) {
    memset(&s, 0, sizeof s); in = lid_ready(0);
    switch (c) {
    case 0: in.enabled = 0; break;
    case 1: in.on_ac = 0; break;
    case 2: in.lease = 0; break;
    case 3: in.console = 0; break;
    case 4: in.sleep_disabled = 1; break;
    case 5: in.sleep_disabled = -1; break;
    case 6: in.can_assert = 0; break;
    case 7: in.chip_ok = 0; break;
    case 8: in.avg_ok = 0; break;
    case 9: in.batt = BATT_NONE; break;   // a Mac without a battery sensor never arms (K4)
    case 10: in.batt = BATT_ODD; break;
    case 11: in.avg = 80; break;           // the chip under 80 °C
    case 12: in.batt_c = 38; break;        // the battery under 38 °C
    case 13: in.chip = 82; in.avg = 70; break;  // the current reading must be cool too
    case 14: in.max_cooling = 1; break;
    }
    assert(lid_step(&s, &in, &l) == LID_ACT_NONE && !s.armed);
    in.now = 5; in.lid = LID_CLOSED;       // closed without arming: macOS decides, nothing happens
    assert(lid_step(&s, &in, &l) == LID_ACT_NONE && !s.regime && s.level == LID_L0);
  }
  // a lid that cannot be read never starts the regime, and disarms
  memset(&s, 0, sizeof s); in = lid_ready(0);
  assert(lid_step(&s, &in, &l) == LID_ACT_NONE && s.armed);
  in.lid = LID_UNKNOWN; assert(lid_step(&s, &in, &l) == LID_ACT_NONE && !s.armed && !s.regime);
  in.lid = LID_CLOSED; assert(lid_step(&s, &in, &l) == LID_ACT_NONE && !s.regime);
  // in the regime, cool and quiet: nothing for an hour
  lid_closed(&s, &in, &l);
  assert(lid_run(&s, &in, &l, 3600) == LID_ACT_NONE && s.level == LID_L0);
  // L1: the average at 85 °C for 60 s from its first reading there (15 s), not 55
  lid_closed(&s, &in, &l); in.avg = 85;
  assert(lid_run(&s, &in, &l, 70) == LID_ACT_NONE && lid_run(&s, &in, &l, 75) == LID_ACT_LOW_POWER);
  assert(s.level == LID_L1 && !strcmp(s.reason, "average") && !lid_hold_max(&s, LID_CLOSED));
  // L1 hot for ten minutes (80 °C or more): L2, latched
  in.avg = 84;
  assert(lid_run(&s, &in, &l, 75 + 595) == LID_ACT_NONE && lid_run(&s, &in, &l, 75 + 600) == LID_ACT_SLEEP);
  assert(s.level == LID_L2 && s.latched && !strcmp(s.reason, "l1_too_long") && lid_hold_max(&s, LID_CLOSED));
  // the latch holds while the lid stays closed, whatever cools; opening it clears it, and the mode comes back
  in.avg = 50; assert(lid_run(&s, &in, &l, 2000) == LID_ACT_NONE && s.latched && s.level == LID_L2);
  in.lid = LID_OPEN; in.now += 5;
  assert(lid_step(&s, &in, &l) == LID_ACT_RESTORE && !s.latched && s.level == LID_L0 && s.armed && !lid_hold_max(&s, LID_OPEN));
  assert(lid_step(&s, &in, &l) == LID_ACT_NONE);
  // L1 from the battery: two readings at 40 °C, 10 s apart; one alone is not enough
  lid_closed(&s, &in, &l); in.batt_c = 40;
  in.now = 20; in.batt_new = 1; assert(lid_step(&s, &in, &l) == LID_ACT_NONE);
  in.now = 25; in.batt_new = 0; assert(lid_step(&s, &in, &l) == LID_ACT_NONE);
  in.now = 30; in.batt_new = 1; assert(lid_step(&s, &in, &l) == LID_ACT_LOW_POWER && !strcmp(s.reason, "battery"));
  lid_closed(&s, &in, &l); in.batt_c = 40;
  in.now = 20; in.batt_new = 1; lid_step(&s, &in, &l);
  in.batt_c = 39; in.now = 30; assert(lid_step(&s, &in, &l) == LID_ACT_NONE);
  // L1 from the fans: at maximum for 120 s with the chip at 80 °C
  lid_closed(&s, &in, &l); in.fans_max = 1; in.avg = 80;
  assert(lid_run(&s, &in, &l, 15 + 115) == LID_ACT_NONE && lid_run(&s, &in, &l, 15 + 120) == LID_ACT_LOW_POWER);
  assert(!strcmp(s.reason, "fans_at_max"));
  lid_closed(&s, &in, &l); in.fans_max = 1; in.avg = 79;
  assert(lid_run(&s, &in, &l, 10 + 290) == LID_ACT_NONE);
  // L2, each on its own, from L0: at the first reading (15 s), or when its count is done. The spike and the trip go
  // through L1 since 26 Dec 2026 (they were L2 at 20 and 75; the spike is L1 at its first reading): 5 s for Low Power to
  // be in effect and its 60 s come first
  for (int c = 0; c < 15; c++) {
    lid_closed(&s, &in, &l);
    const char *want = NULL;
    double when = 15;
    switch (c) {
    case 0: in.on_ac = 0; want = "unplugged"; break;
    case 1: in.lease = 0; want = "lease_expired"; break;
    case 2: in.console = 0; want = "console_left"; break;
    case 3: in.sleep_disabled = 1; want = "sleep_disabled"; break;
    case 4: in.sleep_disabled = -1; want = "reading_lost"; break;
    case 5: in.chip_ok = 0; want = "reading_lost"; break;
    case 6: in.sensors_failed = 1; want = "reading_lost"; break;
    case 7: in.batt = BATT_ODD; want = "reading_lost"; break;
    case 8: in.lid = LID_UNKNOWN; want = "lid_unknown"; break;
    case 9: in.max_cooling = 1; want = "max_cooling"; break;
    case 10: in.chip = 100; when = 15 + 65; want = "spike"; break;  // twice in a row
    case 11: in.avg = 90; when = 15 + 60 + 65; want = "trip"; break;
    case 12: in.batt_c = 45; when = 30; want = "battery"; break;  // read at 20 and 30
    case 13: in.fans_max = 1; in.avg = 85; when = 15 + 300; want = "fans_at_max"; break;  // L1 comes first, at 75
    case 14: in.enabled = 0; want = "turned_off"; break;
    }
    int act;
    do act = lid_run(&s, &in, &l, when); while (act == LID_ACT_LOW_POWER);
    assert(act == LID_ACT_SLEEP && s.latched && s.level == LID_L2 && !strcmp(s.reason, want) && in.now == when);
  }
  // At 86 °C L1 fires first, then sustained maximum airflow trips L2 below the chosen 90 °C threshold.
  lid_closed(&s, &in, &l); in.fans_max = 1; in.avg = 86;
  assert(lid_run(&s, &in, &l, 75) == LID_ACT_LOW_POWER);
  assert(lid_run(&s, &in, &l, 15 + 295) == LID_ACT_NONE && s.level == LID_L1);
  assert(lid_run(&s, &in, &l, 15 + 300) == LID_ACT_SLEEP && s.level == LID_L2 && !strcmp(s.reason, "fans_at_max"));
  // a reading under the limits does not count: one spike (L1 since 26 Dec 2026, never L2), the trip for 55 s, fans at max
  // 295 s at 85 °C
  lid_closed(&s, &in, &l); in.chip = 100; assert(lid_run(&s, &in, &l, 15) == LID_ACT_LOW_POWER);
  in.chip = 99; assert(lid_run(&s, &in, &l, 100) == LID_ACT_NONE);
  lid_closed(&s, &in, &l); in.avg = 90; assert(lid_run(&s, &in, &l, 70) == LID_ACT_NONE);  // L1 (60 s at 85) waits too
  // a restart of the average (DarkWake) is not a lost reading
  lid_closed(&s, &in, &l); in.avg_ok = 0; assert(lid_run(&s, &in, &l, 600) == LID_ACT_NONE);
  // the trip follows the setting: 80 °C fires where 90 does not
  LidLimits l80 = lid_limits(80, 0);
  // (26 Dec 2026) L1 comes first there too: it was L2 at 75 s
  lid_closed(&s, &in, &l80); in.avg = 80;
  assert(lid_run(&s, &in, &l80, 70) == LID_ACT_NONE && lid_run(&s, &in, &l80, 75) == LID_ACT_LOW_POWER && !strcmp(s.reason, "average"));
  assert(lid_run(&s, &in, &l80, 135) == LID_ACT_NONE && lid_run(&s, &in, &l80, 140) == LID_ACT_SLEEP && !strcmp(s.reason, "trip"));
  // L3 only after the sleep path failed, and only with the battery at 55, at 50 and rising, or Max cooling for 180 s
  lid_closed(&s, &in, &l); in.batt_c = 55;
  assert(lid_run(&s, &in, &l, 30) == LID_ACT_SLEEP && lid_run(&s, &in, &l, 600) == LID_ACT_NONE && s.level == LID_L2);
  in.sleep_l3 = 1; assert(lid_run(&s, &in, &l, 620) == LID_ACT_SHUTDOWN && s.level == LID_L3 && !strcmp(s.reason, "battery"));
  assert(lid_run(&s, &in, &l, 700) == LID_ACT_NONE && s.level == LID_L3);  // once
  lid_closed(&s, &in, &l); in.batt_c = 50; in.sleep_l3 = 1;
  assert(lid_run(&s, &in, &l, 30) == LID_ACT_SLEEP && lid_run(&s, &in, &l, 200) == LID_ACT_NONE);  // 50, not rising
  in.batt_c = 51; assert(lid_run(&s, &in, &l, 220) == LID_ACT_SHUTDOWN && !strcmp(s.reason, "battery_rising"));
  lid_closed(&s, &in, &l); in.max_cooling = 1;
  assert(lid_run(&s, &in, &l, 20) == LID_ACT_SLEEP);
  in.sleep_l3 = 1;
  assert(lid_run(&s, &in, &l, 15 + 175) == LID_ACT_NONE && lid_run(&s, &in, &l, 15 + 180) == LID_ACT_SHUTDOWN);
  assert(!strcmp(s.reason, "max_cooling"));
  // L2, the sleep goes through, the Mac wakes with the lid still closed and hot: a new try at once; when it fails, L3
  SleepTry w = {0};
  lid_closed(&s, &in, &l); in.batt_c = 55;
  assert(lid_run(&s, &in, &l, 30) == LID_ACT_SLEEP && in.sleep_asking && lid_run(&s, &in, &l, 60) == LID_ACT_NONE);
  sleep_start(&w, TRY_HEAT, in.now); assert(sleep_due(&w, in.now) == SLEEP_NORMAL); sleep_returned(&w, SLEEP_ACCEPTED, in.now);
  sleep_went(&w); in.sleep_asking = sleep_asking(&w); in.sleep_l3 = sleep_l3_ready(&w);
  assert(!in.sleep_asking && !in.sleep_l3 && s.level == LID_L2);
  in.now += 3600;
  assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && s.level == LID_L2 && !strcmp(s.reason, "battery"));
  sleep_start(&w, TRY_HEAT, in.now);
  for (double at = in.now; !sleep_l3_ready(&w) && at < in.now + 60; at += 5)
    if (sleep_due(&w, at) != SLEEP_NONE) sleep_returned(&w, SLEEP_REFUSED, at);
  in.sleep_asking = sleep_asking(&w); in.sleep_l3 = sleep_l3_ready(&w);
  assert(in.sleep_asking && lid_run(&s, &in, &l, in.now + 30) == LID_ACT_SHUTDOWN && s.level == LID_L3);
  assert(lid_run(&s, &in, &l, in.now + 600) == LID_ACT_NONE);  // L3 asks no more sleeps
  // hot, for a sleep asked for another reason: every heat limit of L2 and Max cooling, not before each one's time; the
  // reason stays the trip's. A sleep starts the times over; the lid open ends it
  static const struct { int fans_max, max_cooling; float chip, avg, batt; double after; } hot[] = {
    {0, 0, 60, 60, 45, 15}, {0, 0, 100, 60, 31, 10}, {0, 0, 60, 90, 31, 65}, {0, 1, 60, 60, 31, 5}, {1, 0, 60, 85, 31, 305}};
  for (size_t i = 0; i < sizeof hot / sizeof *hot; i++) {
    lid_closed(&s, &in, &l); in.lease = 0;
    assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_SLEEP && !strcmp(s.reason, "lease_expired") && !s.hot);
    assert(lid_run(&s, &in, &l, in.now + 600) == LID_ACT_NONE && !s.hot);
    in.fans_max = hot[i].fans_max; in.max_cooling = hot[i].max_cooling;
    in.chip = hot[i].chip; in.avg = hot[i].avg; in.batt_c = hot[i].batt;
    double from = in.now;
    while (!s.hot && in.now < from + 1000) assert(lid_run(&s, &in, &l, in.now + 5) == LID_ACT_NONE);
    assert(in.now - from <= hot[i].after && in.now - from >= hot[i].after - 10);
    assert(s.level == LID_L2 && !strcmp(s.reason, "lease_expired"));
    in.max_cooling = 0; in.chip = in.avg = 60; in.batt_c = 31;
    lid_slept(&s, 60); lid_run(&s, &in, &l, in.now + 5); assert(!s.hot && s.level == LID_L2);
    in.max_cooling = 1; lid_run(&s, &in, &l, in.now + 5); assert(s.hot);
    in.lid = LID_OPEN; assert(lid_step(&s, &in, &l) == LID_ACT_RESTORE && !s.hot);
  }
  // after the wake a lid that cannot be read is not closed: no new try; once it reads closed again, the try
  lid_closed(&s, &in, &l); in.batt_c = 55;
  assert(lid_run(&s, &in, &l, 30) == LID_ACT_SLEEP);
  in.sleep_asking = 0; in.lid = LID_UNKNOWN; assert(lid_run(&s, &in, &l, 300) == LID_ACT_NONE && s.level == LID_L2);
  in.lid = LID_CLOSED; assert(lid_run(&s, &in, &l, 305) == LID_ACT_SLEEP);
  in.sleep_asking = in.sleep_l3 = 0;
  // a sleep: the timers start over and L1 keeps its count; level, latch, regime and reason stay. The Mac stays at 84 °C:
  // since 25 Dec 2026 only hot time counts, and at the 60 °C it had here it would stay awake
  lid_closed(&s, &in, &l); in.avg = 85;
  assert(lid_run(&s, &in, &l, 90) == LID_ACT_LOW_POWER && s.level == LID_L1);
  in.avg = 84; lid_run(&s, &in, &l, in.now + 100);
  assert(s.l1_hot == 100);
  lid_slept(&s, 3600); in.now += 3600;
  assert(s.l1_hot == 100 && s.level == LID_L1 && s.regime && !s.latched && !strcmp(s.reason, "average"));
  double l1_woke = in.now;
  assert(lid_run(&s, &in, &l, l1_woke + 495) == LID_ACT_NONE && lid_run(&s, &in, &l, l1_woke + 500) == LID_ACT_SLEEP);
  assert(!strcmp(s.reason, "l1_too_long"));
  lid_closed(&s, &in, &l); in.avg = 95; in.fans_max = 1;
  assert(lid_run(&s, &in, &l, in.now + 50) == LID_ACT_NONE && s.avg_since && s.trip_since && s.fans_since && s.fans_hot_since);
  lid_slept(&s, 2); in.now += 2;
  assert(!s.avg_since && !s.trip_since && !s.fans_since && !s.fans_hot_since && !s.over_since && !s.l1_last);
  assert(lid_run(&s, &in, &l, in.now + 60) == LID_ACT_NONE && lid_run(&s, &in, &l, in.now + 10) != LID_ACT_NONE);
  lid_closed(&s, &in, &l); in.max_cooling = 1;
  assert(lid_run(&s, &in, &l, 20) == LID_ACT_SLEEP);
  in.sleep_l3 = 1; lid_run(&s, &in, &l, in.now + 100);
  lid_slept(&s, 3600); in.now += 3600;
  assert(s.level == LID_L2 && s.latched && lid_hold_max(&s, LID_CLOSED) && !strcmp(s.reason, "max_cooling"));
  double woke = in.now;
  assert(lid_run(&s, &in, &l, woke + 180) == LID_ACT_NONE && lid_run(&s, &in, &l, woke + 190) == LID_ACT_SHUTDOWN);
  // R6's low limits: L1 at a battery of 30 °C, L2 at 31 °C or an average of 60 °C, L3 at 32 °C
  assert(t.l1_batt == 30 && t.l2_batt == 31 && t.l2_trip == 60 && t.l3_batt == 32 && t.arm_batt == l.arm_batt);
  lid_closed(&s, &in, &t); in.batt_c = 30; assert(lid_run(&s, &in, &t, 30) == LID_ACT_LOW_POWER);
  in.batt_c = 31; assert(lid_run(&s, &in, &t, 60) == LID_ACT_SLEEP && !strcmp(s.reason, "battery"));
  in.batt_c = 32; in.sleep_l3 = 1; assert(lid_run(&s, &in, &t, 90) == LID_ACT_SHUTDOWN);
  lid_closed(&s, &in, &t); in.avg = 60; in.low = LOW_NO;  // the dev build has no Low Power to wait for
  assert(lid_run(&s, &in, &t, 70) == LID_ACT_SLEEP && !strcmp(s.reason, "trip"));
  // the fans: in the regime Apple and Moderate run the aggressive curve, Aggressive stays; outside, nothing changes
  assert(lid_profile(P_APPLE, 1) == P_AGGRESSIVE && lid_profile(P_MODERATE, 1) == P_AGGRESSIVE && lid_profile(P_AGGRESSIVE, 1) == P_AGGRESSIVE);
  assert(lid_profile(P_APPLE, 0) == P_APPLE && lid_profile(P_MODERATE, 0) == P_MODERATE);
  // lid_act only raises: every act becomes the maximum from L2, and the maximum is never lowered
  for (int a = ACT_APPLE; a <= ACT_MANUAL; a++) assert(lid_act(a, 1) == ACT_MAX && lid_act(a, 0) == a);
  // the regime goes to decide() as DarkWake does: manual and quiet suspended, Max cooling and failed sensors still win
  Manual m = {0}; State st; double now = 0; int ended = EV_NONE;
  start(&st, &AGGRESSIVE, now); warm_up(&st, 70, &now);
  manual_on(&m, 20, 0, now, 0);
  assert(decide(&m, &st, 1, 1, 1, now, &ended) == ACT_CURVE && m.active);
  st.emergency = 1; assert(lid_act(decide(&m, &st, 1, 1, 1, now, &ended), 0) == ACT_MAX);
  st.emergency = 0; st.fails = MAX_FAILS; assert(lid_act(decide(&m, &st, 1, 1, 1, now, &ended), 0) == ACT_MAX);
  // D6: the heat rule lets go in the regime only with the lid closed and no external display
  lid_closed(&s, &in, &l);
  assert(lid_heat_released(&s, LID_CLOSED, 0) && !lid_heat_released(&s, LID_CLOSED, 1) && !lid_heat_released(&s, LID_UNKNOWN, 0));
  memset(&s, 0, sizeof s); assert(!lid_heat_released(&s, LID_CLOSED, 0));
  // Low Power gives way with the lid open, under 80 °C and a battery under 38 °C (or none)
  assert(lid_restore_due(LID_OPEN, 1, 79, BATT_OK, 37) && lid_restore_due(LID_OPEN, 1, 79, BATT_NONE, 0));
  assert(!lid_restore_due(LID_CLOSED, 1, 60, BATT_OK, 30) && !lid_restore_due(LID_UNKNOWN, 1, 60, BATT_OK, 30));
  assert(!lid_restore_due(LID_OPEN, 1, 80, BATT_OK, 30) && !lid_restore_due(LID_OPEN, 1, 60, BATT_OK, 38));
  assert(!lid_restore_due(LID_OPEN, 0, 60, BATT_OK, 30) && !lid_restore_due(LID_OPEN, 1, 60, BATT_ODD, 30));
}

static void test_sleep_clocks(void) {
  SleepClock before = {200, 100};
  assert(!sleep_gap(before, (SleepClock){600, 500}));
  assert(!sleep_gap(before, (SleepClock){201.328, 101}));
  assert(!sleep_gap(before, (SleepClock){201.5, 101}));
  assert(sleep_gap(before, (SleepClock){202, 101}) == 1);
  assert(sleep_gap(before, (SleepClock){315, 105}) == 110);
  assert(sleep_wait(9.99, 1) == WAIT_FOR_WAKE && sleep_wait(10, 1) == CHECK_DARK);
  assert(sleep_wait(10, 0) == WAIT_FOR_WAKE && sleep_wait(59.99, 0) == WAIT_FOR_WAKE);
  assert(sleep_wait(60, 0) == RESUME_TIMEOUT && sleep_wait(61, 1) == RESUME_TIMEOUT);
  assert(dark_on_ac(0, 9) && !dark_on_ac(1, 9) && !dark_on_ac(-1, 9));
  assert(!dark_on_ac(0, 15) && !dark_on_ac(0, -1) && !dark_on_ac(0, 0));
  State s = {.c = &MODERATE, .avg = 102, .level = 5, .warm = WARM, .last_down = 10, .low_since = 20,
             .cool = 1, .land = 1, .hot = 1, .rising = 1, .emergency = 1, .fails = MAX_FAILS};
  restart_curve(&s, 30);
  assert(!s.avg && !s.warm && !s.low_since && !s.cool && !s.land && !s.last_down && !s.hot && !s.rising);
  assert(step(&s, -1, 30) == LEVEL_MAX && step(&s, 101, 31) == LEVEL_MAX);
  for (int i = 1; i < WARM; i++) step(&s, 50, 31 + i);
  assert(!s.emergency && s.avg < 61 && s.level == 0);
}

static void test_sleep_path(void) {
  SleepTry t = {0};
  assert(sleep_due(&t, 100) == SLEEP_NONE);  // nothing wanted
  // the ladder's heat: plain at once; accepted and asleep: no second try (the caller ends the try at sleep)
  sleep_start(&t, TRY_HEAT, 100);
  assert(sleep_due(&t, 100) == SLEEP_NORMAL && t.tries == 1);
  sleep_returned(&t, SLEEP_ACCEPTED, 100);
  assert(sleep_due(&t, 114) == SLEEP_NONE && !sleep_l3_ready(&t));
  // still awake 15 s later: thermal from here on. The plain failure does not count: L3 at 45 s, after two thermal ones
  assert(sleep_due(&t, 115) == SLEEP_THERMAL && t.fails == 1 && !sleep_l3_ready(&t));
  sleep_returned(&t, SLEEP_ACCEPTED, 115);
  assert(sleep_due(&t, 130) == SLEEP_THERMAL && t.fails == 2 && !sleep_l3_ready(&t));
  sleep_returned(&t, SLEEP_ACCEPTED, 130);
  assert(sleep_due(&t, 145) == SLEEP_THERMAL && t.fails == 3 && sleep_l3_ready(&t));
  // the guard: thermal from the first request, so L3 after 30 s of requests accepted and dropped
  sleep_start(&t, TRY_THERMAL, 200);
  assert(sleep_due(&t, 200) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_ACCEPTED, 200);
  assert(sleep_due(&t, 214) == SLEEP_NONE && sleep_due(&t, 215) == SLEEP_THERMAL && !sleep_l3_ready(&t));
  sleep_returned(&t, SLEEP_ACCEPTED, 215);
  assert(sleep_due(&t, 230) == SLEEP_THERMAL && sleep_l3_ready(&t));
  // another reason than heat: plain for as long as it lasts, and its failures never make L3 possible
  sleep_start(&t, TRY_PLAIN, 1000);
  for (double now = 1000; now <= 1300; now += SLEEP_VERIFY) {
    assert(sleep_due(&t, now) == SLEEP_NORMAL && !sleep_l3_ready(&t));
    sleep_returned(&t, now < 1150 ? SLEEP_ACCEPTED : SLEEP_REFUSED, now);
  }
  // then the Mac gets hot: thermal at the next request, never sooner, and L3 after two of those failed
  sleep_heat(&t);
  assert(sleep_due(&t, 1314) == SLEEP_NONE && sleep_due(&t, 1315) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_ACCEPTED, 1315);
  assert(sleep_due(&t, 1330) == SLEEP_THERMAL && !sleep_l3_ready(&t)); sleep_returned(&t, SLEEP_REFUSED, 1330);
  assert(sleep_l3_ready(&t));
  // hot before the first request: that one is plain, as any heat try's; the guard's try stays as it is; no try, nothing
  sleep_start(&t, TRY_PLAIN, 1000); sleep_heat(&t);
  assert(sleep_due(&t, 1000) == SLEEP_NORMAL); sleep_returned(&t, SLEEP_ACCEPTED, 1000); assert(sleep_due(&t, 1015) == SLEEP_THERMAL);
  sleep_start(&t, TRY_THERMAL, 1000); sleep_heat(&t); assert(sleep_due(&t, 1000) == SLEEP_THERMAL);
  sleep_went(&t); sleep_heat(&t); assert(!sleep_asking(&t) && sleep_due(&t, 1000) == SLEEP_NONE);
  // the wake drops the try and what it had failed; the new one starts over and still gets to L3
  sleep_start(&t, TRY_PLAIN, 1000); assert(sleep_due(&t, 1000) == SLEEP_NORMAL); sleep_heat(&t);
  assert(sleep_due(&t, 1015) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1015);
  sleep_went(&t); sleep_start(&t, TRY_PLAIN, 1020);
  assert(sleep_due(&t, 1020) == SLEEP_NORMAL && !sleep_l3_ready(&t)); sleep_returned(&t, SLEEP_REFUSED, 1020); sleep_heat(&t);
  assert(sleep_due(&t, 1035) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1035); assert(!sleep_l3_ready(&t));
  assert(sleep_due(&t, 1050) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1050); assert(sleep_l3_ready(&t));
  // refused thermal calls fail at once; two of them more than 90 s apart are not enough
  sleep_start(&t, TRY_THERMAL, 1000);
  assert(sleep_due(&t, 1000) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1000);
  assert(sleep_due(&t, 1091) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1091);
  assert(!sleep_l3_ready(&t) && t.fails == 2);
  assert(sleep_due(&t, 1106) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1106);
  assert(sleep_l3_ready(&t));
  // not permitted: L3 possible at the first answer, whatever the request's reason
  for (int heat = TRY_THERMAL; heat >= TRY_PLAIN; heat--) {
    sleep_start(&t, heat, 1000);
    assert(sleep_due(&t, 1000) == (heat == TRY_THERMAL ? SLEEP_THERMAL : SLEEP_NORMAL) && !sleep_l3_ready(&t));
    sleep_returned(&t, SLEEP_NOT_PERMITTED, 1000);
    assert(sleep_l3_ready(&t));
  }
  // a bounce drops what came before it, a sleep not permitted too, and counts as one failure
  sleep_bounced(&t, 1010);
  assert(!sleep_l3_ready(&t) && sleep_asking(&t) && !t.pending && t.first == 1000);
  // then a thermal refusal within 90 s (never a plain one), or another bounce, makes L3 possible again; more than 90 s
  // apart they do not. A plain try's bounces count too: macOS did start that sleep
  assert(sleep_due(&t, 1015) == SLEEP_NORMAL); sleep_returned(&t, SLEEP_REFUSED, 1015); assert(!sleep_l3_ready(&t));
  sleep_heat(&t);
  assert(sleep_due(&t, 1030) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_REFUSED, 1030); assert(sleep_l3_ready(&t));
  sleep_bounced(&t, 1030); assert(sleep_l3_ready(&t));
  sleep_bounced(&t, 1121); assert(!sleep_l3_ready(&t));
  sleep_bounced(&t, 1200); assert(sleep_l3_ready(&t));
  // an accepted try that bounced is one failure, not two; with no try there is nothing to count
  sleep_start(&t, TRY_THERMAL, 1000);
  assert(sleep_due(&t, 1000) == SLEEP_THERMAL); sleep_returned(&t, SLEEP_ACCEPTED, 1000); sleep_bounced(&t, 1002);
  assert(sleep_due(&t, 1015) == SLEEP_THERMAL && t.fails == 1 && !sleep_l3_ready(&t));
  sleep_went(&t); sleep_bounced(&t, 1020);
  assert(!sleep_asking(&t) && !t.fails && !t.bounced);
  // the L3 record: always L3_RECORD bytes, one line, whatever the reason
  char rec[L3_RECORD], big[400];
  l3_record(rec, 1765600000, "battery");
  assert(!memcmp(rec, "shutdown 1765600000 battery ", 28) && rec[L3_RECORD - 1] == '\n' && !memchr(rec, 0, L3_RECORD));
  memset(big, 'x', sizeof big - 1); big[sizeof big - 1] = 0; big[3] = ' '; big[4] = '/';
  l3_record(rec, 1765600000, big);
  assert(rec[L3_RECORD - 1] == '\n' && rec[L3_RECORD - 2] == 'x' && !memchr(rec, 0, L3_RECORD) && !memchr(rec, '/', L3_RECORD));
  assert(memchr(rec, '\n', L3_RECORD) == rec + L3_RECORD - 1);
  l3_record(rec, 0, NULL);
  assert(!memcmp(rec, "shutdown 0  ", 12) && rec[L3_RECORD - 1] == '\n');
}

static GuardIn guard_hot(double now) {
  return (GuardIn){.now = now, .lid = LID_CLOSED, .others = 1, .enabled = 1, .avg_ok = 1, .avg = 60,
                   .batt = BATT_OK, .batt_new = 1, .batt_c = 30};
}
static int guard_run(Guard *g, GuardIn *in, const LidLimits *l, double until) {
  int act = GUARD_NONE;
  while (in->now < until && act == GUARD_NONE) {
    in->now += 5; in->batt_new = (long long)in->now % BATT_EVERY == 0;
    act = guard_step(g, in, l);
    in->answer = ANSWER_NONE;
  }
  if (act == GUARD_SLEEP) in->sleep_asking = 1;  // as the caller does: sleep_start
  return act;
}

static void test_guard(void) {
  LidLimits l = lid_limits(90, 0);
  Guard g = {0}; GuardIn in;
  // it acts only with the lid closed, the Mac awake because of others, no external display, and the guard on
  for (int c = 0; c < 5; c++) {
    memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 95;
    if (c == 0) in.lid = LID_OPEN;
    if (c == 1) in.lid = LID_UNKNOWN;
    if (c == 2) in.others = 0;
    if (c == 3) in.external = 1;
    if (c == 4) in.enabled = 0;
    assert(guard_run(&g, &in, &l, 600) == GUARD_NONE && g.acted == GUARD_NONE);
  }
  // it asks at 85 °C for 60 s; unanswered, Low Power 20 s later; then sleep at 90 °C
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 85;
  assert(guard_run(&g, &in, &l, 60) == GUARD_NONE && guard_run(&g, &in, &l, 65) == GUARD_ASK && !strcmp(g.reason, "average"));
  assert(guard_run(&g, &in, &l, 80) == GUARD_NONE && guard_run(&g, &in, &l, 85) == GUARD_LOW_POWER);
  assert(guard_run(&g, &in, &l, 600) == GUARD_NONE);
  in.avg = 90; assert(guard_run(&g, &in, &l, 610) == GUARD_SLEEP && !strcmp(g.reason, "average"));
  // The unanswered question stays open after Low Power, so a late answer can still request sleep.
  g = (Guard){0}; in = guard_hot(0); in.avg = 85;
  assert(guard_run(&g, &in, &l, 65) == GUARD_ASK && guard_run(&g, &in, &l, 85) == GUARD_LOW_POWER && guard_asking(&g));
  in.answer = ANSWER_SLEEP;
  assert(guard_run(&g, &in, &l, 90) == GUARD_SLEEP && !guard_asking(&g));
  // the battery: asks at 40 °C, sleeps at 45 °C, two readings each
  memset(&g, 0, sizeof g); in = guard_hot(0); in.batt_c = 40;
  assert(guard_run(&g, &in, &l, 30) == GUARD_NONE && guard_run(&g, &in, &l, 35) == GUARD_ASK && !strcmp(g.reason, "battery"));
  in.batt_c = 45; assert(guard_run(&g, &in, &l, 50) == GUARD_SLEEP && !strcmp(g.reason, "battery"));
  // the answer "sleep" sleeps at once
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 86;
  assert(guard_run(&g, &in, &l, 65) == GUARD_ASK);
  in.answer = ANSWER_SLEEP; in.now += 5; assert(guard_step(&g, &in, &l) == GUARD_SLEEP && !strcmp(g.reason, "answer"));
  // "keep": no Low Power, no sleep at 95 °C, until the lid opens; but the battery limits always count
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 86;
  assert(guard_run(&g, &in, &l, 65) == GUARD_ASK);
  in.answer = ANSWER_KEEP; in.now += 5; assert(guard_step(&g, &in, &l) == GUARD_NONE && g.held);
  in.avg = 95; assert(guard_run(&g, &in, &l, 3600) == GUARD_NONE);
  in.max_cooling = 1; in.sleep_l3 = 1; assert(guard_run(&g, &in, &l, 3600 + 300) == GUARD_NONE);
  in.max_cooling = 0; in.sleep_l3 = 0;
  in.batt_c = 40; assert(guard_run(&g, &in, &l, 3600 + 320) == GUARD_LOW_POWER && !strcmp(g.reason, "battery"));
  in.answer = ANSWER_SLEEP;
  assert(guard_run(&g, &in, &l, 3600 + 325) == GUARD_NONE && !guard_asking(&g));
  in.batt_c = 45; assert(guard_run(&g, &in, &l, 3600 + 350) == GUARD_SLEEP && !strcmp(g.reason, "battery"));
  in.batt_c = 55; in.sleep_l3 = 1; assert(guard_run(&g, &in, &l, 3600 + 380) == GUARD_SHUTDOWN && !strcmp(g.reason, "battery"));
  // the lid opens: everything starts over, "keep" included
  in.lid = LID_OPEN; in.now += 5; assert(guard_step(&g, &in, &l) == GUARD_NONE && !g.held && g.acted == GUARD_NONE);
  // an answer that came before any question changes nothing
  memset(&g, 0, sizeof g); in = guard_hot(0); in.answer = ANSWER_SLEEP;
  in.now = 5; assert(guard_step(&g, &in, &l) == GUARD_NONE && g.acted == GUARD_NONE);
  // L3 after a failed sleep, as the ladder's: Max cooling for 180 s
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 90;
  assert(guard_run(&g, &in, &l, 35) == GUARD_SLEEP);
  in.max_cooling = 1; in.sleep_l3 = 1;
  assert(guard_run(&g, &in, &l, 35 + 180) == GUARD_NONE && guard_run(&g, &in, &l, 35 + 185) == GUARD_SHUTDOWN);
  // With the lid closed and hot, macOS gets 30 s to sleep, and the guard needs a valid average.
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 90;
  assert(guard_run(&g, &in, &l, 30) == GUARD_NONE);
  in.avg_ok = 0; assert(guard_run(&g, &in, &l, 40) == GUARD_NONE);
  in.avg_ok = 1; assert(guard_run(&g, &in, &l, 45) == GUARD_SLEEP);
  // Failed sleep stops after an uninterrupted minute at normal temperatures. The earlier question stays closed.
  for (int low = 0; low < 2; low++) {
    g = (Guard){.acted = GUARD_SLEEP, .closed_since = 1};
    in = guard_hot(45); in.sleep_asking = 1; in.normal = 1; in.low_power = low;
    assert(guard_run(&g, &in, &l, 105) == GUARD_NONE);
    assert(guard_run(&g, &in, &l, 110) == GUARD_COOLED && g.acted == (low ? GUARD_LOW_POWER : GUARD_NONE) && !guard_asking(&g));
    in.avg = 90; in.normal = in.sleep_asking = 0;
    assert(guard_run(&g, &in, &l, 115) == GUARD_SLEEP);
  }
  // cooling down before the question goes out: nothing; the other app letting go: it starts over
  memset(&g, 0, sizeof g); in = guard_hot(0); in.avg = 86;
  assert(guard_run(&g, &in, &l, 55) == GUARD_NONE);
  in.avg = 84; assert(guard_run(&g, &in, &l, 600) == GUARD_NONE);
  in.avg = 86; assert(guard_run(&g, &in, &l, 660) == GUARD_NONE && guard_run(&g, &in, &l, 665) == GUARD_ASK);
  in.others = 0; in.now += 5; assert(guard_step(&g, &in, &l) == GUARD_NONE && g.acted == GUARD_NONE);
  // Yielding the sleep path cancels the old escalation, including both battery samples.
  for (int c = 0; c < 3; c++) {
    g = (Guard){.acted = GUARD_SLEEP, .held = 1, .b = {55, 55, 2}};
    in = guard_hot(100);
    if (c == 0) in.lid = LID_UNKNOWN;
    if (c == 1) in.external = 1;
    if (c == 2) in.enabled = 0;
    assert(guard_step(&g, &in, &l) == GUARD_NONE && g.acted == GUARD_NONE && g.held && !g.b.n);
  }
  // The dev ceiling is separate from the user's ladder threshold.
  l = lid_limits(80, 1); g = (Guard){0}; in = guard_hot(0); in.batt_c = 25; in.avg = 55;
  assert(guard_run(&g, &in, &l, 60) == GUARD_NONE && guard_run(&g, &in, &l, 65) == GUARD_ASK);
  in.avg = 60; assert(guard_run(&g, &in, &l, 70) == GUARD_SLEEP);
}

static void test_settings(void) {
  Settings s; char buf[512];
  settings_parse("", &s);
  assert(s.lid_guard && s.lid_guard_saved[0] == -1 && s.lid_guard_saved[1] == -1);
  assert(s.profile[0] == P_MODERATE && s.profile[1] == P_MODERATE && s.keep_awake == KEEP_AWAKE_DEFAULT);  // the safeguards apply on battery too
  assert(s.saved_powermode[0] == -1 && s.saved_powermode[1] == -1);
  settings_parse("profile_ac=aggressive\nprofile_battery=low-power\nkeep_awake=0\nsaved_powermode_ac=2\n"
                 "saved_powermode_battery=0\n", &s);
  assert(s.profile[0] == P_AGGRESSIVE && s.profile[1] == P_APPLE && !s.keep_awake);
  assert(s.lid_guard && s.lid_guard_saved[0] == -1 && s.lid_guard_saved[1] == -1);
  assert(s.saved_powermode[0] == 2 && s.saved_powermode[1] == -1 && s.user_powermode[1] == 1);
  assert(settings_format(buf, sizeof buf, &s) > 0);
  Settings back; settings_parse(buf, &back);
  assert(!memcmp(&s, &back, sizeof s) && settings_format(buf, 20, &s) == -1);
  // invalid lines, unknown keys, out-of-range values, a very long line, last line without a newline
  char junk[600] = "profile_ac=turbo\nkeep_awake=2\nsaved_powermode_ac=3\nsaved_powermode_battery=-2\nnonsense\n=x\nfoo=bar\n";
  size_t n = strlen(junk);
  memset(junk + n, 'x', 400); strcpy(junk + n + 400, "\nprofile_battery=high-power");
  settings_parse(junk, &s);
  assert(s.profile[0] == P_MODERATE && s.profile[1] == P_APPLE && s.keep_awake == KEEP_AWAKE_DEFAULT);
  assert(s.saved_powermode[0] == -1 && s.saved_powermode[1] == -1);
  settings_parse("keep_awake=0 \nprofile_ac= apple\n", &s);  // no spaces tolerated
  assert(s.keep_awake == KEEP_AWAKE_DEFAULT && s.profile[0] == P_MODERATE);
  // The mode chosen with "energy-mode" has its own two keys, -1 when missing.
  assert(s.user_powermode[0] == -1 && s.user_powermode[1] == -1);
  settings_parse("user_powermode_ac=2\nuser_powermode_battery=0\nsaved_powermode_ac=1\n", &s);
  assert(s.user_powermode[0] == 2 && s.user_powermode[1] == 0 && s.saved_powermode[0] == 1 && s.saved_powermode[1] == -1);
  assert(settings_format(buf, sizeof buf, &s) > 0 && strstr(buf, "saved_powermode_battery=-1\nuser_powermode_ac=2\nuser_powermode_battery=0\n"));
  settings_parse("user_powermode_ac=3\nuser_powermode_battery=x\n", &s);
  assert(s.user_powermode[0] == -1 && s.user_powermode[1] == -1);
  // the durable pending flag accepts only 0 and 1
  assert(!s.pending[0] && !s.pending[1]);
  settings_parse("pending_powermode_battery=1\npending_powermode_ac=2\n", &s);
  assert(!s.pending[0] && s.pending[1] == 1);
  assert(settings_format(buf, sizeof buf, &s) > 0 && strstr(buf, "user_powermode_battery=-1\npending_powermode_ac=0\npending_powermode_battery=1\n"));
  settings_parse(buf, &back);
  assert(!memcmp(&s, &back, sizeof s));
  // the call's mode (8 Dec): -1 when missing, as in the files of older daemons; only Automatic and Low Power
  assert(s.call_powermode[0] == -1 && s.call_powermode[1] == -1);
  settings_parse("call_powermode_ac=1\ncall_powermode_battery=0\nsaved_powermode_ac=2\n", &s);
  assert(s.call_powermode[0] == 1 && s.call_powermode[1] == 0 && s.saved_powermode[0] == 2);
  assert(settings_format(buf, sizeof buf, &s) > 0 && strstr(buf, "pending_powermode_battery=0\ncall_powermode_ac=1\ncall_powermode_battery=0\n"));
  settings_parse(buf, &back);
  assert(!memcmp(&s, &back, sizeof s));
  settings_parse("call_powermode_ac=2\ncall_powermode_battery=01\n", &s);
  assert(s.call_powermode[0] == -1 && s.call_powermode[1] == -1);
  settings_parse("profile_ac=high-power\ncall_powermode_ac=1\nsaved_powermode_ac=2\n", &s);  // a retired profile drops both
  assert(s.call_powermode[0] == -1 && s.saved_powermode[0] == -1 && s.user_powermode[0] == 2);
  // the longest file still fits the daemon's buffer
  Settings big = {{P_AGGRESSIVE, P_AGGRESSIVE}, 1, {-1, -1}, {-1, -1}, {1, 1}, {-1, -1}, 1, 85, 2, 0, {2, 0}};
  assert(settings_format(buf, sizeof buf, &big) > 0 && settings_format(buf, sizeof buf, &big) < 512 - 64);
  settings_parse(buf, &back);
  assert(!memcmp(&big, &back, sizeof big));
  // the rpm in the log: values no fan reaches never write past the buffer, and are not speeds
  struct { char text[80]; char guard[8]; } rp;
  float wild[FAN_MAX_COUNT], fine[FAN_MAX_COUNT] = {1200, 1300, -1, 0, 0, 0, 0, 0, 0, 0};
  for (int f = 0; f < FAN_MAX_COUNT; f++) wild[f] = 1e30f;
  memset(&rp, 'G', sizeof rp);
  rpm_text(rp.text, sizeof rp.text, wild, FAN_MAX_COUNT);
  assert(strlen(rp.text) < sizeof rp.text && !memcmp(rp.guard, "GGGGGGGG", 8));
  rpm_text(rp.text, sizeof rp.text, fine, 1);
  assert(!strcmp(rp.text, "1200/1300"));
  rpm_text(rp.text, sizeof rp.text, fine, 3);
  assert(!strcmp(rp.text, "1200/1300/-1"));
  rpm_text(rp.text, 7, fine, 3);
  assert(!strcmp(rp.text, "1200"));
  assert(rpm_plausible(0) && rpm_plausible(7000) && !rpm_plausible(-1) && !rpm_plausible(1e30f) && !rpm_plausible(NAN) && !rpm_plausible(INFINITY));

  int mode[2], top[2];
  parse_powermode("Battery Power:\n Sleep On Power Button 1\n powermode            1\n sleep                1\n"
                  "AC Power:\n sleep                0\n powermode            2\n", mode, top);
  assert(mode[0] == 2 && mode[1] == 1 && top[0] == 2 && top[1] == 2);
  // A charger with only lowpowermode is a source without High Power (9 Dec 2026). This used to assert mode[0] == -1
  // ("the line is missing: not known"): on a Mac without High Power macOS has no powermode at all, only lowpowermode,
  // so the energy mode was never known there and Settings could not set it. lowpowermode 1 is Low Power, 1 in
  // powermode's numbers too. A line outside the two sections still counts for neither.
  parse_powermode("Battery Power:\n sleep 1\n powermode 0\nAC Power:\n sleep 0\n lowpowermode 1\nSystem-wide power settings:\n powermode 2\n", mode, top);
  assert(mode[0] == 1 && mode[1] == 0 && top[0] == 1 && top[1] == 2);
  // The maintainer's MacBookPro18,1 (16" M1 Pro, macOS 27.2), as pmset -g custom prints it: both sources lowpowermode only
  parse_powermode("Battery Power:\n lowpowermode         0\n standby              1\n powernap             1\n"
                  "AC Power:\n lowpowermode         0\n womp                 1\n", mode, top);
  assert(mode[0] == 0 && mode[1] == 0 && top[0] == 1 && top[1] == 1);
  // Both lines in a section: a Mac with High Power, powermode wins before or after the other line
  parse_powermode("AC Power:\n lowpowermode 1\n powermode 2\nBattery Power:\n powermode 0\n lowpowermode 1\n", mode, top);
  assert(mode[0] == 2 && mode[1] == 0 && top[0] == 2 && top[1] == 2);
  // lowpowermode has no High Power: a 2 there, or anything but 0 and 1, is not a reading
  parse_powermode("AC Power:\n lowpowermode 2\nBattery Power:\n lowpowermode -1\n lowpowermode x\n", mode, top);
  assert(mode[0] == -1 && mode[1] == -1 && top[0] == -1 && top[1] == -1);
  // Mac without a battery; absurd values ignored. A powermode line is a Mac with High Power whatever its value (it used
  // to be top -1 here): the mode is unknown, and its kind still says powermode
  parse_powermode("AC Power:\n powermode 7\n powermode x\n", mode, top);
  assert(mode[0] == -1 && mode[1] == -1 && top[0] == 2 && top[1] == -1);
  // ... so a powermode it cannot read never falls back to lowpowermode's value, before or after it (review, 9 Dec)
  parse_powermode("AC Power:\n lowpowermode 1\n powermode 3\nBattery Power:\n powermode\n lowpowermode 0\n", mode, top);
  assert(mode[0] == -1 && mode[1] == -1 && top[0] == 2 && top[1] == 2);
  // The last line with a value read wins, as %d reads it ("1x" is 1, "+2" is 2), for either key
  parse_powermode("AC Power:\n powermode 1\n powermode +2\n powermode 9\nBattery Power:\n lowpowermode 1x\n lowpowermode 0\n", mode, top);
  assert(mode[0] == 2 && mode[1] == 0 && top[0] == 2 && top[1] == 1);
  parse_powermode("", mode, top);
  assert(mode[0] == -1 && mode[1] == -1 && top[0] == -1 && top[1] == -1);

  // A 2 on a source whose last read found only lowpowermode is planned as Automatic, never as the mode macOS has, and the
  // settings keep it: a later read that finds powermode plans High Power again (review, 9 Dec; it used to be dropped)
  assert(fit_mode(2, 1) == 0 && fit_mode(2, 2) == 2 && fit_mode(1, 1) == 1 && fit_mode(0, 1) == 0 && fit_mode(-1, 1) == -1);
  assert(fit_mode(2, 0) == 2 && fit_mode(2, -1) == 2);  // not read yet, or no mode: nothing is written there anyway
  Settings dh = SETTINGS_DEFAULT, kept;
  dh.user_powermode[0] = 2; dh.pending[0] = 1;  // High Power chosen, waiting
  kept = dh;
  assert(planned_mode(&dh, 0, 0, 1, 0, 1) == 0 && planned_mode(&dh, 0, 0, 0, 0, 1) == 0);  // Automatic, Low Power on or not
  assert(planned_mode(&dh, 0, 0, 0, 0, 2) == 2 && !memcmp(&dh, &kept, sizeof dh));          // powermode again: High Power
  dh = SETTINGS_DEFAULT; dh.saved_powermode[0] = 2; dh.call_powermode[0] = 1;  // a call's Low Power over a High Power saved
  kept = dh;
  assert(planned_mode(&dh, 0, 0, 1, 0, 1) == 0 && planned_mode(&dh, 0, 0, 1, 0, 2) == 2);  // after the call: Automatic, not Low Power
  assert(planned_mode(&dh, 0, 1, 1, 0, 1) == 1 && !memcmp(&dh, &kept, sizeof dh));          // during it the call keeps its Low Power
}

static const char *cmd_err(const char *line, Command *c) { return parse_command(line, strlen(line), c); }
static void test_commands(void) {
  Command c; size_t n = 0; const char *err = NULL;
  assert(!cmd_err("profile ac aggressive", &c) && c.kind == CMD_PROFILE && c.source == 0 && c.profile == P_AGGRESSIVE);
  assert(!strcmp(cmd_err("profile battery low-power", &c), "unknown profile"));
  assert(!cmd_err("manual 0 0", &c) && c.kind == CMD_MANUAL && c.percent == 0 && c.seconds == 0);
  assert(!cmd_err("manual 100 86400", &c) && c.percent == 100 && c.seconds == 86400);
  assert(!cmd_err("auto", &c) && c.kind == CMD_AUTO && !cmd_err("procs", &c) && c.kind == CMD_PROCS);
  assert(!cmd_err("purge-power-history", &c) && c.kind == CMD_PURGE_POWER);
  assert(!strcmp(cmd_err("purge-power-history /tmp/file", &c), "malformed"));
  assert(!cmd_err("keep-awake on", &c) && c.kind == CMD_KEEP_AWAKE && c.on == 1);
  assert(!cmd_err("keep-awake off", &c) && c.on == 0);
  assert(!cmd_err("lid-guard off", &c) && c.kind == CMD_LID_GUARD && c.on == 0);
  assert(!cmd_err("lid-guard-answer keep", &c) && c.kind == CMD_LID_GUARD_ANSWER && c.mode == ANSWER_KEEP);
  assert(!cmd_err("lid-guard-answer sleep", &c) && c.mode == ANSWER_SLEEP);
  assert(!cmd_err("lid-guard-display 180 1", &c) && c.kind == CMD_LID_GUARD_DISPLAY && c.seconds == 180 && c.on == 1);
  assert(!cmd_err("lid-guard-display 30 0", &c) && c.seconds == 30 && c.on == 0);
  const char *bad_guard[] = {"lid-guard", "lid-guard true", "lid-guard on off", "lid-guard-answer",
                            "lid-guard-answer yes", "lid-guard-display 30", "lid-guard-display 29 1",
                            "lid-guard-display 181 0", "lid-guard-display 030 0", "lid-guard-display 90 2"};
  for (size_t i = 0; i < sizeof bad_guard / sizeof *bad_guard; i++) assert(cmd_err(bad_guard[i], &c));
  // "energy-mode <source> <mode>": pmset's numbers, per source or for both
  assert(!cmd_err("energy-mode ac 2", &c) && c.kind == CMD_ENERGY && c.source == 0 && c.mode == 2);
  assert(!cmd_err("energy-mode battery 1", &c) && c.kind == CMD_ENERGY && c.source == 1 && c.mode == 1);
  assert(!cmd_err("energy-mode all 0", &c) && c.kind == CMD_ENERGY && c.source == 2 && c.mode == 0);
  const char *bad_energy[] = {"energy-mode", "energy-mode ac", "energy-mode ac 3", "energy-mode ac high", "energy-mode ac -1",
                              "energy-mode usb 1", "energy-mode ac 1 x", "energy-mode ac 01", "energy-mode  ac 1", "energy-mode AC 1"};
  for (size_t i = 0; i < sizeof bad_energy / sizeof *bad_energy; i++) assert(cmd_err(bad_energy[i], &c));
  assert(!strcmp(cmd_err("energy-mode ac 3", &c), "bad value") && !strcmp(cmd_err("energy-mode usb 1", &c), "unknown power source"));
  const char *bad[] = {"", " ", "auto ", " auto", "auto  ", "AUTO", "auto x", "procs 1", "profile", "profile ac",
                       "profile ac moderate x", "profile  ac moderate", "profile usb moderate", "profile ac turbo",
                       "manual", "manual 50", "manual 101 0", "manual 50 86401", "manual -1 0", "manual +5 0",
                       "manual 5.0 0", "manual 050 0", "manual 50 0x10", "manual 50 1e3", "manual 99999999999 0",
                       "manual 50 4294967296", "manual 50\t0", "keep-awake", "keep-awake yes", "keep-awake on off",
                       "shutdown", "auto\r", ("pr\xc3\xb2" "cs"), "manual 50 0;auto"};
  for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) assert(cmd_err(bad[i], &c));
  assert(!strcmp(cmd_err("profile ac turbo", &c), "unknown profile") && !strcmp(cmd_err("reboot", &c), "unknown command"));
  assert(!strcmp(cmd_err("manual 101 0", &c), "bad value") && !strcmp(cmd_err("auto ", &c), "malformed"));
  assert(parse_command("auto\0x", 6, &c));  // a NUL in the middle does not shorten the line
  char big[400]; memset(big, 'a', sizeof big);
  assert(!strcmp(parse_command(big, 256, &c), "too long") && !strcmp(parse_command(big, 255, &c), "unknown command"));
#ifdef DEV_PROBES
  // The dev build's commands
  assert(!cmd_err("dev lid ac 600", &c) && c.kind == CMD_DEV && c.source == DEV_LID && c.seconds == 600);
  assert(!cmd_err("dev lid ac off", &c) && c.seconds == 0 && !cmd_err("dev sleep", &c) && c.source == DEV_SLEEP && !c.on);
  assert(!cmd_err("dev sleep emergency", &c) && c.on && !cmd_err("dev thresholds test", &c) && c.source == DEV_THRESHOLDS && c.on);
  assert(!cmd_err("dev sleep-refused off", &c) && c.source == DEV_REFUSED && !c.on);
  assert(!cmd_err("dev l3 real", &c) && c.source == DEV_L3 && c.on && !cmd_err("dev l3 log", &c) && !c.on);
  const char *bad_dev[] = {"dev", "dev lid", "dev lid ac", "dev lid ac 0", "dev lid ac 86401", "dev lid battery 60", "dev sleep now",
                           "dev thresholds", "dev l3 maybe", "dev lid ac 60 x", "dev x", "dev sleep emergency x"};
  for (size_t i = 0; i < sizeof bad_dev / sizeof *bad_dev; i++) assert(cmd_err(bad_dev[i], &c));
#else
  // The dev build's commands do not exist here (four words are too many words)
  assert(!strcmp(cmd_err("dev l3 log", &c), "unknown command") && !strcmp(cmd_err("dev lid ac 60", &c), "unknown command"));
#endif
  // manual requested during an emergency: refused; the other commands go through
  State hot = {.emergency = 1}, cool = {0};
  assert(!cmd_err("manual 50 0", &c) && !strcmp(command_refusal(&c, &hot, 2), "max-cooling") && !command_refusal(&c, &cool, 2));
  assert(!strcmp(command_refusal(&c, &cool, 0), "no fans"));  // Mac without fans
  assert(!cmd_err("auto", &c) && !command_refusal(&c, &hot, 2) && !cmd_err("profile ac apple", &c) && !command_refusal(&c, &hot, 0));
  // Fan Monitor remembered 5 minutes by pid and pid version: another version of the same pid (an exec) is another
  // program; then it is asked again; more processes than slots: the oldest go out
  static PeerCache pc;
  assert(!peer_cached(&pc, 812, 7, 100));
  peer_remember(&pc, 812, 7, 100);
  assert(peer_cached(&pc, 812, 7, 399) && !peer_cached(&pc, 812, 8, 399) && !peer_cached(&pc, 813, 7, 399));
  assert(!peer_cached(&pc, 812, 7, 400));
  for (unsigned v = 0; v < PEER_SLOTS; v++) peer_remember(&pc, 900 + v, 1, 401);
  assert(!peer_cached(&pc, 812, 7, 402) && peer_cached(&pc, 900, 1, 402) && peer_cached(&pc, 907, 1, 402) && pc.next == 1);
  peer_remember(&pc, 950, 1, 402);
  assert(peer_cached(&pc, 950, 1, 403) && !peer_cached(&pc, 900, 1, 403) && peer_cached(&pc, 901, 1, 403));
  // the answer to a challenge: that nonce and nothing else
  assert(response_ok("response 0123456789abcdef", 25, "0123456789abcdef") && !response_ok("response 0123456789abcdee", 25, "0123456789abcdef"));
  assert(!response_ok("response 0123456789abcdef ", 26, "0123456789abcdef") && !response_ok("response 0123456789abcde", 24, "0123456789abcdef"));
  assert(!response_ok("0123456789abcdef", 16, "0123456789abcdef") && !response_ok("Response 0123456789abcdef", 25, "0123456789abcdef"));
  assert(!response_ok("", 0, "0123456789abcdef") && !response_ok("auto", 4, "0123456789abcdef"));
  assert(response_finished(0, 0) && response_finished(-1, EAGAIN));
  assert(!response_finished(1, EAGAIN) && !response_finished(-1, ECONNRESET));
  // the extra requirement: only from a file that root alone can write
  assert(requirement_file_ok(1, 0, 0644, 60, 2048) && requirement_file_ok(1, 0, 0600, 60, 2048));
  assert(!requirement_file_ok(1, 501, 0644, 60, 2048) && !requirement_file_ok(1, 0, 0664, 60, 2048) && !requirement_file_ok(1, 0, 0646, 60, 2048));
  assert(!requirement_file_ok(0, 0, 0644, 60, 2048) && !requirement_file_ok(1, 0, 0644, 0, 2048) && !requirement_file_ok(1, 0, 0644, 2048, 2048));
  // cycle requested by a command: at once, but never less than 1 s after the previous one; without commands, at expiry
  assert(cycle_due(105, 105, 100, 0) && !cycle_due(104.9, 105, 100, 0) && cycle_due(101, 105, 100, 1));
  assert(!cycle_due(100.02, 105, 100, 1) && !cycle_due(100.99, 105, 100, 1) && cycle_due(100.5, 100.4, 100, 0));
  // the line from the socket: complete only with the newline at the end, within 256 bytes
  assert(request_scan("auto\n", 5, &n, &err) == 1 && n == 4);
  assert(request_scan("\n", 1, &n, &err) == 1 && n == 0);
  assert(request_scan("aut", 3, &n, &err) == 0 && request_scan("", 0, &n, &err) == 0);
  assert(request_scan("auto\nauto\n", 10, &n, &err) == -1 && !strcmp(err, "malformed"));
  assert(request_scan(big, 255, &n, &err) == 0);
  assert(request_scan(big, 256, &n, &err) == -1 && !strcmp(err, "too long"));
  big[255] = '\n';
  assert(request_scan(big, 256, &n, &err) == 1 && n == 255);
}

static void test_power_history(void) {
  PowerMinute minute = {0};
  uint8_t raw[POWER_REC];
  PowerReading ac = power_values(30, 45, -15, 30, 71, 1);
  PowerReading ac2 = power_values(50, NAN, -10, 65, 69, 1);
  PowerReading battery = power_values(22, NAN, -12, NAN, 0, 0);
  assert(ac2.watts[POWER_LOAD] == 60 && battery.watts[POWER_IN] == 0 && battery.watts[POWER_LOAD] == 12);
  assert(!power_step(&minute, 120, ac, raw));
  assert(!power_step(&minute, 130, ac2, raw));
  assert(power_step(&minute, 180, battery, raw));
  uint8_t want[POWER_REC] = {0, 0, 0, 0, 0, 128, 102, 64, 0, 0, 32, 66, 0, 0, 82, 66,
                             0, 0, 72, 193, 0, 0, 130, 66, 69, 1};
  assert(!memcmp(raw, want, sizeof want));  // 180 s, 40 W, 52.5 W, -12.5 W, 65 W, 69%, connected
  assert(!power_step(&minute, 370, ac, raw));  // skip the unobserved minutes
  assert(!power_step(&minute, 380, battery, raw));
  PowerReading missing = power_values(NAN, NAN, NAN, NAN, -1, -1);
  assert(power_step(&minute, 420, missing, raw));
  assert(get_u32(raw + 8) == 0 && raw[24] == 0 && raw[25] == 0 && get_u32(raw + 20) == 0x7fc00000);
  assert(power_step(&minute, 480, ac, raw));
  for (int i = 8; i <= 20; i += 4) assert(get_u32(raw + i) == 0x7fc00000);
  assert(raw[24] == POWER_MISSING && raw[25] == POWER_MISSING);
}

static void test_rings(void) {
  uint8_t h[RING_HEADER], want_h[RING_HEADER] = {'F', 'T', '5', 'S', 1, 0, 0, 0, 48, 0, 0, 0, 0xd0, 2, 0, 0, 7, 0, 0, 0, 0xd0, 2};
  uint32_t next = 9, count = 9;
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 7, 720);
  assert(sizeof h == 32 && !memcmp(h, want_h, 32));
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count) == 0 && next == 7 && count == 720);
  assert(ring_header_parse(h, "FT1M", TEMP_REC, 720, &next, &count) && ring_header_parse(h, "FT5S", 40, 720, &next, &count));
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 10080, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 720, 3);   // next outside the ring
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 3, 721);   // more records than the capacity
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 7, 2);     // not full, and the next record not right after the last
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 2, 2);
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count) == 0 && next == 2 && count == 2);
  h[4] = 2;                                             // unknown version
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));

  // temperature record: 48 bytes, every field in its place
  uint8_t t[TEMP_REC + 1]; t[TEMP_REC] = 0xee;
  TempRec r = {1796209975.5, 71.5f, 60, 80, {2500, 2600}, -1, 6, 4, 0x0b, 0};
  temp_pack(t, &r);
  double d; float f[6];
  memcpy(&d, t, 8); memcpy(f, t + 8, 24);  // the machine is little endian like the file
  assert(sizeof t == 49 && t[TEMP_REC] == 0xee && d == r.time);
  assert(f[0] == 71.5f && f[1] == 60 && f[2] == 80 && f[3] == 2500 && f[4] == 2600 && f[5] == -1);
  assert(t[32] == 6 && t[33] == 4 && t[34] == 0x0b);
  for (int i = 35; i < TEMP_REC; i++) assert(t[i] == 0);
  // fans-*.ring: the time and the rpm of all ten fans, the first two as in the temps record
  uint8_t fr[FANS_REC + 1]; fr[FANS_REC] = 0xee; float ff[FAN_MAX_COUNT];
  for (int i = 2; i < FAN_MAX_COUNT; i++) r.rpm[i] = 1000.0f * (float)i;
  fans_pack(fr, &r);
  memcpy(&d, fr, 8); memcpy(ff, fr + 8, sizeof ff);
  assert(FANS_REC == 8 + 4 * FAN_MAX_COUNT && FAN_MAX_COUNT == 10 && fr[FANS_REC] == 0xee && d == r.time);
  assert(ff[0] == 2500 && ff[1] == 2600 && ff[2] == 2000 && ff[9] == 9000);
  assert(t[8] == 0 && t[9] == 0 && t[10] == 0x8f && t[11] == 0x42);  // 71.5f = 0x428f0000, low byte first
  // the highest level of the interval in the first of the bytes that were reserved, DarkWake in bit 4 of the flags
  r.level = 2; r.level_max = 5; r.flags = TEMP_DARK | 4;
  temp_pack(t, &r);
  assert(t[32] == 2 && t[34] == 0x14 && t[35] == 5 && TEMP_DARK == 16);
  for (int i = 36; i < TEMP_REC; i++) assert(t[i] == 0);
  assert(WAKE_NO_SLEEP == 1);

  // event: 16 bytes
  uint8_t e[EVENT_REC + 1]; e[EVENT_REC] = 0xee;
  event_pack(e, 1796209975.5, 0x01020304, EV_MANUAL_ON, 40);
  memcpy(&d, e, 8);
  uint8_t tail[] = {4, 3, 2, 1, 1, 0, 40, 0};
  assert(sizeof e == 17 && d == 1796209975.5 && !memcmp(e + 8, tail, 8) && e[EVENT_REC] == 0xee);
  uint32_t seq; int type;
  event_unpack(e, &d, &seq, &type);
  assert(d == 1796209975.5 && seq == 0x01020304 && type == EV_MANUAL_ON);
  assert(EV_PROFILE == 0 && EV_MANUAL_OFF_MAX == 3 && EV_MAX_OFF == 5 && EV_WAKE == 7);
  // numbering resumes: the highest number counts, wherever it is in the ring; empty or absurd records do not count
  uint8_t evs[5 * EVENT_REC] = {0};
  assert(events_last(evs, 5, &type, &d) == 0 && events_last(evs, 0, &type, &d) == 0);
  event_pack(evs, 300, 4099, EV_SLEEP, 0); event_pack(evs + EVENT_REC, 310, 4100, EV_WAKE, 0);  // the ring has wrapped
  event_pack(evs + 2 * EVENT_REC, 100, 4097, EV_MANUAL_ON, 30); event_pack(evs + 3 * EVENT_REC, 200, 4098, EV_MANUAL_OFF, 0);
  event_pack(evs + 4 * EVENT_REC, 400, 9999, 77, 0);                                           // unknown type
  assert(events_last(evs, 5, &type, &d) == 4100 && type == EV_WAKE && d == 310);
  assert(events_last(evs + 2 * EVENT_REC, 2, &type, &d) == 4098 && type == EV_MANUAL_OFF && d == 200);
  assert(!strcmp(EVENT_ID[EV_MANUAL_OFF_MAX], "manual_off_max_cooling"));

  // processes of the minute: 400 bytes, 8 entries of 48; the name stays NUL-terminated even if it fills the 32 bytes
  uint8_t p[PROCS_REC + 1]; p[PROCS_REC] = 0xee;
  ProcsRec pr = {.time = 1796209975.5, .other_watts = 1.5f, .total_watts = 12};
  memset(pr.top[0].name, 'x', PROCS_NAME);
  pr.top[0].watts = 9.5f; pr.top[0].cpu = 612; pr.top[0].memory_mb = 4000; pr.top[0].count = 300;
  strcpy(pr.top[7].name, "last"); pr.top[7].count = 1;
  procs_pack(p, &pr);
  memcpy(&d, p, 8); memcpy(f, p + 8, 8);
  assert(sizeof p == 401 && p[PROCS_REC] == 0xee && d == pr.time && f[0] == 1.5f && f[1] == 12);
  assert(p[16] == 'x' && p[16 + 30] == 'x' && p[16 + 31] == 0);
  memcpy(f, p + 16 + 32, 12);
  assert(f[0] == 9.5f && f[1] == 612 && f[2] == 4000 && p[16 + 44] == 0x2c && p[16 + 45] == 1 && p[16 + 46] == 0);
  assert(p[16 + 48] == 0 && !strcmp((char *)p + 16 + 7 * 48, "last") && p[16 + 7 * 48 + 44] == 1);

  // sample collection: one record every 5 s even with cycles at 1 s; missing readings are left out of minimum and maximum
  TempAcc a; TempRec out;
  temp_acc_reset(&a, 100);
  assert(!temp_acc_close(&a, 105, 5, 1, &out));  // no samples: no record, and the interval restarts
  TempRec x = {0, 70, 72, 72, {2000, -1}, 2500, 1, 3, 1, 0};
  for (int i = 2; i < FAN_MAX_COUNT; i++) x.rpm[i] = -1;  // fans the Mac does not have
  temp_acc_add(&a, &x);
  assert(!temp_acc_close(&a, 107, 5, 1, &out));
  x.avg = 72; x.rmin = x.rmax = 90; x.rpm[0] = 3000; x.target = 3200; x.level = 2; x.flags = 4;
  temp_acc_add(&a, &x);
  x.avg = -1; x.rmin = x.rmax = -1; x.rpm[0] = -1; x.rpm[9] = 4000; x.flags = 8;
  temp_acc_add(&a, &x);
  assert(temp_acc_close(&a, 109.6, 5, 1234.5, &out));
  assert(out.time == 1234.5 && out.avg == 71 && out.rmin == 72 && out.rmax == 90 && out.rpm[0] == 2500 && out.rpm[1] == 0);
  assert(out.rpm[9] == 4000 && out.rpm[5] == 0);  // every fan has its own mean; one never read gives 0
  x.rpm[9] = -1;
  assert(out.target == 3200 && out.level == 2 && out.profile == 3 && out.flags == 13);
  assert(a.n == 0 && a.since == 109.6 && out.level_max == 2);
  x.flags = 8; temp_acc_add(&a, &x);  // only failed readings: zeros, with the sensors flag
  assert(temp_acc_close(&a, 115, 5, 1240, &out) && out.avg == 0 && out.rmin == 0 && out.rmax == 0 && out.flags == 8);
  // the highest level of the interval is kept even when the last sample is lower (maximum, then off, in one minute)
  x.avg = 90; x.rmin = x.rmax = 95; x.level = 5; x.flags = 0; temp_acc_add(&a, &x);
  x.level = 6; x.flags = TEMP_DARK; temp_acc_add(&a, &x);
  x.level = 0; x.flags = 0; temp_acc_add(&a, &x);
  assert(temp_acc_close(&a, 175, 60, 1300, &out) && out.level == 0 && out.level_max == 6 && out.flags == TEMP_DARK);
  assert(a.level_max == 0);
}

// The responsible process: picked when the curve climbs, followed at every sampling. Lists sorted by pid.
static void test_resp(void) {
  Resp r = {0};
  // a build: the Gradle daemon at 600 %, the Kotlin daemon at 200 %, Chrome's helpers at 30 % each, the rest idle
  Proc v[] = {{.pid = 10, .start = 1, .name = "WindowServer", .cpu = 45}, {.pid = 20, .start = 2, .name = "Helper", .cpu = 30},
              {.pid = 21, .start = 3, .name = "Helper", .cpu = 30}, {.pid = 30, .start = 4, .name = "java", .hint = "Gradle daemon", .cpu = 600},
              {.pid = 31, .start = 5, .name = "java", .hint = "Kotlin daemon", .cpu = 200}, {.pid = 40, .start = 6, .name = "mds", .cpu = 2}};
  int n = sizeof v / sizeof *v;
  assert(resp_mode(&r, 0) == DOWN_SLOW && resp_pick(&r, v, n) == 1);
  assert(r.state == RESP_BUSY && r.pid == 30 && r.start == 4 && !strcmp(r.name, "java") && !strcmp(r.hint, "Gradle daemon") && r.cpu == 800);
  assert(resp_mode(&r, 0) == DOWN_HOLD && resp_mode(&r, 1) == DOWN_SLOW);  // in DarkWake nobody is named
  // still at work as a name: the Gradle daemon pauses, the Kotlin daemon keeps compiling
  v[3].cpu = 3; resp_sample(&r, v, n);
  assert(r.state == RESP_BUSY && r.pid == 30 && r.cpu == 203 && r.idle == 0 && r.seen == 2);
  // a lighter phase, over 120 % but under the 150 it takes to be named: still at work. (It was 90 % with STAY_CPU
  // at 80: under one core a name no longer counts as at work.)
  v[4].cpu = 125; resp_sample(&r, v, n);
  assert(r.state == RESP_BUSY && r.idle == 0 && r.seen == 3 && STAY_CPU == 120 && BUSY_CPU == 150);
  // the build is over, the daemons stay, and one thread of the Kotlin daemon is left at 100 %: that is not at work
  // (it was, at 80, and held the fans for as long as it ran). One such sampling is a pause, the second in a row is
  // the end
  v[4].cpu = 100; resp_sample(&r, v, n);
  assert(r.state == RESP_BUSY && r.cpu == 103 && r.idle == 1 && resp_mode(&r, 0) == DOWN_HOLD);
  v[3].cpu = 300; resp_sample(&r, v, n);                    // it was a pause: the count starts over
  assert(r.state == RESP_BUSY && r.idle == 0);
  v[3].cpu = 3; resp_sample(&r, v, n); resp_sample(&r, v, n);
  assert(r.state == RESP_IDLE && IDLE_SAMPLES == 2 && resp_mode(&r, 0) == DOWN_FAST && r.pid == 30);
  resp_sample(&r, v, n); assert(r.state == RESP_IDLE);
  // once done, 140 % is not enough to be at work again (a daemon collecting its garbage); a new build is
  v[3].cpu = 140; v[4].cpu = 1; resp_sample(&r, v, n);
  assert(r.state == RESP_IDLE);
  v[3].cpu = 500; resp_sample(&r, v, n);
  assert(r.state == RESP_BUSY && resp_mode(&r, 0) == DOWN_HOLD);
  // a process that exits (ffmpeg) after working for a while: gone at the first sampling without it, no second one to wait for
  Proc w[] = {{.pid = 10, .start = 1, .name = "WindowServer", .cpu = 45}, {.pid = 50, .start = 9, .name = "ffmpeg", .cpu = 1200}};
  r = (Resp){0};
  assert(resp_pick(&r, w, 2) && r.pid == 50 && r.cpu == 1200 && r.seen == 1);
  resp_sample(&r, w, 2); resp_sample(&r, w, 2);
  resp_sample(&r, w, 1);
  assert(r.state == RESP_ENDED && resp_mode(&r, 0) == DOWN_FAST && r.pid == 50 && !strcmp(r.name, "ffmpeg"));
  resp_sample(&r, w, 2);                                   // started again under the same name: at work again
  assert(r.state == RESP_BUSY);
  // the same pid reused by something else does not count as the same process
  Proc reused[] = {{.pid = 10, .start = 1, .name = "WindowServer", .cpu = 45}, {.pid = 50, .start = 77, .name = "sh", .cpu = 300}};
  resp_sample(&r, reused, 2);
  assert(r.state == RESP_ENDED && r.cpu == 0);
  // a burst: busy at one sampling, or two, and gone. It was not the cause: nobody to name, the slower way down
  r = (Resp){0};
  assert(resp_pick(&r, w, 2));
  resp_sample(&r, w, 1);
  assert(r.state == RESP_NONE && resp_mode(&r, 0) == DOWN_SLOW);
  assert(resp_pick(&r, w, 2));
  resp_sample(&r, w, 2); resp_sample(&r, w, 1);
  assert(r.state == RESP_NONE && BUSY_MIN == 3);
  // a single thread stuck at 100 % is never named, alone or when the curve climbs for something else
  Proc stuck[] = {{.pid = 10, .start = 1, .name = "WindowServer", .cpu = 45}, {.pid = 90, .start = 2, .name = "FanMonitor", .cpu = 105}};
  r = (Resp){0};
  assert(!resp_pick(&r, stuck, 2) && r.state == RESP_NONE);
  stuck[1].cpu = 149; assert(!resp_pick(&r, stuck, 2));
  stuck[1].cpu = 150; assert(resp_pick(&r, stuck, 2));
  // a swarm of short-lived compilers: none reaches the threshold alone, the name does; pids come and go and the name stays
  Proc c1[] = {{.pid = 60, .start = 1, .name = "clang", .cpu = 70}, {.pid = 61, .start = 2, .name = "clang", .cpu = 75},
               {.pid = 62, .start = 3, .name = "clang", .cpu = 40}, {.pid = 70, .start = 4, .name = "Safari", .cpu = 60}};
  Proc c2[] = {{.pid = 70, .start = 4, .name = "Safari", .cpu = 60}, {.pid = 80, .start = 8, .name = "clang", .cpu = 50},
               {.pid = 81, .start = 9, .name = "clang", .cpu = 70}};
  r = (Resp){0};
  assert(resp_pick(&r, c1, 4) && !strcmp(r.name, "clang") && r.pid == 61 && r.cpu == 185);
  resp_sample(&r, c2, 3);
  assert(r.state == RESP_BUSY && r.pid == 81 && r.start == 9 && r.cpu == 120);
  resp_sample(&r, c2, 3);
  // another one with its name is still there but quiet: a pause first, then the end
  c2[1].cpu = c2[2].cpu = 4; resp_sample(&r, c2, 3);
  assert(r.state == RESP_BUSY && r.idle == 1);
  resp_sample(&r, c2, 1);                                  // all gone
  assert(r.state == RESP_ENDED);
  // nobody is busy when the curve climbs (diffuse load): nobody to name...
  Proc quiet[] = {{.pid = 10, .start = 1, .name = "WindowServer", .cpu = 45}, {.pid = 20, .start = 2, .name = "Helper", .cpu = 30},
                  {.pid = 22, .start = 3, .name = "tiny", .cpu = 4}};
  r = (Resp){0};
  assert(!resp_pick(&r, quiet, 3) && r.state == RESP_NONE && resp_mode(&r, 0) == DOWN_SLOW);
  resp_sample(&r, quiet, 3); assert(r.state == RESP_NONE);
  assert(!resp_pick(&r, quiet, 0) && r.state == RESP_NONE);
  // ...unless the one from before is still at work: it stays; once it is done, a climb without a busy name forgets it
  assert(resp_pick(&r, v, n) && r.state == RESP_BUSY && !resp_pick(&r, quiet, 3) && r.state == RESP_BUSY && !strcmp(r.name, "java"));
  r.state = RESP_IDLE;
  assert(!resp_pick(&r, quiet, 3) && r.state == RESP_NONE);
  // a climb with the same name still at work keeps what was seen of it; a new name starts from one
  r = (Resp){0};
  assert(resp_pick(&r, v, n) && r.seen == 1);
  resp_sample(&r, v, n); resp_sample(&r, v, n);
  assert(r.seen == 3 && resp_pick(&r, v, n) && r.seen == 3 && resp_pick(&r, w, 2) && r.seen == 1 && !strcmp(r.name, "ffmpeg"));
  // names too small to be tried (under 5 %) are not picked even together
  Proc dust[100];
  for (int i = 0; i < 100; i++) dust[i] = (Proc){.pid = 100 + i, .start = 1, .name = "mdworker", .cpu = 4};
  r = (Resp){0};
  assert(!resp_pick(&r, dust, 100) && PICK_CPU == 5);
}

// The lines that would repeat (Repeat) and the power-mode writes tried again (PmTries).
static void test_repeats(void) {
  Repeat r = {0};
  char more[64];
  double minutes;
  assert(repeat_end(&r, 5, &minutes) == 0 && minutes == 0);
  assert(repeat_hit(&r, 100, 3600));  // the first one is logged
  repeat_more(&r, 100, more, sizeof more);
  assert(!strcmp(more, ""));
  for (int i = 1; i <= 5; i++) assert(!repeat_hit(&r, 100 + 600 * i, 3600));  // every 10 minutes: counted
  assert(repeat_hit(&r, 3700, 3600));  // an hour later: logged, with the five in between
  repeat_more(&r, 3700, more, sizeof more);
  assert(!strcmp(more, " (5 more times in the last 60 min)"));
  assert(!repeat_hit(&r, 4300, 3600) && repeat_end(&r, 4400, &minutes) == 8 && fabs(minutes - 4300.0 / 60) < 1e-9);
  assert(repeat_hit(&r, 5000, 3600));  // closed: a new run starts with its first line
  repeat_more(&r, 5000, more, sizeof more);
  assert(!strcmp(more, "") && repeat_end(&r, 5000, NULL) == 1);

  PmTries t = {-1, 0, 0, 0}, ended;
  assert(pm_tries_read(&t, 0, 2, &ended) == PM_KEEP && !pm_tries_timeout(&t));  // no run
  assert(pm_tries_write(&t, 2, 10) && pm_tries_timeout(&t));                     // the first attempt and timeout
  assert(pm_tries_read(&t, 0, 2, &ended) == PM_KEEP);                            // still wanted: tried again
  for (int i = 0; i < 4; i++) { assert(!pm_tries_write(&t, 2, 70 + 60 * i) && !pm_tries_timeout(&t)); }
  assert(!pm_tries_write(&t, 2, 310));
  assert(pm_tries_read(&t, 2, -1, &ended) == PM_DONE && ended.target == 2 && ended.tries == 6 && ended.timeouts == 5 &&
         ended.since == 10 && t.target == -1);
  assert(pm_tries_write(&t, 1, 400) && pm_tries_timeout(&t));                    // another run
  assert(pm_tries_write(&t, 2, 460) && t.tries == 1 && t.timeouts == 0);          // another target: a run of its own
  assert(pm_tries_read(&t, 0, -1, &ended) == PM_DROPPED && ended.target == 2 && ended.tries == 1);  // refused
  assert(pm_tries_write(&t, 1, 500) && pm_tries_read(&t, 0, 0, &ended) == PM_DROPPED);  // another mode is wanted
}

// A fan that does not turn (9 Dec 2026, 16" M1 Pro: 0 rpm for about 13 s in manual at its maximum). Readings 5 s apart.
static void test_stall(void) {
  Stall s = {0};
  // the incident: taken at 12:48:03 (4296 rpm, minimum 1499), 0 at :04, :09, :14, spinning at :19
  assert(stall_step(&s, 1, 4296, 1499, 0, 1004) == STALL_SAME && stall_step(&s, 1, 4296, 1499, 0, 1009) == STALL_SAME);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1014) == STALL_START && s.on && s.since == 1004);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1015) == STALL_SAME && s.on);  // said once
  assert(stall_step(&s, 1, 4296, 1499, 4343, 1019) == STALL_END && !s.on && s.since == 0);
  assert(stall_step(&s, 1, 4296, 1499, 4343, 1024) == STALL_SAME);
  // a normal start from a stop: past 3000 rpm within 6 s, never flagged; 9.9 s under 100 rpm is not enough either
  s = (Stall){0};
  assert(stall_step(&s, 1, 2500, 1499, 0, 1000.5) == STALL_SAME && stall_step(&s, 1, 2500, 1499, 3400, 1005.5) == STALL_SAME && s.since == 0);
  assert(stall_step(&s, 1, 2500, 1499, 99.9f, 1100) == STALL_SAME && stall_step(&s, 1, 2500, 1499, 0, 1109.9) == STALL_SAME);
  assert(stall_step(&s, 1, 2500, 1499, 100, 1110) == STALL_SAME && s.since == 0 && !s.on);  // 100 rpm turns
  // only a fan we hold in manual with a target at or above its minimum: not with Apple, not below the minimum, not
  // without limits
  s = (Stall){0};
  for (double t = 1000; t <= 1060; t += 5) {
    assert(stall_step(&s, 0, 2500, 1499, 0, t) == STALL_SAME && stall_step(&s, 1, 1400, 1499, 0, t) == STALL_SAME);
    assert(stall_step(&s, 1, 2500, 0, 0, t) == STALL_SAME && stall_step(&s, 1, 0, 0, 0, t) == STALL_SAME && !s.on);
  }
  assert(stall_step(&s, 1, 1499, 1499, 0, 1100) == STALL_SAME && stall_step(&s, 1, 1499, 1499, 0, 1110) == STALL_START);  // at the minimum it counts
  // handed back (to Apple, a failed write, macOS took it) while not turning: over
  assert(stall_step(&s, 0, 0, 1499, 0, 1115) == STALL_END && !s.on && s.since == 0);
  // a reading that cannot be taken proves nothing: the count goes on, and a fan not turning stays so
  s = (Stall){0};
  assert(stall_step(&s, 1, 4296, 1499, 0, 1000) == STALL_SAME && stall_step(&s, 1, 4296, 1499, -1, 1005) == STALL_SAME);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1010) == STALL_START);
  for (double t = 1015; t <= 1090; t += 5) assert(stall_step(&s, 1, 4296, 1499, t < 1050 ? -1 : NAN, t) == STALL_SAME && s.on);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1095) == STALL_SAME && s.on && s.since == 1000);
  assert(stall_step(&s, 1, 4296, 1499, 3000, 1100) == STALL_END);
  s = (Stall){0};  // not readable before the first slow reading: nothing starts
  assert(stall_step(&s, 1, 4296, 1499, -1, 1000) == STALL_SAME && stall_step(&s, 1, 4296, 1499, NAN, 1010) == STALL_SAME && s.since == 0);
  // a mode that cannot be read (held -1) is no let-go: the count goes on, a fan not turning stays so; it starts nothing
  s = (Stall){0};
  assert(stall_step(&s, -1, 4296, 1499, 0, 1000) == STALL_SAME && s.since == 0);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1005) == STALL_SAME && stall_step(&s, -1, 4296, 1499, 0, 1010) == STALL_SAME);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1015) == STALL_START && s.since == 1005);
  assert(stall_step(&s, -1, 4296, 1499, 0, 1020) == STALL_SAME && stall_step(&s, -1, 4296, 1499, 3000, 1025) == STALL_SAME && s.on);
  assert(stall_step(&s, 0, 0, 1499, 0, 1030) == STALL_END && !s.on);  // a real let-go ends it
  // a gap in the cycles (the Mac slept, the SMC hung): the count starts again, and a fan not turning is over, with a
  // cause of its own, whatever the first reading after it says, even one that cannot be taken
  s = (Stall){0};
  assert(stall_step(&s, 1, 4296, 1499, 0, 1000) == STALL_SAME && stall_step(&s, 1, 4296, 1499, 0, 1031) == STALL_SAME && s.since == 1031);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1040) == STALL_SAME && stall_step(&s, 1, 4296, 1499, 0, 1041) == STALL_START);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1700) == STALL_GAP && !s.on && s.since == 1700);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1710) == STALL_START);
  assert(stall_step(&s, 1, 4296, 1499, -1, 1741) == STALL_GAP && !s.on && s.since == 0);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1746) == STALL_SAME && s.since == 1746);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1756) == STALL_START);
  assert(stall_step(&s, -1, 4296, 1499, 0, 1800) == STALL_GAP && !s.on && s.since == 0);
  assert(stall_step(&s, 1, 4296, 1499, 0, 1810) == STALL_SAME && stall_step(&s, 1, 4296, 1499, 0, 1820) == STALL_START);
  assert(stall_step(&s, 1, 4296, 1499, 4000, 1900) == STALL_GAP && !s.on && s.since == 0);  // turning, but after a gap
  assert(stall_step(&s, 1, 4296, 1499, 0, 1905) == STALL_SAME && stall_step(&s, 1, 4296, 1499, 0, 1915) == STALL_START);
  assert(stall_step(&s, 0, 0, 1499, 0, 2000) == STALL_GAP && !s.on);  // handed back during the gap: the gap says it
}

static void test_procs(void) {
  // consumption from the counters: same process, reused pid, born inside the interval, never seen before
  Proc prev = {.pid = 10, .start = 500, .energy_nj = 1000000000, .cpu_ns = 2000000000};
  Proc cur = {.pid = 10, .start = 500, .energy_nj = 11000000000, .cpu_ns = 32000000000};
  proc_rate(&cur, &prev, 900, 5);
  assert(cur.watts == 2 && cur.cpu == 600);
  cur.start = 950; proc_rate(&cur, &prev, 900, 5);   // pid reused by a process born later: counts in full
  assert(fabsf(cur.watts - 2.2f) < 1e-5f);
  proc_rate(&cur, NULL, 900, 5); assert(fabsf(cur.watts - 2.2f) < 1e-5f);
  cur.start = 100; proc_rate(&cur, NULL, 900, 5);    // older than the previous sampling and never seen: zero
  assert(cur.watts == 0 && cur.cpu == 0);
  cur.start = 500; cur.energy_nj = 5; proc_rate(&cur, &prev, 900, 5);  // counter went backwards: zero
  assert(cur.watts == 0);
  cur.energy_nj = 11000000000; proc_rate(&cur, &prev, 900, 0); assert(cur.watts == 0);  // first sampling
  Proc v[5] = {{.pid = 3, .watts = 1}, {.pid = 7, .watts = 9}, {.pid = 20, .watts = 0}, {.pid = 21, .watts = 4}, {.pid = 90, .watts = 9}};
  assert(proc_find(v, 5, 21) == &v[3] && proc_find(v, 5, 3) == &v[0] && proc_find(v, 5, 90) == &v[4]);
  assert(!proc_find(v, 5, 8) && !proc_find(v, 0, 3));
  int idx[3];
  assert(top_procs(v, 5, idx, 3) == 3 && idx[0] == 1 && idx[1] == 4 && idx[2] == 3);
  assert(top_procs(v, 2, idx, 3) == 2 && idx[0] == 1 && idx[1] == 0 && top_procs(v, 0, idx, 3) == 0);

  // java: the main class among the arguments; the environment does not count
  char args[256]; int argc = 3; size_t n = 0;
  memcpy(args, &argc, sizeof argc); n = sizeof argc;
#define PUT(s) do { memcpy(args + n, s, sizeof s); n += sizeof s; } while (0)
  PUT("/usr/bin/java"); PUT("\0\0"); PUT("java"); PUT("-Xmx2g"); PUT("org.gradle.launcher.daemon.bootstrap.GradleDaemon");
  PUT("HOME=KotlinCompileDaemon");
  assert(!strcmp(java_hint(args, n), "Gradle daemon"));
  argc = 2; memcpy(args, &argc, sizeof argc);
  assert(!strcmp(java_hint(args, n), ""));
  argc = 4; memcpy(args, &argc, sizeof argc); n = sizeof argc;
  PUT("/usr/bin/java"); PUT("KotlinCompileDaemon"); PUT("-cp"); PUT("a.jar"); PUT("org.jetbrains.kotlin.daemon.KotlinCompileDaemon");
  assert(!strcmp(java_hint(args, n), "Kotlin daemon"));
  assert(!strcmp(java_hint(args, n - 10), "") && !strcmp(java_hint(args, 2), "") && !strcmp(java_hint(args, 4), ""));
#undef PUT
  char label[PROCS_NAME];
  proc_label(label, "java", "Gradle daemon"); assert(!strcmp(label, "java (Gradle daemon)"));
  proc_label(label, "caff\xc3\xa8\n", ""); assert(!strcmp(label, "caff???"));
  proc_label(label, "a-very-long-process-name-that-goes-on", "Kotlin daemon"); assert(strlen(label) == 31);

  // Claude Code: the process is named like the version, the path says what it is
  char cname[33] = "2.1.334";
  claude_name(cname, "/Users/u/.local/share/claude/versions/2.1.334"); assert(!strcmp(cname, "Claude Code 2.1.334"));
  strcpy(cname, "2.1.334"); claude_name(cname, "/opt/tool/2.1.334"); assert(!strcmp(cname, "2.1.334"));
  claude_name(cname, "/Users/u/.local/share/claude/versions/2.1.333"); assert(!strcmp(cname, "2.1.334"));

  // the minute: 12 samples of 5 s, 10 names; the first 8 stay and the rest goes into "other"
  static MinuteAcc m; ProcsRec r; char name[16];
  for (int t = 0; t < 12; t++) {
    m.seconds += 5;
    for (int i = 0; i < 10; i++) {
      snprintf(name, sizeof name, "p%d", i);
      minute_add(&m, name, i + 1, 10 * i, 1048576.0 * 100, 5, t == 0);
    }
    minute_add(&m, "cc", 6.5, 50, 1048576.0 * 20, 5, 1);  // short-lived compilers: a new pid every time, same name
    if (t < 6) minute_add(&m, "p9", 2, 0, 0, 5, t == 0);  // a second p9, for half a minute
  }
  minute_close(&m, 777, &r);
  assert(r.time == 777 && fabsf(r.total_watts - 62.5f) < 1e-3f && fabsf(r.other_watts - (1 + 2 + 3)) < 1e-3f);
  assert(!strcmp(r.top[0].name, "p9") && fabsf(r.top[0].watts - 11) < 1e-4f && r.top[0].count == 2);
  assert(fabsf(r.top[0].cpu - 90) < 1e-3f && fabsf(r.top[0].memory_mb - 100) < 1e-3f);
  assert(!strcmp(r.top[1].name, "p8") && !strcmp(r.top[7].name, "p3") && r.top[7].watts == 4);
  int cc = 0;
  for (int i = 0; i < PROCS_TOP; i++) if (!strcmp(r.top[i].name, "cc")) cc = i;
  assert(cc == 4 && r.top[cc].count == 12 && fabsf(r.top[cc].watts - 6.5f) < 1e-4f && fabsf(r.top[cc].memory_mb - 20) < 1e-3f);
  assert(m.n == 0 && m.total_j == 0);  // ready for the next minute
  // fewer than 8 names: the free entries have an empty name; whoever used nothing does not get in
  m.seconds = 60; minute_add(&m, "solo", 3, 1, 0, 60, 1); minute_add(&m, "idle", 0, 0, 5e8, 60, 1);
  minute_close(&m, 778, &r);
  assert(!strcmp(r.top[0].name, "solo") && r.top[0].watts == 3 && r.top[1].name[0] == 0 && r.other_watts == 0);
  // more names than it keeps: the extra consumption stays in the total and ends up in "other"
  m.seconds = 60;
  for (int i = 0; i < NAMES_MAX + 4; i++) { snprintf(name, sizeof name, "n%d", i); minute_add(&m, name, 1, 0, 0, 60, 1); }
  minute_close(&m, 779, &r);
  assert(fabsf(r.total_watts - (NAMES_MAX + 4)) < 1e-3f && fabsf(r.other_watts - (NAMES_MAX - 4)) < 1e-3f);

  // reply to "procs": one line, names and paths with awkward characters made harmless
  char js[1024];
  assert(json_string(js, sizeof js, "a\"b\\c\nd\x7f") > 0 && !strcmp(js, "\"a\\\"b\\\\c\\u000ad\\u007f\""));
  assert(json_string(js, sizeof js, "caff\xc3\xa8 \xe2\x82\xac \xf0\x9f\x98\x80") > 0 && !strcmp(js, "\"caff\xc3\xa8 \xe2\x82\xac \xf0\x9f\x98\x80\""));
  assert(json_string(js, sizeof js, "x\xff\xc3" "a\xe2\x82\xed\xa0\x80\xc0\xaf") > 0 && !strcmp(js, "\"x??a???????\""));
  assert(json_string(js, 4, "abcdef") == -1);
  Proc a = {.pid = 812, .uid = 501, .name = "java", .hint = "Gradle daemon", .watts = 9.6f, .cpu = 612, .memory = 4187593113ull};
  Proc b = {.pid = 1, .uid = 0, .name = "we\"ird\n", .hint = "", .watts = 0.25f};
  const Proc *rows[] = {&a, &b}; const char *paths[] = {"/Library/Java/bin/java", ""};
  assert(procs_json(js, sizeof js, 1796209975.7, 5, 26.4, rows, paths, 2) > 0);
  assert(!strcmp(js, "{\"updated\":1796209975.7,\"interval\":5.0,\"total_watts\":26.40,\"processes\":["
                     "{\"pid\":812,\"uid\":501,\"name\":\"java\",\"path\":\"/Library/Java/bin/java\",\"hint\":\"Gradle daemon\","
                     "\"watts\":9.60,\"cpu\":612.0,\"memory\":4187593113},"
                     "{\"pid\":1,\"uid\":0,\"name\":\"we\\\"ird\\u000a\",\"path\":\"\",\"hint\":\"\",\"watts\":0.25,\"cpu\":0.0,\"memory\":0}]}\n"));
  assert(procs_json(js, sizeof js, 0, 0, 0, rows, paths, 0) > 0 && strstr(js, "\"processes\":[]}\n"));
  assert(procs_json(js, 80, 1, 5, 1, rows, paths, 2) == -1);
  test_resp();
}

// (9 Dec 2026) Each fan's levels on its own limits (level_rpm): the curve's rpm where the fan reaches them, the others
// spread below its maximum on a slower fan, the same share of its maximum on a faster one.
static void test_levels(void) {
  const Curve *m = &MODERATE, *a = &AGGRESSIVE;
  // the reference fan (16" M2 to M5 Pro/Max, 5777 rpm): the curves' rpm, exactly
  for (int l = 0; l < NLEVELS; l++)
    assert(level_rpm(a, l, 1200, REF_MAX) == a->rpm[l] && level_rpm(m, l, 1300, REF_MAX) == m->rpm[l]);
  // the 16" M1 Pro of 9 Dec: 1499 to 4296 rpm (fan 0) and 4744 (fan 1). Aggressive's 4300 and 5000 were both the
  // maximum on fan 0; now the levels under 4296 stay, and the two above and the maximum share 3500 to 4296 in three
  // equal steps. 4300 is under fan 1's 4744: it stays there
  static const float a0[NLEVELS] = {0, 2800, 3500, 3765, 4031, -1}, a1[NLEVELS] = {0, 2800, 3500, 4300, 4522, -1};
  static const float m0[NLEVELS] = {0, 2500, 3200, 4000, 4148, -1}, m1[NLEVELS] = {0, 2500, 3200, 4000, 4372, -1};
  // the 14" M4/M5 Pro/Max (7826 rpm): every level louder, the same share of its maximum
  static const float a7[NLEVELS] = {0, 3793, 4741, 5825, 6773, -1}, m7[NLEVELS] = {0, 3387, 4335, 5419, 6502, -1};
  // a maximum of 2500 keeps no level (Moderate's 2500 is not under it): they all share the minimum to the maximum,
  // 200.2 rpm apart
  static const float tiny[NLEVELS] = {0, 1699, 1899, 2100, 2300, -1};
  for (int l = 0; l < NLEVELS; l++) {
    assert(level_rpm(a, l, 1499, 4296) == a0[l] && level_rpm(a, l, 1499, 4744) == a1[l]);
    assert(level_rpm(m, l, 1499, 4296) == m0[l] && level_rpm(m, l, 1499, 4744) == m1[l]);
    assert(level_rpm(a, l, 2317, 7826) == a7[l] && level_rpm(m, l, 2317, 7826) == m7[l]);
    assert(level_rpm(a, l, 1499, 2500) == tiny[l] && level_rpm(m, l, 1499, 2500) == tiny[l]);
    // a fan of 5349 rpm (the 16" M5 Pro, if its fan 0 reads so) has every level under its maximum: the curve's rpm
    assert(level_rpm(a, l, 1499, 5349) == a->rpm[l] && level_rpm(m, l, 1499, 5349) == m->rpm[l]);
    // a Mac mini (4900 rpm): all of Moderate is under it, even 4800; Aggressive's 5000 is not, so it shares 4300 to 4900
    static const float mini_a[NLEVELS] = {0, 2800, 3500, 4300, 4600, -1};
    assert(level_rpm(m, l, 1499, 4900) == m->rpm[l] && level_rpm(a, l, 1499, 4900) == mini_a[l]);
    // every level faster than the one below on every fan, and none above the maximum
    if (l > 1 && l < NLEVELS - 1) assert(a0[l] > a0[l - 1] && a1[l] > a1[l - 1] && m0[l] > m0[l - 1] && tiny[l] > tiny[l - 1]);
    if (l > 0 && l < NLEVELS - 1) assert(a0[l] < 4296 && m1[l] < 4744 && a7[l] > a->rpm[l] && tiny[l] < 2500);
  }
  // never slower than before: a level under the fan's maximum is the curve's rpm (or the minimum, if that is higher),
  // and on a faster fan every level is faster; only the levels at or above the maximum are spread under it
  static const float any[][2] = {{1499, 4296}, {1499, 4744}, {1200, 5349}, {1200, REF_MAX}, {2317, 7826}, {1499, 2500}, {1, FAN_MAX_LOW}, {1, FAN_MAX_HIGH}};
  for (size_t i = 0; i < sizeof any / sizeof *any; i++)
    for (int k = 0; k < 2; k++)
      for (int l = 1; l < NLEVELS - 1; l++) {
        const Curve *c = k ? a : m;
        float v = level_rpm(c, l, any[i][0], any[i][1]);
        assert(v >= any[i][0] && v <= any[i][1]);
        if (any[i][1] >= REF_MAX) assert(v >= c->rpm[l]);
        else if (c->rpm[l] < any[i][1]) assert(v == (c->rpm[l] > any[i][0] ? c->rpm[l] : any[i][0]));
        if (l > 1) assert(v > level_rpm(c, l - 1, any[i][0], any[i][1]));
      }
  // never below the minimum: a level the fan reaches but under its minimum runs at the minimum
  assert(level_rpm(m, 1, 2600, 4296) == 2600 && level_rpm(m, 2, 2600, 4296) == 3200);
  // a level exactly at the maximum is not under it: Moderate's 4800 on a fan of 4800 shares 4000 to 4800
  assert(level_rpm(m, 4, 1499, 4800) == 4400 && level_rpm(m, 3, 1499, 4800) == 4000);
  // a fan that keeps none spreads from its minimum: 1499 to 2000 rpm in five steps
  assert(level_rpm(a, 1, 1499, 2000) == 1599 && level_rpm(a, 4, 1499, 2000) == 1900 && level_rpm(a, NLEVELS - 1, 1499, 2000) == -1);
  assert(level_rpm(a, 0, 1499, 4296) == 0);
  // limits that are not plausible: never read (0), a maximum not above the minimum, not a number, or one no fan has.
  // fan_clamp never keeps them (smc.h), so no fan fancurve drives has them; level_rpm leaves the curve's rpm as they are
  static const float bad[][2] = {{0, 0}, {1499, 1499}, {4296, 1499}, {NAN, 4296}, {1499, NAN}, {1499, INFINITY},
                                 {-INFINITY, 4296}, {0, 4296}, {-5, 4296}, {500, 900}, {1499, 20001}, {1499, 65535}};
  for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
    assert(!fan_limits_plausible(bad[i][0], bad[i][1]));
    for (int l = 0; l < NLEVELS; l++) assert(level_rpm(a, l, bad[i][0], bad[i][1]) == a->rpm[l]);
  }
  assert(fan_limits_plausible(1499, 4296) && fan_limits_plausible(1, FAN_MAX_LOW) && fan_limits_plausible(1499, FAN_MAX_HIGH));
  assert(!fan_limits_plausible(500, 999));
  // the highest level a scaling can give stays a number the state writes in five digits
  assert(level_rpm(a, 4, 1, FAN_MAX_HIGH) == 17310);
  // a change of profile starts from the new curve's highest level at or below each fan's speed (use_curve), on every
  // fan's own levels (the maximum stays the maximum, a speed under the new curve's lowest level starts there), and
  // no higher: the next level would be louder on some fan. One fan at a time, then the M1 Pro's two
  static const float lim[][2] = {{1499, 4296}, {1499, 4744}, {1200, REF_MAX}, {1499, 5349}, {2317, 7826}, {1499, 2000}, {0, 0}, {1499, 90000}};
  const size_t nlim = sizeof lim / sizeof *lim;
  State s; double now = 0;
  for (size_t i = 0; i <= nlim; i++) {
    float fans[FAN_MAX_COUNT][2] = {{0}};
    if (i < nlim) { fans[0][0] = lim[i][0]; fans[0][1] = lim[i][1]; }
    else { fans[0][0] = fans[1][0] = 1499; fans[0][1] = 4296; fans[1][1] = 4744; }
    for (int l = 1; l < NLEVELS; l++)
      for (int k = 0; k < 2; k++) {
        const Curve *from = k ? m : a, *to = k ? a : m;
        start(&s, from, now); warm_up(&s, 40, &now);
        use_curve(&s, to, from, l, fans, 0);
        int louder = 0;
        for (int f = 0; f < 2; f++) {
          if (f && i < nlim) break;
          float was = level_rpm(from, l, fans[f][0], fans[f][1]), is = level_rpm(to, s.level, fans[f][0], fans[f][1]);
          assert(was < 0 ? is < 0 : is >= 0 && (is <= was || s.level == 1));
          if (s.level < NLEVELS - 2) louder |= level_rpm(to, s.level + 1, fans[f][0], fans[f][1]) > was;
        }
        assert(l == NLEVELS - 1 || s.level == NLEVELS - 2 || louder);
      }
  }
  // the M1 Pro, every level, both ways. The curves' rpm would say aggressive's 4300 (3765 and 4300 here) to moderate's
  // 4000, louder on fan 0: from there it is moderate's 3200
  { float fans[FAN_MAX_COUNT][2] = {{1499, 4296}, {1499, 4744}};
    static const int to_m[NLEVELS] = {0, 1, 2, 2, 3, 5}, to_a[NLEVELS] = {0, 1, 1, 2, 3, 5};
    for (int l = 1; l < NLEVELS; l++) {
      start(&s, a, now); warm_up(&s, 40, &now); use_curve(&s, m, a, l, fans, 0); assert(s.level == to_m[l]);
      start(&s, m, now); warm_up(&s, 40, &now); use_curve(&s, a, m, l, fans, 0); assert(s.level == to_a[l]);
    }
    // the reference fans: the curves' rpm, as with no limits
    fans[0][1] = fans[1][1] = REF_MAX;
    for (int l = 1; l < NLEVELS; l++) {
      start(&s, a, now); warm_up(&s, 40, &now); use_curve(&s, m, a, l, fans, 0);
      int on_fans = s.level;
      start(&s, a, now); warm_up(&s, 40, &now); use_curve(&s, m, a, l, NULL, 0);
      assert(s.level == on_fans);
    } }
  // the state on the M1 Pro: rpm, target_rpm and down_to_rpm are fan 0's, rpm_fans every fan's
  float m1pro[FAN_MAX_COUNT][2] = {{1499, 4296}, {1499, 4744}};
  char js[2048]; int none[2] = {0, 0};
  Settings set = SETTINGS_DEFAULT; Manual man = {0}; Quiet qt = {0};
  start(&s, a, now); warm_up(&s, 81, &now);
  assert(s.level == 4);
  run(&s, 60, 2, &now);
  Status st = {.s = &s, .state = "running", .act = ACT_CURVE, .t = 60, .sensor = "TVD0", .now = now, .wall = 1.5e9,
               .nfans = 2, .by_apple = none, .error = none, .profile = P_AGGRESSIVE, .set = &set, .energy_error = "",
               .man = &man, .quiet = &qt, .limits = m1pro};
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":4,\"curve_level\":4,\"target_rpm\":4031,\"reason\":\"curve\",\"down_in\":") && strstr(js, "\"down_to_rpm\":3765,"));
  assert(strstr(js, "\"rpm\":[0,2800,3500,3765,4031,-1],\"rpm_fans\":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]],"));
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":false,\"error\":false}],"));
  // a fan without plausible limits is not driven (fan_clamp): null in rpm_fans, the other one its levels, and the
  // fan says why (no_limits). Not even clamped to wrong limits: 65535 would be no better than none
  m1pro[1][1] = 0;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"rpm_fans\":[[0,2800,3500,3765,4031,-1],null],"));
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":false,\"error\":false,\"no_limits\":true}],"));
  m1pro[1][1] = 65535;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"rpm_fans\":[[0,2800,3500,3765,4031,-1],null],"));
  // (10 Dec 2026) who has the fans while fancurve does not drive the ones it would: absent while it drives them, as in
  // the daemons before it; the value the daemon decided, right after "fans"; the pause's end only with macos
  assert(!strstr(js, "fans_by") && !strstr(js, "by_nobody"));
  st.fans_by = BY_LIMITS; st.fans_by_until = 1.5e9 + 600; st.nobody = 3;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, ",\"no_limits\":true}],\"fans_by\":\"limits\",\"power_source\":"));
  assert(!strstr(js, "fans_by_until") && !strstr(js, "by_nobody"));
  st.fans_by = BY_MACOS;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "}],\"fans_by\":\"macos\",\"fans_by_until\":1500000600.0,\"power_source\":"));
  st.fans_by_until = 0;  // a command ended the pause before the next cycle: no time
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"fans_by\":\"macos\",\"power_source\":"));
  st.fans_by_until = NAN;
  assert(status_json(js, sizeof js, &st) > 0 && !strstr(js, "fans_by_until"));
  st.fans_by = BY_MAX_HELD;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "}],\"fans_by\":\"max_held\",\"power_source\":") && !strstr(js, "by_nobody"));
  // nobody: the fans nobody drives say so, the one held at maximum does not
  st.fans_by = BY_NOBODY; st.nobody = 2; m1pro[1][1] = 4744;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},"
                                                       "{\"by_apple\":false,\"error\":false,\"by_nobody\":true}],\"fans_by\":\"nobody\","));
  // a value out of range, or no fans, writes nothing
  st.fans_by = NBY;
  assert(status_json(js, sizeof js, &st) > 0 && !strstr(js, "fans_by") && !strstr(js, "by_nobody"));
  st.fans_by = BY_NOBODY; st.nfans = 0;
  assert(status_json(js, sizeof js, &st) > 0 && !strstr(js, "fans_by") && strstr(js, "\"fans\":[],"));
  st.nfans = 2; st.fans_by = BY_NONE; st.nobody = 0; m1pro[1][1] = 65535;
  // fan 0 not driven: rpm, target_rpm and down_to_rpm are the curve's, as before rpm_fans; the app reads rpm_fans
  m1pro[1][1] = 4744; m1pro[0][1] = NAN;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":5000,") && strstr(js, "\"down_to_rpm\":4300,"));
  assert(strstr(js, "\"rpm\":[0,2800,3500,4300,5000,-1],\"rpm_fans\":[null,[0,2800,3500,4300,4522,-1]],"));
  m1pro[0][1] = 4296;
  // manual and the maximum say what they always said
  st.act = ACT_MAX;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":-1,\"reason\":\"emergency\""));
  st.act = ACT_MANUAL; st.manual_rpm = 2900;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":2900,\"reason\":\"manual\""));
  // one fan: one array
  st.act = ACT_CURVE; st.nfans = 1;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"rpm_fans\":[[0,2800,3500,3765,4031,-1]],"));
}

int main(void) {
  const Curve *m = &MODERATE;
  // sensors
  assert(is_chip_sensor("Tp00") && is_chip_sensor("TPD0") && is_chip_sensor("TCMb") && is_chip_sensor("TVD0"));
  assert(!is_chip_sensor("TVMX") && !is_chip_sensor("TVmS") && !is_chip_sensor("TVS1") && !is_chip_sensor("TaLP"));
  // the other chips: E cores (M1-M4), the quads of the base M1, TCMz; the minimums and maximums since Tf started do not
  assert(is_chip_sensor("Te05") && is_chip_sensor("Tp2z") && is_chip_sensor("Te3z") && is_chip_sensor("TCMz"));
  assert(is_chip_sensor("Tf04") && is_chip_sensor("Tf0E") && is_chip_sensor("TfC5") && is_chip_sensor("TfCD"));
  assert(!is_chip_sensor("Tf06") && !is_chip_sensor("Tf16") && !is_chip_sensor("Tf45") && !is_chip_sensor("Th1z"));

  // curve and hysteresis; the highest level is the maximum
  assert(m->rpm[0] == 0 && m->rpm[NLEVELS - 1] < 0);
  assert(next_level(m, 0, 50) == 0 && next_level(m, 0, 69) == 1 && next_level(m, 0, 99) == NLEVELS - 1);
  assert(next_level(m, 2, 73) == 2);   // 73 < 75 but not by 4 degrees: it stays
  assert(next_level(m, 2, 70) == 1);   // 70 + 4 < 75: steps down
  assert(next_level(m, 3, 40) == 0);   // fully cooled: automatic in one go
  // The checks below were written for held_level, which after the wait dropped straight to the level the average asked
  // for (from maximum to off in one go). The descent is now one level at a time (come_down): same waits where the
  // rule is the same, new values where it changed. d: a curve state driven by hand.
  State d = {.c = m, .level = 2, .warm = WARM};
#define DOWN(avg_, t_, now_) (d.avg = (avg_), d.level = come_down(&d, (t_), (now_)))
  assert(DOWN(70, 70, 100) == 2 && DOWN(70, 70, 250) == 2);            // one level: waits 3 minutes
  assert(DOWN(77, 77, 260) == 2 && d.low_since == 0);                  // climbs back: the wait restarts
  assert(DOWN(70, 70, 270) == 2 && DOWN(70, 70, 449) == 2 && DOWN(70, 70, 450) == 1 && d.last_down == 450);
  // two levels or more lower: 1 minute as before, then one level every 30 s (it was straight to the level asked
  // for), and the lowest speed is kept 90 s before the fans go back to Apple (it was 3 minutes)
  assert(down_wait(&(State){.c = m, .level = 3, .avg = 76}) == HOLD && down_wait(&(State){.c = m, .level = 3, .avg = 70}) == HOLD_FAR);
  assert(down_wait(&(State){.c = m, .level = 1, .avg = 50}) == HOLD_LAST && down_wait(&(State){.c = m, .level = 1, .avg = 50, .mode = DOWN_FAST}) == HOLD_LAST);
  // ...and for the rest of that descent: the hop to the level the average asks for is one level, but it is no new request
  assert(down_wait(&(State){.c = m, .level = 2, .avg = 66, .low_since = 100, .last_down = 130}) == STEP_SLOW && STEP_SLOW == 30 && HOLD_FAR == 60);
  assert(down_wait(&(State){.c = m, .level = 2, .avg = 66, .low_since = 140, .last_down = 130}) == HOLD);
  d = (State){.c = m, .level = 3, .warm = WARM};
  assert(DOWN(60, 60, 100) == 3 && DOWN(60, 60, 159) == 3 && DOWN(60, 60, 160) == 2);
  assert(DOWN(60, 60, 189) == 2 && DOWN(60, 60, 190) == 1);
  assert(DOWN(60, 60, 279) == 1 && DOWN(60, 60, 280) == 0 && DOWN(60, 60, 285) == 0 && d.low_since == 0);
  // a drop that halfway becomes a one-level jump: the full 3 minutes, counted from the earlier start
  d = (State){.c = m, .level = 3, .warm = WARM};
  assert(DOWN(60, 60, 100) == 3 && DOWN(76, 76, 110) == 3 && d.low_since == 100);
  assert(DOWN(76, 76, 165) == 3 && DOWN(76, 76, 279) == 3 && DOWN(76, 76, 280) == 2);
  // a drop interrupted by the average going back over the threshold minus hysteresis: the wait restarts from scratch, as always
  d = (State){.c = m, .level = 3, .warm = WARM};
  assert(DOWN(60, 60, 100) == 3 && DOWN(79, 79, 110) == 3 && d.low_since == 0);
  assert(DOWN(60, 60, 140) == 3 && DOWN(60, 60, 199) == 3 && DOWN(60, 60, 200) == 2);
  // never below what the chip asks for right now: with the wait over, a reading still in the band keeps the level
  d = (State){.c = m, .level = 3, .warm = WARM};
  assert(DOWN(60, 60, 100) == 3 && DOWN(60, 83, 160) == 3 && DOWN(60, 82, 165) == 3 && DOWN(60, 81.9f, 170) == 2);
  assert(DOWN(60, 76, 200) == 2 && DOWN(60, 74, 205) == 1);
  // going up is at once and to wherever the average asks, and it tells the caller to look for who is responsible
  assert(d.climbed == 0 && DOWN(90, 90, 210) == 4 && d.climbed == 1 && d.last_down == 0 && d.low_since == 0);
  // the responsible process is done (DOWN_FAST): the first level at once, then one every 20 s, the landing 90 s
  d = (State){.c = m, .level = 5, .warm = WARM, .mode = DOWN_FAST};
  assert(down_wait(&d) == 0 && down_wait(&(State){.c = m, .level = 5, .avg = 60, .mode = DOWN_FAST, .last_down = 9}) == STEP && STEP == 20);
  assert(DOWN(60, 60, 100) == 4 && DOWN(60, 60, 105) == 4 && DOWN(60, 60, 119) == 4 && DOWN(60, 60, 120) == 3);
  assert(DOWN(60, 60, 140) == 2 && DOWN(60, 60, 160) == 1 && DOWN(60, 60, 249) == 1 && DOWN(60, 60, 250) == 0);
  // ...but only as far as the average allows: at 80 °C it stops at 4000 rpm, the level of that band with its hysteresis
  d = (State){.c = m, .level = 5, .warm = WARM, .mode = DOWN_FAST};
  assert(DOWN(80, 80, 100) == 4 && DOWN(80, 80, 120) == 3 && DOWN(80, 80, 140) == 3 && DOWN(80, 80, 500) == 3);
  // Still busy: three minutes between the upper levels, then 90 seconds before returning to Apple. (At 66 °C: these
  // ran at 60, where a cool chip now lets go of the hold; moderate's first threshold less the hysteresis is 64.)
  d = (State){.c = m, .level = 5, .warm = WARM, .mode = DOWN_HOLD};
  assert(down_wait(&(State){.c = m, .level = 5, .avg = 40, .mode = DOWN_HOLD}) == HOLD);
  assert(down_wait(&(State){.c = m, .level = 1, .avg = 40, .mode = DOWN_HOLD, .last_down = 9}) == HOLD_LAST);
  assert(DOWN(66, 66, 100) == 5 && DOWN(66, 66, 279) == 5 && DOWN(66, 66, 280) == 4 && DOWN(66, 66, 459) == 4);
  // and when it finishes while the fans were held, they start coming down in that cycle
  d.mode = DOWN_FAST;
  assert(DOWN(66, 66, 300) == 3 && DOWN(66, 66, 319) == 3 && DOWN(66, 66, 320) == 2);
  // if it gets busy again they hold again, from the last step
  d.mode = DOWN_HOLD;
  assert(DOWN(66, 66, 340) == 2 && DOWN(66, 66, 499) == 2 && DOWN(66, 66, 500) == 1 && !d.cool);
  assert(DOWN(60, 60, 589) == 1 && DOWN(60, 80, 590) == 1 && DOWN(60, 60, 591) == 0);
  // Still busy, but the chip is cool: the average has been low enough for automatic (under 64 °C) for a minute in a
  // row. The hold lets go and the fans come down as with nobody to name: a level every 30 s, the lowest speed for
  // 90 s. On 7 Dec 2026 the maximum was held 3 minutes a level on a chip at 54 °C
  d = (State){.c = m, .level = 5, .warm = WARM, .mode = DOWN_HOLD};
  assert(DOWN(54, 54, 100) == 5 && DOWN(54, 54, 159) == 5 && !d.cool && down_mode(&d) == DOWN_HOLD && down_wait(&d) == HOLD);
  assert(DOWN(54, 54, 160) == 4 && d.cool && down_mode(&d) == DOWN_COOL && COOL == 60);
  assert(DOWN(54, 54, 189) == 4 && DOWN(54, 54, 190) == 3 && DOWN(54, 54, 220) == 2 && DOWN(54, 54, 250) == 1);
  assert(DOWN(54, 54, 339) == 1 && DOWN(54, 54, 340) == 0 && DOWN(54, 54, 345) == 0 && !d.cool && !d.cool_since);
  // a dip shorter than a minute does not: back over 64 °C the count starts over, and the hold was never interrupted
  d = (State){.c = m, .level = 5, .warm = WARM, .mode = DOWN_HOLD};
  assert(DOWN(54, 54, 100) == 5 && DOWN(54, 54, 155) == 5 && DOWN(66, 66, 156) == 5 && !d.cool_since && d.low_since == 100);
  assert(DOWN(54, 54, 160) == 5 && DOWN(54, 54, 219) == 5 && !d.cool && DOWN(54, 54, 220) == 4 && d.cool);
  // the process heats the chip again halfway down: the hold is back, 3 minutes from the last step, and over a
  // threshold the fans go up at once, as always
  assert(DOWN(66, 66, 250) == 4 && !d.cool && down_wait(&d) == HOLD && DOWN(66, 66, 399) == 4 && DOWN(66, 66, 400) == 3);
  assert(d.climbed == 0 && DOWN(90, 90, 405) == 4 && d.climbed == 1 && !d.cool);
  // only a process still at work is let go of: one that is done, or nobody to name, come down as they did
  assert(down_mode(&(State){.mode = DOWN_FAST, .cool = 1}) == DOWN_FAST && down_mode(&(State){.mode = DOWN_SLOW, .cool = 1}) == DOWN_SLOW);
  assert(down_mode(&(State){.mode = DOWN_HOLD, .cool = 1, .land = 1}) == DOWN_SLOW && down_mode(&(State){.mode = DOWN_FAST, .land = 1}) == DOWN_SLOW);
#undef DOWN
  assert(smooth(m, 60, 90, 5) < 66);   // a 5 s spike moves the average little
  assert(smooth(m, 70, 100, 20) > 84); // after 20 s without readings the new one weighs more (it would be 75 with 1/6)

  State s; double now = 1000;
  // start with a spike (91 °C) and then a lukewarm chip: it stays on automatic, the average of the 5 readings is 58
  start(&s, m, now);
  float spike[] = {91, 50, 50, 50, 50};
  for (int i = 0; i < WARM; i++) { assert(warming(&s)); assert(step(&s, spike[i], now += 1) == 0); }
  assert(!warming(&s) && s.avg > 58 && s.avg < 59);
  // at a sustained 99 °C the curve reaches the maximum by itself
  assert(run(&s, 99, 30, &now) == NLEVELS - 1);
  // the emergency holds during the restart too: 106 twice in a row -> maximum at once
  start(&s, m, now);
  assert(step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0);
  assert(step(&s, 106, now += 1) == 0 && step(&s, 106, now += 1) == LEVEL_MAX);
  // start with a hot chip: at the fifth reading the right level, with no hysteresis or waits
  start(&s, m, now);
  assert(warm_up(&s, 85, &now) == 3);
  // emergency on real spikes: from lukewarm (60), a single spike at 106 is not enough, two in a row are;
  // between 100 and 105 the maximum stays; under 100 it goes back to the curve (here 3200) without waits
  now += 3600; start(&s, m, now);
  assert(warm_up(&s, 60, &now) == 0);
  assert(step(&s, 106, now += 5) == 0);
  assert(step(&s, 106, now += 5) == LEVEL_MAX);
  assert(step(&s, 102, now += 5) == LEVEL_MAX);
  assert(step(&s, 98, now += 5) == 2);
  // silent sensors: 2 readings keep the level, at the third maximum; when they come back there is no 3-minute wait
  assert(step(&s, -1, now += 5) == 2 && step(&s, -1, now += 5) == 2);
  assert(step(&s, -1, now += 5) == LEVEL_MAX);
  assert(step(&s, 80, now += 5) == 2);
  // wake with a cold chip: straight down at the first reading, then the average of the 5
  now += 3600;
  assert(step(&s, 45, now) == 0 && warming(&s));
  for (int i = 0; i < WARM - 1; i++) assert(step(&s, 45, now += 1) == 0);
  assert(!warming(&s));
  // wake with a spike (80 °C) and a cold chip: the fans do not start
  now += 3600;
  float wake[] = {80, 45, 45, 45, 45};
  for (int i = 0; i < WARM; i++) assert(step(&s, wake[i], now += 1) == 0);
  // wake with the chip still hot: keeps the previous level (4000) and at the fifth reading goes up to 4800
  start(&s, m, now); warm_up(&s, 85, &now);
  now += 3600;
  for (int i = 0; i < WARM - 1; i++) assert(step(&s, 90, now += 1) == 3);
  assert(step(&s, 90, now += 1) == 4);
  // start without sensors: at the third failed reading, maximum
  start(&s, m, now);
  assert(step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == LEVEL_MAX);
  // hot wake with a low first reading: one second on Apple, then the previous level again (4000), and at the fifth
  // reading the one from the average (88.4 -> 4800)
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  float low_first[] = {62, 95, 95, 95, 95}; int want_low_first[] = {0, 3, 3, 3, 4};
  for (int i = 0; i < WARM; i++) assert(step(&s, low_first[i], now += 1) == want_low_first[i]);
  // at the end of the restart the average of the 5 readings counts, not the last one (60) nor the previous level (4000): 88 -> 4800
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  float last_low[] = {95, 95, 95, 95, 60};
  for (int i = 0; i < WARM; i++) step(&s, last_low[i], now += 1);
  assert(s.level == 4);
  // intermittent readings during the restart: after 10 s it closes with the ones it has
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  assert(step(&s, 90, now += 1) == 3 && step(&s, -1, now += 1) == 3 && step(&s, -1, now += 5) == 3);
  assert(step(&s, 90, now += 5) == 4 && !warming(&s));
  // a failed reading in the middle does not break the 105 °C streak
  start(&s, m, now); warm_up(&s, 60, &now);
  assert(step(&s, 106, now += 5) == 0 && step(&s, -1, now += 5) == 0 && step(&s, 106, now += 5) == LEVEL_MAX);

  // the case of 2 Dec: at maximum with the average at 95, the load ends and the readings collapse to 60. It used to
  // be 1 minute at maximum and then straight to Apple; now, with nobody to name, the same minute at maximum and then
  // one level every 30 s, 90 s at the lowest speed and only then Apple: never two levels in one cycle. Both curves
  const Curve *both[] = {&MODERATE, &AGGRESSIVE};
  for (int k = 0; k < 2; k++) {
    start(&s, both[k], now); warm_up(&s, 97, &now);
    assert(s.level == NLEVELS - 1);
    double since = 0, at[NLEVELS] = {0}; int n = 0, prev = s.level;
    while (n++ < 100 && s.level > 0) {
      step(&s, 60, now += 5);
      if (!since) since = s.low_since;
      assert(s.level == prev || s.level == prev - 1);
      if (s.level != prev) at[s.level] = now;
      prev = s.level;
    }
    assert(since > 0 && at[4] - since == HOLD_FAR && at[3] - at[4] == STEP_SLOW && at[2] - at[3] == STEP_SLOW && at[1] - at[2] == STEP_SLOW);
    // 60 °C: Apple for moderate 90 s later; aggressive stays on its first step, which starts at 62 with 4 °C of hysteresis
    assert(k ? s.level == 1 && n > 100 : s.level == 0 && at[0] - at[1] == HOLD_LAST);
  }
  // the same when the process that made the heat is done: the first level in the cycle the average allows it, then
  // one every 20 s; and while it is still at work, the maximum stays for 3 minutes
  start(&s, &AGGRESSIVE, now); warm_up(&s, 97, &now);
  s.mode = DOWN_FAST;
  { double since = 0, at[NLEVELS] = {0}; int prev = s.level;
    for (int n = 0; n < 100 && s.level > 1; n++) {
      step(&s, 60, now += 5);
      if (!since) since = s.low_since;
      if (s.level != prev) { assert(s.level == prev - 1); at[s.level] = now; }
      prev = s.level;
    }
    assert(at[4] == since && at[3] - at[4] == STEP && at[2] - at[3] == STEP && at[1] - at[2] == STEP); }
  start(&s, &AGGRESSIVE, now); warm_up(&s, 97, &now);
  s.mode = DOWN_HOLD;
  run(&s, 60, 2, &now);
  { double since = s.low_since; assert(since > 0);
    while (now - since < HOLD - 5) { step(&s, 60, now += 5); assert(s.level == NLEVELS - 1); }
    assert(step(&s, 60, now += 5) == NLEVELS - 2 && !s.cool); }
  // ...unless the readings fall to 54 °C: aggressive's average is under 58 half a minute later, a minute after that
  // the first level goes, then one every 30 s, and Apple 90 s after the lowest speed
  start(&s, &AGGRESSIVE, now); warm_up(&s, 97, &now);
  s.mode = DOWN_HOLD;
  { double cool = 0, at[NLEVELS] = {0}; int prev = s.level;
    for (int n = 0; n < 100 && s.level > 0; n++) {
      step(&s, 54, now += 5);
      if (!cool) cool = s.cool_since;
      assert(s.level == prev || s.level == prev - 1);
      if (s.level != prev) at[s.level] = now;
      prev = s.level;
    }
    assert(cool > s.low_since && at[4] - cool == COOL && at[3] - at[4] == STEP_SLOW && at[2] - at[3] == STEP_SLOW);
    assert(at[1] - at[2] == STEP_SLOW && s.level == 0 && at[0] - at[1] == HOLD_LAST); }
  // and the state says which wait applies: 10 s into a drop, 50 s are left, not 170, and the next level is one down
  char fjs[2048]; int fa[2] = {0, 0};
  Settings fset = SETTINGS_DEFAULT; Manual fman = {0}; Quiet fquiet = {0};
  start(&s, m, now); warm_up(&s, 97, &now);
  while (!s.low_since) step(&s, 60, now += 5);
  run(&s, 60, 2, &now);
  Status far = {.s = &s, .state = "running", .act = ACT_CURVE, .t = 60, .sensor = "TVD0", .now = now, .wall = 1.5e9,
                .nfans = 2, .by_apple = fa, .error = fa, .profile = P_MODERATE, .set = &fset, .energy_error = "", .man = &fman, .quiet = &fquiet};
  assert(down_wait(&s) == HOLD_FAR && status_json(fjs, sizeof fjs, &far) > 0);
  assert(strstr(fjs, "\"target_rpm\":-1,\"reason\":\"curve\",\"down_in\":50,\"down_to_rpm\":4800,\"down_hold\":60,"));
  assert(strstr(fjs, "\"descent\":{\"reason\":\"no_process\",\"process\":null},"));
  // who the fans wait for: the responsible process while it works, and once it is done; never in DarkWake
  Resp fr = {.state = RESP_BUSY, .pid = 812, .start = 7, .name = "ja\"va", .hint = "Gradle daemon", .cpu = 612.4f};
  far.resp = &fr; s.mode = DOWN_HOLD;
  assert(status_json(fjs, sizeof fjs, &far) > 0);
  assert(strstr(fjs, "\"descent\":{\"reason\":\"process_busy\",\"process\":{\"pid\":812,\"name\":\"ja\\\"va\",\"hint\":\"Gradle daemon\",\"cpu\":612}},"));
  assert(strstr(fjs, ",\"down_hold\":180,"));
  // a cool chip lets go of the hold: its own reason, the process still named, the wait of the slower way down
  s.cool = 1;
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, ",\"down_hold\":60,"));
  assert(strstr(fjs, "\"descent\":{\"reason\":\"chip_cool\",\"process\":{\"pid\":812,\"name\":\"ja\\\"va\",\"hint\":\"Gradle daemon\",\"cpu\":612}},"));
  // (9 Dec) the longest status, for write_status's 4 KB (status_json says the bound): ten fans in error, with Apple and
  // not turning, five-digit levels on every one (rpm_fans), the process named with 32 bytes that are all escapes, an
  // energy error, a pending choice, an event and all the optional lid fields
  { char big[4096]; int ten[FAN_MAX_COUNT], pend[2] = {2, 2}; float wide[FAN_MAX_COUNT][2];
    for (int f = 0; f < FAN_MAX_COUNT; f++) { ten[f] = 1; wide[f][0] = 1; wide[f][1] = FAN_MAX_HIGH; }
    Resp wr = fr; Status w = far;
    memset(wr.name, 1, 32); wr.name[32] = 0; wr.pid = 2147483647; wr.cpu = 99999;
    w.nfans = FAN_MAX_COUNT; w.by_apple = ten; w.error = ten; w.not_turning = ten; w.limits = wide; w.resp = &wr;
    w.energy_error = "powermode 2 not in effect on battery"; w.pending = pend; w.battery_low = 1;
    w.ev_seq = 4294967295u; w.ev_type = EV_MANUAL_OFF_MAX; w.ev_time = 1.5e9;
    w.fans_by = BY_NOBODY; w.nobody = (1u << FAN_MAX_COUNT) - 1;  // (10 Dec) and nobody drives any of them
    w.batt = BATT_OK; w.batt_c = 89.94f; w.lid_shown = 1; w.lid = 0; w.causes_sleep = 0; w.sleep_disabled = 0;  // (13 Dec)
    Lid ladder = {.armed = 0, .level = LID_L2, .latched = 1, .reason = "battery_rising"};
    char reason[L3_RECORD]; memset(reason, 'x', sizeof reason - 1); reason[sizeof reason - 1] = 0;
    w.lid_awake = &ladder; w.lid_blocked = "assertion_failed";
    Guard guard = {0};
    GuardAct latest = {.action = GUARD_SHUTDOWN, .low_power = 1, .reason = "battery_rising",
                       .time = 99999999999.9, .woke_at = 99999999999.9};
    w.lid_guard = &guard; w.lid_guard_act = &latest;
    w.lid_trip_time = w.lid_slept_time = w.lid_woke_time = 99999999999.9;
    w.shutdown_time = 99999999999LL; w.shutdown_reason = reason;
    int len = status_json(big, sizeof big, &w);
    assert(len > 0 && len < 3300 && strstr(big, "\"rpm_fans\":[[0,8655,11078,13848,16618,-1],"));
    assert(strstr(big, "\"battery_temp\":89.9,\"lid\":{\"closed\":false,\"causes_sleep\":false,\"sleep_disabled\":false},\"lid_awake\":"));
    assert(strstr(big, ",\"slept_at\":99999999999.9,\"woke_at\":99999999999.9,\"slept_for_heat\":false,\"blocked\":"));
    assert(strstr(big, "\"last_shutdown\":{\"time\":99999999999,") && strstr(big, reason));
    assert(strstr(big, "\"lid_guard\":{\"enabled\":true,\"state\":\"idle\",\"asking_since\":null,\"held\":false,"
                      "\"sleep_disabled\":false,\"acted\":{\"action\":\"shutdown\",\"reason\":\"battery_rising\","
                      "\"low_power\":true,\"time\":99999999999.9,\"woke_at\":99999999999.9}}"));
    assert(strstr(big, "{\"by_apple\":true,\"error\":true,\"by_nobody\":true,\"not_turning\":true}],\"fans_by\":\"nobody\","));
    // the pause's end is shorter than ten by_nobody: macos never comes with them
    w.fans_by = BY_MACOS; w.fans_by_until = 99999999999.9;
    assert(status_json(big, sizeof big, &w) < len);
    assert(strstr(big, ",[0,8655,11078,13848,16618,-1]],") && strstr(big, "\"name\":\"\\u0001\\u0001")); }
  fr.state = RESP_ENDED; s.mode = DOWN_FAST;
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, "\"descent\":{\"reason\":\"process_done\",\"process\":{\"pid\":812,"));
  assert(strstr(fjs, "\"down_in\":0,\"down_to_rpm\":4800,\"down_hold\":0,"));
  far.dark = 1; s.mode = DOWN_SLOW;
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, "\"descent\":{\"reason\":\"no_process\",\"process\":null},"));
  far.dark = 0; far.act = ACT_MAX;  // at the safety maximum nobody is waited for
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, "\"descent\":null,"));
  // the Apple profile bringing the fans down: the moderate curve at work under it, as in Power Nap, 20 s a level
  // and nobody waited for, though the process is at work on a cool chip; then Apple
  far.act = ACT_CURVE; far.profile = P_APPLE; fr.state = RESP_BUSY; s.mode = DOWN_HOLD; s.cool = 1; s.land = 1;
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, "\"reason\":\"curve\",\"down_in\":") && strstr(fjs, "\"down_to_rpm\":4800,\"down_hold\":20,"));
  assert(strstr(fjs, "\"curve\":{\"thresholds\":[68,75,82,88,94]") && strstr(fjs, "\"profile\":\"apple\""));
  assert(strstr(fjs, "\"descent\":{\"reason\":\"no_process\",\"process\":null},"));
  s.land = 0; s.cool = 0; s.mode = DOWN_SLOW; fr.state = RESP_ENDED; far.act = ACT_APPLE;
  assert(status_json(fjs, sizeof fjs, &far) > 0 && strstr(fjs, "\"reason\":\"apple\",\"down_in\":null") && strstr(fjs, "\"curve\":null"));

  // fan: it stays with Apple only if on automatic it already spins at least as fast as the curve
  assert(fan_decision(0, 4800, 2500, 0) == 2 && fan_decision(0, 2460, 2500, 0) == 2);
  assert(fan_decision(0, 0, 2500, 0) == 1 && fan_decision(-1, 4800, 2500, 0) == 0 && fan_decision(-1, 1200, 2500, 0) == 1);
  assert(fan_decision(0, NAN, 2500, 0) == 1 && fan_decision(0, INFINITY, 2500, 0) == 1);
  assert(fan_decision(1, 2550, 2500, 0) == 0 && fan_decision(1, 3200, 2500, 0) == 1);
  // with Ftst at 1 no fan stays on automatic; the ones that are already ours are not rewritten
  assert(fan_decision(0, 4800, 2500, 1) == 1 && fan_decision(1, 2550, 2500, 1) == 0);
  // with Ftst not proven 0 a mode that cannot be read is not "already fine", whatever the target (F03)
  assert(fan_decision(-1, 4800, 2500, 1) == 1 && fan_decision(-1, 2500, 2500, 1) == 1);
  // macOS not giving up the fans: unlock with Ftst, wait, then 10 minutes with Apple
  Take tk = {0};
  assert(take_step(&tk, 0, 0, 0, 100) == TAKE_NONE && !tk.waiting);
  assert(take_step(&tk, 1, 0, 0, 105) == TAKE_UNLOCK && tk.waiting && tk.fast);
  assert(take_step(&tk, 1, 1, 0, 106) == TAKE_WAIT && take_step(&tk, 1, 1, 0, 134) == TAKE_WAIT);
  assert(take_step(&tk, 0, 1, 0, 135) == TAKE_NONE && !tk.waiting && tk.until == 0);  // it gave up in time
  assert(take_step(&tk, 1, 0, 0, 200) == TAKE_UNLOCK && take_step(&tk, 1, 1, 0, 229) == TAKE_WAIT);
  assert(take_step(&tk, 1, 1, 0, 230) == TAKE_YIELD && !tk.waiting && tk.until == 230 + YIELD_FOR);
  // at maximum (top) the pause is not taken: after the wait everything is given back and the next cycle starts again
  tk = (Take){0};
  assert(take_step(&tk, 1, -1, 1, 0) == TAKE_WAIT && !tk.fast && take_step(&tk, 1, -1, 1, 29) == TAKE_WAIT);
  assert(take_step(&tk, 1, -1, 1, 30) == TAKE_YIELD && tk.until == 0 && take_step(&tk, 1, -1, 1, 35) == TAKE_WAIT);
  tk = (Take){0};  // without the Ftst key (-1), or with Ftst already at 1: it only waits
  assert(take_step(&tk, 1, -1, 0, 0) == TAKE_WAIT && take_step(&tk, 1, -1, 0, 30) == TAKE_YIELD && tk.until == 30 + YIELD_FOR);
  tk = (Take){0};
  assert(take_step(&tk, 1, 1, 0, 0) == TAKE_WAIT);
  // the first read of Ftst failed: the unlock is asked for as soon as it reads 0, and again if the write failed (F10)
  tk = (Take){0};
  assert(take_step(&tk, 1, FTST_UNREADABLE, 0, 0) == TAKE_WAIT && tk.fast && take_step(&tk, 1, 0, 0, 1) == TAKE_UNLOCK);
  assert(take_step(&tk, 1, 0, 0, 2) == TAKE_UNLOCK);
  tk.asked = 1;  // written: not twice in the same wait, even if the fans were given back and Ftst reads 0 again
  assert(take_step(&tk, 1, 0, 0, 3) == TAKE_WAIT && take_step(&tk, 1, 0, 0, 30) == TAKE_YIELD);
  assert(take_step(&tk, 1, 0, 0, 700) == TAKE_UNLOCK && !tk.asked);  // a new wait asks again
  // fans taken back by macOS: three times in 5 minutes they are retaken, at the fourth we give way; old ones do not count
  tk = (Take){0};
  assert(!take_lost(&tk, 1000) && !take_lost(&tk, 1100) && !take_lost(&tk, 1200) && take_lost(&tk, 1290));
  assert(tk.until == 1290 + YIELD_FOR && tk.lost == 0);
  // (it used to expect tk.lost == 1 after 2301: the count restarted from the first loss of each window. Now the
  // window slides, so the three latest stay counted and a fourth within 5 minutes of them gives way, F11)
  assert(!take_lost(&tk, 2000) && !take_lost(&tk, 2100) && !take_lost(&tk, 2200) && !take_lost(&tk, 2301) && tk.lost == 3);
  assert(take_lost(&tk, 2390) && tk.until == 2390 + YIELD_FOR);
  tk = (Take){0};  // the review's sequence: four losses in 46 s across the end of the first window
  assert(!take_lost(&tk, 0) && !take_lost(&tk, 270) && !take_lost(&tk, 285) && !take_lost(&tk, 301) && take_lost(&tk, 316));
  // sensor reading: silent sensors and values too high count as faulty; over a quarter, the reading fails
  Reading r = READING_START;
  for (int i = 0; i < 137; i++) reading_add(&r, 1, 50 + i % 7, i);
  reading_add(&r, 1, 0, 137);  // TfCB on this Mac sits at 0: off, not faulty
  assert(reading_result(&r) == 56 && r.bad == 0 && r.off == 1 && reading_live(&r) == 137);
  r = READING_START;
  reading_add(&r, 1, 80, 0); reading_add(&r, 1, 90, 1); reading_add(&r, 0, 0, 2); reading_add(&r, 1, NAN, 3);
  assert(reading_result(&r) == -1 && r.bad == 2);
  r = READING_START;
  assert(reading_result(&r) == -1);
  // M4 Pro at idle: 51 sensors out of 160 off (0, -4, 3.4 °C) and the others alive, the reading is valid
  r = READING_START;
  for (int i = 0; i < 109; i++) reading_add(&r, 1, 40 + i % 9, i);
  for (int i = 0; i < 51; i++) reading_add(&r, 1, (float[]){0, -4, 3.4f}[i % 3], 109 + i);
  assert(reading_result(&r) == 48 && r.off == 51 && r.bad == 0);
  // ...but not with fewer than a third of the sensors alive, nor with 130 °C or more on over a quarter
  r = READING_START;
  for (int i = 0; i < 9; i++) reading_add(&r, 1, i < 3 ? 60 : 0, i);
  assert(reading_result(&r) == 60);
  reading_add(&r, 1, 5, 9);
  assert(reading_result(&r) == -1);
  r = READING_START;
  for (int i = 0; i < 4; i++) reading_add(&r, 1, i < 2 ? 131 : 70, i);
  assert(reading_result(&r) == -1 && r.bad == 2);
  // a non-number is a fault, never an off sensor
  r = READING_START;
  reading_add(&r, 1, -INFINITY, 0); reading_add(&r, 1, INFINITY, 1); reading_add(&r, 1, NAN, 2); reading_add(&r, 1, 70, 3);
  assert(r.bad == 3 && r.off == 0 && reading_result(&r) == -1);
  // guard: 160 sensors of which 109 alive at the first reading (M4 Max); if more turn off, under half of 109 it is not valid
  r = READING_START;
  for (int i = 0; i < 160; i++) reading_add(&r, 1, i < 55 ? 60 : 0, i);
  assert(reading_result(&r) == 60 && !reading_lost(&r, 109) && !reading_lost(&r, 0));
  r = READING_START;
  for (int i = 0; i < 160; i++) reading_add(&r, 1, i < 54 ? 60 : 0, i);
  assert(reading_result(&r) == 60 && reading_lost(&r, 109));
  // sensor scan: with errors it keeps the missing ones too, without errors the new list applies
  uint32_t old_keys[] = {1, 2, 3}, found[] = {2, 4}, merged[5];
  assert(merge_keys(old_keys, 3, found, 2, 1, merged) == 4 && merged[2] == 1 && merged[3] == 3);
  assert(merge_keys(old_keys, 3, found, 2, 0, merged) == 2);

  // state for the app: null average while measuring, failed reading without a sensor
  char js[2048]; int apple[2] = {0, 1}, err[2] = {0, 0};
  Settings set = SETTINGS_DEFAULT; Manual man = {0}; Quiet qt = {0};
  set.keep_awake = 1;  // the release default, in the dev build too
  // (9 Dec) fans with the reference maximum, the 16" M2 to M5's: the levels are the curves' rpm, as before 9 Dec
  float ref_lim[FAN_MAX_COUNT][2];
  for (int f = 0; f < FAN_MAX_COUNT; f++) { ref_lim[f][0] = 1200 + 100 * (f % 2); ref_lim[f][1] = REF_MAX; }
  Status st = {.s = &s, .state = "running", .act = ACT_APPLE, .t = -1, .sensor = "TVD0", .now = now, .wall = 1.5e9,
               .pid = 42, .nfans = 2, .by_apple = apple, .error = err, .profile = P_MODERATE, .set = &set,
               .energy = {0, 0}, .energy_error = "", .man = &man, .quiet = &qt, .ev_type = EV_NONE, .limits = ref_lim};
  start(&s, m, now);
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "{\"version\":2,\"pid\":42,") && js[strlen(js) - 1] == '\n' && strchr(js, '\n') == js + strlen(js) - 1);
  assert(strstr(js, "\"average\":null") && strstr(js, "\"reading\":null") && strstr(js, "\"sensor\":\"\""));
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":true,\"error\":false}]"));
  // (9 Dec) a fan of ours that does not turn says so, and only that one: absent means false
  int still[2] = {0, 1};
  st.not_turning = still;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":true,\"error\":false,\"not_turning\":true}],"));
  st.not_turning = NULL;
  // step, step_slow, hold_last and busy_cpu are new; so is rpm_fans (9 Dec), each fan's levels, here the same as rpm
  assert(strstr(js, "\"curve\":{\"thresholds\":[68,75,82,88,94],\"rpm\":[0,2500,3200,4000,4800,-1],"
                    "\"rpm_fans\":[[0,2500,3200,4000,4800,-1],[0,2500,3200,4000,4800,-1]],\"hysteresis\":4,"
                    "\"hold\":180,\"hold_far\":60,\"emergency_on\":105,\"emergency_off\":100,\"step\":20,\"step_slow\":30,\"hold_last\":90,\"busy_cpu\":150}"));
  assert(strstr(js, "\"power_source\":\"ac\",\"profile\":\"moderate\",\"profile_ac\":\"moderate\",\"profile_battery\":\"moderate\","
                    "\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null},"
                    "\"energy_high_power\":{\"ac\":null,\"battery\":null},"  // (9 Dec) not known: nothing in .energy_top
                    "\"manual\":{\"active\":false,\"percent\":0,\"until\":null},"
                    "\"keep_awake\":{\"enabled\":true,\"active\":false},\"dark\":false,"
                    "\"quiet\":{\"active\":false,\"until\":null,\"low_power_since\":null},"
                    "\"descent\":null,\"energy_override\":{\"ac\":null,\"battery\":null},\"keep_awake_blocked\":null,"
                    "\"service\":{\"version\":\"" FANCURVE_VERSION "\",\"build\":0},"
                    "\"event\":{\"seq\":0,\"type\":\"\",\"time\":0.0}}\n") && !strcmp(FANCURVE_VERSION, "dev") && FANCURVE_BUILD == 0);
  // Mac without fans: no curve is in charge, even with the moderate profile
  st.nfans = 0;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"reason\":\"apple\"") && strstr(js, "\"curve\":null,\"fans\":[],"));
  st.nfans = 2;
  // waiting to step down: how long is left and where it will go (average 77 at 4000 rpm -> 3200 in 130 s)
  warm_up(&s, 85, &now); run(&s, 60, 2, &now);
  st.act = ACT_CURVE; st.t = 60; st.now = now + 50;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":4000,\"reason\":\"curve\""));
  assert(strstr(js, "\"down_in\":130,\"down_to_rpm\":3200,\"down_hold\":180,") && strstr(js, "\"sensor\":\"TVD0\""));
  // timed manual, Mac kept awake, last event; in manual no countdown from the curve
  manual_on(&man, 40, 600, now, 1.5e9);
  st.act = ACT_MANUAL; st.manual_rpm = 3000; st.awake = 1; st.ev_seq = 3; st.ev_type = EV_MANUAL_ON; st.ev_time = 1.5e9;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":3000,\"reason\":\"manual\",\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,"));
  assert(strstr(js, "\"manual\":{\"active\":true,\"percent\":40,\"until\":1500000600.0}"));
  assert(strstr(js, "\"keep_awake\":{\"enabled\":true,\"active\":true}"));
  assert(strstr(js, "\"event\":{\"seq\":3,\"type\":\"manual_on\",\"time\":1500000000.0}}"));
  manual_on(&man, 40, 0, now, 1.5e9);
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"percent\":40,\"until\":null"));
  manual_off(&man);
  // Apple profile on battery: no curve, level 0; power mode error
  set.profile[1] = P_APPLE; set.keep_awake = 0;
  st.act = ACT_APPLE; st.on_battery = 1; st.profile = P_APPLE; st.awake = 0; st.energy[1] = 0;
  st.energy_error = "powermode 1 refused on battery";
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":0,\"curve_level\":0,\"target_rpm\":0,\"reason\":\"apple\",\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,\"curve\":null,"));
  // a snapshot between the switch to a profile without a curve and the cycle that applies it: act is still the curve (B03)
  st.act = ACT_CURVE;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":0,\"reason\":\"apple\""));
  st.act = ACT_APPLE;
  st.act = ACT_MANUAL; st.manual_rpm = 1200;  // manual with an Apple profile
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":0,\"curve_level\":0,\"target_rpm\":1200,\"reason\":\"manual\"") && strstr(js, "\"curve\":null"));
  assert(strstr(js, "\"power_source\":\"battery\",\"profile\":\"apple\",\"profile_ac\":\"moderate\",\"profile_battery\":\"apple\""));
  assert(strstr(js, "\"error\":\"powermode 1 refused on battery\"}") && strstr(js, "\"keep_awake\":{\"enabled\":false,\"active\":false}"));
  // energy_high_power (9 Dec): null until a read says, false where the source has only lowpowermode
  assert(strstr(js, "\"error\":\"powermode 1 refused on battery\"},\"energy_high_power\":{\"ac\":null,\"battery\":null},\"manual\":{"));
  st.energy_top[0] = 1; st.energy_top[1] = 2;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"energy_high_power\":{\"ac\":false,\"battery\":true},"));
  st.energy_top[0] = st.energy_top[1] = -1;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"energy_high_power\":{\"ac\":null,\"battery\":null},"));
  // Apple profile in DarkWake: the moderate curve runs and the state says so, with the profile staying the same
  st.act = ACT_CURVE; st.dark = 1;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":4000,\"reason\":\"curve\"") && strstr(js, "\"dark\":true,"));
  assert(strstr(js, "\"curve\":{\"thresholds\":[68,75,82,88,94]") && strstr(js, "\"profile\":\"apple\""));
  st.act = ACT_MANUAL; st.dark = 0;
  // maximum for emergency with an Apple profile (manual just closed) and for silent sensors with a curve
  st.act = ACT_MAX;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":6,\"curve_level\":0,\"target_rpm\":-1,\"reason\":\"emergency\""));
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);
  st.profile = P_AGGRESSIVE; st.on_battery = 0; st.t = -1; st.sensor = "";
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"target_rpm\":-1,\"reason\":\"sensors\"") && strstr(js, "\"thresholds\":[62,68,74,80,86],\"rpm\":[0,2800,3500,4300,5000,-1]"));
  man.active = 1;  // silent sensors in manual: maximum, and it says so
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":-1,\"reason\":\"sensors\"") && strstr(js, "\"manual\":{\"active\":true"));
  man.active = 0;
  assert(status_json(js, 100, &st) == -1);
  // quiet with a 4000 rpm curve: fans to Apple, level 0, and curve_level says where the curve would be
  start(&s, m, now); warm_up(&s, 85, &now);
  st.profile = P_MODERATE; st.act = ACT_APPLE; st.t = 85; st.sensor = "TVD0"; st.ev_seq = 4; st.ev_type = EV_QUIET_ON;
  quiet_on(&qt, 150, now, 1.5e9);
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":0,\"curve_level\":3,\"target_rpm\":0,\"reason\":\"quiet\",\"down_in\":null,"));
  // mode (8 Dec): the call's mode on that source, absent once released
  set.saved_powermode[0] = 2;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"by\":\"quiet\",\"after\":2,\"released\":false,\"mode\":0},\"battery\":null"));
  assert(strstr(js, "\"quiet\":{\"active\":true,\"until\":1500000150.0,\"low_power_since\":null},"));
  set.user_powermode[0] = 1;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"by\":\"quiet\",\"after\":1,\"released\":false,\"choice\":1,\"mode\":1}"));
  set.user_powermode[0] = 2; qt.low = 1; qt.low_wall = 1500000061;  // the step: since when, and Low Power on the source in use
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"by\":\"quiet\",\"after\":2,\"released\":false,\"choice\":2,\"mode\":1}"));
  assert(strstr(js, "\"quiet\":{\"active\":true,\"until\":1500000150.0,\"low_power_since\":1500000061.0},"));
  // (9 Dec) the same High Power choice on a source with only lowpowermode: the app is told the Automatic it becomes
  st.energy_top[0] = 1;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"by\":\"quiet\",\"after\":0,\"released\":false,\"choice\":0,\"mode\":1}"));
  st.energy_top[0] = 0;
  st.energy_yield[0] = 1;  // released by a change in System Settings: the step no longer holds it
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"released\":true,\"choice\":2}") && strstr(js, "\"low_power_since\":null}"));
  st.energy_yield[0] = 0; set.user_powermode[0] = 1; qt.low = 0;
  st.energy[0] = 0; st.energy[1] = 0; st.battery_low = 0; set = (Settings)SETTINGS_DEFAULT; set.profile[1] = P_APPLE; set.keep_awake = 0;
  st.act = ACT_MAX;  // emergency in quiet: the state says maximum, and quiet stays on
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":6,\"curve_level\":3,\"target_rpm\":-1,\"reason\":\"emergency\""));
  assert(strstr(js, "\"quiet\":{\"active\":true,"));
  st.act = ACT_APPLE; st.profile = P_APPLE;  // Apple profile: the fans were already Apple's, the reason stays "apple"
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"reason\":\"apple\"") && strstr(js, "\"quiet\":{\"active\":true,"));
  st.profile = P_MODERATE; st.act = ACT_CURVE; st.dark = 1;  // in DarkWake the curve drives
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":4000,\"reason\":\"curve\""));
  // (9 Dec) ten fans, each in error, with Apple and not turning, fit in write_status's 4 KB: about 2 KB with each fan's
  // levels (rpm_fans), more than the 2 KB this test used to give it (the longest status: see "the longest status")
  int ten[FAN_MAX_COUNT] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1};
  char js4[4096];
  st.nfans = FAN_MAX_COUNT; st.by_apple = ten; st.error = ten; st.not_turning = ten;
  assert(status_json(js4, sizeof js4, &st) > 0 && strstr(js4, ",{\"by_apple\":true,\"error\":true,\"not_turning\":true}],"));
  st.nfans = 2; st.by_apple = apple; st.error = err; st.not_turning = NULL;

  test_first_step();
  test_profiles();
  test_manual();
  test_quiet();
  test_awake();
  test_lid();
  test_lid_cooled();
  test_lid_armed();
  test_lid_low();
  test_lid_display();
  test_sleep_clocks();
  test_sleep_path();
  test_guard();
  test_settings();
  test_commands();
  test_rings();
  test_power_history();
  test_procs();
  test_repeats();
  test_stall();
  test_levels();
  printf("ok\n");
  return 0;
}

#else
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SCDynamicStoreCopySpecific.h>
#include <bsm/libbsm.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <membership.h>
#include <notify.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// CFSTR and CFEqual live in CoreFoundation: it is requested from the linker here, so "-framework IOKit" is enough to build.
__asm__(".linker_option \"-framework\", \"CoreFoundation\"");
__asm__(".linker_option \"-lbsm\"");  // audit_token_to_pid and the like
__asm__(".linker_option \"-framework\", \"SystemConfiguration\"");  // the console user

// Where the files live. Changed only at compile time (the test simulator does it), never from the environment: a root
// service does not let whoever launches it say where to write.
// The dev build (scripts/dev-daemon.sh) runs beside the installed daemon: its own files and lock, and no fan written.
#ifdef DEV_PROBES
#define DRIVES 0
#ifndef RUN_DIR
#define RUN_DIR "/var/run/fancurve-dev"
#endif
#ifndef DB_DIR
#define DB_DIR "/var/db/fancurve-dev"
#endif
#ifndef SETTINGS_DIR
#define SETTINGS_DIR "/Library/Application Support/fancurve-dev"
#endif
#ifndef LOG_PATH
#define LOG_PATH "/var/log/fancurve-dev.log"
#endif
#ifndef ERR_PATH
#define ERR_PATH "/var/log/fancurve-dev.err"
#endif
#else
#define DRIVES 1
#endif
#ifndef RUN_DIR
#define RUN_DIR "/var/run"
#endif
#ifndef DB_DIR
#define DB_DIR "/var/db/fancurve"
#endif
#ifndef SETTINGS_DIR
#define SETTINGS_DIR "/Library/Application Support/fancurve"
#endif
#ifndef PMSET
#define PMSET "/usr/bin/pmset"
#endif
#ifndef LOG_PATH
#define LOG_PATH "/var/log/fancurve.log"
#endif
#ifndef ERR_PATH
#define ERR_PATH "/var/log/fancurve.err"  // where both plists send stderr
#endif

// Two clocks: the monotonic one counts the time spent asleep, uptime does not. The difference says whether the Mac slept.
static double clock_s(clockid_t c) { struct timespec ts; clock_gettime(c, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }
static double mono(void) { return clock_s(CLOCK_MONOTONIC); }
static double uptime(void) { return clock_s(CLOCK_UPTIME_RAW); }
static double wall(void) { return clock_s(CLOCK_REALTIME); }

// The app's service has no newsyslog rule, so stderr gets its cap here: when it is the regular file ERR_PATH itself
// (never through a link, never another path) and is over 1 MB, the file becomes .old, replacing the one before, and
// stderr goes on in a new one. If that fails the file is emptied where it is: the cap holds all the same.
// What the last cap did, for errcap_note: the size the file had (0: nothing was done) and the errno that kept it from
// becoming .old (0: it did).
static long long errcap_size;
static int errcap_errno;
static void cap_stderr(void) {
  struct stat err, file;
  if (fstat(STDERR_FILENO, &err) || !S_ISREG(err.st_mode) || err.st_size <= (1 << 20)) return;
  if (lstat(ERR_PATH, &file) || !S_ISREG(file.st_mode) || file.st_dev != err.st_dev || file.st_ino != err.st_ino) return;
  int fd = rename(ERR_PATH, ERR_PATH ".old") ? -1 : open(ERR_PATH, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
  int why = fd < 0 ? errno : 0;
  if (fd < 0 || fchmod(fd, 0644) || dup2(fd, STDERR_FILENO) < 0) {
    if (!why) why = errno;
    ftruncate(STDERR_FILENO, 0);
  }
  if (fd >= 0) close(fd);
  errcap_size = (long long)err.st_size; errcap_errno = why;
}

// Log to stdout, or to a file (--log). The file is opened and closed on every line, so newsyslog can rotate it
// without telling the process.
static const char *log_path;
static void logf_(const char *fmt, ...);
// The line that says what cap_stderr did: in the log, or in the new fancurve.err when the log cannot be opened.
static void errcap_note(void) {
  long long size = errcap_size;
  errcap_size = 0;
  if (!size) return;
  if (!errcap_errno) logf_("fancurve.err was %lld bytes: it is now fancurve.err.old and a new one starts", size);
  else logf_("fancurve.err was %lld bytes and could not become fancurve.err.old (%s): emptied", size, strerror(errcap_errno));
}
static void logf_(const char *fmt, ...) {
  FILE *out = stdout;
  long long rotated = 0;
  int why = 0;
  if (log_path) {
    struct stat st;
    int kept = 0;
    // The real rotation is done by newsyslog (install.sh: one file a day, 3 weeks). This is the net under it, and the
    // only rotation of the app's service: over 50 MB the file becomes .old and it starts over. A file that cannot
    // become .old is emptied, so the cap holds all the same. Either way the new file starts with a line that says so.
    if (stat(log_path, &st) == 0 && st.st_size > (50 << 20)) {
      char old[1024]; snprintf(old, sizeof old, "%s.old", log_path);
      kept = rename(log_path, old) != 0; why = kept ? errno : 0; rotated = (long long)st.st_size;
    }
    int fd = open(log_path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd >= 0 && kept) ftruncate(fd, 0);
    if (fd < 0 || !(out = fdopen(fd, "a"))) { if (fd >= 0) close(fd); out = stderr; cap_stderr(); errcap_note(); }
  }
  if (rotated && out != stderr) {  // never on stderr: the file is still over the cap there, and the note would loop
    const char *name = strrchr(log_path, '/') ? strrchr(log_path, '/') + 1 : log_path;
    if (!why) logf_("%s was %lld bytes: it is now %s.old and a new one starts", name, rotated, name);
    else logf_("%s was %lld bytes and could not become %s.old (%s): emptied", name, rotated, name, strerror(why));
  }
  // localtime_r: lines are logged from the power notifications' queue too, and localtime's buffer is process-wide.
  char ts[20]; time_t now = time(NULL); struct tm tm;
  strftime(ts, sizeof ts, "%d/%m %H:%M:%S", localtime_r(&now, &tm));
  fprintf(out, "%s ", ts);
  va_list ap; va_start(ap, fmt); vfprintf(out, fmt, ap); va_end(ap);
  fputc('\n', out);
  if (out == stdout) fflush(out); else if (out != stderr) fclose(out);
}

static volatile sig_atomic_t stop, stop_signal;
static void on_signal(int sig) { stop_signal = sig; stop = 1; }

// Replaces path entirely: written next to it (tmp) and then renamed, so a reader never finds a half file.
// With sync it waits for the file and the folder (dir) to be on disk: for whatever must survive a crash right after.
static int replace_file(const char *dir, const char *path, const char *tmp, const char *data, size_t n, int sync) {
  unlink(tmp);  // a leftover, or something put there: created anew, never written through
  int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
  int ok = fd >= 0 && fchmod(fd, 0644) == 0;
  for (size_t at = 0; ok && at < n;) {
    ssize_t w = write(fd, data + at, n - at);
    if (w > 0) at += (size_t)w; else if (!(w < 0 && errno == EINTR)) ok = 0;
  }
  if (ok && sync) ok = fsync(fd) == 0;
  if (fd >= 0 && close(fd)) ok = 0;
  ok = ok && rename(tmp, path) == 0;
  if (ok && sync) {
    int d = open(dir, O_RDONLY | O_CLOEXEC);
    ok = d >= 0 && fsync(d) == 0;
    if (d >= 0) close(d);
  }
  return ok ? 0 : -1;
}

// --- History ---------------------------------------------------------------------------------------------------
// Fixed-size ring files in DB_DIR: one record at a time, written in place, then the header
// with the new position. If a file cannot be opened or written (disk full), that history stops for a minute (one
// line in the log), then the file is reopened and it tries again: a gap, not a history stopped until the
// restart. The rest goes on: the fans do not depend on this.
typedef struct { const char *file, *magic; uint32_t rec, cap, next, count; int fd; double retry; } Ring;
static Ring ring_5s = {"temps-5s.ring", "FT5S", TEMP_REC, 17280, 0, 0, -1};  // 24 hours
static Ring ring_1m = {"temps-1m.ring", "FT1M", TEMP_REC, 10080, 0, 0, -1};
static Ring ring_f5 = {"fans-5s.ring", "FF5S", FANS_REC, 17280, 0, 0, -1};  // only with more than two fans
static Ring ring_f1 = {"fans-1m.ring", "FF1M", FANS_REC, 10080, 0, 0, -1};
static Ring ring_ev = {"events.ring", "FTEV", EVENT_REC, 4096, 0, 0, -1};
static Ring ring_pr = {"procs-1m.ring", "FTP1", PROCS_REC, 10080, 0, 0, -1};

#define POWER_RING "power-1m.ring"
#define POWER_RING_TMP POWER_RING ".tmp"
static Ring ring_power = {POWER_RING, "FP1M", POWER_REC, POWER_CAP, 0, 0, -1, 0};
static PowerMinute power_minute;
static double power_paused_until, power_skip_until;
static double power_last_sample;

// Anchor power history operations in a real, owner-controlled database directory.
static int power_dir(void) {
  int dir = open(DB_DIR, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  if (dir < 0) return -1;
  struct stat st;
  if (fstat(dir, &st) == 0 && st.st_uid == getuid() && !(st.st_mode & 022)) return dir;
  close(dir);
  errno = EPERM;
  return -1;
}

static void ring_fail(Ring *r, const char *what) {
  if (!r->retry) logf_("history %s: %s failed (%s), retrying every minute", r->file, what, strerror(errno));
  if (r->fd >= 0) close(r->fd);
  r->fd = -1; r->retry = mono() + 60;
}
// The file holds a smaller ring of the same kind (temps-5s.ring held one hour before it held 24): its records are
// carried over, oldest first, into the larger one. The new ring is written next to the file and renamed over it only
// when it is whole and on disk (replace_file), so a daemon stopped or killed in the middle leaves the old file as it
// was. 0 if done; -1 if the file is no such ring: the caller starts from an empty one; 1 if something else went
// wrong (no memory, a read or a write that failed): the old file is untouched and the caller tries again later.
static int ring_grow(Ring *r, const char *path, const uint8_t h[RING_HEADER], off_t have) {
  uint32_t cap = get_u32(h + 12), next, count;
  if (cap == 0 || cap >= r->cap || have != RING_HEADER + (off_t)r->rec * cap ||
      ring_header_parse(h, r->magic, r->rec, cap, &next, &count)) return -1;
  size_t all = (size_t)r->rec * cap, first = count < cap ? 0 : (size_t)next * r->rec, len = (size_t)count * r->rec;
  size_t size = RING_HEADER + (size_t)r->rec * r->cap, tail = len < all - first ? len : all - first;
  char tmp[300];
  snprintf(tmp, sizeof tmp, "%s.tmp", path);
  uint8_t *old = malloc(all), *grown = calloc(1, size);
  ssize_t got = old && grown ? pread(r->fd, old, all, RING_HEADER) : -1;
  int ok = got == (ssize_t)all;
  if (got >= 0 && !ok) errno = EIO;  // shorter than its own header says
  if (ok) {
    memcpy(grown + RING_HEADER, old + first, tail);       // from the oldest to the end of the file
    memcpy(grown + RING_HEADER + tail, old, len - tail);  // then the ones before it
    ring_header_pack(grown, r->magic, r->rec, r->cap, count, count);
    ok = replace_file(DB_DIR, path, tmp, (const char *)grown, size, 1) == 0;
  }
  int fd = ok ? open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC) : -1, why = errno;
  free(old); free(grown);
  errno = why;
  if (fd < 0) return 1;
  close(r->fd);
  r->fd = fd; r->next = r->count = count;
  logf_("history %s: now holds %u records, the %u it had are kept", r->file, r->cap, count);
  return 0;
}
// Validate the occupied slots within the fixed capacity. Wall times can move backwards between records.
static int power_ring_records(int fd, uint32_t count) {
  enum { CHUNK = 512 };
  uint8_t bytes[CHUNK * POWER_REC];
  for (uint32_t at = 0; at < count;) {
    uint32_t n = count - at < CHUNK ? count - at : CHUNK;
    ssize_t need = (ssize_t)n * POWER_REC;
    ssize_t got = pread(fd, bytes, (size_t)need, RING_HEADER + (off_t)at * POWER_REC);
    if (got < 0) return -1;
    if (got != need) return 0;
    for (uint32_t i = 0; i < n; i++) {
      const uint8_t *raw = bytes + i * POWER_REC;
      double time = get_f64(raw);
      if (!isfinite(time) || time <= 0 || fmod(time, POWER_MINUTE) != 0 ||
          (raw[24] > 100 && raw[24] != POWER_MISSING) || (raw[25] > 1 && raw[25] != POWER_MISSING)) return 0;
      for (int j = 0; j < 4; j++) {
        uint32_t bits = get_u32(raw + 8 + 4 * j);
        if (bits == 0x7fc00000) continue;
        float v;
        memcpy(&v, &bits, sizeof v);
        if (!isfinite(v) || (j == 3 ? v <= 0 || v > 500 : fabsf(v) > 1000)) return 0;
      }
    }
    at += n;
  }
  return 1;
}

// The power format has a single fixed capacity. Replace bad entries atomically without writing to their inode.
static int power_ring_open(Ring *r, int dir) {
  uint8_t h[RING_HEADER]; struct stat st;
  off_t size = RING_HEADER + (off_t)r->rec * r->cap;
  int found = fstatat(dir, r->file, &st, AT_SYMLINK_NOFOLLOW);
  if (found && errno != ENOENT) return -1;
  if (!found && S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == getuid() && (st.st_mode & 07777) == 0644 && st.st_size == size) {
    int fd = openat(dir, r->file, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t got = pread(fd, h, sizeof h, 0);
    int valid = got < 0 ? -1 : 0;
    if (got == sizeof h && !ring_header_parse(h, r->magic, r->rec, r->cap, &r->next, &r->count))
      valid = power_ring_records(fd, r->count);
    if (valid > 0) return fd;
    int why = errno;
    close(fd);
    if (valid < 0) { errno = why; return -1; }
  }

  char tmp[64];
  snprintf(tmp, sizeof tmp, "%s.tmp", r->file);
  if (unlinkat(dir, tmp, 0) && errno != ENOENT) return -1;
  int fd = openat(dir, tmp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
  if (fd < 0) return -1;
  ring_header_pack(h, r->magic, r->rec, r->cap, 0, 0);
  if (fchmod(fd, 0644) || ftruncate(fd, size) || pwrite(fd, h, sizeof h, 0) != (ssize_t)sizeof h ||
      renameat(dir, tmp, dir, r->file)) {
    int why = errno;
    close(fd); unlinkat(dir, tmp, 0); errno = why;
    return -1;
  }
  r->next = r->count = 0;
  return fd;
}

static void ring_open(Ring *r) {
  if (!strcmp(r->magic, "FP1M")) {
    int dir = power_dir();
    if (dir >= 0) {
      r->fd = power_ring_open(r, dir);
      int why = errno;
      close(dir);
      errno = why;
    }
    if (r->fd < 0) ring_fail(r, "open");
    return;
  }
  char path[256]; uint8_t h[RING_HEADER]; struct stat st;
  off_t size = RING_HEADER + (off_t)r->rec * r->cap;
  snprintf(path, sizeof path, "%s/%s", DB_DIR, r->file);
  if ((r->fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644)) < 0) { ring_fail(r, "open"); return; }
  fchmod(r->fd, 0644);
  // A file that cannot be read now is not a damaged one: it stays as it is, and this is tried again in a minute.
  ssize_t got = fstat(r->fd, &st) ? -1 : pread(r->fd, h, sizeof h, 0);
  if (got < 0) { ring_fail(r, "read"); return; }
  if (got == (ssize_t)sizeof h) {
    if (st.st_size == size && ring_header_parse(h, r->magic, r->rec, r->cap, &r->next, &r->count) == 0) return;
    int grown = ring_grow(r, path, h, st.st_size);
    if (grown == 0) return;
    if (grown > 0) { ring_fail(r, "migration"); return; }
  }
  // New, from another version or damaged: start over from an empty file of the right size.
  r->next = r->count = 0;
  ring_header_pack(h, r->magic, r->rec, r->cap, 0, 0);
  if (ftruncate(r->fd, 0) || ftruncate(r->fd, size) || pwrite(r->fd, h, sizeof h, 0) != (ssize_t)sizeof h)
    ring_fail(r, "create");
}
static void ring_append(Ring *r, const uint8_t *rec) {
  uint8_t h[RING_HEADER];
  if (r->fd < 0) {
    if (!r->retry || mono() < r->retry) return;
    ring_open(r);  // re-read from disk: if the header had not been written, it starts from the good one
    if (r->fd < 0) return;
  }
  if (pwrite(r->fd, rec, r->rec, RING_HEADER + (off_t)r->next * r->rec) != (ssize_t)r->rec) { ring_fail(r, "write"); return; }
  r->next = (r->next + 1) % r->cap;
  if (r->count < r->cap) r->count++;
  ring_header_pack(h, r->magic, r->rec, r->cap, r->next, r->count);
  if (pwrite(r->fd, h, sizeof h, 0) != (ssize_t)sizeof h) { ring_fail(r, "write"); return; }
  if (r->retry) { logf_("history %s: back to normal", r->file); r->retry = 0; }
}

// Existing authorization applies. The directory and name are fixed; unlink never follows a final link.
static int power_purge(void) {
  int dir = power_dir();
  if (dir < 0 && errno != ENOENT) return -1;
  if (dir >= 0) {
    int failed = (unlinkat(dir, POWER_RING_TMP, 0) && errno != ENOENT) ||
                 (unlinkat(dir, POWER_RING, 0) && errno != ENOENT);
    close(dir);
    if (failed) return -1;
  }
  if (ring_power.fd >= 0) close(ring_power.fd);
  ring_power.fd = -1;
  ring_power.next = ring_power.count = 0;
  ring_power.retry = 0;
  power_minute = (PowerMinute){0};
  power_last_sample = 0;
  power_paused_until = mono() + POWER_MINUTE;
  return 0;
}

// Events: the last one goes into the state file (the app notifies once per new number), all of them into events.ring.
static unsigned ev_seq;
static int ev_type = EV_NONE;
static double ev_time;
static void event(int type, int arg) {
  uint8_t rec[EVENT_REC];
  ev_seq++; ev_type = type; ev_time = wall();
  event_pack(rec, ev_time, ev_seq, type, arg);
  ring_append(&ring_ev, rec);
}
// After a restart the numbering continues from the highest number in the ring: the app does not see an already notified number again.
static void events_resume(void) {
  size_t size = (size_t)ring_ev.cap * EVENT_REC;
  uint8_t *recs = ring_ev.fd >= 0 ? malloc(size) : NULL;
  if (recs && pread(ring_ev.fd, recs, size, RING_HEADER) == (ssize_t)size)
    ev_seq = events_last(recs, ring_ev.cap, &ev_type, &ev_time);
  free(recs);
}

// --- Settings ----------------------------------------------------------------------------------------------------
static Settings settings;  // settings_load supplies SETTINGS_DEFAULT when needed
static int settings_save(void);
static int energy_settings_dirty;
static struct timespec settings_mtime;
static void settings_load(void) {
  char buf[1024] = "";
  int fd = open(SETTINGS_DIR "/settings", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd >= 0) {
    struct stat st;
    if (!fstat(fd, &st)) settings_mtime = st.st_mtimespec;
    ssize_t n = read(fd, buf, sizeof buf - 1);
    buf[n > 0 ? n : 0] = 0;
    close(fd);
  }
  if (settings_parse(buf, &settings)) energy_settings_dirty = settings_save() != 0;
}
// 0 if the settings are on disk (fsync included): whoever changes the power mode relies on this.
static int settings_save(void) {
  static int failed;
  char buf[512];
  int n = settings_format(buf, sizeof buf, &settings);
  if (n < 0) errno = EOVERFLOW;
  int bad = n < 0 || replace_file(SETTINGS_DIR, SETTINGS_DIR "/settings", SETTINGS_DIR "/settings.tmp", buf, (size_t)n, 1);
  if (bad && !failed) logf_("cannot write %s/settings (%s): after a restart the previous settings come back", SETTINGS_DIR, strerror(errno));
  if (!bad && failed) logf_("%s/settings written again", SETTINGS_DIR);
  failed = bad;
  return bad ? -1 : 0;
}

// --- Sensors and fans ----------------------------------------------------------------------------------------------
// Keys of the chip sensors, collected by scanning all the SMC keys (~0.6 s over 3500 keys). If some key does not
// answer the scan is incomplete (scan_complete = 0) and the cycle repeats it every minute; meanwhile the list also
// keeps the sensors of the previous scan that are missing this time (merge_keys).
static uint32_t *tkeys; static int ntkeys, scan_complete;
static int live_base, live_lost;  // reading_lost: the live ones at the first good reading, and whether they are now under half
static void collect_tkeys(void) {
  int n = smc_key_count();
  if (n <= 0 || n > 100000) return;  // absurd #KEY: better to retry than to scan millions of keys
  uint32_t *keys = malloc(sizeof *keys * (size_t)n), *merged = malloc(sizeof *merged * ((size_t)n + (size_t)ntkeys));
  if (!keys || !merged) { free(keys); free(merged); return; }
  int found = 0, errors = 0;
  for (int i = 0; i < n; i++) {
    uint32_t key; char k[5]; SMCKeyInfo ki;
    if (smc_key_at((uint32_t)i, &key)) { errors++; continue; }
    smc_name(key, k);
    if (!is_chip_sensor(k)) continue;
    if (smc_info(key, &ki)) { errors++; continue; }
    if (ki.dataType == smc_key("flt ")) keys[found++] = key;
  }
  int total = merge_keys(tkeys, ntkeys, keys, found, errors, merged);
  if (total != ntkeys && !live_lost) live_base = 0;  // list changed: the reference is taken again at the next reading
  free(keys); free(tkeys); tkeys = merged; ntkeys = total;
  scan_complete = !errors;
}
// Highest temperature of the chip sensors (reading_add): -1 if the reading fails (reading_result, reading_lost).
// The live-sensor reference is not redone at wake: it stays the one from startup, so it holds in DarkWake too.
static Reading last_reading;
static float max_temp(char hottest[5]) {
  Reading r = READING_START;
  for (int i = 0; i < ntkeys; i++) { float x = 0; reading_add(&r, !smc_float_key(tkeys[i], &x), x, i); }
  if (r.idx >= 0) smc_name(tkeys[r.idx], hottest);
  last_reading = r;
  float t = reading_result(&r);
  if (t < 0) return -1;
  if (!live_base) live_base = reading_live(&r);
  int lost = reading_lost(&r, live_base);
  if (lost && !live_lost) logf_("live sensors dropped to %d (were %d): the SMC gives 0 on sensors that used to answer, reading not valid",
                               reading_live(&r), live_base);
  if (!lost && live_lost) logf_("live sensors back to %d (reference %d)", reading_live(&r), live_base);
  live_lost = lost;
  return lost ? -1 : t;
}

static int nfans;
static Take take;
static int held[FAN_MAX_COUNT], fan_lost;  // held: in manual by us at the end of the previous cycle; fan_lost: one no longer is
// 1 if at least one fan is in manual by us.
static int holding(void) {
  for (int f = 0; f < nfans; f++) if (held[f]) return 1;
  return 0;
}

// What was found on the SMC, for the startup log and for the run without sudo: it is the first thing to look at on a Mac
// never tried.
static void smc_summary(char *buf, size_t n) {
  char k[5] = "";
  int ftst = fan_ftst(), live = reading_live(&last_reading);
  if (nfans == 0) snprintf(buf, n, "no fans (FNum missing or 0): sensors, history and processes only");
  else if (fan_md_key(0, k)) snprintf(buf, n, "fan mode key not found (neither F0md nor F0Md): fans stay with Apple");
  else snprintf(buf, n, "mode in %s (now %d), %s", k, fan_mode_raw(0),
                ftst == FTST_ABSENT ? "without Ftst: direct manual"
                : ftst == FTST_UNREADABLE ? "Ftst NOT readable: handled as if it were 1"
                : "with Ftst: macOS holds the fans, unlocked with Ftst");
  size_t len = strlen(buf);
  snprintf(buf + len, n - len, "; live sensors %d of %d (off %d, faulty %d)", live, last_reading.n, last_reading.off,
           last_reading.bad);
}

static const char *mode_name(int f) {
  int m = fan_mode(f);
  return m == 0 ? "on automatic" : m == 1 ? "in MANUAL" : "in an unreadable state";
}

// The fan is in manual with a target of ours: a number, at least want (minus the re-read margin) and inside its limits.
static int fan_holds(int f, float want) {
  float tg;
  return want > 0 && fan_mode(f) == 1 && !fan_value(f, "Tg", &tg) && isfinite(tg) && tg >= want - 50 &&
         tg <= fan_limits[f][1] + 50;
}

// Fans of ours that do not turn (stall_step), one record per fan. apply sets want (the target written in this cycle, 0
// none) and ours (1 the fan is ours, 0 it is not, -1 its mode could not be read: not a let-go). kick: the one rewrite
// still to be written; told: the start of the run had its line, so its end has one; said: those lines, at most once
// every 10 minutes per fan, with the count of the others.
typedef struct { Stall run; float want; int ours, kick, told; Repeat said; } FanStall;
static FanStall fst[FAN_MAX_COUNT];
// One step of fan f's run on the rpm just read (< 0: none), with its lines. The one place where a run's rewrite and
// lines start and end: the cycle calls it on every fan, and give_back with ours 0 when fancurve lets go of them all.
static void stall_after(int f, int ours, float rpm, double now) {
  FanStall *s = &fst[f];
  Stall was = s->run;
  int e = stall_step(&s->run, ours, s->want, fan_limits[f][0], rpm, now);
  if (e == STALL_START) {
    s->kick = 1;
    if ((s->told = repeat_hit(&s->said, now, 600))) {
      char more[48];
      repeat_more(&s->said, now, more, sizeof more);
      logf_("fan %d is not turning: %.0f rpm for %.0f s in manual at %.0f rpm: its target goes to its maximum, %.0f rpm, "
            "until it turns%s", f, rpm, now - s->run.since, s->want, fan_limits[f][1], more);
    }
    return;
  }
  if (e == STALL_SAME) return;
  // Each end says what is known: a gap has no reading after the last one, so it gives the two spans apart.
  if (s->told && e == STALL_GAP)
    logf_("fan %d was not turning for %.0f s, then %.0f s went by without a reading: counted again from now", f,
          was.last - was.since, now - was.last);
  else if (s->told && ours != 0 && rpm >= STALL_RPM) logf_("fan %d turns again: %.0f rpm after %.0f s", f, rpm, now - was.since);
  else if (s->told) logf_("fan %d was not turning for %.0f s when fancurve let go of it: now %s", f, was.last - was.since, mode_name(f));
  s->kick = 0; s->told = 0;
}

// With Ftst at 1 and the fans to give back: all in manual at maximum, without rewriting the ones already there.
// Returns the fans not proven to be there, one bit each: nobody drives those. A fan macOS still holds (raw mode 3)
// is its own: it is not written and not counted.
static int hold_max(void) {
  int missed = 0;
  for (int f = 0; f < nfans; f++) {
    float mx;
    held[f] = 0;
    if (fan_mode_raw(f) == 3) continue;
    if (fan_clamp(f, 1e9f, &mx)) { missed |= 1 << f; continue; }
    if (fan_holds(f, mx)) continue;
    fan_manual_unlocked(f, mx);
    if (!fan_holds(f, mx)) missed |= 1 << f;
  }
  return missed;
}

// ftst_stuck: Ftst could not be cleared, the fans are held in manual at maximum. unheld: the ones that could not be
// put there, one bit each. Nobody drives those: it is said in the log when it starts and then once a minute, it is
// retried on every call, and idle sleep is refused meanwhile (on_power).
static int ftst_stuck, unheld;
static void stuck_hold(void) {
  static double said, since[FAN_MAX_COUNT];
  int missed = hold_max(), remind = mono() - said >= 60, logged = 0;
  for (int f = 0; f < nfans; f++) {
    int bad = missed >> f & 1, was = unheld >> f & 1;
    if (bad && !was) since[f] = mono();
    if (bad && (!was || remind)) {
      logf_("fan %d is NOT held at maximum and Ftst cannot be cleared: NOBODY drives it (now %s, for %.0f s). Retrying "
            "every cycle; if it lasts, restart the Mac", f, mode_name(f), mono() - since[f]);
      logged = 1;
    }
    if (!bad && was) logf_("fan %d: held at maximum again", f);
  }
  if (logged) said = mono();
  unheld = missed;
}

// Gives all the fans back to Apple: each on automatic, then Ftst to 0. 0 if all are on automatic and Ftst is 0.
// One attempt per fan comes first, then Ftst, then the retries for the fans that did not confirm: the retries of
// one fan (1.9 s) must not keep the others on automatic with Ftst at 1.
// If Ftst cannot be cleared (it reads 1, or cannot be read) macOS does not take the fans back, and on automatic nobody
// would drive them: they go to manual at maximum (ftst_stuck). From then on every call retries Ftst first, with the
// fans still at maximum, and releases them only once it is 0. It is the one case where Ftst is cleared before the
// fans are released: releasing first would leave them on automatic with Ftst at 1 at every retry that fails, while
// in manual at maximum with Ftst at 0 they are only loud, for the moment it takes to release them.
static int give_back_now(void) {
  int bad = 0, pending = 0;
  if (!DRIVES) return 0;
  if (ftst_stuck && fan_ftst_clear()) { stuck_hold(); return -1; }
  for (int f = 0; f < nfans; f++) { held[f] = 0; if (fan_auto(f)) pending |= 1 << f; }
  if (fan_ftst_clear()) {
    if (!ftst_stuck) logf_("Ftst does NOT return to 0: macOS does not take the fans back. Holding them in manual at maximum and retrying Ftst every cycle");
    ftst_stuck = 1;
    stuck_hold();
    return -1;
  }
  for (int f = 0; f < nfans; f++) if ((pending >> f & 1) && fan_release(f)) bad = 1;
  if (ftst_stuck) logf_("Ftst back to 0: fans to Apple");
  ftst_stuck = 0; unheld = 0;
  return bad ? -1 : 0;
}
// give_back_now, then no fan is ours: a run of one that did not turn ends here with its line, after the fans (sleep
// and stop hand them back outside a cycle), so none outlives the hand-back and no state written after it names one.
static int give_back(void) {
  int r = give_back_now();
  for (int f = 0; f < nfans; f++) { fst[f].want = 0; fst[f].ours = 0; stall_after(f, 0, -1, mono()); }
  return r;
}
// Like give_back, and the wait for macOS to give up the fans (take_step) starts over.
static int release_all(void) { take.waiting = 0; return give_back(); }
// Before the daemon stops driving (sleep, exit) with Ftst stuck and a fan nobody drives: 10 more seconds of retries.
// ok: the outcome so far; returns the last one.
static int last_tries(int ok) {
  for (double until = mono() + 10; ftst_stuck && unheld && mono() < until;) { usleep(500000); ok = !give_back(); }
  return ok;
}
// At startup: Ftst is not proven 0 and every fan is in manual at its maximum. It is what a daemon stopped with Ftst
// stuck leaves behind (it exits with an error and launchd starts the next one): the hold goes on from there.
static int stuck_at_start(void) {
  if (!DRIVES) return 0;
  int v = fan_ftst();
  if (!nfans || v == 0 || v == FTST_ABSENT) return 0;
  for (int f = 0; f < nfans; f++) {
    float mx;
    if (fan_clamp(f, 1e9f, &mx) || !fan_holds(f, mx)) return 0;
  }
  return 1;
}

// Brings the fan to what was decided (act: ACT_*; value: the curve's rpm, -1 for the maximum, or the percentage in
// manual; on the curve the fan gets level of c on its own limits, level_rpm); 1 if it wrote, 0 if it was already fine, -1 if
// it failed, -2 if the SMC does not accept manual and the fan stayed with Apple (take_step). *asked = the rpm the
// profile or manual mode asks of it, inside its limits.
// unl: Ftst is not proven 0 (the cycle reads it once). Then no fan is released alone, because on automatic nobody
// would drive it: the cycle gives all of them back together.
// *by_apple = 1 if the fan stays with Apple because on automatic it already meets the curve or closed-lid floor.
// Ordinary manual mode asks for an exact target.
// left_tg: the target of ours still on the fan after a take that failed. On automatic it does not show that Apple
// spins the fan that fast, until Apple changes it.
// s: the fan's run (FanStall), where the target written goes (want) and whether the fan is ours (ours). A fan that does
// not turn gets its maximum instead of what is asked, and is written again once even if it has it already (kick), in
// case a write of ours did not reach its controller; the kick stays due until a write goes through. A mode that cannot
// be read on a fan of ours (held, or not turning) is no proof that it was let go: ours -1, and its maximum stays.
static float left_tg[FAN_MAX_COUNT];
static int apply(int f, int act, float value, const Curve *c, int level, int floor_percent, int unl,
                 int *by_apple, float *asked, int *manual_won, FanStall *s) {
  int was_held = held[f], stalled = s->run.on;
  held[f] = 0; s->want = 0; s->ours = 0;
  if (act == ACT_APPLE) {
    if (fan_mode(f) == 0) return 0;
    return fan_release(f) ? -1 : 1;
  }
  float want, tg = NAN;
  if (act == ACT_MANUAL) {
    // fan_clamp re-reads the fan's limits (or keeps the last good ones): the percentage applies to those.
    if (fan_clamp(f, 0, &want)) { if (!unl) fan_release(f); return -1; }
    value = manual_rpm(fan_limits[f][0], fan_limits[f][1], (int)value);
  }
  if (fan_clamp(f, value < 0 ? 1e9f : value, &want)) {
    // no plausible limits ever read: without them manual cannot be set. It stays with Apple
    if (!unl) fan_release(f);
    return -1;
  }
  // The level on this fan's own limits (level_rpm), those fan_clamp has just read or kept: one read per cycle, as
  // before the levels were each fan's. They are plausible: fan_clamp keeps no others.
  if (act == ACT_CURVE && value > 0 && c) {
    float mn = fan_limits[f][0], mx = fan_limits[f][1];
    want = level_rpm(c, level, mn, mx);
    if (floor_percent >= 0) {
      float floor = manual_rpm(mn, mx, floor_percent);
      if (floor > want) { want = floor; *manual_won = 1; }
    }
  }
  *asked = want;
  if (stalled) want = fan_limits[f][1];  // the limits fan_clamp has just taken
  s->want = want;
  // Mode and target: a passing read error must not take away from Apple a fan that spins faster.
  int mode = -1;
  for (int i = 0; i < 2; i++) {
    if (i) usleep(50000);
    mode = fan_mode(f);
    if (fan_value(f, "Tg", &tg)) tg = NAN;
    if (mode >= 0 && isfinite(tg)) break;
  }
  if (was_held && mode == 0) fan_lost = 1;
  int d = fan_decision(mode, tg, want, unl);
  if (left_tg[f] > 0 && !(mode == 0 && isfinite(tg) && fabsf(tg - left_tg[f]) <= 50)) left_tg[f] = 0;
  if (d == 2 && left_tg[f] > 0) d = 1;
  if (d == 0 && stalled && s->kick && mode == 1) d = 1;
  if (d == 2 && (act != ACT_MANUAL || floor_percent >= 0)) { *by_apple = 1; return 0; }
  if (d == 0) {
    held[f] = mode == 1;
    s->ours = mode == 1 ? 1 : mode < 0 && (was_held || stalled) ? -1 : 0;
    return 0;
  }
  int r = unl ? fan_manual_unlocked(f, want) : fan_manual(f, want);
  held[f] = s->ours = r == 0;
  if (r == 0) s->kick = 0;
  left_tg[f] = r < 0 && !fan_value(f, "Tg", &tg) && fabsf(tg - want) <= 50 ? want : 0;
  return r == 0 ? 1 : r;
}

// With smc_lock, after trying to drive the fans (take_step). refused: at least one did not accept manual; ftst: the
// value the cycle read.
// At maximum (ACT_MAX) the 10-minute pause is not taken: it tries again from the next cycle, with a single line in
// the log while it lasts (top_said). And a fan we do drive is not given back for one that refuses: without Ftst,
// or with a fan of ours in manual, everything stays as it is (the refused ones are with Apple, or still held by
// macOS); only when no fan is ours is the unlock removed, to start it again from scratch.
static void take_after(int act, int refused, int ftst, double now) {
  static int top_said;
  static double asked_since = -1;
  // The 10-minute pauses in a row: macOS may refuse the fans all through a long build. The first is logged, then one
  // line an hour with the count, and one when they are taken or no longer needed.
  static Repeat yields;
  int top = act == ACT_MAX;
  double minutes;
  if (!refused) {
    top_said = 0;
    int n = repeat_end(&yields, now, &minutes);
    if (n > 1) logf_("macOS kept the fans %d times in a row over %.0f min: %s", n, minutes,
                     act == ACT_APPLE ? "now they are not needed" : "now they are driven");
  }
  int todo = fan_lost && !top && take_lost(&take, now) ? TAKE_YIELD : take_step(&take, refused, ftst, top, now);
  if (todo == TAKE_UNLOCK) {
    // One line per wait, also when the write is tried again; none for the waits of a run of pauses already logged.
    // Exact on purpose: since is copied from the clock when a wait starts, so a different value is a new wait.
    int first = islessgreater(take.since, asked_since) && !yields.on;
    asked_since = take.since;
    if (!top_said && first) logf_("macOS holds the fans: requesting unlock (Ftst to 1) and retrying for %d s", UNLOCK_MAX);
    if (!fan_ftst_set(1)) take.asked = 1;
    else if (!top_said && first) logf_("cannot write Ftst");
  } else if (todo == TAKE_YIELD) {
    int ours = ftst == FTST_ABSENT;
    for (int f = 0; f < nfans; f++) ours |= held[f];
    int bad = top && ours ? 0 : release_all();
    if (!top) {
      int say = repeat_hit(&yields, now, 3600);
      if (!say && bad) { yields.unsaid--; say = 1; }  // fans not all given back: always said
      char more[48];
      if (say) {
        repeat_more(&yields, now, more, sizeof more);
        logf_("macOS does not give up the fans: they stay with Apple, retrying in %d minutes%s%s", YIELD_FOR / 60,
              bad ? " (could NOT give them all back)" : "", more);
      }
    }
    else if (!top_said) logf_("macOS does not give up the fans and they are needed at maximum: no pause, retrying every cycle");
    if (top) top_said = 1;
  }
}

static void describe(char *buf, size_t n, int act, const State *s, int profile, int dark, int percent) {
  const Curve *c = running_curve(profile, dark, s->land);
  if (act == ACT_MAX) snprintf(buf, n, "maximum (%s)", s->fails >= MAX_FAILS ? "sensors unreadable" : s->emergency ? "emergency" : "closed lid");
  else if (act == ACT_MANUAL) snprintf(buf, n, "manual at %d %%", percent);
  else if (act == ACT_APPLE && c) snprintf(buf, n, "automatic");
  else if (act == ACT_APPLE) snprintf(buf, n, "automatic (profile %s)", PROFILE_ID[profile]);
  else if (c->rpm[s->level] < 0) snprintf(buf, n, "maximum (heavy load)");
  else {
    // each fan's rpm for the level, as apply writes it (level_rpm), once when they are all the same: "2800 rpm",
    // "3765/4300 rpm"; "-" for a fan without plausible limits, which fancurve does not drive: "3765/- rpm"
    float v[FAN_MAX_COUNT];
    int same = 1, fans = nfans < 1 ? 1 : nfans > FAN_MAX_COUNT ? FAN_MAX_COUNT : nfans;
    for (int f = 0; f < fans; f++) {
      v[f] = fan_limits_plausible(fan_limits[f][0], fan_limits[f][1]) ? level_rpm(c, s->level, fan_limits[f][0], fan_limits[f][1]) : -2;
      same &= v[f] == v[0];
    }
    size_t at = 0;
    if (n) buf[0] = 0;
    for (int f = 0; f < (same ? 1 : fans) && at < n; f++) {
      int w = v[f] < 0 ? snprintf(buf + at, n - at, "%s-", f ? "/" : "") : snprintf(buf + at, n - at, "%s%.0f", f ? "/" : "", v[f]);
      if (w < 0) return;
      at += (size_t)w;
    }
    if (at < n) snprintf(buf + at, n - at, " rpm");
  }
}

// (10 Dec 2026) The fans that never had plausible limits (smc.h), one bit each; their limits are read again here, the
// others' are read by apply. Such a fan cannot be put in manual: there is no target to write (fan_clamp).
static int limits_missing(void) {
  int missing = 0;
  for (int f = 0; f < nfans && f < FAN_MAX_COUNT; f++) {
    float mn, mx;
    if (!fan_limits_plausible(fan_limits[f][0], fan_limits[f][1]) && fan_limits_read(f, &mn, &mx)) missing |= 1 << f;
  }
  return missing;
}
// One line when the fans start to stay with Apple for a fan without plausible limits (Ftst), one when that ends. It can
// start again only for a fan found later: once a fan has had plausible limits it keeps them.
static void holdback_said(int missing) {
  static int was;
  int f = 0;
  while (f < FAN_MAX_COUNT - 1 && !(missing >> f & 1)) f++;
  if (missing && !was) logf_("fans stay with Apple: fan %d has no plausible limits, and with Ftst fancurve drives all of them or none", f);
  if (!missing && was) logf_("every fan has plausible limits now: fancurve drives the fans");
  was = missing;
}

// Each fan's limits, for its levels (level_rpm): read at start and every minute; apply reads them too, in every cycle
// that drives the fans, and fan_clamp keeps the last good ones (smc.h, fan_limits_read). say: a line for a fan when what
// was read changes, minimum or maximum, with the last good ones the fan keeps meanwhile. The levels in the line come
// from level_rpm: the lowest and the highest of both curves on this fan.
// (10 Dec 2026) Good limits that change are said at once. A wrong or unreadable reading (also from one wrong value to
// another, 65535 then 900) is said at once the first time, then at most once an hour with the count (repeat_hit): a
// reading that changed every minute logged a line a minute. One that is still wrong an hour after the last line, with
// changes not said, is said then, even if it has not changed since. The good ones that come back after it are said
// only if a wrong line was logged since the last good one, so the last line about a fan is never a wrong reading
// that has passed, and a fan that goes back and forth logs about two lines an hour.
typedef struct { int read; float mn, mx, kept_mn, kept_mx; } LimitsSaid;  // no padding: compared with memcmp
static LimitsSaid limits_said[FAN_MAX_COUNT];
static int limits_known[FAN_MAX_COUNT];
static float limits_good_said[FAN_MAX_COUNT][2];  // the good limits in the last good line, and a wrong line since then
static int limits_wrong_said[FAN_MAX_COUNT];
static Repeat limits_wrong[FAN_MAX_COUNT];
static void limits_check(int say) {
  double t = mono();
  for (int f = 0; f < nfans && f < FAN_MAX_COUNT; f++) {
    float mn, mx;
    LimitsSaid now;
    memset(&now, 0, sizeof now);
    now.read = fan_limits_read(f, &mn, &mx);
    if (now.read != -1) { now.mn = mn; now.mx = mx; }  // a read that fails says no numbers
    now.kept_mn = fan_limits[f][0]; now.kept_mx = fan_limits[f][1];
    int due = now.read != 0 && limits_wrong[f].unsaid && t - limits_wrong[f].said >= 3600;
    if (!say || (limits_known[f] && !memcmp(&now, &limits_said[f], sizeof now) && !due)) continue;
    limits_said[f] = now; limits_known[f] = 1;
    int kept = fan_limits_plausible(now.kept_mn, now.kept_mx);
    if (now.read == 0) {
      if (!limits_wrong_said[f] && limits_good_said[f][0] == mn && limits_good_said[f][1] == mx) continue;
      limits_good_said[f][0] = mn; limits_good_said[f][1] = mx; limits_wrong_said[f] = 0;
      float low = 0, high = 0;
      for (int k = 0; k < 2; k++)
        for (int l = 0; l < NLEVELS; l++) {
          float v = level_rpm(k ? &AGGRESSIVE : &MODERATE, l, mn, mx);
          if (v > 0 && (!low || v < low)) low = v;
          if (v > high) high = v;
        }
      logf_("fan %d: %.0f to %.0f rpm: its curve levels run from %.0f to %.0f rpm", f, mn, mx, low, high);
      continue;
    }
    if (!repeat_hit(&limits_wrong[f], t, 3600)) continue;
    char more[48];
    repeat_more(&limits_wrong[f], t, more, sizeof more);
    limits_wrong_said[f] = 1;
    if (now.read == -2 && kept)
      logf_("fan %d: limits %.0f to %.0f rpm look wrong: it keeps %.0f to %.0f rpm, the last good ones%s", f, mn, mx, now.kept_mn, now.kept_mx, more);
    else if (now.read == -2) logf_("fan %d: limits %.0f to %.0f rpm look wrong: fancurve does not drive it until they are right%s", f, mn, mx, more);
    else if (kept) logf_("fan %d: limits not readable: it keeps %.0f to %.0f rpm, the last good ones%s", f, now.kept_mn, now.kept_mx, more);
    else logf_("fan %d: limits not readable: fancurve does not drive it until they are%s", f, more);
  }
}

// The power source: 1 battery (or a UPS), 0 charger, -1 not known. Not known counts as the charger for the profile,
// which has the more cautious one, and as the battery for keeping the Mac awake (awake_allowed).
static int power_source(void) {
  CFStringRef t = IOPSGetProvidingPowerSourceType(NULL);
  return !t ? -1 : CFEqual(t, CFSTR(kIOPMBatteryPowerKey)) || CFEqual(t, CFSTR(kIOPMUPSPowerKey));
}

// The charge of the internal battery in percent; -1 if there is none or it cannot be read.
static int battery_percent(void) {
  int pct = -1;
  CFTypeRef info = IOPSCopyPowerSourcesInfo();
  CFArrayRef list = info ? IOPSCopyPowerSourcesList(info) : NULL;
  for (CFIndex i = 0; list && i < CFArrayGetCount(list) && pct < 0; i++) {
    CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
    CFStringRef type = d ? CFDictionaryGetValue(d, CFSTR(kIOPSTypeKey)) : NULL;
    CFNumberRef c = d ? CFDictionaryGetValue(d, CFSTR(kIOPSCurrentCapacityKey)) : NULL;
    CFNumberRef m = d ? CFDictionaryGetValue(d, CFSTR(kIOPSMaxCapacityKey)) : NULL;
    int cur = 0, max = 0;
    if (!type || !CFEqual(type, CFSTR(kIOPSInternalBatteryType)) || !c || !m) continue;
    if (CFNumberGetValue(c, kCFNumberIntType, &cur) && CFNumberGetValue(m, kCFNumberIntType, &max) && max > 0 && cur >= 0)
      pct = (int)((long)cur * 100 / max);
  }
  if (list) CFRelease(list);
  if (info) CFRelease(info);
  return pct;
}

// --- Keeping the Mac awake ---------------------------------------------------------------------------------------
// A PreventUserIdleSystemSleep assertion: it stops only idle sleep; the display turns off anyway and a closed
// lid still puts the Mac to sleep.
static IOPMAssertionID awake_id;
static int awake_held;
// avg: the average that asks for it (awake_step).
static void awake_take(float avg) {
  static int failed;
  if (awake_held) return;
  int bad = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                        CFSTR("fancurve: chip is hot"), &awake_id) != kIOReturnSuccess;
  if (bad && !failed) logf_("cannot keep the Mac awake (assertion refused)");
  if (!bad) logf_("chip hot: keeping the Mac awake (average %.1f °C, %.0f °C or more for %d s)", avg, AWAKE_ON, AWAKE_AFTER);
  failed = bad; awake_held = !bad;
}
// cooled: the average let it go (awake_step). Otherwise the line before says why: sleep, stop, the setting, the battery.
static void awake_release(int cooled) {
  if (!awake_held) return;
  IOPMAssertionRelease(awake_id);
  awake_held = 0;
  if (cooled) logf_("no longer keeping the Mac awake (average under %.0f °C for %d s)", AWAKE_OFF, HOLD);
  else logf_("no longer keeping the Mac awake");
}

// --- Shared state ------------------------------------------------------------------------------------------------
// Sleep notifications arrive on another queue: smc_lock keeps the cycle and the notification from writing together, and
// protects everything that the cycle, the socket commands and the notifications change or read below.
static pthread_mutex_t smc_lock = PTHREAD_MUTEX_INITIALIZER;
static State ctl;
static Manual manual;
static Quiet quiet;
static Awake awake;
static Resp resp;         // who made the heat (see "The responsible process")
static int battery_low;   // the Mac would be kept awake, but the battery is too low (awake_allowed)
static char which[5] = "----";
static int cur_profile = -1, cur_battery, cur_act = ACT_APPLE, was_maxc;
static float cur_t = -1, cur_target;
// the curve and the level the last cycle drove the fans at (ACT_CURVE), for a change of profile (use_curve)
static const Curve *cur_curve; static int cur_level;
static int last_err[FAN_MAX_COUNT], fan_apple[FAN_MAX_COUNT];  // fans left to Apple because they are higher
static int energy_cur[2] = {-1, -1}, energy_due = 1;
// What the last completed read found on each source: 2 a mode with powermode, 1 a mode with only lowpowermode (no High
// Power), -1 no mode it can read (no line, or a powermode line without a value it takes), 0 no read completed yet. Only a
// completed read can establish that a source has no mode (< 0). It picks the key pmset writes with (> 0).
static int energy_top[2];
static int energy_yield[2], last_call_mode[2] = {-1, -1}, energy_pending[2] = {-1, -1};
static char energy_error[64];
static TempAcc acc_5s, acc_1m;
static int asleep, dark_wake;  // see "Mac sleep"

// State for the Fan Monitor app: a single file of ~1 KB, replaced whole on every cycle. It does not grow: the history is
// in the ring files and the log.
static int status_failed;
// What the last cycle decided for "fans_by": BY_LIMITS, BY_MACOS or BY_NONE (cycle). Ftst that cannot be
// cleared is read from ftst_stuck and unheld whenever the status is written, asleep and stopped too: the fans stay
// held at maximum then, and a fan nobody drives stays so (last_tries, on_power). The cycle's word holds only until the
// next cycle: sleep, wake and stop set it back to BY_NONE, so a status written between cycles (energy_publish, the
// power command) never carries one from before them.
static int cur_by;
// The lid, the battery and the session as lid_poll last read them (see "The lid, the battery and the session").
static int lid_now = LID_UNKNOWN, lid_observed = LID_UNKNOWN, lid_has, lid_causes = -1, sleep_off = -1, batt_now = BATT_NONE, ext_now;
static int console_uid = -1;  // -1: nobody at the console, or the login window
static float batt_now_c;
static double lid_polled = -1, batt_unreadable_since = -1;
static char boot_id[48];  // diagnostic only; empty when unreadable
// One lease and one assertion, both process-local. The UID that armed remains pinned until the lid opens. The lease
// ends on uptime(), which stops in sleep: an app that slept with the Mac could not renew.
static struct { double until; int uid, external, reported; } lid_lease = {.uid = -1};
static Lid lid_state;
static SleepTry lid_sleep;
static int lid_owner = -1, lid_low, lid_low_now, lid_fans_max;  // lid_low_now: LOW_*, since L1 asked
static IOPMAssertionID lid_assertion;
static double lid_trip_time, lid_slept_time, lid_woke_time;
static int lid_slept_heat;
// One guard slot. The ladder and guard use the same sleep attempt and shutdown child. low_sources
// holds the bit of each source still under the guard's power override, including recovery at startup.
static struct {
  Guard state;
  GuardAct last;
  double asked, display_until;
  unsigned episode;
  int display_uid, display_external, answer, answer_uid, sleeping, low_sources, low_requested, low_applied;
} lid_guard;
static long long shutdown_time;
static char shutdown_reason[L3_RECORD];
static pid_t shutdown_pid;
static struct { double next; Repeat starts, spawn_errors, child_errors; } shutdown_retry;
enum { SHUTDOWN_RETRY = 30, SHUTDOWN_LOG_EVERY = 3600 };
static const char *lid_blocked;
static void write_status(const char *state) {
  char js[4096];
  double now = mono(), wall_now = wall();
  int by = ftst_stuck ? (unheld ? BY_NOBODY : BY_MAX_HELD) : strcmp(state, "running") ? BY_NONE : cur_by;
  // Only a fan the daemon holds (or cannot tell, its mode unreadable), and only while running: asleep or stopped it
  // holds none. Whatever writes the state between cycles, a run that ended with a hand-back never shows.
  int not_turning[FAN_MAX_COUNT];
  for (int f = 0; f < FAN_MAX_COUNT; f++) not_turning[f] = fst[f].run.on && (held[f] || fst[f].ours < 0);
  Status st = {.s = &ctl, .state = state, .act = cur_act, .t = cur_t, .sensor = which, .now = now, .wall = wall_now,
               .pid = (int)getpid(), .nfans = nfans, .by_apple = fan_apple, .error = last_err, .manual_rpm = cur_target,
               .on_battery = cur_battery, .profile = cur_profile < 0 ? settings.profile[cur_battery] : cur_profile,
               .set = &settings, .energy = {energy_cur[0], energy_cur[1]}, .energy_error = energy_error,
               .man = &manual, .quiet = &quiet, .awake = awake_held, .dark = dark_wake, .ev_seq = ev_seq, .ev_type = ev_type, .ev_time = ev_time,
               .pending = energy_pending, .resp = &resp, .battery_low = battery_low, .energy_yield = {energy_yield[0], energy_yield[1]},
               .energy_top = {energy_top[0], energy_top[1]}, .not_turning = strcmp(state, "running") ? NULL : not_turning,
               .limits = fan_limits, .fans_by = by, .nobody = (unsigned)unheld,
               // the pause is on the monotonic clock, which counts sleep: as Unix time for the app. A command ends it
               // (take.until 0) before the next cycle: then no time
               .fans_by_until = by == BY_MACOS && take.until > now ? wall_now + (take.until - now) : 0,
               .batt = batt_now, .batt_c = batt_now_c, .lid_shown = lid_has, .lid = lid_now, .causes_sleep = lid_causes,
               .sleep_disabled = sleep_off, .lid_awake = lid_has && nfans ? &lid_state : NULL, .lid_blocked = lid_blocked,
               .lid_trip_time = lid_trip_time, .lid_slept_time = lid_slept_time, .lid_woke_time = lid_woke_time,
               .lid_slept_heat = lid_slept_heat,
               .lid_guard = lid_has ? &lid_guard.state : NULL, .lid_guard_act = &lid_guard.last, .lid_guard_asked = lid_guard.asked,
               .shutdown_time = shutdown_time, .shutdown_reason = shutdown_reason};
  int n = status_json(js, sizeof js, &st);
  static double failed_at;
  if (n <= 0) errno = EOVERFLOW;
  int ok = n > 0 && replace_file(RUN_DIR, RUN_DIR "/fancurve.json", RUN_DIR "/fancurve.json.tmp", js, (size_t)n, 0) == 0;
  if (!ok && !status_failed) {
    logf_("cannot write %s/fancurve.json (%s): the Fan Monitor app will not see the state", RUN_DIR, strerror(errno));
    failed_at = mono();
  }
  if (ok && status_failed) logf_("%s/fancurve.json written again after %.0f s", RUN_DIR, mono() - failed_at);
  status_failed = !ok;
}

// --- Power mode ----------------------------------------------------------------------------------------------------
// The event loop owns one child. Reads and writes share the same slot. A write is followed by a read
// before planning another write, so a newer command can replace either source's target at any point.
static struct {
  pid_t pid;
  int fd, source, target, killed;  // source -1: pmset -g custom
  unsigned guard_episode;
  double deadline;
  char output[4096];
  size_t used;
  int overflow;
} pm;
static const char *const source_name[] = {"ac", "battery"};
static const char *const MODE_NAME[3] = {"Automatic", "Low Power", "High Power"};  // pmset's numbers as macOS names them
static int verifying[2] = {-1, -1}, energy_refused[2], timed_out[2];  // timed_out: the write being verified was killed
static unsigned verifying_guard[2];  // which guard episode owned the write, or 0
static double last_energy_read;
// A mode left unknown is read again while the ladder is armed: LID_REREADS times in a row, at most one every LID_REREAD_S
// (under a cycle, so each cycle finds one due), then once a minute as ever.
enum { LID_REREAD_S = 4, LID_REREADS = 6 };
static double energy_started;
static int lid_rereads;
static char pass_error[64];
// macOS posts this when an energy preference changes, by anyone, with the new mode already in pmset (seen on macOS 27.3).
// It is not documented, so it only brings the minute's read forward (energy_sooner). It never sets energy_due, which
// drops the read in progress and keeps lid_low_observed waiting: a change nobody asked fancurve for must do neither.
#define ENERGY_POSTED "com.apple.system.powermanagement.prefschange"
// ENERGY_SOON_S: the least between the start of a read and one that a signal brings forward. ENERGY_OWN_S: how long after a
// write of ours a signal counts as its own, which the read-back has served (someone else's in there waits for the minute).
enum { ENERGY_SOON_S = 5, ENERGY_OWN_S = 2 };
static int energy_token = -1, energy_told;  // -1: not registered; a signal no read has covered yet
static double energy_own_until;
static int energy_early, energy_rewrote;    // this pass came from a signal; one that did wrote a mode

// Without rc, the end of the watch; with one, macOS refused it.
static void energy_unwatch(uint32_t rc) {
  if (rc) logf_("power mode: macOS does not announce its changes (error %u): read once a minute", rc);
  if (energy_token >= 0) notify_cancel(energy_token);
  energy_token = -1; energy_told = 0;
}
static void energy_watch(void) {
  uint32_t rc = notify_register_check(ENERGY_POSTED, &energy_token);
  if (rc) { energy_token = -1; energy_unwatch(rc); }
}
// 1 if the signal came since the last look. A look costs a read of shared memory.
static int energy_signal(void) {
  int posted = 0;
  uint32_t rc = energy_token < 0 ? 0 : notify_check(energy_token, &posted);
  if (rc) energy_unwatch(rc);
  return !rc && posted;
}
// 1 when a signal brings the minute's read forward. A pass that ended with an error or a refusal keeps its minute, so no
// write is tried again sooner. So does one brought forward that had to write: something may be undoing Low Power at L1.
static int energy_sooner(double now) {
  if (energy_signal() && now >= energy_own_until) energy_told = 1;
  return energy_told && !dark_wake && !energy_rewrote && !*pass_error && !energy_refused[0] && !energy_refused[1] &&
         now - energy_started >= ENERGY_SOON_S;
}

// A write uses the key of the source's last read: lowpowermode where it has no High Power, powermode otherwise. pm_takes:
// that key takes the mode. energy_observed checks it before it plans a write and says why when it does not (fit_mode
// leaves no such case); pm_start refuses one all the same, whoever asks.
static int pm_takes(int source, int target) { return energy_top[source] > 0 && target >= 0 && target <= energy_top[source]; }
static int pm_start(int source, int target) {
  int fd[2];
  if (source >= 0 && (!DRIVES || !pm_takes(source, target))) return -1;
  if (pipe(fd)) return -1;
  if (fcntl(fd[0], F_SETFL, O_NONBLOCK) < 0) { close(fd[0]); close(fd[1]); return -1; }
  posix_spawn_file_actions_t fa;
  posix_spawnattr_t at;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_adddup2(&fa, fd[1], 1);
  posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
  posix_spawnattr_init(&at);
  posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);
  char num[2] = {(char)('0' + target), 0};
  char *argv[] = {(char *)PMSET, source < 0 ? "-g" : source ? "-b" : "-c",
                  source < 0 ? "custom" : energy_top[source] == 1 ? "lowpowermode" : "powermode", source < 0 ? NULL : num, NULL},
       *envp[] = {NULL};
  pid_t pid;
  if (source < 0) { energy_signal(); energy_told = 0; }  // this read covers every signal up to here
  int rc = posix_spawn(&pid, PMSET, &fa, &at, argv, envp);
  posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
  close(fd[1]);
  if (rc) { close(fd[0]); return -1; }
  pm.pid = pid; pm.fd = fd[0]; pm.source = source; pm.target = target;
  pm.guard_episode = 0;
  pm.deadline = mono() + 5; pm.killed = pm.overflow = 0; pm.used = 0;
  return 0;
}

// Bound work per visit even if the child produces more output than we can use.
static void pm_drain(void) {
  char chunk[1024];
  for (int i = 0; i < 8; i++) {
    ssize_t n = read(pm.fd, chunk, sizeof chunk);
    if (n <= 0) break;
    if (pm.used + (size_t)n >= sizeof pm.output) pm.overflow = 1;
    else { memcpy(pm.output + pm.used, chunk, (size_t)n); pm.used += (size_t)n; }
  }
  pm.output[pm.used] = 0;
}

// 0 while running (including a killed child yet to be reaped), 1 on success, negative on failure.
static int pm_poll(void) {
  int status;
  pm_drain();
  pid_t w = waitpid(pm.pid, &status, WNOHANG);
  if (!w || (w < 0 && errno == EINTR)) {
    if (!pm.killed && mono() >= pm.deadline) { kill(pm.pid, SIGKILL); pm.killed = 1; }
    return 0;
  }
  pm_drain();
  close(pm.fd); pm.pid = 0;
  if (pm.killed) return -2;
  return w > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0 && !pm.overflow ? 1 : -1;
}

// pass_end: a pass of reads and writes is over (a timeout in the middle of one also publishes). How long an error
// lasted, and how many passes had one, is said when it is over.
static void energy_publish(int pass_end) {
  static double since;
  static int passes;
  if (*pass_error && !*energy_error) { since = mono(); passes = 0; }
  if (*pass_error && pass_end) passes++;
  if (strcmp(pass_error, energy_error)) {
    if (*pass_error) logf_("power mode: %s", pass_error);
    else logf_("power mode: back to normal after %d passes with errors in %.0f s", passes, mono() - since);
  }
  snprintf(energy_error, sizeof energy_error, "%s", pass_error);
  if (cur_profile >= 0) write_status(asleep ? "asleep" : "running");
}

// L1's Low Power after a pass over the energy modes. In effect only if fancurve set it (lid_saved_ac): one that was on
// before L1 has no more to give. A read that failed or shows no mode says nothing (energy_tick reads again soon): asked for,
// it still waits, LID_LOW_WAIT_S at most; in effect, its minute goes on from low_since, and only another mode ends it.
// Nothing to say past L1, or when fancurve itself gives the mode back (lid_low 0).
static void lid_low_observed(void) {
  if (!lid_low || lid_state.level != LID_L1 || (lid_low_now != LOW_ASKED && lid_low_now != LOW_ON) || energy_due || energy_cur[0] < 0) return;
  if (energy_cur[0] == 1 && settings.lid_saved_ac >= 0) {
    if (lid_low_now != LOW_ON) logf_("lid awake: L1: Low Power in effect");
    lid_low_now = LOW_ON;
    return;
  }
  if (lid_low_now == LOW_ASKED && pm.pid && energy_pending[0] == 1) return;  // being written, or after the battery's
  logf_(energy_cur[0] == 1 ? "lid awake: L1: Low Power was already on" : "lid awake: L1: Low Power not in effect");
  lid_low_now = LOW_NO;
}

static void read_failed(int rc) {
  snprintf(pass_error, sizeof pass_error, rc == -2 ? "pmset timed out" : "pmset -g custom failed");
  energy_cur[0] = energy_cur[1] = -1;
  lid_low_observed();
  last_energy_read = mono();
  energy_publish(1);
}

// The writes of each source's mode that did not take at once (E01). kept_error: pass_error says "pmset timed out" only
// because a write that timed out is being tried again; it goes when that run ends.
static PmTries pm_tries[2] = {{-1, 0, 0, 0}, {-1, 0, 0, 0}};
static int kept_error;

// What the first read after a start decided for one source (E02), with why. branch: which rule of energy_observed
// took it; before: the settings found at start; high: the mode the settings ask for there is High Power, on a source
// that has none (fit_mode: Automatic in its place).
enum { OBS_NONE, OBS_RELEASED, OBS_LATER, OBS_REFUSED, OBS_ADOPTED_CALL, OBS_FOLLOWED };
static void energy_start_line(int i, int cur, int branch, int call, int target, int high, const Settings *before) {
  char why[160];
  int user = before->user_powermode[i], saved = before->saved_powermode[i];
  if (branch == OBS_ADOPTED_CALL)
    snprintf(why, sizeof why, "adopted as the choice: a call had saved powermode %d, and macOS has neither it nor Automatic", saved);
  else if (branch == OBS_FOLLOWED)
    snprintf(why, sizeof why, "adopted as the choice: changed in System Settings while fancurve was stopped (the choice was powermode %d)", user);
  else if (call && target == 1 && before->pending[i] && user == 1)
    snprintf(why, sizeof why, "a call is on: Low Power, the choice made in the app, until it ends");
  else if (call) snprintf(why, sizeof why, "a call is on: %s until it ends", target == 1 ? "Low Power" : "Automatic");
  else if (high)
    snprintf(why, sizeof why, "powermode 2 (High Power) is not on this Mac: %s", target < 0 || target == cur ? "Automatic in its place, in effect"
                                                                                                    : "writing Automatic in its place");
  else if (target < 0) snprintf(why, sizeof why, user >= 0 ? "the choice, in effect" : "no choice made: left as it is");
  else if (target == cur) snprintf(why, sizeof why, "the choice, in effect");
  else if (before->pending[i] && target == user) snprintf(why, sizeof why, "the choice powermode %d was not confirmed before the stop: writing it", target);
  else if (saved >= 0 && target == saved) snprintf(why, sizeof why, "putting back powermode %d, saved before a call", target);
  else snprintf(why, sizeof why, "writing powermode %d", target);
  logf_("power mode (%s) at start: macOS has powermode %d: %s", source_name[i], cur, why);
}

// One run of writes of a source (E01): its end, when it is worth a line.
static void pm_tries_end(int i, int outcome, const PmTries *t) {
  if (t->tries < 2 && !t->timeouts) return;  // one attempt: its line and the error line say it all
  double secs = mono() - t->since;
  char why[64];
  if (energy_refused[i]) snprintf(why, sizeof why, "macOS refused it");
  else if (energy_pending[i] >= 0) snprintf(why, sizeof why, "powermode %d is wanted now", energy_pending[i]);
  else snprintf(why, sizeof why, "macOS already has the mode wanted now (powermode %d)", energy_cur[i]);
  if (outcome == PM_DONE)
    logf_("power mode (%s): powermode %d in effect after %d attempts (%d timed out) in %.0f s", source_name[i], t->target,
          t->tries, t->timeouts, secs);
  else
    logf_("power mode (%s): stopped writing powermode %d after %d attempts (%d timed out) in %.0f s: %s", source_name[i],
          t->target, t->tries, t->timeouts, secs, why);
}

// Quiet ended here: a source that still has the call's own Low Power and a mode to put back keeps it for the next call
// no more than the saved mode says (call_mode). Not after a restart: a call renewed then goes on with its Low Power.
static void call_ended(void) {
  for (int i = 0; i < 2; i++) call_stale[i] = settings.saved_powermode[i] >= 0 && (settings.call_powermode[i] == 1 || call_stale[i]);
}

// End or keep the current run of power-mode attempts after read-back.
static void energy_attempt_observed(int i, int cur) {
  PmTries ended;
  int outcome = pm_tries_read(&pm_tries[i], cur, energy_pending[i], &ended);
  if (outcome != PM_KEEP) {
    pm_tries_end(i, outcome, &ended);
    if (kept_error) { pass_error[0] = 0; kept_error = 0; }
  } else if (pm_tries[i].timeouts && !*pass_error) {
    // Still to be tried again after a timeout: the status keeps saying so until the mode is in effect or dropped.
    snprintf(pass_error, sizeof pass_error, "pmset timed out");
    kept_error = 1;
  }
}

// Reconcile a complete read against the latest settings. A write of ours (even one that timed out)
// retains its source until we get a usable read-back. The other source can still change externally.
static void energy_observed(void) {
  static int seen;  // a read was completed since the start
  static int top_said[2] = {-1, -1};  // the kind of each source the log last named
  int cur[2], top[2], next_write = -1, calls[2] = {0, 0};
  unsigned guard_writes = 0;
  parse_powermode(pm.output, cur, top);
  for (int i = 0; i < 2; i++) {
    // The kind of source, kept only with a mode read: a powermode line without a value it takes is no mode at all.
    // The settings are not touched here: a 2 on a source without High Power stays on disk (planned_mode).
    energy_top[i] = cur[i] < 0 ? -1 : top[i];
    // Which key this source has, once known, and again only if it changes: a Mac with High Power, the usual case, says
    // nothing new at start.
    if (energy_top[i] > 0 && energy_top[i] != top_said[i] && (energy_top[i] == 1 || top_said[i] > 0)) {
      if (energy_top[i] == 1) logf_("power mode (%s): this Mac has no High Power: lowpowermode, Automatic or Low Power", source_name[i]);
      else logf_("power mode (%s): this Mac has High Power: powermode, Automatic, Low Power or High Power", source_name[i]);
    }
    if (energy_top[i] > 0) top_said[i] = energy_top[i];
  }
  Settings before = settings;
  for (int i = 0; i < 2; i++) {
    int call = quiet.active && !lid_state.regime && !lid_guard.state.acted && i == cur_battery && !energy_yield[i];
    int kind = energy_top[i];
    if (kind > 0 && verifying_guard[i]) {
      if (cur[i] == 1) {
        if (lid_guard.last.episode == verifying_guard[i]) lid_guard.last.low_power = 1;
        if (lid_guard.state.acted && lid_guard.episode == verifying_guard[i]) lid_guard.low_applied = 1;
      }
      verifying_guard[i] = 0;
    }
#ifndef DEV_PROBES
    // Both thermal overrides use the same write and read-back path. Their saved mode is committed before pmset.
    // Unwind it before a call or a pending user choice uses the mode underneath.
    int ladder = i == 0 && (lid_low || settings.lid_saved_ac >= 0);
    int bit = 1 << i;
    int guard_low = (lid_guard.low_sources & bit) && (lid_guard.low_requested || settings.lid_guard_saved[i] >= 0);
    int *saved = ladder ? &settings.lid_saved_ac : &settings.lid_guard_saved[i];
    int low = (ladder && lid_low) || guard_low;
    if (kind > 0 && (low || *saved >= 0)) {
      if (!ladder && *saved >= 0 && cur[i] != 1 && verifying[i] < 0) {
        // A restart may find that the override never took, or that someone changed it in System Settings.
        // A verified, currently active guard may reapply Low Power, saving the new choice first.
        if (cur[i] != fit_mode(*saved, kind)) {
          if (!settings.pending[i]) settings.user_powermode[i] = cur[i];
          settings.saved_powermode[i] = settings.call_powermode[i] = last_call_mode[i] = -1;
          call_stale[i] = 0;
          energy_yield[i] = quiet.active; call = 0;
          logf_("lid guard: power mode (%s) changed outside fancurve to powermode %d", source_name[i], cur[i]);
          *saved = cur[i];
        }
        if (!lid_guard.low_requested) {
          lid_guard.low_sources &= ~bit;
          low = 0;
        }
      }
      if (low && *saved < 0 && cur[i] != 1) *saved = cur[i];
      int target = low ? 1 : fit_mode(*saved, kind);
      if (!low && target == cur[i]) {
        if (!ladder) logf_("lid guard: power mode (%s) back to %s", source_name[i], MODE_NAME[cur[i]]);
        *saved = -1;
        // A guard slot underneath L1 is now free to restore on the next read.
        if (ladder && settings.lid_guard_saved[i] >= 0) energy_due = 1;
        timed_out[i] = 0;
        if (ladder) verifying[i] = -1;
      } else {
        int failed = verifying[i] == target && cur[i] != target;
        int later = failed && timed_out[i];
        if (later && !*pass_error) snprintf(pass_error, sizeof pass_error, "pmset timed out");
        if (failed && !later) {
          if (!*pass_error) snprintf(pass_error, sizeof pass_error, "powermode %d not in effect on %s", target, source_name[i]);
          energy_refused[i] = 1;
        }
        verifying[i] = -1; timed_out[i] = 0;
        energy_cur[i] = cur[i];
        energy_pending[i] = cur[i] == target || energy_refused[i] ? -1 : target;
        if (energy_pending[i] >= 0 && !later) {
          next_write = i;
          if (!ladder && low && lid_guard.low_requested) guard_writes |= (unsigned)bit;
        }
        energy_attempt_observed(i, cur[i]);
        continue;
      }
    }
#endif
    // Every comparison with macOS below uses the planned mode: a 2 where there is no High Power counts as Automatic
    int target = planned_mode(&settings, i, call, cur[i], quiet.low, kind);
    int own = verifying[i] >= 0, later = 0, branch = OBS_NONE;
    if (kind < 0) {
      if (target >= 0 && !*pass_error) snprintf(pass_error, sizeof pass_error, "no powermode for %s", source_name[i]);
      energy_cur[i] = -1;
      energy_pending[i] = target;
      continue;
    }
    if (!own && last_call_mode[i] >= 0 && cur[i] != last_call_mode[i]) {
      energy_yield[i] = quiet.active;
      // The user turned the step down here: the other source does not inherit it (it may start there by its own reading).
      if (quiet.active && quiet.low) { quiet.low = 0; quiet.low_wall = 0; }
      settings.saved_powermode[i] = settings.user_powermode[i] = settings.call_powermode[i] = -1;
      settings.pending[i] = 0; call = 0; branch = OBS_RELEASED;
      logf_("power mode (%s): changed outside fancurve to powermode %d: left as it is", source_name[i], cur[i]);
    } else if (own && timed_out[i] && cur[i] != verifying[i] && target == verifying[i]) {
      // A pmset killed at its deadline gave no answer, so macOS refused nothing: the target waits for the next read.
      if (!*pass_error) snprintf(pass_error, sizeof pass_error, "pmset timed out");
      later = 1; branch = OBS_LATER;
    } else if (own && cur[i] != verifying[i] && target == verifying[i]) {
      if (!*pass_error) snprintf(pass_error, sizeof pass_error, "powermode %d not in effect on %s", target, source_name[i]);
      branch = OBS_REFUSED;
      if (!call && settings.pending[i]) {
        // The rejected choice must not displace the mode saved before a call.
        settings.pending[i] = 0;
        settings.user_powermode[i] = settings.saved_powermode[i] >= 0 ? settings.saved_powermode[i] : cur[i];
      } else energy_refused[i] = 1;
    } else if (!own && (!call || !seen) && last_call_mode[i] < 0 && settings.saved_powermode[i] >= 0 &&
               !call_left(&settings, i, cur[i]) && cur[i] != fit_mode(settings.saved_powermode[i], kind)) {
      // A mode is still saved from a call, and macOS has neither it nor a mode of the call (Automatic, or the Low Power
      // recorded in call_powermode): the daemon died during the call and somebody chose this mode since. It stays, as
      // the choice (it used to be written over).
      settings.saved_powermode[i] = settings.call_powermode[i] = -1; settings.pending[i] = 0;
      settings.user_powermode[i] = cur[i]; branch = OBS_ADOPTED_CALL;
      logf_("power mode (%s): changed outside fancurve to powermode %d: left as it is", source_name[i], cur[i]);
    } else if (!own && !settings.pending[i] && settings.saved_powermode[i] < 0 && last_call_mode[i] < 0 &&
               settings.user_powermode[i] >= 0 && fit_mode(settings.user_powermode[i], kind) != cur[i]) {
      settings.user_powermode[i] = cur[i];  // System Settings, including changes while the daemon was stopped
      branch = OBS_FOLLOWED;
    }
    verifying[i] = -1; timed_out[i] = 0;
    energy_cur[i] = cur[i]; last_call_mode[i] = call ? cur[i] : -1; calls[i] = call;
    int raw = desired_mode(&settings, i, call, cur[i], quiet.low);
    target = fit_mode(raw, kind);
    // High Power planned as Automatic (fit_mode) because this source has none. A choice of it still waiting says so, in
    // the words the app has for this ("This Mac has no High Power Mode."), and is then settled as Automatic.
    int high = kind == 1 && (raw == 2 || (raw < 0 && !call && settings.user_powermode[i] == 2));
    if (!call && kind == 1 && raw == 2 && settings.pending[i] && settings.user_powermode[i] == 2 && !*pass_error)
      snprintf(pass_error, sizeof pass_error, "no high power on %s", source_name[i]);
    if (call && target != cur[i] && settings.saved_powermode[i] < 0) settings.saved_powermode[i] = cur[i];
    // Saved with the mode found, before pmset is run: a restart must know the call's Low Power for its own.
    if (call && settings.saved_powermode[i] >= 0) settings.call_powermode[i] = target;
    // The call before's leftover Low Power stays one until a read shows it gone, or this call chooses Low Power itself.
    if (cur[i] != 1 || settings.saved_powermode[i] < 0 || (call && (quiet.low || settings.user_powermode[i] == 1))) call_stale[i] = 0;
    if (!call && target == cur[i]) { settings.pending[i] = 0; settings.saved_powermode[i] = settings.call_powermode[i] = -1; }
    energy_pending[i] = target == cur[i] || energy_refused[i] ? -1 : target;
    if (energy_pending[i] >= 0 && !later && next_write < 0) next_write = i;
    energy_attempt_observed(i, cur[i]);
    if (!seen) energy_start_line(i, cur[i], branch, call, target, high, &before);
  }
  seen = 1;
  if ((energy_settings_dirty || memcmp(&before, &settings, sizeof settings)) && settings_save()) {
    // Retain the observation and retry the durable save before any write, even if an external
    // change just ended quiet's ownership and there will be no second change to observe.
    energy_settings_dirty = 1;
    snprintf(pass_error, sizeof pass_error, "cannot save settings");
  } else {
    energy_settings_dirty = 0;
    int mode = next_write >= 0 ? energy_pending[next_write] : -1, w = next_write;
    if (w >= 0 && !pm_takes(w, mode)) {
      // A mode this source's key does not take is never handed to pmset: it did not fail, it was not run.
      snprintf(pass_error, sizeof pass_error, energy_top[w] > 0 ? "no high power on %s" : "no powermode for %s", source_name[w]);
    } else if (w >= 0) {
      // The first attempt at a mode; the ones after a timeout are counted, and said when the run ends. A call's write,
      // and the one that puts a source back after a call, also say so in words.
      if (pm_tries_write(&pm_tries[w], mode, mono())) {
        if (calls[w] && mode == 1 && settings.pending[w] && settings.user_powermode[w] == 1)
          logf_("quiet: power mode (%s) from %s to Low Power, the choice made in the app", source_name[w], MODE_NAME[cur[w]]);
        else if (calls[w])
          logf_("quiet: power mode (%s) from %s to %s until quiet ends", source_name[w], MODE_NAME[cur[w]], MODE_NAME[mode]);
        else if (settings.saved_powermode[w] >= 0)
          logf_("quiet: power mode (%s) back to %s, %s", source_name[w], MODE_NAME[mode],
                settings.pending[w] && fit_mode(settings.user_powermode[w], energy_top[w]) == mode ? "the choice made meanwhile"
                                                                                                    : "the mode before quiet");
        logf_("power mode (%s): powermode %d, was %d", source_name[w], mode, cur[w]);
      }
      if (pm_start(w, mode)) snprintf(pass_error, sizeof pass_error, "pmset failed");
      else if (guard_writes & (1u << w)) pm.guard_episode = lid_guard.episode;
      if (energy_early) energy_rewrote = 1;
    }
  }
  lid_low_observed();
  energy_publish(1);
}

// Called with smc_lock, between fan cycles and socket polls. No sleep, blocking pipe read or blocking waitpid.
static void energy_tick(int allow_start) {
  if (pm.pid) {
    int was_killed = pm.killed;
    int rc = pm_poll();
    if (!rc) {
      if (!was_killed && pm.killed) {
        snprintf(pass_error, sizeof pass_error, "pmset timed out");
        energy_publish(0);
      }
      return;
    }
    if (pm.source >= 0) {
      verifying[pm.source] = pm.target; timed_out[pm.source] = rc == -2;
      verifying_guard[pm.source] = pm.guard_episode;
      if (rc == -2) { snprintf(pass_error, sizeof pass_error, "pmset timed out"); kept_error = 0; }
      // The first timeout of a run (E01): which mode, which attempt, and when the next one is due (the next minute's read).
      if (rc == -2 && pm_tries_timeout(&pm_tries[pm.source]))
        logf_("power mode (%s): pmset timed out writing powermode %d (attempt %d): tried again at the next read, in %.0f s",
              source_name[pm.source], pm.target, pm_tries[pm.source].tries, fmax(0, last_energy_read + 60 - mono()));
      energy_own_until = mono() + ENERGY_OWN_S;
      if (pm_start(-1, 0)) read_failed(-1);
    } else if (rc < 0) read_failed(rc);
    // A command or source switch during this read requires a fresh snapshot. Keep the write
    // verification marker until that snapshot arrives, even if the old read saw our write.
    else if (!energy_due) energy_observed();
    if (pm.pid) return;  // else what is due starts now, not at the next cycle: L1 waits for its answer
  }
  // Counted from the start of the last read: one that hung is made again at once.
  double now = mono();
  if (energy_cur[0] >= 0) lid_rereads = 0;
  int again = lid_state.armed && energy_cur[0] < 0 && lid_rereads < LID_REREADS && now - energy_started >= LID_REREAD_S;
  if (!allow_start) return;
  int early = !energy_due && !again && now - last_energy_read < 60;
  if (early && !energy_sooner(now)) return;
  if (again) lid_rereads++;
  energy_early = early;
  if (!early) energy_rewrote = 0;
  energy_due = 0; last_energy_read = energy_started = now;
  memset(energy_refused, 0, sizeof energy_refused);
  pass_error[0] = 0; kept_error = 0;
  if (pm_start(-1, 0)) read_failed(-1);
}

// --- Processes ---------------------------------------------------------------------------------------------------
// Every 5 s the energy, CPU and memory counters of every process (proc_pid_rusage): watts and CPU come from the
// difference with the previous sampling. They are used by the "procs" command and, averaged over the minute, by procs-1m.ring.
// Intervals are measured with uptime, which like those counters does not advance during sleep.
enum { PROCS_MAX = 8192, PROCS_REPLY = 30 };
static Proc *procs, *procs_old;
static int nprocs;
static double procs_up, procs_wall, procs_dt, procs_total, minute_up;
static uint64_t procs_abs;
static MinuteAcc minute;

// A java process is asked about once (hint_for), and at most HINTS_PER_SAMPLE new ones per sampling: anyone can
// start processes called java, each with a megabyte of arguments to read. The others wait for the next sampling.
enum { HINTS_PER_SAMPLE = 16 };
static const char HINT_LATER[] = "";
static int by_pid(const void *a, const void *b) { int x = *(const int *)a, y = *(const int *)b; return (x > y) - (x < y); }

// What a java process is doing, from its arguments (java_hint). The buffer is as large as the maximum of the arguments:
// with a smaller one the kernel does not give the start.
static const char *hint_for(int pid) {
  static char *buf; static size_t cap;
  if (!buf) {
    int mib[2] = {CTL_KERN, KERN_ARGMAX}, max = 0; size_t l = sizeof max;
    if (sysctl(mib, 2, &max, &l, NULL, 0) || max <= 0) max = 1 << 20;
    if (!(buf = malloc((size_t)max))) return "";
    cap = (size_t)max;
  }
  int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid}; size_t len = cap;
  if (sysctl(mib, 3, buf, &len, NULL, 0)) return "";
  return java_hint(buf, len);
}

// 1 if it took a sample.
static int procs_sample(void) {
  static int pids[PROCS_MAX];
  static mach_timebase_info_data_t tb;
  double up = uptime();
  if (!procs || (procs_up > 0 && up - procs_up < 4.5)) return 0;  // one sample every 5 s even if the cycle runs at 1 s
  if (!tb.denom) mach_timebase_info(&tb);
  uint64_t abs_now = mach_absolute_time();
  int n = proc_listallpids(pids, sizeof pids);
  if (n <= 0) return 0;
  if (n > PROCS_MAX) n = PROCS_MAX;
  qsort(pids, (size_t)n, sizeof *pids, by_pid);
  Proc *tmp = procs_old; procs_old = procs; procs = tmp;
  int nold = nprocs, m = 0, asked = 0;
  double dt = procs_up > 0 ? up - procs_up : 0, total = 0;
  if (minute_up == 0) minute_up = up;
  minute.seconds += dt;
  for (int i = 0; i < n; i++) {
    struct rusage_info_v6 ri; struct proc_bsdinfo bi;
    Proc *p = &procs[m];
    if (pids[i] <= 0 || proc_pid_rusage(pids[i], RUSAGE_INFO_V6, (rusage_info_t *)&ri)) continue;
    if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &bi, sizeof bi) != (int)sizeof bi) continue;
    memset(p, 0, sizeof *p);
    p->pid = pids[i]; p->uid = bi.pbi_uid; p->start = ri.ri_proc_start_abstime; p->energy_nj = ri.ri_energy_nj;
    p->cpu_ns = (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;  // the times are in mach_absolute_time units
    p->memory = ri.ri_phys_footprint;
    snprintf(p->name, sizeof p->name, "%s", bi.pbi_name[0] ? bi.pbi_name : bi.pbi_comm);
    if (p->name[0] >= '0' && p->name[0] <= '9') {  // maybe Claude Code, which is named like its version
      char path[PROC_PIDPATHINFO_MAXSIZE];
      if (proc_pidpath(p->pid, path, sizeof path) > 0) claude_name(p->name, path);
    }
    const Proc *old = proc_find(procs_old, nold, p->pid);
    if (old && old->start != p->start) old = NULL;
    proc_rate(p, old, procs_abs, dt);
    p->hint = strcmp(p->name, "java") ? "" : old && !strcmp(old->name, "java") && old->hint != HINT_LATER ? old->hint
              : asked++ < HINTS_PER_SAMPLE ? hint_for(p->pid) : HINT_LATER;
    p->counted = old ? old->counted : 0;
    total += p->watts;
    if (p->watts > 0) {
      char label[PROCS_NAME];
      proc_label(label, p->name, p->hint);
      minute_add(&minute, label, p->watts, p->cpu, (double)p->memory, dt, !p->counted);
      p->counted = 1;
    }
    m++;
  }
  nprocs = m; procs_dt = dt; procs_total = total; procs_up = up; procs_abs = abs_now; procs_wall = wall();
  if (up - minute_up >= 59.5) {
    ProcsRec rec; uint8_t raw[PROCS_REC];
    minute_close(&minute, procs_wall, &rec);
    procs_pack(raw, &rec);
    ring_append(&ring_pr, raw);
    for (int i = 0; i < nprocs; i++) procs[i].counted = 0;
    minute_up = up;
  }
  return 1;
}

// Reply to "procs" (to be freed): the PROCS_REPLY processes that use the most at the last sampling.
static char *procs_reply(void) {
  static char paths[PROCS_REPLY][1025];
  const Proc *rows[PROCS_REPLY]; const char *pp[PROCS_REPLY];
  // Before the second sampling there is no interval to measure over: empty list, as PROTOCOL.md says.
  int ready = procs && procs_dt > 0;
  int idx[PROCS_REPLY], n = ready ? top_procs(procs, nprocs, idx, PROCS_REPLY) : 0;
  size_t cap = 256 << 10;  // 30 paths of 1 KB, even all of characters to be written as \u00XX
  char *buf = malloc(cap);
  if (!buf) return NULL;
  for (int i = 0; i < n; i++) {
    rows[i] = &procs[idx[i]]; pp[i] = paths[i];
    if (proc_pidpath(rows[i]->pid, paths[i], sizeof paths[i]) <= 0) paths[i][0] = 0;
  }
  if (procs_json(buf, cap, ready ? procs_wall : 0, ready ? procs_dt : 0, ready ? procs_total : 0, rows, pp, n) < 0)
    snprintf(buf, cap, "error internal\n");
  return buf;
}

// --- Mac sleep -----------------------------------------------------------------------------------------------
// IORegisterForSystemPower reports full -> dark as WillSleep and dark -> full as HasPoweredOn.
// powerd's separate CPU-loss message also covers dark -> sleep. Either path parks the cycle
// before acknowledging. Even a full -> dark notification can precede real sleep by a
// few seconds. The clocks tell us when the Mac actually slept. Manual survives sleep
// and resumes at full wake if its timer has time left. The hot-chip keep-awake assertion
// is released before sleep and stays off in DarkWake. State changes use smc_lock.
static io_connect_t pm_root;
static SleepClock last_clock;
static double asleep_mono;
static int target_dark, cpu_off, dark_checked, connection_failed;

static SleepClock sleep_clock(void) { return (SleepClock){mono(), uptime()}; }

// Record a wake only for a matching sleep event. A missed sleep has no known start time.
static void resumed(int announced, int no_sleep) {
  cur_by = BY_NONE;
  if (announced) event(EV_WAKE, no_sleep ? WAKE_NO_SLEEP : 0);
  temp_acc_reset(&acc_5s, mono()); temp_acc_reset(&acc_1m, mono());
  power_minute = (PowerMinute){0};
  power_skip_until = ceil(wall() / POWER_MINUTE) * POWER_MINUTE;
  if (!no_sleep) {
    restart_curve(&ctl, mono());
    resp = (Resp){0};
    awake_release(0); awake = (Awake){0};
  }
  // A dark target is evidence for one wait only. Require a fresh delivery on the next one.
  asleep = cpu_off = target_dark = 0;
  dark_wake = 1;  // until the full wake or an accepted command
}

// The root domain publishes what is powered ("System Capabilities", IOPMrootDomain.cpp), and graphics is on only when
// the Mac is fully awake. -1 when it cannot be read.
static int system_caps(void) {
  int caps = 0, known = 0;
  io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
  CFTypeRef value = root ? IORegistryEntryCreateCFProperty(root, CFSTR("System Capabilities"), kCFAllocatorDefault, 0) : NULL;
  if (value && CFGetTypeID(value) == CFNumberGetTypeID()) known = CFNumberGetValue(value, kCFNumberIntType, &caps);
  if (value) CFRelease(value);
  if (root) IOObjectRelease(root);
  return known && caps >= 0 ? caps : -1;
}
static int caps_graphics(int caps) { return caps >= 0 && (caps & kIOPMSystemCapabilityGraphics); }
// "15, graphics on" as the log writes it: the number as ioreg shows it.
static const char *caps_text(char *buf, size_t n, int caps) {
  if (caps < 0) snprintf(buf, n, "not readable");
  else snprintf(buf, n, "%d, graphics %s", caps, caps_graphics(caps) ? "on" : "off");
  return buf;
}

// After a start or a full-wake notification without graphics in System Capabilities, the main loop reads it every
// quarter of a second for up to two minutes and logs once when graphics shows, or that it did not: on a real Mac it
// says whether the start was a DarkWake and how far the property lags behind the notification. From: what started it.
enum { CAPS_WATCH_FOR = 120 };
static double caps_watch_at;
static const char *caps_watch_from;
static void caps_watch(const char *from, int caps) {
  caps_watch_from = caps_graphics(caps) ? NULL : from;
  caps_watch_at = mono();
}
// With smc_lock.
static void caps_watch_poll(void) {
  if (!caps_watch_from) return;
  int caps = system_caps();
  double after = mono() - caps_watch_at;
  char text[40];
  if (caps_graphics(caps)) logf_("System Capabilities %s, %.1f s after the %s", caps_text(text, sizeof text, caps), after, caps_watch_from);
  else if (after >= CAPS_WATCH_FOR)
    logf_("System Capabilities still %s %d s after the %s", caps_text(text, sizeof text, caps), CAPS_WATCH_FOR, caps_watch_from);
  else return;
  caps_watch_from = NULL;
}

// --- The lid, the battery and the session ------------------------------------------------------------------------
// The lid, battery, and console session, sampled by lid_poll. The console name, uid and boot id stay out of logs.
#ifndef IOPMCopySystemPowerSettings
extern CFDictionaryRef IOPMCopySystemPowerSettings(void);  // private, in IOKit: pmset's settings, with SleepDisabled
#endif
#ifndef IOPMSleepSystemWithOptions
extern IOReturn IOPMSleepSystemWithOptions(io_connect_t fb, CFDictionaryRef options);  // private, in IOKit
#endif

static int registry_flag(io_registry_entry_t e, CFStringRef key) {
  CFTypeRef v = IORegistryEntryCreateCFProperty(e, key, kCFAllocatorDefault, 0);
  int r = v && CFGetTypeID(v) == CFBooleanGetTypeID() ? CFBooleanGetValue(v) : -1;
  if (v) CFRelease(v);
  return r;
}
static CFTypeRef registry_dictionary(io_registry_entry_t e, CFStringRef key) {
  CFTypeRef v = IORegistryEntryCreateCFProperty(e, key, kCFAllocatorDefault, 0);
  if (v && CFGetTypeID(v) == CFDictionaryGetTypeID()) return v;
  if (v) CFRelease(v);
  return NULL;
}
static double registry_number(CFTypeRef v) {
  double n;
  if (!v || CFGetTypeID(v) != CFNumberGetTypeID() || !CFNumberGetValue(v, kCFNumberDoubleType, &n) || !isfinite(n)) return NAN;
  // IOKit can report a signed result as an unsigned 32-bit word.
  if (!CFNumberIsFloatType(v) && n > INT32_MAX && n <= UINT32_MAX) n -= (double)UINT32_MAX + 1;
  return n;
}
static float telemetry_watts(CFDictionaryRef d, CFStringRef key) {
  double mw = d ? registry_number(CFDictionaryGetValue(d, key)) : NAN;
  return fabs(mw) <= 500000 ? (float)(mw / 1000) : NAN;
}

static void power_poll(double now, int portable) {
  static int desktop;
  if (dark_wake || desktop || now < power_paused_until) return;
  double time = wall();
  if (time < power_skip_until && power_skip_until - time <= POWER_MINUTE) return;
  power_skip_until = 0;
  io_service_t batt = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
  if (!batt) { desktop = !portable; return; }
  CFDictionaryRef data = registry_dictionary(batt, CFSTR("PowerTelemetryData"));
  CFDictionaryRef adapter = registry_dictionary(batt, CFSTR("AdapterDetails"));
  // Only inspect these numeric subkeys of the registry dictionaries.
  CFTypeRef external = IORegistryEntryCreateCFProperty(batt, CFSTR("ExternalConnected"), kCFAllocatorDefault, 0);
  double plug = external && CFGetTypeID(external) == CFBooleanGetTypeID() ? CFBooleanGetValue(external) : registry_number(external);
  int plugged = plug == 0 || plug == 1 ? (int)plug : -1;
  if (external) CFRelease(external);
  CFTypeRef charge = IORegistryEntryCreateCFProperty(batt, CFSTR("CurrentCapacity"), kCFAllocatorDefault, 0);
  double percent = registry_number(charge);
  double rating = adapter ? registry_number(CFDictionaryGetValue(adapter, CFSTR("Watts"))) : NAN;
  PowerReading v = power_values(telemetry_watts(data, CFSTR("SystemPowerIn")), telemetry_watts(data, CFSTR("SystemLoad")),
                                telemetry_watts(data, CFSTR("BatteryPower")), rating > 0 && rating <= 500 ? (float)rating : NAN,
                                percent >= 0 && percent <= 100 ? (int)percent : -1, plugged);
  int supported = data != NULL;
  if (charge) CFRelease(charge);
  if (adapter) CFRelease(adapter);
  if (data) CFRelease(data);
  IOObjectRelease(batt);

  if (ring_power.fd < 0) {
    if ((!supported && !ring_power.retry) || now < ring_power.retry) return;
    ring_open(&ring_power);
    if (ring_power.fd < 0) { power_minute = (PowerMinute){0}; return; }
    if (!power_last_sample && ring_power.count) {
      uint8_t t[8];
      uint32_t last = (ring_power.next + ring_power.cap - 1) % ring_power.cap;
      if (pread(ring_power.fd, t, sizeof t, RING_HEADER + (off_t)last * POWER_REC) == sizeof t)
        power_last_sample = get_f64(t);
    }
  }
  // Like temperature history, keep writing with the current clock. Readers resolve overlapping times.
  double backwards = power_last_sample - time;
  if (backwards >= POWER_CLOCK_STEP) {
    power_minute = (PowerMinute){0};
    logf_("history power-1m.ring: wall clock moved backwards, restarting minute sampling");
  } else if (backwards > 0) {
    // Keep the current bucket if a small clock correction crossed the minute boundary.
    time = power_last_sample;
  }
  power_last_sample = time;
  uint8_t raw[POWER_REC];
  if (power_step(&power_minute, time, v, raw)) ring_append(&ring_power, raw);
}

// AppleClamshellState first, MSLD only where the root domain does not publish it. Both readable and different:
// disagree, not known. has: the Mac has a lid by either. causes: AppleClamshellCausesSleep, which turns No with
// anyone's sleep mask (xnu): alone it does not mean an external display.
static int lid_read(int *has, int *causes, int *disagree) {
  io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
  int cs = root ? registry_flag(root, CFSTR(kAppleClamshellStateKey)) : -1;
  *causes = root ? registry_flag(root, CFSTR(kAppleClamshellCausesSleepKey)) : -1;
  if (root) IOObjectRelease(root);
  int smc = lid_msld();
  *has = cs >= 0 || smc != LID_SMC_NONE;
  *disagree = cs >= 0 && smc >= 0 && cs != smc;
  if (*disagree) return LID_UNKNOWN;
  return cs >= 0 ? cs : smc >= 0 ? smc : LID_UNKNOWN;
}
// Read now, before a shutdown: lid_now can be BATT_EVERY s old. Sources that differ where it was closed: a lid caught
// moving, wait for the next polls.
static int lid_opening(void) {
  int has, causes, disagree, lid = lid_read(&has, &causes, &disagree);
  return lid == LID_OPEN || (disagree && lid_now == LID_CLOSED);
}
// pmset disablesleep: 1, 0 (also when the settings do not name it), -1 when the settings cannot be read or are odd.
static int sleep_disabled_read(void) {
  CFDictionaryRef d = IOPMCopySystemPowerSettings();
  int r = -1, n;
  if (d && CFGetTypeID(d) == CFDictionaryGetTypeID()) {
    CFTypeRef v = CFDictionaryGetValue(d, CFSTR("SleepDisabled"));
    if (!v) r = 0;
    else if (CFGetTypeID(v) == CFBooleanGetTypeID()) r = CFBooleanGetValue(v);
    else if (CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue(v, kCFNumberIntType, &n)) r = n != 0;
  }
  if (d) CFRelease(d);
  return r;
}
// The console user's uid; -1 for nobody or the login window. The name is only compared, never kept.
static int console_read(void) {
  uid_t uid = 0; gid_t gid = 0;
  CFStringRef name = SCDynamicStoreCopyConsoleUser(NULL, &uid, &gid);
  int r = name && CFGetTypeID(name) == CFStringGetTypeID() && !CFEqual(name, CFSTR("loginwindow")) ? (int)uid : -1;
  if (name) CFRelease(name);
  return r;
}
static int boot_read(char *out, size_t n) {
  size_t len = n - 1;
  memset(out, 0, n);
  if (sysctlbyname("kern.bootsessionuuid", out, &len, NULL, 0) || len < 2 || len >= n) { out[0] = 0; return -1; }
  return 0;
}
// PROVISIONAL until owner test R1b: an external display is an IOMobileFramebufferShim with "external" true and
// DisplayAttributes (the M5's four empty ports of 13 Dec 2026 have none). Anything missing or odd reads as no external
// display. The app's live lease, rather than this diagnostic reading, decides D6.
static int external_display(void) {
  io_iterator_t it = 0;
  int found = 0;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &it) != KERN_SUCCESS) return 0;
  for (io_object_t e; (e = IOIteratorNext(it)) != 0;) {
    if (!found && registry_flag(e, CFSTR("external")) == 1) {
      CFTypeRef a = IORegistryEntryCreateCFProperty(e, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0);
      found = a != NULL;
      if (a) CFRelease(a);
    }
    IOObjectRelease(e);
  }
  IOObjectRelease(it);
  return found;
}
static const char *flag_text(int v) { return v < 0 ? "not readable" : v ? "yes" : "no"; }
// With smc_lock, from the cycle: every BATT_EVERY s. Each reading gets a line when it changes, all of them at the first.
static int lid_poll(double now) {
  if (lid_polled >= 0 && now - lid_polled < BATT_EVERY && now >= lid_polled) return 0;
  static int differed;
  int first = lid_polled < 0, has, causes, disagree;
  lid_polled = now;
  int lid = lid_read(&has, &causes, &disagree), off = sleep_disabled_read(), uid = console_read();
  lid_observed = lid;
  differed = disagree ? 1 + (differed > 0) : 0;
  if (differed == 1) lid = lid_now;  // once: the last value, a lid caught moving
  float c = 0; char key[5] = "";
  int b = battery_temp(&c, key), ext = lid == LID_CLOSED ? external_display() : 0;
  if (b != BATT_ODD) batt_unreadable_since = -1;
  else if (batt_unreadable_since < 0) batt_unreadable_since = now;
  if (first || has != lid_has || (has && lid != lid_now))
    logf_("lid: %s", !has ? "none on this Mac" : lid == LID_CLOSED ? "closed" : lid == LID_OPEN ? "open"
                     : disagree ? "not known (AppleClamshellState and MSLD disagree)" : "not readable");
  if (has && (first || causes != lid_causes)) logf_("AppleClamshellCausesSleep: %s", flag_text(causes));
  if (first || off != sleep_off) logf_("sleep disabled (pmset disablesleep): %s", flag_text(off));
  if (first || (uid >= 0) != (console_uid >= 0) || uid != console_uid)
    logf_("console user: %s", uid < 0 ? "nobody" : first || console_uid < 0 ? "present" : "changed");
  if (uid != lid_guard.display_uid) lid_guard.display_until = 0;
  if (first || b != batt_now)
    logf_("battery temperature: %s", b == BATT_OK ? key : b == BATT_NONE ? "none on this Mac" : "NOT readable (no plausible value)");
  if (lid == LID_CLOSED && ext != ext_now) logf_("external display with the lid closed: %s (provisional reading)", ext ? "yes" : "no");
  lid_now = lid; lid_has = has; lid_causes = causes; sleep_off = off; console_uid = uid; batt_now = b; ext_now = ext;
  if (b == BATT_OK) batt_now_c = c;
  power_poll(now, has || b != BATT_NONE);
  return 1;
}

// The verified sleep path checks for sleep notifications or a measured sleep gap after requesting sleep.
// *plain = 1: macOS refused the thermal reason, and the result is that of a plain request made right after it.
static int sleep_call(int how, int *plain) {
  *plain = 0;
  io_connect_t fb = IOPMFindPowerManagement(MACH_PORT_NULL);
  if (!fb) return SLEEP_REFUSED;
  IOReturn r = kIOReturnNoMemory;
  if (how == SLEEP_THERMAL) {
    const void *k[] = {CFSTR("Sleep Reason")}, *v[] = {CFSTR("Dark Wake Thermal Emergency")};
    CFDictionaryRef opt = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (opt) { r = IOPMSleepSystemWithOptions(fb, opt); CFRelease(opt); }
    *plain = r != kIOReturnSuccess && r != kIOReturnNotPermitted;
  }
  if (how != SLEEP_THERMAL || *plain) r = IOPMSleepSystem(fb);
  IOServiceClose(fb);
  return r == kIOReturnSuccess ? SLEEP_ACCEPTED : r == kIOReturnNotPermitted ? SLEEP_NOT_PERMITTED : SLEEP_REFUSED;
}
// L3's record before /sbin/shutdown: always L3_RECORD bytes, the file replaced whole and synced (the cap: one record).
#define LID_GUARD_RECORD_PREFIX "lid_guard_"
static int l3_write(long long when, const char *reason) {
  char rec[L3_RECORD];
  l3_record(rec, when, reason);
  return replace_file(DB_DIR, DB_DIR "/last-shutdown", DB_DIR "/last-shutdown.tmp", rec, sizeof rec, 1);
}

// Read at startup from the daemon's fixed path. Never expose arbitrary file text as JSON or log content.
static void l3_load(void) {
  char rec[L3_RECORD + 1] = {0}, *end, *reason;
  struct stat st;
  int fd = open(DB_DIR "/last-shutdown", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0) return;
  ssize_t n = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == L3_RECORD ? read(fd, rec, L3_RECORD) : -1;
  close(fd);
  if (n != L3_RECORD || rec[L3_RECORD - 1] != '\n' || memcmp(rec, "shutdown ", 9) ||
      rec[9] < '1' || rec[9] > '9') return;
  errno = 0;
  long long when = strtoll(rec + 9, &end, 10);
  if (errno || when <= 0 || when > 99999999999LL || *end != ' ') return;
  reason = ++end;
  while ((*end >= 'a' && *end <= 'z') || (*end >= '0' && *end <= '9') || *end == '_') end++;
  if (end == reason || *end != ' ') return;
  for (const char *pad = end; pad < rec + L3_RECORD - 1; pad++) if (*pad != ' ') return;
  int guard = !strncmp(reason, LID_GUARD_RECORD_PREFIX, sizeof LID_GUARD_RECORD_PREFIX - 1);
  if (guard) reason += sizeof LID_GUARD_RECORD_PREFIX - 1;
  if (end == reason) return;
  memcpy(shutdown_reason, reason, (size_t)(end - reason));
  shutdown_time = when;
  // If the shutdown record made it to disk but the disarm did not, recover it once. A later explicit
  // enable writes newer settings. A boot therefore needs both a saved enable and a new console lease.
  struct timespec stamp = st.st_mtimespec;
  if (!guard && settings.lid_awake && (stamp.tv_sec > settings_mtime.tv_sec ||
      (stamp.tv_sec == settings_mtime.tv_sec && stamp.tv_nsec >= settings_mtime.tv_nsec))) {
    settings.lid_awake = 0;
    if (settings_save()) energy_settings_dirty = 1;
  }
}

#ifdef DEV_PROBES
#define dlog logf_
static struct {
  double lease_until; int lease_uid, uid, test, refuse, refused, real, shutdown_real;
} dev = {.lease_uid = -1, .uid = -1};
#endif

static void lid_release(void) {
  static int failed;
  if (!lid_assertion) return;
  IOReturn rc = IOPMAssertionRelease(lid_assertion);
  if (rc == kIOReturnSuccess || rc == kIOReturnNotFound) {
    lid_assertion = kIOPMNullAssertionID;
    logf_("lid awake: assertion released");
    failed = 0;
  } else if (!failed) {
    failed = 1;
    logf_("lid awake: could not release assertion, retrying");
  }
}

static void shutdown_reap(void) {
  if (!shutdown_pid) return;
  int status;
  pid_t r = waitpid(shutdown_pid, &status, WNOHANG);
  if (!r || (r < 0 && errno == EINTR)) return;
  shutdown_pid = 0;
  if (r < 0 || !WIFEXITED(status) || WEXITSTATUS(status)) {
    double now = mono();
    char more[48];
    if (repeat_hit(&shutdown_retry.child_errors, now, SHUTDOWN_LOG_EVERY)) {
      repeat_more(&shutdown_retry.child_errors, now, more, sizeof more);
      logf_("L3: /sbin/shutdown failed%s", more);
    }
  }
}

// The durable record marks a request. No helper exit status can confirm that the machine shut down.
static void l3_shutdown(const char *reason, int guard) {
  memset(&shutdown_retry, 0, sizeof shutdown_retry);
  char record_reason[L3_RECORD];
  if (!guard) {
    lid_lease.until = 0;
    settings.lid_awake = 0;
    if (settings_save()) { energy_settings_dirty = 1; logf_("L3: could not save lid_awake=0"); }
  }
  snprintf(record_reason, sizeof record_reason, "%s%s", guard ? LID_GUARD_RECORD_PREFIX : "", reason);
  long long when = (long long)wall();
  if (l3_write(when, record_reason)) logf_("L3: shutdown record not written");
  else {
    shutdown_time = when;
    snprintf(shutdown_reason, sizeof shutdown_reason, "%s", reason);
  }
#ifdef DEV_PROBES
  dev.shutdown_real = dev.real;
  if (!dev.shutdown_real) dlog("L3 would run /sbin/shutdown -h now (%s)", reason);
#endif
}

static int lid_ladder_owns(void) {
  return lid_state.regime || lid_state.latched || lid_state.level != LID_L0 || lid_assertion;
}

static int lid_guard_external(double now, int uid, int fresh) {
  if (lid_guard.display_external && lid_guard.display_until > now && lid_guard.display_uid == uid) return 1;
  if (lid_lease.external && lid_lease.reported && lid_lease.until > now && lid_lease.uid == uid) return 1;
  return fresh ? external_display() : ext_now;
}

static int lid_guard_closed(int uid) {
  if (!settings.lid_guard || asleep || lid_ladder_owns()) return 0;
  int has, causes, disagree;
  return lid_read(&has, &causes, &disagree) == LID_CLOSED && !lid_guard_external(uptime(), uid, 1);
}

static void shutdown_tick(double now) {
#ifdef DEV_PROBES
  if (!dev.real || !dev.shutdown_real) return;
#endif
  int guard = lid_state.level != LID_L3 && lid_guard.state.acted == GUARD_SHUTDOWN;
  if (asleep || (!guard && lid_state.level != LID_L3) || shutdown_pid || now < shutdown_retry.next) return;
  if (guard ? !lid_guard_closed(console_read()) : lid_opening()) { shutdown_retry.next = now + BATT_EVERY; return; }
  shutdown_retry.next = now + SHUTDOWN_RETRY;
  char more[48];
  if (repeat_hit(&shutdown_retry.starts, now, SHUTDOWN_LOG_EVERY)) {
    repeat_more(&shutdown_retry.starts, now, more, sizeof more);
    logf_("L3 runs /sbin/shutdown -h now (%s)%s", guard ? lid_guard.state.reason : lid_state.reason, more);
  }
  posix_spawn_file_actions_t fa;
  posix_spawnattr_t at;
  int rc = posix_spawn_file_actions_init(&fa);
  if (!rc) {
    for (int fd = 0; fd < 3 && !rc; fd++)
      rc = posix_spawn_file_actions_addopen(&fa, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
    if (!rc && !(rc = posix_spawnattr_init(&at))) {
      rc = posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);
      char *argv[] = {"/sbin/shutdown", "-h", "now", NULL}, *envp[] = {NULL};
      pid_t pid;
      if (!rc && !(rc = posix_spawn(&pid, argv[0], &fa, &at, argv, envp))) shutdown_pid = pid;
      posix_spawnattr_destroy(&at);
    }
    posix_spawn_file_actions_destroy(&fa);
  }
  if (rc && repeat_hit(&shutdown_retry.spawn_errors, now, SHUTDOWN_LOG_EVERY)) {
    repeat_more(&shutdown_retry.spawn_errors, now, more, sizeof more);
    logf_("L3: could not start /sbin/shutdown (%d)%s", rc, more);
  }
}

static int heat_reason(const char *r) {
  static const char *const heat[] = {"max_cooling", "spike", "trip", "battery", "fans_at_max", "l1_too_long"};
  for (size_t i = 0; r && i < sizeof heat / sizeof *heat; i++) if (!strcmp(r, heat[i])) return 1;
  return 0;
}

static int lid_external(void) {
  return lid_lease.until > uptime() && lid_lease.uid == console_uid && lid_lease.external;
}

static int lid_evaluate(double now, int polled, int source, float t) {
  int lease = lid_lease.until > uptime(), uid = lid_lease.uid, test = 0, enabled = settings.lid_awake;
#ifdef DEV_PROBES
  if (dev.lease_until > 0) { lease = dev.lease_until > uptime(); uid = dev.lease_uid; enabled = 1; }
  test = dev.test;
#endif
  if (!enabled && !lid_assertion && !lid_state.regime && settings.lid_saved_ac < 0 && !lid_low) {
    lid_blocked = sleep_off == 1 ? "sleep_disabled" : batt_now != BATT_OK ? "battery_reading" : NULL;
#ifndef DEV_PROBES
    return LID_ACT_NONE;
#endif
  }
  int old_level = lid_state.level, was_regime = lid_state.regime, was_armed = lid_state.armed, was_cooled = lid_state.cooled;
  LidIn in = {.now = now, .lid = lid_now, .enabled = enabled, .on_ac = source == 0, .lease = lease,
              .console = console_uid >= 0 && uid == console_uid && (lid_now == LID_OPEN || lid_owner == uid),
              .sleep_disabled = sleep_off, .can_assert = lid_has && nfans > 0 && !dark_wake,
              .chip_ok = t >= 0, .avg_ok = !warming(&ctl), .sensors_failed = ctl.fails >= MAX_FAILS,
              .max_cooling = ctl.emergency, .fans_max = lid_fans_max,
              .chip = t, .avg = ctl.avg, .batt = batt_now, .batt_new = polled, .batt_c = batt_now_c,
              .sleep_l3 = !lid_guard.sleeping && sleep_l3_ready(&lid_sleep) && !lid_opening(),
              .sleep_asking = !lid_guard.sleeping && sleep_asking(&lid_sleep),
              .low = !DRIVES ? LOW_NO : lid_state.level ? lid_low_now
                     : energy_cur[0] == 0 || energy_cur[0] == 2 || (energy_cur[0] == 1 && settings.lid_saved_ac >= 0) ? LOW_OFF : LOW_NO,
              .external = lid_external(), .low_left = lid_low};
  LidLimits limits = lid_limits(settings.lid_trip, test);
  int action = lid_step(&lid_state, &in, &limits);
  const char *blocked = sleep_off == 1 ? "sleep_disabled" : batt_now != BATT_OK ? "battery_reading" : NULL;
  int has, causes, disagree;
  // Closed since the last poll, or not certain: macOS decides, nothing is armed.
  if (lid_now == LID_OPEN && lid_state.armed && !lid_assertion && lid_read(&has, &causes, &disagree) != LID_OPEN)
    lid_state.armed = 0;
  if (lid_now == LID_OPEN && lid_state.armed && !lid_assertion) {
    IOPMAssertionID id = kIOPMNullAssertionID;
    IOReturn rc = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventSystemSleep, kIOPMAssertionLevelOn,
                                          CFSTR("fancurve: awake with the lid closed"), &id);
    if (rc == kIOReturnSuccess && id) {
      lid_assertion = id;
      logf_("lid awake: assertion held");
    } else {
      lid_state.armed = 0;
      blocked = "assertion_failed";
      if (!lid_blocked || strcmp(lid_blocked, blocked)) logf_("lid awake: assertion refused (%d)", rc);
    }
  }
  if (!lid_state.armed) lid_release();
  if (lid_now == LID_OPEN) lid_owner = lid_state.armed ? uid : -1;
  if (lid_state.regime != was_regime) {
    energy_due = 1;
    logf_(lid_state.regime ? "lid awake: closed-lid cooling on" : "lid awake: closed-lid cooling off");
  }
  if (lid_state.level != old_level) {
    lid_trip_time = wall();
    if (lid_state.level) logf_("lid awake: L%d (%s)", lid_state.level, lid_state.reason);
  }
  if (lid_state.cooled && !was_cooled) logf_("lid awake: L1: temperatures back to normal");
  lid_blocked = blocked;
  if (action == LID_ACT_LOW_POWER) {
#ifndef DEV_PROBES
    lid_low = 1; lid_low_now = LOW_ASKED;
    energy_due = 1; lid_rereads = 0;
#else
    dlog("dev: lid ladder L1: Low Power (logged only) (%s)", lid_state.reason);
#endif
  }
  if (action == LID_ACT_RELEASE) {
    lid_low = 0; lid_low_now = LOW_OFF;
    energy_due = 1;
    logf_("lid awake: L1 over: cool, with an external display");
  }
  if (action == LID_ACT_SLEEP) {
    lid_guard.sleeping = 0;
    sleep_start(&lid_sleep, heat_reason(lid_state.reason) ? TRY_HEAT : TRY_PLAIN, now);
#ifdef DEV_PROBES
    dlog("dev: lid ladder L2: sleep (%s)", lid_state.reason);
#endif
  }
  if (lid_state.level == LID_L2 && lid_state.hot && !lid_guard.sleeping) sleep_heat(&lid_sleep);
  if (action == LID_ACT_RESTORE) {
    lid_low_now = LOW_OFF;
    if (!lid_guard.sleeping) sleep_went(&lid_sleep);
#ifdef DEV_PROBES
    dlog("dev: lid ladder back to L0 (lid open)");
#endif
  }
  if (was_armed && !lid_state.armed) lid_owner = -1;
  return action;
}

static void lid_guard_idle(int lid) {
  Guard *g = &lid_guard.state;
  if (g->acted) { logf_("lid guard: closed-lid cooling off"); energy_due = 1; }
  *g = (Guard){.held = lid != LID_OPEN && g->held};
  if (lid_guard.sleeping) sleep_went(&lid_sleep);
  lid_guard.sleeping = lid_guard.answer = lid_guard.low_requested = lid_guard.low_applied = 0;
  lid_guard.asked = 0;
}

static void lid_guard_record(int action) {
  lid_guard.last = (GuardAct){action, lid_guard.low_applied, lid_guard.state.reason, wall(), 0, lid_guard.episode};
}

static void lid_guard_restore(void) {
  if (lid_guard.low_sources || settings.lid_guard_saved[0] >= 0 || settings.lid_guard_saved[1] >= 0) energy_due = 1;
  lid_guard.low_sources = 0;
}

static int lid_restore_battery(double now) {
  if (lid_observed == LID_OPEN && batt_unreadable_since >= 0 && now - batt_unreadable_since >= BATT_RESTORE_MISSING_S)
    return BATT_NONE;
  return batt_now;
}

static int lid_guard_evaluate(double now, int polled, int source, float t) {
  if (!settings.lid_guard || lid_observed != LID_CLOSED || lid_ladder_owns() ||
      (!lid_guard.sleeping && sleep_asking(&lid_sleep))) {
    lid_guard_idle(lid_observed);
    return GUARD_NONE;
  }
  double up = uptime();
  if (lid_guard_external(up, console_uid, 0)) { lid_guard_idle(lid_observed); return GUARD_NONE; }
  Guard *g = &lid_guard.state;
  int old = g->acted, answer = lid_guard.answer;
  lid_guard.answer = ANSWER_NONE;
  if (answer && lid_guard.answer_uid != console_read()) answer = ANSWER_NONE;
  int avg_ok = t >= 0 && !warming(&ctl);
  GuardIn in = {.now = up, .lid = lid_observed, .others = 1, .enabled = 1,
                .answer = answer, .avg_ok = avg_ok, .avg = ctl.avg,
                .batt = batt_now, .batt_new = polled, .batt_c = batt_now_c,
                .normal = g->acted == GUARD_SLEEP && !needs_max(&ctl) &&
                          lid_temperatures_normal(avg_ok, ctl.avg, batt_now, batt_now_c),
                .low_power = (source >= 0 && energy_cur[source] == 1) || (!DRIVES && lid_guard.low_requested),
                .max_cooling = ctl.emergency,
                .sleep_l3 = lid_guard.sleeping && sleep_l3_ready(&lid_sleep),
                .sleep_asking = lid_guard.sleeping && sleep_asking(&lid_sleep)};
  int test = 0;
#ifdef DEV_PROBES
  test = dev.test;
#endif
  LidLimits limits = lid_limits(settings.lid_trip, test);
  int action = guard_step(g, &in, &limits);
  if (action == GUARD_COOLED) {
    logf_("lid guard: stopped asking for sleep after temperatures returned to normal");
    lid_guard.asked = 0;
    if (g->acted == GUARD_NONE) lid_guard_idle(lid_observed);
    else { sleep_went(&lid_sleep); lid_guard.sleeping = 0; }
    energy_due = 1;
    return GUARD_NONE;
  }
  if ((action == GUARD_ASK || action == GUARD_LOW_POWER) && !lid_guard_closed(console_read())) {
    lid_guard_idle(LID_UNKNOWN);
    return GUARD_NONE;
  }
  if (!old && g->acted) {
    if (!++lid_guard.episode) ++lid_guard.episode;
    logf_("lid guard: closed-lid cooling on");
    energy_due = 1;
  }
  if (guard_asking(g) && !lid_guard.asked) lid_guard.asked = wall();
  if (answer == ANSWER_KEEP) logf_("lid guard: Keep Awake selected");
  if (action == GUARD_ASK) logf_("lid guard: asking (%s)", g->reason);
  if (action == GUARD_LOW_POWER) {
    lid_guard_record(action);
    lid_guard.low_requested = 1;
#ifdef DEV_PROBES
    logf_("dev: lid guard: Low Power (logged only) (%s)", g->reason);
#else
    logf_("lid guard: Low Power requested (%s)", g->reason);
#endif
  }
  if (DRIVES && lid_guard.low_requested && source >= 0 && lid_guard.low_sources != (1 << source)) {
    lid_guard.low_sources = 1 << source;
    energy_due = 1;
  }
  if (action == GUARD_SLEEP) {
    lid_guard.sleeping = 1;
    sleep_start(&lid_sleep, TRY_THERMAL, now);  // another app keeps the Mac awake: a plain request may do nothing
  }
  return action;
}

// 0: the announced sleep ended with none measured (sleep_gap leaves out up to 0.5 s).
static void lid_sleep_went(double slept) {
  if (slept < SLEEP_BOUNCE) { sleep_bounced(&lid_sleep, mono()); return; }
#ifdef DEV_PROBES
  if (sleep_asking(&lid_sleep)) dlog("dev: sleep confirmed");
#endif
  lid_slept(&lid_state, slept);
  if (lid_guard.sleeping && sleep_asking(&lid_sleep)) {
    lid_guard.last.woke_at = fmax(lid_guard.last.time, wall());
  } else if (lid_state.level == LID_L2 && sleep_asking(&lid_sleep)) {
    lid_woke_time = wall();
    lid_slept_time = fmax(lid_trip_time, lid_woke_time - slept);
    lid_slept_heat = lid_sleep.heat != TRY_PLAIN;
  }
  lid_guard_idle(LID_UNKNOWN);
  lid_guard.display_until = 0;
  lid_lease.external = lid_lease.reported = 0;  // the display may have gone meanwhile: it counts once the app reports it again
  lid_observed = LID_UNKNOWN;
  batt_unreadable_since = -1;
  sleep_went(&lid_sleep);
}

static void lid_apply(double now, int action, int guard_action) {
  int guard = lid_guard.sleeping;
  if (action == LID_ACT_SHUTDOWN || guard_action == GUARD_SHUTDOWN) {
    if (guard) {
      if (!lid_guard_closed(console_read())) { lid_guard_idle(LID_UNKNOWN); return; }
      lid_guard_record(GUARD_SHUTDOWN);
      logf_("lid guard: shutdown requested (%s)", lid_guard.state.reason);
    }
    sleep_went(&lid_sleep);
    lid_guard.sleeping = 0;
#ifdef DEV_PROBES
    if (!guard) {
      dev.lease_until = 0;
      dlog("dev: lid ladder L3: shutdown (%s)", lid_state.reason);
    }
#endif
    l3_shutdown(guard ? lid_guard.state.reason : lid_state.reason, guard);
    return;
  }
  int ready = sleep_l3_ready(&lid_sleep);  // before sleep_due, which counts the request that was accepted and dropped
  int how = sleep_due(&lid_sleep, now), result, plain = 0;
  if (how == SLEEP_NONE) return;
  if (guard && !lid_guard_closed(console_read())) {
    lid_guard_idle(LID_UNKNOWN);
    return;
  }
  if (guard_action == GUARD_SLEEP) {
    lid_guard_record(GUARD_SLEEP);
    logf_("lid guard: sleep requested (%s)", lid_guard.state.reason);
  }
#ifdef DEV_PROBES
  if (dev.refuse && dev.refused < 3) { dev.refused++; result = SLEEP_REFUSED; }
  else
#endif
    result = sleep_call(how, &plain);
  const char *outcome = result == SLEEP_ACCEPTED ? "accepted" : result == SLEEP_NOT_PERMITTED ? "NOT permitted" : "refused";
  const char *path = "lid awake";
#ifdef DEV_PROBES
  path = "dev";
#endif
  if (guard) path = "lid guard";
  const char *reason = how == SLEEP_THERMAL ? " (Dark Wake Thermal Emergency)" : "";
  if (plain) { logf_("%s: sleep asked%s: %s", path, reason, "refused"); reason = ""; }  // then the plain one's line
  logf_("%s: sleep asked%s: %s", path, reason, outcome);
  sleep_returned(&lid_sleep, result, now);
  if (!ready && sleep_l3_ready(&lid_sleep)) {
#ifdef DEV_PROBES
    dlog("%s: the sleep path failed: L3 possible", path);
#else
    logf_("%s: the sleep path failed", path);
#endif
  }
}

#ifdef DEV_PROBES
static const char *dev_command(const Command *c) {
  double now = mono();
  switch (c->source) {
  case DEV_LID: {
    int console = console_read();
    if (console < 0 || (dev.uid != 0 && dev.uid != console)) return "permission denied";
    dev.lease_until = c->seconds ? uptime() + c->seconds : 0; dev.lease_uid = c->seconds ? console : -1;
    if (c->seconds) dlog("dev: lid lease on AC for %d s (uid %s)", c->seconds, dev.uid == 0 ? "root" : "of the client");
    else dlog("dev: lid lease off");
    break;
  }
  case DEV_SLEEP:
    lid_guard.sleeping = 0;
    sleep_start(&lid_sleep, c->on ? TRY_THERMAL : TRY_PLAIN, now);
    dlog(c->on ? "dev: sleep asked by hand, for heat" : "dev: sleep asked by hand");
    break;
  case DEV_THRESHOLDS:
    dev.test = c->on;
    dlog(c->on ? "dev: thresholds test (L1 battery 30 °C, L2 battery 31 °C or average 60 °C, L3 battery 32 °C)" : "dev: thresholds normal");
    break;
  case DEV_REFUSED:
    dev.refuse = c->on; dev.refused = 0;
    dlog(c->on ? "dev: the next three sleeps are refused on purpose" : "dev: sleeps are asked for real");
    break;
  case DEV_L3:
    dev.real = c->on;
    dlog(c->on ? "dev: L3 runs /sbin/shutdown for real" : "dev: L3 only logs");
    break;
  }
  return NULL;
}
#endif

// Optional SPI from Apple's IOKitUser/pwr_mgt.subproj/IOPMLibPrivate.h. The public SDK
// exports these symbols today. Weak imports let the daemon start without any of them.
typedef const struct __IOPMConnection *PowerConnection;
typedef void (*PowerCallback)(void *, PowerConnection, uint32_t, uint32_t);
enum { PM_CPU = 1, PM_VIDEO = 2 };  // powerd's bits, distinct from the registry's System Capabilities
#ifndef IOPMConnectionCreate
extern IOReturn IOPMConnectionCreate(CFStringRef, uint32_t, PowerConnection *) __attribute__((weak_import));
extern IOReturn IOPMConnectionSetNotification(PowerConnection, void *, PowerCallback) __attribute__((weak_import));
extern void IOPMConnectionSetDispatchQueue(PowerConnection, dispatch_queue_t) __attribute__((weak_import));
extern IOReturn IOPMConnectionAcknowledgeEvent(PowerConnection, uint32_t) __attribute__((weak_import));
extern IOReturn IOPMConnectionRelease(PowerConnection) __attribute__((weak_import));
#endif

static void connection_warning(const char *where) {
  static int logged;
  if (!logged) logf_("IOPMConnection %s failed: relying on legacy sleep notifications and clocks", where);
  logged = 1;
}

static void connection_failure(const char *where) {
  connection_failed = 1;
  connection_warning(where);
}

static double take_sleep_gap(void) {
  SleepClock now = sleep_clock();
  double slept = sleep_gap(last_clock, now);
  last_clock = now;
  return slept;
}

// Every sleep, even one too short for the old 30 s reading-gap rule. Called by the cycle
// and before a wake or another sleep can hide a gap.
static int check_sleep(void) {
  double slept = take_sleep_gap();
  if (!slept) return 0;
  if (!asleep) {
    // Drop stale targets, but keep a safety maximum until a fresh reading clears it.
    // Releasing here could cost seconds waiting for Ftst to unlock again.
    int bad = !needs_max(&ctl) && release_all();
    logf_("an unannounced sleep of %.0f s: restarting fan control%s", slept, bad ? " (handback failed)" : "");
  } else {
    char text[40];
    logf_("woke after %.0f s of sleep: Power Nap rules until the full wake (System Capabilities %s)", slept,
          caps_text(text, sizeof text, system_caps()));
  }
  lid_sleep_went(slept);
  resumed(asleep, 0);
  return 1;
}

// WillSleep and CPU loss may arrive in either order. One handback, one retry budget and
// one sleep event. A later loss of CPU cancels the 10 s check and starts its own timeout.
static int prepare_sleep(int losing_cpu) {
  // A new warning can beat the first cycle after a short sleep. Consume the old
  // gap first so it cannot make the loop take the fans *during* the next sleep.
  check_sleep();
  if (asleep && (!losing_cpu || cpu_off)) return -1;
  asleep_mono = last_clock.mono;
  cpu_off = losing_cpu;
  dark_checked = 0;
  if (asleep) return -1;
  asleep = 1; cur_by = BY_NONE;
  caps_watch_from = NULL;
  int ok = last_tries(!release_all());
  awake_release(0); awake = (Awake){0};
  return ok;
}

static void publish_sleep(int ok) {
  if (ok < 0) return;
  logf_(ok ? "the Mac is going to sleep: fans to Apple"
        : ftst_stuck && unheld ? "the Mac is going to sleep with Ftst at 1 and a fan NOT held at maximum: NOBODY drives it until wake"
        : ftst_stuck ? "the Mac is going to sleep: Ftst cannot be cleared, fans left in manual at maximum"
        : "the Mac is going to sleep: could NOT give all the fans back to Apple");
  event(EV_SLEEP, 0);
  write_status("asleep");
}

static void on_capabilities(void *ref, PowerConnection connection, uint32_t token, uint32_t caps) {
  (void)ref;
  pthread_mutex_lock(&smc_lock);
  target_dark = (caps & PM_CPU) && !(caps & PM_VIDEO);
  // A prior error disables the shortcut, never a handback if powerd is delivering again.
  int ok = (caps & PM_CPU) ? -1 : prepare_sleep(1);
  // No deferral or veto. powerd expects a reply for CPU loss; a zero token is a no-op in IOKit.
  if (IOPMConnectionAcknowledgeEvent(connection, token) != kIOReturnSuccess) connection_failure("acknowledgement");
  publish_sleep(ok);
  // Only a matching CPU-on notice ends this wait here. The clocks measure any sleep.
  if ((caps & PM_CPU) && asleep && cpu_off && !connection_failed) {
    double slept = take_sleep_gap();
    int video = caps & PM_VIDEO;
    logf_("CPU back after %.0f s: resuming (video %s)", slept, video ? "on" : "off");
    lid_sleep_went(slept);
    resumed(1, !slept);
    dark_wake = !video;
  }
  pthread_mutex_unlock(&smc_lock);
}

// One connection on the legacy port's serial queue, both for process lifetime. No run loop.
// SetDispatchQueue has no return value: require an actual dark notification before early resume.
static void watch_capabilities(dispatch_queue_t queue) {
  static PowerConnection connection;
  if (!IOPMConnectionCreate || !IOPMConnectionSetNotification || !IOPMConnectionSetDispatchQueue ||
      !IOPMConnectionAcknowledgeEvent || !IOPMConnectionRelease) {
    connection_failure("lookup");
    return;
  }
  if (IOPMConnectionCreate(CFSTR("fancurve"), PM_CPU | PM_VIDEO, &connection) != kIOReturnSuccess || !connection) {
    connection_failure("creation");
    return;
  }
  if (IOPMConnectionSetNotification(connection, NULL, on_capabilities) != kIOReturnSuccess) {
    IOPMConnectionRelease(connection);
    connection = NULL;
    connection_failure("registration");
    return;
  }
  IOPMConnectionSetDispatchQueue(connection, queue);
}

static void on_power(void *ref, io_service_t svc, uint32_t msg, void *arg) {
  (void)ref; (void)svc;
  if (msg == kIOMessageCanSystemSleep) {
    // Idle sleep is the one macOS lets us refuse: not with Ftst stuck and a fan nobody drives. The cycle keeps retrying.
    // macOS asks again and again while the Mac is idle: one line, then one an hour with the count, and one at the end.
    static Repeat refusals;
    pthread_mutex_lock(&smc_lock);
    int veto = ftst_stuck && unheld;
    char more[48];
    double minutes;
    if (veto && repeat_hit(&refusals, mono(), 3600)) {
      repeat_more(&refusals, mono(), more, sizeof more);
      logf_("idle sleep refused: Ftst cannot be cleared and a fan is NOT held at maximum%s", more);
    }
    int refused = veto ? 0 : repeat_end(&refusals, mono(), &minutes);
    if (refused) logf_("idle sleep allowed again; requests refused: %d in %.0f min", refused, minutes);
    pthread_mutex_unlock(&smc_lock);
    if (veto) IOCancelPowerChange(pm_root, (intptr_t)arg);
    else IOAllowPowerChange(pm_root, (intptr_t)arg);
  } else if (msg == kIOMessageSystemWillSleep) {
    pthread_mutex_lock(&smc_lock);
    int ok = prepare_sleep(0);
    IOAllowPowerChange(pm_root, (intptr_t)arg);  // fans first, then acknowledge before file work
    publish_sleep(ok);
    pthread_mutex_unlock(&smc_lock);
  } else if (msg == kIOMessageSystemHasPoweredOn) {
    pthread_mutex_lock(&smc_lock);
    char text[40];
    int caps = system_caps();
    if (!asleep) check_sleep();
    logf_(asleep ? "full wake: System Capabilities %s at the notification"
                 : "full wake (control had already resumed): System Capabilities %s at the notification",
          caps_text(text, sizeof text, caps));
    caps_watch("full-wake notification", caps);
    if (asleep) {
      double slept = take_sleep_gap();
      lid_sleep_went(slept);
      resumed(1, 0);
    }
    if (dark_wake) power_skip_until = ceil(wall() / POWER_MINUTE) * POWER_MINUTE;
    target_dark = dark_wake = 0;
    pthread_mutex_unlock(&smc_lock);
  }
}

// Sample the aggregate only once per WillSleep, after the observed 5 s darkwakelinger
// plus margin. The assertion or charger may have gone away since the lid closed.
static int sleep_prevented(void) {
  CFDictionaryRef status = NULL;
  int level = 0;
  if (IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess && status) {
    CFTypeRef value = CFDictionaryGetValue(status, kIOPMAssertionTypePreventSystemSleep);
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
      CFNumberGetValue(value, kCFNumberIntType, &level);
  }
  if (status) CFRelease(status);
  return level > 0;
}

static void sleep_poll(void) {
  if (check_sleep() || !asleep) return;
  double elapsed = last_clock.mono - asleep_mono;
  int action = sleep_wait(elapsed, !dark_checked && !cpu_off && !connection_failed);
  if (action == RESUME_TIMEOUT) {
    char text[40];
    logf_("the announced sleep did not arrive: Power Nap rules until the full wake (System Capabilities %s)",
          caps_text(text, sizeof text, system_caps()));
    lid_sleep_went(0);
    resumed(1, 1);
  } else if (action == CHECK_DARK) {
    dark_checked = 1;
    // powerd may be waiting for our acknowledgement. Let the callbacks run during
    // the synchronous query, then check the charger again in case it was unplugged.
    pthread_mutex_unlock(&smc_lock);
    int confirmed = power_source() == 0 && sleep_prevented() && dark_on_ac(power_source(), system_caps());
    pthread_mutex_lock(&smc_lock);
    // Only this loop sets dark_checked. A new wait clears it, even if a full wake
    // and another WillSleep both arrived while the lock was free.
    if (check_sleep() || !asleep || !dark_checked || cpu_off || connection_failed || !confirmed) return;
    if (!target_dark) {
      connection_warning("DarkWake delivery");  // skip this wait only, try again next time
      return;
    }
    logf_("PreventSystemSleep on AC: resuming in DarkWake after %.0f s (System Capabilities 9)", last_clock.mono - asleep_mono);
    resumed(1, 1);
  }
}

// --- Cycle ----------------------------------------------------------------------------------------------------
// With smc_lock. The active profile is the one of the current source: it changes with a command or by plugging and
// unplugging the charger. The "profile" command calls it too, so the event comes out in command order and not after the
// ones that arrived before the next cycle.
// moved: the power source has just changed. That gets its own line with the profile it brings, also when it is the
// same one: on 7 Dec 2026 the log said "(charger)" at 10:30 and "(battery)" at 11:21 with nothing in between.
static void follow_profile(int moved) {
  int prof = settings.profile[cur_battery];
  const char *source = cur_battery ? "battery" : "charger", *from = cur_battery ? "charger" : "battery";
  if (moved && prof == cur_profile) logf_("power source: %s -> %s, profile %s as before", from, source, PROFILE_ID[prof]);
  if (prof == cur_profile) return;
  if (moved) logf_("power source: %s -> %s, profile %s (was %s)", from, source, PROFILE_ID[prof], PROFILE_ID[cur_profile]);
  else logf_("profile %s (%s)", PROFILE_ID[prof], source);
  if (cur_profile >= 0) event(EV_PROFILE, prof);
  // The level the curve has the fans at, when it is the curve that drives them: a new profile that asks for less
  // brings them down from there, on each fan's limits. Not in DarkWake for the Apple profile: the moderate curve runs
  // it there.
  int at = cur_act == ACT_CURVE && holding() && cur_curve ? cur_level : 0;
  use_curve(&ctl, tracking_curve(prof), cur_curve, at, fan_limits, !profile_curve(prof) && !dark_wake);
  cur_profile = prof;
}

static int last_key = -1, dead, was_warming = 1;
static double last_log, last_scan, last_cycle, last_fans;

// One line when the process behind the heat is named or changes, and when it stops or resumes work: the cycle line
// says only that there is one. left: the curve has nobody to name now (fans with Apple, DarkWake, restart), which
// the lines around say. The name is the one of procs-1m.ring (proc_label): printable ASCII, 31 characters at most,
// after a fixed start, so whoever names a process cannot write a line of this log. These lines stay on the Mac: the
// app's problem report must not carry them (PROTOCOL.md, "The responsible process").
static void resp_said(const Resp *r, int left) {
  static int said;  // 0 nobody, 1 at work, 2 done, 3 exited (done first or not: its exit has a line either way)
  static char who[PROCS_NAME];
  int state = r->state == RESP_NONE ? 0 : r->state == RESP_BUSY ? 1 : r->state == RESP_IDLE ? 2 : 3;
  char label[PROCS_NAME] = "";
  if (state) proc_label(label, r->name, r->hint);
  if (state == said && (!state || !strcmp(label, who))) return;
  if (state == 1) logf_("behind the heat: %s, pid %d, %.0f %% CPU: the fans hold while it is at work", label, r->pid, r->cpu);
  else if (state == 3) logf_("behind the heat: %s has exited: the fans no longer wait for it", label);
  else if (state) logf_("behind the heat: %s, pid %d, is done (%.0f %% CPU): the fans no longer wait for it", label, r->pid, r->cpu);
  else if (!left) logf_(said == 1 ? "behind the heat: nobody to name any more: %s was a short burst"
                                  : "behind the heat: nobody to name any more: %s is done and nothing else is busy enough", who);
  said = state; memcpy(who, label, sizeof who);
}

// The first step that did not come: the average asked to leave Apple's control on one reading and not on the next
// (FIRST_READS). One line, then at most one every 10 minutes with the count: an average that sits on the threshold
// crosses it again and again. curve: the curve is what would have started the fans (not manual, a call, the Apple profile).
static void first_step_said(float t, int curve, double now) {
  static Repeat spikes;
  static int asked;
  static float asked_t, asked_avg;
  static char asked_key[5];
  if (ctl.rising == 1 && !asked) { asked = 1; asked_t = t; asked_avg = ctl.avg; memcpy(asked_key, which, sizeof asked_key); }
  if (ctl.rising == 1 || !asked) return;  // also while a failed reading leaves the question open
  asked = 0;
  if (ctl.level != 0 || warming(&ctl) || !curve || !repeat_hit(&spikes, now, 600)) return;
  char more[48];
  repeat_more(&spikes, now, more, sizeof more);
  logf_("a reading of %.1f °C (%s) took the average to %.1f °C, the next one back to %.1f °C (first threshold %.0f °C): "
        "fans not started%s", asked_t, asked_key, asked_avg, ctl.avg, ctl.c->thresh[0], more);
}

// One cycle: reads, decides, drives the fans, writes history, state and log. -1 if the SMC connection cannot be reopened.
static int cycle(void) {
  double now = mono();
  if ((ntkeys == 0 || !scan_complete) && now - last_scan >= (ntkeys ? 60 : 10)) {
    int before = ntkeys;
    collect_tkeys(); last_scan = now;
    if (ntkeys != before) logf_("chip sensors: %d%s", ntkeys, scan_complete ? "" : " (scan still incomplete)");
  }
  // Every minute it counts the fans again: if the SMC was not ready at startup it finds them here, also when it had
  // found only some. The count only grows: a fan we may be holding is not dropped because FNum once read lower.
  if (now - last_fans >= 60) {
    last_fans = now;
    int n = fan_count();
    if (n > nfans) {
      logf_("fans found: %d", n);
      if (nfans <= 2 && n > 2) { ring_open(&ring_f5); ring_open(&ring_f1); }
      nfans = n;
    }
    limits_check(1);  // and their limits: the levels of a fan found late, or limits that could not be read before
  }
  static int was_battery = -1;
  int source = power_source();
  cur_battery = source > 0;
  if (quiet_expired(&quiet, now)) {
    logf_("quiet ended: nobody renewed it, everything goes back as it was");
    call_ended();
    event(EV_QUIET_OFF, 1); energy_due = 1;
  }
  // Source changed during quiet: automatic moves to the new one, and the one left behind resumes its mode.
  int moved = was_battery >= 0 && cur_battery != was_battery;
  if (quiet.active && moved) energy_due = 1;
  was_battery = cur_battery;
  follow_profile(moved);
  int polled = lid_poll(now);
  int prof = cur_profile;
  // The way down to Apple ends early, and the Apple profile is then what it always was, when the curve no longer
  // drives the fans (manual, maximum, a call) or none is ours (sleep, macOS took them or spins them faster: they
  // are with Apple already), and in DarkWake, where the Apple profile runs the moderate curve.
  if (ctl.land && (dark_wake || cur_act != ACT_CURVE || !holding())) ctl.land = 0;
  float t = max_temp(which);
  // Restart the records on long gaps without sleep too (for example a stalled SMC).
  if (now - last_cycle > GAP) { temp_acc_reset(&acc_5s, now); temp_acc_reset(&acc_1m, now); }
  last_cycle = now;
  // The processes before the step: when the one behind the heat is done, the fans start coming down in this cycle.
  int sampled = procs_sample();
  if (sampled) resp_sample(&resp, procs, nprocs);
  ctl.mode = resp_mode(&resp, dark_wake); ctl.dark = dark_wake;
  step(&ctl, t, now);
  int lid_action = lid_evaluate(now, polled, source, t), guard_action = GUARD_NONE;
  if (lid_observed == LID_CLOSED || lid_guard.state.acted ||
      (polled && (lid_guard.state.held || lid_guard.state.closed_since)))
    guard_action = lid_guard_evaluate(now, polled, source, t);
  if (lid_low || lid_guard.low_sources) {
    int avg_ok = t >= 0 && !warming(&ctl), restore_batt = lid_restore_battery(now);
    if (lid_low && lid_restore_due(lid_now, avg_ok, ctl.avg, restore_batt, batt_now_c)) { lid_low = 0; energy_due = 1; }
    if (lid_guard.low_sources && lid_temperatures_normal(avg_ok, ctl.avg, restore_batt, batt_now_c) &&
        (lid_observed == LID_OPEN || (lid_observed == LID_CLOSED && lid_guard_external(uptime(), console_uid, 0))))
      lid_guard_restore();
  }
  int closed_cooling = lid_state.regime || lid_guard.state.acted;
  int suspend = dark_wake || closed_cooling;
  prof = lid_profile(prof, closed_cooling);
  if (ctl.c != tracking_curve(prof)) {
    int at = cur_act == ACT_CURVE && cur_curve && holding() ? cur_level : 0;
    use_curve(&ctl, tracking_curve(prof), cur_curve, at, fan_limits, !profile_curve(prof) && !suspend);
  }
  const Curve *c = nfans ? running_curve(prof, dark_wake, ctl.land) : NULL;  // without fans no curve is in charge
  // The curve went up: whoever uses the most CPU now is responsible. And while the fans are up with nobody named,
  // every sampling looks again: a build can start with the fans already there.
  int look = ctl.climbed || (sampled && resp.state == RESP_NONE);
  ctl.climbed = 0;
  int left = dark_wake || ctl.level == 0 || warming(&ctl) || !procs || procs_dt <= 0;
  if (left) resp.state = RESP_NONE;
  else if (look) resp_pick(&resp, procs, nprocs);
  resp_said(&resp, left);
  int ended = EV_NONE, act = decide(&manual, &ctl, c != NULL, suspend, quiet_for_rules(&quiet), now, &ended);
  int floor_percent = closed_cooling && manual.active ? manual.percent : -1;
  if (act == ACT_APPLE && floor_percent >= 0) act = ACT_MANUAL;
  act = lid_act(act, lid_hold_max(&lid_state, lid_now) || lid_guard.state.acted >= GUARD_SLEEP);
  if (!nfans) act = ACT_APPLE;  // nothing to put at maximum
  int hush = quiet_rules(quiet.active, suspend, act, c != NULL, manual.active);
  // Quiet's Low Power step, on the source the call holds, when it changes the call's mode there (quiet_low_due).
  if (quiet_low_due(&quiet, suspend, t, !warming(&ctl), ctl.avg) && !energy_yield[cur_battery] && energy_top[cur_battery] >= 0 &&
      !call_mode(&settings, cur_battery, energy_cur[cur_battery], 0)) {
    quiet.low = 1; quiet.low_wall = wall(); energy_due = 1;
    if (t >= QUIET_LOW_READ) logf_("quiet: reading %.1f °C (%s, %.0f °C or more): Low Power until quiet ends", t, which, QUIET_LOW_READ);
    else logf_("quiet: average %.1f °C (%.0f °C or more): Low Power until quiet ends", ctl.avg, QUIET_LOW_AVG);
  }
  first_step_said(t, c && act == ACT_APPLE && !hush, now);
  int maxc = act == ACT_MAX && ctl.emergency;
  if (ended == EV_MANUAL_OFF) { logf_("manual ended: time ran out"); event(EV_MANUAL_OFF, 0); }
  if (maxc && !was_maxc) event(EV_MAX_ON, 0);
  if (!maxc && was_maxc) event(EV_MAX_OFF, 0);
  // Last: it is the event the app notifies, and the state file keeps only the last one.
  if (ended == EV_MANUAL_OFF_MAX) { logf_("manual off: chip at %.0f °C, fans at maximum", t); event(EV_MANUAL_OFF_MAX, 0); }
  was_maxc = maxc;

  float value = act == ACT_MANUAL ? (float)manual.percent : act == ACT_CURVE ? c->rpm[ctl.level] : act == ACT_MAX ? -1 : 0;
  float target0 = 0;
  int changed = 0, all_bad = t < 0, by_apple = 0, refused = 0;
  // Ftst is read once: the whole cycle decides on the same value. unl: it is not proven 0 (1, or the read failed), so
  // macOS may have let go of the fans. Then they are given back all together, with Ftst to 0 right after
  // (release_all); if Ftst cannot be cleared they stay in manual at maximum, in error, and it retries every cycle.
  // While that lasts (ftst_stuck) nothing else moves the fans: not the curve, not manual, not a restart. And with
  // the maximum needed, Ftst is not even retried: cleared, the fans would go to Apple only to be taken again.
  int ftst = DRIVES && nfans ? fan_ftst() : FTST_ABSENT, unl = ftst != 0 && ftst != FTST_ABSENT;
  // (10 Dec 2026) With Ftst fancurve drives all the fans or none: at 1 macOS drives none, and a fan that never had
  // plausible limits cannot be put in manual. So while there is one (unfit) no fan is taken, not even at max cooling
  // or with failed sensors: no unlock, no write, macOS keeps them all and handles a hot Mac itself; the fans show as
  // errors, that one with no_limits. Before, every cycle that took the fans unlocked, found that fan driven by nobody
  // and gave everything back, and at maximum did it again in the next cycle ("m4-limits"). Without Ftst only that fan
  // stays with Apple (apply), and the others are driven; with no fan that ever had plausible limits none is driven,
  // Ftst or not (none_fit, for "fans_by").
  int missing = nfans ? limits_missing() : 0, unfit = ftst != FTST_ABSENT ? missing : 0;
  int none_fit = nfans > 0 && nfans <= FAN_MAX_COUNT && missing == (1 << nfans) - 1;
  holdback_said(unfit);
  // macOS does not give up the fans (take_step): until take.until they stay its own and show as errors. At maximum not: the
  // pause does not apply, not even one already taken.
  if (act == ACT_MAX) take.until = 0;
  int yielded = act != ACT_APPLE && (now < take.until || unfit);
  int giving = nfans && (ftst_stuck || ((yielded || act == ACT_APPLE) && unl)), was_stuck = ftst_stuck;
  int gave = 0;
  if (giving && ftst_stuck && act == ACT_MAX) { stuck_hold(); gave = -1; }
  else if (giving) gave = release_all();
  if (giving && !gave && !was_stuck) logf_("fans to Apple: unlock removed (Ftst to 0)");
  fan_lost = 0;
  int low = 0, manual_first = 0;
  static Repeat low_said;
  for (int f = 0; f < nfans; f++) {
    float asked = 0;
    fan_apple[f] = 0;
    // A fan of ours that does not turn (fst, stall_step) gets its maximum from apply until it turns: in doubt, louder.
    // It stays in manual: nothing is handed back or switched for it, so it is never left to nobody, Ftst or not. When
    // the fans go to Apple (yielded, giving, ACT_APPLE) its run ends instead (stall_after, give_back).
    fst[f].want = 0; fst[f].ours = 0;
    int manual_won = 0;
    int r = !DRIVES ? 0 : giving ? (gave ? -1 : 1) : apply(f, yielded ? ACT_APPLE : act, value, c, ctl.level,
                                                          floor_percent, unl, &fan_apple[f], &asked, &manual_won, &fst[f]);
    // Refused (-2): wait for macOS to let go. With Ftst not proven 0 a fan in error also starts the wait.
    if (!giving && (r == -2 || (r < 0 && unl))) refused = 1;
    // With Ftst not proven 0 every fan has to be driven by somebody: by us, in manual with the target (or at least
    // the maximum, which fan_manual_unlocked writes when the target does not go through), or still by macOS, which
    // refuses manual while it holds the fan (raw mode 3). Any other fan nobody drives: refused with a mode that is
    // not 3, a mode or a target that cannot be read or is not a number, a target that is not ours. At the end of the
    // cycle everything is given back at once (give_back), without waiting for the end of the unlock.
    if (!giving && unl && r < 0 && !(r == -2 ? fan_mode_raw(f) == 3 : fan_holds(f, fst[f].want))) low = 1;
    by_apple |= fan_apple[f];
    // A refused one is in error at once if there is no Ftst to try, otherwise after the time of a normal unlock;
    // and it stays so until it is really driven.
    int late = take.waiting && now - take.since >= UNLOCK_GRACE;
    int err = r == -1 || yielded || (r == -2 && (ftst == FTST_ABSENT || last_err[f] || late));
    if (err && !last_err[f] && !unfit) logf_("fan %d: write failed, now %s", f, mode_name(f));  // unfit: holdback_said
    if (!err && last_err[f]) logf_("fan %d: no longer in error, now %s", f, mode_name(f));
    last_err[f] = err;
    changed |= r > 0;
    if (!err) all_bad = 0;
    if (!err && f == 0) {
      target0 = asked;  // what fan 0 is asked for: not the maximum it gets while it does not turn
      manual_first = manual_won;
    }
  }
  // One minute (12 cycles at 5 s: with failed readings the loop does not run at 1 s) without managing to read or write:
  // if the SMC does not even give the number of fans the connection may be dead. It reopens it; if it cannot be
  // reopened it exits with an error and launchd restarts it.
  // It can come back every few cycles while macOS and the unlock take turns: the first, then one an hour with the count.
  if (low && repeat_hit(&low_said, now, 3600)) {
    char more[48];
    repeat_more(&low_said, now, more, sizeof more);
    logf_("with Ftst at 1 a fan does not take the target, or its mode cannot be read or set: giving all of them back to Apple (Ftst to 0) and retrying%s", more);
  }
  if (low) give_back();
  if (DRIVES && nfans && !yielded) take_after(act, refused, ftst, now);
  // After take_after, which may have just given the fans back for the 10 minutes: from this status on they are macOS's.
  // Never at maximum (take.until 0 there), never with the Apple profile, level 0 or quiet (ACT_APPLE: not asked).
  // limits: with Ftst a fan without plausible limits keeps every fan with Apple; without Ftst only when no fan has
  // any (none_fit): otherwise fancurve drives the others, and that fan's own no_limits says it stays with Apple.
  cur_by = !nfans || act == ACT_APPLE ? BY_NONE : unfit || none_fit ? BY_LIMITS : now < take.until ? BY_MACOS : BY_NONE;
  if (!all_bad) dead = 0;
  else if (++dead >= 12 && fan_count() >= 0) dead = 0;  // the SMC answers: it is not the connection
  else if (dead >= 12) {
    logf_("the SMC has not answered for a minute: reopening the connection");
    IOServiceClose(smc_conn);
    if (smc_open()) { logf_("AppleSMC cannot be reopened: exiting, launchd restarts me"); return -1; }
    dead = 0;
  }
  if (manual_first) act = ACT_MANUAL;
  cur_act = act; cur_t = t;
  // in manual: the rpm of fan 0; on the curve its rpm (the reference fan's); and the curve's level, which a change of
  // profile starts from (use_curve)
  cur_target = act == ACT_MANUAL ? target0 : value;
  cur_curve = act == ACT_CURVE ? c : NULL; cur_level = act == ACT_CURVE ? ctl.level : 0;

  // Not in DarkWake (see above), nor with the setting off; on battery only above AWAKE_BATTERY percent. The charge is
  // read only when it decides something, once a minute, and at once when the charger is unplugged.
  static int charge = -1; static double charge_at;
  // A source that cannot be read may be the battery: the charge decides there too.
  int ask_charge = source != 0 && settings.keep_awake && !dark_wake;
  if (!ask_charge) charge_at = 0;
  else if (charge_at == 0 || now - charge_at >= 60) { charge = battery_percent(); charge_at = now; }
  int allowed = awake_allowed(settings.keep_awake, dark_wake, source != 0, charge) &&
                !lid_heat_released(&lid_state, lid_now, lid_external());
  if (ask_charge && !allowed && !battery_low) {
    if (charge < 0) logf_("battery charge not readable: not keeping the Mac awake on battery");
    else logf_("battery at %d %%: not keeping the Mac awake on battery", charge);
  }
  battery_low = ask_charge && !allowed;
  allowed = allowed && lid_guard.state.acted < GUARD_SLEEP;
  if (awake_step(&awake, allowed, !warming(&ctl), ctl.avg, now)) awake_take(ctl.avg);
  else awake_release(allowed);

  // The maximum has been applied before requesting sleep. WillSleep and CPU-off use the normal Ftst handback.
  lid_apply(now, lid_action, guard_action);

  // History: one sample per cycle; until the average is ready, the one of the restart readings applies.
  float ac[FAN_MAX_COUNT];
  for (int f = 0; f < FAN_MAX_COUNT; f++) if (f >= nfans || fan_value(f, "Ac", &ac[f]) || !rpm_plausible(ac[f])) ac[f] = -1;
  lid_fans_max = act == ACT_MAX;
  if (!lid_fans_max && lid_state.regime && nfans > 0) {
    lid_fans_max = 1;
    for (int f = 0; f < nfans; f++)
      if (!fan_limits_plausible(fan_limits[f][0], fan_limits[f][1]) || ac[f] < 0.95f * fan_limits[f][1]) lid_fans_max = 0;
  }
  // Fans of ours that do not turn, on the rpm just read (stall_after): a line when it starts and one when it ends, the
  // state says so, and from the next cycle the fan gets its maximum (apply).
  for (int f = 0; f < nfans; f++) stall_after(f, fst[f].ours, ac[f], now);
  // the target is fan 0's, as in the state: on the curve the level on its limits (level_rpm)
  TempRec x = {.avg = !warming(&ctl) ? ctl.avg : ctl.warm ? ctl.wsum / (float)ctl.warm : -1, .rmin = t, .rmax = t,
               .target = act == ACT_CURVE ? level_rpm(c, ctl.level, fan_limits[0][0], fan_limits[0][1]) : cur_target, .level = (uint8_t)(act == ACT_MAX ? LEVEL_MAX : c && !hush ? ctl.level : 0),
               .profile = (uint8_t)prof,
               .flags = (uint8_t)(((closed_cooling ? act == ACT_MANUAL : manual.active && !suspend && !quiet.active) ? 1 : 0) | (maxc ? 2 : 0) | (awake_held ? 4 : 0) | (t < 0 ? 8 : 0) |
                                  (dark_wake ? TEMP_DARK : 0))};
  x.level_max = x.level;
  memcpy(x.rpm, ac, sizeof ac);
  TempRec out; uint8_t raw[TEMP_REC > FANS_REC ? TEMP_REC : FANS_REC];
  temp_acc_add(&acc_5s, &x); temp_acc_add(&acc_1m, &x);
  if (temp_acc_close(&acc_5s, now, 5, wall(), &out)) {
    temp_pack(raw, &out); ring_append(&ring_5s, raw);
    if (nfans > 2) { fans_pack(raw, &out); ring_append(&ring_f5, raw); }
  }
  if (temp_acc_close(&acc_1m, now, 60, wall(), &out)) {
    temp_pack(raw, &out); ring_append(&ring_1m, raw);
    if (nfans > 2) { fans_pack(raw, &out); ring_append(&ring_f1, raw); }
  }

  int warmed = was_warming && !warming(&ctl);
  // Who the fans wait for on the way down. Its changes have their own line (resp_said); the one that has none is the
  // chip that cooled under a process still at work, and that one makes a line here.
  int down = act == ACT_CURVE ? down_mode(&ctl) : DOWN_SLOW;
  int landing = act == ACT_CURVE && ctl.land;
  int key = (down == DOWN_COOL) * 1000000 + dark_wake * 100000 + hush * 50000 + landing * 20000 + act * 1000 + (act == ACT_CURVE ? ctl.level : act == ACT_MANUAL ? manual.percent : 0);
  was_warming = warming(&ctl);
  if (key != last_key || changed || warmed || now - last_log >= 300) {  // on every change and in any case every 5 minutes
    char avg[32], reading[40], desc[96];
    if (warming(&ctl)) snprintf(avg, sizeof avg, "average pending");
    else snprintf(avg, sizeof avg, "average %.1f °C", ctl.avg);
    if (t < 0) snprintf(reading, sizeof reading, "sensors unreadable");
    else snprintf(reading, sizeof reading, "reading %.1f °C (%s)", t, which);
    describe(desc, sizeof desc, act, &ctl, prof, dark_wake, manual.percent);
    char rpm[8 * FAN_MAX_COUNT];
    rpm_text(rpm, sizeof rpm, ac, nfans);
    logf_("%s, %s -> %s, rpm %s%s%s%s%s%s%s%s", avg, reading, desc, rpm,
          by_apple ? " (Apple keeps them higher: they stay with Apple)" : "", changed ? " (written)" : "",
          unfit ? " (a fan has no plausible limits: with Ftst they all stay with Apple)"
          : yielded ? " (macOS does not give them up: they stay with Apple)" : take.waiting ? " (waiting for macOS to give them up)" : "",
          !dark_wake ? "" : manual.active ? " (Power Nap: manual suspended)" : c && !profile_curve(prof) ? " (Power Nap: moderate curve)" : "",
          !hush ? "" : manual.active ? " (quiet: manual suspended)" : " (quiet: curve suspended)",
          landing ? " (profile apple: coming down one level at a time before the fans go back to Apple)" : "",
          down == DOWN_HOLD ? " (the process behind the heat is still at work: holding)"
          : down == DOWN_FAST && ctl.low_since > 0 ? " (the process behind the heat is done: coming down)"
          : down == DOWN_COOL ? " (the process behind the heat is still at work, but the chip is cool: coming down)" : "");
    last_key = key; last_log = now;
  }
  write_status("running");
  return 0;
}

// --- Command socket ----------------------------------------------------------------------------------------------
// Anyone on the Mac can connect (the app needs it, and it does not run as root): so every connection has 2 s to
// send what it must, the slots are few and fixed, nothing in here waits for a client. Everything goes through poll() in
// the main loop, which thus stays the only one driving the fans.
//
// Who may change something: root, or Fan Monitor. Anyone may read ("procs").
// - Root is who was root when it connected: the kernel keeps those credentials with the socket (getpeereid).
// - Fan Monitor is a process whose code signature satisfies a requirement (peer_signed). The kernel does not keep
//   which process connected: LOCAL_PEERTOKEN names whoever holds, when asked, the pid that last used the other end.
//   A stranger could write its command and then exec Fan Monitor in the same pid. So the client is sent a nonce and
//   must send it back, and the token must be the same before the nonce leaves and after it returns: whoever answered
//   was already that program when the command was read. And nothing may follow the answer: a write by another
//   holder of the same socket also changes who "used it last".
// - The signature is checked on another thread (peer_work): it reads the client's program from disk, and a program
//   on a volume that does not answer must not stop the fans. The client waits at most 2 s for it.
enum { NCLIENTS = 8 };
// What a client is awaited for: its line, its answer to the challenge, the check of its signature, reading the reply.
enum { CL_REQUEST, CL_CHALLENGED, CL_CHECKING, CL_REPLY };
typedef struct {
  int fd, stage; size_t nin, nout, sent; char in[REQ_MAX], *out; double deadline;
  Command cmd; audit_token_t tok; char nonce[NONCE_LEN + 1];  // from CL_CHALLENGED: what it asked, who it was, what it must send back
} Client;
static Client clients[NCLIENTS];
static int listen_fd = -1;

#ifndef PEER_SIGNED
#include <Security/Security.h>
__asm__(".linker_option \"-framework\", \"Security\"");
// Fan Monitor as it is released: its identifier, signed with a Developer ID certificate of the team that publishes it.
// Never "the same certificates as mine": two ad-hoc programs both have none, and would match each other.
#define PEER_APP \
  "identifier \"dev.neednerd.fanmonitor\" and anchor apple generic and " \
  "certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and " \
  "certificate leaf[subject.OU] = \"V82MZ523W9\""
// Added to every requirement: none of the entitlements that let another process change the program while it runs.
static const char PEER_CLOSED[] = " and !entitlement[\"com.apple.security.get-task-allow\"]"
                                  " and !entitlement[\"com.apple.security.cs.disable-library-validation\"]"
                                  " and !entitlement[\"com.apple.security.cs.allow-dyld-environment-variables\"]";
static SecRequirementRef peer_req[2];  // Fan Monitor as released, and the one build that install.sh --trust-app named
static SecRequirementRef peer_requirement(const char *text) {
  char full[2560];
  SecRequirementRef req = NULL;
  if (snprintf(full, sizeof full, "(%s)%s", text, PEER_CLOSED) >= (int)sizeof full) return NULL;
  CFStringRef str = CFStringCreateWithCString(NULL, full, kCFStringEncodingUTF8);
  if (str && SecRequirementCreateWithString(str, kSecCSDefaultFlags, &req) != errSecSuccess) req = NULL;
  if (str) CFRelease(str);
  return req;
}
// A bundled daemon trusts the release identity. A source build trusts only the optional pin installed by root.
static void peer_load(void) {
#ifdef FANCURVE_BUNDLED
  if (!(peer_req[0] = peer_requirement(PEER_APP))) logf_("the requirement for Fan Monitor cannot be read: only root can send commands");
#else
  char text[2048]; struct stat st; ssize_t n = -1;
  int fd = open(SETTINGS_DIR "/client-requirement", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return;
  if (fstat(fd, &st) == 0 && requirement_file_ok(S_ISREG(st.st_mode), st.st_uid, st.st_mode, st.st_size, sizeof text))
    n = read(fd, text, sizeof text - 1);
  close(fd);
  if (n <= 0 || n != st.st_size) { logf_("%s/client-requirement ignored: it must be a file that only root can write", SETTINGS_DIR); return; }
  if (text[n - 1] == '\n') n--;
  if (!n || memchr(text, '\0', n) || memchr(text, '\n', n)) return;
  text[n] = 0;
  if ((peer_req[1] = peer_requirement(text))) logf_("commands enabled for the pinned client");
  else logf_("%s/client-requirement ignored: it is not a code requirement", SETTINGS_DIR);
#endif
}
// 1 if the process that the token names runs Fan Monitor's code, and nobody else can change it while it runs: one of
// the requirements holds, under the hardened runtime, with no debugger attached. It reads the program from disk: never
// on the loop's thread.
static int peer_signed(const audit_token_t *tok) {
  // The kernel's flags of the process: valid, hardened runtime (the same bit as in the signature), not debugged.
  const uint32_t want = kSecCodeStatusValid | kSecCodeSignatureRuntime, mask = want | kSecCodeStatusDebugged;
  int ok = 0; uint32_t status = 0;
  SecCodeRef code = NULL; CFDictionaryRef info = NULL; CFNumberRef number;
  CFDataRef data = CFDataCreate(NULL, (const UInt8 *)tok, sizeof *tok);
  const void *keys[] = {kSecGuestAttributeAudit}, *values[] = {data};
  CFDictionaryRef attrs = data ? CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) : NULL;
  if (attrs && SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &code) == errSecSuccess) {
    for (int i = 0; i < 2 && !ok; i++)
      ok = peer_req[i] && SecCodeCheckValidity(code, kSecCSDefaultFlags, peer_req[i]) == errSecSuccess;
    if (ok && (SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSDynamicInformation, &info) != errSecSuccess ||
               !(number = CFDictionaryGetValue(info, kSecCodeInfoStatus)) || !CFNumberGetValue(number, kCFNumberSInt32Type, &status) ||
               (status & mask) != want))
      ok = 0;
  }
  if (info) CFRelease(info);
  if (code) CFRelease(code);
  if (attrs) CFRelease(attrs);
  if (data) CFRelease(data);
  return ok;
}
#define PEER_SIGNED(t) peer_signed(t)
#define PEER_LOAD() peer_load()
#else
#define PEER_LOAD() (void)0  // the simulator and the fuzz harness answer in peer_signed's place
#endif

// The checks waiting for the worker, one per client slot (with peer_lock). The loop asks (job_ask), the worker
// answers and wakes the loop's poll through a pipe; a client that left meanwhile takes its question away (job_drop).
enum { JOB_FREE, JOB_QUEUED, JOB_RUNNING, JOB_YES, JOB_NO };
typedef struct { int state; unsigned seq; audit_token_t tok; } Job;
static Job jobs[NCLIENTS];
static unsigned job_seq;
static pthread_mutex_t peer_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t peer_cond = PTHREAD_COND_INITIALIZER;
static int peer_wake[2] = {-1, -1}, peer_up;
static PeerCache peer_known;  // the loop's thread only

static void job_ask(int i, const audit_token_t *tok) {
  pthread_mutex_lock(&peer_lock);
  jobs[i] = (Job){JOB_QUEUED, ++job_seq, *tok};
  pthread_cond_signal(&peer_cond);
  pthread_mutex_unlock(&peer_lock);
}
static void job_drop(int i) {
  pthread_mutex_lock(&peer_lock);
  jobs[i].state = JOB_FREE;
  pthread_mutex_unlock(&peer_lock);
}
// 1 or 0 once the worker has answered (the answer is taken), -1 until then.
static int job_answer(int i) {
  pthread_mutex_lock(&peer_lock);
  int state = jobs[i].state;
  if (state == JOB_YES || state == JOB_NO) jobs[i].state = JOB_FREE;
  pthread_mutex_unlock(&peer_lock);
  return state == JOB_YES ? 1 : state == JOB_NO ? 0 : -1;
}
// The oldest waiting check: 1 if it did one. With wait it sleeps until there is one. The worker's thread only.
static int peer_work(int wait) {
  int at = -1;
  pthread_mutex_lock(&peer_lock);
  for (;;) {
    for (int i = 0; i < NCLIENTS; i++)
      if (jobs[i].state == JOB_QUEUED && (at < 0 || (int)(jobs[i].seq - jobs[at].seq) < 0)) at = i;
    if (at >= 0 || !wait) break;
    pthread_cond_wait(&peer_cond, &peer_lock);
  }
  if (at < 0) { pthread_mutex_unlock(&peer_lock); return 0; }
  Job job = jobs[at];
  jobs[at].state = JOB_RUNNING;
  pthread_mutex_unlock(&peer_lock);
  int yes = PEER_SIGNED(&job.tok);
  pthread_mutex_lock(&peer_lock);
  if (jobs[at].state == JOB_RUNNING && jobs[at].seq == job.seq) jobs[at].state = yes ? JOB_YES : JOB_NO;  // else that client left
  pthread_mutex_unlock(&peer_lock);
  while (write(peer_wake[1], "", 1) < 0 && errno == EINTR) {}  // a full pipe is fine: the loop is about to wake anyway
  return 1;
}
static void *peer_worker(void *arg) { (void)arg; for (;;) peer_work(1); return NULL; }
// Without the pipe or the thread no signature can be checked: then only root's commands are accepted.
static void peer_start(void) {
  pthread_t th;
  PEER_LOAD();
  int ok = pipe(peer_wake) == 0;
  for (int i = 0; i < 2 && ok; i++) ok = !fcntl(peer_wake[i], F_SETFL, O_NONBLOCK) && !fcntl(peer_wake[i], F_SETFD, FD_CLOEXEC);
  peer_up = ok && pthread_create(&th, NULL, peer_worker, NULL) == 0;
  if (!peer_up) {
    for (int i = 0; i < 2; i++) {
      if (peer_wake[i] >= 0) close(peer_wake[i]);
      peer_wake[i] = -1;
    }
    logf_("the signature checks cannot start: only root can send commands");
  }
}
static int peer_token(int fd, audit_token_t *tok) {
  socklen_t len = sizeof *tok;
  return getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, tok, &len) || len != sizeof *tok ? -1 : 0;
}

static void socket_open(void) {
  static const char path[] = RUN_DIR "/fancurve.sock";
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  for (int i = 0; i < NCLIENTS; i++) clients[i].fd = -1;
  if (sizeof path > sizeof a.sun_path) return;
  memcpy(a.sun_path, path, sizeof path);
  unlink(path);  // the one from a previous copy: whoever got this far has the lock, no other is running
  listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
  mode_t mask = umask(0111);  // born open to everyone (0666): a chmod by name afterwards could land on something else
  int bad = listen_fd < 0 || bind(listen_fd, (struct sockaddr *)&a, sizeof a);
  umask(mask);
  if (bad || listen(listen_fd, 16) || fcntl(listen_fd, F_SETFL, O_NONBLOCK) || fcntl(listen_fd, F_SETFD, FD_CLOEXEC)) {
    logf_("socket %s cannot be opened (%s): the Fan Monitor app will not be able to send commands", path, strerror(errno));
    if (listen_fd >= 0) close(listen_fd);
    listen_fd = -1;
  }
}

static void client_close(Client *c) {
  if (c->stage == CL_CHECKING) job_drop((int)(c - clients));
  close(c->fd); free(c->out);
  memset(c, 0, sizeof *c);
  c->fd = -1;
}
// Sends what is left to send. A reply: closes when it is done, or if the client no longer wants it. A challenge: once
// it is out the client's answer is awaited.
static void client_flush(Client *c) {
  while (c->sent < c->nout) {
    ssize_t w = write(c->fd, c->out + c->sent, c->nout - c->sent);
    if (w > 0) c->sent += (size_t)w;
    else if (w < 0 && errno == EAGAIN) return;  // the client reads slowly: it resumes when poll says there is room
    else if (!(w < 0 && errno == EINTR)) break;
  }
  if (c->stage == CL_CHALLENGED && c->sent == c->nout) { free(c->out); c->out = NULL; c->nout = c->sent = 0; return; }
  client_close(c);
}
// text is allocated and passes to the client; from here it has another 2 s to read the reply.
static void client_reply(Client *c, char *text) {
  if (!text) { client_close(c); return; }
  if (c->stage == CL_CHECKING) job_drop((int)(c - clients));
  free(c->out);
  c->stage = CL_REPLY; c->out = text; c->nout = strlen(text); c->sent = 0; c->deadline = mono() + 2;
  client_flush(c);
}
static void client_say(Client *c, const char *a, const char *b) {
  char *text = NULL;
  if (asprintf(&text, "%s%s\n", a, b) < 0) text = NULL;
  client_reply(c, text);
}

// "energy-mode" asks for source i and the last completed read found a mode there that it can take: not on a source
// with no mode, nor High Power where there is only lowpowermode. Before the first read nothing is known: it waits.
static int energy_asks(const Command *c, int i) { return c->source == 2 || c->source == i; }
static int energy_takes(const Command *c, int i) {
  return energy_asks(c, i) && energy_top[i] >= 0 && (!energy_top[i] || c->mode <= energy_top[i]);
}

static const char *lid_command(const Command *c, int uid, int *kick) {
  int console = console_read();
  if (uid < 0 || console < 0 || (uid != 0 && uid != console)) return "permission denied";
  if (!lid_has) return "no lid";
  if (!nfans) return "no fans";
  if (c->kind == CMD_LID_TRIP) {
    int old = settings.lid_trip;
    settings.lid_trip = c->mode;
    if (old != c->mode && settings_save()) { settings.lid_trip = old; return "cannot save settings"; }
    return NULL;
  }
  if (c->source == LID_ENABLE) {
    if (sleep_disabled_read() != 0) return "sleep disabled";
    if (lid_state.level == LID_L3) return "lid latched";
  }
  if (c->source == LID_RENEW && !settings.lid_awake) return "lid off";
  if (c->source != LID_RENEW) {
    int old = settings.lid_awake;
    settings.lid_awake = c->source == LID_ENABLE;
    if (old != settings.lid_awake && settings_save()) { settings.lid_awake = old; return "cannot save settings"; }
  }
  double now = uptime();
  *kick = c->source != LID_RENEW || lid_lease.until <= now || lid_lease.uid != console || lid_lease.external != (c->on == 2) ||
          lid_lease.reported != (c->on != 0);
  lid_lease.until = c->seconds ? now + c->seconds : 0;
  lid_lease.uid = c->seconds ? console : -1;
  lid_lease.external = c->on == 2;
  lid_lease.reported = c->on != 0;
  return NULL;
}

static const char *lid_guard_command(const Command *c, int uid, int *kick) {
  int console = c->kind == CMD_LID_GUARD ? -1 : console_read();
  if (uid < 0 || (c->kind != CMD_LID_GUARD && uid != 0 && uid != console)) return "permission denied";
  if (!lid_has) return "no lid";
  if (c->kind == CMD_LID_GUARD) {
    int old = settings.lid_guard;
    settings.lid_guard = c->on;
    if (old != c->on && settings_save()) { settings.lid_guard = old; return "cannot save settings"; }
    if (old != c->on) logf_("lid guard: %s", c->on ? "enabled" : "disabled");
    if (!c->on) { lid_guard_idle(lid_observed); lid_guard_restore(); }
    *kick = old != c->on;
  } else if (c->kind == CMD_LID_GUARD_ANSWER) {
    if (!guard_asking(&lid_guard.state) || lid_guard.answer || !lid_guard_closed(console)) return "not asking";
    lid_guard.answer = c->mode;
    lid_guard.answer_uid = console;
  } else {
    double now = uptime();
    *kick = lid_observed == LID_CLOSED && (lid_guard.display_until <= now || lid_guard.display_uid != console ||
                                           lid_guard.display_external != c->on);
    lid_guard.display_until = now + c->seconds;
    lid_guard.display_uid = console;
    lid_guard.display_external = c->on;
  }
  return NULL;
}

// With smc_lock. The fans are moved by the cycle that starts right after. NULL, or the error to reply: a setting
// that cannot be saved is not changed in memory either, otherwise on restart the previous one would come back.
static const char *command(const Command *c) {
  switch (c->kind) {
  case CMD_PROFILE: {
    int old = settings.profile[c->source];
    if (old != c->profile) {
      settings.profile[c->source] = c->profile;
      if (settings_save()) { settings.profile[c->source] = old; return "cannot save settings"; }
      logf_("profile for %s: %s", c->source ? "the battery" : "the charger", PROFILE_ID[c->profile]);
    }
    if (manual_off(&manual)) { logf_("manual off: a profile was chosen"); event(EV_MANUAL_OFF, 0); }
    if (cur_profile >= 0) follow_profile(0);  // before the first cycle the source is not known yet: it takes care of that
    break;
  }
  case CMD_MANUAL:
    manual_on(&manual, c->percent, c->seconds, mono(), wall());
    if (c->seconds) logf_("manual at %d %% for %d s", c->percent, c->seconds);
    else logf_("manual at %d %% until you turn it off", c->percent);
    event(EV_MANUAL_ON, c->percent);
    break;
  case CMD_AUTO:
    if (manual_off(&manual)) { logf_("manual off"); event(EV_MANUAL_OFF, 0); }
    break;
  case CMD_KEEP_AWAKE:
    if (settings.keep_awake != c->on) {
      settings.keep_awake = c->on;
      if (settings_save()) { settings.keep_awake = !c->on; return "cannot save settings"; }
      logf_(c->on ? "keeping the Mac awake while hot: on" : "keeping the Mac awake while hot: off");
    }
    break;
  case CMD_ENERGY: {
    Settings old = settings;
    int any = 0, high = 0;
    for (int i = 0; i < 2; i++) {
      if (!energy_takes(c, i)) { high |= energy_asks(c, i) && energy_top[i] > 0; continue; }
      settings.user_powermode[i] = c->mode;
      settings.pending[i] = any = 1;
    }
    // Skipped like a source with no mode, refused when no requested source takes it. One that came in before the first
    // read stays in the settings and is planned as Automatic there (planned_mode).
    if (!any) return high ? "no high power" : "no powermode";
    if (settings_save()) { settings = old; return "cannot save settings"; }
    for (int i = 0; i < 2; i++) {
      if (!energy_takes(c, i)) continue;
      int call = quiet.active && !lid_state.regime && !lid_guard.state.acted && i == cur_battery && !energy_yield[i];
      // During quiet the choice is for after the call (a choice of Low Power also holds during it, call_mode). Only
      // advertise the call's mode as pending when the current reading or an outstanding write still needs reconciliation.
      energy_pending[i] = c->mode;
      if (call) {
        int want = call_mode(&settings, i, energy_cur[i], quiet.low);
        int needs_readback = energy_cur[i] != want || (pm.pid && pm.source == i) || verifying[i] >= 0;
        energy_pending[i] = needs_readback ? want : -1;
      }
    }
    write_status(asleep ? "asleep" : "running");
    logf_("power mode chosen for %s: powermode %d", c->source == 2 ? "both sources" : c->source ? "the battery" : "the charger", c->mode);
    energy_due = 1;
    break;
  }
  case CMD_PURGE_POWER:
    return power_purge() ? "could not remove power history" : NULL;
  case CMD_QUIET:
    // Renewals are sent by the app on its own, not by a person at the Mac: they do not remove DarkWake or the macOS pause.
    if (c->seconds) {
      if (quiet_on(&quiet, c->seconds, mono(), wall())) {
        energy_yield[0] = energy_yield[1] = 0;  // a new call owns its source again
        logf_("quiet for a call: fans to Apple and power mode no higher than Automatic, for %d s unless the app renews it", c->seconds);
        event(EV_QUIET_ON, 0); energy_due = 1;
      }
    } else if (quiet_off(&quiet)) {
      logf_("quiet ended: everything goes back as it was");
      call_ended();
      event(EV_QUIET_OFF, 0); energy_due = 1;
    }
    return NULL;
  case CMD_LID_AWAKE: case CMD_LID_TRIP: case CMD_LID_GUARD: case CMD_LID_GUARD_ANSWER: case CMD_LID_GUARD_DISPLAY:
    return "internal";  // needs peer credentials
#ifdef DEV_PROBES
  case CMD_DEV:
    return dev_command(c);
#endif
  }
  // An accepted command comes from the app, that is from someone at the Mac: if the full-wake notification had been
  // lost, manual does not stay suspended forever. And if macOS was not giving up the fans, it tries again now.
  if (dark_wake) {
    power_skip_until = ceil(wall() / POWER_MINUTE) * POWER_MINUTE;
    char text[40];
    logf_("Power Nap rules end: a command from the app (System Capabilities %s)", caps_text(text, sizeof text, system_caps()));
  }
  dark_wake = 0; take.until = 0;
  return NULL;
}

// A signed non-root writer must represent the same uid at connect and at the authenticated response.
static int client_uid(const Client *client) {
  uid_t uid; gid_t gid;
  if (getpeereid(client->fd, &uid, &gid) || (uid != 0 && uid != audit_token_to_euid(client->tok))) return -1;
  return (int)uid;
}

// The command of a client that may change things. 1 if it changed something.
static int client_run(Client *c) {
  pthread_mutex_lock(&smc_lock);
  int was_quiet = quiet.active, kick = 1;
  const char *err = command_refusal(&c->cmd, &ctl, nfans);
  if (!err && (c->cmd.kind == CMD_LID_AWAKE || c->cmd.kind == CMD_LID_TRIP)) {
    err = lid_command(&c->cmd, client_uid(c), &kick);
  } else if (!err && (c->cmd.kind == CMD_LID_GUARD || c->cmd.kind == CMD_LID_GUARD_ANSWER || c->cmd.kind == CMD_LID_GUARD_DISPLAY)) {
    err = lid_guard_command(&c->cmd, client_uid(c), &kick);
  } else if (!err) {
#ifdef DEV_PROBES
    if (c->cmd.kind == CMD_DEV) dev.uid = client_uid(c);
#endif
    err = command(&c->cmd);
  }
  int renewal = c->cmd.kind == CMD_QUIET && quiet.active == was_quiet;
  pthread_mutex_unlock(&smc_lock);
  if (err) { client_say(c, "error ", err); return 0; }
  client_say(c, "ok", c->cmd.kind == CMD_ENERGY ? " pending" : "");
  return kick && !renewal && c->cmd.kind != CMD_PURGE_POWER;
}

// The line has arrived. 1 if it changed something. Root's command runs at once. Anyone else's waits for the answer
// to a challenge, which leaves now, after noting who is there now; the 2 s the client had keep running.
static int client_request(Client *c, size_t len) {
  uid_t uid; gid_t gid; uint64_t random; char *text = NULL;
  const char *err = parse_command(c->in, len, &c->cmd);
  if (err) { client_say(c, "error ", err); return 0; }
  if (c->cmd.kind == CMD_PROCS) { client_reply(c, procs_reply()); return 0; }
  if (getpeereid(c->fd, &uid, &gid) == 0 && uid == 0) return client_run(c);
  if (!peer_up || peer_token(c->fd, &c->tok)) { client_say(c, "error ", "permission denied"); return 0; }
  arc4random_buf(&random, sizeof random);
  snprintf(c->nonce, sizeof c->nonce, "%016llx", (unsigned long long)random);
  if (asprintf(&text, "challenge %s\n", c->nonce) < 0) { client_close(c); return 0; }
  c->stage = CL_CHALLENGED; c->nin = 0; c->out = text; c->nout = strlen(text); c->sent = 0;
  client_flush(c);
  return 0;
}

// The answer to the challenge has arrived. It counts if it is the nonce, from the same process that was there
// before the nonce left (the whole token: an exec in between changes it), with nothing after it. Then the command
// runs if that process is already known as Fan Monitor; else the worker is asked, and the client has 2 s more.
// 1 if the command ran and changed something.
static int client_response(Client *c, size_t len) {
  audit_token_t tok; char more; ssize_t extra;
  int same = response_ok(c->in, len, c->nonce) && peer_token(c->fd, &tok) == 0 && !memcmp(&tok, &c->tok, sizeof tok);
  do extra = read(c->fd, &more, 1); while (extra < 0 && errno == EINTR);  // after the token was read, not before
  if (!same || !response_finished(extra, errno)) { client_say(c, "error ", "permission denied"); return 0; }
  if (peer_cached(&peer_known, (unsigned)audit_token_to_pid(tok), (unsigned)audit_token_to_pidversion(tok), mono())) return client_run(c);
  job_ask((int)(c - clients), &tok);
  c->stage = CL_CHECKING; c->deadline = mono() + 2;
  return 0;
}

static int client_read(Client *c) {
  size_t len = 0; const char *err = NULL;
  ssize_t r = read(c->fd, c->in + c->nin, sizeof c->in - c->nin);
  if (r < 0 && (errno == EAGAIN || errno == EINTR)) return 0;
  if (r < 0) { client_close(c); return 0; }
  if (r == 0) { client_say(c, "error ", "malformed"); return 0; }  // closed before the newline
  c->nin += (size_t)r;
  int k = request_scan(c->in, c->nin, &len, &err);
  if (k < 0) client_say(c, "error ", err);
  return k <= 0 ? 0 : c->stage == CL_CHALLENGED ? client_response(c, len) : client_request(c, len);
}

// Waits at most `wait` seconds (and never more than 1, to notice a signal) serving the socket. 1 if a command
// changed something: the cycle must run at once.
static int serve(double wait) {
  struct pollfd p[NCLIENTS + 2]; Client *who[NCLIENTS + 2];
  int n = 0, changed = 0, room = 0;
  double now = mono();
  for (int i = 0; i < NCLIENTS; i++) {
    Client *c = &clients[i];
    if (c->fd < 0) { room = 1; continue; }
    if (c->deadline - now < wait) wait = c->deadline - now;
    if (c->stage == CL_CHECKING) continue;  // nothing to read or write: its answer comes through the worker's pipe
    who[n] = c; p[n++] = (struct pollfd){c->fd, c->out ? POLLOUT : POLLIN, 0};
  }
  if (listen_fd >= 0 && room) { who[n] = NULL; p[n++] = (struct pollfd){listen_fd, POLLIN, 0}; }  // slots full: the others wait in the queue
  if (peer_up) { who[n] = NULL; p[n++] = (struct pollfd){peer_wake[0], POLLIN, 0}; }
  wait = wait > 1 ? 1 : wait < 0 ? 0 : wait;
  if (poll(p, (nfds_t)n, (int)(wait * 1000) + 1) < 0) return 0;
  now = mono();
  for (int i = 0; i < n; i++) {
    Client *c = who[i];
    if (c && mono() >= c->deadline) continue;  // expire it below, even when data is ready
    if (!c && p[i].fd == listen_fd) {
      for (int j = 0; j < NCLIENTS && (p[i].revents & POLLIN); j++) {
        if (clients[j].fd >= 0) continue;
        int fd = accept(listen_fd, NULL, NULL);
        if (fd < 0) break;
        if (fcntl(fd, F_SETFL, O_NONBLOCK) || fcntl(fd, F_SETFD, FD_CLOEXEC)) { close(fd); continue; }
        clients[j] = (Client){.fd = fd, .deadline = now + 2};
      }
    } else if (!c) {  // the worker has answered: empty the pipe, the answers are taken below
      char drop[64];
      while (p[i].revents && read(peer_wake[0], drop, sizeof drop) > 0) {}
    } else if (c->out) { if (p[i].revents) client_flush(c); }
    else if (p[i].revents) changed |= client_read(c);
  }
  for (int i = 0; i < NCLIENTS; i++) {
    Client *c = &clients[i];
    if (c->fd < 0) continue;
    now = mono();
    if (now >= c->deadline) {
      if (c->out) client_close(c);
      else client_say(c, "error ", "timeout");
      continue;
    }
    int yes = c->stage == CL_CHECKING ? job_answer(i) : -1;
    if (yes > 0) {
      peer_remember(&peer_known, (unsigned)audit_token_to_pid(c->tok), (unsigned)audit_token_to_pidversion(c->tok), now);
      changed |= client_run(c);
    } else if (yes == 0) client_say(c, "error ", "permission denied");

  }
  return changed;
}

int main(int argc, char **argv) {
  // A log written to a closed pipe (| tee), or a reply to a client that has already closed, must not kill the
  // program with the fans in manual.
  signal(SIGPIPE, SIG_IGN);
  // With privileges, every way of stopping it goes through the return to automatic. Ctrl-Z (SIGTSTP) stops it instead
  // of suspending it: suspended it would leave the fans in manual with nobody driving them.
  // The same for the other signals that normally terminate the process; started by hand in the background, a terminal
  // must not be able to suspend it (SIGTTIN, SIGTTOU).
  if (geteuid() == 0) {
    int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP, SIGUSR1, SIGUSR2, SIGALRM, SIGXCPU, SIGXFSZ, SIGVTALRM, SIGPROF};
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) signal(sigs[i], on_signal);
    signal(SIGTTIN, SIG_IGN); signal(SIGTTOU, SIG_IGN);
    cap_stderr();
  }
  for (int i = 1, file = 0; i < argc; i += 1 + file) {  // file: argv[i + 1] is --log's, and is skipped
    file = !strcmp(argv[i], "--log") && i + 1 < argc;
    if (file) log_path = argv[i + 1];
  }
  // As root the log has one place: inside the app the arguments come from a plist that the user can rewrite, and
  // whatever they name would be created and appended to as root.
  if (geteuid() == 0 && log_path && strcmp(log_path, LOG_PATH)) {
    log_path = LOG_PATH;
    logf_("--log with another file ignored: as root the log is %s", LOG_PATH);
  }
  errcap_note();  // the cap above ran before the log had its place
  if (smc_open()) { logf_("AppleSMC cannot be opened"); return 1; }
  nfans = fan_count();
  // On an error exit launchd restarts it: if the SMC was not ready at startup, it retries by itself. Without fans (MacBook
  // Air) it instead keeps running for sensors, history and processes: exiting would make launchd restart it forever.
  if (nfans < 0) { logf_("fan count not readable"); return 1; }
  collect_tkeys();
  settings_load();
  lid_low = settings.lid_saved_ac >= 0;
  for (int i = 0; settings.lid_guard && i < 2; i++) if (settings.lid_guard_saved[i] >= 0) lid_guard.low_sources |= 1 << i;
  char found[200];

  if (geteuid() != 0) {  // run without privileges: same start as the service, no writes
    int prof = settings.profile[power_source() > 0], ended = EV_NONE;
    start(&ctl, tracking_curve(prof), mono());
    for (int i = 0; i < WARM; i++) { if (i) sleep(1); step(&ctl, max_temp(which), mono()); }
    char desc[96], avg[40];
    limits_check(0);  // each fan's levels on its own limits, as the service would run them
    describe(desc, sizeof desc, decide(&manual, &ctl, profile_curve(prof) != NULL, 0, 0, mono(), &ended), &ctl, prof, 0, 0);
    if (warming(&ctl)) snprintf(avg, sizeof avg, "sensors unreadable");
    else snprintf(avg, sizeof avg, "average of %d readings %.1f °C", WARM, ctl.avg);
    printf("without sudo: %d fans, %d chip sensors%s, %s (hottest: %s), profile %s -> would start from: %s\n",
           nfans, ntkeys, scan_complete ? "" : " (scan incomplete)", avg, which, PROFILE_ID[prof],
           nfans ? desc : "nothing, there are no fans");
    smc_summary(found, sizeof found);
    printf("SMC: %s\n", found);
    return 0;
  }

#ifdef DEV_PROBES
  mkdir(RUN_DIR, 0755);
#endif
  // A single copy: the service and a copy started by hand would fight over the fans every 5 s.
  // It exits with an error, so launchd retries every 10 s and takes the hand copy's place when it ends.
  int lock = open(RUN_DIR "/fancurve.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644);
  if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
    logf_("a fancurve is already running (the service or a copy started by hand): exiting");
    return 1;
  }

  // install.sh creates the folders; started by hand without installing they are needed all the same.
  mkdir(DB_DIR, 0755); mkdir(SETTINGS_DIR, 0755);
  ring_open(&ring_5s); ring_open(&ring_1m); ring_open(&ring_ev); ring_open(&ring_pr);
  if (nfans > 2) { ring_open(&ring_f5); ring_open(&ring_f1); }
  events_resume();
  l3_load();
  procs = calloc(PROCS_MAX, sizeof *procs); procs_old = calloc(PROCS_MAX, sizeof *procs_old);
  if (!procs || !procs_old) {  // without both snapshots no process list; the rest works
    free(procs); free(procs_old); procs = procs_old = NULL;
  }
  peer_start();
  socket_open();

  pthread_mutex_lock(&smc_lock);  // initialize the clocks before either callback can run
  last_clock = sleep_clock();
  IONotificationPortRef port = NULL; io_object_t notifier;
  pm_root = IORegisterForSystemPower(NULL, &port, on_power, &notifier);
  if (pm_root) {
    dispatch_queue_t queue = dispatch_queue_create("fancurve.power", NULL);
    IONotificationPortSetDispatchQueue(port, queue);
    watch_capabilities(queue);
    dispatch_release(queue);
  }

  start(&ctl, &MODERATE, mono()); last_scan = mono();
  temp_acc_reset(&acc_5s, mono()); temp_acc_reset(&acc_1m, mono());
  logf_("fancurve %s (build %d)", FANCURVE_VERSION, FANCURVE_BUILD);
  logf_("start: %d fans, %d chip sensors%s%s", nfans, ntkeys,
        scan_complete ? "" : " (scan incomplete, retrying every minute)",
        pm_root ? "" : "; sleep notifications unavailable: handing the fans back before launchd retries");
  max_temp(which);
  smc_summary(found, sizeof found);
  logf_("SMC: %s", found);
  logf_("boot session id: %s", boot_read(boot_id, sizeof boot_id) ? "NOT readable" : "readable");
  limits_check(1);
  energy_watch();
  if ((ftst_stuck = stuck_at_start())) logf_("start: Ftst is not 0 and the fans are in manual at maximum: holding them there until Ftst clears");
  // A daemon that starts inside a DarkWake saw no sleep: launchd restarts it after a crash, or after it left because
  // the SMC could not be reopened. Without graphics in System Capabilities, or when they cannot be read, it is a
  // DarkWake (in doubt, DarkWake). After the registration above: a full wake from here on is announced, and ends it.
  int caps = system_caps();
  char caps_said[40];
  dark_wake = !caps_graphics(caps);
  logf_(dark_wake ? "start: System Capabilities %s: Power Nap rules until the full wake" : "start: System Capabilities %s: full wake rules",
        caps_text(caps_said, sizeof caps_said, caps));
  caps_watch("start", caps);
  pthread_mutex_unlock(&smc_lock);

  double next = 0, last = 0;
  int kick = 0;
  while (pm_root && !stop) {
    if (cycle_due(mono(), next, last, kick)) {
      kick = 0; last = mono();
      pthread_mutex_lock(&smc_lock);
      sleep_poll();
      int rc = asleep ? 0 : cycle();
      if (asleep && ftst_stuck) give_back();  // the cycle is not running: Ftst and the maximum are still retried
      if (asleep) write_status("asleep");  // stays fresh even if the announced sleep is late
      // One reading per second during the restart (if the sensors answer) and while waiting for wake, so it sees it
      // at once; otherwise every 5 s.
      int pause = asleep || (warming(&ctl) && !ctl.fails) || (take.waiting && take.fast) ? 1 : 5;
      pthread_mutex_unlock(&smc_lock);
      if (rc) {  // the SMC failed to reopen; no energy child should continue writing after exit
        lid_release();
        shutdown_reap();
        if (ring_power.fd >= 0) close(ring_power.fd);
        if (pm.pid && !pm.killed) kill(pm.pid, SIGKILL);
        if (pm.pid) pm_poll();
        return 1;
      }
      next = mono() + pause;
    }
    pthread_mutex_lock(&smc_lock);
    energy_tick(!asleep);
    shutdown_reap();
    if (!stop) shutdown_tick(mono());
    caps_watch_poll();
    int watching_caps = caps_watch_from != NULL;
    pthread_mutex_unlock(&smc_lock);
    double wait = (kick && last + 1 < next ? last + 1 : next) - mono();
    if (pm.pid && wait > 0.05) wait = 0.05;
    if (watching_caps && wait > 0.25) wait = 0.25;
    if (serve(wait)) kick = 1;
  }

  // Stopped: Apple's automatic works (tested on 2 Dec), so it hands control back to it. The fans come first: the
  // power modes below go through pmset, which can take seconds, and whoever stops us may not wait.
  pthread_mutex_lock(&smc_lock);
  int ok = last_tries(!release_all());  // inside the time launchd gives (ExitTimeOut)
  // Who asked: launchd and kill send 15, Ctrl-C 2, Ctrl-Z 18. Without sleep notifications the start line said why.
  // Said only now: a log line is file work (it can rotate the file), and the fans come first.
  if (stop_signal) logf_("stopping: signal %d", (int)stop_signal);
  for (int f = 0; f < nfans && !ok; f++)
    if (fan_mode(f) != 0) logf_("fan %d: could NOT put it back on automatic, now %s", f, mode_name(f));
  // Ftst left at 1: on exit the fans stay in manual at maximum, not on automatic where nobody drives them.
  if (ftst_stuck && !unheld) logf_("Ftst stayed at 1: fans left in manual at maximum. If I do not start again, reboot the Mac");
  for (int f = 0; f < nfans && ftst_stuck; f++)
    if (unheld >> f & 1) logf_("Ftst stayed at 1 and fan %d is NOT at maximum: NOBODY drives it. Reboot the Mac", f);
  logf_(ok ? "stopped: fans on automatic" : "stopped with errors: check with 'fans'");
  awake_release(0);
  lid_release();
  lid_state.armed = lid_state.regime = 0;
  lid_low = 0;
  lid_guard_idle(LID_OPEN);
  lid_guard.low_sources = 0;
  shutdown_reap();
  manual_off(&manual); cur_act = ACT_APPLE; cur_by = BY_NONE;  // max_held and nobody still come from ftst_stuck, unheld
  // Fan handback is complete. Spend at most five more seconds on the active child and any call restore.
  int hushed = quiet_off(&quiet);
  int kept = settings.saved_powermode[0] >= 0 || settings.saved_powermode[1] >= 0 || settings.lid_saved_ac >= 0 ||
             settings.lid_guard_saved[0] >= 0 || settings.lid_guard_saved[1] >= 0;
  if (hushed) { logf_("stopped in quiet: restoring the previous power mode"); event(EV_QUIET_OFF, 0); }
  else if (kept) logf_("stopped: restoring the power mode found before");
  energy_unwatch(0);
  energy_due = hushed || kept || energy_settings_dirty || settings.pending[0] || settings.pending[1];
  double end = mono() + 5;
  while ((pm.pid || energy_due) && mono() < end) {
    energy_tick(1);
    if (pm.pid) {
      pthread_mutex_unlock(&smc_lock);
      usleep(10000);
      pthread_mutex_lock(&smc_lock);
    }
  }
  if (pm.pid) {
    if (!pm.killed) kill(pm.pid, SIGKILL);
    pm.killed = 1;
    pm_poll();  // the process is exiting; launchd reaps an outstanding child
    snprintf(energy_error, sizeof energy_error, "pmset timed out");
  }
  write_status("stopped");
  if (ring_power.fd >= 0) { close(ring_power.fd); ring_power.fd = -1; }
  if (listen_fd >= 0) { close(listen_fd); unlink(RUN_DIR "/fancurve.sock"); }
  pthread_mutex_unlock(&smc_lock);
  return ok && pm_root ? 0 : 1;
}
#endif
