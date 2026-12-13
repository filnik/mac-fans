// fans: reads or sets the fans by hand.
//   fans              rpm, target and mode of each fan
//   sudo fans auto    fans on automatic (Apple drives them)
//   sudo fans max     fans in manual at maximum
//   sudo fans 3000    fans in manual at 3000 rpm (clamped between each one's minimum and maximum)
// Apple Silicon Macs only. Build: cc -O2 -Wall -framework IOKit -o fans fans.c
#include "smc.h"
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/file.h>
#include <time.h>
#include <unistd.h>

#ifndef RUN_DIR
#define RUN_DIR "/var/run"
#endif

// A signal while macOS is being asked to let go of the fans must not end the program with Ftst at 1 and the fans
// half taken: it only sets this, and take_all hands everything back before the program ends.
static volatile sig_atomic_t cli_stop;
static void cli_signal(int sig) { (void)sig; cli_stop = 1; }

static double cli_now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// What a MacBook has besides the fans: the battery's temperature and the lid as the SMC says (none on desktops).
static void show_body(void) {
  float t = 0; char k[5] = "";
  int b = battery_temp(&t, k), lid = lid_msld();
  if (b == BATT_OK) printf("battery %.1f C (%s)\n", t, k);
  else printf("battery temperature: %s\n", b == BATT_NONE ? "none (no TB0T, TB1T, TB2T or B0AT)" : "NOT readable (no plausible value)");
  printf("lid (MSLD): %s\n", lid == 1 ? "closed" : lid == 0 ? "open" : lid == LID_SMC_NONE ? "no key" : "NOT readable");
}

static void show(int n) {
  for (int f = 0; f < n; f++) {
    float ac = -1, tg = -1, mn = -1, mx = -1;
    fan_value(f, "Ac", &ac); fan_value(f, "Tg", &tg); fan_value(f, "Mn", &mn); fan_value(f, "Mx", &mx);
    int m = fan_mode_raw(f);
    printf("fan %d: %4.0f rpm, target %4.0f, min %4.0f, max %4.0f, mode %s\n", f, ac, tg, mn, mx,
           m == 1 ? "MANUAL" : m == 0 ? "auto" : m == 3 ? "auto (3: held by macOS)" : "?");
  }
  // What changes from one Mac to another: the mode key's name and the Ftst key (M3 and M4 laptops).
  char k[5] = "";
  int ftst = fan_ftst();
  if (fan_md_key(0, k)) printf("mode key not found (neither F0md nor F0Md): the fans cannot be driven\n");
  else if (ftst == FTST_ABSENT) printf("mode key %s, without Ftst\n", k);
  else if (ftst == FTST_UNREADABLE) printf("mode key %s, Ftst NOT readable\n", k);
  else printf("mode key %s, Ftst = %d%s\n", k, ftst, ftst ? " (unlock active: macOS does not drive the fans)" : "");
  show_body();
}

// The fan is in manual with a target of ours: a number, at least want (minus the re-read margin) and inside its limits.
static int cli_holds(int f, float want) {
  float tg;
  return fan_mode(f) == 1 && !fan_value(f, "Tg", &tg) && isfinite(tg) && tg >= want - 50 && tg <= fan_limits[f][1] + 50;
}
// The fan is in manual at g.
static int cli_at(int f, float g) {
  float tg;
  return fan_mode(f) == 1 && !fan_value(f, "Tg", &tg) && fabsf(tg - g) <= 50;
}

// Ftst does not return to 0: macOS does not take the fans back and on automatic nobody would drive them. Better in manual at
// maximum, until a 'fans auto' succeeds or the Mac restarts. Each fan is checked, three times at most: returns the ones
// not proven to be at maximum, one bit per fan. One that macOS still holds (raw mode 3) is its own.
static int cli_hold_max(int n) {
  int missed = 0;
  fprintf(stderr, "Ftst does not return to 0: leaving the fans in manual at maximum; retry 'sudo ./fans auto' or restart the Mac\n");
  for (int i = 0; i < 3; i++) {
    if (i) usleep(500000);
    missed = 0;
    for (int f = 0; f < n; f++) {
      float mx;
      if (fan_mode_raw(f) == 3) continue;
      if (fan_clamp(f, 1e9f, &mx)) { missed |= 1 << f; continue; }
      if (!cli_holds(f, mx)) fan_manual_unlocked(f, mx);
      if (!cli_holds(f, mx)) missed |= 1 << f;
    }
    if (!missed) break;
  }
  for (int f = 0; f < n; f++)
    if (missed >> f & 1)
      fprintf(stderr, "fan %d is NOT at maximum and Ftst is not 0: NOBODY drives it. Retry 'sudo ./fans auto'; if it stays so, restart the Mac\n", f);
  return missed;
}

// Hands every fan back: each on automatic (one attempt), then Ftst to 0, then the retries for the ones that did not
// confirm. If Ftst cannot be cleared (*stuck) all go to manual at maximum. Returns the fans left in neither state.
static int cli_give_back(int n, int *stuck) {
  int left = 0, pending = 0;
  for (int f = 0; f < n; f++) if (fan_auto(f)) pending |= 1 << f;
  *stuck = fan_ftst_clear() != 0;
  if (*stuck) return cli_hold_max(n);
  for (int f = 0; f < n; f++) if ((pending >> f & 1) && fan_release(f)) left |= 1 << f;
  return left;
}

// All the fans in manual at want; returns the ones that failed, one bit per fan, 0 only when all of them are there
// together. On M3 and M4 laptops macOS holds them: Ftst is set to 1 and it retries until they let go, for 30 s on the
// clock. While Ftst is not proven 0 no fan is given back alone, and every round looks at all of them, also the ones
// already taken. A fan nobody drives (not ours in manual, and no longer held by macOS), a signal or the end of the
// 30 s hand all of them back to Apple at once, with Ftst to 0.
static int take_all(int n, float want) {
  int left = 0, ftst = fan_ftst(), all = (1 << n) - 1;
  if (ftst == 0 || ftst == FTST_ABSENT) {
    for (int f = 0; f < n; f++) if (fan_manual(f, want)) left |= 1 << f;
    if (!left || ftst == FTST_ABSENT) return left;
    fprintf(stderr, "macOS holds the fans: requesting unlock (Ftst) and waiting up to 30 s\n");
    if (fan_ftst_set(1)) { fprintf(stderr, "cannot write Ftst\n"); return left; }
  }
  double end = cli_now() + 30;
  const char *why = NULL;
  while (!why) {
    left = 0;
    for (int f = 0; f < n && !why; f++) {
      float g;
      if (fan_clamp(f, want, &g)) { left |= 1 << f; why = "a fan's limits cannot be read"; break; }
      if (cli_at(f, g)) continue;
      int r = fan_manual_unlocked(f, want);
      if (r) left |= 1 << f;
      if (r && (r == -2 ? fan_mode_raw(f) != 3 : !cli_holds(f, g))) why = "with Ftst at 1 a fan cannot be driven";
    }
    // All there in this round: it counts only if every one of them still is now, looked at again together.
    for (int f = 0; f < n && !why && !left; f++) {
      float g;
      if (fan_clamp(f, want, &g) || !cli_at(f, g)) left |= 1 << f;
    }
    if (!why && !left) return 0;
    if (!why && cli_stop) why = "interrupted";
    if (!why && cli_now() >= end) why = "macOS did not let go of the fans in 30 s";
    if (!why) usleep(500000);
  }
  fprintf(stderr, "%s: handing all the fans back to macOS\n", why);
  return left ? left : all;
}

int main(int c, char **v) {
  if (smc_open()) { fprintf(stderr, "AppleSMC cannot be opened\n"); return 1; }
  int n = fan_count();
  if (n < 0) { fprintf(stderr, "fan count not readable\n"); return 1; }
  // Without fans "auto" is fine as it is: uninstall.sh uses it to check that they went back to Apple.
  if (n == 0) { if (c < 2) show_body(); fprintf(stderr, "this Mac has no fans\n"); return c >= 2 && strcmp(v[1], "auto") ? 1 : 0; }
  if (c < 2) { show(n); return 0; }

  float want = 0;
  char *end = NULL;
  int to_auto = !strcmp(v[1], "auto");
  if (!to_auto) want = !strcmp(v[1], "max") ? 1e9f : strtof(v[1], &end);
  if (!to_auto && (!(want > 0) || !isfinite(want) || (end && *end))) {  // also refuses "nan", "inf", "3000abc"
    fprintf(stderr, "usage: fans [auto | max | rpm]\n"); return 1;
  }
  if (geteuid() != 0) { fprintf(stderr, "changing the fans needs sudo\n"); return 1; }
  // a running fancurve holds this lock: within a few seconds it would take the fans back.
  int lock = open(RUN_DIR "/fancurve.lock", O_RDONLY);
  if (lock >= 0) {
    if (flock(lock, LOCK_EX | LOCK_NB)) fprintf(stderr, "warning: fancurve is running and within a few seconds it takes "
                                                        "the fans back; to drive them by hand remove it with sudo ./uninstall.sh\n");
    close(lock);
  }
  // From here on a signal does not end the program between two writes (Ctrl-Z included: suspended, it would wait there).
  int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP};
  for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) signal(sigs[i], cli_signal);

  int left = to_auto ? 0 : take_all(n, want);
  if (!to_auto && !left && !cli_stop) {
    show(n);
    if (!cli_stop) return 0;
  }
  if (!to_auto && cli_stop) fprintf(stderr, "interrupted: handing all fans back to macOS\n");
  int stuck;
  left |= cli_give_back(n, &stuck);
  int rc = !to_auto || stuck;
  for (int f = 0; f < n; f++) {
    if (left >> f & 1) {
      fprintf(stderr, "fan %d: failed, see the mode below\n", f);
      rc = 1;
    }
  }
  show(n);
  return rc;
}
