// Simulator: all of fancurve.c with a fake SMC, clocks, power source, assertions and pmset. Run it with sim/run.sh.
// Two ways to pass time:
// - virtual (sim_virtual = 1, the tests below): the clock advances only when the tests say so (wait_s) and the
//   daemon consumes it in its waits, so every cycle always falls at the same instant, whatever the machine's
//   load;
// - real, 20 times faster (sim_virtual = 0): for whoever includes only the part above "--- tests ---" and talks to the
//   daemon from outside (app/scripts/integration.sh).
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SCDynamicStoreCopySpecific.h>
#include <dispatch/dispatch.h>
#include <bsm/libbsm.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <membership.h>
#include <notify.h>
#include <poll.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { SPEED = 20 };
static volatile float sim_temp = 50;
static volatile int sim_shutdowns, sim_lid_full_rpm, sim_shutdown_faults;
static double sim_shutdown_at[4];
static int sim_pm_reads, sim_settings_saves;
// The shortest time between two reads of the modes, and when the second one since sim_pm_reads was 0 started.
static double sim_pm_read_at, sim_pm_read_gap = 1e9, sim_pm_second_at;
static volatile int sim_fail, sim_battery, sim_assertions, sim_smc_writes;
// Set before a stop: the fan writes from then on, and how many came after the log said who stopped the daemon.
static volatile int sim_stop_watch, sim_stop_writes, sim_stop_late;
static int stop_said(void) {
  char tail[2048] = "";
  FILE *f = fopen(RUN_DIR "/fancurve.log", "r");
  if (!f) return 0;
  if (fseek(f, -(long)(sizeof tail - 1), SEEK_END)) rewind(f);
  tail[fread(tail, 1, sizeof tail - 1, f)] = 0;
  fclose(f);
  return strstr(tail, "stopping: signal") != NULL;
}
static volatile long sim_smc_calls;  // every call to the SMC (what IOKit would get)
static volatile int sim_fans = -1;   // >= 0: FNum says so, and the keys of the fans from there on do not exist
// The other Macs (sim/run.sh tries them one at a time): which fake SMC, and its faults.
enum { SIM_M5, SIM_M4, SIM_M1 };
static volatile int sim_machine;   // SIM_M5: the development Mac
static volatile int sim_no_fans;   // the fan keys do not exist (MacBook Air)
static volatile int sim_no_mode;   // the mode key is missing
static volatile int sim_refuse;    // M4: macOS does not give up the fans even with Ftst at 1; M5: manual is refused
static volatile int sim_tg_drop;   // M4: fan 1 does not take the target
static volatile int sim_stray;     // writes that must not be made on that Mac: a target while the fan is Apple's
static volatile double sim_ftst_at;  // M4: since when Ftst has been 1
static volatile int sim_ftst_stuck;  // M4: Ftst does not return to 0
static volatile int sim_dead;        // the first sim_dead sensors give 0
// More faults of the M4 laptop (Ftst review): Ftst that cannot be read (always, or once that many clears were
// refused), fan 1 whose mode cannot be read, or refuses manual although macOS has let go, or does not go back to
// automatic while Ftst is 1.
static volatile int sim_ftst_noread, sim_ftst_noread_after, sim_ftst_refusals;
static volatile int sim_md1_noread, sim_md1_refuse, sim_md1_sticky;
// On the development Mac: a mode key that takes no write at all, fan 1 alone refusing manual, fan writes that are
// confirmed and change nothing, rpm readings no fan reaches, and a write after which the daemon is told to stop.
static int sim_power_unavailable;
static volatile int sim_md_readonly, sim_refuse_f1, sim_writes_ignored, sim_ac_bogus, sim_stop_at_write;
// The restart lag ("stall", "stall-m4"), off unless a scenario sets sim_coast: see sim_rpm. sim_md_zero: the writes of
// 0 (automatic) to a mode key that reached the SMC, in every scenario.
static volatile double sim_coast;
static volatile int sim_md_zero, sim_ac1_noread;  // sim_ac1_noread: fan 1's rpm (F1Ac) cannot be read
static volatile int sim_mx1_noread;  // fan 1's maximum (F1Mx) cannot be read ("levels-bad")
static volatile double sim_stop_at;        // when sim_stop_at_write stopped the daemon
static volatile int sim_source_unknown;    // the power source cannot be read
static volatile int sim_sleep_vetoed, sim_sleep_allowed;  // answers to the sleep notifications
// How long the M4 laptop spent with Ftst at 1 and a fan on automatic (raw mode 0), where nobody drives it: the
// longest stretch and the total. And the longest stretch with Ftst at 1 and a fan in manual with a target that is
// no speed (below its minimum, or not a number). Counted on every advance of the virtual clock (sim_tick), not only
// when the daemon calls the SMC: a wait with no SMC call in it counts too.
static double sim_unmanaged_run, sim_unmanaged_max, sim_unmanaged_total, sim_badtg_run, sim_badtg_max;
// Ftst cleared (1 to 0) with a fan still in manual. sim_order_bad: below its maximum, and nobody had tried to put it
// on automatic first: the wrong order. sim_recover_clears: at its maximum, the one case allowed (Ftst was stuck).
static volatile int sim_order_bad, sim_recover_clears, sim_auto_tried[10];
static volatile uid_t sim_peer;
// The client's code signature, which the real daemon asks the Security framework about: not Fan Monitor's
// (sim_unsigned), a check that does not come back (sim_check_hangs: the client's program is on a volume that does not
// answer), and one pid that is Fan Monitor only while it runs sim_app_path (a stranger that execs the app).
static volatile int sim_unsigned, sim_check_hangs, sim_checks;
static volatile pid_t sim_app_pid;
static const char *volatile sim_app_path;
static int sim_signed(const audit_token_t *t) {
  char path[PROC_PIDPATHINFO_MAXSIZE] = "";
  sim_checks++;
  while (sim_check_hangs) usleep(1000);
  if (!sim_app_pid) return !sim_unsigned;
  return (pid_t)t->val[5] == sim_app_pid && proc_pidpath(sim_app_pid, path, sizeof path) > 0 && !strcmp(path, sim_app_path);
}
static volatile double sim_slept;
static volatile double sim_wall_shift;
static volatile int sim_virtual;
static pthread_mutex_t vt_lock = PTHREAD_MUTEX_INITIALIZER;
static double vt_now = 1000, vt_limit = 1000;  // virtual time, and how far the daemon may advance it
static volatile unsigned long vt_parks;         // how many times the daemon found itself stopped at the limit with nothing to do
static int sim_poll(struct pollfd *p, nfds_t n, int ms);
static int sim_usleep(useconds_t us);
static void sim_tick(double dt);
static volatile int sim_hold_f1;   // M4: macOS does not give up fan 1 (alone) even with Ftst at 1
// The old one-hour temps-5s.ring carried over at start: that many reads of its records fail, that many times there is
// no memory for the new ring, and the daemon dies at the step that makes the new ring the file ("ring", "ringkill").
static volatile int sim_ring_read_fails, sim_ring_nomem, sim_ring_die;
static ssize_t sim_pread(int fd, void *buf, size_t n, off_t off);
static ssize_t sim_pwrite(int fd, const void *buf, size_t n, off_t off);
static void *sim_calloc(size_t count, size_t size);
static int sim_rename(const char *from, const char *to);
// What the root domain says of the wake ("System Capabilities"): 15 on a fully awake Mac; without graphics (bit 1) it
// is a DarkWake; < 0: the property cannot be read. sim_no_log_old: the log cannot become fancurve.log.old.
static volatile int sim_caps = 15, sim_no_log_old;
static CFTypeRef sim_capabilities(void) { int v = sim_caps; return v < 0 ? NULL : CFNumberCreate(NULL, kCFNumberIntType, &v); }
// The lid, pmset, the console, the boot and the displays ("lid"). Lid flags: -1 absent, 0 No, 1 Yes, 2 an odd type.
// sim_sleep_off: -2 no settings, -1 not named, 0/1, 2 odd. sim_console: -1 nobody, -2 the login window, else a uid.
// sim_ext: 0 no framebuffer, 1 an external one with a display, 2 an external port without one.
static volatile int sim_clamshell = -1, sim_causes = -1, sim_sleep_off = -1, sim_console = 501, sim_boot_ok = 1, sim_ext;
static volatile int sim_fb_next, sim_sleeps, sim_sleep_result = kIOReturnSuccess, sim_thermal_result = kIOReturnSuccess, sim_pm_none;
static char sim_sleep_reason[64];
// Another app's PreventSystemSleep, as measured on macOS 27.3 (25 Dec 2026): 1, a plain request is accepted and dropped, a
// thermal one goes through; 2, no request goes through. sim_honoured: the requests that do put the Mac to sleep (sleeps_in).
// sim_thermal_result: an error only the thermal requests get. sim_asked, sim_asked_at: the first 63 requests, 'p' plain or 't' thermal, and when.
static volatile int sim_prevent, sim_honoured;
static char sim_asked[64];
static double sim_asked_at[64];
static double mono(void);
static CFTypeRef sim_flag(int v) { return v < 0 ? NULL : v > 1 ? CFStringCreateWithCString(NULL, "odd", kCFStringEncodingUTF8) : CFRetain(v ? kCFBooleanTrue : kCFBooleanFalse); }
static int sim_power_history;
static volatile int sim_charge = 80;
static volatile int sim_power_reads, sim_power_in = 30000;
static io_service_t sim_matching_service(const char *name) {
  return strcmp(name, "AppleSmartBattery") ? 1 : sim_power_history ? 102 : 0;
}
static CFDictionaryRef sim_numbers(const void **keys, const int64_t *numbers, int n) {
  const void *values[3];
  for (int i = 0; i < n; i++) values[i] = CFNumberCreate(NULL, kCFNumberSInt64Type, &numbers[i]);
  CFDictionaryRef d = CFDictionaryCreate(NULL, keys, values, n, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  for (int i = 0; i < n; i++) CFRelease(values[i]);
  return d;
}
static CFTypeRef sim_battery_property(CFStringRef key) {
  sim_power_reads++;
  if (CFEqual(key, CFSTR("PowerTelemetryData"))) {
    int64_t nums[] = {sim_power_in, 45000, (int64_t)UINT32_MAX + 1 - 15000};
    const void *keys[] = {CFSTR("SystemPowerIn"), CFSTR("SystemLoad"), CFSTR("BatteryPower")};
    return sim_numbers(keys, nums, 3);
  }
  if (CFEqual(key, CFSTR("AdapterDetails"))) {
    const void *keys[] = {CFSTR("Watts")};
    int64_t nums[] = {65};
    return sim_numbers(keys, nums, 1);
  }
  if (CFEqual(key, CFSTR("CurrentCapacity"))) {
    int n = sim_charge;
    return CFNumberCreate(NULL, kCFNumberIntType, &n);
  }
  if (CFEqual(key, CFSTR("ExternalConnected"))) return sim_flag(!sim_battery);
  return NULL;
}
static CFTypeRef sim_registry(io_registry_entry_t e, CFStringRef key) {
  if (e == 102) return sim_battery_property(key);
  if (CFEqual(key, CFSTR("System Capabilities"))) return sim_capabilities();
  if (CFEqual(key, CFSTR(kAppleClamshellStateKey))) return sim_flag(sim_clamshell);
  if (CFEqual(key, CFSTR(kAppleClamshellCausesSleepKey))) return sim_flag(sim_causes);
  if (e == 101 && CFEqual(key, CFSTR("external"))) return sim_flag(sim_ext > 0);
  if (e == 101 && CFEqual(key, CFSTR("DisplayAttributes")) && sim_ext == 1) return CFDictionaryCreate(NULL, NULL, NULL, 0, NULL, NULL);
  return NULL;
}
static kern_return_t sim_matching_services(io_iterator_t *it) { *it = 100; sim_fb_next = sim_ext ? 101 : 0; return KERN_SUCCESS; }
static io_object_t sim_iterator_next(void) { int e = sim_fb_next; sim_fb_next = 0; return (io_object_t)e; }
static CFDictionaryRef sim_pm_settings(void) {
  int v = sim_sleep_off;
  if (v == -2) return NULL;
  CFTypeRef f = v == -1 ? NULL : sim_flag(v);
  const void *k[] = {CFSTR("SleepDisabled")}, *val[] = {f};
  CFDictionaryRef d = CFDictionaryCreate(NULL, k, val, f ? 1 : 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (f) CFRelease(f);
  return d;
}
static CFStringRef sim_console_user(uid_t *uid, gid_t *gid) {
  int v = sim_console;
  if (v == -1) return NULL;
  *uid = v == -2 ? 0 : (uid_t)v; *gid = 20;
  return CFStringCreateWithCString(NULL, v == -2 ? "loginwindow" : "someone", kCFStringEncodingUTF8);
}
static int sim_sysctlbyname(const char *name, void *out, size_t *len, void *in, size_t inlen) {
  static const char id[] = "00000000-1111-2222-3333-444444444444";
  if (in || inlen || strcmp(name, "kern.bootsessionuuid") || !sim_boot_ok) { errno = ENOENT; return -1; }
  if (*len < sizeof id) { errno = ENOMEM; return -1; }
  memcpy(out, id, sizeof id); *len = sizeof id;
  return 0;
}
static IOReturn sim_sleep_system(CFDictionaryRef opt) {
  CFStringRef r = opt ? CFDictionaryGetValue(opt, CFSTR("Sleep Reason")) : NULL;
  if (!r || !CFStringGetCString(r, sim_sleep_reason, sizeof sim_sleep_reason, kCFStringEncodingUTF8)) strcpy(sim_sleep_reason, "-");
  int n = sim_sleeps++, thermal = !strcmp(sim_sleep_reason, "Dark Wake Thermal Emergency");
  if (n < 63) { sim_asked[n] = thermal ? 't' : 'p'; sim_asked_at[n] = mono(); }
  int result = thermal && sim_thermal_result != kIOReturnSuccess ? sim_thermal_result : sim_sleep_result;
  if (result == kIOReturnSuccess && sim_prevent < (thermal ? 2 : 1)) sim_honoured++;
  return result;
}
static int sim_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at,
                     char *const argv[], char *const envp[]);

// A sensor (T key) gives sim_temp + value, or a fixed value (fixed).
typedef struct { char name[5], type[5]; int size; uint8_t b[4]; int fixed; float value; } Key;
static Key keys_m5[] = {
  {"#KEY", "ui32", 4, {0, 0, 0, 0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1md", "ui8 ", 1, {0}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Tg0f", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}},
  {"TVMX", "flt ", 4, {0}}, {"TaLP", "flt ", 4, {0}},
};
// M4 Pro laptop: mode in F0Md, at 3 while macOS holds the fans, unlock with Ftst. The E core (Te05) is the hottest;
// a bank of cores is off (0, -4, 3.4 °C: a third of the sensors) and Tf06 is the maximum since boot, stuck at 96 °C.
static Key keys_m4[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {2}}, {"Ftst", "ui8 ", 1, {0}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0Md", "ui8 ", 1, {3}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1Md", "ui8 ", 1, {3}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Te05", "flt ", 4, {0}, 0, 3}, {"Tg0G", "flt ", 4, {0}},
  {"TCMz", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"Tf04", "flt ", 4, {0}}, {"Tm0p", "flt ", 4, {0}},
  {"Tp1i", "flt ", 4, {0}, 1, -4}, {"Tp1j", "flt ", 4, {0}, 1, 3.4f}, {"Tp1k", "flt ", 4, {0}, 1, 0}, {"Tg0H", "flt ", 4, {0}, 1, 0},
  {"Tf06", "flt ", 4, {0}, 1, 96}, {"Tf05", "flt ", 4, {0}, 1, 20}, {"TVMX", "flt ", 4, {0}, 1, 40}, {"TaLP", "flt ", 4, {0}},
};
// 16" MacBook Pro M1 Pro, the maintainer's Mac (9 Dec 2026): two fans, mode in F0Md and no Ftst as on the M1. Its
// fans run from 1499 to 4296 and 4744 rpm (set in main).
static Key keys_m1pro[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0Md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1Md", "ui8 ", 1, {0}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Te05", "flt ", 4, {0}, 0, -6}, {"Tg05", "flt ", 4, {0}, 0, -2},
  {"TCMb", "flt ", 4, {0}}, {"TaLP", "flt ", 4, {0}},
};
// The M5 with a battery (TB0T, TB1T, B0AT) and the lid key MSLD ("lid"). B0AT is implausible: the hottest plausible counts.
static Key keys_lid[] = {
  {"#KEY", "ui32", 4, {0, 0, 0, 0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1md", "ui8 ", 1, {0}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Tg0f", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}},
  {"TVMX", "flt ", 4, {0}}, {"TaLP", "flt ", 4, {0}},
  {"TB0T", "flt ", 4, {0}, 1, 30}, {"TB1T", "flt ", 4, {0}, 1, 31.5f}, {"B0AT", "flt ", 4, {0}, 1, 120}, {"MSLD", "ui8 ", 1, {0}},
};
// 13" MacBook Pro M1: one fan, mode in F0Md, no Ftst; sensors in quads (a, b, x, z), two Tg keys
// stuck at 0, and Th/Ts keys hotter that fancurve does not read.
static Key keys_m1[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {1}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0Md", "ui8 ", 1, {0}},
  {"Tp2a", "flt ", 4, {0}, 0, -9}, {"Tp2b", "flt ", 4, {0}}, {"Tp2x", "flt ", 4, {0}, 0, -15}, {"Tp2z", "flt ", 4, {0}},
  {"Te3z", "flt ", 4, {0}, 0, 1}, {"TCMz", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}, 0, -12}, {"TVD0", "flt ", 4, {0}, 0, -12},
  {"Tg1b", "flt ", 4, {0}, 1, 0}, {"Tg4b", "flt ", 4, {0}, 1, 0}, {"Th1z", "flt ", 4, {0}, 0, 9}, {"Ts1z", "flt ", 4, {0}, 0, 9},
  {"TaLP", "flt ", 4, {0}},
};
// MacBook Pro M6, by research (the keys Stats lists for the M6: nobody here has one): mode in F0md and no Ftst like the
// M5, 4 super cores, 8 performance cores, 6 efficiency cores (Te again) and 12 GPU sensors. An E core is the hottest.
// With sim_fans = 1 it is the Mac mini M6.
static Key keys_m6[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1md", "ui8 ", 1, {0}},
  {"Tp0j", "flt ", 4, {0}}, {"Tp0g", "flt ", 4, {0}}, {"Tp09", "flt ", 4, {0}}, {"Tp07", "flt ", 4, {0}},
  {"Tp0m", "flt ", 4, {0}}, {"Tp0L", "flt ", 4, {0}}, {"Tp0I", "flt ", 4, {0}}, {"Tp0d", "flt ", 4, {0}},
  {"Tp0E", "flt ", 4, {0}}, {"Tp0G", "flt ", 4, {0}}, {"Tp0b", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}},
  {"Te07", "flt ", 4, {0}}, {"Te08", "flt ", 4, {0}}, {"Te09", "flt ", 4, {0}}, {"Te0c", "flt ", 4, {0}, 0, 2},
  {"Te0h", "flt ", 4, {0}}, {"Te0i", "flt ", 4, {0}},
  {"Tg1e", "flt ", 4, {0}}, {"Tg0d", "flt ", 4, {0}}, {"Tg0c", "flt ", 4, {0}}, {"Tg0b", "flt ", 4, {0}},
  {"Tg1c", "flt ", 4, {0}}, {"Tg1d", "flt ", 4, {0}}, {"Tg07", "flt ", 4, {0}}, {"Tg1f", "flt ", 4, {0}},
  {"Tg09", "flt ", 4, {0}}, {"Tg0a", "flt ", 4, {0}}, {"Tg1g", "flt ", 4, {0}}, {"Tg1h", "flt ", 4, {0}},
  {"TaLP", "flt ", 4, {0}, 0, 9}, {"TW0P", "flt ", 4, {0}, 0, 9},
};
// MacBook Neo (A18 Pro), by research (Stats' keys again): 2 efficiency cores, 2 performance cores, 4 GPU sensors, 8
// in all. Whether it has a fan is not known: with sim_fans = 0 it has none, with 1 it has one driven like the M5's.
static Key keys_neo[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {1}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"Te05", "flt ", 4, {0}}, {"Te0S", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Tp0D", "flt ", 4, {0}, 0, 2},
  {"Tg05", "flt ", 4, {0}}, {"Tg0D", "flt ", 4, {0}}, {"Tg0L", "flt ", 4, {0}}, {"Tg0e", "flt ", 4, {0}},
  {"TaLP", "flt ", 4, {0}, 0, 9}, {"Tm0P", "flt ", 4, {0}, 0, -15},
};
// A Mac with ten fans (the most the SMC key names allow), driven like the M5's: built at start, F0 to F9.
static Key keys_f10[2 + 10 * 5 + 5];
static int keys_f10_make(void) {
  int n = 0;
  keys_f10[n++] = (Key){"#KEY", "ui32", 4, {0}, 0, 0}; keys_f10[n++] = (Key){"FNum", "ui8 ", 1, {10}, 0, 0};
  for (int f = 0; f < 10; f++) {
    static const char *what[] = {"Ac", "Tg", "Mn", "Mx", "md"};
    for (int w = 0; w < 5; w++) {
      Key k = {"", "flt ", 4, {0}, 0, 0};
      snprintf(k.name, sizeof k.name, "F%d%s", f, what[w]);
      if (w == 4) { memcpy(k.type, "ui8 ", 5); k.size = 1; }
      keys_f10[n++] = k;
    }
  }
  static const char *t[] = {"Tp01", "Tp05", "Tg0f", "TVD0", "TCMb"};
  for (int i = 0; i < 5; i++) { Key k = {"", "flt ", 4, {0}, 0, 0}; memcpy(k.name, t[i], 5); keys_f10[n++] = k; }
  return n;
}
static Key *keys = keys_m5;
static int NKEYS = sizeof keys_m5 / sizeof *keys_m5;
// The Macs driven like the M5 (mode in F0md, no Ftst) with other keys: sim_machine stays SIM_M5.
static void sim_table(Key *table, int n) { keys = table; NKEYS = n; }
static void sim_use(int machine) {
  sim_machine = machine;
  keys = machine == SIM_M4 ? keys_m4 : machine == SIM_M1 ? keys_m1 : keys_m5;
  NKEYS = (int)(machine == SIM_M4 ? sizeof keys_m4 / sizeof *keys_m4 : machine == SIM_M1 ? sizeof keys_m1 / sizeof *keys_m1
                                                                                        : sizeof keys_m5 / sizeof *keys_m5);
}
static uint32_t k32(const char *s) { return ((uint32_t)s[0] << 24) | ((uint32_t)s[1] << 16) | ((uint32_t)s[2] << 8) | (uint32_t)s[3]; }
static Key *key_named(const char *n) { for (int i = 0; i < NKEYS; i++) if (!strcmp(keys[i].name, n)) return &keys[i]; return NULL; }
static void setf(const char *n, float v) { memcpy(key_named(n)->b, &v, 4); }
static float getf(const char *n) { float v; memcpy(&v, key_named(n)->b, 4); return v; }
static int sim_smc(const void *in, void *out);
static int sim_clock_gettime(clockid_t c, struct timespec *ts);
static int sim_getpeereid(int fd, uid_t *u, gid_t *g) { (void)fd; *u = sim_peer; *g = 20; return 0; }

// The synthetic background task supplies a stable nonempty process history. Additional fixture slots
// model a build starting, becoming idle and exiting, with CPU time advancing on the simulator clock.
enum { SIM_PID = 900000, SIM_PROCS = 4 };
typedef struct { char name[17]; double cores, cpu_s, at; int alive, born; } SimProc;
static SimProc sim_procs[SIM_PROCS] = {[SIM_PROCS - 1] = {.name = "sim-background", .cores = 0.1, .alive = 1, .born = 1}};
static pthread_mutex_t sim_proc_lock = PTHREAD_MUTEX_INITIALIZER;
static double sim_uptime(void) { struct timespec ts; sim_clock_gettime(CLOCK_UPTIME_RAW, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }
// Slot i runs name on that many cores from now on; cores < 0: it exits. A new name in the slot is a new process.
static void sim_proc(int i, const char *name, double cores) {
  pthread_mutex_lock(&sim_proc_lock);
  SimProc *p = &sim_procs[i];
  double now = sim_uptime();
  if (p->alive) p->cpu_s += p->cores * (now - p->at);
  if (cores < 0) p->alive = 0;
  else {
    if (!p->alive || strcmp(p->name, name)) { p->cpu_s = 0; p->born++; snprintf(p->name, sizeof p->name, "%s", name); }
    p->alive = 1; p->cores = cores;
  }
  p->at = now;
  pthread_mutex_unlock(&sim_proc_lock);
}
static int sim_listallpids(void *buf, int size) {
  int n = 0, *pids = buf;
  pthread_mutex_lock(&sim_proc_lock);
  for (int i = 0; i < SIM_PROCS; i++)
    if (sim_procs[i].alive && (n + 1) * (int)sizeof *pids <= size) pids[n++] = SIM_PID + i;
  pthread_mutex_unlock(&sim_proc_lock);
  return n;
}
static int sim_rusage(int pid, int flavor, rusage_info_t *buf) {
  struct rusage_info_v6 *ri = (struct rusage_info_v6 *)buf;
  if (pid < SIM_PID || pid >= SIM_PID + SIM_PROCS || flavor != RUSAGE_INFO_V6) return -1;
  static mach_timebase_info_data_t tb;
  if (!tb.denom) mach_timebase_info(&tb);
  pthread_mutex_lock(&sim_proc_lock);
  SimProc *p = &sim_procs[pid - SIM_PID];
  double now = sim_uptime();
  int alive = p->alive;
  if (alive) { p->cpu_s += p->cores * (now - p->at); p->at = now; }
  memset(ri, 0, sizeof *ri);
  ri->ri_proc_start_abstime = (uint64_t)p->born;  // older than any sampling; changes when the slot holds a new process
  ri->ri_user_time = (uint64_t)(p->cpu_s * 1e9) * tb.denom / tb.numer;
  ri->ri_energy_nj = (uint64_t)(p->cpu_s * 4e9);  // 4 W a core
  ri->ri_phys_footprint = 1 << 30;
  pthread_mutex_unlock(&sim_proc_lock);
  return alive ? 0 : -1;
}
static int sim_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size) {
  (void)arg;
  if (pid < SIM_PID || pid >= SIM_PID + SIM_PROCS || flavor != PROC_PIDTBSDINFO || size < (int)sizeof(struct proc_bsdinfo)) return 0;
  struct proc_bsdinfo *bi = buf;
  memset(bi, 0, sizeof *bi);
  bi->pbi_uid = 501;
  pthread_mutex_lock(&sim_proc_lock);
  snprintf(bi->pbi_name, sizeof bi->pbi_name, "%s", sim_procs[pid - SIM_PID].name);
  pthread_mutex_unlock(&sim_proc_lock);
  return (int)sizeof *bi;
}
// The battery: its charge in percent; -1 = a Mac without one.
static CFTypeRef sim_ps_info(void) {
  int cur = sim_charge, max = 100;
  if (cur < 0) return CFArrayCreate(NULL, NULL, 0, &kCFTypeArrayCallBacks);
  CFNumberRef c = CFNumberCreate(NULL, kCFNumberIntType, &cur), m = CFNumberCreate(NULL, kCFNumberIntType, &max);
  const void *k[] = {CFSTR(kIOPSTypeKey), CFSTR(kIOPSCurrentCapacityKey), CFSTR(kIOPSMaxCapacityKey)};
  const void *v[] = {CFSTR(kIOPSInternalBatteryType), c, m};
  CFDictionaryRef d = CFDictionaryCreate(NULL, k, v, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFArrayRef a = CFArrayCreate(NULL, (const void **)&d, 1, &kCFTypeArrayCallBacks);
  CFRelease(c); CFRelease(m); CFRelease(d);
  return a;
}

// Fake powerd, including the point at which the daemon lets the system sleep.
struct __IOPMConnection { int live; };
typedef const struct __IOPMConnection *SimConnection;
static struct __IOPMConnection sim_connection;
static void (*sim_notice)(void *, SimConnection, uint32_t, uint32_t);
static int sim_registration_error, sim_scheduled, sim_ack_error, sim_acks, sim_ack_safe;
static uint32_t sim_token;
static volatile int sim_pss, sim_pss_reads;
static void (*sim_on_status)(void);  // a transition during the synchronous assertion query
static IOReturn sim_connect(CFStringRef name, uint32_t interests, SimConnection *out) {
  if (!name || !(interests & 1)) return kIOReturnBadArgument;
  sim_connection.live++;
  *out = &sim_connection;
  return kIOReturnSuccess;
}
static IOReturn sim_handler(SimConnection c, void *p, void (*fn)(void *, SimConnection, uint32_t, uint32_t)) {
  if (!c || p || sim_registration_error) return kIOReturnError;
  sim_notice = fn;
  return kIOReturnSuccess;
}
static void sim_schedule(SimConnection c, dispatch_queue_t q) { sim_scheduled = c && q && sim_notice; }
static IOReturn sim_disconnect(SimConnection c) { if (c) sim_connection.live--; return kIOReturnSuccess; }
static IOReturn sim_ack(SimConnection c, uint32_t token) {
  sim_acks++; sim_token = token;
  sim_ack_safe = sim_machine == SIM_M4 ?
    !key_named("Ftst")->b[0] && key_named("F0Md")->b[0] == 3 && key_named("F1Md")->b[0] == 3 :
    !key_named("F0md")->b[0] && !key_named("F1md")->b[0];
  return c && !sim_ack_error ? kIOReturnSuccess : kIOReturnError;
}
static IOReturn sim_status(CFDictionaryRef *out) {
  sim_pss_reads++;
  int level = sim_pss;
  if (sim_on_status) sim_on_status();
  if (level < 0) return kIOReturnError;
  const void *key = kIOPMAssertionTypePreventSystemSleep;
  CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &level);
  *out = CFDictionaryCreate(NULL, &key, (const void **)&v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFRelease(v);
  return kIOReturnSuccess;
}
// Darwin notifications: the one name fancurve asks for, a change of macOS's energy preferences. As on the real Mac, a
// change by hand (user_sets) has its new mode in pmset by the time it is announced. A write by fancurve's own pmset is
// announced too, sim_note_lag seconds after it, when that is not known: by default once its read-back has started.
static volatile int sim_notes, sim_notes_seen, sim_note_refused, sim_note_broken, sim_note_checks, sim_note_live;
static volatile double sim_note_lag = 0.3, sim_note_at;
static uint32_t sim_notify_register(const char *name, int *token) {
  if (sim_note_refused || strcmp(name, "com.apple.system.powermanagement.prefschange")) return NOTIFY_STATUS_SERVER_NOT_FOUND;
  *token = 0; sim_notes_seen = -1; sim_note_live++;  // the first check says yes, as the real one
  return NOTIFY_STATUS_OK;
}
static uint32_t sim_notify_check(int token, int *posted) {
  if (token || !sim_note_live || sim_note_broken) return NOTIFY_STATUS_INVALID_TOKEN;
  sim_note_checks++;
  if (sim_note_at > 0 && mono() >= sim_note_at) { sim_note_at = 0; sim_notes++; }
  *posted = sim_notes != sim_notes_seen; sim_notes_seen = sim_notes;
  return NOTIFY_STATUS_OK;
}
static uint32_t sim_notify_cancel(int token) { if (token || !sim_note_live) return NOTIFY_STATUS_INVALID_TOKEN; sim_note_live--; return NOTIFY_STATUS_OK; }
static void sim_wrote_mode(void) {  // pmset changed a mode for fancurve
  if (sim_note_at > 0 || sim_note_lag <= 0) sim_notes++;
  sim_note_at = sim_note_lag > 0 ? mono() + sim_note_lag : 0;
}
#define notify_register_check sim_notify_register
#define notify_check sim_notify_check
#define notify_cancel sim_notify_cancel
#define IOPMConnectionCreate sim_connect
#define IOPMConnectionSetNotification sim_handler
#define IOPMConnectionSetDispatchQueue sim_schedule
#define IOPMConnectionRelease sim_disconnect
#define IOPMConnectionAcknowledgeEvent sim_ack
#define IOPMCopyAssertionsStatus sim_status

#define IOConnectCallStructMethod(conn, sel, in, insz, out, outsz) sim_smc(in, out)
#define IOServiceGetMatchingService(a, b) sim_matching_service(b)
#define IOServiceMatching(x) (x)
#define IOServiceOpen(s, t, ty, c) (*(c) = 1, KERN_SUCCESS)
#define IOObjectRelease(x) (void)0
#define IOServiceClose(x) (void)0
#define geteuid() 0
#define getpeereid sim_getpeereid
#define audit_token_to_euid(token) ((void)(token), sim_peer)
#define PEER_SIGNED(t) sim_signed(t)
#define LOG_PATH RUN_DIR "/fancurve.log"
#define ERR_PATH RUN_DIR "/fancurve.err"
#define IORegistryEntryCreateCFProperty(entry, key, allocator, options) sim_registry(entry, key)
#define IOServiceGetMatchingServices(port, match, it) sim_matching_services(it)
#define IOIteratorNext(it) sim_iterator_next()
#define IOPMCopySystemPowerSettings() sim_pm_settings()
#define SCDynamicStoreCopyConsoleUser(store, uid, gid) sim_console_user(uid, gid)
#define sysctlbyname sim_sysctlbyname
#define IOPMFindPowerManagement(port) (sim_pm_none ? 0 : 1)
#define IOPMSleepSystem(fb) sim_sleep_system(NULL)
#define IOPMSleepSystemWithOptions(fb, opt) sim_sleep_system(opt)
#define IOPSGetProvidingPowerSourceType(x) (sim_source_unknown ? (CFStringRef)NULL : sim_battery ? CFSTR("Battery Power") : CFSTR("AC Power"))
#define IOPSCopyPowerSourcesInfo() sim_ps_info()
#define IOPSCopyPowerSourcesList(info) CFRetain(info)
#define IOPSGetPowerSourceDescription(info, ps) ((CFDictionaryRef)(ps))
#define proc_pidpath(pid, path, size) 0  // synthetic processes have no executable path
#define proc_listallpids sim_listallpids
#define proc_pid_rusage sim_rusage
#define proc_pidinfo sim_pidinfo
#define IOPMAssertionCreateWithName(a, b, c, d) (sim_assertions++, *(d) = 7, kIOReturnSuccess)
#define IOPMAssertionRelease(id) (sim_assertions--, kIOReturnSuccess)
#define IORegisterForSystemPower(a, b, c, d) (sim_power_unavailable ? 0 : 1)
// This fake port does not need to retain the queue. Its creator must still relinquish ownership.
static dispatch_semaphore_t queue_released;
static void sim_queue_released(void *context) { dispatch_semaphore_signal(context); }
static void sim_power_queue(dispatch_queue_t queue) {
  if (queue_released) {
    dispatch_set_context(queue, queue_released);
    dispatch_set_finalizer_f(queue, sim_queue_released);
  }
}
#define IONotificationPortSetDispatchQueue(port, queue) ((void)(port), sim_power_queue(queue))
#define IOAllowPowerChange(a, b) (void)(sim_sleep_allowed++)
#define IOCancelPowerChange(a, b) (void)(sim_sleep_vetoed++)
#define clock_gettime sim_clock_gettime
#define poll sim_poll
#define usleep sim_usleep
#define sleep(x) sim_usleep((x) * 1000000)
#define posix_spawn sim_spawn
#define pread sim_pread
#define pwrite sim_pwrite
#define calloc sim_calloc
#define rename sim_rename
static int fail_peer_start;
static int sim_thread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*run)(void *), void *arg) {
  return fail_peer_start ? EAGAIN : pthread_create(thread, attr, run, arg);
}
#define pthread_create sim_thread_create
#define main fancurve_main
#include "fancurve.c"
#undef pthread_create
#undef main
#undef sysctlbyname
// The fans CLI on the same fake SMC and clock (the "cli" scenarios).
#define main fans_main
#include "fans.c"
#undef main
#undef clock_gettime
#undef poll
#undef usleep
#undef sleep
#undef posix_spawn
#undef pread
#undef pwrite
#undef calloc
#undef rename
#undef geteuid
#undef getpeereid
#undef proc_pidpath
#undef proc_listallpids
#undef proc_pid_rusage
#undef proc_pidinfo

static int sim_clock_gettime(clockid_t c, struct timespec *ts) {
  static struct timespec t0;
  struct timespec r;
  clock_gettime(CLOCK_MONOTONIC, &r);
  if (!t0.tv_sec) t0 = r;
  double t = ((r.tv_sec - t0.tv_sec) + (r.tv_nsec - t0.tv_nsec) / 1e9) * SPEED + 1000;
  if (sim_virtual) { pthread_mutex_lock(&vt_lock); t = vt_now; pthread_mutex_unlock(&vt_lock); }
  if (c == CLOCK_MONOTONIC) t += sim_slept;
  if (c == CLOCK_REALTIME) t += 1.8e9 + sim_slept + sim_wall_shift;
  ts->tv_sec = (time_t)t; ts->tv_nsec = (long)((t - (double)ts->tv_sec) * 1e9);
  return 0;
}

// The daemon's waits. With virtual time they do not sleep: they consume virtual time up to the limit set by the tests;
// at the limit the daemon keeps serving the socket in real 1 ms steps, with the time stopped.
static volatile int sim_hold, sim_held;  // the daemon does not get to its socket: as while it is busy in a cycle
static int sim_poll(struct pollfd *p, nfds_t n, int ms) {
  if (sim_power_unavailable) { stop = 1; return 0; }  // bound a regression that enters the control loop
  while (sim_hold) { sim_held = 1; usleep(200); }
  sim_held = 0;
  if (!sim_virtual) return poll(p, n, (ms + SPEED - 1) / SPEED);
  int r = poll(p, n, 0);
  if (r) return r;
  pthread_mutex_lock(&vt_lock);
  if (vt_now + ms / 1000.0 <= vt_limit) { sim_tick(ms / 1000.0); vt_now += ms / 1000.0; pthread_mutex_unlock(&vt_lock); return poll(p, n, 0); }
  if (vt_now < vt_limit) { sim_tick(vt_limit - vt_now); vt_now = vt_limit; }
  vt_parks++;
  pthread_mutex_unlock(&vt_lock);
  return poll(p, n, 1);
}
static void (*sim_on_usleep)(void);  // the CLI scenarios: something that happens while the program waits
static int sim_usleep(useconds_t us) {
  if (!sim_virtual) return usleep(us / SPEED);
  pthread_mutex_lock(&vt_lock); sim_tick(us / 1e6); vt_now += us / 1e6; pthread_mutex_unlock(&vt_lock);
  if (sim_on_usleep) sim_on_usleep();
  return 0;
}
// Inert subprocesses run on the real clock. Observe exit before continuing on the virtual clock, leaving the
// actual reap to the daemon.
static void sim_wait_exited(pid_t pid) {
  for (int i = 0; i < 20000; i++) {
    siginfo_t si; memset(&si, 0, sizeof si);
    if (waitid(P_PID, (id_t)pid, &si, WEXITED | WNOHANG | WNOWAIT) || si.si_pid) return;
    usleep(500);
  }
}

// If the fake pmset must hang (pm_hang) we do not wait: the daemon will kill it.
// One hung write (pm_hang_write): we wait for the fake to take the mark, so exactly that write hangs.
static int sim_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at,
                     char *const argv[], char *const envp[]) {
  // Every shutdown in sim is a real short-lived child, with an inert executable and the production file actions.
  if (!strcmp(path, "/sbin/shutdown")) {
    if (strcmp(argv[0], path) || strcmp(argv[1], "-h") || strcmp(argv[2], "now") || argv[3] || envp[0]) return EINVAL;
    int attempt = sim_shutdowns++;
    if (attempt < 4) sim_shutdown_at[attempt] = mono();
    if (sim_shutdown_faults && attempt == 0) return EAGAIN;
    if (sim_shutdown_faults && attempt == 2) {
      char *args[] = {"/bin/cat", RUN_DIR "/shutdown-hold", NULL};
      return posix_spawn(pid, args[0], fa, at, args, envp);
    }
    char *args[] = {sim_shutdown_faults && attempt == 1 ? "/usr/bin/false" : "/usr/bin/true", NULL};
    int rc = posix_spawn(pid, args[0], fa, at, args, envp);
    if (!rc && sim_virtual) sim_wait_exited(*pid);
    return rc;
  }
  if (strcmp(path, PMSET)) return EPERM;
  if (!strcmp(argv[1], "-g")) {
    if (sim_pm_reads++) sim_pm_read_gap = fmin(sim_pm_read_gap, mono() - sim_pm_read_at);
    sim_pm_read_at = mono();
    if (sim_pm_reads == 2) sim_pm_second_at = sim_pm_read_at;
  }
  int hung_write = strcmp(argv[1], "-g") && access(RUN_DIR "/pm_hang_write", F_OK) == 0;
  int rc = posix_spawn(pid, path, fa, at, argv, envp);
  for (int i = 0; !rc && hung_write && i < 20000 && access(RUN_DIR "/pm_hang_write", F_OK) == 0; i++) usleep(500);
  int hangs = hung_write || access(RUN_DIR "/pm_hang", F_OK) == 0, hangs_writes = access(RUN_DIR "/pm_hang_writes", F_OK) == 0;
  if (!rc && strcmp(argv[1], "-g") && !hangs && !hangs_writes && access(RUN_DIR "/pm_refuse", F_OK)) sim_wrote_mode();
  if (rc || !sim_virtual || hangs) return rc;
  if (strcmp(argv[1], "-g") ? access(RUN_DIR "/pm_hold_write", F_OK) == 0 || hangs_writes : access(RUN_DIR "/pm_hold_read", F_OK) == 0) return rc;
  sim_wait_exited(*pid);
  return 0;
}

// The faults of the ring carry-over. The reads and the allocation are told by their sizes: the 720 old records, the
// whole new ring. The death comes where the new ring becomes the file: its header written in place (the daemons that
// rewrote the file where it was), or the rename of the temporary file, then left half written.
static ssize_t sim_pread(int fd, void *buf, size_t n, off_t off) {
  if (sim_ring_read_fails > 0 && off == 32 && n == 720 * 48) { sim_ring_read_fails--; errno = EIO; return -1; }
  return pread(fd, buf, n, off);
}
static int fail_proc_alloc, proc_allocations;
static void *sim_calloc(size_t count, size_t size) {
  if (count == PROCS_MAX && size == sizeof(Proc) && ++proc_allocations == fail_proc_alloc) return NULL;
  if (sim_ring_nomem > 0 && count * size == 32 + 17280 * 48) { sim_ring_nomem--; errno = ENOMEM; return NULL; }
  return calloc(count, size);
}
static void sim_ring_dies(void) {
  printf("ringkill: the daemon dies in the middle of the migration\n");
  fflush(stdout);
  _exit(0);
}
static ssize_t sim_pwrite(int fd, const void *buf, size_t n, off_t off) {
  static const uint8_t grown[24] = {'F', 'T', '5', 'S', 1, 0, 0, 0, 48, 0, 0, 0, 0x80, 0x43, 0, 0, 0xd0, 2, 0, 0, 0xd0, 2, 0, 0};
  if (sim_ring_die && off == 0 && n == 32 && !memcmp(buf, grown, sizeof grown)) sim_ring_dies();
  return pwrite(fd, buf, n, off);
}
static int sim_rename(const char *from, const char *to) {
  size_t n = strlen(to);
  if (sim_ring_die && n >= 14 && !strcmp(to + n - 14, "/temps-5s.ring")) { truncate(from, 20000); sim_ring_dies(); }
  if (n >= 9 && !strcmp(to + n - 9, "/settings")) sim_settings_saves++;
  if (sim_no_log_old && n >= 17 && !strcmp(to + n - 17, "/fancurve.log.old")) { errno = EACCES; return -1; }
  return rename(from, to);
}

// macOS (thermalmonitord) takes the M4 laptop's fans back: mode 3, still, Ftst at 0.
static void macos_takes(void) {
  key_named("F0Md")->b[0] = 3; key_named("F1Md")->b[0] = 3; key_named("Ftst")->b[0] = 0;
  setf("F0Tg", 0); setf("F1Tg", 0);
}
// With vt_lock, before the virtual clock advances by dt: the SMC stays as it is for that long.
static void sim_tick(double dt) {
  Key *ft = sim_machine == SIM_M4 ? key_named("Ftst") : NULL;
  int unmanaged = 0, badtg = 0;
  for (int f = 0; ft && ft->b[0] == 1 && f < 2; f++) {
    int mode = key_named(f ? "F1Md" : "F0Md")->b[0];
    float t = getf(f ? "F1Tg" : "F0Tg"), mn = getf(f ? "F1Mn" : "F0Mn");
    unmanaged |= mode == 0;
    badtg |= mode == 1 && !(t >= mn - 50 && isfinite(t));
  }
  sim_unmanaged_run = unmanaged ? sim_unmanaged_run + dt : 0;
  sim_badtg_run = badtg ? sim_badtg_run + dt : 0;
  if (unmanaged) sim_unmanaged_total += dt;
  if (sim_unmanaged_run > sim_unmanaged_max) sim_unmanaged_max = sim_unmanaged_run;
  if (sim_badtg_run > sim_badtg_max) sim_badtg_max = sim_badtg_run;
}
// The restart lag, from the 16" M1 Pro of 9 Dec 2026, only where a scenario sets sim_coast (otherwise a fan reads its
// target at once, as always). A fan that Apple stops from speed (it was turning, and now its target is 0 and it is not
// in manual) coasts for sim_coast seconds; put in manual meanwhile, it does not start: it reads 0 rpm, whatever its
// target and whatever is written to it, until the coast is over. After that, or put in manual later, it reads its
// target at once. Whether a write at the right moment would start it is not known: the model says it would not.
static double sim_coast_from[10], sim_lag_until[10];
static double vnow(void) { pthread_mutex_lock(&vt_lock); double t = vt_now; pthread_mutex_unlock(&vt_lock); return t; }
// The model's clock: the daemon's monotonic one, which counts sleep (sim_slept), so a fan coasts through a sleep too.
static double coast_now(void) { return vnow() + sim_slept; }
static int sim_fan_manual(int f) {
  char k[5]; snprintf(k, 5, "F%dmd", f);
  Key *md = key_named(k);
  if (!md) { snprintf(k, 5, "F%dMd", f); md = key_named(k); }
  return md && md->b[0] == 1;
}
// What fan f reads (F<f>Ac); -1 for a fan this Mac does not have.
static float sim_rpm(int f, double now) {
  char k[5]; snprintf(k, 5, "F%dTg", f);
  if (!key_named(k)) return -1;
  return sim_coast > 0 && sim_fan_manual(f) && now < sim_lag_until[f] ? 0 : getf(k);
}
static int sim_smc_keys(const void *vin, void *vout);
// Every call to the SMC; with the restart lag on, a write may stop a fan (before: what each fan read just before it)
// or put one in manual during its coast.
static int sim_smc(const void *vin, void *vout) {
  const SMCKeyData *in = vin;
  int lag = sim_coast > 0 && in->data8 == SMC_WRITE;
  double now = lag ? coast_now() : 0;
  float before[10];
  for (int f = 0; lag && f < 10; f++) before[f] = sim_rpm(f, now);
  int r = sim_smc_keys(vin, vout);
  for (int f = 0; lag && f < 10; f++) {
    if (before[f] < 0) continue;
    if (!sim_fan_manual(f) && before[f] > 0 && sim_rpm(f, now) == 0) sim_coast_from[f] = now;  // Apple stopped it from speed
    else if (sim_fan_manual(f) && sim_lag_until[f] <= now && sim_coast_from[f] > 0 && now - sim_coast_from[f] < sim_coast)
      sim_lag_until[f] = sim_coast_from[f] + sim_coast;  // taken while it coasts: it does not start until the coast is over
  }
  return r;
}
static int sim_smc_keys(const void *vin, void *vout) {
  const SMCKeyData *in = vin; SMCKeyData *out = vout;
  memset(out, 0, sizeof *out);
  sim_smc_calls++;
  if (in->data8 == SMC_KEY_AT) {
    if (in->data32 >= (uint32_t)NKEYS) { out->result = 0x84; return 0; }
    out->key = k32(keys[in->data32].name);
    return 0;
  }
  Key *k = NULL;
  for (int i = 0; i < NKEYS; i++) if (k32(keys[i].name) == in->key) k = &keys[i];
  int fan = k && k->name[0] == 'F', mode_key = fan && (k->name[2] | 32) == 'm' && k->name[3] == 'd';
  if (!k || (fan && sim_no_fans) || (mode_key && sim_no_mode)) { out->result = 0x84; return 0; }
  if (sim_fans >= 0 && fan && k->name[1] >= '0' && k->name[1] <= '9' && k->name[1] - '0' >= sim_fans) { out->result = 0x84; return 0; }
  if (sim_fans == 0 && fan) { out->result = 0x84; return 0; }
  if (in->data8 == SMC_INFO) { out->keyInfo.dataSize = (uint32_t)k->size; out->keyInfo.dataType = k32(k->type); return 0; }
  // M4: with Ftst at 1 for 4 seconds macOS lets go of the fans, and the mode goes from 3 to 0.
  if (sim_machine == SIM_M4 && mode_key && k->b[0] == 3 && key_named("Ftst")->b[0] && !sim_refuse && !(sim_hold_f1 && k->name[1] == '1')) {
    pthread_mutex_lock(&vt_lock); double now = vt_now; pthread_mutex_unlock(&vt_lock);
    if (now - sim_ftst_at >= 4) k->b[0] = 0;
  }
  if (in->data8 == SMC_READ) {
    if (!strcmp(k->name, "Ftst") && (sim_ftst_noread || (sim_ftst_noread_after && sim_ftst_refusals >= sim_ftst_noread_after))) {
      out->result = 0x85; return 0;
    }
    if (sim_md1_noread && mode_key && k->name[1] == '1') { out->result = 0x85; return 0; }
    if (sim_ac_bogus && fan && k->name[2] == 'A') { float wild = 1e30f; memcpy(out->bytes, &wild, 4); return 0; }
    if (sim_ac1_noread && fan && k->name[1] == '1' && k->name[2] == 'A') { out->result = 0x85; return 0; }
    if (sim_mx1_noread && !strcmp(k->name, "F1Mx")) { out->result = 0x85; return 0; }
    if (k->name[0] == 'T') {
      if (sim_fail) { out->result = 1; return 0; }
      float t = k->fixed ? k->value : sim_temp + k->value;
      int nth = 0;
      for (Key *p = keys; p < k; p++) nth += p->name[0] == 'T';
      if (nth < sim_dead) t = 0;
      memcpy(out->bytes, &t, 4);
      return 0;
    }
    if (!strcmp(k->name, "#KEY")) { out->bytes[3] = (uint8_t)NKEYS; return 0; }
    if (!strcmp(k->name, "FNum") && sim_fans > 0) { out->bytes[0] = (uint8_t)sim_fans; return 0; }
    if (fan && k->name[2] == 'A' && sim_lid_full_rpm) {
      float max = getf(k->name[1] == '0' ? "F0Mx" : "F1Mx");
      memcpy(out->bytes, &max, 4);
      return 0;
    }
    if (k->name[0] == 'F' && k->name[2] == 'A' && sim_coast > 0) { float v = sim_rpm(k->name[1] - '0', coast_now()); memcpy(out->bytes, &v, 4); return 0; }
    if (k->name[0] == 'F' && k->name[2] == 'A') { char tg[5]; snprintf(tg, 5, "F%cTg", k->name[1]); memcpy(out->bytes, key_named(tg)->b, 4); return 0; }
    memcpy(out->bytes, k->b, (size_t)k->size);
    return 0;
  }
  if (in->data8 == SMC_WRITE) {
    sim_smc_writes++;
    if (mode_key && !in->bytes[0]) sim_md_zero++;
    if (sim_stop_watch && fan) { sim_stop_writes++; sim_stop_late += stop_said(); }
    if (sim_stop_at_write && fan) {
      sim_stop_at_write = 0; stop = 1;
      pthread_mutex_lock(&vt_lock); sim_stop_at = vt_now; pthread_mutex_unlock(&vt_lock);
    }
    if (sim_writes_ignored && fan) return 0;
    if (mode_key && k->name[1] >= '0' && k->name[1] <= '9') sim_auto_tried[k->name[1] - '0'] = !in->bytes[0];
    if (sim_machine == SIM_M5 && sim_refuse && mode_key && in->bytes[0] == 1) { out->result = 0x82; return 0; }
    if (sim_machine == SIM_M5 && sim_refuse_f1 && mode_key && k->name[1] == '1' && in->bytes[0] == 1) { out->result = 0x82; return 0; }
    if (sim_machine == SIM_M5 && sim_md_readonly && mode_key) { out->result = 0x82; return 0; }
    if (sim_machine == SIM_M4 && mode_key && k->name[1] == '1' && k->b[0] != 3) {
      if (sim_md1_refuse && in->bytes[0] == 1) { out->result = 0x82; return 0; }
      if (sim_md1_sticky && in->bytes[0] == 0 && key_named("Ftst")->b[0]) return 0;
    }
    if (sim_machine != SIM_M5 && fan && k->name[1] >= '0' && k->name[1] <= '9') {
      char md[5]; snprintf(md, 5, "F%cMd", k->name[1]);
      int mode = key_named(md)->b[0];
      float v; memcpy(&v, in->bytes, 4);
      if (mode_key && mode == 3) {  // macOS holds it: 0x82, and a 0 written there is one write too many
        if (!in->bytes[0]) sim_stray++;
        out->result = 0x82; return 0;
      }
      if (k->name[2] == 'T' && mode != 1 && v != 0) sim_stray++;  // a target of ours on a fan that is Apple's
      if (k->name[2] == 'T' && mode == 3) { out->result = 0x82; return 0; }
      if (k->name[2] == 'T' && sim_machine == SIM_M4 && k->name[1] == '1') {  // on M4 it sometimes errors and the value goes through
        if (!sim_tg_drop) memcpy(k->b, in->bytes, 4);
        out->result = 0x87; return 0;
      }
    }
    if (sim_machine == SIM_M4 && !strcmp(k->name, "Ftst") && sim_ftst_stuck && !in->bytes[0]) { sim_ftst_refusals++; out->result = 0x82; return 0; }
    if (sim_machine == SIM_M4 && !strcmp(k->name, "Ftst")) {
      if (in->bytes[0] && !k->b[0]) { pthread_mutex_lock(&vt_lock); sim_ftst_at = vt_now; pthread_mutex_unlock(&vt_lock); }
      for (int f = 0; f < 2 && !in->bytes[0] && k->b[0]; f++) {
        if (key_named(f ? "F1Md" : "F0Md")->b[0] != 1) continue;
        if (getf(f ? "F1Tg" : "F0Tg") >= getf(f ? "F1Mx" : "F0Mx") - 50) sim_recover_clears++;
        else if (!sim_auto_tried[f]) sim_order_bad++;
      }
      if (!in->bytes[0]) { macos_takes(); return 0; }
    }
    memcpy(k->b, in->bytes, (size_t)k->size);
    if (k->name[2] == 'm' && k->b[0] == 0) { char tg[5]; snprintf(tg, 5, "F%cTg", k->name[1]); setf(tg, 0); }  // on automatic Apple keeps it still
    return 0;
  }
  out->result = 1;
  return 0;
}

// --- tests ---
static int checks, failures;
#define CHECK(c) do { checks++; if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)
// Waits for the daemon to finish what it has to do with the clock stopped: two idle passes through its poll.
static void settle(void) {
  unsigned long c = vt_parks;
  while (vt_parks < c + 2) usleep(200);
}
// Lets sim_seconds of virtual time pass and returns when the daemon has consumed them all and is stopped again.
// The charger's power mode changed by hand (System Settings), for run.sh's fake pmset.
static void pm_set(const char *mode) { FILE *f = fopen(RUN_DIR "/pm_ac", "w"); if (f) { fputs(mode, f); fclose(f); } }
static void pm_set_battery(const char *mode) { FILE *f = fopen(RUN_DIR "/pm_batt", "w"); if (f) { fputs(mode, f); fclose(f); } }
// The same, announced by macOS.
static void user_sets(const char *mode) { pm_set(mode); sim_notes++; }
static void wait_s(double sim_seconds) {
  pthread_mutex_lock(&vt_lock); vt_limit += sim_seconds; pthread_mutex_unlock(&vt_lock);
  for (int reached = 0; !reached; usleep(200)) { pthread_mutex_lock(&vt_lock); reached = vt_now >= vt_limit; pthread_mutex_unlock(&vt_lock); }
  settle();
}
static char status[8192];
static const char *read_file(const char *path) {
  FILE *f = fopen(path, "r");
  status[0] = 0;
  if (f) { size_t n = fread(status, 1, sizeof status - 1, f); status[n] = 0; fclose(f); }
  return status;
}
static const char *st(void) { return read_file(RUN_DIR "/fancurve.json"); }
static int has(const char *sub) { return strstr(st(), sub) != NULL; }
// The number after key in the status ("\"updated\":"), NAN if it is not there.
static double st_num(const char *key) { const char *p = strstr(st(), key); return p ? strtod(p + strlen(key), NULL) : NAN; }
static int md(int f) { return key_named(f ? "F1md" : "F0md")->b[0]; }
static float tg(int f) { return getf(f ? "F1Tg" : "F0Tg"); }
// (9 Dec 2026) what fan 1 gets where fan 0 gets ref rpm: the same level of Moderate or Aggressive on fan 1's own
// limits (level_rpm), fan 1's maximum for fan 0's. On the M4 laptop fan 0 has the reference maximum, so ref is the
// curve's rpm, and fan 1 (6100 rpm at most) its share: 2500 is 2640 there.
static float fan1_level(float ref) {
  if (ref == getf("F0Mx")) return getf("F1Mx");
  for (int k = 0; k < 2; k++)
    for (int l = 1; l < NLEVELS - 1; l++) {
      const Curve *c = k ? &AGGRESSIVE : &MODERATE;
      if (level_rpm(c, l, getf("F0Mn"), getf("F0Mx")) == ref) return level_rpm(c, l, getf("F1Mn"), getf("F1Mx"));
    }
  return NAN;
}
// On the other Macs: the mode is in F0Md, and Ftst is there (or not).
static int MD(int f) { return key_named(f ? "F1Md" : "F0Md")->b[0]; }
static int ftst(void) { return key_named("Ftst")->b[0]; }
// How many times the log contains sub.
static int logged(const char *sub) {
  static char log[1 << 20];
  FILE *f = fopen(RUN_DIR "/fancurve.log", "r");
  int n = 0;
  if (!f) return 0;
  log[fread(log, 1, sizeof log - 1, f)] = 0;
  fclose(f);
  for (const char *p = log; (p = strstr(p, sub)); p++) n++;
  return n;
}

// A client: sends the bytes (n) and reads the reply until it closes. hold_s: seconds (simulated) to wait before reading.
static char reply[300000];
// What Fan Monitor does with "challenge <nonce>\n": it sends the nonce back. 1 if text was a challenge.
static int respond(int fd, const char *text) {
  char back[64];
  size_t n = strlen(text);
  if (strncmp(text, "challenge ", 10) || n > 50 || text[n - 1] != '\n') return 0;
  int m = snprintf(back, sizeof back, "response %s", text + 10);
  return write(fd, back, (size_t)m) == m;
}
static const char *ask_raw(const char *data, size_t n, int half_close) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  reply[0] = 0;
  if (connect(fd, (struct sockaddr *)&a, sizeof a)) { close(fd); return strcpy(reply, "CONNECT FAILED"); }
  if (n && write(fd, data, n) < 0) { close(fd); return strcpy(reply, "WRITE FAILED"); }
  if (half_close) shutdown(fd, SHUT_WR);
  size_t len = 0; ssize_t r;
  while ((r = read(fd, reply + len, sizeof reply - 1 - len)) > 0) {
    len += (size_t)r; reply[len] = 0;
    if (respond(fd, reply)) len = 0;
  }
  reply[len] = 0;
  close(fd);
  settle();  // if the command starts a cycle at once, it is done before returning
  return reply;
}
// A client that sends n bytes and stays there: the reply is read later with answer().
static int open_client(const char *data, size_t n) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) || (n && write(fd, data, n) < 0)) { close(fd); return -1; }
  settle();
  return fd;
}
// What the daemon has sent to that client so far, without waiting; "" if nothing.
static const char *answer(int fd) {
  ssize_t r = recv(fd, reply, sizeof reply - 1, MSG_DONTWAIT);
  reply[r > 0 ? r : 0] = 0;
  return reply;
}
static const char *ask(const char *line) { char b[400]; int n = snprintf(b, sizeof b, "%s\n", line); return ask_raw(b, (size_t)n, 0); }

// What the client is changes: the daemon starts from scratch (it remembers for 5 minutes who is Fan Monitor).
static void set_unsigned(int on) { settle(); sim_unsigned = on; memset(&peer_known, 0, sizeof peer_known); }
// A client that answers its challenge with fmt (%s: the nonce); NULL: it reads the challenge and says nothing. With
// keep it does not wait for the reply: the descriptor goes to *keep, for answer().
static const char *ask_answering(const char *line, const char *fmt, int *keep) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  char first[64] = "", back[128];
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  size_t len = 0; ssize_t r;
  reply[0] = 0;
  if (connect(fd, (struct sockaddr *)&a, sizeof a) || write(fd, line, strlen(line)) < 0) { close(fd); return strcpy(reply, "CONNECT FAILED"); }
  while (len < sizeof first - 1 && !memchr(first, '\n', len) && (r = read(fd, first + len, sizeof first - 1 - len)) > 0) len += (size_t)r;
  first[len] = 0;
  if (strncmp(first, "challenge ", 10) || len < 12) { close(fd); settle(); return strcpy(reply, first); }  // no challenge: the reply itself
  first[len - 1] = 0;
  if (fmt) {
    int m = snprintf(back, sizeof back, fmt, first + 10);
    if (write(fd, back, (size_t)m) != m) { close(fd); return strcpy(reply, "WRITE FAILED"); }
  }
  if (keep) { *keep = fd; settle(); return reply; }
  len = 0;
  while ((r = read(fd, reply + len, sizeof reply - 1 - len)) > 0) len += (size_t)r;
  reply[len] = 0;
  close(fd);
  settle();
  return reply;
}
// A stranger writes its command and only then becomes Fan Monitor: exec keeps the pid, and the kernel gives the
// daemon the token of whoever holds that pid when it asks. The daemon is busy meanwhile (sim_hold), as in a cycle,
// so it reads the command after the exec. answers: the stranger's other process answers the challenge. Returns
// what the daemon said in the end.
static const char *stranger_execs(const char *line, int answers) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  char back[128], b; int gate[2];
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  settle();
  sim_hold = 1;
  while (!sim_held) usleep(200);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  reply[0] = 0;
  if (connect(fd, (struct sockaddr *)&a, sizeof a) || pipe(gate)) { close(fd); sim_hold = 0; return strcpy(reply, "CONNECT FAILED"); }
  fcntl(gate[1], F_SETFD, FD_CLOEXEC);
  pid_t pid = fork();
  if (!pid) {
    if (write(fd, line, strlen(line)) > 0) execl("/bin/sleep", "sleep", "60", (char *)NULL);
    _exit(127);
  }
  close(gate[1]);
  while (read(gate[0], &b, 1) < 0 && errno == EINTR) {}  // returns when the exec has closed the other end
  close(gate[0]);
  sim_app_path = "/bin/sleep"; sim_app_pid = pid;
  sim_hold = 0;
  settle();  // the daemon has read the command; nobody has touched the socket since the stranger wrote it
  if (!answers) wait_s(2.1);
  size_t len = 0; ssize_t r = recv(fd, reply, sizeof reply - 1, MSG_DONTWAIT);
  reply[r > 0 ? r : 0] = 0;
  if (answers && !strncmp(reply, "challenge ", 10)) {
    int m = snprintf(back, sizeof back, "response %s", reply + 10);
    if (write(fd, back, (size_t)m) == m) while ((r = read(fd, reply + len, sizeof reply - 1 - len)) > 0) len += (size_t)r;
    reply[len] = 0;
  } else if (!strncmp(reply, "challenge ", 10) && strchr(reply, '\n')) memmove(reply, strchr(reply, '\n') + 1, strlen(strchr(reply, '\n')));
  close(fd);
  kill(pid, SIGKILL); waitpid(pid, NULL, 0);
  sim_app_pid = 0;
  settle();
  return reply;
}

static void *daemon_thread(void *arg) {
  char *argv[] = {"fancurve", "--log", (char *)arg, NULL};
  return (void *)(intptr_t)fancurve_main(3, argv);
}

static uint32_t u32(const uint8_t *p) { return p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint8_t *load_ring(const char *file, const char *magic, uint32_t rec, uint32_t cap, uint32_t *next, uint32_t *count) {
  char path[300]; struct stat sb;
  snprintf(path, sizeof path, DB_DIR "/%s", file);
  FILE *f = fopen(path, "rb");
  CHECK(f != NULL);
  if (!f) return NULL;
  size_t size = 32 + (size_t)rec * cap;
  uint8_t *b = malloc(size);
  CHECK(fread(b, 1, size, f) == size && fgetc(f) == EOF);
  fclose(f);
  CHECK(stat(path, &sb) == 0 && (sb.st_mode & 0777) == 0644 && (size_t)sb.st_size == size);
  CHECK(!memcmp(b, magic, 4) && u32(b + 4) == 1 && u32(b + 8) == rec && u32(b + 12) == cap);
  *next = u32(b + 16); *count = u32(b + 20);
  return b;
}

// --- The other Macs ----------------------------------------------------------------------------------------------
static const char *BOTH_OK = "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":false,\"error\":false}]";
static const char *BOTH_APPLE = "\"fans\":[{\"by_apple\":true,\"error\":false},{\"by_apple\":true,\"error\":false}]";
static const char *BOTH_ERROR = "\"fans\":[{\"by_apple\":false,\"error\":true},{\"by_apple\":false,\"error\":true}]";

// The Apple profile chosen with the curve driving the M4 laptop's fans at 3200 rpm (77 °C, nobody to name). The
// scenarios that use it are about the handback under a fault, which used to come within the cycle: they set the
// fault, sent the command and looked 8 s later. A profile change now comes down one level at a time (to Apple 20 s
// a level: 20 s at 3200, 20 s at 2500), so this returns 3 s before the handback: a fault set then is there when it
// happens, and wait_s(11) looks 8 s after it, as before.
static void m4_to_apple(void) {
  CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(37);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) == 2500 && tg(1) == fan1_level(2500) && has("\"profile\":\"apple\""));
}

// M4 Pro laptop: macOS holds the fans and they are unlocked with Ftst.
static void test_m4(pthread_t th) {
  // 1. start at 50 °C: macOS's fans (mode 3), no writes. The hottest is the E core; the off bank
  // does not make the reading fail and the maximum since boot (Tf06, 96 °C) does not count
  wait_s(12);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(has("\"reading\":53.0") && has("\"sensor\":\"Te05\"") && has(BOTH_OK));
  CHECK(logged("mode in F0Md (now 3), with Ftst") == 1 && logged("live sensors 8 of 12 (off 4, faulty 0)") == 1);
  // 2. chip at 80 °C with Apple already spinning the fans at 4000: they stay with it and Ftst is not touched
  setf("F0Tg", 4000); setf("F1Tg", 4000); sim_temp = 77; wait_s(65);
  CHECK(has(BOTH_APPLE) && has("\"target_rpm\":3200") && ftst() == 0 && sim_smc_writes == 0);
  // 3. Apple stops fan 0: manual is refused, Ftst to 1, after 4 s macOS gives up and both are taken.
  // With Ftst at 1 fan 1 does not stay on automatic, even if Apple kept it higher; its target gives error
  // 0x87 but goes through, and the re-read counts
  setf("F0Tg", 0); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 3200 && tg(1) == fan1_level(3200) && ftst() == 1 && sim_stray == 0);
  CHECK(has(BOTH_OK) && logged("requesting unlock") == 1 && logged("write failed") == 0);
  // (10 Dec 2026) fancurve drives them: no "fans_by", as with the daemons before it
  CHECK(!has("fans_by") && !has("by_nobody"));
  // 4. macOS takes them back once: they are retaken
  macos_takes(); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(1) == fan1_level(3200) && ftst() == 1 && logged("requesting unlock") == 2);
  // 5. Apple profile: fans given back, then Ftst to 0 and macOS holds them again. (It used to be within the cycle,
  // wait_s(3). A profile change now comes down one level at a time, the Apple profile too: both fans stay ours, in
  // manual with Ftst at 1, 20 s at 3200 and 20 s at 2500, and only then go back.)
  CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 3200 && tg(1) == fan1_level(3200) && ftst() == 1 && has("\"profile\":\"apple\""));
  CHECK(has("\"reason\":\"curve\"") && has("\"down_to_rpm\":2500,\"down_hold\":20,") && logged("unlock removed") == 0);
  wait_s(22);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 2500 && tg(1) == fan1_level(2500) && ftst() == 1 && has("\"down_to_rpm\":0,\"down_hold\":20,"));
  wait_s(20);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && tg(0) == 0 && logged("unlock removed") == 1);
  CHECK(has("\"reason\":\"apple\"") && has("\"curve\":null") && sim_stray == 0 && sim_unmanaged_max < 1);
  // 6. under heavy load macOS does not give up: 30 s of waiting (after the first 10 the state shows them in error), then the fans
  // stay with Apple, in error, and for 10 minutes it does not retry
  sim_refuse = 1; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(8);
  CHECK(ftst() == 1 && MD(0) == 3 && has(BOTH_OK));
  wait_s(12);
  CHECK(ftst() == 1 && MD(0) == 3 && has(BOTH_ERROR) && logged("waiting for macOS to give them up") >= 1);
  wait_s(20);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS does not give up the fans: they stay with Apple") == 1);
  wait_s(6);
  CHECK(has(BOTH_ERROR) && has("\"reason\":\"curve\"") && logged("write failed") == 2);
  // (10 Dec 2026) the status says macOS has them, and until when: the 10 minutes from the yield, as Unix time
  double left = st_num("\"fans_by_until\":") - st_num("\"updated\":");
  CHECK(has("}],\"fans_by\":\"macos\",\"fans_by_until\":") && left > 570 && left <= 600);
  int writes = sim_smc_writes;
  wait_s(120);
  CHECK(sim_smc_writes == writes && ftst() == 0 && has(BOTH_ERROR) && has("\"fans_by\":\"macos\""));
  left = st_num("\"fans_by_until\":") - st_num("\"updated\":");
  CHECK(left > 450 && left <= 480);
  // 7. a command from the app makes it retry at once. (10 Dec 2026, review) The pause is over: right after the command the
  // status has no time of it, nor "macos" (PROTOCOL.md: fans_by)
  sim_refuse = 0; CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(2);
  CHECK(!has("fans_by_until") && !has("fans_by"));
  wait_s(10);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) > 0 && has(BOTH_OK) && logged("no longer in error, now in MANUAL") == 2);  // was "driven again" (6 Dec log audit)
  CHECK(!has("fans_by"));
  // 8. fan 1 does not take the target: with Ftst at 1 it would stay in manual with a target that is not ours, and on automatic
  // nobody would drive it. All go back to Apple at once, with Ftst at 0; when the 30 s of the unlock are over they stay Apple's
  sim_tg_drop = 1; macos_takes(); wait_s(15);
  CHECK(!(MD(1) == 1 && ftst() == 1) && sim_unmanaged_max < 1 && logged("does not take the target") == 1);
  wait_s(30);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS does not give up the fans") == 2);
  sim_tg_drop = 0; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(1) == fan1_level(3200));
  // 9. macOS keeps taking them back (it happened with macOS 27 on M4 Pro): three times in 5 minutes they are retaken,
  // at the fourth they stay with it; after the 10 minutes it tries again
  wait_s(310);
  for (int i = 0; i < 3; i++) { macos_takes(); wait_s(12); CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1); }
  macos_takes(); wait_s(12);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS does not give up the fans") == 3);
  // (10 Dec 2026, review) taken back three times in 5 minutes (take_lost): the same pause, and the status says so
  left = st_num("\"fans_by_until\":") - st_num("\"updated\":");
  CHECK(has("}],\"fans_by\":\"macos\",\"fans_by_until\":") && left > 570 && left <= 600);
  wait_s(560);
  CHECK(MD(0) == 3 && has(BOTH_ERROR) && has("\"fans_by\":\"macos\""));
  wait_s(50);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && has(BOTH_OK) && !has("fans_by"));
  // 10. Mac sleep: fans given back and Ftst to 0 before sleeping; on wake they are retaken
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has("\"state\":\"asleep\""));
  sim_slept += 600; wait_s(12);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(20);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && logged("macOS does not give up the fans") == 3);
  // 11. quiet for a call: fans given back with Ftst to 0; max cooling unlocks and takes them at maximum, then gives
  // them back to macOS; at the end of quiet the curve unlocks again. Never a fan on automatic with Ftst at 1
  CHECK(!strcmp(ask("quiet 150"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && tg(0) == 0 && has("\"reason\":\"quiet\"") && has(BOTH_OK));
  sim_temp = 106; wait_s(25);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has("\"reason\":\"emergency\""));
  sim_temp = 77; wait_s(7);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has("\"reason\":\"quiet\"") && has("\"quiet\":{\"active\":true"));
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) >= 3200 && has("\"reason\":\"curve\"") && has(BOTH_OK));
  CHECK(sim_stray == 0 && sim_unmanaged_max < 1);
  // 11b. the way down one level at a time, once the process behind the heat is gone: at every step both fans are
  // ours (manual, Ftst at 1) with the level's target, and at the end they go back to macOS together with Ftst at 0
  sim_proc(0, "sim-build", 6); sim_temp = 97; wait_s(60);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has("\"reason\":\"process_busy\""));
  sim_proc(0, "sim-build", -1); sim_temp = 50;
  float steps[8] = {0}; int nsteps = 0, ours = 1;
  for (int i = 0; i < 60 && MD(0) == 1; i++) {
    wait_s(5);
    if (MD(0) != 1) break;
    ours &= MD(1) == 1 && ftst() == 1 && tg(1) == fan1_level(tg(0));  // each fan its own level: 6100 at the maximum
    if (nsteps < 8 && (!nsteps || steps[nsteps - 1] != tg(0))) steps[nsteps++] = tg(0);
  }
  CHECK(ours && nsteps == 5 && steps[0] == 5777 && steps[1] == 4800 && steps[2] == 4000 && steps[3] == 3200 && steps[4] == 2500);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && tg(0) == 0 && tg(1) == 0 && has("\"level\":0") && has(BOTH_OK));
  CHECK(sim_stray == 0 && sim_unmanaged_max < 1);
  sim_temp = 77; wait_s(70);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) >= 3200);
  // 12. stopped: all to Apple, and never a target written on a fan that macOS held
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_stray == 0 && has("\"state\":\"stopped\""));
  CHECK(sim_unmanaged_max < 1);
  // and in all of it Ftst was never cleared with a fan still in manual that nobody had tried to give back first
  CHECK(sim_order_bad == 0 && sim_recover_clears == 0);
}

// M4 laptop whose Ftst does not return to 0: the fans do not stay on automatic with Ftst at 1, where nobody drives
// them. They go back to manual at maximum and Ftst is retried every cycle.
static void test_stuck(pthread_t th) {
  wait_s(12); sim_temp = 77; wait_s(70);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  // 1. Apple profile with Ftst stuck: manual at maximum, in error, a single line in the log
  m4_to_apple(); sim_ftst_stuck = 1; wait_s(11);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has(BOTH_ERROR));
  // (10 Dec 2026) the status says so, with the Apple profile too: held at maximum, every fan held
  CHECK(has("}],\"fans_by\":\"max_held\",\"power_source\"") && !has("by_nobody") && has("\"profile\":\"apple\""));
  wait_s(60);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && ftst() == 1 && logged("Ftst does NOT return to 0") == 1);
  // 2. Ftst unblocks: on the next cycle the fans go back to macOS
  sim_ftst_stuck = 0; wait_s(6);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has(BOTH_OK) && logged("Ftst back to 0") == 1 && !has("fans_by"));
  // 3. macOS does not give up (fan 1 does not take the target) and Ftst is stuck: in the 10 minutes in which the fans
  // would be Apple's they stay in manual at maximum, and Ftst is retried every cycle
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  sim_ftst_stuck = 1; sim_tg_drop = 1; key_named("F1Md")->b[0] = 3; setf("F1Tg", 0);
  wait_s(45);
  // (It used to expect "macOS does not give up the fans" once here: the 30 s wait ran to its end and the 10-minute
  // pause started with Ftst stuck. Since F05 nothing but the hold at maximum runs while Ftst is stuck, so that wait
  // is dropped and its line never comes; the fan that cannot be held is named instead, F04.)
  CHECK(logged("macOS does not give up the fans") == 0 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && ftst() == 1);
  CHECK(logged("fan 1 is NOT held at maximum") >= 1);
  sim_tg_drop = 0;
  int writes = sim_smc_writes; wait_s(300);
  CHECK(sim_smc_writes - writes >= 50 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1);
  CHECK(has(BOTH_ERROR) && logged("Ftst does NOT return to 0") == 2);
  // (It used to expect the fans in error and no writes for a minute after Ftst gave way: they were in the 10-minute
  // pause. Without that pause they go back to macOS with no error and the curve takes them again the usual way.)
  sim_ftst_stuck = 0; wait_s(6);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has(BOTH_OK) && logged("Ftst back to 0") == 2);
  wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) == 3200 && has(BOTH_OK));
  // 4. stopped with Ftst stuck: better at maximum in manual than on automatic with nobody, and launchd restarts it
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  void *rc; sim_ftst_stuck = 1; stop = 1; pthread_join(th, &rc);
  CHECK(rc != NULL && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1);
  // (10 Dec 2026, review) the last status says it: stopped, the fans held at maximum (the app keeps the red card)
  CHECK(has("\"state\":\"stopped\"") && has("}],\"fans_by\":\"max_held\",") && !has("by_nobody"));
  CHECK(sim_unmanaged_max < 1);
  // Ftst cleared before the fans only where they were held at maximum (the stuck case), never in the usual handback
  CHECK(sim_order_bad == 0);
}

// 13" MacBook Pro M1: one fan, direct manual, no Ftst.
static void test_m1(pthread_t th) {
  // 1. start: a single fan in the state; it reads the E core and not the Th/Ts keys, the two Tg at 0 are off
  wait_s(12);
  CHECK(MD(0) == 0 && sim_smc_writes == 0 && has("\"fans\":[{\"by_apple\":false,\"error\":false}]") && !has("fans_by"));
  CHECK(has("\"reading\":51.0") && has("\"sensor\":\"Te3z\""));
  CHECK(logged("start: 1 fans, 10 chip sensors") == 1 && logged("mode in F0Md (now 0), without Ftst") == 1);
  // 2. at 80 °C: direct manual, and no target written while the fan was still Apple's
  sim_temp = 79; wait_s(65);
  CHECK(MD(0) == 1 && tg(0) == 3200 && sim_stray == 0 && logged("requesting unlock") == 0);
  // 3. Apple profile: the fan goes back to automatic and we clear the target (this SMC does not do it by itself).
  // (It used to be within the cycle. Now it comes down first, one level at a time: 20 s at 3200, 20 s at 2500.)
  CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 1 && tg(0) == 3200 && has("\"profile\":\"apple\"") && has("\"reason\":\"curve\""));
  wait_s(22);
  CHECK(MD(0) == 1 && tg(0) == 2500);
  wait_s(20);
  CHECK(MD(0) == 0 && tg(0) == 0 && has("\"reason\":\"apple\"") && sim_stray == 0);
  // 4. Apple spins it faster than the curve: it stays with Apple
  setf("F0Tg", 4000); CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(7);
  CHECK(MD(0) == 0 && tg(0) == 4000 && has("\"fans\":[{\"by_apple\":true,\"error\":false}]"));
  // 5. manual from the app at 50 %: halfway between minimum and maximum
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 1 && fabsf(tg(0) - 3488.5f) < 1 && sim_stray == 0);
  // 6. stopped: on automatic, target cleared; in the history the fan that does not exist stays at 0 rpm
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 0 && tg(0) == 0 && sim_stray == 0);
  uint32_t next, count; uint8_t *b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count);
  float f[6] = {0};
  if (b) memcpy(f, b + 32 + 8, 24);
  CHECK(b && count > 10 && f[3] == 0 && f[4] == 0);
}

// "m1-limits" (10 Dec 2026, review): the 13" M1 (one fan, no Ftst) with its maximum read as 65535 from the start, never
// plausible. Without Ftst a fan without plausible limits stays with Apple alone while the others are driven; here there
// is no other, so fancurve drives none, and the status says so for the whole Mac ("fans_by": "limits") as it does with
// Ftst. Until then it said nothing: the app showed "fancurve holds the fans at …" and "Manual: fans at 60%" with no fan
// driven.
static void test_m1_limits(pthread_t th) {
  wait_s(12);
  CHECK(MD(0) == 0 && sim_smc_writes == 0 && !has("fans_by"));  // level 0: fancurve is not asked to drive it
  sim_temp = 79; wait_s(65);
  CHECK(MD(0) == 0 && tg(0) == 0 && has("\"reason\":\"curve\""));
  CHECK(has("\"fans\":[{\"by_apple\":false,\"error\":true,\"no_limits\":true}],\"fans_by\":\"limits\",\"power_source\"") && !has("fans_by_until"));
  CHECK(!strcmp(ask("manual 60 0"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 0 && has("\"reason\":\"manual\"") && has("\"fans_by\":\"limits\""));
  CHECK(!strcmp(ask("auto"), "ok\n"));
  sim_temp = 106; wait_s(12);
  CHECK(MD(0) == 0 && has("\"reason\":\"emergency\"") && has("\"fans_by\":\"limits\""));
  sim_temp = 79; wait_s(12);
  // a plausible maximum: driven from the next cycle, and the status no longer says it
  setf("F0Mx", 5777); wait_s(12);
  CHECK(MD(0) == 1 && tg(0) >= 3200 && !has("fans_by") && has("\"fans\":[{\"by_apple\":false,\"error\":false}]"));
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 0 && tg(0) == 0 && sim_stray == 0);
}

static void capability(uint32_t token, uint32_t caps) {
  int before = sim_acks;
  if (sim_scheduled) sim_notice(NULL, &sim_connection, token, caps);
  CHECK(sim_acks == before + 1 && sim_token == token);
}

// MacBook Air: the fan keys do not exist. fancurve keeps running for sensors, history and processes.
static void test_air(pthread_t th) {
  // 1. start: no fans, no curve
  wait_s(12);
  CHECK(has("\"fans\":[]") && has("\"curve\":null") && has("\"reason\":\"apple\"") && has("\"reading\":50.0"));
  CHECK(logged("start: 0 fans") == 1 && logged("no fans (FNum missing or 0)") == 1);
  // 2. chip at 106 °C: no maximum, no writes; the history is written
  sim_temp = 106; wait_s(70);
  CHECK(sim_smc_writes == 0 && has("\"reason\":\"apple\"") && has("\"level\":0") && has("\"reading\":106.0") && !logged("maximum"));
  // A CPU-loss notice directly from DarkWake on a fanless Mac must never write the SMC.
  capability(43, 0);
  CHECK(sim_smc_writes == 0 && has("\"state\":\"asleep\""));
  sim_slept += 7;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(6);
  CHECK(!sim_smc_writes && has("\"state\":\"running\"") && !logged("an unannounced sleep"));
  // 3. manual is refused; choosing Apple still works
  CHECK(!strcmp(ask("manual 50 0"), "error no fans\n") && !strcmp(ask("profile ac apple"), "ok\n"));
  wait_s(7);
  CHECK(has("\"profile\":\"apple\"") && has("\"manual\":{\"active\":false"));
  // 4. the SMC was not ready at startup and the fans appear later: within a minute it finds them and the curve takes them
  sim_temp = 80; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); sim_no_fans = 0; wait_s(70);
  CHECK(logged("fans found: 2") == 1 && md(0) == 1 && md(1) == 1 && has(BOTH_OK) && has("\"reason\":\"curve\""));
  // 5. stopped without errors: launchd does not restart it
  void *rc; stop = 1; pthread_join(th, &rc);
  CHECK(rc == NULL && md(0) == 0 && md(1) == 0);
  uint32_t next, count;
  CHECK(load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count) && count > 20);
}

// A Mac with fans but without the mode key: no writes, they stay with Apple and show as errors.
static void test_nomode(pthread_t th) {
  sim_temp = 80; wait_s(80);
  CHECK(sim_smc_writes == 0 && has(BOTH_ERROR) && logged("fan mode key not found (neither F0md nor F0Md)") == 1);
  stop = 1; pthread_join(th, NULL);
  CHECK(sim_smc_writes == 0);
}

// The development Mac, if its SMC refused manual: there is no Ftst to try, the state shows them in error at once and
// after 30 s the fans stay with Apple. The target written before the mode does not stay there looking like Apple's.
static void test_refuse(pthread_t th) {
  sim_temp = 80; wait_s(20);
  CHECK(md(0) == 0 && has(BOTH_ERROR) && logged("waiting for macOS to give them up") >= 1 && logged("macOS does not give up") == 0);
  wait_s(30);
  CHECK(md(0) == 0 && md(1) == 0 && tg(0) == 0 && tg(1) == 0 && has(BOTH_ERROR) && logged("macOS does not give up the fans") == 1);
  CHECK(logged("requesting unlock") == 0 && logged("Apple keeps them higher") == 0);
  CHECK(has("\"fans_by\":\"macos\",\"fans_by_until\":"));  // (10 Dec 2026) no Ftst: the same pause, the same word
  sim_refuse = 0; CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(7);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) > 0 && has(BOTH_OK));
  // at maximum (105 °C) the 10-minute pause is never taken: it retries every cycle, with the state in error
  sim_refuse = 1; sim_temp = 106; wait_s(100);
  CHECK(md(0) == 0 && md(1) == 0 && has(BOTH_ERROR) && has("\"reason\":\"emergency\""));
  CHECK(!has("fans_by"));  // (10 Dec 2026) no pause at maximum: the writes fail and are tried every cycle, nothing more
  CHECK(logged("retrying in 10 minutes") == 1 && logged("retrying every cycle") == 1);
  int writes = sim_smc_writes; wait_s(60);
  CHECK(sim_smc_writes - writes >= 12 && sim_smc_writes - writes <= 80);
  sim_refuse = 0; wait_s(6);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && has(BOTH_OK));
  // maximum also interrupts a pause already taken
  sim_temp = 80; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(200);
  sim_refuse = 1; CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(50);
  CHECK(md(0) == 0 && logged("retrying in 10 minutes") == 2);
  sim_refuse = 0; sim_temp = 106; wait_s(12);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 5777);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// Sensors that stop answering halfway (the SMC gives 0): the reading fails and the fans go to maximum.
static void test_sensors(pthread_t th) {
  wait_s(12);
  CHECK(logged("live sensors 5 of 5") == 1 && has("\"reading\":50.0") && md(0) == 0);
  // 1. two of five at 0: more than half of before are left, the reading is valid
  sim_dead = 2; wait_s(22);
  CHECK(has("\"reading\":50.0") && has("\"failed_readings\":0") && md(0) == 0);
  // 2. three of five at 0: the hottest might be those. Failed reading, maximum, a single line in the log
  sim_dead = 3; wait_s(22);
  CHECK(has("\"reason\":\"sensors\"") && has("\"reading\":null") && md(0) == 1 && md(1) == 1 && tg(0) == 5777 && tg(1) == 6100);
  wait_s(60);
  CHECK(has("\"reason\":\"sensors\"") && logged("live sensors dropped") == 1);
  // 3. they come back
  sim_dead = 0; wait_s(22);
  CHECK(has("\"reading\":50.0") && has("\"reason\":\"curve\"") && md(0) == 0 && logged("live sensors back") == 1);
  // 4. sleep and wake (DarkWake, then full): the reference stays the same, no false alarm; and in DarkWake
  // the guard holds all the same
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 600; wait_s(12);
  CHECK(has("\"dark\":true") && has("\"reading\":50.0") && has("\"failed_readings\":0"));
  sim_dead = 3; wait_s(22);
  CHECK(has("\"dark\":true") && has("\"reason\":\"sensors\"") && md(0) == 1 && tg(0) == 5777);
  sim_dead = 0; on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(22);
  CHECK(has("\"dark\":false") && has("\"reading\":50.0") && md(0) == 0 && logged("live sensors dropped") == 2);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// With Ftst at 1 a fan no longer takes the target and stays in manual with the 0 left by fan_auto: the fans
// go straight back to Apple, never in manual at 0 for more than a cycle, and when the unlock is over they stay Apple's for the pause.
static void test_lowtg(pthread_t th) {
  wait_s(12); sim_temp = 77; wait_s(70);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  sim_tg_drop = 1; key_named("F1Md")->b[0] = 0; setf("F1Tg", 0);
  int low = 0;
  for (int i = 0; i < 40; i++) { wait_s(1); low += MD(1) == 1 && tg(1) < 1000 && ftst() == 1; }
  printf("lowtg: %d s in manual at 0 with Ftst at 1; now md %d %d ftst %d\n", low, MD(0), MD(1), ftst());
  CHECK(low <= 2 && logged("does not take the target") >= 1);
  CHECK(ftst() == 0 && MD(1) != 1 && logged("macOS does not give up the fans") == 1);
  stop = 1; pthread_join(th, NULL);
  // F16. the metric itself: 8 s with Ftst at 1 and a fan on automatic are counted even with no SMC call in them.
  // Before that it holds only what the test itself caused: fan 1 put on automatic, seen at the next 5 s cycle
  printf("lowtg: longest time with Ftst at 1 and a fan on automatic %.1f s\n", sim_unmanaged_max);
  CHECK(sim_unmanaged_max <= 5.5 && sim_order_bad == 0);
  key_named("Ftst")->b[0] = 1; key_named("F0Md")->b[0] = 0; sim_usleep(8000000);
  CHECK(sim_unmanaged_max >= 8 && sim_unmanaged_total >= 8);
}

// Quiet during calls ("quiet"): fans to Apple and automatic power mode as long as the app renews it; at the
// end everything goes back as it was. Aggressive profile with High Power set by hand on the charger, chip at 77 °C (4300 rpm).
// (8 Dec) quiet carries low_power_since, its Low Power step: null while it is not on
#define QUIET_OFF "\"quiet\":{\"active\":false,\"until\":null,\"low_power_since\":null}"
static int quiet_is(const char *reason, int ac, int battery) {
  char want[96];
  snprintf(want, sizeof want, "\"energy_mode\":{\"ac\":%d,\"battery\":%d,\"error\":null}", ac, battery);
  return has(want) && (snprintf(want, sizeof want, "\"reason\":\"%s\"", reason), has(want));
}
static const char *settings_file(void) { return read_file(SETTINGS_DIR "/settings"); }
static void test_quiet(void) {
  // 0. the starting situation
  sim_temp = 77; pm_set("2\n"); wait_s(12);
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(70);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 4300 && tg(1) == 4300 && quiet_is("curve", 2, 0));
  CHECK(has(QUIET_OFF) && strstr(settings_file(), "saved_powermode_ac=-1\n"));
  // 1. only an administrator, and only between 30 and 600 seconds
  set_unsigned(1);  // (5 Dec) it was "not an administrator": now who may change is Fan Monitor's code, whoever runs it
  CHECK(!strcmp(ask("quiet 150"), "error permission denied\n") && !strcmp(ask("quiet off"), "error permission denied\n"));
  set_unsigned(0);
  CHECK(!strcmp(ask("quiet 29"), "error bad value\n") && !strcmp(ask("quiet 601"), "error bad value\n"));
  CHECK(!strcmp(ask("quiet"), "error malformed\n") && !strcmp(ask("quiet off"), "ok\n"));  // off from off: nothing
  wait_s(4);
  CHECK(tg(0) == 4300 && has("\"quiet\":{\"active\":false") && logged("quiet") == 0);
  // 2. it starts: fans to Apple at once, High Power down to automatic mode, the previous one saved on disk before
  // changing it, with the call's mode next to it (8 Dec)
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && md(1) == 0 && quiet_is("quiet", 0, 0) && has("\"level\":0,\"curve_level\":3,\"target_rpm\":0,"));
  CHECK(has("\"quiet\":{\"active\":true,\"until\":18") && has("\"type\":\"quiet_on\"") && has("\"profile\":\"aggressive\""));
  CHECK(has("\"low_power_since\":null}") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":2,\"released\":false,\"mode\":0},"));
  CHECK(strstr(settings_file(), "profile_ac=aggressive\n") && strstr(status, "saved_powermode_ac=2\n") && strstr(status, "call_powermode_ac=0\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 0 saved:saved_powermode_ac=2 saved_powermode_battery=-1 call_powermode_ac=0 "));
  CHECK(read_file(RUN_DIR "/pm_ac")[0] == '0' && logged("quiet: power mode (ac) from High Power to Automatic until quiet ends") == 1);
  // (the line said "until the app renews it", the opposite of what happens; and since 8 Dec "automatic power mode"
  // is "power mode no higher than Automatic")
  CHECK(logged("quiet for a call: fans to Apple and power mode no higher than Automatic, for 150 s unless the app renews it") == 1);
  CHECK(logged("quiet for a call") == 1 && logged("(quiet: curve suspended)") == 1);
  // 3. renewed every 100 s: after 300 s it is still there (it would last 150), without restarting and without extra cycles
  for (int i = 0; i < 3; i++) { wait_s(100); CHECK(!strcmp(ask("quiet 150"), "ok\n")); }
  wait_s(4);
  CHECK(md(0) == 0 && quiet_is("quiet", 0, 0) && has("\"quiet\":{\"active\":true") && logged("quiet for a call") == 1);
  // 4. turned off by the app: the curve resumes and the mode goes back to the previous one, then forgotten
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 1 && tg(0) == 4300 && tg(1) == 4300 && quiet_is("curve", 2, 0) && has("\"type\":\"quiet_off\""));
  CHECK(has(QUIET_OFF) && strstr(settings_file(), "saved_powermode_ac=-1\n") && strstr(status, "call_powermode_ac=-1\n"));
  CHECK(read_file(RUN_DIR "/pm_ac")[0] == '2' && logged("quiet ended: everything goes back as it was") == 1);
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 1);
  // 5. the app dies and nobody renews: at expiry the daemon puts everything back by itself
  CHECK(!strcmp(ask("quiet 30"), "ok\n"));
  wait_s(26);
  CHECK(md(0) == 0 && quiet_is("quiet", 0, 0));
  wait_s(10);
  CHECK(md(0) == 1 && tg(0) == 4300 && quiet_is("curve", 2, 0) && has("\"quiet\":{\"active\":false"));
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\n") && logged("nobody renewed it") == 1);
  // 6. emergency in quiet: maximum until it drops below 100, then Apple again; quiet stays on. (8 Dec) The first
  // reading at 106 °C also puts the charger in Low Power (it used to stay Automatic: "energy_mode" ac 0 here and
  // below), with the call's Low Power on disk before pmset runs; Low Power stays when the chip cools, until quiet ends.
  // The ceiling still raises the fans on top of it
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  sim_temp = 106; wait_s(12);
  CHECK(md(0) == 1 && tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"emergency\"") && has("\"quiet\":{\"active\":true"));
  CHECK(has("\"energy_mode\":{\"ac\":1,") && has("\"low_power_since\":18") && has("\"by\":\"quiet\",\"after\":2,\"released\":false,\"mode\":1}"));
  CHECK(strstr(settings_file(), "saved_powermode_ac=2\n") && strstr(status, "call_powermode_ac=1\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 1 saved:saved_powermode_ac=2 saved_powermode_battery=-1 call_powermode_ac=1 "));
  CHECK(logged("quiet: reading 106.0 °C (Tp01, 100 °C or more): Low Power until quiet ends") == 1);
  CHECK(logged("quiet: power mode (ac) from Automatic to Low Power until quiet ends") == 1);
  sim_temp = 77; wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && quiet_is("quiet", 1, 0));
  // silent sensors in quiet: maximum until they come back
  sim_fail = 1; wait_s(17);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"sensors\"") && has("\"quiet\":{\"active\":true"));
  sim_fail = 0; wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && quiet_is("quiet", 1, 0) && logged("): Low Power until quiet ends") == 1);  // once a quiet
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  sim_temp = 50; wait_s(100); sim_temp = 77; wait_s(70);  // the average goes back to 77 °C
  CHECK(tg(0) == 4300 && quiet_is("curve", 2, 0) && has(QUIET_OFF) && strstr(settings_file(), "call_powermode_ac=-1\n"));
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 3);
  // 6b. (8 Dec) the average: at 92 °C it reaches 90 on the fifth reading (89.0 on the fourth), no reading reaches
  // 100, and Low Power comes from the average. Then the user sets High Power in System Settings: theirs, the step
  // lets go of that source, and at the end nothing is written over it
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(quiet_is("quiet", 0, 0) && has("\"low_power_since\":null}"));
  sim_temp = 92; wait_s(15);
  CHECK(quiet_is("quiet", 0, 0) && logged("(90 °C or more): Low Power until quiet ends") == 0);
  wait_s(15);
  CHECK(quiet_is("quiet", 1, 0) && has("\"low_power_since\":18") && logged("quiet: average 9") == 1);
  CHECK(logged("(90 °C or more): Low Power until quiet ends") == 1 && logged("(Tp01, 100 °C or more)") == 1);
  pm_set("2\n"); wait_s(65);
  CHECK(has("\"energy_mode\":{\"ac\":2,\"battery\":0,\"error\":null}") && has("\"low_power_since\":null}") && has("\"released\":true}"));
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\n") && strstr(status, "call_powermode_ac=-1\n") && md(0) == 0);
  CHECK(logged("power mode (ac): changed outside fancurve to powermode 2: left as it is") == 1);
  // the user turned the step down on the charger: the battery the Mac moves to does not inherit it (the chip is cool
  // here, so the step does not start there by its own reading either)
  sim_temp = 50; wait_s(50); CHECK(!strcmp(ask("quiet 150"), "ok\n")); wait_s(50); CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  sim_battery = 1; wait_s(7);
  CHECK(quiet_is("quiet", 2, 0) && has("\"power_source\":\"battery\"") && has("\"low_power_since\":null}"));
  sim_battery = 0; wait_s(7);
  CHECK(quiet_is("quiet", 2, 0) && logged("quiet: power mode (battery) from Automatic to Low Power") == 0);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  sim_temp = 50; wait_s(100); sim_temp = 77; wait_s(70);
  CHECK(tg(0) == 4300 && quiet_is("curve", 2, 0) && logged("quiet: power mode (ac) back to") == 3);
  // 6c. (8 Dec) one reading at 101 °C with the average far from 90: Low Power at once, a single reading is enough
  // (it only costs speed). Then per source: unplugged during the step, the battery (Automatic) gets Low Power too,
  // with its mode saved, and the charger gets High Power back; plugged in again, the opposite; at the end each
  // source has its own mode again
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  sim_temp = 101; wait_s(5); sim_temp = 77; wait_s(5);
  CHECK(quiet_is("quiet", 1, 0) && logged("quiet: reading 101.0 °C (Tp01, 100 °C or more): Low Power until quiet ends") == 1);
  CHECK(has("\"reason\":\"quiet\"") && md(0) == 0 && md(1) == 0);  // 101 once is not max cooling
  sim_battery = 1; wait_s(7);
  CHECK(quiet_is("quiet", 2, 1) && has("\"power_source\":\"battery\"") && has("\"low_power_since\":18"));
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\nsaved_powermode_battery=0\n") && strstr(status, "call_powermode_ac=-1\ncall_powermode_battery=1\n"));
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 4);
  CHECK(logged("quiet: power mode (battery) from Automatic to Low Power until quiet ends") == 1);
  sim_battery = 0; wait_s(7);
  CHECK(quiet_is("quiet", 1, 0) && strstr(settings_file(), "saved_powermode_ac=2\nsaved_powermode_battery=-1\n"));
  CHECK(strstr(status, "call_powermode_ac=1\ncall_powermode_battery=-1\n") && logged("quiet: power mode (battery) back to Automatic, the mode before quiet") == 1);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(quiet_is("curve", 2, 0) && has(QUIET_OFF) && strstr(settings_file(), "saved_powermode_ac=-1\nsaved_powermode_battery=-1\n"));
  CHECK(strstr(status, "call_powermode_ac=-1\ncall_powermode_battery=-1\n") && logged("quiet: power mode (ac) back to High Power") == 5);
  // 6d. (8 Dec) the step put Low Power on the charger and quiet ended, but the write that puts High Power back timed
  // out: macOS still has the call's Low Power, with the saved mode on disk. A quiet that starts in that minute does
  // not take it for the user's own: with a cool chip it goes back to Automatic, then to High Power at the end
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  sim_temp = 101; wait_s(5); sim_temp = 77; wait_s(5);
  CHECK(quiet_is("quiet", 1, 0) && has("\"low_power_since\":18"));
  fclose(fopen(RUN_DIR "/pm_hang_write", "w"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(8);
  CHECK(access(RUN_DIR "/pm_hang_write", F_OK) && has("\"energy_mode\":{\"ac\":1,") && has(QUIET_OFF));
  CHECK(strstr(settings_file(), "saved_powermode_ac=2\n") && strstr(status, "call_powermode_ac=1\n"));
  // (8 Dec) and the new quiet's own write of Automatic times out too: the leftover Low Power is still not the user's,
  // so the status keeps saying Automatic and the next read writes it again
  fclose(fopen(RUN_DIR "/pm_hang_write", "w"));
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(8);
  CHECK(access(RUN_DIR "/pm_hang_write", F_OK) && has("\"energy_mode\":{\"ac\":1,") && has("\"after\":2,\"released\":false,\"mode\":0}"));
  wait_s(65);
  CHECK(quiet_is("quiet", 0, 0) && has("\"low_power_since\":null}") && has("\"after\":2,\"released\":false,\"mode\":0}"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(5);
  CHECK(quiet_is("curve", 2, 0) && has(QUIET_OFF) && strstr(settings_file(), "saved_powermode_ac=-1\n") && strstr(status, "call_powermode_ac=-1\n"));
  // 6e. (8 Dec) the user turns the step down on the charger (High Power in System Settings) and unplugs before the next
  // read: the battery the Mac moves to does not inherit the step, whichever source is in use when the read sees it
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  sim_temp = 101; wait_s(5); sim_temp = 50; wait_s(5);
  CHECK(quiet_is("quiet", 1, 0) && has("\"low_power_since\":18"));
  pm_set("2\n"); sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && quiet_is("quiet", 2, 0) && has("\"low_power_since\":null}"));
  CHECK(logged("quiet: power mode (battery) from Automatic to Low Power") == 1);  // still only the one of 6c
  sim_battery = 0; wait_s(7);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  sim_temp = 77; wait_s(70);
  CHECK(quiet_is("curve", 2, 0) && has(QUIET_OFF) && strstr(settings_file(), "saved_powermode_ac=-1\nsaved_powermode_battery=-1\n"));
  // 7. charger unplugged in quiet (battery: moderate profile, Low Power set by hand): the charger goes straight
  // back as it was; the battery keeps its Low Power (8 Dec: a call never raises performance; it used to go to
  // Automatic with its mode saved), so nothing is saved for it; at the end the charger's mode comes back too
  pm_set_battery("1\n");
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(quiet_is("quiet", 0, 1) && strstr(settings_file(), "saved_powermode_ac=2\nsaved_powermode_battery=-1\n"));
  sim_battery = 1; wait_s(7);
  CHECK(md(0) == 0 && quiet_is("quiet", 2, 1) && has("\"power_source\":\"battery\"") && has("\"profile\":\"moderate\""));
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\nsaved_powermode_battery=-1\n") && has("\"low_power_since\":null}"));
  CHECK(has("\"battery\":{\"by\":\"quiet\",\"after\":1,\"released\":false,\"mode\":1}}"));
  sim_battery = 0; wait_s(7);  // and plugged back in: the opposite
  CHECK(quiet_is("quiet", 0, 1) && strstr(settings_file(), "saved_powermode_ac=2\nsaved_powermode_battery=-1\n"));
  sim_battery = 1; wait_s(7);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));  // ended on battery
  wait_s(4);
  CHECK(md(0) == 1 && tg(0) == 3200 && quiet_is("curve", 2, 1));
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\nsaved_powermode_battery=-1\n"));
  sim_battery = 0; pm_set_battery("0\n"); wait_s(7);
  // 8. profile changed in quiet (apple): saved, but while it lasts automatic applies and the fans are Apple's;
  // afterwards the new profile applies, and the previous energy mode comes back
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(!strcmp(ask("profile ac apple"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && has("\"profile\":\"apple\"") && has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  CHECK(has("\"quiet\":{\"active\":true") && strstr(settings_file(), "profile_ac=apple\n") && strstr(status, "saved_powermode_ac=2\n"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(quiet_is("apple", 2, 0) && strstr(settings_file(), "saved_powermode_ac=-1\n"));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(4);
  CHECK(tg(0) == 4300 && quiet_is("curve", 2, 0) && strstr(settings_file(), "saved_powermode_ac=-1\n"));
  // 9. mode changed by hand during the call. It used to be: not fought, "powermode 0 not in effect" in the state, and
  // at the end the mode from before the call came back over the user's. Now the hand change is the user's choice:
  // the call lets go of that source (released), no error, nothing left to put back, and at the end it stays
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  pm_set("1\n"); wait_s(65);
  CHECK(has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}") && read_file(RUN_DIR "/pm_ac")[0] == '1');
  CHECK(strstr(settings_file(), "saved_powermode_ac=-1\n") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":1,\"released\":true},"));
  CHECK(md(0) == 0 && has("\"reason\":\"quiet\"") && !strcmp(ask("quiet off"), "ok\n"));  // the fans part of the call goes on
  wait_s(4);
  CHECK(quiet_is("curve", 1, 0) && strstr(settings_file(), "saved_powermode_ac=-1\n") && read_file(RUN_DIR "/pm_ac")[0] == '1');
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));  // back to High Power for what follows
  wait_s(4);
  CHECK(quiet_is("curve", 2, 0) && has("\"energy_override\":{\"ac\":null,\"battery\":null}"));
  // 10. manual in quiet: suspended, not off; it resumes at the end
  CHECK(!strcmp(ask("manual 50 0"), "ok\n"));
  wait_s(3);
  CHECK(fabsf(tg(0) - 3488.5f) < 1 && !strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && md(1) == 0 && quiet_is("quiet", 0, 0) && has("\"manual\":{\"active\":true,\"percent\":50"));
  CHECK(logged("(quiet: manual suspended)") == 1 && !strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(fabsf(tg(0) - 3488.5f) < 1 && quiet_is("manual", 2, 0) && !strcmp(ask("auto"), "ok\n"));
  wait_s(4);
  // 11. Power Nap in quiet: the curve drives, and a renewal from the app does not remove DarkWake
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 20; wait_s(12);
  CHECK(has("\"dark\":true") && has("\"quiet\":{\"active\":true") && md(0) == 1 && tg(0) == 4300 && has("\"reason\":\"curve\""));
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(7);
  CHECK(has("\"dark\":true") && md(0) == 1 && tg(0) == 4300);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false") && md(0) == 0 && quiet_is("quiet", 0, 0));
  // long sleep: at wake the time has run out and everything goes back as it was. (8 Dec) It sleeps in quiet's Low
  // Power, and High Power comes back all the same
  sim_temp = 101; wait_s(5); sim_temp = 77; wait_s(5);
  CHECK(quiet_is("quiet", 1, 0) && strstr(settings_file(), "saved_powermode_ac=2\n") && strstr(status, "call_powermode_ac=1\n"));
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 600; wait_s(12);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(12);
  CHECK(has("\"quiet\":{\"active\":false") && md(0) == 1 && tg(0) == 4300 && quiet_is("curve", 2, 0));
  CHECK(logged("nobody renewed it") == 2 && strstr(settings_file(), "saved_powermode_ac=-1\n"));
  // 12. the daemon dies in the middle of a call (the process exits without stopping): the mode to restore stays on disk.
  // (8 Dec) It dies in quiet's Low Power, with call_powermode_ac=1 next to the saved High Power: quiet2 checks that
  // the restart does not take that Low Power for the user's choice (the old rule adopted any mode but Automatic)
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(quiet_is("quiet", 0, 0) && strstr(settings_file(), "saved_powermode_ac=2\n") && read_file(RUN_DIR "/pm_ac")[0] == '0');
  sim_temp = 101; wait_s(5); sim_temp = 77; wait_s(5);
  CHECK(quiet_is("quiet", 1, 0) && strstr(settings_file(), "saved_powermode_ac=2\n") && strstr(status, "call_powermode_ac=1\n"));
  printf("quiet: %d checks, %d failed\n", checks, failures);
  fflush(stdout);
  _exit(failures != 0);
}
// The restart afterwards: no quiet, the mode from before the call restored from disk. Then stopped in quiet.
static void test_quiet2(pthread_t th) {
  struct stat sb;
  sim_temp = 77; wait_s(12);
  CHECK(has(QUIET_OFF) && has("\"profile\":\"aggressive\"") && quiet_is("curve", 2, 0));
  CHECK(md(0) == 1 && tg(0) == 4300 && strstr(settings_file(), "saved_powermode_ac=-1\n") && read_file(RUN_DIR "/pm_ac")[0] == '2');
  // (6 Dec, log audit, E02) macOS has the call's mode: the mode saved before the call goes back, and the log says why.
  // (8 Dec) That mode is the call's Low Power (it was Automatic): recognized from call_powermode_ac, not adopted
  CHECK(logged("power mode (ac) at start: macOS has powermode 1: putting back powermode 2, saved before a call") == 1);
  // (user_powermode_ac=2 is the choice of point 9; adopted, the Low Power would have replaced it)
  CHECK(logged("adopted as the choice") == 0 && strstr(settings_file(), "user_powermode_ac=2\n") && strstr(status, "call_powermode_ac=-1\n"));
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 13);  // 12 in the quiet scenario
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && quiet_is("quiet", 0, 0) && strstr(settings_file(), "saved_powermode_ac=2\n"));
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"state\":\"stopped\"") && has("\"quiet\":{\"active\":false") && has("\"energy_mode\":{\"ac\":2,"));
  CHECK(read_file(RUN_DIR "/pm_ac")[0] == '2' && strstr(settings_file(), "saved_powermode_ac=-1\n"));
  CHECK(logged("stopped in quiet") == 1 && stat(RUN_DIR "/fancurve.sock", &sb) != 0);
  // the events of the two starts: the beginning (8) and the end (9) of quiet, with 1 when it expired by itself
  uint32_t next, count; uint8_t *b = load_ring("events.ring", "FTEV", 16, 4096, &next, &count);
  int on = 0, off = 0, expired = 0;
  for (uint32_t i = 0; b && i < count; i++) {
    const uint8_t *r = b + 32 + i * 16;
    CHECK(u32(r + 8) == i + 1 && r[12] < 10);
    on += r[12] == 8; off += r[12] == 9; expired += r[12] == 9 && r[14] == 1;
  }
  printf("quiet: %d starts, %d ends (%d by expiry)\n", on, off, expired);
  // the quiet of point 12 has no end: the daemon died. (8 Dec) Five more since points 6b, 6c, 6d and 6e: it was 10 and 9
  CHECK(on == 15 && off == 14 && expired == 2);
}

// Energy commands, call overrides and changes made directly in macOS.
static int pm_is(char ac, char battery) { return read_file(RUN_DIR "/pm_ac")[0] == ac && read_file(RUN_DIR "/pm_batt")[0] == battery; }
static int keys_are(const char *saved_ac, const char *saved_battery, const char *user_ac, const char *user_battery) {
  char want[160];
  snprintf(want, sizeof want, "saved_powermode_ac=%s\nsaved_powermode_battery=%s\nuser_powermode_ac=%s\nuser_powermode_battery=%s\n",
           saved_ac, saved_battery, user_ac, user_battery);
  return strstr(settings_file(), want) != NULL;
}
static size_t pm_sets(void) { return strlen(read_file(RUN_DIR "/pm_log")); }
static void test_energy(void) {
  static const char *FREE = "\"energy_override\":{\"ac\":null,\"battery\":null}";
  // 0. the starting situation: moderate profile, High Power set by hand on the charger, automatic on battery
  sim_temp = 50; pm_set("2\n"); wait_s(12);
  CHECK(quiet_is("curve", 2, 0) && has(FREE) && pm_sets() == 0);
  // 1. only an administrator; a source and one of pmset's three numbers
  set_unsigned(1);  // (5 Dec) it was "not an administrator": now a program that is not Fan Monitor
  CHECK(!strcmp(ask("energy-mode ac 1"), "error permission denied\n") && !strcmp(ask("energy-mode all 0"), "error permission denied\n"));
  set_unsigned(0);
  CHECK(!strcmp(ask("energy-mode"), "error malformed\n") && !strcmp(ask("energy-mode ac"), "error malformed\n"));
  CHECK(!strcmp(ask("energy-mode usb 1"), "error unknown power source\n") && !strcmp(ask("energy-mode ac 3"), "error bad value\n"));
  CHECK(!strcmp(ask("energy-mode ac high"), "error bad value\n"));
  wait_s(4);
  CHECK(pm_is('2', '0') && pm_sets() == 0 && !strstr(settings_file(), "user_powermode"));  // nothing asked, nothing written
  // 2. nobody owns the source: the mode is set at once, checked, and nothing stays to put back
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('1', '0') && quiet_is("curve", 1, 0) && has(FREE) && keys_are("-1", "-1", "1", "-1"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 1 ") && !strstr(status, "-b powermode") && logged("power mode chosen for the charger: powermode 1") == 1);
  CHECK(!strcmp(ask("energy-mode battery 2"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('1', '2') && quiet_is("curve", 1, 2) && keys_are("-1", "-1", "1", "2"));
  size_t sets = pm_sets();
  CHECK(!strcmp(ask("energy-mode all 0"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && keys_are("-1", "-1", "0", "0") && strstr(read_file(RUN_DIR "/pm_log") + sets, "-c powermode 0 ") && strstr(status + sets, "-b powermode 0 "));
  sets = pm_sets();
  CHECK(!strcmp(ask("energy-mode all 0"), "ok pending\n"));  // already there: pmset is not called
  wait_s(4);
  CHECK(pm_sets() == sets && keys_are("-1", "-1", "0", "0"));
  // Keep the first writer alive after it changes the setting, then replace queued targets on both sources.
  fclose(fopen(RUN_DIR "/pm_hold_write", "w"));
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  for (int n = 0; n < 1000 && !pm_is('1', '0'); n++) usleep(1000);
  CHECK(pm_is('1', '0') && has("\"energy_mode_pending\":{\"ac\":1,"));
  CHECK(!strcmp(ask("energy-mode all 2"), "ok pending\n"));
  CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
  CHECK(!strcmp(ask("energy-mode battery 1"), "ok pending\n"));
  CHECK(has("\"energy_mode_pending\":{\"ac\":0,\"battery\":1}"));
  unlink(RUN_DIR "/pm_hold_write");
  for (int n = 0; n < 1000 && !pm_is('0', '1'); n++) usleep(1000);
  wait_s(1);
  CHECK(pm_is('0', '1') && keys_are("-1", "-1", "0", "1"));
  CHECK(!strstr(read_file(RUN_DIR "/pm_log") + sets, "powermode 2") && logged("changed outside fancurve") == 0);
  CHECK(!strcmp(ask("energy-mode battery 0"), "ok pending\n")); wait_s(1);
  sets = pm_sets();
  // Every profile leaves the confirmed choice alone, including after a minute's read.
  CHECK(!strcmp(ask("profile ac apple"), "ok\n"));
  wait_s(65);
  CHECK(pm_sets() == sets && keys_are("-1", "-1", "0", "0") && has(FREE));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  // 4. a Mac that has no High Power (pmset refuses 2), nobody owning the source: the mode stays, the state says why
  CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
  wait_s(4);
  fclose(fopen(RUN_DIR "/pm_no2", "w"));
  CHECK(pm_is('0', '0') && !strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && keys_are("-1", "-1", "0", "0") && has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":\"powermode 2 not in effect on ac\"}"));
  wait_s(65);
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}") && logged("power mode: back to normal") == 1);
  unlink(RUN_DIR "/pm_no2");
  // 6. a call owns the source in use only: "all" waits on the charger and is set at once on the battery
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('2', '0') && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && keys_are("2", "-1", "2", "0") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":2,\"released\":false,\"choice\":2,\"mode\":0},\"battery\":null}"));
  // (8 Dec) Low Power chosen during the call holds during it too, since a call never raises performance: the charger
  // gets it at once and shows it pending (it used to wait for the end of the call, Automatic until then)
  CHECK(!strcmp(ask("energy-mode all 1"), "ok pending\n"));
  CHECK(has("\"by\":\"quiet\",\"after\":1") && has("\"energy_mode_pending\":{\"ac\":1"));
  wait_s(4);
  CHECK(pm_is('1', '1') && keys_are("2", "-1", "1", "1") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":1,\"released\":false,\"choice\":1,\"mode\":1},\"battery\":null}"));
  // the charger is unplugged during the call: the charger keeps its choice, now confirmed, and the battery keeps its
  // Low Power (8 Dec; it used to go to Automatic with its own mode saved)
  sim_battery = 1; wait_s(7);
  CHECK(pm_is('1', '1') && keys_are("-1", "-1", "1", "1") && has("\"energy_override\":{\"ac\":null,\"battery\":{\"by\":\"quiet\",\"after\":1,\"released\":false,\"choice\":1,\"mode\":1}}"));
  // High Power chosen for the battery during the call waits for its end: the call keeps the Low Power it found
  CHECK(!strcmp(ask("energy-mode battery 2"), "ok pending\n") && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('1', '1') && keys_are("-1", "-1", "1", "2"));
  // plugged back in: the battery gets its choice, the charger keeps its Low Power with nothing saved (8 Dec; it used
  // to go to automatic with the mode chosen before saved)
  sim_battery = 0; wait_s(7);
  CHECK(pm_is('1', '2') && keys_are("-1", "-1", "1", "2") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":1,\"released\":false,\"choice\":1,\"mode\":1},\"battery\":null}"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('1', '2') && keys_are("-1", "-1", "1", "2") && has(FREE));
  // 7c. during a call: Automatic is no longer forced on that source for the rest of the call. A choice that was
  // waiting is dropped too (the hand change came later), and unplugging and plugging back does not force it again
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('2', '2') && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '2') && !strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "1", "2"));  // (8 Dec) Low Power at once: it was pm_is('0', '2')
  pm_set("2\n"); wait_s(65);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "-1", "2") && has("\"energy_mode\":{\"ac\":2,\"battery\":2,\"error\":null}"));
  CHECK(has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":2,\"released\":true},\"battery\":null}") && has("\"reason\":\"quiet\""));
  sim_battery = 1; wait_s(7);
  CHECK(pm_is('2', '0') && keys_are("-1", "2", "-1", "2") && has("\"energy_override\":{\"ac\":null,\"battery\":{\"by\":\"quiet\",\"after\":2,\"released\":false,\"choice\":2,\"mode\":0}}"));
  sim_battery = 0; wait_s(7);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "-1", "2") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":2,\"released\":true},\"battery\":null}"));
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));  // a renewal is not a new call
  wait_s(65);
  CHECK(pm_is('2', '2') && has("\"released\":true") && !strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "-1", "2") && has(FREE));
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));  // a new call owns its source again
  wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "-1", "2") && has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":2,\"released\":false,\"mode\":0},"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  // 7d. pmset refuses Automatic for the call (the state says so), then the user changes the mode: theirs all the same
  fclose(fopen(RUN_DIR "/pm_refuse", "w"));
  CHECK(pm_is('2', '2') && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("2", "-1", "-1", "2") && has("\"error\":\"powermode 0 not in effect on ac\""));
  wait_s(65);  // a re-read that finds the same refused mode is not a change
  CHECK(keys_are("2", "-1", "-1", "2") && has("\"released\":false"));
  unlink(RUN_DIR "/pm_refuse");
  pm_set("1\n"); wait_s(65);
  CHECK(pm_is('1', '2') && keys_are("-1", "-1", "-1", "2") && has("\"energy_mode\":{\"ac\":1,\"battery\":2,\"error\":null}") && has("\"released\":true"));
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('1', '2') && has(FREE));
  // 7e. a mode changed just before a call starts is the mode found, not a choice against the call
  pm_set("2\n");
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "-1", "2") && has("\"released\":false") && !strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "-1", "2"));
  // Only the two external changes during a call were classified as external.
  CHECK(logged("changed outside fancurve") == 2);
  // 8. the daemon dies in the middle of a call with a choice waiting: both modes are on disk. (8 Dec) A call no longer
  // lowers Low Power, so the call starts from the High Power found here (it was Low Power chosen first, saved as 1)
  CHECK(pm_is('2', '2') && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "2", "2") && strstr(settings_file(), "pending_powermode_ac=1\n"));
  printf("energy: %d checks, %d failed\n", checks, failures);
  fflush(stdout);
  _exit(failures != 0);
}
// The restart afterwards: no call any more, so the choice that was waiting is set (not the mode from before the call).
// Then stopped in a call with another choice waiting: that one is set on the way out.
static void test_energy2(pthread_t th) {
  wait_s(12);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2") && has("\"energy_override\":{\"ac\":null,\"battery\":null}"));
  // (6 Dec, log audit, E02) the first read after the restart says it kept the user's choice, and why
  CHECK(logged("power mode (ac) at start: macOS has powermode 0: the choice powermode 2 was not confirmed before the stop: writing it") == 1);
  CHECK(has(QUIET_OFF) && !strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "2", "2") && !strcmp(ask("energy-mode all 1"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('1', '1') && keys_are("2", "-1", "1", "1"));  // (8 Dec) Low Power at once on the charger too: it was '0'
  stop = 1; pthread_join(th, NULL);
  CHECK(pm_is('1', '1') && keys_are("-1", "-1", "1", "1") && has("\"state\":\"stopped\"") && has("\"energy_mode\":{\"ac\":1,\"battery\":1,"));
  CHECK(logged("stopped in quiet") == 1 && md(0) == 0 && md(1) == 0);
}

// A choice made in a call survives an incomplete read. An external change just before release wins.
// (8 Dec) A choice of Low Power made in a call holds during it too, and a call no longer lowers Low Power: the steps
// below that relied on a choice waiting for the end, or on the call's Automatic, choose High Power (it was Low Power,
// so the second call started from it), or Automatic after Low Power.
static void test_release(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("energy-mode battery 2"), "ok pending\n")); wait_s(4);
  CHECK(!strcmp(ask("quiet 600"), "ok\n") && !strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  fclose(fopen(RUN_DIR "/pm_noline", "w")); wait_s(65);
  CHECK(keys_are("-1", "-1", "2", "2"));
  unlink(RUN_DIR "/pm_noline"); wait_s(65);
  CHECK(pm_is('0', '2') && !strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2"));
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "2", "2"));
  fclose(fopen(RUN_DIR "/pm_noline", "w")); wait_s(65);
  CHECK(has("\"energy_mode\":{\"ac\":-1,") && keys_are("2", "-1", "2", "2"));
  pm_set("2\n"); unlink(RUN_DIR "/pm_noline");
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "-1", "2"));
  CHECK(logged("power mode (ac): changed outside fancurve to powermode 2") == 1);
  // A refused user choice on call exit falls back to the snapshot. If that too is refused,
  // keep it on disk and retry after the next periodic read. (8 Dec) The choice refused is Automatic, made after a
  // choice of Low Power that the call keeps until it ends (it was Low Power, which now holds during the call)
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && !strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('1', '2') && logged("quiet: power mode (ac) from Automatic to Low Power, the choice made in the app") == 1);
  CHECK(logged("to Low Power until quiet ends") == 0 && !strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "0", "2"));
  fclose(fopen(RUN_DIR "/pm_refuse", "w"));
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "2", "2") && has("powermode 0 not in effect on ac"));
  CHECK(logged("quiet: power mode (ac) back to Automatic, the choice made meanwhile") == 1);
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 1);
  unlink(RUN_DIR "/pm_refuse"); wait_s(65);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2") && has("\"error\":null"));
  stop = 1; pthread_join(th, NULL);
}
static void test_release2(pthread_t th) {
  wait_s(12);
  size_t writes = pm_sets();
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2"));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(65);
  CHECK(pm_sets() == writes && pm_is('2', '2'));
  stop = 1; pthread_join(th, NULL);
}

static void term(pthread_t th);
static void choice_old_settings(void) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  if (f) {
    fputs("profile_ac=low-power\nprofile_battery=high-power\nkeep_awake=1\nsaved_powermode_ac=0\nsaved_powermode_battery=0\n"
          "user_powermode_ac=2\nuser_powermode_battery=-1\n", f);
    fclose(f);
  }
  pm_set("1\n"); pm_set_battery("2\n");
}
static void test_choice(pthread_t th) {
  wait_s(12);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2"));
  CHECK(has("\"profile_ac\":\"apple\",\"profile_battery\":\"apple\""));
  CHECK(strstr(settings_file(), "profile_ac=apple\nprofile_battery=apple\n"));
  CHECK(!strstr(read_file(RUN_DIR "/pm_log"), "-b powermode"));  // migration alone never writes the hardware
  size_t writes = pm_sets(); wait_s(65);
  CHECK(writes == pm_sets());
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "2", "2"));
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "1", "2"));  // (8 Dec) Low Power holds during the call too: it was '0'
  term(th);
  CHECK(pm_is('1', '2') && keys_are("-1", "-1", "1", "2") && md(0) == 0);
}
static void test_choice2(pthread_t th) {
  size_t writes = pm_sets(); wait_s(12);
  CHECK(writes == pm_sets() && pm_is('1', '2'));
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(4);
  CHECK(writes == pm_sets() && keys_are("-1", "-1", "1", "2"));
  pm_set("0\n"); wait_s(65);
  CHECK(writes == pm_sets() && keys_are("-1", "-1", "0", "2"));
  term(th);
  CHECK(writes == pm_sets() && pm_is('0', '2'));
}

// A Mac without High Power ("lowpower", 9 Dec 2026). macOS has no powermode there, only lowpowermode (0 Automatic,
// 1 Low Power), as on the maintainer's 16" M1 Pro with macOS 27.2: the fake pmset with pm_low prints only that, and
// refuses a write with any other key or a 2. fancurve used to find no mode at all there ("no powermode for ac"): the
// app's menu was grey and a call lowered nothing. Now the same rules run through lowpowermode. The settings hold two
// High Powers from before the first read: a choice queued for the charger (an energy-mode 2 accepted while nothing was
// known yet), and on the battery a retired High Power profile of an older version, which migrates to a confirmed one.
static void lowpower_fixture(void) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  if (f) { fputs("profile_ac=moderate\nprofile_battery=high-power\nkeep_awake=1\nuser_powermode_ac=2\npending_powermode_ac=1\n", f); fclose(f); }
}
static void test_lowpower(pthread_t th) {
  static const char *FREE = "\"energy_override\":{\"ac\":null,\"battery\":null}";
  static const char *NO_HIGH = "\"energy_high_power\":{\"ac\":false,\"battery\":false}";
  static const char *IN_PLACE = "powermode 2 (High Power) is not on this Mac: Automatic in its place, in effect";
  // 0. the first read finds lowpowermode on both sources and says so once each. Both High Powers are planned as
  // Automatic, which macOS has: nothing is written, and the settings keep them (review, 9 Dec: the first version
  // dropped them, and made the mode macOS had the choice). The one that was waiting is settled as Automatic, and the
  // status says why, in the words the app shows ("This Mac has no High Power Mode."); the start lines say it too
  wait_s(12);
  CHECK(has(NO_HIGH) && has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":\"no high power on ac\"}"));
  CHECK(pm_sets() == 0 && keys_are("-1", "-1", "2", "2") && strstr(settings_file(), "pending_powermode_ac=0\npending_powermode_battery=0\n"));
  CHECK(strstr(status, "profile_battery=apple\n"));
  CHECK(logged("power mode (ac): this Mac has no High Power: lowpowermode, Automatic or Low Power") == 1);
  CHECK(logged("power mode (battery): this Mac has no High Power: lowpowermode, Automatic or Low Power") == 1);
  char line[200];
  snprintf(line, sizeof line, "power mode (ac) at start: macOS has powermode 0: %s", IN_PLACE);
  CHECK(logged(line) == 1);
  snprintf(line, sizeof line, "power mode (battery) at start: macOS has powermode 0: %s", IN_PLACE);
  CHECK(logged(line) == 1 && logged("the choice, in effect") == 0);
  CHECK(logged("power mode: no high power on ac") == 1 && logged("no powermode for") == 0 && logged("not in effect") == 0);
  wait_s(65);  // the next read: the error is over, and the kind of Mac is not said again
  CHECK(quiet_is("curve", 0, 0) && has(NO_HIGH) && has(FREE) && pm_sets() == 0 && logged("this Mac has no High Power: ") == 2);
  CHECK(logged("power mode: back to normal after 1 passes with errors") == 1 && keys_are("-1", "-1", "2", "2"));
  // 1. High Power cannot be chosen: refused, nothing saved or queued, nothing written. A program that is not Fan
  // Monitor is refused before that, as everywhere
  CHECK(!strcmp(ask("energy-mode ac 2"), "error no high power\n") && !strcmp(ask("energy-mode all 2"), "error no high power\n"));
  CHECK(!strcmp(ask("energy-mode battery 2"), "error no high power\n") && !strcmp(ask("energy-mode ac 3"), "error bad value\n"));
  set_unsigned(1);
  CHECK(!strcmp(ask("energy-mode ac 1"), "error permission denied\n") && !strcmp(ask("energy-mode ac 2"), "error permission denied\n"));
  set_unsigned(0);
  wait_s(4);
  CHECK(pm_sets() == 0 && keys_are("-1", "-1", "2", "2") && has("\"energy_mode_pending\":{\"ac\":null,\"battery\":null}"));
  CHECK(logged("power mode chosen") == 0);
  // 2. Low Power chosen for the charger: written with lowpowermode, read back, confirmed
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('1', '0') && quiet_is("curve", 1, 0) && has(FREE) && keys_are("-1", "-1", "1", "2"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c lowpowermode 1 saved:") && !strstr(status, "-c powermode") && !strstr(status, "-b "));
  CHECK(logged("power mode chosen for the charger: powermode 1") == 1);
  // 3. a call during Low Power: a call never raises it, so it stays and nothing is written; a hot chip has nothing
  // more to lower; nothing at the end either
  size_t sets = pm_sets();
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('1', '0') && pm_sets() == sets && quiet_is("quiet", 1, 0) && keys_are("-1", "-1", "1", "2"));
  CHECK(has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":1,\"released\":false,\"choice\":1,\"mode\":1},\"battery\":null}"));
  sim_temp = 101; wait_s(7);
  CHECK(pm_sets() == sets && has("\"low_power_since\":null}") && logged("Low Power until quiet ends") == 0);
  sim_temp = 50;
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('1', '0') && pm_sets() == sets && quiet_is("curve", 1, 0) && has(FREE));
  // 4. Automatic chosen, then a call and a hot chip: the call's Low Power step, written with lowpowermode, the mode
  // found saved on disk with the call's before pmset runs; the end of the call puts Automatic back
  CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && keys_are("-1", "-1", "0", "2") && strstr(read_file(RUN_DIR "/pm_log") + sets, "-c lowpowermode 0 saved:"));
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  sets = pm_sets();
  CHECK(pm_is('0', '0') && quiet_is("quiet", 0, 0) && keys_are("-1", "-1", "0", "2"));
  sim_temp = 101; wait_s(7);
  CHECK(pm_is('1', '0') && has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}") && has("\"low_power_since\":18"));
  CHECK(keys_are("0", "-1", "0", "2") && strstr(status, "call_powermode_ac=1\n"));
  CHECK(has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":0,\"released\":false,\"choice\":0,\"mode\":1},\"battery\":null}"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log") + sets, "-c lowpowermode 1 saved:saved_powermode_ac=0 saved_powermode_battery=-1 call_powermode_ac=1 "));
  CHECK(logged("quiet: reading 101.0 °C (Tp01, 100 °C or more): Low Power until quiet ends") == 1);
  CHECK(logged("quiet: power mode (ac) from Automatic to Low Power until quiet ends") == 1);
  sim_temp = 50;
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && quiet_is("curve", 0, 0) && keys_are("-1", "-1", "0", "2") && strstr(settings_file(), "call_powermode_ac=-1\n"));
  CHECK(logged("quiet: power mode (ac) back to Automatic, the mode before quiet") == 1);
  // 5. Low Power turned off in System Settings while the call holds it: the source is released for the rest of the
  // call, the step ends there, the choice goes, and nothing is put back at the end
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  sim_temp = 101; wait_s(7);
  CHECK(pm_is('1', '0') && keys_are("0", "-1", "0", "2"));
  sim_temp = 50;
  pm_set("0\n"); wait_s(65);
  CHECK(pm_is('0', '0') && keys_are("-1", "-1", "-1", "2") && has("\"released\":true") && has("\"low_power_since\":null}"));
  CHECK(logged("power mode (ac): changed outside fancurve to powermode 0: left as it is") == 1);
  sets = pm_sets();
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(pm_is('0', '0') && pm_sets() == sets && has(FREE));
  // 6. stopped during a new call's Low Power: the stop puts Automatic back with lowpowermode before it exits
  CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  wait_s(4);
  sim_temp = 101; wait_s(7);
  CHECK(pm_is('1', '0') && keys_are("0", "-1", "-1", "2") && strstr(status, "call_powermode_ac=1\n"));
  sim_temp = 50;
  sets = pm_sets();
  term(th);
  CHECK(pm_is('0', '0') && keys_are("-1", "-1", "-1", "2") && strstr(status, "call_powermode_ac=-1\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log") + sets, "-c lowpowermode 0 saved:") && !strstr(status, "-c powermode") && !strstr(status, "-b "));
  CHECK(logged("stopped in quiet: restoring the previous power mode") == 1 && has("\"state\":\"stopped\"") && md(0) == 0 && md(1) == 0);
  CHECK(logged("lowpowermode 2") == 0 && logged("no powermode for") == 0 && logged("no high power on ac") == 1);  // step 0's only
}
// The restart afterwards: the stop left nothing to do, so the first read writes nothing. Low Power chosen for the
// battery, then turned off in System Settings, which the choice follows; a stop with nothing to put back.
static void test_lowpower2(pthread_t th) {
  size_t sets = pm_sets();
  wait_s(12);
  CHECK(pm_sets() == sets && quiet_is("curve", 0, 0) && has("\"energy_high_power\":{\"ac\":false,\"battery\":false}"));
  // The battery's High Power, kept on disk and Automatic here: one line per start that says so (review, 9 Dec: this
  // expected "the choice, in effect" for the Automatic the first version had put in its place, a line that did not
  // say the High Power was gone)
  CHECK(logged("power mode (battery) at start: macOS has powermode 0: powermode 2 (High Power) is not on this Mac: Automatic in its place, in effect") == 2);
  CHECK(logged("power mode (ac) at start: macOS has powermode 0: no choice made: left as it is") == 1 && keys_are("-1", "-1", "-1", "2"));
  CHECK(logged("power mode (ac): this Mac has no High Power") == 2 && logged("power mode (battery): this Mac has no High Power") == 2);
  CHECK(!strcmp(ask("energy-mode battery 1"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('0', '1') && keys_are("-1", "-1", "-1", "1") && strstr(read_file(RUN_DIR "/pm_log") + sets, "-b lowpowermode 1 saved:"));
  sets = pm_sets();
  pm_set_battery("0\n"); wait_s(65);
  CHECK(pm_sets() == sets && keys_are("-1", "-1", "-1", "0") && quiet_is("curve", 0, 0));
  term(th);
  CHECK(pm_sets() == sets && pm_is('0', '0') && logged("stopped: fans on automatic") == 2);
}
// A Mac with High Power whose pmset leaves the powermode line out for a while ("lowpower-flip", review of 9 Dec 2026):
// its reads then find only lowpowermode. The High Powers in the settings stay on disk, planned as Automatic meanwhile,
// and come back with powermode (the first version dropped them at the first such read). Then a call's Low Power over a
// High Power saved before it ends while only lowpowermode is there: the charger goes to Automatic, the nearest mode,
// not to the call's Low Power (the first version dropped the saved mode with the call's, and left Low Power on).
static void test_lowpower_flip(pthread_t th) {
  wait_s(12);
  // 0. High Power chosen on both sources, then a call: the charger at Automatic for it, High Power saved
  CHECK(!strcmp(ask("energy-mode all 2"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2") && has("\"energy_high_power\":{\"ac\":true,\"battery\":true}"));
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && keys_are("2", "-1", "2", "2") && strstr(status, "call_powermode_ac=0\n"));
  // 1. pmset shows only lowpowermode (High Power as lowpowermode 0): the reads say so, the call goes on, nothing in the
  // settings or in macOS changes, and the app is told the Automatic the High Powers are meanwhile
  size_t sets = pm_sets();
  fclose(fopen(RUN_DIR "/pm_low", "w")); wait_s(65);
  CHECK(has("\"energy_high_power\":{\"ac\":false,\"battery\":false}") && has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  CHECK(pm_sets() == sets && keys_are("2", "-1", "2", "2") && strstr(status, "pending_powermode_ac=0\npending_powermode_battery=0\ncall_powermode_ac=0\n"));
  CHECK(has("\"energy_override\":{\"ac\":{\"by\":\"quiet\",\"after\":0,\"released\":false,\"choice\":0,\"mode\":0},\"battery\":null}"));
  CHECK(logged("power mode (ac): this Mac has no High Power") == 1 && logged("changed outside fancurve") == 0);
  // 2. powermode is back: the settings are as they were, and the end of the call puts High Power back on the charger
  unlink(RUN_DIR "/pm_low"); wait_s(65);
  CHECK(has("\"energy_high_power\":{\"ac\":true,\"battery\":true}") && pm_sets() == sets && keys_are("2", "-1", "2", "2"));
  CHECK(logged("power mode (ac): this Mac has High Power: powermode, Automatic, Low Power or High Power") == 1);
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2") && strstr(read_file(RUN_DIR "/pm_log") + sets, "-c powermode 2 "));
  CHECK(logged("quiet: power mode (ac) back to High Power, the mode before quiet") == 1);
  // 3. a new call, and the chip gets hot: the call's Low Power over the High Power saved. pmset then shows only
  // lowpowermode and the call ends: Automatic in the High Power's place, written with lowpowermode, never Low Power
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  sim_temp = 101; wait_s(7);
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "2", "2") && strstr(status, "call_powermode_ac=1\n"));
  sim_temp = 50;
  fclose(fopen(RUN_DIR "/pm_low", "w")); wait_s(65);
  sets = pm_sets();
  CHECK(pm_is('1', '2') && keys_are("2", "-1", "2", "2") && strstr(status, "call_powermode_ac=1\n"));
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && strstr(read_file(RUN_DIR "/pm_log") + sets, "-c lowpowermode 0 ") && keys_are("-1", "-1", "2", "2"));
  CHECK(logged("quiet: power mode (ac) back to Automatic, the mode before quiet") == 1 && has("\"error\":null}"));
  CHECK(logged("lowpowermode 1") == 0 && logged("no high power on") == 0);
  unlink(RUN_DIR "/pm_low");
  term(th);
}

// Fan f's keys by number (md and tg above are for fans 0 and 1).
static int mdn(int f) { char k[5]; snprintf(k, 5, "F%dmd", f); return key_named(k)->b[0]; }
static float tgn(int f) { char k[5]; snprintf(k, 5, "F%dTg", f); return getf(k); }
// SMC calls per cycle, measured over 6 cycles (30 s) with nothing changing.
static double calls_per_cycle(void) { long a = sim_smc_calls; wait_s(30); return (double)(sim_smc_calls - a) / 6; }

// The Macs known only by research, driven like the M5: MacBook Pro M6 (2 fans), Mac mini M6 (1), MacBook Neo with
// one fan, if it has one. nf fans, ns chip sensors, the hottest is `hot`, 2 °C above the others.
static void test_research(pthread_t th, const char *name, int nf, int ns, const char *hot) {
  char want[160]; struct stat sb;
  // 1. start: the fans and the sensors are found from what the SMC has, no chip name; nothing written at 50 °C
  wait_s(12);
  snprintf(want, sizeof want, "start: %d fans, %d chip sensors", nf, ns);
  CHECK(logged(want) == 1 && logged("mode in F0md (now 0), without Ftst") == 1 && sim_smc_writes == 0);
  snprintf(want, sizeof want, "\"reading\":52.0,\"sensor\":\"%s\"", hot);
  CHECK(has(want) && has("\"level\":0") && has("\"service\":{\"version\":\"dev\",\"build\":0}"));
  // 2. the type and size of a key are asked once: a cycle is one SMC call per sensor plus the fans, not two
  double idle = calls_per_cycle();
  CHECK(idle >= ns && idle <= ns + 6 * nf + 4);
  // 3. at 81 °C the curve takes every fan, directly (no Ftst), and each gets its target
  sim_temp = 79; wait_s(65);
  int taken = 1;
  for (int f = 0; f < nf; f++) taken &= mdn(f) == 1 && tgn(f) == 3200;
  CHECK(taken && has("\"reason\":\"curve\"") && has("\"level\":2") && logged("requesting unlock") == 0 && sim_stray == 0);
  double busy = calls_per_cycle();
  CHECK(busy >= ns && busy <= ns + 10 * nf + 4);
  // 4. a read that fails forgets what was remembered: the next good cycle asks type and size again, once
  sim_fail = 1; wait_s(6); sim_fail = 0;
  long a = sim_smc_calls; wait_s(5); long first = sim_smc_calls - a;
  double after = calls_per_cycle();
  CHECK(first >= 2 * ns && after <= busy + 1);
  // 5. 106 °C twice: every fan at its own maximum, as the fake SMC gives it (it compared with 5700 and 6100, then with
  // 5777 for both, which said nothing about which fan got which)
  sim_temp = 104; wait_s(12);
  int maxed = 1;
  for (int f = 0; f < nf; f++) { char mx[5]; snprintf(mx, sizeof mx, "F%dMx", f); maxed &= mdn(f) == 1 && tgn(f) == getf(mx); }
  CHECK(maxed && has("\"reason\":\"emergency\""));
  // 6. stopped: every fan back to Apple; with two fans or fewer there is no fans-*.ring
  sim_temp = 50; wait_s(12);
  stop = 1; pthread_join(th, NULL);
  int back = 1;
  for (int f = 0; f < nf; f++) back &= mdn(f) == 0;
  uint32_t next, count;
  CHECK(back && load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count) && count > 20);
  CHECK(stat(DB_DIR "/fans-5s.ring", &sb) != 0 && stat(DB_DIR "/fans-1m.ring", &sb) != 0);
  printf("%s: %d sensors, %d fans: %.1f SMC calls per cycle with the fans on automatic, %.1f with the curve driving\n", name, ns, nf, idle, busy);
}

// MacBook Neo without fans: the 8 sensors of the A18 Pro, no curve, history and state as on a MacBook Air.
static void test_neo(pthread_t th) {
  wait_s(12);
  CHECK(logged("start: 0 fans, 9 chip sensors") == 1 && has("\"fans\":[]") && has("\"curve\":null") && has("\"reason\":\"apple\""));
  CHECK(has("\"reading\":52.0,\"sensor\":\"Tp0D\""));  // Tm0P (35 °C here) counts as a sensor and is never the hottest
  double idle = calls_per_cycle();
  CHECK(idle >= 9 && idle <= 9 + 4);
  sim_temp = 106; wait_s(70);
  CHECK(sim_smc_writes == 0 && has("\"level\":0") && has("\"reading\":108.0") && !logged("maximum"));
  CHECK(!strcmp(ask("manual 50 0"), "error no fans\n"));
  void *rc; stop = 1; pthread_join(th, &rc);
  uint32_t next, count;
  CHECK(rc == NULL && load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count) && count > 10);
  printf("neo: 9 sensors, 0 fans: %.1f SMC calls per cycle\n", idle);
}

// Who may change something (5 Dec, security): root, or a process whose code is Fan Monitor's and that answers the
// challenge itself. The user it runs as no longer matters.
static void test_peer(pthread_t th) {
  char up0[64], up1[64]; int fd = -1; struct stat sb;
  wait_s(12);
  CHECK(stat(RUN_DIR "/fancurve.sock", &sb) == 0 && (sb.st_mode & 0777) == 0666);  // open to all from birth (umask, no chmod)
  // 1. Fan Monitor: accepted after one check of its signature, which is remembered for 5 minutes
  CHECK(!strcmp(ask("manual 50 0"), "ok\n") && sim_checks == 1);
  CHECK(!strcmp(ask("keep-awake off"), "ok\n") && sim_checks == 1);
  wait_s(301);
  CHECK(!strcmp(ask("keep-awake on"), "ok\n") && sim_checks == 2);
  // 2. the same user with a program that is not Fan Monitor: refused whatever the command, and asked about every
  // time; anyone may read; root needs no signature
  set_unsigned(1);
  CHECK(!strcmp(ask("auto"), "error permission denied\n") && !strcmp(ask("profile ac apple"), "error permission denied\n"));
  CHECK(!strcmp(ask("quiet 150"), "error permission denied\n") && !strcmp(ask("energy-mode all 1"), "error permission denied\n"));
  CHECK(sim_checks == 6 && !strncmp(ask("procs"), "{\"updated\":", 11) && sim_checks == 6);
  sim_peer = 0; CHECK(!strcmp(ask("keep-awake off"), "ok\n") && sim_checks == 6); sim_peer = getuid();
  wait_s(2);
  CHECK(has("\"manual\":{\"active\":true,\"percent\":50") && has("\"keep_awake\":{\"enabled\":false") && !has("\"quiet\":{\"active\":true"));
  set_unsigned(0);
  // 3. the challenge: another nonce, something else in its place, the nonce alone, bytes after it, no answer at all
  CHECK(!strcmp(ask_answering("auto\n", "response 0123456789abcdef\n", NULL), "error permission denied\n"));
  CHECK(!strcmp(ask_answering("auto\n", "auto\n", NULL), "error permission denied\n"));
  CHECK(!strcmp(ask_answering("auto\n", "%s\n", NULL), "error permission denied\n"));
  CHECK(!strcmp(ask_answering("auto\n", "response %s\nauto\n", NULL), "error malformed\n"));
  ask_answering("auto\n", NULL, &fd);
  wait_s(1.9); CHECK(!strcmp(answer(fd), ""));
  wait_s(0.2); CHECK(!strcmp(answer(fd), "error timeout\n")); close(fd);
  wait_s(2);
  CHECK(sim_checks == 6 && has("\"manual\":{\"active\":true,\"percent\":50"));
  // A response cannot start a request or be reused on a different connection.
  CHECK(!strcmp(ask("challenge 0123456789abcdef"), "error unknown command\n"));
  CHECK(!strcmp(ask("response 0123456789abcdef"), "error unknown command\n"));
  CHECK(!strcmp(ask_answering("auto\n", "challenge %s\n", NULL), "error permission denied\n"));
  int first = open_client("auto\n", 5);
  char challenge[64];
  snprintf(challenge, sizeof challenge, "%.63s", answer(first));
  CHECK(!strncmp(challenge, "challenge ", 10) && strlen(challenge) == 27);
  close(first);
  char previous[64];
  snprintf(previous, sizeof previous, "response %.16s\n", challenge + 10);
  CHECK(!strcmp(ask_answering("auto\n", previous, NULL), "error permission denied\n") && sim_checks == 6);
  // 4. a stranger that writes its command and then becomes Fan Monitor: refused when its other process answers the
  // challenge (the answer comes from somebody else), left without a reply when nobody does. No signature is looked at.
  CHECK(!strcmp(stranger_execs("auto\n", 1), "error permission denied\n"));
  CHECK(!strcmp(stranger_execs("auto\n", 0), "error timeout\n"));
  wait_s(2);
  CHECK(sim_checks == 6 && has("\"manual\":{\"active\":true,\"percent\":50"));
  // 5. a signature check that does not come back (the client's program is on a volume that does not answer): that
  // client and the next get "error timeout", the cycle goes on and root is served meanwhile
  set_unsigned(0);
  snprintf(up0, sizeof up0, "%.40s", strstr(st(), "\"updated\""));
  sim_check_hangs = 1;
  ask_answering("auto\n", "response %s\n", &fd);
  wait_s(1.9); CHECK(!strcmp(answer(fd), ""));
  sim_peer = 0; CHECK(!strcmp(ask("keep-awake on"), "ok\n")); sim_peer = getuid();
  wait_s(6); CHECK(!strcmp(answer(fd), "error timeout\n")); close(fd);
  snprintf(up1, sizeof up1, "%.40s", strstr(st(), "\"updated\""));
  CHECK(strcmp(up0, up1) && has("\"manual\":{\"active\":true,\"percent\":50") && has("\"keep_awake\":{\"enabled\":true"));
  ask_answering("auto\n", "response %s\n", &fd);
  wait_s(2.1); CHECK(!strcmp(answer(fd), "error timeout\n")); close(fd);
  // 6. the volume answers at last: that answer is for nobody, and Fan Monitor is served again
  sim_check_hangs = 0;
  CHECK(!strcmp(ask("auto"), "ok\n"));
  wait_s(2); CHECK(has("\"manual\":{\"active\":false"));
  void *rc; stop = 1; pthread_join(th, &rc);
  CHECK(rc == NULL);
}

// Ten fans: all driven, all in the state, and all in the history (fans-*.ring; temps-*.ring keeps the first two).
static void test_fans10(pthread_t th) {
  wait_s(12);
  int n = 0;
  for (const char *q = st(); (q = strstr(q, "{\"by_apple\":false,\"error\":false}")); q++) n++;
  CHECK(logged("start: 10 fans, 5 chip sensors") == 1 && n == 10 && sim_smc_writes == 0);
  // 1. the curve takes all ten, each inside its own limits. (9 Dec 2026) Each at the level's share of its own maximum,
  // as on every fan faster than the reference (level_rpm): 3200 rpm is 3324 on a 6000 rpm fan, and 3877 on fan 9's
  // 7000, which cannot go under its 4000 (it was 3200 for all and fan 9's minimum 3400: its minimum went up with the
  // levels, so the floor is still what this checks)
  sim_temp = 80; wait_s(65);
  int taken = 1;
  for (int f = 0; f < 10; f++) taken &= mdn(f) == 1 && tgn(f) == (f == 9 ? 4000 : 3324);
  CHECK(taken && has("\"reason\":\"curve\"") && has("\"target_rpm\":3324"));
  CHECK(logged("-> 3324/3324/3324/3324/3324/3324/3324/3324/3324/4000 rpm, rpm 3324/3324/3324/3324/3324/3324/3324/3324/3324/4000 (written)") == 1);
  // 2. manual at 50 %: each at the middle of its own range; then maximum for all at 106 °C
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(3);
  int half = 1;
  for (int f = 0; f < 10; f++) half &= fabsf(tgn(f) - (f == 9 ? 5500 : 3600)) < 1;
  CHECK(half && !strcmp(ask("auto"), "ok\n"));
  sim_temp = 106; wait_s(12);
  int maxed = 1;
  for (int f = 0; f < 10; f++) maxed &= mdn(f) == 1 && tgn(f) == (f == 9 ? 7000 : 6000);
  CHECK(maxed && has("\"reason\":\"emergency\""));
  sim_temp = 80; wait_s(120);
  // 2b. readings of the rpm that no fan reaches: not speeds (-1 in the log and the history), and the log line holds them
  sim_ac_bogus = 1; wait_s(310); sim_ac_bogus = 0;
  CHECK(logged("rpm -1/-1/-1/-1/-1/-1/-1/-1/-1/-1") >= 1 && !logged("00000000") && has("\"state\":\"running\""));
  wait_s(125);  // the last minutes of the history are real speeds again
  // 3. stopped: all ten back to Apple
  stop = 1; pthread_join(th, NULL);
  int back = 1;
  for (int f = 0; f < 10; f++) back &= mdn(f) == 0 && tgn(f) == 0;
  CHECK(back);
  // 4. the history: one fans record for each temps record, same time, the rpm of all ten; the first two as in temps
  uint32_t next, count, fnext, fcount; uint8_t *b, *fb = NULL;
  static uint8_t temps[32 + 17280 * 48];
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count))) memcpy(temps, b, sizeof temps);
  if (b && (fb = load_ring("fans-5s.ring", "FF5S", 48, 17280, &fnext, &fcount))) {
    int same = fcount == count, ten = 0, top = 0;
    for (uint32_t i = 0; i < count && i < fcount; i++) {
      const uint8_t *tr = temps + 32 + i * 48, *fr = fb + 32 + i * 48; float rpm[10];
      memcpy(rpm, fr + 8, sizeof rpm);
      same &= !memcmp(tr, fr, 8) && !memcmp(tr + 20, fr + 8, 8);
      ten += rpm[0] == 3324 && rpm[8] == 3324 && rpm[9] == 4000;
      top += rpm[9] == 7000;
    }
    CHECK(same && count > 40 && ten >= 3 && top >= 1);
    printf("fans10: %u records in fans-5s.ring, %d with the ten fans on the curve\n", fcount, ten);
  }
  CHECK(b != NULL && fb != NULL);
  if ((fb = load_ring("fans-1m.ring", "FF1M", 48, 10080, &fnext, &fcount))) {
    float rpm[10]; memcpy(rpm, fb + 32 + (fcount - 1) * 48 + 8, sizeof rpm);
    CHECK(fcount >= 3 && rpm[9] > 3000 && rpm[5] > 3000);
  }
}

// SIGTERM, as launchd or a package manager sends it: every power mode fancurve changed goes back before it exits.
// Three stops, each a start of its own on the folders the one before left.
static void term(pthread_t th) { kill(getpid(), SIGTERM); pthread_join(th, NULL); }
// SIGTERM preserves confirmed choices, restores a call, and leaves a failed restore on disk.
static void test_term(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("energy-mode all 2"), "ok pending\n")); wait_s(4);
  CHECK(md(0) == 1 && md(1) == 1);  // at 90 °C the curve drives the fans: the stop has something to hand back
  size_t writes = pm_sets(); sim_stop_watch = 1; term(th);
  CHECK(pm_is('2', '2') && keys_are("-1", "-1", "2", "2") && writes == pm_sets());
  CHECK(has("\"state\":\"stopped\"") && md(0) == 0 && md(1) == 0);
  CHECK(logged("stopping: signal 15") == 1 && logged("stopped: fans on automatic") == 1);  // the stop says who asked
  // ...after the fans are back with Apple: no fan write comes after that line (it was written first, file work
  // ahead of the handback)
  CHECK(sim_stop_writes >= 2 && sim_stop_late == 0);
}
static void test_term2(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '2') && !strcmp(ask("energy-mode all 1"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('1', '1') && keys_are("2", "-1", "1", "1"));  // (8 Dec) Low Power at once on the charger too: it was '0'
  term(th);
  CHECK(pm_is('1', '1') && keys_are("-1", "-1", "1", "1") && logged("stopped in quiet") == 1);
}
// (8 Dec) A call no longer lowers the Low Power term2 left, so the charger goes to High Power first: the call then
// has a mode to save and to fail to restore (it used to start the call from Low Power, saved as 1)
static void test_term3(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(4);
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '1') && keys_are("2", "-1", "2", "1"));
  fclose(fopen(RUN_DIR "/pm_refuse", "w"));
  term(th);
  CHECK(pm_is('0', '1') && keys_are("2", "-1", "2", "1") && md(0) == 0);
  unlink(RUN_DIR "/pm_refuse");
}
static void test_term_owned(pthread_t th, int restart) {
  wait_s(12);
  if (!restart) {
    CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
    CHECK(pm_is('0', '0') && has("\"released\":false"));
    pm_set("2\n");
  } else CHECK(pm_is('2', '0') && has("\"quiet\":{\"active\":false"));
  term(th);
  CHECK(pm_is('2', '0') && !pm_sets());
}

// An event of events.ring: its type and argument, by position.
static int ev_type_arg(const uint8_t *b, uint32_t i) { const uint8_t *r = b + 32 + i * 16; return r[12] * 256 + r[14]; }

// temps-5s.ring as the daemons before this one left it: one hour, 720 records, here full and wrapped (the oldest in
// slot 5). Record k, oldest first, has time 1.7e9 + k and average k.
static void old_ring(void) {
  uint8_t h[32] = {'F', 'T', '5', 'S', 1, 0, 0, 0, 48, 0, 0, 0, 0xd0, 2, 0, 0, 5, 0, 0, 0, 0xd0, 2};
  FILE *f = fopen(DB_DIR "/temps-5s.ring", "wb");
  fwrite(h, 1, 32, f);
  for (int slot = 0; slot < 720; slot++) {
    uint8_t r[48] = {0}; int k = (slot - 5 + 720) % 720;
    double t = 1.7e9 + k; float avg = (float)k;
    memcpy(r, &t, 8); memcpy(r + 8, &avg, 4);
    fwrite(r, 1, 48, f);
  }
  fclose(f);
}

// The 720 records of old_ring(), oldest first from that slot of a ring of that capacity.
static int old_records(const uint8_t *b, uint32_t cap, uint32_t first) {
  for (uint32_t k = 0; k < 720; k++) {
    const uint8_t *r = b + 32 + (size_t)((first + k) % cap) * 48; double t; float avg;
    memcpy(&t, r, 8); memcpy(&avg, r + 8, 4);
    if (t != 1.7e9 + k || avg != (float)k) return 0;
  }
  return 1;
}
// The file old_ring() wrote is still there, byte for byte what a one-hour ring holds.
static int old_ring_untouched(void) {
  static uint8_t b[32 + 720 * 48 + 1];
  FILE *f = fopen(DB_DIR "/temps-5s.ring", "rb");
  size_t n = f ? fread(b, 1, sizeof b, f) : 0;
  if (f) fclose(f);
  return n == sizeof b - 1 && !memcmp(b, "FT5S", 4) && u32(b + 12) == 720 && u32(b + 16) == 5 && u32(b + 20) == 720 && old_records(b, 720, 5);
}
// The old one-hour temps-5s.ring is carried over through a temporary file. No memory for the new ring, and then a
// read of the old records that fails, leave the old file as it was (it used to be emptied at the first error): the
// carry-over is tried again every minute. The temporary file's name is taken by a symbolic link somebody put there:
// it is removed, never written through.
static void test_ring(pthread_t th) {
  struct stat sb; uint32_t next, count; uint8_t *b;
  wait_s(12);
  CHECK(old_ring_untouched() && logged("history temps-5s.ring: migration failed (Cannot allocate memory), retrying every minute") == 1);
  wait_s(65);
  CHECK(old_ring_untouched() && sim_ring_read_fails == 0 && sim_ring_nomem == 0 && logged("now holds 17280 records") == 0);
  wait_s(65);
  CHECK(logged("history temps-5s.ring: now holds 17280 records, the 720 it had are kept") == 1 && logged("history temps-5s.ring: back to normal") == 1);
  CHECK(lstat(DB_DIR "/temps-5s.ring.tmp", &sb) != 0 && !strcmp(read_file(DB_DIR "/victim"), "not a ring"));
  stop = 1; pthread_join(th, NULL);
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count))) CHECK(count > 720 && next == count && old_records(b, 17280, 0));
}
// The daemon is killed in the middle of the carry-over ("ringkill" never gets here); started again on what it left
// ("ringkill2"), it carries the old hour over all the same (the next start used to find a file it did not recognise
// and to begin an empty one).
static void test_ringkill(void) {
  wait_s(12);
  CHECK(!"the daemon should have died in the middle of the migration");
}
static void test_ringkill2(pthread_t th) {
  struct stat sb; uint32_t next, count; uint8_t *b;
  wait_s(12);
  CHECK(logged("history temps-5s.ring: now holds 17280 records, the 720 it had are kept") == 1);
  CHECK(lstat(DB_DIR "/temps-5s.ring.tmp", &sb) != 0);
  stop = 1; pthread_join(th, NULL);
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count))) CHECK(count > 720 && next == count && old_records(b, 17280, 0));
}

// The way down, with and without a process to name, on a cool chip and after a profile change; then the history
// (the old ring carried over, DarkWake bit, highest level of the minute, a sleep that never came) and the Mac kept
// awake on battery. Aggressive profile.
static void test_descent(pthread_t th) {
  static const char *BUSY = "\"descent\":{\"reason\":\"process_busy\",\"process\":{\"pid\":900000,\"name\":\"sim-build\",\"hint\":\"\",\"cpu\":600}}";
  static const char *DONE = "\"descent\":{\"reason\":\"process_done\",\"process\":{\"pid\":900000,\"name\":\"sim-build\"";
  static const char *COOL = "\"descent\":{\"reason\":\"chip_cool\",\"process\":{\"pid\":900000,\"name\":\"sim-build\",\"hint\":\"\",\"cpu\":600}}";
  static const char *NOBODY = "\"descent\":{\"reason\":\"no_process\",\"process\":null}";
  wait_s(12);
  CHECK(logged("history temps-5s.ring: now holds 17280 records, the 720 it had are kept") == 1 && has("\"descent\":null"));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  // 1. a build heats the chip: maximum, and the state names the process that was using the most CPU when the curve climbed
  sim_proc(0, "sim-build", 6); sim_proc(1, "sim-helper", 0.3); sim_temp = 95; wait_s(40);
  CHECK(md(0) == 1 && tg(0) == 5777 && tg(1) == 5777 && has(BUSY) && has("\"busy_cpu\":150"));
  // The log said why and never who: it now names the process, pid and CPU, once, when it is chosen.
  CHECK(logged("still at work: holding") >= 1);
  CHECK(logged("behind the heat: sim-build, pid 900000, 600 % CPU: the fans hold while it is at work") == 1);
  // 2. a cooler phase of the build, the process still at work: the fans hold. 3 minutes later one level goes, only one.
  // (At 60 °C: it was 50, where the chip is now cool enough to let go of the hold, point 11c. Aggressive's first
  // threshold less the hysteresis is 58 °C: above it the hold is what it was.)
  sim_temp = 60; wait_s(170);
  CHECK(tg(0) == 5777 && has(BUSY) && has("\"down_to_rpm\":5000,\"down_hold\":180,"));
  wait_s(25);
  CHECK(tg(0) == 5000 && tg(1) == 5000 && has(BUSY));
  // 3. the build ends and the daemon stays there idle: two samplings later the fans start coming down, one level
  // every 20 s, then 90 s at the lowest speed, then Apple. No wait of 1 or 3 minutes, and no jump. (The chip cools
  // to 50 °C here, as it had at point 2 before: at 60 the fans would stay on aggressive's first step.)
  sim_proc(0, "sim-build", 0.02); sim_temp = 50; wait_s(17);
  CHECK(tg(0) == 4300 && has(DONE) && logged("is done: coming down") == 1);
  CHECK(logged("behind the heat: sim-build, pid 900000, is done (2 % CPU): the fans no longer wait for it") == 1);
  wait_s(20); CHECK(tg(0) == 3500);
  wait_s(20); CHECK(tg(0) == 2800 && tg(1) == 2800 && has("\"down_to_rpm\":0,\"down_hold\":90,") && has(DONE));
  wait_s(80); CHECK(md(0) == 1 && tg(0) == 2800);
  wait_s(15); CHECK(md(0) == 0 && md(1) == 0 && has("\"level\":0") && has("\"descent\":null"));
  // 4. again, and this time the process exits while the chip is still hot: nothing moves as long as the reading asks
  // for the maximum. When it cools the first level goes within a cycle, the second 20 s later
  sim_proc(0, "sim-build", 6); sim_temp = 95; wait_s(40);
  CHECK(tg(0) == 5777 && has(BUSY));
  sim_proc(0, "sim-build", -1); wait_s(60);
  CHECK(tg(0) == 5777 && has(DONE) && has("\"down_in\":null"));
  // its own line says it exited; the cycle line no longer says "coming down" at a maximum the average still asks for
  CHECK(logged("behind the heat: sim-build has exited: the fans no longer wait for it") == 1);
  CHECK(!logged("maximum (heavy load), rpm 5777/5777 (the process behind the heat is done: coming down)"));
  sim_temp = 50; wait_s(12);
  CHECK(tg(0) == 5000);
  wait_s(20); CHECK(tg(0) == 4300);
  // 5. the heat comes back halfway down: up at once, as always. Nobody is busy now: nobody to name
  sim_temp = 95; wait_s(30);
  CHECK(tg(0) == 5777 && has(NOBODY));
  CHECK(logged("behind the heat: nobody to name any more: sim-build is done and nothing else is busy enough") == 1);
  // 6. and with nobody to name the way down is the slower one: 1 minute at maximum as before, then a level every 30 s
  sim_temp = 50; wait_s(50);
  CHECK(tg(0) == 5777 && has("\"down_to_rpm\":5000,\"down_hold\":60,") && has(NOBODY));
  wait_s(20); CHECK(tg(0) == 5000 && has("\"down_hold\":30,"));
  wait_s(30); CHECK(tg(0) == 4300);
  wait_s(30); CHECK(tg(0) == 3500);
  wait_s(30); CHECK(tg(0) == 2800 && has("\"down_hold\":90,"));
  wait_s(75); CHECK(md(0) == 1 && tg(0) == 2800);
  wait_s(15); CHECK(md(0) == 0 && has("\"level\":0"));
  // 7. a pause is not the end: one quiet sampling and the build goes on, the fans stay; and a build that starts
  // again while the fans are coming down holds them where they are. (At 60 °C, as point 2: it was 50.)
  sim_proc(0, "sim-build", 6); sim_temp = 95; wait_s(40);
  sim_temp = 60; sim_proc(0, "sim-build", 0.02); wait_s(6); sim_proc(0, "sim-build", 6); wait_s(60);
  CHECK(tg(0) == 5777 && has(BUSY));
  sim_proc(0, "sim-build", 0.02); wait_s(17);
  CHECK(tg(0) == 5000 && has(DONE));
  sim_proc(0, "sim-build", 6); wait_s(60);
  CHECK(tg(0) == 5000 && has(BUSY) && has("\"down_hold\":180,"));
  // 8. what leads to maximum does not wait for anybody: 106 °C twice with the fans held at 5000, then silent sensors
  sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"emergency\"") && has("\"level\":6") && has("\"descent\":null"));
  sim_temp = 50; wait_s(7); sim_fail = 1; wait_s(17);
  CHECK(tg(0) == 5777 && has("\"reason\":\"sensors\"") && has("\"descent\":null"));
  sim_fail = 0; wait_s(7);
  CHECK(has("\"reason\":\"curve\"") && md(0) == 1);
  // 9. a call: the fans go to Apple whoever is at work, and come back to the curve afterwards
  sim_temp = 95; wait_s(40);
  CHECK(tg(0) == 5777 && has(BUSY) && !strcmp(ask("quiet 150"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"quiet\"") && has("\"descent\":null") && !strcmp(ask("quiet off"), "ok\n"));
  wait_s(4);
  CHECK(tg(0) == 5777 && has(BUSY));
  // 10. Power Nap: nobody is named, even with the same process at work, and the history records the DarkWake
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
  sim_slept += 120; wait_s(12);
  CHECK(has("\"dark\":true") && tg(0) == 5777 && has(NOBODY));
  sim_temp = 50; wait_s(50);
  CHECK(tg(0) == 5777 && has(NOBODY));  // the slower way down, in DarkWake too
  wait_s(27);
  CHECK(tg(0) == 5000 && has(NOBODY));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false"));
  // 11. No confirmed DarkWake under PreventSystemSleep: keep the old 60 s fallback. The
  // separate sleep-dark scenarios cover the early return and the event still says no sleep.
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  wait_s(59);
  CHECK(has("\"state\":\"asleep\""));
  wait_s(8);
  CHECK(has("\"dark\":true") && has("\"type\":\"wake\"") && logged("the announced sleep did not arrive") == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  sim_proc(0, "sim-build", -1); wait_s(300);
  CHECK(md(0) == 0 && has("\"level\":0"));

  // 11b. the build's heavy work is over and one thread of it is left at 100 %, as on 7 Dec 2026: a Gradle daemon, for
  // minutes, and the maximum held on a chip at 54 °C. One core is not "at work" (it was, until STAY_CPU went from 80
  // to 120): two samplings later the fans start coming down as for a process that is done, a level every 20 s and
  // 90 s at the lowest speed, with the thread still running
  sim_proc(0, "sim-build", 6); sim_temp = 95; wait_s(40);
  CHECK(tg(0) == 5777 && has(BUSY));
  sim_proc(0, "sim-build", 1); sim_temp = 54; wait_s(17);
  CHECK(tg(0) == 5000 && has(DONE) && has("\"hint\":\"\",\"cpu\":100}}") && has("\"down_hold\":20,"));
  wait_s(20); CHECK(tg(0) == 4300);
  wait_s(20); CHECK(tg(0) == 3500);
  wait_s(20); CHECK(tg(0) == 2800 && has("\"down_to_rpm\":0,\"down_hold\":90,") && has(DONE));
  wait_s(80); CHECK(md(0) == 1 && tg(0) == 2800);
  wait_s(15); CHECK(md(0) == 0 && has("\"level\":0"));
  // 11c. the process is at work again (6 cores), named, and this time it is the chip that is cool. Once the average
  // has been under 58 °C for a minute in a row the hold lets go, and the fans come down as with nobody to name: a
  // level every 30 s, 90 s at the lowest speed. A dip shorter than that minute does not let go. (At point 2 this
  // was 3 minutes a level, however cool the chip.)
  int let_go = logged("still at work, but the chip is cool: coming down");  // after the wake of point 10, with the build still on
  sim_proc(0, "sim-build", 6); sim_temp = 95; wait_s(40);
  CHECK(tg(0) == 5777 && has(BUSY));
  sim_temp = 54; wait_s(45);  // the average is under 58 °C for the last 15 to 20 s of these
  CHECK(tg(0) == 5777 && has(BUSY) && has("\"down_to_rpm\":5000,\"down_hold\":180,"));
  sim_temp = 70; wait_s(10);  // two readings at 70 °C: the average is back over 58 and the minute starts over
  sim_temp = 54; wait_s(60);
  CHECK(tg(0) == 5777 && has(BUSY) && logged("still at work, but the chip is cool: coming down") == let_go);
  wait_s(20);
  CHECK(tg(0) == 5000 && tg(1) == 5000 && has(COOL) && has("\"down_to_rpm\":4300,\"down_hold\":30,"));
  CHECK(logged("still at work, but the chip is cool: coming down") == let_go + 1);
  wait_s(30); CHECK(tg(0) == 4300 && has(COOL));
  wait_s(30); CHECK(tg(0) == 3500);
  wait_s(30); CHECK(tg(0) == 2800 && has("\"down_to_rpm\":0,\"down_hold\":90,") && has(COOL));
  wait_s(75); CHECK(md(0) == 1 && tg(0) == 2800);
  wait_s(15); CHECK(md(0) == 0 && has("\"level\":0") && has("\"descent\":null"));
  // 11d. a profile change comes down one level at a time too. Aggressive at 5000 rpm, the build still at work, the
  // chip back at 58 °C, and the charger's profile is changed to moderate, which wants automatic at 58 °C. It used
  // to get that within the cycle: on 7 Dec 2026 the fans went from 5000 rpm to automatic in one step. Now they start
  // from moderate's level at or just below 5000 rpm, 4800 (never a louder one: the profile picked is the quieter),
  // and come down from there by the usual rules: the process holds them until the chip has been cool for moderate
  // (under 64 °C) for a minute, then a level every 30 s. Never straight to automatic
  sim_temp = 83; wait_s(60);
  CHECK(tg(0) == 5000 && tg(1) == 5000 && has(BUSY));
  sim_temp = 58; wait_s(30);
  CHECK(tg(0) == 5000 && has(BUSY) && has("\"down_hold\":180,") && !strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(3);
  CHECK(md(0) == 1 && tg(0) == 4800 && tg(1) == 4800 && has("\"profile\":\"moderate\"") && has("\"level\":4,\"curve_level\":4,"));
  CHECK(has(BUSY) && has("\"down_to_rpm\":4000,\"down_hold\":180,"));
  wait_s(55); CHECK(tg(0) == 4800 && has(BUSY));
  wait_s(10); CHECK(tg(0) == 4000 && tg(1) == 4000 && has(COOL) && has("\"down_hold\":30,"));
  wait_s(30); CHECK(md(0) == 1 && tg(0) == 3200);
  wait_s(30); CHECK(md(0) == 1 && tg(0) == 2500 && tg(1) == 2500 && has("\"down_to_rpm\":0,\"down_hold\":90,"));
  wait_s(75); CHECK(md(0) == 1 && tg(0) == 2500);
  wait_s(15); CHECK(md(0) == 0 && md(1) == 0 && has("\"level\":0") && has("\"profile\":\"moderate\""));
  // 11e. the Apple profile: it used to give the fans to macOS within the cycle. The build heats the chip to 80 °C,
  // moderate has the fans at 3200 rpm, and Apple is chosen. The user wants macOS, so this only avoids the drop:
  // 20 s a level down to automatic, hot as the chip is and with the build still at work (nobody is waited for, and
  // the lowest speed has no 90 s of its own). Taking the fans by hand ends it: back from manual the Apple profile
  // is what it always was, the fans to macOS at once
  int landings = logged("profile apple: coming down one level at a time");
  sim_temp = 80; wait_s(60);
  CHECK(tg(0) == 3200 && has(BUSY) && !strcmp(ask("profile ac apple"), "ok\n"));
  wait_s(3);
  CHECK(md(0) == 1 && tg(0) == 3200 && has("\"profile\":\"apple\"") && has("\"reason\":\"curve\"") && has(NOBODY));
  CHECK(has("\"down_to_rpm\":2500,\"down_hold\":20,") && logged("profile apple: coming down one level at a time") == landings + 1);
  wait_s(13); CHECK(md(0) == 1 && tg(0) == 3200);
  wait_s(8); CHECK(md(0) == 1 && tg(0) == 2500 && has("\"down_to_rpm\":0,\"down_hold\":20,") && has(NOBODY));
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(8);
  CHECK(md(0) == 1 && has("\"reason\":\"manual\"") && has("\"curve\":null") && !strcmp(ask("auto"), "ok\n"));
  wait_s(3);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"apple\"") && has("\"curve\":null"));
  // the rest runs as it did: aggressive, the build gone, the chip cool
  sim_proc(0, "sim-build", -1); sim_temp = 50; wait_s(60);
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(20);
  CHECK(md(0) == 0 && has("\"level\":0") && has("\"profile\":\"aggressive\""));

  // 12. the Mac kept awake while hot, on battery too: only above 20 %, and the state says when the battery is why not
  sim_temp = 80; wait_s(40);
  CHECK(sim_assertions == 1 && has("\"keep_awake\":{\"enabled\":true,\"active\":true}") && has("\"keep_awake_blocked\":null"));
  sim_battery = 1; wait_s(7);
  CHECK(sim_assertions == 1 && has("\"power_source\":\"battery\"") && has("\"keep_awake_blocked\":null"));
  sim_charge = 20; wait_s(65);
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":true,\"active\":false}") && has("\"keep_awake_blocked\":\"battery_low\""));
  CHECK(logged("battery at 20 %: not keeping the Mac awake on battery") == 1);
  sim_charge = 21; wait_s(65);
  CHECK(sim_assertions == 1 && has("\"keep_awake_blocked\":null"));
  sim_charge = -1; wait_s(65);  // a charge that cannot be read is not above 20 %
  CHECK(sim_assertions == 0 && has("\"keep_awake_blocked\":\"battery_low\""));
  // (it said "battery at -1 %")
  CHECK(logged("battery charge not readable: not keeping the Mac awake on battery") == 1 && !logged("battery at -1"));
  sim_battery = 0; wait_s(7);   // on the charger the battery does not matter
  CHECK(sim_assertions == 1 && has("\"keep_awake_blocked\":null"));
  sim_charge = 10; sim_battery = 1; wait_s(7);  // unplugged at 10 %: read at once, not a minute later
  CHECK(sim_assertions == 0 && has("\"keep_awake_blocked\":\"battery_low\""));
  CHECK(!strcmp(ask("keep-awake off"), "ok\n"));
  wait_s(3);
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":false,\"active\":false}") && has("\"keep_awake_blocked\":null"));
  sim_battery = 0; sim_charge = 80;
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && sim_assertions == 0);

  // 13. the history. temps-5s.ring: the 720 records of the old one-hour ring first, oldest first, then the new ones;
  // the DarkWake bit only on the records of the two DarkWakes; the highest level next to the last one
  uint32_t next, count; uint8_t *b;
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count))) {
    int kept = 1, dark = 0, light = 0, top_ok = 1;
    for (uint32_t i = 0; i < count; i++) {
      const uint8_t *r = b + 32 + i * 48; double t; float avg;
      memcpy(&t, r, 8); memcpy(&avg, r + 8, 4);
      if (i < 720) { kept &= t == 1.7e9 + i && avg == (float)i; continue; }
      if (r[34] & 16) dark++; else light++;
      top_ok &= r[35] >= r[32];
    }
    CHECK(count > 720 + 300 && next == count && kept && top_ok);
    CHECK(dark >= 12 && dark <= 22 && light > 300);  // about a minute and a half of DarkWake at point 10
    printf("descent: temps-5s %u records, %d of them in DarkWake\n", count, dark);
  }
  // temps-1m.ring: a minute that touched the maximum and ended lower says both
  if ((b = load_ring("temps-1m.ring", "FT1M", 48, 10080, &next, &count))) {
    int both = 0, top_ok = 1;
    for (uint32_t i = 0; i < count; i++) {
      const uint8_t *r = b + 32 + i * 48;
      top_ok &= r[35] >= r[32];
      both += r[35] >= 5 && r[32] < r[35];
    }
    CHECK(count > 20 && top_ok && both >= 4);
    printf("descent: temps-1m %u records, %d with a peak above the last level\n", count, both);
  }
  // events.ring: the sleep of point 10 ends with a plain wake, the one of point 11 with a wake that says "no sleep"
  if ((b = load_ring("events.ring", "FTEV", 16, 4096, &next, &count))) {
    int plain = 0, never = 0;
    for (uint32_t i = 0; i + 1 < count; i++)
      if (ev_type_arg(b, i) == 6 * 256) { plain += ev_type_arg(b, i + 1) == 7 * 256; never += ev_type_arg(b, i + 1) == 7 * 256 + 1; }
    CHECK(plain == 1 && never == 1);
  }
}

// Waits, a second at a time, for the cycle that takes this reading: the next one comes 5 s after it.
static void until_reading(const char *reading) {
  for (int i = 0; i < 8 && !has(reading); i++) wait_s(1);
}

// The first step out of Apple's control waits for a second reading in a row (FIRST_READS); the rest reacts as it
// did. Aggressive profile on both sources, as in the history this comes from (6-7 Dec 2026). Then the lines the log
// did not have: a power source that changes, a process named and dropped, who stopped the daemon.
static void test_first_step(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n") && !strcmp(ask("profile battery aggressive"), "ok\n"));
  wait_s(60);
  // 1. one hot reading: the average goes from 50 to 63.3 °C, over the first threshold (62), and the next reading
  // takes it back. The fans used to start there, for 90 s at least: now nothing is written, and the log says why
  sim_temp = 90; until_reading("\"reading\":90.0"); sim_temp = 50;
  CHECK(md(0) == 0 && md(1) == 0 && has("\"level\":0") && has("\"average\":63.3"));
  wait_s(7);
  CHECK(md(0) == 0 && sim_smc_writes == 0 && has("\"level\":0"));
  CHECK(logged("a reading of 90.0 °C (Tp01) took the average to 63.3 °C, the next one back to 58.9 °C (first threshold 62 °C): fans not started") == 1);
  // again two minutes later: nothing still, and no second line within 10 minutes
  wait_s(120);
  sim_temp = 90; until_reading("\"reading\":90.0"); sim_temp = 50; wait_s(180);
  CHECK(md(0) == 0 && sim_smc_writes == 0 && logged("fans not started") == 1);
  // 2. two readings in a row: at 66 °C the average passes 62 on the fourth reading (62.8) and the fans start on the
  // fifth (63.9). They used to start on the fourth
  sim_temp = 66; wait_s(40);
  CHECK(md(0) == 1 && tg(0) == 2800 && tg(1) == 2800 && logged("average 63.9 °C, reading 66.0 °C (Tp01) -> 2800 rpm") == 1);
  CHECK(!logged("average 62.8 °C, reading 66.0 °C (Tp01) -> 2800 rpm"));
  sim_temp = 50; wait_s(200);
  CHECK(md(0) == 0 && has("\"level\":0"));
  // 3. a big jump: 95 °C takes the average to 65 and then to 75 °C. Nothing on the first reading, and the second
  // goes straight to its own level, 4300 rpm, not through 2800 (it used to be 2800, then 4300)
  int low = logged("-> 2800 rpm");
  sim_temp = 95; until_reading("\"reading\":95.0");
  CHECK(md(0) == 0 && has("\"level\":0") && has("\"average\":65.0"));
  wait_s(6);
  CHECK(tg(0) == 4300 && tg(1) == 4300 && logged("average 75.0 °C, reading 95.0 °C (Tp01) -> 4300 rpm") == 1 && logged("-> 2800 rpm") == low);
  // 4. from the first level up nothing waits: the next reading (81.7 °C) is 5000 rpm
  wait_s(5);
  CHECK(tg(0) == 5000 && tg(1) == 5000);
  sim_temp = 50; wait_s(420);
  CHECK(md(0) == 0 && has("\"level\":0"));
  // 5. Power Nap: nothing waits there either, the first reading over the threshold starts the fans as it always did
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 120; wait_s(12);
  CHECK(has("\"dark\":true") && md(0) == 0);
  sim_temp = 90; until_reading("\"reading\":90.0");
  CHECK(md(0) == 1 && tg(0) == 2800 && tg(1) == 2800);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  sim_temp = 50; wait_s(200);
  CHECK(md(0) == 0 && has("\"dark\":false"));
  // 6. the power source changes: one line with the profile it brings, also when that is the same one (on 7 Dec 2026
  // the log said nothing between "(charger)" at 10:30 and "(battery)" at 11:21)
  sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && logged("power source: charger -> battery, profile aggressive as before") == 1);
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  sim_battery = 0; wait_s(7);
  CHECK(logged("power source: battery -> charger, profile moderate (was aggressive)") == 1);
  CHECK(logged("profile moderate (charger)") == 1);  // the one of the start: the source's line stands for it here
  // 7. a process at work for 4 s while the fans are up was a burst: named, then nobody
  sim_proc(0, "sim-burst", 0.02); sim_temp = 80; wait_s(60);
  CHECK(tg(0) == 3200 && !logged("behind the heat"));
  sim_proc(0, "sim-burst", 4); wait_s(4); sim_proc(0, "sim-burst", 0.02); wait_s(20);
  CHECK(logged("behind the heat: sim-burst, pid 900000, ") == 1 && logged("% CPU: the fans hold while it is at work") == 1);
  CHECK(logged("behind the heat: nobody to name any more: sim-burst was a short burst") == 1);
  // 8. a process that is done and then exits has both lines, once each (its exit after "is done" had none)
  sim_proc(0, "sim-job", 4); wait_s(30);
  CHECK(logged("behind the heat: sim-job, pid 900000, 400 % CPU: the fans hold while it is at work") == 1);
  sim_proc(0, "sim-job", 0.02); wait_s(20);
  CHECK(logged("behind the heat: sim-job, pid 900000, is done (2 % CPU): the fans no longer wait for it") == 1 && !logged("has exited"));
  sim_proc(0, "sim-job", -1); wait_s(12);
  CHECK(tg(0) == 3200 && logged("behind the heat: sim-job has exited: the fans no longer wait for it") == 1);
  wait_s(20);
  CHECK(logged("has exited") == 1 && logged("sim-job, pid 900000, is done") == 1);
  term(th);
  CHECK(md(0) == 0 && md(1) == 0 && logged("stopping: signal 15") == 1);
}

// Keeping the Mac awake waits for the average to have been at 68 °C or more for 30 s in a row; it lets go as before.
// Aggressive profile (6-7 Dec 2026: taken 11 times, 6 of them for a spike of 5 to 25 s and then held 3 minutes).
static void test_awake_wait(pthread_t th) {
  wait_s(12);
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(30);
  // 1. a spike: the average is at 68 °C or more for five readings, 20 s (75, 81.7, 86.1, 89.1, then 76 on the way
  // back). The assertion used to be taken at the first of them: now it is not taken, and the fans run all the same
  sim_temp = 95; until_reading("\"reading\":95.0"); wait_s(22);
  CHECK(sim_assertions == 0 && tg(0) == 5777 && tg(1) == 5777 && has("\"keep_awake\":{\"enabled\":true,\"active\":false}"));
  sim_temp = 50; wait_s(60);
  CHECK(sim_assertions == 0 && !logged("keeping the Mac awake"));
  wait_s(400);
  CHECK(md(0) == 0 && has("\"level\":0"));
  // 2. heat that stays: taken once the average has been there 30 s (seven readings), with the values in the line
  sim_temp = 95; until_reading("\"reading\":95.0"); wait_s(32);
  CHECK(sim_assertions == 0);  // 25 s
  wait_s(5);
  CHECK(sim_assertions == 1 && has("\"keep_awake\":{\"enabled\":true,\"active\":true}"));
  CHECK(logged("chip hot: keeping the Mac awake (average 93.2 °C, 68 °C or more for 30 s)") == 1);
  // 3. it lets go as before, after 3 minutes under 64 °C, and the line says so
  sim_temp = 50; wait_s(170);
  CHECK(sim_assertions == 1);
  wait_s(40);
  CHECK(sim_assertions == 0 && logged("no longer keeping the Mac awake (average under 64 °C for 180 s)") == 1);
  term(th);
  CHECK(md(0) == 0 && md(1) == 0 && sim_assertions == 0);
}

// --- The Ftst review (F01 to F18) and the review of 5 Dec -----------------------------------------------------------
static const char *F1_ERROR = "{\"by_apple\":false,\"error\":true}]";  // fan 1, the last one, in error
// The test thread moved the clock itself (a wait inside on_power): the limit follows.
static void vt_sync(void) { pthread_mutex_lock(&vt_lock); if (vt_limit < vt_now) vt_limit = vt_now; pthread_mutex_unlock(&vt_lock); }
// The M4 laptop with the curve driving at 77 °C: both fans in manual, Ftst at 1.
static void m4_taken(void) { wait_s(12); sim_temp = 77; wait_s(70); CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1); }
static void m4_retake(void) { CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12); CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(1) == fan1_level(3200)); }

// M4 laptop: an Ftst that cannot be read, and fans that nobody would drive with Ftst at 1.
static void test_ftst(pthread_t th) {
  m4_taken();
  // F02. macOS takes the fans back, lets go again at the unlock (raw mode 0), and fan 1 refuses manual: nobody
  // drives it. Everything goes back at once, not at the end of the 30 s
  sim_md1_refuse = 1; macos_takes(); wait_s(40);
  printf("ftst: longest time with Ftst at 1 and a fan on automatic that refuses manual %.1f s\n", sim_unmanaged_max);
  CHECK(sim_unmanaged_max < 2 && ftst() == 0 && MD(0) == 3 && MD(1) == 3);
  sim_md1_refuse = 0;
  // F01a. Ftst cannot be read when the fans go back: no proof that it is 0. Here the write goes through and macOS
  // takes them, but fancurve cannot know: it says so (errors), and no fan is ever on automatic with Ftst at 1
  m4_retake();
  sim_unmanaged_max = 0; m4_to_apple(); sim_ftst_noread = 1; wait_s(11);
  CHECK(ftst() == 0 && MD(0) == 3 && MD(1) == 3 && sim_unmanaged_max < 1 && has(BOTH_ERROR));
  sim_ftst_noread = 0; wait_s(6);
  CHECK(ftst() == 0 && MD(0) == 3 && has(BOTH_OK) && logged("Ftst back to 0") == 1);
  // F01b. an Ftst that refuses the write three times and then cannot be read: not cleared. Manual at maximum, checked
  m4_retake();
  m4_to_apple();
  sim_ftst_stuck = 1; sim_ftst_refusals = 0; sim_ftst_noread_after = 3; wait_s(11);
  CHECK(ftst() == 1 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && has(BOTH_ERROR) && sim_unmanaged_max < 1);
  sim_ftst_stuck = 0; sim_ftst_noread_after = 0; wait_s(6);
  CHECK(ftst() == 0 && MD(0) == 3 && MD(1) == 3 && has(BOTH_OK));
  // F10. the read of Ftst fails just when macOS has to be asked to let go: the unlock is asked for all the same
  int asked = logged("requesting unlock");
  sim_ftst_noread = 1; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(2);
  sim_ftst_noread = 0; wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) == 3200 && logged("requesting unlock") == asked + 1 && has(BOTH_OK));
  // F03. with Ftst at 1 the mode of fan 1 can no longer be read while its target still looks right: it is not
  // "already fine". (Writes on a fan macOS holds are expected here: sim_stray is not looked at in this scenario.)
  m4_retake();
  // (the test itself puts the fan on automatic: up to one 5 s cycle passes before fancurve can see it)
  sim_unmanaged_max = 0; sim_md1_noread = 1; key_named("F1Md")->b[0] = 0; wait_s(40);
  CHECK(sim_unmanaged_max < 7 && ftst() == 0 && strstr(st(), F1_ERROR));
  sim_md1_noread = 0;
  // F13. fan 1 in manual with a target that is not a number, and it keeps it: not "held". Everything goes back
  m4_retake();
  sim_tg_drop = 1; setf("F1Tg", INFINITY); wait_s(40);
  printf("ftst: longest time in manual with a target that is no speed %.1f s\n", sim_badtg_max);
  CHECK(sim_badtg_max < 7 && ftst() == 0 && MD(1) != 1);
  sim_tg_drop = 0;
  // F15. fan 1 is slow to confirm automatic: fan 0, already there, does not sit through its retries with Ftst at 1
  m4_retake();
  sim_unmanaged_max = 0; m4_to_apple(); sim_md1_sticky = 1; wait_s(11);
  CHECK(sim_unmanaged_max <= 0.6 && ftst() == 0 && MD(0) == 3 && MD(1) == 3 && sim_order_bad == 0);
  sim_md1_sticky = 0;
  // F09 here: with an Apple profile 106 °C twice unlocks and takes the fans at maximum, then gives them back
  sim_temp = 106; wait_s(25);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1);
  CHECK(has("\"reason\":\"emergency\"") && has("\"profile\":\"apple\"") && has("\"type\":\"max_cooling_on\""));
  sim_temp = 77; wait_s(8);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has("\"reason\":\"apple\"") && has("\"type\":\"max_cooling_off\""));
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_order_bad == 0);
}

// M4 laptop with Ftst stuck at 1: nothing lowers the fans from maximum, and a fan that cannot be held there is said
// loudly, retried, and keeps the Mac from idle sleep.
static void test_stuck2(pthread_t th) {
  m4_taken();
  // F05. Ftst stuck with the fans to give back: manual at maximum. Then a curve profile, and manual from the app
  m4_to_apple(); sim_ftst_stuck = 1; wait_s(11);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1);
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has(BOTH_ERROR));
  CHECK(!strcmp(ask("manual 10 0"), "ok\n")); wait_s(12);
  CHECK(tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has(BOTH_ERROR) && !strcmp(ask("auto"), "ok\n"));
  // (10 Dec 2026, review) quiet does not move them either, and the status says so, with the reason quiet
  CHECK(!strcmp(ask("quiet 150"), "ok\n")); wait_s(6);
  CHECK(tg(0) == 5777 && tg(1) == 6100 && ftst() == 1 && has("\"reason\":\"quiet\"") && has("}],\"fans_by\":\"max_held\","));
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(6);
  // F04. fan 1 cannot be put at maximum either: nobody drives it. One loud line, then one a minute; retried every
  // cycle; idle sleep refused while it lasts
  sim_tg_drop = 1; setf("F1Tg", 0); wait_s(12);
  CHECK(logged("fan 1 is NOT held at maximum") == 1 && MD(1) == 1 && tg(0) == 5777);
  // (10 Dec 2026) both fans in error as before (BOTH_ERROR), and the status names the one nobody drives: "nobody", and
  // by_nobody on fan 1 alone, which is not held at maximum
  CHECK(has("\"fans\":[{\"by_apple\":false,\"error\":true},{\"by_apple\":false,\"error\":true,\"by_nobody\":true}],\"fans_by\":\"nobody\","));
  int writes = sim_smc_writes; wait_s(30);
  CHECK(sim_smc_writes - writes >= 6 && logged("fan 1 is NOT held at maximum") == 1);
  wait_s(40);
  CHECK(logged("fan 1 is NOT held at maximum") == 2);
  on_power(NULL, 0, kIOMessageCanSystemSleep, NULL);
  CHECK(sim_sleep_vetoed == 1 && sim_sleep_allowed == 0 && logged("idle sleep refused") == 1);
  // (6 Dec, log audit) macOS asks again and again: the refusals after the first are counted, not logged
  on_power(NULL, 0, kIOMessageCanSystemSleep, NULL); on_power(NULL, 0, kIOMessageCanSystemSleep, NULL);
  CHECK(sim_sleep_vetoed == 3 && logged("idle sleep refused") == 1 && logged("NOBODY drives it (now in MANUAL, for ") >= 1);
  // a forced sleep cannot be refused: about 10 s of retries, then it is let through and the log says what is left
  double t0 = vnow();
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL); vt_sync();
  CHECK(sim_sleep_allowed == 1 && vnow() - t0 >= 9 && vnow() - t0 <= 15 && logged("NOBODY drives it until wake") == 1);
  // A second notice of the same transition must not add another retry window.
  capability(18, 0);
  CHECK(vnow() - t0 <= 15 && logged("NOBODY drives it until wake") == 1);
  // with the cycle stopped for sleep, Ftst and the maximum are still retried
  writes = sim_smc_writes; wait_s(5);
  CHECK(sim_smc_writes - writes >= 3 && has("\"state\":\"asleep\"") && has("\"fans_by\":\"nobody\"") && has("\"by_nobody\":true"));
  sim_tg_drop = 0; wait_s(3);
  CHECK(MD(1) == 1 && tg(1) == 6100 && logged("fan 1: held at maximum again") == 1);
  CHECK(has("\"fans_by\":\"max_held\"") && !has("by_nobody"));  // asleep, the fans still held at maximum
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(7);
  on_power(NULL, 0, kIOMessageCanSystemSleep, NULL);
  // every fan at maximum: idle sleep is let through. Three refusals: two more were added on 6 Dec (log audit), and
  // the end of the run says how many there were
  CHECK(sim_sleep_vetoed == 3 && sim_sleep_allowed == 2 && logged("idle sleep allowed again; requests refused: 3 in ") == 1);
  // F17. Ftst gives way: it is cleared with the fans still at maximum (the one allowed case), and they go back
  // to macOS; then the curve takes them again the usual way
  int clears = sim_recover_clears, back = logged("Ftst back to 0");
  sim_ftst_stuck = 0; wait_s(6);
  CHECK(sim_recover_clears > clears && sim_order_bad == 0 && logged("Ftst back to 0") == back + 1);
  wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) == 3200 && has(BOTH_OK) && !has("fans_by"));
  // (10 Dec 2026) at max cooling, Ftst stuck and fan 1 not taking its maximum: "nobody", never "the fans are Apple's"
  // (the app used to guess from the errors and the SMC's modes, and could say macOS drove them)
  sim_ftst_stuck = 1; sim_tg_drop = 1; sim_temp = 106; wait_s(12);
  CHECK(has("\"reason\":\"emergency\"") && has("\"by_nobody\":true}],\"fans_by\":\"nobody\",") && tg(0) == 5777 && ftst() == 1);
  // stopped with Ftst stuck and a fan that cannot be held: retries, an error exit (launchd restarts it), and the log
  // names the fan nobody drives
  void *rc; stop = 1; pthread_join(th, &rc);
  CHECK(rc != NULL && ftst() == 1 && MD(0) == 1 && tg(0) == 5777 && logged("fan 1 is NOT at maximum: NOBODY drives it") == 1);
  // (10 Dec 2026, review) and the last status says it: stopped, nobody drives fan 1 (the app keeps the red card)
  CHECK(has("\"state\":\"stopped\"") && has("\"fans_by\":\"nobody\"") && has("\"error\":true,\"by_nobody\":true}]"));
}

// A daemon that starts with Ftst stuck at 1 and the fans left at maximum by the one before (it exited with an error
// and launchd started this one): they stay there through the restart readings, the curve and manual, until Ftst clears.
static void test_restart(pthread_t th) {
  int low = 0;
  for (int i = 0; i < 40; i++) { wait_s(1); low += !(MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && ftst() == 1); }
  CHECK(low == 0 && sim_unmanaged_total == 0 && has(BOTH_ERROR) && has("\"reason\":\"curve\"") && has("\"level\":2"));
  CHECK(has("\"fans_by\":\"max_held\""));  // (10 Dec 2026) held at maximum, not at level 2's rpm
  CHECK(!strcmp(ask("manual 10 0"), "ok\n")); wait_s(8);
  CHECK(tg(0) == 5777 && tg(1) == 6100 && ftst() == 1);
  sim_ftst_stuck = 0; wait_s(20);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && fabsf(tg(0) - 1657.7f) < 1 && has(BOTH_OK) && sim_order_bad == 0);
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0);
}

// The development Mac: fans that appear late, a fan that refuses at maximum, a mode key that takes no write, a
// power source that cannot be read.
// Energy plan phase 3: the lid, the battery and the session, read every 10 s, in the status and in the log on change.
// The cool readings keep the release guard idle. The verified sleep path and L3 record are also called directly.
static void test_lid(pthread_t th) {
  wait_s(12);
  CHECK(has("\"battery_temp\":31.5,\"lid\":{\"closed\":false,\"causes_sleep\":true,\"sleep_disabled\":false},"));
  CHECK(logged("lid: open") == 1 && logged("AppleClamshellCausesSleep: yes") == 1 && logged("battery temperature: TB1T") == 1 &&
        logged("sleep disabled (pmset disablesleep): no") == 1 && logged("console user: present") == 1 &&
        logged("boot session id: readable") == 1 && console_uid == 501 && strlen(boot_id) == 36);
  CHECK(!logged("someone") && !logged("00000000-1111"));  // neither the user's name nor the boot id reaches the log
  // closed, with an external display: AppleClamshellCausesSleep goes No (also with anyone's sleep mask)
  sim_clamshell = 1; key_named("MSLD")->b[0] = 1; sim_causes = 0; sim_ext = 1; wait_s(11);
  CHECK(logged("lid: closed") == 1 && logged("AppleClamshellCausesSleep: no") == 1 &&
        logged("external display with the lid closed: yes (provisional reading)") == 1 && has("\"lid\":{\"closed\":true,\"causes_sleep\":false,"));
  sim_ext = 2; wait_s(10);  // a port without a display is no external display
  CHECK(logged("external display with the lid closed: no (provisional reading)") == 1);
  // the registry and MSLD disagree: once is a lid caught moving, twice is not known
  sim_clamshell = 0; wait_s(10);
  CHECK(has("\"closed\":true") && !logged("lid: not known"));
  wait_s(10);
  CHECK(logged("lid: not known (AppleClamshellState and MSLD disagree)") == 1 && has("\"lid\":{\"closed\":null,"));
  // AppleClamshellState absent: MSLD alone; then MSLD odd
  sim_clamshell = -1; key_named("MSLD")->b[0] = 0; wait_s(10);
  CHECK(logged("lid: open") == 2 && has("\"closed\":false"));
  key_named("MSLD")->b[0] = 7; wait_s(10);
  CHECK(logged("lid: not readable") == 1 && has("\"closed\":null"));
  // pmset odd, then on; the login window is nobody; the battery keys all implausible
  sim_sleep_off = 2; sim_console = -2; wait_s(10);
  CHECK(logged("sleep disabled (pmset disablesleep): not readable") == 1 && has("\"sleep_disabled\":null}") &&
        logged("console user: nobody") == 1 && console_uid == -1);
  sim_sleep_off = 1; sim_console = 502; key_named("TB0T")->value = key_named("TB1T")->value = 95; wait_s(10);
  CHECK(logged("sleep disabled (pmset disablesleep): yes") == 1 && has("\"sleep_disabled\":true}") && console_uid == 502 &&
        logged("battery temperature: NOT readable (no plausible value)") == 1 && !has("battery_temp"));
  // the verified sleep: plain, then with the thermal reason; refused and not permitted are told apart
  int plain;
  CHECK(sleep_call(SLEEP_NORMAL, &plain) == SLEEP_ACCEPTED && !plain && sim_sleeps == 1 && !strcmp(sim_sleep_reason, "-"));
  CHECK(sleep_call(SLEEP_THERMAL, &plain) == SLEEP_ACCEPTED && !plain && sim_sleeps == 2 && !strcmp(sim_sleep_reason, "Dark Wake Thermal Emergency"));
  sim_sleep_result = kIOReturnNotPermitted; CHECK(sleep_call(SLEEP_NORMAL, &plain) == SLEEP_NOT_PERMITTED);
  sim_sleep_result = kIOReturnError; CHECK(sleep_call(SLEEP_NORMAL, &plain) == SLEEP_REFUSED);
  sim_pm_none = 1; CHECK(sleep_call(SLEEP_NORMAL, &plain) == SLEEP_REFUSED && !plain && sim_sleeps == 4);
  // the thermal reason refused: a plain request in the same call, and its result; not permitted, no second request
  sim_pm_none = 0; CHECK(sleep_call(SLEEP_THERMAL, &plain) == SLEEP_REFUSED && plain && !strcmp(sim_asked, "ptpptp"));
  sim_sleep_result = kIOReturnSuccess; sim_thermal_result = kIOReturnUnsupported;
  CHECK(sleep_call(SLEEP_THERMAL, &plain) == SLEEP_ACCEPTED && plain && !strcmp(sim_asked, "ptpptptp"));
  sim_thermal_result = kIOReturnNotPermitted;
  CHECK(sleep_call(SLEEP_THERMAL, &plain) == SLEEP_NOT_PERMITTED && !plain && !strcmp(sim_asked, "ptpptptpt"));
  // L3's record: one record of L3_RECORD bytes, replaced whole, however long the reason
  char longer[400]; memset(longer, 'a', sizeof longer - 1); longer[sizeof longer - 1] = 0;
  struct stat sb;
  CHECK(l3_write((long long)wall(), "battery_l3") == 0 && stat(DB_DIR "/last-shutdown", &sb) == 0 && sb.st_size == L3_RECORD);
  CHECK(l3_write((long long)wall(), longer) == 0 && stat(DB_DIR "/last-shutdown", &sb) == 0 && sb.st_size == L3_RECORD);
  term(th);
}
static void phase4_lid(int closed) {
  sim_clamshell = closed;
  key_named("MSLD")->b[0] = (uint8_t)closed;
  wait_s(12);
}

// A saved enable from before the shutdown models a settings write that was lost before L3.
static void lid_shutdown_restart_fixture(int malformed) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  CHECK(f != NULL);
  if (!f) return;
  fputs("lid_awake=1\nlid_trip=85\nkeep_awake=0\n", f);
  fclose(f);
  struct timespec older[2] = {{1, 0}, {1, 0}};
  CHECK(!utimensat(AT_FDCWD, SETTINGS_DIR "/settings", older, 0));
  if (malformed) {
    char rec[L3_RECORD];
    const char prefix[] = "shutdown +123 battery";
    memset(rec, ' ', sizeof rec);
    memcpy(rec, prefix, sizeof prefix - 1);
    rec[sizeof rec - 1] = '\n';
    CHECK(!replace_file(DB_DIR, DB_DIR "/last-shutdown", DB_DIR "/last-shutdown.tmp", rec, sizeof rec, 1));
  } else {
    CHECK(access(DB_DIR "/last-shutdown", F_OK) == 0); // created by lid-batt before this restart
  }
}

static void lid_sensors(int state, int msld) { sim_clamshell = state; key_named("MSLD")->b[0] = (uint8_t)msld; }
// Stops right after a lid_poll: the next one is almost BATT_EVERY s away.
static void after_poll(void) { do wait_s(1); while (mono() - lid_polled > 1.5); }
static void next_sleep_try(void) { int n = sim_sleeps; for (int i = 0; i < 40 && sim_sleeps == n; i++) wait_s(1); }
// The CPU goes off, for slept seconds, and is back in DarkWake.
static void cpu_off_for(double slept) { capability(40, 0); sim_slept += slept; capability(0, 0x19); }
// s seconds in which every request that goes through turns the CPU off, for 5 minutes: how many did.
static int sleeps_in(int s) {
  static int done;
  int slept = 0;
  for (int i = 0; i <= s; i++) {
    if (i) wait_s(1);
    if (sim_honoured != done) { done = sim_honoured; cpu_off_for(300); slept++; }
  }
  return slept;
}
static int within(double v, double from, double to) { return v >= from && v <= to; }
static void lid_arm_and_close(void) {
  sim_temp = 60; key_named("TB1T")->value = 31.5; sim_sleep_result = kIOReturnSuccess;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  phase4_lid(0); wait_s(5);  // the poll follows the cycles: up to 15 s after the last one
  CHECK(!strcmp(ask("lid-awake ac 180 1"), "ok\n"));
  wait_s(30);
  CHECK(lid_assertion && lid_state.armed && !lid_state.level);
  phase4_lid(1); wait_s(5);
  CHECK(lid_assertion && lid_state.regime && !lid_state.level);
}

// Another app keeps the closed Mac awake too, and the battery gets to 56 °C: tripped by it ("heat"), or by the lease long
// before ("lease"). With "-l3" not even the thermal requests work, with "-l3-refused" macOS refuses them.
static void test_lid_other(const char *test) {
  int lease = !strncmp(test, "lease", 5), l3 = strstr(test, "-l3") != NULL, refused = strstr(test, "refused") != NULL;
  sim_prevent = l3 ? 2 : 1;
  if (refused) sim_sleep_result = kIOReturnNoMemory;
  if (lease) {
    pthread_mutex_lock(&smc_lock); lid_lease.until = 0; pthread_mutex_unlock(&smc_lock);
    CHECK(!sleeps_in(100) && lid_state.level == LID_L2 && !strcmp(lid_state.reason, "lease_expired"));
    // cool, only plain requests, and their failures do not make L3 possible
    CHECK(sim_sleeps >= 5 && strlen(sim_asked) == strspn(sim_asked, "p") && !sleep_l3_ready(&lid_sleep));
  }
  int plain = lease ? sim_sleeps : 1;
  double hot = mono();
  key_named("TB1T")->value = 56;
  if (l3) {
    for (int i = 0; i < 160 && !sim_shutdowns; i++) wait_s(1);
    plain = (int)strspn(sim_asked, "p");
    double took = sim_shutdown_at[0] - sim_asked_at[plain];
    CHECK(sim_shutdowns == 1 && lid_state.level == LID_L3 && !strcmp(lid_state.reason, "battery"));
    // two thermal failures: 30 s after the first thermal request when they are dropped, 15 s when they are refused
    CHECK(refused ? within(took, 15, 22) : within(took, 30, 37));
    if (lease) CHECK(within(sim_asked_at[plain] - hot, 5, 40));
    else CHECK(plain == 1 && within(sim_asked_at[1] - sim_asked_at[0], 15, 20));
    return;
  }
  // it wakes with the lid closed and still hot: the new try goes the same way, and no shutdown ever
  CHECK(sleeps_in(120) >= 2 && !sim_shutdowns && lid_state.level == LID_L2);
  CHECK(strchr(sim_asked, 't') && sim_asked_at[strcspn(sim_asked, "t")] - hot <= 40);
  if (!lease) CHECK(!strncmp(sim_asked, "ptpt", 4) && within(sim_asked_at[1] - sim_asked_at[0], 15, 20));
  else CHECK((int)strcspn(sim_asked, "t") <= plain + 3 && !strcmp(lid_state.reason, "lease_expired"));
  CHECK(lid_slept_time > 0 && has("\"slept_for_heat\":true"));
}

// The ladder across sleeps, short and aborted ones, and across a lid that opens between two polls. It starts closed in
// the regime, enabled less than 25 s before with a lease of 180 s. 1 if test is one of these.
static int test_lid_transitions(const char *test) {
  if (!strcmp(test, "lease-sleep")) {
    // the lease counts awake time: Apple menu > Sleep for an hour is not a dead app
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 3600;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(20);
    // (27 Dec 2026) the lease lives on, its display counts only once the app reports it again
    CHECK(!lid_state.level && lid_state.regime && lid_assertion && !sim_sleeps && lid_lease.until > uptime() && !lid_external());
    // with the app gone it still ends 180 s awake after the last renewal
    wait_s(130);
    CHECK(!lid_state.level && lid_assertion);
    wait_s(35);
    CHECK(lid_state.level == LID_L2 && !strcmp(lid_state.reason, "lease_expired") && !lid_assertion && sim_sleeps > 0 && !lid_external());
  } else if (!strcmp(test, "heat-sleep")) {
    // Max cooling before and after a sleep is not Max cooling for 180 s
    sim_temp = 107; wait_s(16);
    CHECK(lid_state.level == LID_L2 && ctl.emergency && sim_sleeps > 0);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 240; sim_sleep_result = kIOReturnError;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(60);
    CHECK(lid_state.level == LID_L2 && lid_state.latched && cur_act == ACT_MAX && sleep_l3_ready(&lid_sleep) && !sim_shutdowns);
    wait_s(100);
    CHECK(lid_state.level == LID_L2 && !sim_shutdowns);
    wait_s(30);
    CHECK(lid_state.level == LID_L3 && !strcmp(lid_state.reason, "max_cooling") && sim_shutdowns == 1);
  } else if (!strcmp(test, "l1-sleep")) {
    // ten minutes at L1 are ten minutes awake
    key_named("TB1T")->value = 40; wait_s(25);
    CHECK(lid_state.level == LID_L1);
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 900;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(30);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps);
    wait_s(520);
    CHECK(lid_state.level == LID_L1);
    wait_s(55);
    CHECK(lid_state.level == LID_L2 && !strcmp(lid_state.reason, "l1_too_long"));
  } else if (!strcmp(test, "l1-cooled")) {
    // Low Power cooled the Mac: past the ten minutes it is still awake, at L1 and in Low Power, also across a sleep. No
    // external display here (since 27 Dec 2026 L1 ends with one)
    CHECK(!strcmp(ask("lid-awake renew 180 0"), "ok\n"));
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    sim_temp = 84; wait_s(100);
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "average") && pm_is('1', '0') && !logged("lid awake: L1: temperatures"));
    sim_temp = 60; wait_s(700);
    CHECK(lid_state.level == LID_L1 && lid_state.regime && lid_assertion && !sim_sleeps && pm_is('1', '0') && has("\"level\":1,"));
    CHECK(logged("lid awake: L1: temperatures back to normal") == 1 && lid_state.l1_hot == 0);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 900;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(30);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && lid_state.l1_hot < 15);
    // the battery warms up with the chip still cool: ten minutes from there
    key_named("TB1T")->value = 38.5; wait_s(560);
    CHECK(lid_state.level == LID_L1 && !sim_sleeps);
    wait_s(60);
    CHECK(lid_state.level == LID_L2 && !strcmp(lid_state.reason, "l1_too_long") && !lid_assertion && sim_sleeps > 0);
  } else if (!strcmp(test, "bounce")) {
    // two refusals, then the CPU really goes off: whatever the length, they no longer count
    const double real[] = {0.328, 0.7, 5}, back[] = {0, 0.328, 0.7};
    for (int i = 0; i < 3; i++) {
      int before = sim_shutdowns;
      if (i) lid_arm_and_close();
      sim_sleep_result = kIOReturnError;
      key_named("TB1T")->value = 46; wait_s(60);
      CHECK(lid_state.level == LID_L2 && sleep_l3_ready(&lid_sleep) && sim_shutdowns == before);
      next_sleep_try();
      sim_sleep_result = kIOReturnSuccess; key_named("TB1T")->value = 56;
      cpu_off_for(real[i]);
      CHECK(!asleep && !sleep_l3_ready(&lid_sleep));
      wait_s(24);  // the first new request is still being verified
      CHECK(lid_state.level == LID_L2 && sim_shutdowns == before);
      // and it failed too. After a real sleep (5 s) the new try starts with a plain request, which does not count for L3
      // (25 Dec 2026): two thermal ones must fail, 15 s more
      wait_s(20);
      if (real[i] >= SLEEP_BOUNCE) { CHECK(lid_state.level == LID_L2 && sim_shutdowns == before); wait_s(16); }
      CHECK(lid_state.level == LID_L3 && sim_shutdowns == before + 1);
    }
    // every request ends back awake in under a second, or with no sleep at all: L3 after two
    for (int i = 0; i < 3; i++) {
      int before = sim_shutdowns;
      lid_arm_and_close();
      key_named("TB1T")->value = 56;
      next_sleep_try();
      CHECK(lid_state.level == LID_L2);
      cpu_off_for(back[i]); wait_s(6);
      CHECK(lid_state.level == LID_L2 && sim_shutdowns == before);
      for (int n = 0; n < 5 && lid_state.level == LID_L2; n++) { next_sleep_try(); cpu_off_for(back[i]); wait_s(6); }
      CHECK(lid_state.level == LID_L3 && sim_shutdowns == before + 1);
    }
    // no CPU-on notice either: the 60 s timeout ends each wait, and counts the same
    int before = sim_shutdowns;
    lid_arm_and_close();
    key_named("TB1T")->value = 56;
    next_sleep_try();
    capability(40, 0); wait_s(67);
    CHECK(!asleep && lid_state.level == LID_L2 && sim_shutdowns == before);
    capability(40, 0); wait_s(67);
    CHECK(!asleep && lid_state.level == LID_L3 && sim_shutdowns == before + 1);
  } else if (!strcmp(test, "shutdown-open")) {
    sim_sleep_result = kIOReturnNotPermitted; key_named("TB1T")->value = 56; wait_s(35);
    CHECK(lid_state.level == LID_L3 && sim_shutdowns == 1 && !shutdown_pid);
    // a lid that cannot be read, or whose sources stay apart, does not stop the retries
    lid_sensors(-1, 7); wait_s(40);
    CHECK(lid_state.level == LID_L3 && sim_shutdowns >= 2);
    lid_sensors(1, 1); wait_s(20);
    int before = sim_shutdowns;
    lid_sensors(0, 1); wait_s(70);
    CHECK(lid_state.level == LID_L3 && sim_shutdowns > before);
    lid_sensors(1, 1); wait_s(12);
    // the CPU goes off, the lid opens and the wake notice is late: no helper while asleep
    before = sim_shutdowns;
    capability(41, 0); lid_sensors(0, 0); wait_s(40);
    CHECK(asleep && !shutdown_pid && sim_shutdowns == before);
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(7);
    CHECK(!asleep && !lid_state.level && sim_shutdowns == before);
    // awake, the lid opened after the last poll and the retry is due
    lid_arm_and_close();
    sim_sleep_result = kIOReturnNotPermitted; key_named("TB1T")->value = 56; wait_s(35);
    CHECK(lid_state.level == LID_L3 && sim_shutdowns == before + 1);
    after_poll();
    pthread_mutex_lock(&smc_lock); lid_sensors(0, 0); shutdown_retry.next = 0; pthread_mutex_unlock(&smc_lock);
    wait_s(3);
    CHECK(sim_shutdowns == before + 1);
    wait_s(10);
    CHECK(!lid_state.level && sim_shutdowns == before + 1);
    // the same just before L3 itself: no record, no helper, the setting stays on
    lid_arm_and_close();
    sim_sleep_result = kIOReturnError; sim_temp = 107; wait_s(45);
    CHECK(lid_state.level == LID_L2 && sleep_l3_ready(&lid_sleep));
    long long record = shutdown_time;
    after_poll();
    pthread_mutex_lock(&smc_lock); lid_sensors(0, 0); lid_state.maxc_since = mono() - LID_L3_MAX_S; pthread_mutex_unlock(&smc_lock);
    wait_s(6);
    CHECK(sim_shutdowns == before + 1 && settings.lid_awake && shutdown_time == record);
    wait_s(8);
    CHECK(!lid_state.level && !lid_state.latched && sim_shutdowns == before + 1);
  } else if (!strncmp(test, "other-", 6)) {
    test_lid_other(test + 6);
  } else if (!strcmp(test, "woke")) {
    // a night at L2: a DarkWake with the lid still closed, then the morning. Both times are the latest sleep's
    key_named("TB1T")->value = 46; wait_s(25);
    CHECK(lid_state.level == LID_L2 && sim_sleeps == 1 && !has("\"slept_at\"") && !has("\"woke_at\""));
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    double slept = wall(); capability(42, 0); sim_slept += 3 * 3600; capability(0, 0x19);
    double woke = wall(); wait_s(8);
    CHECK(fabs(st_num("\"slept_at\":") - slept) < 1 && fabs(st_num("\"woke_at\":") - woke) < 1 && has("\"slept_for_heat\":true"));
    CHECK(sim_sleeps >= 2 && dark_wake);
    slept = wall(); capability(43, 0); sim_slept += 5 * 3600; lid_sensors(0, 0);
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    woke = wall(); wait_s(12);
    CHECK(!lid_state.level && fabs(st_num("\"slept_at\":") - slept) < 1 && fabs(st_num("\"woke_at\":") - woke) < 1);
  } else return 0;
  return 1;
}

// M4 hardware for every path: the fake SMC checks Ftst invariants on each write.
static void lease_stays(void);
static void until_level(int level, int s);
static void test_lid_phase4(pthread_t th, const char *test) {
  int previous_sleeps;
  wait_s(13);
  sim_peer = 501;
  if (!strcmp(test, "reboot")) {
    CHECK(settings.lid_awake && !lid_assertion && !lid_state.regime && !sim_sleeps);
    CHECK(!strcmp(ask("lid-awake renew 90 0"), "ok\n"));
    wait_s(6);
    CHECK(!lid_assertion && !lid_state.regime);
    phase4_lid(0);
    CHECK(lid_assertion && lid_state.armed);
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  if (!strcmp(test, "l3-restart") || !strcmp(test, "l3-malformed")) {
    CHECK(settings.lid_trip == 85 && !settings.keep_awake && !lid_assertion && !sim_shutdowns);
    if (!strcmp(test, "l3-restart")) {
      CHECK(!settings.lid_awake && strstr(settings_file(), "lid_awake=0\n"));
      CHECK(shutdown_time > 0 && !strcmp(shutdown_reason, "battery"));
      CHECK(has("\"last_shutdown\":{") && has("\"reason\":\"battery\""));
      CHECK(!strcmp(ask("lid-awake renew 90 0"), "error lid off\n"));
    } else {
      CHECK(settings.lid_awake && !shutdown_time && !has("\"last_shutdown\""));
      CHECK(!strcmp(ask("lid-awake renew 90 0"), "ok\n"));
      wait_s(6);
      CHECK(lid_assertion && lid_state.armed && !lid_state.regime);
    }
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  if (!strcmp(test, "arm")) {
    set_unsigned(1);
    CHECK(!strcmp(ask("lid-awake ac 90"), "error permission denied\n"));
    CHECK(!strcmp(ask("lid-trip 80"), "error permission denied\n"));
    set_unsigned(0);
    sim_peer = 502;
    CHECK(!strcmp(ask("lid-awake ac 90 0"), "error permission denied\n"));
    CHECK(!strcmp(ask("lid-trip 80"), "error permission denied\n"));
    sim_peer = 501;
    sim_sleep_off = 1;
    CHECK(!strcmp(ask("lid-awake ac 90 0"), "error sleep disabled\n") && !lid_assertion);
    sim_sleep_off = 0;
    CHECK(!strcmp(ask("lid-trip 85"), "ok\n") && settings.lid_trip == 85);
    CHECK(!strcmp(ask("lid-awake renew 90 1"), "error lid off\n"));
    phase4_lid(1);
    CHECK(!strcmp(ask("lid-awake ac 90 1"), "ok\n"));
    wait_s(6);
    CHECK(!lid_assertion && !lid_state.regime);
    phase4_lid(0);
    CHECK(lid_assertion && lid_state.armed && !lid_state.regime);
    sim_sleep_off = 1; wait_s(12);
    CHECK(!lid_assertion && !lid_state.armed && !lid_state.level && !sim_sleeps);
    CHECK(has("\"blocked\":\"sleep_disabled\"") && has("\"sleep_disabled\":true"));
    CHECK(!strcmp(ask("lid-awake ac 90 1"), "error sleep disabled\n"));
    sim_sleep_off = 0; wait_s(12);
    CHECK(lid_assertion && lid_state.armed);
    // a stranger, then another user's Fan Monitor: neither renews nor turns it off
    for (int i = 0; i < 2; i++) {
      if (i) sim_peer = 502; else set_unsigned(1);
      CHECK(!strcmp(ask("lid-awake renew 90 0"), "error permission denied\n"));
      CHECK(!strcmp(ask("lid-awake off"), "error permission denied\n"));
      CHECK(settings.lid_awake && lid_lease.external && lid_assertion);
      if (i) sim_peer = 501; else set_unsigned(0);
    }
    CHECK(!strcmp(ask("lid-awake off"), "ok\n"));
    wait_s(6);
    CHECK(!lid_assertion && !settings.lid_awake);
    term(th);
    return;
  }
  if (!strcmp(test, "arm-closed")) {
    // the lid closes, or starts to, right after a poll that read it open: nothing arms on that reading
    for (int i = 0; i < 2; i++) {
      after_poll(); lid_sensors(!i, 1);
      CHECK(!strcmp(ask("lid-awake ac 90 1"), "ok\n"));
      wait_s(4);
      CHECK(lid_now == LID_OPEN && !lid_assertion && !sim_assertions && !lid_state.armed);
      wait_s(20);
      CHECK(!lid_assertion && !lid_state.armed && !lid_state.regime && !logged("assertion held"));
      CHECK(!strcmp(ask("lid-awake off"), "ok\n"));
      phase4_lid(0); wait_s(5);
    }
    CHECK(!strcmp(ask("lid-awake ac 90 1"), "ok\n")); wait_s(6);
    CHECK(lid_assertion && lid_state.armed);
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  if (!strcmp(test, "burst") || !strcmp(test, "burst-low-on")) {
    // two readings of 100 °C with the lid open. Closed right after them the Mac gets Low Power, so it stays armed; with
    // Low Power already on it would sleep at once, so it does not
    int on = !strcmp(test, "burst-low-on");
    if (on) { CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(9); CHECK(pm_is('1', '0')); }
    CHECK(!strcmp(ask("lid-awake ac 180 0"), "ok\n")); wait_s(6);
    CHECK(lid_assertion && lid_state.armed);
    sim_temp = 101; wait_s(12);
    CHECK(cur_t >= 100 && cur_t < 105 && lid_state.spikes == 2 && ctl.avg < 85 && lid_state.armed == !on && !!lid_assertion == !on);
    phase4_lid(1);
    if (on) CHECK(!lid_state.regime && !lid_state.level && !sim_sleeps);  // macOS decides
    else {
      CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "spike") && pm_is('1', '0') && lid_assertion && !sim_sleeps);
      sim_temp = 57; wait_s(100);
      CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps);
    }
    phase4_lid(0);
    term(th);
    CHECK(!sim_assertions && !ftst() && pm_is(on ? '1' : '0', '0'));
    return;
  }
  if (!strcmp(test, "arm-peak")) {
    // armed with the lid open: readings over 80 °C do not drop the assertion, an average at 85 °C for 30 s does
    CHECK(!strcmp(ask("lid-awake ac 180 1"), "ok\n")); wait_s(6);
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    CHECK(lid_assertion && lid_state.armed);
    for (int i = 0; i < 6; i++) { sim_temp = i % 2 ? 70 : 88; wait_s(10); CHECK(lid_assertion && lid_state.armed); }
    sim_temp = 80; wait_s(120);
    CHECK(cur_t > 80 && ctl.avg > 80 && ctl.avg < 85 && lid_state.armed && logged("lid awake: assertion released") == 0);
    // closed there it stays awake, as a closed Mac that gets to that temperature by itself does
    phase4_lid(1); wait_s(30);
    CHECK(lid_state.regime && !lid_state.level && lid_assertion && !sim_sleeps);
    phase4_lid(0); wait_s(5);
    CHECK(!lid_state.regime && lid_state.armed && lid_assertion);
    sim_temp = 90; wait_s(80);
    CHECK(ctl.avg >= 85 && !lid_state.armed && !lid_assertion && logged("lid awake: assertion released") == 1);
    CHECK(sim_assertions == 1 && awake_id);  // the hot rule's own
    phase4_lid(1);
    CHECK(!lid_state.regime && !lid_assertion);  // really hot: macOS decides
    phase4_lid(0); sim_temp = 80; wait_s(60);
    CHECK(ctl.avg < 85 && !lid_state.armed);
    sim_temp = 60; wait_s(60);
    CHECK(lid_state.armed && lid_assertion && logged("lid awake: assertion held") == 2);
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  // (27 Dec 2026) no external display where the closed Mac has to stay at L1 once it is cool: with one, L1 ends (lid-dock)
  int no_display = !strncmp(test, "spike", 5) || !strcmp(test, "replay") || !strncmp(test, "mode-", 5);
  CHECK(!strcmp(ask(!strcmp(test, "lease") ? "lid-awake ac 90 1" : no_display ? "lid-awake ac 180 0" : "lid-awake ac 180 1"), "ok\n"));
  wait_s(5);
  CHECK(lid_assertion && lid_state.armed && !lid_state.regime);
  if (!strcmp(test, "term") || !strcmp(test, "crash")) {
    CHECK(settings.lid_awake);
    if (!strcmp(test, "crash")) return; // the sim process exits, and its assertion storage goes with it
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  if (!strcmp(test, "regime") || !strcmp(test, "darkwake-fans")) {
    CHECK(!strcmp(ask("profile ac apple"), "ok\n"));
    CHECK(!strcmp(ask("manual 60 0"), "ok\n"));
    CHECK(!strcmp(ask("quiet 600"), "ok\n"));
  }
  phase4_lid(1);
  CHECK(lid_assertion && lid_state.regime && !lid_state.level);
  if (test_lid_transitions(test)) {
    term(th);
    CHECK(!ftst() && !sim_assertions && !sim_fan_manual(0) && !sim_fan_manual(1) && !sim_order_bad);
    return;
  }
  if (!strcmp(test, "regime")) {
    wait_s(7);
    CHECK(lid_assertion && ctl.c == &AGGRESSIVE && cur_act == ACT_MANUAL && manual.active && quiet.active);
    sim_temp = 73; wait_s(55);
    CHECK(lid_assertion && ctl.c == &AGGRESSIVE && cur_act == ACT_CURVE && manual.active && quiet.active);
    CHECK(!strcmp(ask("manual 10 0"), "ok\n")); wait_s(6);
    CHECK(cur_act == ACT_CURVE && ctl.c == &AGGRESSIVE); // the curve beats a lower manual speed
    CHECK(awake_held && lid_external());
    CHECK(!strcmp(ask("lid-awake renew 90"), "ok\n")); wait_s(6);
    CHECK(!awake_held && !lid_external() && lid_assertion);
    CHECK(!strcmp(ask("lid-awake renew 90 1"), "ok\n")); wait_s(6);
    CHECK(awake_held && lid_assertion);
    phase4_lid(0);
    CHECK(!lid_state.regime && ctl.c == tracking_curve(P_APPLE));
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  if (!strcmp(test, "darkwake")) {
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    CHECK(asleep && !ftst());
    sim_slept += 60;
    wait_s(7);
    CHECK(dark_wake && lid_state.regime && lid_assertion);
    term(th);
    CHECK(!sim_assertions && !ftst());
    return;
  }
  // Closed on AC the Mac goes to DarkWake without sleeping, and the fans go back to Apple. From the resume on the regime
  // drives them: the manual floor stays above Aggressive's 3500 rpm at 72 °C. Quiet stays suspended.
  if (!strcmp(test, "darkwake-fans")) {
    sim_pss = 1; sim_caps = 9;
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    capability(0, 0x19);
    CHECK(asleep && !ftst() && !sim_fan_manual(0) && !sim_fan_manual(1));
    wait_s(11.1);
    CHECK(logged("resuming in DarkWake after 10") == 1 && !asleep && lid_assertion && !sim_sleeps);
    sim_temp = 69; wait_s(55);  // the hottest sensor reads 3 °C more
    for (int i = 0; i < 2; i++) {  // the same after the app renews its lease from DarkWake
      CHECK(dark_wake && lid_state.regime && !lid_state.level && manual.active && quiet.active);
      CHECK(cur_act == ACT_MANUAL && ctl.c == &AGGRESSIVE && ftst() == 1 && MD(0) == 1 && MD(1) == 1);
      CHECK(fabsf(tg(0) - manual_rpm(1200, 5777, 60)) <= 1 && fabsf(tg(1) - manual_rpm(1300, 6100, 60)) <= 1);
      if (!i) { CHECK(!strcmp(ask("lid-awake renew 90 0"), "ok\n")); wait_s(6); }
    }
    term(th);
    CHECK(!sim_assertions && !ftst() && !sim_fan_manual(0) && !sim_fan_manual(1) && !sim_order_bad);
    return;
  }
  const char *reason = NULL;
  if (!strcmp(test, "heat")) {
    CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(9);
    sim_temp = 87; wait_s(120);
    CHECK(lid_state.level == LID_L1 && pm_is('1', '0') && settings.lid_saved_ac == 2);
    phase4_lid(0);
    CHECK(lid_low && pm_is('1', '0'));
    sim_temp = 57; wait_s(120);
    CHECK(!lid_low && pm_is('2', '0') && settings.lid_saved_ac == -1);
  } else if (!strcmp(test, "spike") || !strcmp(test, "trip")) {
    // (26 Dec 2026) L1 comes first, at one reading of 100 °C, and Low Power gets its minute: two readings, or a minute at
    // Sleep above of 80, were L2 at once. Still hot when the minute ends: L2. The first reading is 5 s at most after from
    int trip = !strcmp(test, "trip");
    CHECK(!strcmp(ask("lid-trip 80"), "ok\n"));
    double from = mono();
    sim_temp = trip ? 80 : 101;
    for (int i = 0; i < 120 && !lid_state.level; i++) wait_s(1);
    wait_s(2);
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, trip ? "average" : "spike") && lid_assertion && !sim_sleeps);
    CHECK(pm_is('1', '0') && settings.lid_saved_ac == 0 && lid_state.low_since == 0 && logged("lid awake: L1: Low Power in effect") == 1);
    wait_s(6);
    CHECK(lid_state.low_since > 0 && cur_act == ACT_MAX && ftst() == 1 && MD(0) == 1 && MD(1) == 1);
    CHECK(has("\"reason\":\"lid\"") && has("\"level\":1,") && logged("-> maximum (closed lid)") >= 1 && !logged("-> maximum (emergency)"));
    double in_effect = lid_state.low_since;
    wait_s(45);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && !ctl.emergency);
    for (int i = 0; i < 60 && lid_state.level == LID_L1; i++) wait_s(1);
    CHECK(within(mono() - in_effect, 59, 67) && (trip || mono() - from <= 5 + 70 + 1));
    reason = test;
  } else if (!strcmp(test, "spike-cooled") || !strcmp(test, "replay")) {
    // Low Power cools the Mac: it stays awake. "replay": the readings of the load test of 26 Dec 2026 (19:47:34 on: the
    // Mac slept at the fourth; now it asks for Low Power at the third, 19:47:45), then the one Low Power gave on the same
    // Mac. The hottest sensor reads 3 °C over sim_temp
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    static const double load[] = {55.4, 86.2, 104.6, 107.6, 81.7};
    if (!strcmp(test, "replay")) for (int i = 0; i < 5; i++) { sim_temp = load[i] - 3; wait_s(5); CHECK(lid_state.level == (i < 2 ? LID_L0 : LID_L1)); }
    else { sim_temp = 101; wait_s(16); }
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "spike") && pm_is('1', '0') && !sim_sleeps && cur_act == ACT_MAX);
    sim_temp = 58; wait_s(75);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && cur_act != ACT_MAX && !has("\"reason\":\"lid\""));
    wait_s(1800);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && pm_is('1', '0') && lid_state.l1_hot == 0);
    // hot again half an hour later, with Low Power on all along: nothing left to try
    sim_temp = 101; wait_s(16); reason = "spike";
  } else if (!strcmp(test, "spike-refused") || !strcmp(test, "spike-timeout") || !strcmp(test, "spike-no-read") || !strcmp(test, "spike-late")) {
    // pmset refuses, hangs on the write or on the read, or Low Power was turned on elsewhere since the last read: no
    // minute, and two readings are L2 within 10 s of the first, also when the chip cools right after them
    int late = !strcmp(test, "spike-late"), no_read = !strcmp(test, "spike-no-read");
    after_poll();
    FILE *f = fopen(late ? RUN_DIR "/pm_ac" : !strcmp(test, "spike-refused") ? RUN_DIR "/pm_refuse" : no_read ? RUN_DIR "/pm_hang" : RUN_DIR "/pm_hang_writes", "w");
    CHECK(f != NULL);
    if (f) { if (late) fputs("1\n", f); fclose(f); }
    CHECK(energy_cur[0] == 0);
    sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.level; i++) wait_s(0.5);
    CHECK(lid_state.level == LID_L1 && cur_act == ACT_MAX && !sim_sleeps);
    double asked = mono();
    for (int i = 0; i < 20 && lid_state.spikes < 2; i++) wait_s(0.5);
    sim_temp = 57;
    for (int i = 0; i < 40 && lid_state.level == LID_L1; i++) wait_s(0.5);
    CHECK(mono() - asked <= LID_LOW_WAIT_S + 1 && settings.lid_saved_ac == (late || no_read ? -1 : 0));
    CHECK(logged("lid awake: L1: Low Power was already on") == late);
    // (27 Dec 2026) a read that failed says nothing about Low Power, so no line: the 10 s end the wait. One a cycle at most
    CHECK(logged("lid awake: L1: Low Power not in effect") == (!late && !no_read) && (!no_read || (sim_pm_read_gap >= 4 && energy_cur[0] == -1)));
    // a read that works after L2 has nothing to say about L1
    if (no_read) { unlink(RUN_DIR "/pm_hang"); wait_s(70); CHECK(pm_is('1', '0') && lid_state.level == LID_L2 && !logged("Low Power in effect")); }
    reason = "spike";
  } else if (!strncmp(test, "spike-reread", 12)) {
    // (27 Dec 2026) the read that L1 starts hangs, or shows no mode ("noline"), and the next one works: Low Power is on
    // within the 10 s, a Mac that cools stays awake and one still hot sleeps inside the bound of 70 s. "one": a lone
    // reading of 100 °C, and pmset works again only after the 10 s: Low Power late, with a minute that ends no later
    int hot = strstr(test, "-hot") != NULL, noline = strstr(test, "noline") != NULL, one = strstr(test, "one") != NULL;
    const char *fault = noline ? RUN_DIR "/pm_noline" : RUN_DIR "/pm_hang";
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    after_poll();
    FILE *f = fopen(fault, "w"); CHECK(f != NULL); if (f) fclose(f);
    CHECK(energy_cur[0] == 0);
    sim_pm_reads = 0; sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.level; i++) wait_s(0.5);
    double asked = mono();
    CHECK(lid_state.level == LID_L1 && !sim_sleeps && sim_pm_reads == 1);
    if (one) {
      sim_temp = 57; wait_s(12);
      CHECK(lid_state.level == LID_L1 && energy_cur[0] == -1 && !lid_state.low_since && cur_act != ACT_MAX);
      wait_s(4);
    } else wait_s(1);
    unlink(fault);
    if (!one) {
      // in one wait, as the daemon's own poll: the read that hung is made again as it ends, not at the next cycle
      wait_s(8); CHECK(lid_state.spikes == 2 && lid_state.owed && sim_pm_second_at - asked <= 5.5);
      if (!hot) sim_temp = 57;
    }
    for (int i = 0; i < 24 && !lid_state.low_since; i++) wait_s(0.5);
    CHECK(lid_state.level == LID_L1 && lid_state.low_since > 0 && (one || lid_state.low_since - asked <= LID_LOW_WAIT_S + 0.5) && !sim_sleeps);
    CHECK(pm_is('1', '0') && settings.lid_saved_ac == 0 && sim_pm_read_gap <= 6);
    CHECK(logged("lid awake: L1: Low Power in effect") == 1 && !logged("lid awake: L1: Low Power not in effect"));
    if (hot && one) { wait_s(30); asked = mono() + 5; sim_temp = 101; }  // the first reading is 5 s at most after this
    for (int i = 0; i < (hot ? 90 : 300) && lid_state.level == LID_L1; i++) wait_s(1);
    if (hot) { CHECK(mono() - asked <= 71); reason = "spike"; }
    else CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && cur_act != ACT_MAX && pm_is('1', '0'));
  } else if (!strcmp(test, "spike-unknown-l1")) {
    // the mode not known for minutes, its reads back to one a minute: a new L1 has quick ones of its own
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    FILE *f = fopen(RUN_DIR "/pm_noline", "w"); CHECK(f != NULL); if (f) fclose(f);
    pthread_mutex_lock(&smc_lock); energy_due = 1; pthread_mutex_unlock(&smc_lock);
    wait_s(60); sim_temp = 84;
    for (int i = 0; i < 300 && !lid_state.level; i++) wait_s(0.5);
    sim_pm_reads = 0; wait_s(33);
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "average") && within(sim_pm_reads, 5, 7) && energy_cur[0] == -1);
    unlink(RUN_DIR "/pm_noline"); sim_temp = 57; wait_s(62);
    CHECK(lid_state.level == LID_L1 && lid_low_now == LOW_ON && pm_is('1', '0') && lid_assertion && !sim_sleeps);
  } else if (!strcmp(test, "spike-unknown")) {
    // (27 Dec 2026) at L0 one read of the modes that fails: known again at the next cycle, not a minute later, so one
    // reading of 100 °C gets Low Power. A mode never shown is read 6 times more and then once a minute
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    for (int i = 0; i < 2; i++) {  // pmset hangs, then it shows no mode
      const char *fault = i ? RUN_DIR "/pm_noline" : RUN_DIR "/pm_hang";
      FILE *f = fopen(fault, "w"); CHECK(f != NULL); if (f) fclose(f);
      pthread_mutex_lock(&smc_lock); energy_due = 1; pthread_mutex_unlock(&smc_lock);
      wait_s(i ? 0.5 : 2); unlink(fault);
      wait_s(i ? 0.5 : 4); CHECK(i ? energy_cur[0] == -1 : 1);
      wait_s(6); CHECK(energy_cur[0] == 0 && !lid_state.level && lid_state.regime);
    }
    FILE *f = fopen(RUN_DIR "/pm_noline", "w"); CHECK(f != NULL); if (f) fclose(f);
    pthread_mutex_lock(&smc_lock); energy_due = 1; sim_pm_reads = 0; sim_pm_read_gap = 1e9; pthread_mutex_unlock(&smc_lock);
    size_t writes = pm_sets();
    wait_s(630);
    CHECK(energy_cur[0] == -1 && within(sim_pm_reads, 1 + 6 + 9, 1 + 6 + 11) && sim_pm_read_gap >= 4 && pm_sets() == writes);
    unlink(RUN_DIR "/pm_noline"); wait_s(65);
    CHECK(energy_cur[0] == 0 && lid_state.regime && !lid_state.level && !sim_sleeps);
    sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.level; i++) wait_s(0.5);
    sim_temp = 57; wait_s(2);
    CHECK(lid_state.level == LID_L1 && lid_low_now == LOW_ON && pm_is('1', '0') && lid_assertion && !sim_sleeps);
  } else if (!strncmp(test, "spike-blind", 11) || !strncmp(test, "spike-noline", 12) || !strcmp(test, "spike-lost")) {
    // Low Power is in effect and one read of the modes inside its minute goes wrong: pmset hangs ("blind") or shows no
    // mode ("noline"). That does not mean that Low Power went off: a Mac that cooled stays awake, one still hot sleeps
    // when the minute ends. A read that shows another mode ("lost") does end it, at once
    int hot = strstr(test, "-hot") != NULL, blind = strstr(test, "blind") != NULL, lost = strstr(test, "lost") != NULL;
    const char *fault = blind ? RUN_DIR "/pm_hang" : RUN_DIR "/pm_noline";
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    sim_temp = 101; wait_s(16);
    CHECK(lid_state.level == LID_L1 && lid_state.owed && lid_state.low_since > 0 && pm_is('1', '0') && energy_cur[0] == 1);
    double in_effect = lid_state.low_since;
    if (!hot) sim_temp = 57;
    wait_s(10);
    if (lost) pm_set("0\n");
    else { FILE *f = fopen(fault, "w"); CHECK(f != NULL); if (f) fclose(f); }
    pthread_mutex_lock(&smc_lock); energy_due = 1; pthread_mutex_unlock(&smc_lock);
    wait_s(8);
    CHECK(mono() - in_effect < 45);
    if (lost) {
      CHECK(lid_state.level == LID_L2 && logged("lid awake: L1: Low Power not in effect") == 1);
      reason = "spike";
    } else {
      CHECK(energy_cur[0] == -1 && lid_state.level == LID_L1 && lid_state.low_since == in_effect && cur_act == ACT_MAX && !sim_sleeps);
      for (int i = 0; i < 60 && lid_state.level == LID_L1; i++) wait_s(1);
      if (hot) { CHECK(within(mono() - in_effect, 59, 62)); reason = "spike"; }
      else {
        wait_s(300);
        CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && cur_act != ACT_MAX && !lid_state.owed);
      }
      CHECK(!logged("lid awake: L1: Low Power not in effect"));
      if (!hot && blind) {
        // the lid opens and closes with the modes still not readable: nothing is left of that Low Power, two are L2
        phase4_lid(0); wait_s(5);
        CHECK(!lid_state.level && lid_low_now == LOW_OFF && !lid_state.low_since && lid_state.armed && energy_cur[0] == -1);
        phase4_lid(1); sim_temp = 101; wait_s(11);
        CHECK(logged("lid awake: L1 (spike)") == 1); reason = "spike";
      }
      unlink(fault);
    }
  } else if (!strcmp(test, "spike-one") || !strcmp(test, "spike-one-refused")) {
    // one reading of 100 °C or more, here 108: Low Power, with the fans at their maximum while it is tried, and never sleep
    int refused = !strcmp(test, "spike-one-refused");
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    FILE *f = refused ? fopen(RUN_DIR "/pm_refuse", "w") : NULL;
    CHECK(!refused || f);
    if (f) fclose(f);
    sim_temp = 105;
    for (int i = 0; i < 20 && !lid_state.level; i++) wait_s(0.5);
    sim_temp = 57;
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "spike") && lid_state.spikes == 1 && !lid_state.owed && cur_act == ACT_MAX);
    wait_s(refused ? 12 : 50);
    CHECK(pm_is(refused ? '0' : '1', '0') && (cur_act == ACT_MAX) == !refused);
    wait_s(20);
    CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps && cur_act != ACT_MAX);
    for (int i = 0; i < 5; i++) {  // more of them, each on its own
      sim_temp = 101;
      for (int k = 0; k < 20 && !lid_state.spikes; k++) wait_s(0.5);
      CHECK(lid_state.spikes == 1 && lid_state.level == LID_L1);
      sim_temp = 57; wait_s(60);
      CHECK(lid_state.level == LID_L1 && lid_assertion && !sim_sleeps);
    }
    sim_temp = 101; wait_s(11); reason = "spike";
  } else if (!strcmp(test, "spike-low-on")) {
    // the user's own Low Power: one reading of 100 °C does nothing, two are L2 at once, and the mode is not touched
    CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(9);
    size_t writes = pm_sets();
    sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.spikes; i++) wait_s(0.5);
    sim_temp = 57; wait_s(15);
    CHECK(!lid_state.level && lid_state.regime && cur_act != ACT_MAX && !sim_sleeps);
    sim_temp = 101; wait_s(11); reason = "spike";
    CHECK(pm_sets() == writes && pm_is('1', '0') && settings.lid_saved_ac == -1 && !logged("lid awake: L1"));
  } else if (!strncmp(test, "mode-", 5)) {
    // (28 Dec 2026) the energy mode changed by hand with the lid closed and announced by macOS: what the minute's read would
    // decide, within two cycles (spike-lost, spike-low-on and spike-late do it with a read made by the test)
    lease_stays();
    if (!strcmp(test, "mode-on")) {
      // Low Power turned on at L0: nothing left to try, two readings of 100 °C are L2 at once
      user_sets("1\n"); wait_s(10); CHECK(energy_cur[0] == 1 && !lid_state.level);
      size_t writes = pm_sets();
      sim_temp = 101; wait_s(11); reason = "spike";
      CHECK(pm_sets() == writes && pm_is('1', '0') && settings.lid_saved_ac == -1 && !logged("lid awake: L1"));
    } else if (!strcmp(test, "mode-off-user")) {
      // the user's own Low Power, on before L1, turned off at L1: saved as the mode to give back and set again, no minute
      user_sets("1\n"); wait_s(10); sim_temp = 84; until_level(LID_L1, 150); wait_s(6);
      CHECK(lid_low_now == LOW_NO && settings.lid_saved_ac == -1 && logged("lid awake: L1: Low Power was already on") == 1);
      user_sets("0\n"); wait_s(10);
      CHECK(pm_is('1', '0') && settings.lid_saved_ac == 0 && lid_low_now == LOW_NO && lid_state.level == LID_L1 && !sim_sleeps);
      sim_temp = 101; wait_s(11); reason = "spike";
    } else {
      sim_temp = 101; wait_s(16);
      CHECK(lid_state.level == LID_L1 && lid_state.owed && lid_low_now == LOW_ON && lid_state.low_since > 0 && pm_is('1', '0'));
      if (!strcmp(test, "mode-off")) {
        // still hot: the minute of Low Power is over, and it sleeps
        double in_effect = lid_state.low_since;
        wait_s(10); user_sets("0\n"); wait_s(8);
        CHECK(mono() - in_effect < 45 && lid_state.level == LID_L2 && logged("lid awake: L1: Low Power not in effect") == 1);
        reason = "spike";
      } else {
        // cool: Low Power is set again at once, and only that once before the minute's read, however often it is undone
        sim_temp = 57; wait_s(80);
        CHECK(lid_state.level == LID_L1 && !lid_state.owed && lid_low_now == LOW_ON);
        user_sets("0\n"); wait_s(10);
        CHECK(pm_is('1', '0') && settings.lid_saved_ac == 0 && lid_low_now == LOW_NO && lid_state.level == LID_L1 && !sim_sleeps);
        if (!strcmp(test, "mode-fight")) {
          size_t from = pm_sets(); int undone = 0, held = 0; sim_pm_reads = 0;
          for (int i = 0; i < 360; i++) {  // 3 s after each write: later than a signal that counts as the write's own
            if (pm_is('1', '0') && ++held > 6) { user_sets("0\n"); undone++; held = 0; }
            wait_s(0.5);
          }
          int writes = 0;
          for (const char *p = read_file(RUN_DIR "/pm_log") + from; (p = strstr(p, "-c powermode 1 ")); p++) writes++;
          printf("lid-mode-fight: in 3 minutes undone %d times, %d writes, %d reads\n", undone, writes, sim_pm_reads);
          CHECK(within(writes, 3, 2 * 3 + 1) && sim_pm_reads <= 2 * writes + 3);
          CHECK(lid_state.level == LID_L1 && settings.lid_saved_ac == 0 && !sim_sleeps);
          wait_s(65); CHECK(pm_is('1', '0'));  // the other one gives up
        }
      }
    }
  } else if (!strcmp(test, "spike-maxc")) {
    // Max cooling does not wait for the minute
    sim_temp = 101; wait_s(16);
    CHECK(lid_state.level == LID_L1 && !sim_sleeps);
    sim_temp = 107; wait_s(11); reason = "max_cooling";
  } else if (!strcmp(test, "airflow")) {
    // At 81 °C the average is below its L1 threshold. Feed the RPM model at full speed.
    sim_temp = 79;
    sim_lid_full_rpm = 1;
    wait_s(165);
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "fans_at_max"));
  } else if (!strcmp(test, "unplug")) {
    sim_battery = 1; wait_s(7); reason = "unplugged";
  } else if (!strcmp(test, "lease")) {
    sim_temp = 73; wait_s(55);
    CHECK(awake_held && lid_external());
    wait_s(30); reason = "lease_expired";
    CHECK(!lid_external() && !awake_held);
  } else if (!strcmp(test, "console")) {
    sim_console = 502;
    CHECK(!strcmp(ask("lid-awake renew 90 1"), "error permission denied\n"));
    sim_peer = 502;
    CHECK(!strcmp(ask("lid-awake renew 90 1"), "ok\n"));
    wait_s(12); reason = "console_left";
  } else if (!strcmp(test, "refused")) {
    sim_sleep_off = 1; wait_s(12); reason = "sleep_disabled";
    CHECK(!strcmp(ask("lid-awake ac 90 0"), "error sleep disabled\n"));
  } else if (!strcmp(test, "reading")) {
    sim_fail = 1; wait_s(7); reason = "reading_lost";
  } else if (!strcmp(test, "low-power-timeout")) {
    FILE *f = fopen(RUN_DIR "/pm_hang_write", "w");
    CHECK(f != NULL);
    if (f) fclose(f);
    key_named("TB1T")->value = 40;
    wait_s(32);
    CHECK(lid_state.level == LID_L1 && settings.lid_saved_ac == 0 && pm_is('0', '0'));
    CHECK(has("\"error\":\"pmset timed out\"") && has("\"energy_mode_pending\":{\"ac\":1,") && !energy_refused[0]);
    size_t write_log_bytes = pm_sets();
    wait_s(20);
    CHECK(write_log_bytes > 0 && pm_sets() == write_log_bytes && pm_is('0', '0'));
    wait_s(45);
    CHECK(pm_sets() == 2 * write_log_bytes && pm_is('1', '0') && has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}"));
  } else if (!strcmp(test, "shutdown-retry")) {
    CHECK(mkfifo(RUN_DIR "/shutdown-hold", 0600) == 0);
    int hold = open(RUN_DIR "/shutdown-hold", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    CHECK(hold >= 0);
    sim_shutdown_faults = 1;
    sim_sleep_result = kIOReturnNotPermitted;
    key_named("TB1T")->value = 56;
    wait_s(35);
    CHECK(lid_state.level == LID_L3 && sim_shutdowns == 1 && !shutdown_pid && !settings.lid_awake);
    CHECK(logged("L3: could not start /sbin/shutdown") == 1);
    long long first_record = shutdown_time;
    wait_s(30);
    CHECK(sim_shutdowns == 2 && sim_shutdown_at[1] - sim_shutdown_at[0] >= 30 && !shutdown_pid);
    CHECK(logged("L3: /sbin/shutdown failed") == 1);
    wait_s(30);
    CHECK(sim_shutdowns == 3 && sim_shutdown_at[2] - sim_shutdown_at[1] >= 30 && shutdown_pid > 0);
    pid_t child = shutdown_pid;
    wait_s(65);
    CHECK(sim_shutdowns == 3 && shutdown_pid == child && shutdown_time == first_record && first_record > 0);
    CHECK(logged("L3 runs /sbin/shutdown -h now (battery)") == 1); // retries use the same hourly log cap
    phase4_lid(0);
    int child_ended = 0;
    pthread_mutex_lock(&smc_lock);
    if (hold >= 0) close(hold);
    for (int i = 0; child > 0 && i < 1000; i++) {
      siginfo_t info = {0};
      if (waitid(P_PID, (id_t)child, &info, WEXITED | WNOWAIT | WNOHANG)) break;
      if (info.si_pid) { child_ended = info.si_code == CLD_EXITED && info.si_status == 0; break; }
      usleep(1000);
    }
    pthread_mutex_unlock(&smc_lock);
    wait_s(7);
    CHECK(child_ended && !shutdown_pid && sim_shutdowns == 3);
  } else if (!strcmp(test, "batt")) {
    key_named("TB1T")->value = 40;
    wait_s(10);
    CHECK(lid_state.level == LID_L0);
    wait_s(12);
    CHECK(lid_state.level == LID_L1 && !strcmp(lid_state.reason, "battery"));
    sim_sleep_result = kIOReturnNotPermitted;
    key_named("TB1T")->value = 56;
    wait_s(36);
    CHECK(lid_state.level == LID_L3 && !settings.lid_awake);
    CHECK(sim_shutdowns == 1);
    CHECK(shutdown_pid == 0);
    CHECK(has("\"last_shutdown\":{") && logged("L3 runs /sbin/shutdown -h now (battery)") == 1);
    CHECK(!strcmp(ask("lid-awake renew 90 1"), "error lid off\n"));
    Settings saved;
    char data[512] = "";
    FILE *f = fopen(SETTINGS_DIR "/settings", "r");
    if (f) { (void)fread(data, 1, sizeof data - 1, f); fclose(f); }
    settings_parse(data, &saved);
    CHECK(f && !saved.lid_awake);
  } else if (!strcmp(test, "powerd")) {
    pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock);  // the app stays
    sim_temp = 101; wait_s(116 + 65); reason = "spike";  // 65 s of L1 first since 26 Dec 2026
    CHECK(sim_sleeps >= 6 && !strcmp(sim_sleep_reason, "Dark Wake Thermal Emergency"));
  }
  if (reason) {
    CHECK(lid_state.level == LID_L2 && !lid_assertion && lid_state.reason && !strcmp(lid_state.reason, reason) && sim_sleeps > 0);
    CHECK(cur_act == ACT_MAX && ftst() == 1 && MD(0) == 1 && MD(1) == 1);
    previous_sleeps = sim_sleeps;
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    CHECK(!ftst() && !sim_fan_manual(0) && !sim_fan_manual(1) && asleep);
    sim_slept += 5;
    wait_s(9);
    CHECK(sim_sleeps > previous_sleeps && lid_state.latched && !lid_assertion && lid_slept_time > 0);
  }
  // a stop at L1 gives the mode back by itself: no line that Low Power is not in effect
  int lost_lines = logged("lid awake: L1: Low Power not in effect"), at_l1 = lid_state.level == LID_L1 && settings.lid_saved_ac == 0;
  term(th);
  CHECK(logged("lid awake: L1: Low Power not in effect") == lost_lines && (!at_l1 || (pm_is('0', '0') && settings.lid_saved_ac == -1)));
  CHECK(!ftst() && !sim_assertions && !sim_fan_manual(0) && !sim_fan_manual(1) && !sim_order_bad);
}

// --- L1 with an external display (27 Dec 2026): it ends once the closed Mac is cool, and the mode comes back ---
static void lease_stays(void) { pthread_mutex_lock(&smc_lock); lid_lease.until = 1e9; pthread_mutex_unlock(&smc_lock); }
static void display_is(int external) { CHECK(!strcmp(ask(external ? "lid-awake renew 180 1" : "lid-awake renew 180 0"), "ok\n")); lease_stays(); }
static void fault_on(const char *path) { FILE *f = fopen(path, "w"); CHECK(f != NULL); if (f) fclose(f); }
static void until_level(int level, int s) { for (int i = 0; i < 2 * s && lid_state.level != level; i++) wait_s(0.5); CHECK(lid_state.level == level); }
// One reading of 100 °C or more, then a cool Mac at L1 in Low Power, with mode saved.
static double one_peak(int saved) {
  sim_temp = 101; until_level(LID_L1, 10);
  double at = mono();
  CHECK(lid_state.spikes == 1 && !strcmp(lid_state.reason, "spike") && cur_act == ACT_MAX);
  sim_temp = 57; wait_s(4);
  CHECK(pm_is('1', '0') && lid_low && lid_low_now == LOW_ON && settings.lid_saved_ac == saved && has("\"trip\":{\"reason\":\"spike\""));
  return at;
}
static int mode_back(char mode) { return pm_is(mode, '0') && settings.lid_saved_ac == -1 && energy_cur[0] == mode - '0' && !lid_low; }
static int awake_at_l0(void) {
  return !lid_state.level && lid_state.regime && lid_state.armed && !lid_state.latched && lid_assertion && !sim_sleeps && cur_act != ACT_MAX &&
         has("\"armed\":true,\"regime\":true,\"level\":0,\"latched\":false,") && has("\"trip\":null");
}
// 82 °C: not normal, and no reason for L1.
static void warm(void) { sim_temp = 79; for (int i = 0; i < 400 && ctl.avg < 80; i++) wait_s(0.5); CHECK(ctl.avg >= 80); wait_s(6); }
#define L1_OVER "lid awake: L1 over: cool, with an external display"
// Apple menu > Sleep with the lid closed, seconds long.
static void sleep_closed(double seconds) {
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += seconds;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(15);
}
static void test_lid_dock(pthread_t th, const char *test) {
  wait_s(13);
  sim_peer = 501;
  if (!strcmp(test, "restart")) {
    // the daemon of "crash" died at L1: nothing is armed with the lid closed, and the mode it saved is given back on the
    // same conditions, a display and 60 s of normal temperatures
    CHECK(settings.lid_saved_ac == 2 && lid_low && pm_is('1', '0') && !lid_state.regime && !lid_state.level && lid_now == LID_CLOSED);
    wait_s(100); CHECK(lid_low && pm_is('1', '0'));  // no lease
    display_is(0); wait_s(100); CHECK(lid_low && pm_is('1', '0'));
    // a display counts while the lease that reports it is alive and its user is at the console
    warm(); CHECK(!strcmp(ask("lid-awake renew 90 1"), "ok\n") && lid_external());
    wait_s(95); sim_temp = 57; wait_s(130);
    CHECK(ctl.avg < 80 && lid_lease.external && lid_lease.until < uptime() && lid_low && pm_is('1', '0') && !logged(L1_OVER));
    warm(); display_is(1); sim_console = 502; wait_s(12); sim_temp = 57; wait_s(130);
    CHECK(ctl.avg < 80 && lid_lease.external && lid_lease.until > uptime() && lid_low && pm_is('1', '0') && !logged(L1_OVER));
    warm(); sim_console = 501; wait_s(120);
    CHECK(ctl.avg >= 80 && lid_low && pm_is('1', '0') && !logged(L1_OVER));
    sim_temp = 57;
    while (ctl.avg >= 80) wait_s(0.5);
    double cool = mono();
    for (int i = 0; i < 160 && lid_low; i++) wait_s(0.5);
    CHECK(within(mono() - cool, 59, 66) && logged(L1_OVER) == 1);
    wait_s(3);
    CHECK(mode_back('2') && !lid_state.regime && !lid_state.level && !lid_assertion && has("\"trip\":null") && !sim_sleeps);
    size_t writes = pm_sets(); wait_s(180);
    CHECK(pm_sets() == writes && logged(L1_OVER) == 1);
    term(th);
    CHECK(pm_is('2', '0') && !ftst() && !sim_assertions && !sim_order_bad);
    return;
  }
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('2', '0') && energy_cur[0] == 2);
  if (!strcmp(test, "call")) { CHECK(!strcmp(ask("quiet 600"), "ok\n")); quiet.until = 1e9; wait_s(6); CHECK(pm_is('0', '0') && settings.saved_powermode[0] == 2); }
  CHECK(!strcmp(ask("lid-awake ac 180 1"), "ok\n")); lease_stays(); wait_s(6); CHECK(lid_state.armed);
  phase4_lid(1); wait_s(3);
  CHECK(lid_assertion && lid_state.regime && !lid_state.level && lid_external() && pm_is('2', '0'));
  if (!strcmp(test, "crash")) { one_peak(2); return; }  // the process exits without the stop path
  if (!strcmp(test, "")) {
    double at = one_peak(2);
    wait_s(50); CHECK(lid_state.level == LID_L1 && pm_is('1', '0'));
    until_level(LID_L0, 25);
    CHECK(within(mono() - at, 60, 72) && logged(L1_OVER) == 1);
    wait_s(2); CHECK(mode_back('2') && awake_at_l0());
    size_t writes = pm_sets();
    wait_s(300); CHECK(pm_sets() == writes && awake_at_l0());
    // later heat starts from L0, with a Low Power and a minute of its own, and still sleeps inside the bound
    double from = mono(); sim_temp = 101; until_level(LID_L1, 10); wait_s(8);
    CHECK(settings.lid_saved_ac == 2 && pm_is('1', '0') && lid_state.low_since >= from);
    double in_effect = lid_state.low_since;
    until_level(LID_L2, 90);
    CHECK(within(mono() - in_effect, 59, 62) && mono() - from <= 5 + 70 + 1 && !strcmp(lid_state.reason, "spike") && sim_sleeps > 0);
    // L2 stays until the lid opens, display or not
    sim_temp = 57; wait_s(200); CHECK(lid_state.level == LID_L2 && lid_state.latched && pm_is('1', '0') && logged(L1_OVER) == 1);
    phase4_lid(0); wait_s(10); CHECK(mode_back('2') && !lid_state.level);
  } else if (!strncmp(test, "load-", 5)) {
    // a steady load ("load-<own mode>-<Low Power>", °C): the chip follows the energy mode in effect, a fast part of 2 s and
    // a slow one of 40 s, as in the log of 23 Dec 2026. Low Power cools it and the mode that comes back heats it again: on
    // 27 Dec 2026 (035de5c) that was a round every 80-150 s, whose hot seconds added up to l1_too_long after 100 to 158 min.
    // One load goes past that time, for the others the rounds and the count of the first 40 min tell
    double own = atof(test + 5), low = atof(strrchr(test, '-') + 1), fast = 5, slow = 55, from = mono(), most = 0;
    int all = own == 103;
    while (mono() - from < (all ? 110 : 40) * 60 && lid_state.level < LID_L2) {
      int lp = pm_is('1', '0');
      fast += ((lp ? 5 : own - 72) - fast) * (1 - exp(-2.5 / 2)); slow += ((lp ? low - 5 : 72) - slow) * (1 - exp(-2.5 / 40));
      sim_temp = (float)(fast + slow - 3);  // the hottest sensor reads 3 °C more
      most = fmax(most, lid_state.l1_hot);
      wait_s(2.5);
    }
    CHECK(lid_state.level < LID_L2 && !sim_sleeps && lid_assertion && most <= 60 && logged(L1_OVER) == (all ? 6 : 5));
    sim_temp = 57; phase4_lid(0); wait_s(20);
  } else if (!strcmp(test, "rounds")) {
    // a peak as soon as L1 is over, again and again: each round has two writes, two saves and five lines, and an L1 twice as
    // long as the one before (since 27 Dec 2026; it was a minute every time)
    enum { ROUNDS = 5 };
    int log0 = logged("lid awake: "), mode0 = logged("power mode"), saves = sim_settings_saves;
    size_t writes = pm_sets(), one = 0;
    for (int i = 0; i < ROUNDS; i++) {
      double at = one_peak(2);
      until_level(LID_L0, (60 << i) + 20);
      CHECK(within(mono() - at, 60 << i, (60 << i) + 12));
      wait_s(2); CHECK(mode_back('2'));
      if (!i) one = pm_sets() - writes;
    }
    CHECK(one > 0 && pm_sets() - writes == ROUNDS * one && sim_settings_saves - saves == 2 * ROUNDS);
    // the four L1 that go on after a minute of normal temperatures also say so
    CHECK(logged("lid awake: ") - log0 == 3 * ROUNDS + ROUNDS - 1 && logged("power mode") - mode0 == 2 * ROUNDS && logged(L1_OVER) == ROUNDS);
    wait_s(10); CHECK(awake_at_l0());
    // half an hour at L0 without the lid ever opened: a minute again. So does a sleep that long at L1, and opening the lid
    for (int i = 0; i < 4; i++) {
      if (!i) wait_s(LID_APART_S);
      if (i == 3) { phase4_lid(0); CHECK(lid_state.armed && lid_assertion); phase4_lid(1); }
      double at = one_peak(2);
      if (i == 2) {
        sleep_closed(LID_APART_S); display_is(1); at = mono() - 15;  // this L1 would want four minutes
        CHECK(lid_state.level == LID_L1 && lid_low && lid_assertion && !sim_sleeps);
      }
      until_level(LID_L0, i == 1 ? 140 : 80);
      CHECK(within(mono() - at, i == 1 ? 120 : 60, i == 1 ? 132 : 72));
      wait_s(3); CHECK(mode_back('2') && awake_at_l0());
    }
  } else if (!strcmp(test, "refused")) {
    // macOS does not take the mode back, so Low Power is still on when the heat comes back: it is fancurve's own, and gets
    // its minute. The mode saved at first stays the one that comes back
    one_peak(2);
    wait_s(30); fault_on(RUN_DIR "/pm_refuse");
    until_level(LID_L0, 50); wait_s(3);
    CHECK(pm_is('1', '0') && energy_cur[0] == 1 && settings.lid_saved_ac == 2 && !lid_low && awake_at_l0());
    // while the mode can't be read there is nothing to ask for, as ever at L0: one reading does nothing
    fault_on(RUN_DIR "/pm_noline"); pthread_mutex_lock(&smc_lock); energy_due = 1; pthread_mutex_unlock(&smc_lock);
    wait_s(1); sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.spikes; i++) wait_s(0.5);
    sim_temp = 57; CHECK(energy_cur[0] == -1 && awake_at_l0());
    unlink(RUN_DIR "/pm_noline"); wait_s(6); CHECK(energy_cur[0] == 1 && awake_at_l0());
    size_t writes = pm_sets();
    double from = mono(); sim_temp = 101; until_level(LID_L1, 10); wait_s(8);
    CHECK(lid_low_now == LOW_ON && lid_state.low_since > 0 && lid_state.owed && settings.lid_saved_ac == 2 && !sim_sleeps && pm_sets() == writes);
    until_level(LID_L2, 90);
    CHECK(within(mono() - from, 60, 5 + 70 + 1) && !strcmp(lid_state.reason, "spike"));
    unlink(RUN_DIR "/pm_refuse"); sim_temp = 57;
    phase4_lid(0); wait_s(60); CHECK(mode_back('2'));
  } else if (!strcmp(test, "inflight") || !strcmp(test, "inflight-done")) {
    // the heat comes back while the write that gives the mode back hangs, before ("inflight") or after it took effect
    int done = !strcmp(test, "inflight-done");
    one_peak(2);
    wait_s(30); fault_on(done ? RUN_DIR "/pm_hold_write" : RUN_DIR "/pm_hang_write");
    until_level(LID_L0, 50);
    double from = mono(); sim_temp = 101; wait_s(0.5);
    CHECK(pm.pid && pm.source == 0 && pm.target == 2 && !lid_low && settings.lid_saved_ac == 2 && energy_cur[0] == 1);
    for (int i = 0; done && i < 2000 && !pm_is('2', '0'); i++) usleep(500);
    CHECK(pm_is(done ? '2' : '1', '0'));
    until_level(LID_L1, 10); wait_s(1); unlink(RUN_DIR "/pm_hold_write");
    CHECK(settings.lid_saved_ac == 2 && lid_low);
    for (int i = 0; i < 40 && !lid_state.low_since; i++) wait_s(0.5);
    CHECK(lid_low_now == LOW_ON && lid_state.owed && pm_is('1', '0') && settings.lid_saved_ac == 2 && !sim_sleeps);
    CHECK(strstr(settings_file(), "lid_saved_powermode_ac=2\n") != NULL && !logged("not in effect"));
    until_level(LID_L2, 90);
    CHECK(within(mono() - from, 60, 5 + 70 + 1) && !strcmp(lid_state.reason, "spike"));
    sim_temp = 57; phase4_lid(0); wait_s(10); CHECK(mode_back('2'));
  } else if (!strcmp(test, "unplug")) {
    // the display goes before the 60 s are over: nothing changes until the lid opens, or a display is there again
    one_peak(2); wait_s(30); display_is(0); wait_s(600);
    CHECK(lid_state.level == LID_L1 && pm_is('1', '0') && lid_assertion && !sim_sleeps && !logged(L1_OVER));
    CHECK(logged("lid awake: L1: temperatures back to normal") == 1);
    display_is(1); until_level(LID_L0, 7); wait_s(2); CHECK(mode_back('2') && awake_at_l0());
    // it goes while the mode is being given back: it still comes back, at the next try
    one_peak(2); wait_s(90); fault_on(RUN_DIR "/pm_hang_write");  // the second L1 lasts two minutes
    until_level(LID_L0, 50); wait_s(0.5); CHECK(pm.pid && pm.target == 2);
    display_is(0); wait_s(8); CHECK(pm_is('1', '0') && settings.lid_saved_ac == 2 && awake_at_l0());
    wait_s(65); CHECK(mode_back('2') && awake_at_l0());
    // after it: L0 like any closed Mac, and the next L1 lasts
    one_peak(2); wait_s(600); CHECK(lid_state.level == LID_L1 && pm_is('1', '0') && lid_assertion && !sim_sleeps && logged(L1_OVER) == 2);
  } else if (!strcmp(test, "woke")) {
    // asleep at L1, and the display is gone when the Mac wakes: the report from before the sleep no longer counts, though the
    // lease does. The next one ends L1 at once if the Mac has been cool meanwhile
    one_peak(2); wait_s(30); sleep_closed(600);
    CHECK(lid_lease.until > uptime() && !lid_external() && lid_state.level == LID_L1);
    wait_s(200); CHECK(lid_state.level == LID_L1 && pm_is('1', '0') && lid_assertion && !sim_sleeps && !logged(L1_OVER));
    display_is(0); wait_s(30); CHECK(lid_state.level == LID_L1 && !logged(L1_OVER));
    display_is(1); until_level(LID_L0, 7); wait_s(2); CHECK(mode_back('2') && awake_at_l0());
  } else if (!strcmp(test, "lease")) {
    // no lease: L2 as ever, before, during and after. Before, Low Power stays; from L0 the mode still comes back
    for (int i = 0; i < 3; i++) {
      int sleeps = sim_sleeps;
      if (i) { lid_arm_and_close(); lease_stays(); }
      one_peak(2); wait_s(30);
      if (i == 1) fault_on(RUN_DIR "/pm_hang_write");
      if (i) until_level(LID_L0, 50);
      if (i) wait_s(i == 1 ? 0.5 : 5);
      CHECK(i == 1 ? pm.pid && pm.target == 2 : i == 2 ? mode_back('2') : lid_low);
      pthread_mutex_lock(&smc_lock); lid_lease.until = uptime(); pthread_mutex_unlock(&smc_lock);
      wait_s(8);
      CHECK(lid_state.level == LID_L2 && !strcmp(lid_state.reason, "lease_expired") && !lid_assertion && sim_sleeps > sleeps);
      wait_s(70); CHECK(i ? mode_back('2') : lid_low && pm_is('1', '0'));
      sim_temp = 57; phase4_lid(0); wait_s(10); CHECK(mode_back('2') && logged(L1_OVER) == i);
    }
  } else if (!strcmp(test, "open")) {
    // the lid opens while the mode is being given back: the write that hung is made again within the minute
    one_peak(2); wait_s(30); fault_on(RUN_DIR "/pm_hang_write");
    until_level(LID_L0, 50); wait_s(0.5); CHECK(pm.pid && pm.target == 2);
    phase4_lid(0); CHECK(!lid_state.regime && !lid_state.level && lid_state.armed && lid_assertion && !lid_low && !sim_sleeps);
    CHECK(settings.lid_saved_ac == (pm_is('2', '0') ? -1 : 2));
    wait_s(60); CHECK(mode_back('2'));
    size_t writes = pm_sets(); wait_s(120); CHECK(pm_sets() == writes && mode_back('2') && logged(L1_OVER) == 1);
    // opened at L1 and closed again, hot all along: not armed, and the mode still comes back once the closed Mac is cool
    phase4_lid(1); sim_temp = 84; until_level(LID_L1, 150); wait_s(3); CHECK(lid_state.reason && !strcmp(lid_state.reason, "average") && pm_is('1', '0'));
    phase4_lid(0); CHECK(!lid_state.level && !lid_state.armed && !lid_assertion && lid_low && ctl.avg >= 80);
    phase4_lid(1); wait_s(100); CHECK(!lid_state.regime && lid_low && pm_is('1', '0') && settings.lid_saved_ac == 2 && logged(L1_OVER) == 1);
    sim_temp = 57;
    for (int i = 0; i < 160 && lid_low; i++) wait_s(1);
    wait_s(3); CHECK(mode_back('2') && !lid_state.regime && !lid_state.level && logged(L1_OVER) == 2 && !sim_sleeps);
  } else if (!strcmp(test, "call")) {
    // a call since before the lid closed: held off while it is closed, its Automatic again once it opens
    one_peak(2); until_level(LID_L0, 80); wait_s(3);
    CHECK(mode_back('2') && quiet.active && awake_at_l0());
    // a choice made in the app at L1 waits for L1 to end, and wins over the saved mode
    one_peak(2); CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(5); CHECK(pm_is('1', '0') && settings.lid_saved_ac == 2);
    until_level(LID_L0, 140); wait_s(4); CHECK(mode_back('0') && settings.user_powermode[0] == 0 && !settings.pending[0]);
    // the user's own Low Power, chosen at L1: it stays on, and is no Low Power of fancurve's any more
    one_peak(0); CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); until_level(LID_L0, 260); wait_s(4);
    CHECK(mode_back('1') && settings.user_powermode[0] == 1);
    size_t writes = pm_sets(); wait_s(60); sim_temp = 101;
    for (int i = 0; i < 20 && !lid_state.spikes; i++) wait_s(0.5);
    sim_temp = 57; wait_s(20); CHECK(awake_at_l0() && pm_sets() == writes);
    CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(5); CHECK(mode_back('2'));
    // a mode set in System Settings at L1: Low Power again, as before, and the saved mode comes back
    one_peak(2); wait_s(20); pm_set("0\n");
    pthread_mutex_lock(&smc_lock); energy_due = 1; pthread_mutex_unlock(&smc_lock);
    wait_s(3); CHECK(pm_is('1', '0') && settings.lid_saved_ac == 2 && logged("lid awake: L1: Low Power not in effect") == 1);
    until_level(LID_L0, 500); wait_s(3); CHECK(mode_back('2') && awake_at_l0());
    phase4_lid(0); wait_s(5); CHECK(pm_is('0', '0') && settings.saved_powermode[0] == 2 && quiet.active);
    CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(5); CHECK(pm_is('2', '0'));
  }
  term(th);
  CHECK(!ftst() && !sim_assertions && !sim_fan_manual(0) && !sim_fan_manual(1) && !sim_order_bad && pm_is('2', '0') && settings.lid_saved_ac == -1);
}

static void until_guard(int state) {
  for (int i = 0; i < 160 && lid_guard.state.acted != state; i++) wait_s(1);
  CHECK(lid_guard.state.acted == state);
}

static void guard_closed_checks(void) {
  CHECK(!lid_state.regime && !lid_state.latched && !lid_assertion);
  if (nfans) CHECK(cur_act == ACT_MAX && ftst() == 1 && tg(0) == 5777 && tg(1) == 6100);
}

// Change one input after the last poll and dispatch under the same lock as the daemon's cycle.
static void test_guard_fresh(const char *test) {
  int dock = strstr(test, "dock") != NULL, stale = strstr(test, "uid") != NULL;
  int retry = strstr(test, "retry") != NULL, l3 = strstr(test, "l3") != NULL;
  phase4_lid(1); after_poll();
  if (stale) CHECK(!strcmp(ask("lid-guard-display 90 1"), "ok\n"));
  if (strstr(test, "report")) CHECK(!strcmp(ask("lid-guard-display 90 0"), "ok\n"));
  if (strstr(test, "lease")) CHECK(!strcmp(ask("lid-awake ac 90 0"), "ok\n"));
  pthread_mutex_lock(&smc_lock);
  CHECK(lid_observed == LID_CLOSED && !ext_now && mono() - lid_polled < BATT_EVERY);
  int previous_sleeps = sim_sleeps, previous_shutdowns = sim_shutdowns;
  if (dock) sim_ext = 1;
  else if (!stale) lid_sensors(0, 0);
  if (stale) sim_console = 502;
  lid_guard.state.acted = l3 ? GUARD_SHUTDOWN : GUARD_SLEEP;
  lid_guard.state.reason = "battery";
  lid_guard.sleeping = !retry;
  sleep_start(&lid_sleep, TRY_THERMAL, mono());
  if (retry) {
    shutdown_tick(mono());
    CHECK(sim_shutdowns == previous_shutdowns);
  } else {
    lid_apply(mono(), LID_ACT_NONE, l3 ? GUARD_SHUTDOWN : GUARD_SLEEP);
    if (l3) CHECK(!shutdown_time && access(DB_DIR "/last-shutdown", F_OK) != 0);
    else CHECK(sim_sleeps == previous_sleeps + stale);
  }
  pthread_mutex_unlock(&smc_lock);
}

static void test_guard_answer_switch(int mode, int sender) {
  phase4_lid(1); key_named("TB1T")->value = 40; until_guard(GUARD_ASK);
  Command cmd = {.kind = CMD_LID_GUARD_ANSWER, .mode = mode};
  pthread_mutex_lock(&smc_lock);
  int kick = 0;
  CHECK(sim_console == console_uid && !lid_guard_command(&cmd, sender, &kick));
  sim_console = 502;  // the fresh console differs before the next 10 s lid poll
  CHECK(lid_guard_evaluate(mono(), 0, 0, 63) == GUARD_NONE);
  CHECK(!lid_guard.answer && guard_asking(&lid_guard.state) && !lid_guard.sleeping);
  CHECK(!lid_guard_command(&cmd, sim_console, &kick));
  int action = lid_guard_evaluate(mono(), 0, 0, 63);
  CHECK(mode == ANSWER_KEEP ? action == GUARD_NONE && lid_guard.state.held : action == GUARD_SLEEP && lid_guard.sleeping);
  lid_guard_idle(LID_OPEN);
  lid_sensors(0, 0);
  pthread_mutex_unlock(&smc_lock);
}

static void test_lid_manual_floor_apple(void) {
  pthread_mutex_lock(&smc_lock);
  for (int curve = 0; curve <= 1; curve++) {
    int by_apple = 0, manual_won = 0;
    float asked = 0;
    key_named("F1Md")->b[0] = 0;
    setf("F1Tg", 5500);
    int act = curve ? ACT_CURVE : ACT_MANUAL;
    CHECK(apply(1, act, curve ? AGGRESSIVE.rpm[1] : 60, &AGGRESSIVE, 1, 60, 0,
                &by_apple, &asked, &manual_won, &fst[1]) == 0);
    CHECK(by_apple && MD(1) == 0 && tg(1) == 5500 && asked == 4180);
  }
  int by_apple = 0, manual_won = 0;
  float asked = 0;
  key_named("F1Md")->b[0] = 0;
  setf("F1Tg", 5500);
  CHECK(apply(1, ACT_MANUAL, 60, NULL, 0, -1, 0, &by_apple, &asked, &manual_won, &fst[1]) == 1);
  CHECK(!by_apple && MD(1) == 1 && tg(1) == 4180);
  pthread_mutex_unlock(&smc_lock);
}

static void test_guard_other_owner(const char *test) {
  phase4_lid(1); wait_s(45);
  pthread_mutex_lock(&smc_lock);
  float avg = ctl.avg; ctl.avg = 95;
  if (!strcmp(test, "owner-latch")) lid_state.latched = 1;
  else if (!strcmp(test, "owner-level")) lid_state.level = LID_L1;
  else sleep_start(&lid_sleep, TRY_PLAIN, mono());
  double first = lid_sleep.first;
  CHECK(lid_guard_evaluate(mono(), 0, 0, 95) == GUARD_NONE);
  CHECK(!lid_guard.state.acted && !lid_guard.sleeping && lid_sleep.first == first);
  lid_state.latched = 0; lid_state.level = LID_L0; sleep_went(&lid_sleep);
  ctl.avg = avg;
  pthread_mutex_unlock(&smc_lock);
}

// Another app holds PreventSystemSleep: only a thermal request puts the Mac to sleep, so the guard's first one is, at the
// sleep average ("average"), on the answer ("answer") and at a battery of 56 °C ("battery"), where a plain one used to end
// in a shutdown. When not even that works ("l3"), or macOS refuses every request ("l3-refused"), L3 still comes. Where only
// the reason is refused, the plain request made right after it sleeps the Mac if nothing prevents it ("fallback"), and L3
// comes if it is dropped ("l3-fallback").
static void test_guard_other(const char *test) {
  int l3 = !strncmp(test, "l3", 2), refused = !strcmp(test, "l3-refused"), fallback = strstr(test, "fallback") != NULL;
  sim_prevent = l3 ? 2 : !fallback;
  if (refused) sim_sleep_result = kIOReturnNoMemory;
  if (fallback) sim_thermal_result = kIOReturnUnsupported;
  phase4_lid(1);
  if (!strcmp(test, "answer")) {
    sim_temp = 84; until_guard(GUARD_ASK);
    CHECK(!sim_sleeps && !strcmp(ask("lid-guard-answer sleep"), "ok\n"));
  } else if (!strcmp(test, "average")) sim_temp = 91;
  else key_named("TB1T")->value = 56;
  until_guard(GUARD_SLEEP);
  if (l3) {
    until_guard(GUARD_SHUTDOWN); wait_s(1);
    double took = sim_shutdown_at[0] - sim_asked_at[0];
    CHECK(sim_shutdowns == 1 && !strcmp(shutdown_reason, "battery") && logged("lid guard: the sleep path failed") == 1);
    CHECK(!strcmp(sim_asked, refused ? "tptp" : fallback ? "tptptp" : "ttt"));
    CHECK(refused ? within(took, 15, 28) : within(took, 30, 43));  // the first cycle also waits for the Ftst unlock
    return;
  }
  CHECK(sleeps_in(2) == 1 && sim_sleeps == 1 + fallback && lid_guard.last.action == GUARD_SLEEP && lid_guard.last.woke_at > 0);
  CHECK(!strcmp(lid_guard.last.reason, fallback ? "battery" : test) && !lid_guard.state.acted);
  if (fallback) {
    CHECK(sleeps_in(120) >= 2 && !sim_shutdowns && !strncmp(sim_asked, "tptptp", 6) && !logged("the sleep path failed"));
    CHECK(logged("lid guard: sleep asked (Dark Wake Thermal Emergency): refused") == sim_sleeps / 2 &&
          logged("lid guard: sleep asked: accepted") == sim_sleeps / 2 && !logged("Emergency): accepted"));
    return;
  }
  if (!strcmp(test, "battery")) CHECK(sleeps_in(120) >= 2);  // still closed and hot after each wake
  CHECK(!sim_shutdowns && sim_asked[0] == 't' && strlen(sim_asked) == strspn(sim_asked, "t"));
}

static void test_guard_review(const char *test) {
  if (!strncmp(test, "fresh-", 6)) { test_guard_fresh(test); return; }
  if (!strncmp(test, "owner-", 6)) { test_guard_other_owner(test); return; }
  if (!strcmp(test, "switch-keep")) { test_guard_answer_switch(ANSWER_KEEP, 501); return; }
  if (!strcmp(test, "switch-sleep")) { test_guard_answer_switch(ANSWER_SLEEP, 0); return; }
  if (!strcmp(test, "manual-floor-apple")) { test_lid_manual_floor_apple(); return; }
  if (!strncmp(test, "desk-", 5)) {
    if (!strcmp(test, "desk-report")) CHECK(!strcmp(ask("lid-guard-display 180 0"), "ok\n"));
    phase4_lid(1); sim_temp = 91; until_guard(GUARD_SLEEP); wait_s(4);
    int n = sim_sleeps;
    capability(40, 0); sim_slept += 1800; sim_temp = 40;
    if (!strcmp(test, "desk-report")) sim_ext = 1;
    capability(0, 0x1b); wait_s(7);
    CHECK(sim_sleeps == n && !lid_guard.state.acted && !lid_guard.display_until && lid_guard.last.woke_at > 0);
    sim_ext = 1; wait_s(50);
    CHECK(ext_now && sim_sleeps == n && !sim_shutdowns && !lid_guard.state.acted);
  } else if (!strcmp(test, "ask-sleep")) {
    phase4_lid(1); sim_temp = 84; until_guard(GUARD_ASK);
    cpu_off_for(300); sim_temp = 40; wait_s(45);
    CHECK(!lid_guard.state.acted && !lid_guard.last.action && !lid_guard.asked && !pm_sets());
    sim_temp = 84; until_guard(GUARD_ASK);
    CHECK(!strcmp(ask("lid-guard-answer keep"), "ok\n")); wait_s(6);
    cpu_off_for(60); sim_temp = 95; wait_s(55);
    CHECK(lid_guard.state.held && !lid_guard.state.acted && !sim_sleeps);
  } else if (!strcmp(test, "close")) {
    sim_temp = 92; wait_s(60);
    lid_sensors(1, 1); wait_s(29);
    CHECK(!sim_sleeps && !lid_guard.state.acted && !lid_guard.last.action);
    until_guard(GUARD_SLEEP);
    CHECK(sim_sleeps == 1);
  } else if (!strncmp(test, "cool", 4)) {
    int user_low = !strcmp(test, "cool-user"), guard_low = !strcmp(test, "cool-low");
    sim_sleep_off = 1; sim_sleep_result = kIOReturnNotPermitted;
    if (user_low) {
      CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(12);
      CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == -1);
    }
    phase4_lid(1);
    if (guard_low) {
      sim_temp = 84; until_guard(GUARD_LOW_POWER); wait_s(8);
      CHECK(pm_is('1', '0'));
    }
    sim_temp = 91; until_guard(GUARD_SLEEP); wait_s(12);
    sim_temp = 45; wait_s(45);
    CHECK(lid_guard.state.acted == GUARD_SLEEP && cur_act == ACT_MAX && sleep_asking(&lid_sleep));
    wait_s(180);
    int n = sim_sleeps;
    wait_s(50);
    CHECK(sim_sleeps == n && lid_guard.state.acted == (guard_low || user_low ? GUARD_LOW_POWER : GUARD_NONE));
    CHECK(cur_act != ACT_MAX && !sleep_asking(&lid_sleep) && !sim_shutdowns);
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "error not asking\n"));
    sim_temp = 91; until_guard(GUARD_SLEEP);
    CHECK(sim_sleeps > n && lid_sleep.tries == 1);
  } else if (!strcmp(test, "odd-closed-sleep")) {
    sim_sleep_off = 1; sim_sleep_result = kIOReturnNotPermitted;
    phase4_lid(1); key_named("TB1T")->value = 46; until_guard(GUARD_SLEEP); wait_s(12);
    int before = sim_sleeps;
    key_named("TB0T")->value = key_named("TB1T")->value = 0;
    wait_s(400);
    CHECK(batt_now == BATT_ODD && lid_observed == LID_CLOSED && ctl.avg < 80);
    CHECK(lid_guard.state.acted == GUARD_SLEEP && sleep_asking(&lid_sleep) && cur_act == ACT_MAX);
    CHECK(sim_sleeps > before && !sim_shutdowns);
  } else if (!strcmp(test, "manual-floor")) {
    CHECK(!strcmp(ask("manual 100 0"), "ok\n")); wait_s(9);
    CHECK(cur_act == ACT_MANUAL && tg(0) == 5777 && tg(1) == 6100);
    phase4_lid(1); key_named("TB1T")->value = 40; until_guard(GUARD_ASK); wait_s(6);
    CHECK(cur_act == ACT_MANUAL && tg(0) == 5777 && tg(1) == 6100);
    CHECK(!strcmp(ask("manual 10 0"), "ok\n")); wait_s(7);
    CHECK(cur_act == ACT_CURVE && tg(0) == 2800 && tg(1) == fan1_level(2800));
  } else {
    int odd = !strcmp(test, "odd"), ladder = !strcmp(test, "odd-ladder"), off = !strcmp(test, "off-hot");
    int odd_dock = !strcmp(test, "odd-dock");
    if (ladder) lid_arm_and_close();
    else phase4_lid(1);
    if (ladder) key_named("TB1T")->value = 40;
    else sim_temp = 84;
    if (ladder) wait_s(35); else until_guard(GUARD_LOW_POWER);
    wait_s(12); CHECK(pm_is('1', '0'));
    if (off) {
      CHECK(ctl.avg >= 80 && !strcmp(ask("lid-guard off"), "ok\n"));
      wait_s(15); CHECK(pm_is('0', '0') && settings.lid_guard_saved[0] == -1);
    } else if (odd || ladder) {
      lid_sensors(0, 0); sim_temp = 50;
      key_named("TB0T")->value = key_named("TB1T")->value = 0;
      wait_s(250); CHECK(batt_now == BATT_ODD && pm_is('1', '0') && ctl.avg < 80);
      wait_s(75); CHECK(pm_is('0', '0') && settings.lid_guard_saved[0] == -1 && settings.lid_saved_ac == -1);
    } else {
      sim_ext = 1; wait_s(30); CHECK(ext_now && !lid_guard.state.acted && pm_is('1', '0'));
      if (odd_dock) {
        sim_temp = 50;
        key_named("TB0T")->value = key_named("TB1T")->value = 0;
        wait_s(400);
        CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == 0 && batt_now == BATT_ODD && ctl.avg < 80);
        key_named("TB1T")->value = 31.5;
      }
      sim_temp = 50; wait_s(120);
      CHECK(lid_observed == LID_CLOSED && pm_is('0', '0') && settings.lid_guard_saved[0] == -1);
    }
  }
}

static void test_lid_guard(pthread_t th, const char *test) {
  sim_peer = 501;
  wait_s(15);
  if (!strcmp(test, "desktop")) {
    sim_temp = 100; wait_s(70);
    CHECK(!has("\"lid_guard\":") && !sim_sleeps && !sim_shutdowns);
    CHECK(!strcmp(ask("lid-guard off"), "error no lid\n"));
    CHECK(!strcmp(ask("lid-guard-answer keep"), "error no lid\n"));
    CHECK(!strcmp(ask("lid-guard-display 90 1"), "error no lid\n"));
    term(th);
    return;
  }
  CHECK(settings.lid_guard && has("\"lid_guard\":{\"enabled\":true,\"state\":\"idle\""));
  if (!strncmp(test, "review-", 7)) {
    test_guard_review(test + 7);
  } else if (!strncmp(test, "other-", 6)) {
    test_guard_other(test + 6);
  } else if (!strcmp(test, "reboot")) {
    CHECK(settings.lid_awake && shutdown_time > 0 && !strcmp(shutdown_reason, "battery"));
    CHECK(settings.lid_guard_saved[0] == 0 && pm_is('1', '0') && !sim_sleeps && !sim_shutdowns && !lid_assertion);
    phase4_lid(0); wait_s(20);
    CHECK(settings.lid_guard_saved[0] == -1 && pm_is('0', '0'));
  } else if (!strcmp(test, "restart")) {
    CHECK(settings.lid_guard_saved[0] == 2 && pm_is('1', '0') && !lid_guard.last.action);
    phase4_lid(0); wait_s(20);
    CHECK(settings.lid_guard_saved[0] == -1 && pm_is('2', '0'));
  } else if (!strcmp(test, "air")) {
    CHECK(!nfans && !has("\"lid_awake\":") && !strcmp(ask("lid-awake ac 90"), "error no fans\n"));
    CHECK(!strcmp(ask("lid-trip 85"), "error no fans\n"));
    sim_peer = 502;  // a signed app in another session can toggle the global guard setting
    CHECK(!strcmp(ask("lid-guard off"), "ok\n"));
    CHECK(!strcmp(ask("lid-guard on"), "ok\n"));
    CHECK(!strcmp(ask("lid-guard-display 90 0"), "error permission denied\n"));
    sim_peer = 501;
    CHECK(!strcmp(ask("lid-guard-display 90 0"), "ok\n"));
    CHECK(!strcmp(ask("lid-guard-answer keep"), "error not asking\n"));
    // Both temperature limits still apply with no fan available.
    phase4_lid(1); key_named("TB1T")->value = 56; until_guard(GUARD_SLEEP);
    CHECK(cur_act == ACT_APPLE && sim_sleeps && !strcmp(lid_guard.last.reason, "battery") && !sim_shutdowns && !sim_smc_writes);
    phase4_lid(0); until_guard(GUARD_NONE);
    key_named("TB1T")->value = 31.5; sim_temp = 92;
    phase4_lid(1); until_guard(GUARD_SLEEP);
    CHECK(!strcmp(lid_guard.last.reason, "average") && !sim_smc_writes);
  } else if (!strcmp(test, "displays")) {
    sim_console = sim_peer = 502;  // the fresh report belongs to the new console, even before the next lid poll
    CHECK(!strcmp(ask("lid-guard-display 30 1"), "ok\n"));
    phase4_lid(1); key_named("TB1T")->value = 40; wait_s(10);
    CHECK(!lid_guard.state.acted && !ext_now && !sim_sleeps);
    until_guard(GUARD_ASK);  // the report expired and nobody else reports a display
    sim_ext = 1; until_guard(GUARD_NONE);
    CHECK(ext_now && !sim_sleeps && !sim_shutdowns);
    sim_peer = 501;
    CHECK(!strcmp(ask("lid-guard-display 90 0"), "error permission denied\n"));
    sim_console = 501;
    sim_peer = 0;  // "none" cannot hide a display that another source sees
    CHECK(!strcmp(ask("lid-guard-display 90 0"), "ok\n"));
    sim_peer = 501;
    wait_s(60);
    CHECK(!lid_guard.state.acted && !lid_guard.last.action && ext_now && lid_guard.display_until > uptime());
    sim_ext = 0;
    CHECK(!strcmp(ask("lid-awake ac 90 1"), "ok\n"));  // a live lease's bit also works if the ladder never armed
    CHECK(!strcmp(ask("lid-guard-display 90 0"), "ok\n"));  // "none" cannot hide a positive lease bit
    wait_s(45);
    CHECK(!lid_guard.state.acted && !ext_now && !lid_assertion);
    until_guard(GUARD_ASK);
    CHECK(mkdir(SETTINGS_DIR "/settings.tmp", 0755) == 0);
    CHECK(!strcmp(ask("lid-guard off"), "error cannot save settings\n") && settings.lid_guard && guard_asking(&lid_guard.state));
    CHECK(rmdir(SETTINGS_DIR "/settings.tmp") == 0);
    CHECK(!strcmp(ask("lid-guard off"), "ok\n"));
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "error not asking\n"));
    wait_s(65);
    CHECK(!lid_guard.state.acted && !lid_guard.last.action && !sim_sleeps && !pm_sets());
    CHECK(strstr(settings_file(), "lid_guard=0\n"));
    CHECK(!strcmp(ask("lid-guard on"), "ok\n"));
    until_guard(GUARD_ASK);
    after_poll(); lid_sensors(0, 0); // physically open, the cached observation can still say closed
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "error not asking\n"));
    until_guard(GUARD_NONE);
  } else if (!strcmp(test, "ladder")) {
    // macOS is awake outside our regime, then our assertion takes over after opening and arming.
    phase4_lid(1); key_named("TB1T")->value = 40; until_guard(GUARD_ASK);
    key_named("TB1T")->value = 31.5; phase4_lid(0); until_guard(GUARD_NONE);
    CHECK(!lid_guard.state.acted && !sleep_asking(&lid_sleep));
    CHECK(!strcmp(ask("lid-awake ac 30 0"), "ok\n")); wait_s(6); phase4_lid(1);
    CHECK(lid_assertion && lid_state.regime && !lid_guard.state.acted);
    wait_s(20); // somebody else can still keep the Mac awake after our lease expires
    CHECK(lid_state.latched && !lid_assertion && sim_sleeps > 0 && !lid_guard.sleeping && !lid_guard.state.acted);
    key_named("TB1T")->value = 40; wait_s(45);
    CHECK(lid_state.regime && lid_state.latched && !lid_guard.state.acted);
    phase4_lid(0);
    CHECK(!lid_state.latched && !sleep_asking(&lid_sleep) && !lid_guard.last.action);
    phase4_lid(1); until_guard(GUARD_ASK);
    CHECK(!lid_state.regime && !lid_state.latched);
  } else if (!strcmp(test, "flow")) {
    CHECK(!strcmp(ask("profile ac apple"), "ok\n"));
    CHECK(!strcmp(ask("manual 10 0"), "ok\n")); wait_s(8);
    CHECK(cur_act == ACT_MANUAL && ftst() == 1);
    sim_temp = 84; phase4_lid(1); until_guard(GUARD_ASK);
    CHECK(cur_act == ACT_CURVE && cur_curve == &AGGRESSIVE && manual.active && ftst() == 1 && !sim_sleeps);
    double asked = lid_guard.asked;
    CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(6);
    CHECK(quiet.active && cur_act == ACT_CURVE && cur_curve == &AGGRESSIVE);
    CHECK(mkdir(SETTINGS_DIR "/settings.tmp", 0755) == 0);
    until_guard(GUARD_LOW_POWER); wait_s(10);
    CHECK(pm_is('2', '0') && has("\"error\":\"cannot save settings\"") && !lid_guard.last.low_power);
    CHECK(rmdir(SETTINGS_DIR "/settings.tmp") == 0);
    wait_s(65);
    CHECK(lid_guard.asked == asked && has("\"action\":\"low_power\",\"reason\":\"average\",\"low_power\":true"));
    CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == 2);
    CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(10);
    CHECK(pm_is('1', '0') && settings.pending[0]);
    sim_battery = 1; wait_s(20);
    CHECK(pm_is('0', '1') && settings.lid_guard_saved[0] == -1 && settings.lid_guard_saved[1] == 0);
    sim_battery = 0; wait_s(20);
    CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == 0 && settings.lid_guard_saved[1] == -1);
    pm_set("2\n"); wait_s(75);  // the user changes it in System Settings while the guard owns this source
    CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == 2 && settings.user_powermode[0] == 2);
    sim_peer = 502; CHECK(!strcmp(ask("lid-guard-answer sleep"), "error permission denied\n")); sim_peer = 501;
    set_unsigned(1); CHECK(!strcmp(ask("lid-guard-answer sleep"), "error permission denied\n")); set_unsigned(0);
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "ok\n"));
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "error not asking\n"));
    until_guard(GUARD_SLEEP);
    CHECK(sim_sleeps && !awake_held && has("\"action\":\"sleep\",\"reason\":\"answer\",\"low_power\":true"));
    guard_closed_checks();
    phase4_lid(0); wait_s(10);
    CHECK(!lid_guard.state.acted && pm_is('1', '0') && lid_guard.last.action == GUARD_SLEEP);
    sim_temp = 60; wait_s(85);
    CHECK(pm_is('2', '0') && settings.lid_guard_saved[0] == -1 && quiet.active && energy_yield[0]);
  } else if (!strcmp(test, "wake")) {
    phase4_lid(1); key_named("TB1T")->value = 56; until_guard(GUARD_SLEEP);
    // macOS may still own the fans at the first request while the normal Ftst unlock settles.
    CHECK(cur_act == ACT_MAX && (MD(0) == 1 || MD(0) == 3) && (MD(1) == 1 || MD(1) == 3));
    wait_s(7);
    guard_closed_checks();
    for (int i = 0; i < 2; i++) {
      int n = sim_sleeps;
      capability(40, 0);
      CHECK(asleep && !ftst() && !sim_fan_manual(0) && !sim_fan_manual(1));
      sim_slept += 60; capability(0, 0x19); wait_s(29);
      CHECK(dark_wake && sim_sleeps == n && lid_guard.last.woke_at > 0 && !sim_shutdowns && !lid_sleep.ready);
      until_guard(GUARD_SLEEP); wait_s(7);
      CHECK(sim_sleeps == n + 1);
      guard_closed_checks();
    }
    cpu_off_for(0.7); wait_s(4);
    CHECK(!asleep && dark_wake && lid_sleep.fails == 1 && !lid_sleep.ready && !sim_shutdowns);
    phase4_lid(0); until_guard(GUARD_NONE);
    CHECK(!lid_guard.state.acted && !lid_guard.last.woke_at && !sleep_asking(&lid_sleep)); // the new attempt only bounced
  } else if (!strcmp(test, "crash") || !strcmp(test, "stop")) {
    phase4_lid(1); key_named("TB1T")->value = 40; until_guard(GUARD_LOW_POWER); wait_s(10);
    CHECK(pm_is('1', '0') && settings.lid_guard_saved[0] == 2);
    if (!strcmp(test, "crash")) return; // the process exits without the stop path
    term(th);
    CHECK(pm_is('2', '0') && settings.lid_guard_saved[0] == -1 && !ftst() && !sim_order_bad);
    return;
  } else {
    // Keep silences the average and Max cooling trips, but every battery limit still counts.
    phase4_lid(1); sim_temp = 84; until_guard(GUARD_ASK);
    CHECK(!strcmp(ask("lid-guard-answer keep"), "ok\n")); wait_s(7);
    CHECK(lid_guard.state.held && has("\"asking_since\":null,\"held\":true"));
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "error not asking\n"));
    sim_temp = 95; wait_s(55);
    CHECK(!sim_sleeps && !lid_guard.last.action);
    sim_fail = 1; wait_s(17);
    CHECK(cur_act == ACT_MAX && !sim_sleeps && !sim_shutdowns);
    sim_fail = 0; sim_temp = 65;
    key_named("TB1T")->value = 40; until_guard(GUARD_LOW_POWER); wait_s(10);
    CHECK(pm_is('1', '0') && lid_guard.state.held && !sim_sleeps && lid_guard.last.low_power);
    sim_sleep_off = 1; sim_sleep_result = kIOReturnNotPermitted;
    key_named("TB1T")->value = 45; until_guard(GUARD_SLEEP);
    guard_closed_checks();
    CHECK(sim_sleeps && lid_sleep.ready && !sim_shutdowns && has("\"sleep_disabled\":true"));
    if (!strcmp(test, "rising")) {
      key_named("TB1T")->value = 50; wait_s(25);
      CHECK(!sim_shutdowns && lid_guard.state.acted == GUARD_SLEEP);
      key_named("TB1T")->value = 51;
    } else key_named("TB1T")->value = 55;
    until_guard(GUARD_SHUTDOWN); wait_s(5);
    const char *reason = !strcmp(test, "rising") ? "battery_rising" : "battery";
    CHECK(sim_shutdowns == 1 && settings.lid_guard && !strcmp(shutdown_reason, reason) && has("\"last_shutdown\":{"));
    struct stat record;
    CHECK(!stat(DB_DIR "/last-shutdown", &record) && record.st_size == L3_RECORD);
    if (!strcmp(test, "keep")) { CHECK(settings.lid_awake); return; } // shutdown/reboot skips handback
  }
  term(th);
  CHECK(!ftst() && !sim_assertions && !sim_fan_manual(0) && !sim_fan_manual(1) && !sim_order_bad && sim_unmanaged_max < 1);
}

#ifdef DEV_PROBES
// The dev build ("dev", built with -DDEV_PROBES): never an SMC write; the dev commands from root and the trusted app only;
// the ladder on the readings with R6's limits: L1 logged, L2 asks for the sleep, which goes through; the Mac wakes with
// the lid still closed and hot: a new try at once (none came before the fix), refused on purpose, one plain and two
// thermal requests (the plain one does not count for L3: 25 Dec 2026), so L3 writes its line and record. In the regime the guard stays out; with no lease it takes over.
static void test_dev(pthread_t th) {
  wait_s(12);
  CHECK(has("\"keep_awake\":{\"enabled\":false") && !strcmp(ask("dev thresholds test"), "ok\n") && logged("dev: thresholds test") == 1);
  set_unsigned(1);
  CHECK(!strcmp(ask("dev l3 real"), "error permission denied\n") && !logged("dev: L3 runs"));
  const char *others[] = {"dev lid ac 600", "dev sleep", "dev thresholds test", "dev sleep-refused on"};
  for (int i = 0; i < 4; i++) CHECK(!strcmp(ask(others[i]), "error permission denied\n"));
  CHECK(!logged("dev: lid lease") && !logged("dev: sleep asked") && logged("dev: thresholds test") == 1 && !logged("refused on purpose"));
  set_unsigned(0);
  CHECK(!strcmp(ask("dev l3 real"), "ok\n") && logged("dev: L3 runs /sbin/shutdown for real") == 1);
  CHECK(!strcmp(ask("dev l3 log"), "ok\n") && logged("dev: L3 only logs") == 1);
  CHECK(!strcmp(ask("dev lid ac 0"), "error bad value\n") && !strcmp(ask("dev x"), "error bad value\n"));
  sim_peer = 0; CHECK(!strcmp(ask("dev lid ac 600"), "ok\n")); sim_peer = getuid();
  wait_s(11);  // armed with the lid open: battery at 30.5 °C, under 38
  sim_clamshell = 1; key_named("MSLD")->b[0] = 1; wait_s(11);
  CHECK(logged("dev: lid ladder L1: Low Power (logged only) (battery)") == 1 && !sim_sleeps);
  key_named("TB1T")->value = 31.5; wait_s(21);
  CHECK(logged("dev: lid ladder L2: sleep (battery)") == 1 && logged("dev: sleep asked: accepted") >= 1 && sim_sleeps >= 1);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(has("\"state\":\"asleep\""));
  sim_peer = 0; CHECK(!strcmp(ask("dev sleep-refused on"), "ok\n")); sim_peer = getuid();
  sim_slept += 600; wait_s(3);  // the daemon sees the wake on its clocks, before the notification
  CHECK(logged("dev: sleep confirmed") == 1 && logged("dev: lid ladder L2: sleep (battery)") == 2 && logged("dev: sleep asked: refused") == 1 && !logged("lid guard: closed-lid cooling on"));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(25);
  CHECK(logged("dev: sleep asked: refused") == 1 && !logged("L3 possible") &&
        logged("dev: sleep asked (Dark Wake Thermal Emergency): refused") == 1);
  wait_s(15);
  CHECK(logged("dev: sleep asked (Dark Wake Thermal Emergency): refused") == 2 && logged("dev: the sleep path failed: L3 possible") == 1);
  key_named("TB1T")->value = 32.5; wait_s(21);
  char rec[L3_RECORD + 1] = "";
  FILE *f = fopen(DB_DIR "/last-shutdown", "r");
  if (f) { rec[fread(rec, 1, L3_RECORD, f)] = 0; fclose(f); }
  CHECK(logged("L3 would run /sbin/shutdown -h now (battery)") == 1 && strlen(rec) == L3_RECORD && !strncmp(rec, "shutdown ", 9));
  wait_s(60);
  CHECK(!sim_shutdowns && has("\"enabled\":false,\"armed\":false,\"regime\":true,\"level\":3"));
  CHECK(!strcmp(ask("dev sleep emergency"), "ok\n"));
  wait_s(7);
  CHECK(logged("dev: sleep asked (Dark Wake Thermal Emergency): accepted") >= 1 && !strcmp(sim_sleep_reason, "Dark Wake Thermal Emergency"));
  sim_clamshell = 0; key_named("MSLD")->b[0] = 0; wait_s(11);
  CHECK(logged("dev: lid ladder back to L0 (lid open)") == 1);
  // (26 Dec 2026) the dev build writes no energy mode, so a spike has no Low Power to wait for: L2 at once
  key_named("TB0T")->value = key_named("TB1T")->value = 25;
  sim_peer = 0; CHECK(!strcmp(ask("dev lid ac 600"), "ok\n")); sim_peer = getuid();
  wait_s(20); phase4_lid(1); sim_temp = 101; wait_s(11);
  CHECK(logged("dev: lid ladder L2: sleep (spike)") == 1 && !logged("(logged only) (spike)") && !pm_sets());
  sim_temp = 56; phase4_lid(0); wait_s(100);
  sim_peer = 0; CHECK(!strcmp(ask("dev lid ac off"), "ok\n")); sim_peer = getuid();
  sim_temp = 56; key_named("TB0T")->value = key_named("TB1T")->value = 25; wait_s(30);
  phase4_lid(1); until_guard(GUARD_ASK);
  CHECK(!strcmp(lid_guard.state.reason, "average"));
  until_guard(GUARD_LOW_POWER);
  CHECK(logged("dev: lid guard: Low Power (logged only) (average)") == 1 && !pm_sets());
  sim_temp = 61; until_guard(GUARD_SLEEP);
  CHECK(logged("lid guard: sleep requested (average)") == 1 && logged("dev: lid ladder") == 7);  // 5 before the spike above was added
  sim_sleep_result = kIOReturnNotPermitted; key_named("TB1T")->value = 32.5;
  until_guard(GUARD_SHUTDOWN);
  CHECK(!sim_shutdowns && has("\"last_shutdown\":{") && logged("L3 would run /sbin/shutdown -h now (battery)") == 2);
  phase4_lid(0); CHECK(!strcmp(ask("dev l3 real"), "ok\n"));
  phase4_lid(1); until_guard(GUARD_SHUTDOWN); wait_s(5);
  CHECK(sim_shutdowns == 1 && settings.lid_guard);
  term(th);
  CHECK(sim_smc_writes == 0);
}
#endif
static void test_m5x(pthread_t th) {
  // F14. the SMC showed one fan at startup: the second is found within a minute and driven
  wait_s(12);
  // no battery keys and no lid: neither in the status, one line each at the start
  CHECK(logged("battery temperature: none on this Mac") == 1 && logged("lid: none on this Mac") == 1 && !has("battery_temp") && !has("\"lid\":"));
  sim_temp = 80; wait_s(65);
  CHECK(md(0) == 1 && md(1) == 0 && has("\"fans\":[{\"by_apple\":false,\"error\":false}]"));
  sim_fans = 2; wait_s(70);
  CHECK(logged("fans found: 2") == 1 && md(1) == 1 && tg(1) == 3200 && has(BOTH_OK));
  // a count that later reads lower does not drop a fan that may be ours
  sim_fans = 1; wait_s(70);
  CHECK(strstr(st(), F1_ERROR) && has("\"error\":false},{"));
  sim_fans = 2; wait_s(7);
  CHECK(md(0) == 1 && md(1) == 1 && has(BOTH_OK));
  // (5 Dec, F1) at 106 °C fan 1 refuses manual: fan 0 stays at maximum all the time, it is not given back with it
  sim_refuse_f1 = 1; sim_temp = 106; wait_s(12);
  int dips = 0;
  for (int i = 0; i < 100; i++) { wait_s(1); dips += !(md(0) == 1 && tg(0) == 5777); }
  CHECK(dips == 0 && md(1) == 0 && strstr(st(), F1_ERROR) && has("\"reason\":\"emergency\"") && logged("retrying every cycle") == 1);
  sim_refuse_f1 = 0; wait_s(6);
  CHECK(md(0) == 1 && md(1) == 1 && tg(1) == 5777 && has(BOTH_OK));
  // (5 Dec, F2) a mode key that takes no write: the target left on the fans by the failed take is ours, it does not
  // show that Apple spins them that fast
  sim_temp = 80; CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(8);
  CHECK(md(0) == 0 && md(1) == 0 && tg(0) == 0);
  sim_md_readonly = 1; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(md(0) == 0 && !strstr(st(), "\"by_apple\":true") && has(BOTH_ERROR) && !logged("Apple keeps them higher"));
  sim_md_readonly = 0; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(7);
  CHECK(md(0) == 1 && md(1) == 1 && has(BOTH_OK));
  // (5 Dec, F3) a power source that cannot be read may be the battery: at 10 % the Mac is not kept awake
  CHECK(sim_assertions == 1 && has("\"keep_awake_blocked\":null"));
  sim_charge = 10; sim_source_unknown = 1; wait_s(7);
  CHECK(sim_assertions == 0 && has("\"keep_awake_blocked\":\"battery_low\"") && has("\"power_source\":\"ac\""));
  sim_charge = 80; wait_s(65);
  CHECK(sim_assertions == 1 && has("\"keep_awake_blocked\":null"));
  sim_source_unknown = 0;
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// Ten fans whose writes are confirmed and change nothing, stopped in the middle of a cycle: how long the daemon
// takes to exit. run.sh compares it with ExitTimeOut in the two launchd plists.
static void test_stop10(pthread_t th) {
  wait_s(12); sim_temp = 80; wait_s(65);
  CHECK(mdn(0) == 1 && mdn(9) == 1);
  // No wait_s from here: the daemon stops by itself in the middle of a cycle and would never park again.
  sim_writes_ignored = 1; sim_stop_at_write = 1; sim_temp = 97;
  pthread_mutex_lock(&vt_lock); vt_limit += 400; pthread_mutex_unlock(&vt_lock);
  for (int i = 0; i < 100000 && !stop; i++) usleep(200);
  CHECK(stop);
  stop = 1; pthread_join(th, NULL);
  printf("stop10: stop took %.1f s\n", vnow() - sim_stop_at);
  FILE *f = fopen(RUN_DIR "/stop_seconds", "w");
  if (f) { fprintf(f, "%d\n", (int)ceil(vnow() - sim_stop_at)); fclose(f); }
}

// --- A fan that does not turn (9 Dec 2026) ----------------------------------------------------------------------------
// The 16" M1 Pro of 9 Dec 2026: Quiet Fans on and off two seconds apart, right after a stress test. The fans went to
// Apple from speed and came back at 5000 rpm; the SMC confirmed manual and target, and both read 0 rpm for about 13 s
// with the state saying level 4 and no error. The restart lag (sim_coast, sim_rpm) does the same here.
// How many fans the state says do not turn.
static int stalled_fans(void) {
  int n = 0;
  for (const char *p = st(); (p = strstr(p, "\"not_turning\":true")); p++) n++;
  return n;
}
// Quiet Fans on, then off about `gap` seconds later: the fans go to Apple, which stops them (target 0), then back to
// the profile. Returns right after the command that takes them back.
static void quiet_flip(double gap) {
  wait_s(1);
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(1);
  CHECK(MD(0) != 1 && MD(1) != 1 && tg(0) == 0 && tg(1) == 0 && stalled_fans() == 0);
  wait_s(gap - 1);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
}
// One second at a time from the take: when both fans are found not turning (flagged, -1 never) and when that is over
// (cleared); seen: any fan was; maxed: seconds with both not turning and at their maximum; unmaxed: seconds, after
// that, with both still not turning and one below its maximum; dips: seconds, once both are ours, with a fan not in
// manual or below floor rpm (the target asked for).
typedef struct { int flagged, cleared, seen, maxed, unmaxed, dips; } Watch;
static Watch watch(int seconds, float floor0, float floor1) {
  Watch w = {-1, -1, 0, 0, 0, 0};
  float mx0 = getf("F0Mx"), mx1 = getf("F1Mx");
  for (int i = 1, taken = 0; i <= seconds; i++) {
    wait_s(1);
    int n = stalled_fans();
    taken |= MD(0) == 1 && MD(1) == 1;
    w.seen |= n > 0;
    if (n == 2 && w.flagged < 0) w.flagged = i;
    if (n == 0 && w.flagged >= 0 && w.cleared < 0) w.cleared = i;
    int at_max = tg(0) == mx0 && tg(1) == mx1;
    w.unmaxed += n == 2 && w.maxed && !at_max;
    w.maxed += n == 2 && at_max;
    w.dips += taken && !(MD(0) == 1 && MD(1) == 1 && tg(0) >= floor0 - 50 && tg(1) >= floor1 - 50);
  }
  return w;
}
// "stall": the M1 Pro (mode in F0Md, no Ftst). "stall-m4": the M4 laptop, where macOS holds the fans and Ftst is 1
// while they are ours: there a fan on automatic is driven by nobody, and the maximum while it does not turn must
// never leave one so.
static void test_stall(pthread_t th, int m4) {
  float mx0 = getf("F0Mx"), mx1 = getf("F1Mx");
  // Aggressive's level 2 on each fan's limits (level_rpm): 3500 rpm and fan 1's share of it on the M4 (5777 and 6100
  // rpm at most: 3696), 3500 on both fans of the M1 Pro, which reach it. (9 Dec 2026: the levels are each fan's; this
  // scenario was written with 3500 on both.)
  float l0 = level_rpm(&AGGRESSIVE, 2, getf("F0Mn"), mx0), l1 = level_rpm(&AGGRESSIVE, 2, getf("F1Mn"), mx1);
  char line[200], want[96];
  snprintf(want, sizeof want, "\"level\":2,\"curve_level\":2,\"target_rpm\":%.0f,\"reason\":\"curve\"", l0);
  wait_s(12);
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  sim_temp = m4 ? 69 : 71; wait_s(70);  // level 2 (the M4's E core reads 3 °C more)
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == l0 && tg(1) == l1 && has(BOTH_OK) && stalled_fans() == 0);
  // 1. Taken back while they coast: 0 rpm in manual. After 10 s both are not turning: one line each, the state says
  // so, and from the next cycle each has its maximum, written once, in manual all along (no mode 0 written, never
  // below level 2). A reading that cannot be taken changes nothing. When they turn, a line each, and level 2 again.
  // On the M4 the take waits for the unlock (Ftst to 1, about 4 s), so the coast is longer there.
  sim_coast = m4 ? 25 : 30;
  quiet_flip(2);
  int zero = sim_md_zero;
  Watch w = watch(m4 ? 20 : 16, l0, l1);
  CHECK(w.flagged >= (m4 ? 12 : 10) && w.flagged <= (m4 ? 18 : 12) && w.cleared < 0 && w.dips == 0);
  CHECK(has(want) && !strstr(st(), "\"error\":true"));
  for (int f = 0; f < 2; f++) {
    snprintf(line, sizeof line, "fan %d is not turning: 0 rpm for 10 s in manual at %.0f rpm: its target goes to its maximum, "
             "%.0f rpm, until it turns", f, f ? l1 : l0, f ? mx1 : mx0);
    CHECK(logged(line) == 1);
  }
  CHECK(tg(0) == mx0 && tg(1) == mx1 && w.maxed >= 1);
  if (!m4) {
    sim_ac_bogus = 1;
    Watch b = watch(10, l0, l1);
    sim_ac_bogus = 0;
    CHECK(b.cleared < 0 && b.dips == 0 && stalled_fans() == 2 && !logged("turns again"));
  }
  w = watch(m4 ? 16 : 10, l0, l1);
  CHECK(w.cleared > 0 && w.dips == 0 && sim_md_zero == zero && logged("fan 0 turns again: ") == 1 && logged("fan 1 turns again: ") == 1);
  snprintf(line, sizeof line, "fan 0 turns again: %.0f rpm after ", mx0);
  CHECK(logged(line) == 1);
  wait_s(6);
  CHECK(tg(0) == l0 && tg(1) == l1 && has(BOTH_OK) && stalled_fans() == 0);
  if (m4) {
    // Ftst at 1 all along with the fans ours: never one on automatic, never one in manual below its minimum
    CHECK(sim_unmanaged_max < 1 && sim_badtg_max < 1 && sim_order_bad == 0 && sim_stray == 0);
    printf("stall-m4: longest time with Ftst at 1 and a fan on automatic %.1f s\n", sim_unmanaged_max);
  }
  if (!m4) {
    // 2. The incident: level 4 then, 5000 rpm, which was past each fan's maximum; on each fan's limits (9 Dec 2026)
    // level 4 is 4031 and 4522 rpm, so the maximum is level 5 here (86 °C). The take at 0 rpm for about 13 s: found
    // after 10, and the state keeps saying level 5 with no error; then written again once (mode and target, the same
    // values: the kick) in the cycle where they turn, and nothing more. (More than 10 minutes after 1: its lines.)
    sim_temp = 88; wait_s(600);
    CHECK(tg(0) == mx0 && tg(1) == mx1 && has("\"level\":5"));
    sim_coast = 15;
    quiet_flip(2);
    zero = sim_md_zero;
    w = watch(12, mx0, mx1);
    CHECK(w.flagged >= 10 && w.flagged <= 12 && w.dips == 0 && !strstr(st(), "\"error\":true"));
    CHECK(has("\"level\":5,\"curve_level\":5,\"target_rpm\":-1,\"reason\":\"curve\""));
    int writes = sim_smc_writes;
    w = watch(10, mx0, mx1);
    CHECK(w.cleared > 0 && w.dips == 0 && sim_smc_writes - writes == 4 && sim_md_zero == zero && has(BOTH_OK));
    CHECK(logged("fan 0 turns again: 4296 rpm after 15 s") == 1 && logged("fan 1 turns again: 4744 rpm after 15 s") == 1);
    // 3. Taken back after 20 s, the coast over: they turn at once, nothing to say
    int said = logged("is not turning");
    quiet_flip(20);
    w = watch(30, mx0, mx1);
    CHECK(!w.seen && w.dips == 0 && logged("is not turning") == said);
    // 4. 0 rpm for 8 s: under 10, not flagged
    quiet_flip(7);
    w = watch(20, mx0, mx1);
    CHECK(!w.seen && w.dips == 0 && logged("is not turning") == said);
    // 5. Again within 10 minutes: the state says it, the log does not (one line per fan every 10 minutes at most)
    quiet_flip(2);
    w = watch(22, mx0, mx1);
    CHECK(w.flagged >= 10 && w.flagged <= 12 && w.cleared > 0 && w.dips == 0 && logged("is not turning") == said);
    CHECK(logged("turns again") == 4 && !logged("let go of it"));
    // 6. Manual at 40 %, more than 10 minutes later: the line again, with the count of the one not said. The maximum
    // while they do not turn, and the state keeps the rpm asked for fan 0. Then handed back to Apple (quiet) while
    // not turning: over, with its line; taken again after the coast, nothing.
    wait_s(600);
    sim_coast = 30;
    CHECK(!strcmp(ask("manual 40 0"), "ok\n"));
    wait_s(6);
    CHECK(fabsf(tg(0) - 2617.8f) < 1 && has("\"target_rpm\":2618,\"reason\":\"manual\""));
    quiet_flip(2);
    w = watch(17, 2617.8f, 2797);  // 40 % of each fan's range
    CHECK(w.flagged >= 10 && w.flagged <= 12 && w.dips == 0 && tg(0) == mx0 && tg(1) == mx1);
    CHECK(has("\"target_rpm\":2618,\"reason\":\"manual\"") && logged("in manual at 2618 rpm: its target goes to its maximum") == 1);
    CHECK(logged("until it turns (1 more times in the last 1") == 2);
    CHECK(!strcmp(ask("quiet 150"), "ok\n"));
    wait_s(1);
    CHECK(MD(0) == 0 && MD(1) == 0 && stalled_fans() == 0);
    CHECK(logged("fan 0 was not turning for 15 s when fancurve let go of it: now on automatic") == 1);
    CHECK(logged("fan 1 was not turning for 15 s when fancurve let go of it: now on automatic") == 1);
    wait_s(40);
    said = logged("is not turning");
    CHECK(!strcmp(ask("quiet off"), "ok\n"));
    w = watch(20, 2617.8f, 2797);
    CHECK(!w.seen && w.dips == 0 && logged("is not turning") == said && fabsf(tg(0) - 2617.8f) < 1);
    CHECK(!strcmp(ask("auto"), "ok\n"));
    // 8. (review, 9 Dec) Fan 1's mode cannot be read in the cycle that owes the rewrite, at level 5 (its maximum
    // already; level 4 before each fan had its own levels): no proof it was let go. It stays not turning, no line says fancurve let go of it, and the rewrite it
    // could not get stays due: fan 0's in that cycle, fan 1's in the next, 2 writes each.
    wait_s(600);  // more than 10 minutes after 6: the lines again
    CHECK(tg(0) == mx0 && tg(1) == mx1 && has("\"level\":5"));
    int let_go = logged("fan 1 was not turning for "), again = logged("fan 1 turns again: 4744 rpm after 30 s");
    quiet_flip(2);
    w = watch(13, mx0, mx1);
    CHECK(w.flagged >= 10 && w.flagged <= 12);
    writes = sim_smc_writes;
    sim_md1_noread = 1;
    w = watch(5, mx0, mx1);
    sim_md1_noread = 0;
    CHECK(sim_smc_writes - writes == 2 && w.cleared < 0 && stalled_fans() == 2 && logged("fan 1 was not turning for ") == let_go);
    w = watch(5, mx0, mx1);
    CHECK(sim_smc_writes - writes == 4 && w.cleared < 0 && stalled_fans() == 2);
    w = watch(12, mx0, mx1);
    CHECK(w.cleared > 0 && w.dips == 0 && logged("fan 1 was not turning for ") == let_go && logged("fan 1 turns again: 4744 rpm after 30 s") == again + 1);
    // 9. (review) The same at level 2, once fan 1 has its maximum: a mode it cannot read does not end the run, and its
    // level 2 does not come back while it is still at 0 rpm; it does once it turns. (69 °C: under 70, the way down
    // from level 3, 74 °C less the 4 of hysteresis.)
    sim_temp = 69; wait_s(600);
    CHECK(tg(0) == l0 && tg(1) == l1 && has("\"level\":2"));
    quiet_flip(2);
    w = watch(17, l0, l1);
    CHECK(w.flagged >= 10 && w.flagged <= 12 && w.maxed >= 1);
    sim_md1_noread = 1;
    w = watch(5, l0, l1);
    sim_md1_noread = 0;
    CHECK(w.cleared < 0 && w.unmaxed == 0 && stalled_fans() == 2 && tg(1) == mx1 && logged("fan 1 was not turning for ") == let_go);
    w = watch(14, l0, l1);
    CHECK(w.cleared > 0 && w.unmaxed == 0 && w.dips == 0 && logged("fan 1 was not turning for ") == let_go);
    wait_s(6);
    CHECK(tg(0) == l0 && tg(1) == l1 && has(BOTH_OK));
    // 10. (review) A sleep of 20 s while not turning: the run ends at the hand-back, with its line before the sleep's,
    // and the asleep state names no fan. At the wake fan 1's rpm cannot be read: the fans are taken back at level 2, not
    // their maximum, and nothing says they do not turn; the gap has no line of its own.
    wait_s(600);
    quiet_flip(2);
    w = watch(16, l0, l1);
    CHECK(w.flagged >= 10 && w.flagged <= 12 && w.maxed >= 1);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    CHECK(MD(0) == 0 && MD(1) == 0 && has("\"state\":\"asleep\"") && stalled_fans() == 0);
    CHECK(logged("fan 0 was not turning for 15 s when fancurve let go of it: now on automatic") == 2);
    CHECK(logged("fan 1 was not turning for 15 s when fancurve let go of it: now on automatic") == 2);
    sim_ac1_noread = 1; sim_slept += 20; wait_s(3);
    CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == l0 && tg(1) == l1 && has("\"dark\":true") && stalled_fans() == 0);
    w = watch(20, l0, l1);
    CHECK(!w.seen && w.dips == 0 && tg(0) == l0 && tg(1) == l1 && !logged("went by without a reading"));
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    sim_ac1_noread = 0; wait_s(6);
    CHECK(has("\"dark\":false") && has(BOTH_OK) && stalled_fans() == 0);
    // 11. (review) 40 s without a cycle and without a hand-back (a DarkWake that went back to sleep unannounced): the
    // run ends with a line of its own, the two spans apart, never one duration across the gap; the fans, still at 0
    // rpm, are counted again from the first reading after it, and found not turning at the first cycle 10 s later
    // (after a gap the daemon warms up again: readings 1 s apart, then 5).
    wait_s(600);
    sim_coast = 120;
    quiet_flip(2);
    w = watch(12, l0, l1);
    CHECK(w.flagged >= 10 && w.flagged <= 12);
    sim_slept += 40; wait_s(1);
    CHECK(logged("fan 0 was not turning for 10 s, then 4") == 1 && logged("fan 1 was not turning for 10 s, then 4") == 1);
    CHECK(logged("s went by without a reading: counted again from now") == 2 && stalled_fans() == 0 && MD(0) == 1 && MD(1) == 1);
    w = watch(16, l0, l1);
    CHECK(w.flagged >= 12 && w.flagged <= 15 && w.dips == 0);
    sim_coast = 0;  // they turn: the run ends (no line: within 10 minutes of the last)
    w = watch(12, l0, l1);
    CHECK(w.cleared > 0 && stalled_fans() == 0);
    // The clock now recognizes even a missed sleep as Power Nap. Quiet below needs full wake.
    CHECK(has("\"dark\":true") && logged("an unannounced sleep of 40 s") == 1);
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  }
  // 7. Stopped while not turning: the fans go back to Apple and the state of a stopped daemon names no fan
  sim_coast = 30;
  quiet_flip(2);
  w = watch(m4 ? 20 : 12, 0, 0);
  CHECK(w.flagged > 0 && stalled_fans() == 2);
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) != 1 && MD(1) != 1 && has("\"state\":\"stopped\"") && stalled_fans() == 0 && sim_stray == 0);
  if (m4) CHECK(sim_unmanaged_max < 1 && sim_badtg_max < 1 && sim_order_bad == 0);
}

// "levels" (9 Dec 2026): the curves' levels on each fan's own limits (level_rpm), on the 16" M1 Pro (fans 1499 to 4296
// and 4744 rpm). Aggressive has five speeds on fan 0 where the same rpm on every fan gave three (4300 and 5000 were its
// maximum): 2800 and 3500 as on the reference fan, under its maximum, then 3765 and 4031 spread below it; 4300 is
// under fan 1's maximum and stays. The state, the log and the history say fan 0's; a change to Moderate never makes a fan louder, on
// each fan's own levels; manual mode is the same percentage of each range as before.
static void test_levels(pthread_t th) {
  static const float temp[] = {0, 65, 71, 77, 83, 89};  // in each band of Aggressive (62 68 74 80 86)
  static const float a0[] = {0, 2800, 3500, 3765, 4031}, a1[] = {0, 2800, 3500, 4300, 4522};
  char want[200];
  wait_s(12);
  // the lowest level of both curves (Moderate's first) and the highest (Moderate's fourth on fan 0, Aggressive's on fan 1)
  CHECK(logged("fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm") == 1);
  CHECK(logged("fan 1: 1499 to 4744 rpm: its curve levels run from 2500 to 4522 rpm") == 1);
  CHECK(has("\"rpm\":[0,2500,3200,4000,4148,-1],\"rpm_fans\":[[0,2500,3200,4000,4148,-1],[0,2500,3200,4000,4372,-1]],"));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(6);
  CHECK(has("\"rpm\":[0,2800,3500,3765,4031,-1],\"rpm_fans\":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]],"));
  for (int l = 1; l <= 4; l++) {
    sim_temp = temp[l]; wait_s(60);
    snprintf(want, sizeof want, "\"level\":%d,\"curve_level\":%d,\"target_rpm\":%.0f,\"reason\":\"curve\"", l, l, a0[l]);
    CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == a0[l] && tg(1) == a1[l] && tg(1) >= tg(0) && tg(1) < getf("F1Mx") && has(want));
    // the cycle line says one speed when the fans have the same
    if (a0[l] == a1[l]) snprintf(want, sizeof want, "-> %.0f rpm, rpm %.0f/%.0f (written)", a0[l], a0[l], a1[l]);
    else snprintf(want, sizeof want, "-> %.0f/%.0f rpm, rpm %.0f/%.0f (written)", a0[l], a1[l], a0[l], a1[l]);
    CHECK(logged(want) == 1);
  }
  // the history keeps fan 0's target, as the state
  uint32_t next, count; uint8_t *b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count);
  CHECK(b != NULL);
  if (b) { float target; memcpy(&target, b + 32 + ((next + 17280 - 1) % 17280) * 48 + 28, 4); CHECK(target == a0[4]); free(b); }
  sim_temp = temp[5]; wait_s(60);  // the maximum stays each fan's maximum
  CHECK(tg(0) == 4296 && tg(1) == 4744 && has("\"level\":5,\"curve_level\":5,\"target_rpm\":-1,") && logged("-> maximum (heavy load)") >= 1);
  // Aggressive back at level 4 (81 °C: under 86 - 4, 3 minutes after the average), then at 77 °C the profile changed to
  // Moderate: from its highest level at or below the speed on both fans (4031 and 4522: its 4000; its 4148 would be
  // louder on fan 0, though under Aggressive's 5000), then down by the usual rules to its level 2 (75 to 82 °C)
  sim_temp = 81; wait_s(240);
  CHECK(tg(0) == a0[4] && tg(1) == a1[4] && has("\"level\":4,"));
  sim_temp = 77;
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(2);
  // (fan 0 keeps 4031: within 50 rpm of 4000 a target is not written again, fan_decision)
  CHECK(tg(0) == a0[4] && tg(1) == 4000 && has("\"level\":3,") && has("\"target_rpm\":4000,\"reason\":\"curve\""));
  wait_s(300);
  CHECK(tg(0) == 3200 && tg(1) == 3200 && has("\"level\":2,") && logged("-> 4000 rpm, ") == 1 && logged("-> 3200 rpm, ") == 1);
  // manual: the same percentage of each fan's own range, as before
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(3);
  CHECK(fabsf(tg(0) - 2897.5f) < 1 && fabsf(tg(1) - 3121.5f) < 1 && has("\"target_rpm\":2898,\"reason\":\"manual\""));
  CHECK(!strcmp(ask("auto"), "ok\n")); wait_s(3);
  CHECK(tg(0) == 3200 && tg(1) == 3200 && has(BOTH_OK));
  // the limits are read again every minute: nothing new to say
  wait_s(130);
  CHECK(logged("its curve levels run from") == 2 && !logged("look wrong") && !logged("not readable"));
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 0 && MD(1) == 0 && sim_stray == 0);
}

// "levels-bad" (9 Dec 2026): limits that are not plausible (smc.h, fan_limits_plausible) are never taken. Fan 1's
// maximum is not a number at start, then a maximum no fan has (65535): never any good ones, so it is not driven, as a fan
// whose limits cannot be read (it used to be driven on 65535, and max cooling wrote that). Then a real one: its own
// levels. Then 65535 again, and 900: fan 1 keeps the last good ones, for its levels, max cooling and manual alike (they
// used to become 65535: max cooling wrote 65535, manual 50 % about 33517). A read that fails keeps them too. In the
// log a line for each change of good limits, at once; the wrong or unreadable ones (10 Dec) the first time, then at
// most one an hour with the count, and the good ones after them once. Aggressive's level 3 throughout (74 to 80 °C),
// where the two fans differ: 3765 and 4300 rpm.
static void test_levels_bad(pthread_t th) {
  wait_s(12);
  CHECK(logged("fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm") == 1);
  CHECK(logged("fan 1: limits 1499 to nan rpm look wrong: fancurve does not drive it until they are right") == 1);
  CHECK(has("\"rpm_fans\":[[0,2500,3200,4000,4148,-1],null],"));
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  sim_temp = 75; wait_s(60);  // level 3
  CHECK(MD(0) == 1 && tg(0) == 3765 && MD(1) == 0 && tg(1) == 0 && has("\"target_rpm\":3765,") && logged("-> 3765/- rpm") >= 1);
  CHECK(has("\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":false,\"error\":true,\"no_limits\":true}]") && logged("fan 1: write failed") == 1);
  // (10 Dec 2026) without Ftst that fan alone stays with Apple: its no_limits says so, and no "fans_by" for the whole Mac
  CHECK(!has("fans_by"));
  // 65535: still no good limits, so still not driven, even at maximum: max cooling and failed sensors leave it with
  // macOS (the one exception to them, PROTOCOL.md), and fan 0 goes to its maximum. A wrong reading a minute after the
  // last one: counted, not said
  setf("F1Mx", 65535); wait_s(65);
  CHECK(logged("look wrong") == 1 && has("\"rpm_fans\":[[0,2800,3500,3765,4031,-1],null],"));
  sim_temp = 106; wait_s(12);
  CHECK(has("\"reason\":\"emergency\"") && tg(0) == 4296 && MD(1) == 0 && tg(1) == 0 && has("\"rpm_fans\":[[0,2800,3500,3765,4031,-1],null],"));
  CHECK(!has("fans_by"));
  sim_temp = 75; sim_fail = 1; wait_s(20);
  CHECK(has("\"reason\":\"sensors\"") && tg(0) == 4296 && MD(1) == 0 && tg(1) == 0 && has("\"no_limits\":true}]"));
  sim_fail = 0; wait_s(240);
  CHECK(has("\"level\":3,") && tg(0) == 3765);
  // a real maximum: fan 1 is driven at its own level from the next cycle, and the log says so within a minute
  setf("F1Mx", 4744); wait_s(6);
  CHECK(MD(1) == 1 && tg(1) == 4300 && tg(0) == 3765 && has(BOTH_OK));
  wait_s(60);
  CHECK(logged("fan 1: 1499 to 4744 rpm: its curve levels run from 2500 to 4522 rpm") == 1);
  CHECK(has("\"rpm_fans\":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]],") && logged("-> 3765/4300 rpm") >= 1);
  // 65535 after good limits: they stay, for the level, max cooling and manual (and the line waits for the hour)
  setf("F1Mx", 65535); wait_s(65);
  CHECK(logged("look wrong") == 1);
  CHECK(tg(1) == 4300 && has(BOTH_OK) && has("\"rpm_fans\":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]],"));
  sim_temp = 106; wait_s(12);
  CHECK(has("\"reason\":\"emergency\"") && tg(0) == 4296 && tg(1) == 4744);
  sim_temp = 75; wait_s(7);
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(3);
  CHECK(fabsf(tg(0) - 2897.5f) < 1 && fabsf(tg(1) - 3121.5f) < 1);
  CHECK(!strcmp(ask("auto"), "ok\n"));
  // from one wrong reading to another, every minute: it used to be a line each time
  setf("F1Mx", 900); wait_s(65);
  CHECK(logged("look wrong") == 1 && logged("1499 to 900 rpm") == 0);
  // a read that fails keeps them too (the key's size cannot fake that: it is asked once, smc.h); still within the hour
  sim_mx1_noread = 1; wait_s(65);
  CHECK(logged("not readable") == 0 && MD(1) == 1 && has(BOTH_OK));
  // an hour after the first line, still not readable: said, with the four changes not said (nan to 65535, 4744 to
  // 65535, 900, not readable)
  wait_s(3600);
  CHECK(logged("fan 1: limits not readable: it keeps 1499 to 4744 rpm, the last good ones (4 more times in the last 6") == 1);
  CHECK(logged("not readable") == 1 && logged("look wrong") == 1 && MD(1) == 1 && tg(1) == 4300 && has(BOTH_OK));
  // and the good ones after it, once: a wrong line was logged since the last good one
  sim_mx1_noread = 0; setf("F1Mx", 4744); wait_s(65);
  CHECK(logged("fan 1: 1499 to 4744 rpm: its curve levels run from 2500 to 4522 rpm") == 2);
  // back and forth within the hour: a wrong reading counted, the same good ones not said again
  setf("F1Mx", 65535); wait_s(65); setf("F1Mx", 4744); wait_s(65);
  CHECK(logged("look wrong") == 1 && logged("fan 1: 1499 to 4744 rpm") == 2);
  // fan 0's minimum changes: a line too, and a level under it runs at it (Moderate's 2500)
  setf("F0Mn", 2600); wait_s(65);
  CHECK(logged("fan 0: 2600 to 4296 rpm: its curve levels run from 2600 to 4148 rpm") == 1);
  setf("F0Mn", 1499); wait_s(65);
  CHECK(logged("fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm") == 2);
  CHECK(logged("look wrong") == 1 && logged("not readable") == 1);
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 0 && MD(1) == 0);
}

// "m4-limits" (10 Dec 2026): the M4 laptop (Ftst) with fan 1's maximum read as 65535 from the start, never plausible
// (smc.h). Until then fan_clamp failed for fan 1 in every cycle that took the fans: with Ftst at 1 that is a fan nobody
// drives, so everything went back to macOS with Ftst to 0 (give_back), and the next cycle unlocked again: the fans
// went back and forth between macOS and fancurve, and max cooling never held. With Ftst fancurve drives all the fans or
// none: none while a fan has never had plausible limits, with no unlock and no write, and macOS keeps them, at max
// cooling too (it handles a hot Mac itself); then, once they are plausible, as on any M4.
static void test_m4_limits(pthread_t th) {
  wait_s(12);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(!has("fans_by"));  // (10 Dec 2026) at level 0 the curve leaves the fans to Apple: fancurve is not asked to drive them
  CHECK(logged("fan 1: limits 1300 to 65535 rpm look wrong: fancurve does not drive it until they are right") == 1);
  // 1. macOS stops its fans at 83 °C: the curve would take them (Moderate's 4000). It does not, and says why
  setf("F0Tg", 0); setf("F1Tg", 0); sim_temp = 80; wait_s(120);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0 && logged("requesting unlock") == 0);
  CHECK(has("\"reason\":\"curve\"") && has("{\"by_apple\":false,\"error\":true,\"no_limits\":true}]") && !logged("write failed"));
  CHECK(logged("fans stay with Apple: fan 1 has no plausible limits, and with Ftst fancurve drives all of them or none") == 1);
  CHECK(has("\"no_limits\":true}],\"fans_by\":\"limits\",\"power_source\"") && !has("fans_by_until"));  // (10 Dec 2026)
  // 2. max cooling and failed sensors do not take them either
  sim_temp = 106; wait_s(30);
  CHECK(has("\"reason\":\"emergency\"") && MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(has("\"fans_by\":\"limits\""));
  sim_temp = 80; sim_fail = 1; wait_s(30);
  CHECK(has("\"reason\":\"sensors\"") && MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(has("\"fans_by\":\"limits\""));
  sim_fail = 0; wait_s(60);
  CHECK(logged("fans stay with Apple") == 1 && logged("requesting unlock") == 0);
  // (10 Dec 2026, review) manual mode does not take them either, and the status says why (PROTOCOL.md: All the fans or none)
  CHECK(!strcmp(ask("manual 60 0"), "ok\n")); wait_s(6);
  CHECK(has("\"reason\":\"manual\"") && has("\"fans_by\":\"limits\"") && MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(!strcmp(ask("auto"), "ok\n")); wait_s(6);
  // 3. a plausible maximum: the unlock from the next cycle, and both fans on their levels
  setf("F1Mx", 6100); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) == 4000 && tg(1) == fan1_level(4000) && has(BOTH_OK));
  CHECK(logged("requesting unlock") == 1 && logged("every fan has plausible limits now: fancurve drives the fans") == 1);
  CHECK(!has("fans_by"));
  // 4. 65535 again: fan 1 keeps 1300 to 6100, and both stay driven (the line waits for the hour: limits_check)
  setf("F1Mx", 65535); wait_s(65);
  CHECK(logged("look wrong") == 1 && logged("every fan has plausible limits now") == 1);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(1) == level_rpm(&MODERATE, 3, 1300, 6100) && has(BOTH_OK) && logged("requesting unlock") == 1);
  stop = 1; pthread_join(th, NULL);
  CHECK(sim_unmanaged_max < 1 && sim_order_bad == 0 && sim_stray == 0 && ftst() == 0);
  printf("m4-limits: longest time with Ftst at 1 and a fan on automatic %.1f s\n", sim_unmanaged_max);
}

// --- The fans CLI on the fake SMC -------------------------------------------------------------------------------------
static char cli_out[8192];
static sigjmp_buf cli_jmp;
static void cli_killed(int sig) { (void)sig; siglongjmp(cli_jmp, 1); }
// Runs "fans ARG" with its output kept in cli_out. -9 if a signal ended it (the program had no handler of its own).
static int cli(const char *arg) {
  char *argv[] = {"fans", (char *)arg, NULL};
  fflush(stdout); fflush(stderr);
  int out = dup(1), err = dup(2), fd = open(RUN_DIR "/cli.out", O_WRONLY | O_CREAT | O_TRUNC, 0644), rc = -9;
  dup2(fd, 1); dup2(fd, 2); close(fd);
  signal(SIGTERM, cli_killed);
  if (!sigsetjmp(cli_jmp, 1)) rc = fans_main(arg ? 2 : 1, argv);
  fflush(stdout); fflush(stderr);
  dup2(out, 1); dup2(err, 2); close(out); close(err);
  snprintf(cli_out, sizeof cli_out, "%s", read_file(RUN_DIR "/cli.out"));
  return rc;
}
static int cli_said(const char *s) { return strstr(cli_out, s) != NULL; }
static int cli_calls, cli_at_call;
// While the program waits: macOS takes fan 0 back and lets go of fan 1; or the program is told to end.
static void cli_flip(void) { if (++cli_calls == cli_at_call) { key_named("F0Md")->b[0] = 0; setf("F0Tg", 0); sim_hold_f1 = 0; } }
static void cli_term(void) { if (++cli_calls == cli_at_call) raise(SIGTERM); }
static void cli_reset(void) {
  sim_refuse = sim_tg_drop = sim_ftst_stuck = sim_ftst_noread = sim_ftst_noread_after = sim_ftst_refusals = sim_hold_f1 = 0;
  macos_takes();
  sim_on_usleep = NULL; cli_calls = 0; sim_unmanaged_max = sim_unmanaged_run = 0;
}
// M4 laptop: the unlock, and what must never be left behind.
static void test_cli4(void) {
  // A present but malformed unlock key is unknown, even when the next lookup cannot find it.
  Key *unlock = key_named("Ftst");
  unlock->size = 2;
  CHECK(fan_ftst() == FTST_UNREADABLE && fan_ftst_clear() != 0);
  unlock->size = 1;
  memcpy(unlock->type, "flag", 4);
  smc_cached(smc_key("Ftst"))->known = 0;
  CHECK(fan_ftst() == FTST_UNREADABLE);
  sim_no_fans = 1;
  CHECK(fan_ftst() == FTST_UNREADABLE);
  sim_no_fans = 0;
  memcpy(unlock->type, "ui8 ", 4);
  smc_cached(smc_key("Ftst"))->known = 0;
  // 1. macOS holds the fans: unlock, about 4 s, both in manual at 3000; then back
  double t0 = vnow();
  CHECK(cli("3000") == 0 && MD(0) == 1 && MD(1) == 1 && tg(0) == 3000 && tg(1) == 3000 && ftst() == 1 && vnow() - t0 < 8);
  CHECK(cli_said("requesting unlock") && cli_said("Ftst = 1") && sim_unmanaged_max < 1);
  CHECK(cli("auto") == 0 && MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_order_bad == 0);
  // 2. F07: fan 1 does not take the target with Ftst at 1: it is not left on automatic there, all go back at once
  cli_reset(); sim_tg_drop = 1; t0 = vnow();
  CHECK(cli("3000") == 1 && ftst() == 0 && MD(0) == 3 && MD(1) == 3 && sim_unmanaged_max < 1 && vnow() - t0 < 10);
  // 3. F07: macOS never lets go: 30 s on the clock, then everything back
  cli_reset(); sim_refuse = 1; t0 = vnow();
  CHECK(cli("max") == 1 && ftst() == 0 && MD(0) == 3 && vnow() - t0 >= 30 && vnow() - t0 < 33 && cli_said("did not let go"));
  // 4. F06: fan 0 is taken, then macOS takes it back while fan 1 is still held: done means both, looked at together
  cli_reset(); sim_hold_f1 = 1; sim_on_usleep = cli_flip; cli_at_call = 12;
  int rc = cli("3000");
  CHECK(rc == 0 ? MD(0) == 1 && MD(1) == 1 && tg(0) == 3000 && tg(1) == 3000 : ftst() == 0 && MD(0) == 3);
  CHECK(sim_unmanaged_max < 1);
  // 5. F01: 'fans auto' with an Ftst that refuses the write and then cannot be read is not done: manual at maximum
  cli_reset(); CHECK(cli("3000") == 0 && ftst() == 1);
  sim_ftst_stuck = 1; sim_ftst_noread_after = 3;
  CHECK(cli("auto") == 1 && ftst() == 1 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 && cli_said("Ftst does not return to 0"));
  // 6. F04: and when a fan cannot be put at maximum, it says which one
  sim_tg_drop = 1; setf("F1Tg", 0);
  CHECK(cli("auto") == 1 && cli_said("fan 1 is NOT at maximum") && !cli_said("fan 0 is NOT at maximum") && tg(0) == 5777);
  // 7. F18: told to end while macOS still holds fan 1 and fan 0 is already taken: everything is handed back first
  cli_reset(); sim_hold_f1 = 1; sim_on_usleep = cli_term; cli_at_call = 12;
  rc = cli("3000");
  CHECK(rc == 1 && ftst() == 0 && MD(0) == 3 && MD(1) == 3 && cli_said("interrupted"));
  printf("cli: %d checks, %d failed\n", checks, failures);
}
// The development Mac: no Ftst, direct manual.
static void test_cli5(void) {
  CHECK(cli("max") == 0 && md(0) == 1 && md(1) == 1 && tg(0) == 5777 && tg(1) == 5777 && cli_said("without Ftst"));
  CHECK(cli("3000") == 0 && tg(0) == 3000 && tg(1) == 3000);
  CHECK(cli("auto") == 0 && md(0) == 0 && md(1) == 0 && tg(0) == 0);
  // The second fan refuses manual after the first has taken its target.
  Key *mode = key_named("F1md");
  memcpy(mode->type, "flag", 4);
  CHECK(cli("3000") == 1 && md(0) == 0 && md(1) == 0);
  memcpy(mode->type, "ui8 ", 4);
  // A termination already delivered when the first round succeeds still requires handback.
  cli_signal(SIGTERM);
  CHECK(cli("3000") == 1 && md(0) == 0 && md(1) == 0);
  cli_stop = 0;
  sim_refuse = 1;
  CHECK(cli("max") == 1 && md(0) == 0 && md(1) == 0 && tg(0) == 0 && !cli_said("requesting unlock"));
  CHECK(cli("fast") == 1 && cli_said("usage") && cli(NULL) == 0 && cli_said("fan 1:"));
  printf("cli5: %d checks, %d failed\n", checks, failures);
}

// Start with a hung energy read during the one-second warm-up cycles.
static void test_pm_stall(pthread_t th) {
  wait_s(0.2);
  CHECK(md(0) == 0 && md(1) == 0);
  double previous = last_cycle;
  sim_temp = 106;
  int client = open_client("procs\n", 6);
  wait_s(0.1);
  CHECK(strstr(answer(client), "\"total_watts\"") != NULL);
  close(client);
  for (int i = 0; i < 3; i++) {
    wait_s(1);
    double gap = last_cycle - previous;
    CHECK(gap >= 0.99 && gap <= 1.02);
    previous = last_cycle;
  }
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"emergency\""));
  CHECK(!has("pmset timed out"));  // fans already moved while the child is still hanging
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  CHECK(has("\"energy_mode_pending\":{\"ac\":1,"));
  wait_s(2.2);
  CHECK(has("pmset timed out"));
  unlink(RUN_DIR "/pm_hang");
  // The queued request may already have launched a second read before we clear the fault.
  // Let that child time out and be reaped, then allow the next one-minute read to confirm the write.
  for (int i = 0; i < 80 && !pm_is('1', '0'); i++) wait_s(1);
  wait_s(1);
  CHECK(pm_is('1', '0') && keys_are("-1", "-1", "1", "-1"));
  CHECK(!strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 2"));
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// (6 Dec, E01) A write killed at its deadline is not macOS refusing the choice: the choice and its pending mark stay
// and the write is tried again at the next minute's read. It used to count as refused, and the choice was dropped.
static void test_pm_timeout(pthread_t th) {
  wait_s(12);
  CHECK(pm_is('0', '0') && pm_sets() == 0);
  fclose(fopen(RUN_DIR "/pm_hang_write", "w"));
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n"));
  wait_s(8);  // the five-second deadline, then the read-back of a mode that did not change
  CHECK(access(RUN_DIR "/pm_hang_write", F_OK) && pm_is('0', '0') && has("\"error\":\"pmset timed out\""));
  CHECK(keys_are("-1", "-1", "2", "-1") && strstr(settings_file(), "pending_powermode_ac=1\n"));
  CHECK(has("\"energy_mode_pending\":{\"ac\":2,"));
  size_t writes = pm_sets();
  wait_s(20);  // not at once: a pmset that hangs every time is started once a minute
  CHECK(writes && pm_sets() == writes && pm_is('0', '0'));
  // (6 Dec, log audit) the error stays while the write waits for its next try: it used to flip to null and back
  // every minute, with two lines each time
  CHECK(has("\"error\":\"pmset timed out\"") && logged("power mode (ac): pmset timed out writing powermode 2 (attempt 1): tried again at the next read, in ") == 1);
  wait_s(45);
  CHECK(pm_is('2', '0') && keys_are("-1", "-1", "2", "-1") && strstr(settings_file(), "pending_powermode_ac=0\n"));
  CHECK(pm_sets() == 2 * writes && has("\"energy_mode\":{\"ac\":2,\"battery\":0,\"error\":null}"));
  CHECK(has("\"energy_mode_pending\":{\"ac\":null,") && logged("changed outside fancurve") == 0);
  CHECK(logged("power mode (ac): powermode 2, was 0") == 1 && logged("power mode (ac): powermode 2 in effect after 2 attempts (1 timed out) in ") == 1);
  CHECK(logged("power mode: pmset timed out") == 1 && logged("power mode: back to normal after ") == 1);
  term(th);
  CHECK(pm_is('2', '0') && keys_are("-1", "-1", "2", "-1") && md(0) == 0);
}

// --- A change of the energy mode announced by macOS ("mode-…", 28 Dec 2026): it brings the minute's read forward ---
static int mode_is(int ac, int battery) {
  char want[96];
  snprintf(want, sizeof want, "\"energy_mode\":{\"ac\":%d,\"battery\":%d,\"error\":null}", ac, battery);
  return has(want);
}
// The seconds until the status shows these modes; 1e9 when it does not within most.
static double mode_after(int ac, int battery, double most) {
  double from = mono();
  while (!mode_is(ac, battery)) { if (mono() - from >= most) return 1e9; wait_s(0.5); }
  return mono() - from;
}
// s seconds in which macOS announces a change every 5.
static void notes_for(int s) { for (int i = 0; i < s; i += 5) { sim_notes++; wait_s(5); } }
static void test_mode(pthread_t th, const char *test) {
  enum { CYCLES_2 = 10 };
  wait_s(40.2);
  CHECK(mode_is(0, 0) && sim_pm_reads == 1);
  if (!strcmp(test, "signal")) {
    user_sets("1\n"); CHECK(mode_after(1, 0, CYCLES_2) <= CYCLES_2);
    wait_s(10); pm_set_battery("2\n"); sim_notes++;  // the source not in use
    CHECK(mode_after(1, 2, CYCLES_2) <= CYCLES_2);
    // on and off again in 6 s, between two of the minute's reads: both are seen
    wait_s(12); user_sets("2\n"); wait_s(6); CHECK(mode_is(2, 2));
    user_sets("1\n"); CHECK(mode_after(1, 2, CYCLES_2) <= CYCLES_2);
    // announced without a change, then a change without an announcement: the minute's read finds it
    wait_s(10); sim_notes++; wait_s(5); CHECK(mode_is(1, 2));
    pm_set("0\n"); sim_pm_reads = 0; wait_s(50); CHECK(mode_is(1, 2) && !sim_pm_reads);
    CHECK(mode_after(0, 2, 15) <= 15 && sim_pm_reads == 1);
    CHECK(sim_note_live == 1 && !pm_sets());
  } else if (!strcmp(test, "refused") || !strcmp(test, "broken")) {
    // macOS does not take the registration, or a check fails later: one line, and the minute's read alone
    sim_note_broken = 1; wait_s(5); sim_note_broken = 0;
    CHECK(logged("power mode: macOS does not announce its changes (error ") == 1 && !sim_note_live);
    user_sets("1\n"); sim_pm_reads = 0; wait_s(10); CHECK(mode_is(0, 0) && !sim_pm_reads);
    CHECK(mode_after(1, 0, 15) <= 15 && sim_pm_reads == 1);
    notes_for(50); CHECK(sim_pm_reads == 1 && logged("macOS does not announce its changes") == 1);
  } else if (!strcmp(test, "burst")) {
    // 40 changes in 20 s: one read every 5 s at most, and the last one is not lost
    sim_pm_reads = 0; sim_pm_read_gap = 1e9;
    for (int i = 0; i < 40; i++) { user_sets(i % 3 == 0 ? "1\n" : i % 3 == 1 ? "0\n" : "2\n"); wait_s(0.5); }
    CHECK(within(sim_pm_reads, 3, 1 + 20 / 5) && sim_pm_read_gap >= 4.99);
    CHECK(mode_after(1, 0, CYCLES_2) <= CYCLES_2 && sim_pm_read_gap >= 4.99);
    int reads = sim_pm_reads; wait_s(45); CHECK(sim_pm_reads == reads && mode_is(1, 0));
  } else if (!strcmp(test, "own")) {
    // Our writes are announced too, before the read-back or some time after: no read more than the choice's and the read-backs
    static const double lag[] = {0, 0.3, 0.6, 0.9};
    for (int i = 0; i < 4; i++) {
      sim_note_lag = lag[i]; sim_pm_reads = 0;
      CHECK(!strcmp(ask(i % 2 ? "energy-mode ac 0" : "energy-mode ac 1"), "ok pending\n"));
      wait_s(50); CHECK(mode_is(!(i % 2), 0) && sim_pm_reads == 2);
    }
    sim_note_lag = 0.3; sim_pm_reads = 0;
    CHECK(!strcmp(ask("energy-mode all 2"), "ok pending\n")); wait_s(50);
    CHECK(mode_is(2, 2) && sim_pm_reads == 3);
    // changed by hand 3 s after our write, itself announced: seen all the same
    for (int i = 0; i < 2; i++) {
      sim_note_lag = lag[i];
      CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(3); CHECK(mode_is(0, 2));
      user_sets("1\n"); CHECK(mode_after(1, 2, CYCLES_2) <= CYCLES_2 && keys_are("-1", "-1", "1", "2"));
    }
    // one second after it, it may be ours for all fancurve knows: the minute's read finds it
    CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(1); user_sets("2\n");
    CHECK(mode_after(2, 2, 65) <= 60 && keys_are("-1", "-1", "2", "2") && !logged("changed outside fancurve"));
  } else if (!strcmp(test, "retry")) {
    // A write that failed waits for the minute's read, whatever is announced meanwhile, and its error stays until then
    user_sets("2\n"); wait_s(10);
    fclose(fopen(RUN_DIR "/pm_refuse", "w"));
    CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
    size_t writes = pm_sets(); sim_pm_reads = 0;
    CHECK(writes && has("\"error\":\"powermode 0 not in effect on ac\""));
    notes_for(50); CHECK(pm_sets() == writes && !sim_pm_reads && has("\"error\":\"powermode 0 not in effect on ac\""));
    wait_s(15); CHECK(pm_sets() == 2 * writes && sim_pm_reads == 2);
    unlink(RUN_DIR "/pm_refuse"); wait_s(65); CHECK(mode_is(0, 0) && keys_are("2", "-1", "-1", "-1"));
    CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4); CHECK(mode_is(2, 0));
    // killed at its deadline
    writes = pm_sets(); fclose(fopen(RUN_DIR "/pm_hang_write", "w"));
    CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n")); wait_s(8);
    size_t once = pm_sets(); CHECK(once > writes && has("\"error\":\"pmset timed out\""));
    notes_for(45); CHECK(pm_sets() == once && has("\"error\":\"pmset timed out\"") && has("\"energy_mode_pending\":{\"ac\":1,"));
    wait_s(15); CHECK(mode_is(1, 0) && pm_sets() == 2 * once - writes);
    CHECK(logged("power mode (ac): powermode 1 in effect after 2 attempts (1 timed out) in ") == 1);
    // a choice macOS refused is dropped: its error is shown for the minute it always was
    fclose(fopen(RUN_DIR "/pm_no2", "w"));
    CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(4);
    notes_for(50); CHECK(has("\"error\":\"powermode 2 not in effect on ac\""));
    wait_s(15); CHECK(mode_is(1, 0));
  } else if (!strcmp(test, "call")) {
    // Changed by hand in a call: the source is released, once. What the call itself writes is not a change by hand
    user_sets("2\n"); wait_s(10);
    CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(12);
    CHECK(mode_is(0, 0) && keys_are("2", "-1", "-1", "-1") && has("\"released\":false") && !logged("changed outside fancurve"));
    user_sets("1\n"); CHECK(mode_after(1, 0, CYCLES_2) <= CYCLES_2);
    CHECK(has("\"released\":true") && keys_are("-1", "-1", "-1", "-1") && logged("power mode (ac): changed outside fancurve to powermode 1") == 1);
    size_t writes = pm_sets();
    CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(65);
    CHECK(mode_is(1, 0) && pm_sets() == writes && logged("changed outside fancurve") == 1);
  } else if (!strcmp(test, "pending")) {
    // Changed again while the read of the first change has already printed the old mode: one more read finds it
    sim_pm_read_gap = 1e9; fclose(fopen(RUN_DIR "/pm_hold_read", "w"));
    user_sets("1\n"); wait_s(1.5);
    int printed = 0;
    for (int i = 0; i < 5000 && !printed; i++) {
      usleep(1000);
      pthread_mutex_lock(&smc_lock);
      const char *ac = pm.pid ? strstr(pm.output, "AC Power:") : NULL;
      printed = ac && strstr(ac, "powermode") && strchr(strstr(ac, "powermode"), '\n');
      pthread_mutex_unlock(&smc_lock);
    }
    CHECK(printed); user_sets("2\n");
    unlink(RUN_DIR "/pm_hold_read");
    for (int i = 0; i < 1000 && !mode_is(1, 0); i++) usleep(1000);
    CHECK(mode_is(1, 0) && mode_after(2, 0, CYCLES_2) <= CYCLES_2 && sim_pm_read_gap >= 4.99);
    // and during our write, which the read-back finds undone: as ever, macOS did not take it
    wait_s(10); size_t before = pm_sets(); fclose(fopen(RUN_DIR "/pm_hold_write", "w"));
    CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
    for (int i = 0; i < 1000 && !pm_is('0', '0'); i++) usleep(1000);
    user_sets("1\n"); unlink(RUN_DIR "/pm_hold_write");
    for (int i = 0; i < 1000 && !has("not in effect on ac"); i++) usleep(1000);
    size_t once = pm_sets();
    CHECK(once > before && has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":\"powermode 0 not in effect on ac\"}"));
    wait_s(65); CHECK(mode_is(1, 0) && pm_sets() == once && keys_are("-1", "-1", "1", "-1"));
  } else if (!strcmp(test, "sleep")) {
    // No pmset asleep nor in the DarkWake after it for a change announced meanwhile; the full wake reads it at once
    for (int i = 0; i < 2; i++) {
      int dark = i;  // announced in the DarkWake, or asleep
      user_sets("0\n"); wait_s(7); CHECK(mode_is(0, 0));  // the minute's read is a minute away
      sim_pm_reads = 0;
      on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
      if (!dark) user_sets("1\n");
      wait_s(4); CHECK(asleep && !sim_pm_reads);
      sim_caps = 9; sim_slept += 15; wait_s(12);
      CHECK(!asleep && dark_wake && !sim_pm_reads);
      if (dark) user_sets("1\n");
      wait_s(8); CHECK(!sim_pm_reads);
      sim_caps = 15; on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
      CHECK(mode_after(1, 0, CYCLES_2) <= CYCLES_2 && sim_pm_reads == 1);
    }
    // a sleep of over a minute has the minute's read at the wake, which serves the announcement too
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    user_sets("2\n"); sim_pm_reads = 0; sim_slept += 600;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(20);
    CHECK(mode_is(2, 0) && sim_pm_reads == 1);
    // the stop puts back the mode of before the call and reads it back, and does not follow announcements
    CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(12); CHECK(mode_is(0, 0));
    sim_note_lag = 0; sim_notes++; sim_pm_reads = 0;
    term(th);
    CHECK(pm_is('2', '0') && sim_pm_reads == 2 && !sim_note_live && has("\"state\":\"stopped\""));
    return;
  } else CHECK(!"unknown test");
  term(th);
  CHECK(!sim_note_live && md(0) == 0 && md(1) == 0);
}

// Only a pmset child started after SIGTERM can be running in this fixture.
static int stop_pm_polls, stop_pm_with_manual_fans;
static void check_stop_pm_fans(void) {
  if (pm.pid) {
    stop_pm_polls++;
    if (md(0) || md(1)) stop_pm_with_manual_fans++;
  }
}
static void test_pm_stop(pthread_t th) {
  pm_set("2\n"); wait_s(12);
  CHECK(!strcmp(ask("quiet 600"), "ok\n")); wait_s(4);
  CHECK(pm_is('0', '0') && keys_are("2", "-1", "-1", "-1"));
  sim_temp = 106; wait_s(12);
  CHECK(md(0) == 1 && md(1) == 1);
  fclose(fopen(RUN_DIR "/pm_hang", "w"));
  sim_on_usleep = check_stop_pm_fans;
  double start = mono(); term(th);
  CHECK(stop_pm_polls > 0 && !stop_pm_with_manual_fans && md(0) == 0 && md(1) == 0);
  CHECK(mono() - start >= 5 && mono() - start < 5.2);
  CHECK(has("pmset timed out") && keys_are("2", "-1", "-1", "-1"));
}

// Exercise the actual on-disk upgrade, start and stop on both sources in both profile orders.
static void migration_fixture(int variant, int prepare) {
  int ac = (variant & 1) ? 2 : 1, battery = 3 - ac;
  int chosen = variant & 2;
  if (prepare) {
    FILE *f = fopen(SETTINGS_DIR "/settings", "w");
    if (!f) abort();
    fprintf(f, "user_powermode_ac=%d\nprofile_ac=%s\nsaved_powermode_ac=1\nsaved_powermode_battery=2\nprofile_battery=%s\n",
            chosen ? 0 : -1, ac == 1 ? "low-power" : "high-power", battery == 1 ? "low-power" : "high-power");
    if (chosen) fputs("user_powermode_battery=0\n", f);
    fclose(f);
    pm_set(chosen ? "0" : ac == 1 ? "1" : "2");
    pm_set_battery(chosen ? "0" : battery == 1 ? "1" : "2");
  } else {
    CHECK(has("\"profile_ac\":\"apple\",\"profile_battery\":\"apple\""));
    CHECK(keys_are("-1", "-1", chosen ? "0" : ac == 1 ? "1" : "2", chosen ? "0" : battery == 1 ? "1" : "2"));
    CHECK(pm_is('0' + (chosen ? 0 : ac), '0' + (chosen ? 0 : battery)));
    CHECK(pm_sets() == 0);
  }
}

static void test_migration(void) {
  for (int src = 0; src < 2; src++) for (int old = 1; old <= 2; old++) for (int choice = -1; choice <= 2; choice++) {
    const char *name = src ? "battery" : "ac";
    char file[256];
    snprintf(file, sizeof file, "user_powermode_%s=%d\nsaved_powermode_%s=2\nprofile_%s=%s\n",
             name, choice, name, name, old == 1 ? "low-power" : "high-power");
    Settings parsed;
    settings_parse(file, &parsed);
    CHECK(parsed.profile[src] == P_APPLE);
    CHECK(parsed.user_powermode[src] == (choice < 0 ? old : choice));
    CHECK(parsed.saved_powermode[src] == -1 && parsed.profile[1-src] == P_MODERATE);
  }
  Command cmd;
  const char *low = "profile ac low-power", *high = "profile battery high-power";
  CHECK(!strcmp(parse_command(low, strlen(low), &cmd) ?: "", "unknown profile"));
  CHECK(!strcmp(parse_command(high, strlen(high), &cmd) ?: "", "unknown profile"));
}

// A release and retake could look right at the end of the cycle but drop the maximum
// in between. Check the mode writes and (on M4) the start of the Ftst unlock as well.
static void missed_at_max(int m4, int sensors) {
  CHECK(sensors ? !ctl.emergency && ctl.fails >= MAX_FAILS : ctl.emergency && !ctl.fails);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && tg(0) == 5777 && tg(1) == (m4 ? 6100 : 5777));
  int zero = sim_md_zero, gaps = logged("an unannounced sleep");
  double unlocked = sim_ftst_at;
  sim_slept += 7; wait_s(6);
  CHECK(logged("an unannounced sleep") == gaps + 1 && sim_md_zero == zero);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && tg(0) == 5777 && tg(1) == (m4 ? 6100 : 5777));
  CHECK(!m4 || (ftst() == 1 && sim_ftst_at == unlocked));
}

static void test_dark_sleep(pthread_t th, int m4) {
  sim_temp = 107; wait_s(40);
  CHECK(sim_scheduled && sim_connection.live == 1 && sim_assertions == 1);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));
  sim_clamshell = 1; sim_pss = 1; sim_caps = 9;
  // Both orders of the two sources. powerd's dark bits include disk (0x10).
  if (m4) capability(0, 0x19);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  if (!m4) capability(0, 0x19);
  wait_s(9.9);
  CHECK(!sim_fan_manual(0) && !sim_fan_manual(1) && (!m4 || !ftst()) && !sim_assertions && !sim_pss_reads);
  CHECK(has("\"state\":\"asleep\""));
  wait_s(1.2);
  CHECK(has("\"dark\":true") && has("\"state\":\"running\"") && has("\"type\":\"wake\""));
  CHECK(sim_pss_reads == 1 && logged("resuming in DarkWake after 10") == 1 && !sim_assertions);
  CHECK(m4 ? ftst() == 1 : md(0) == 1 && md(1) == 1);
  wait_s(6);
  CHECK(tg(0) == 5777 && tg(1) == (m4 ? 6100 : 5777) && (!m4 || ftst() == 1));

  // The holder dies. No legacy WillSleep. Both fans must be Apple's BEFORE the ack.
  // Drop the CPU-on callback: the clock gap must recover control on its own.
  sim_pss = 0;
  capability(17, 0);
  CHECK(sim_ack_safe && has("\"state\":\"asleep\"") && !sim_assertions);
  int writes = sim_smc_writes;
  wait_s(3);
  CHECK(sim_smc_writes == writes);
  sim_slept += 110; wait_s(8);
  CHECK(logged("woke after 110 s") == 1 && has("\"dark\":true") && has("\"state\":\"running\""));
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));

  // Drop both messages on a SHORT sleep. The cold chip must start a new average with no hold.
  sim_temp = 48; sim_slept += 3; wait_s(3);
  CHECK(logged("an unannounced sleep of 3 s") == 1 && has("\"dark\":true"));
  CHECK(warming(&ctl) && !ctl.low_since && !ctl.last_down && !ctl.avg && !ctl.level);
  CHECK(!sim_fan_manual(0) && !sim_fan_manual(1) && (!m4 || !ftst()));
  wait_s(6);
  CHECK(!warming(&ctl) && ctl.avg < 55 && logged("an unannounced sleep") == 1);

  // The full-wake callback gets there before the next cycle. No second restart into DarkWake.
  sim_temp = 107; wait_s(25);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1));
  sim_slept += 40; sim_temp = 50; sim_caps = 15; sim_clamshell = 0;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  // Only the next reading can clear Max cooling. Do not start a new Ftst unlock in the meantime.
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));
  wait_s(10);
  CHECK(!sim_fan_manual(0) && !sim_fan_manual(1) && (!m4 || !ftst()));
  CHECK(logged("an unannounced sleep") == 2 && has("\"dark\":false") && ctl.avg < 55);

  // Ordinary curve targets are still handed back immediately on detection.
  sim_temp = 85; wait_s(40);
  CHECK(!needs_max(&ctl) && sim_fan_manual(0) && sim_fan_manual(1));
  sim_slept += 4;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  CHECK(!sim_fan_manual(0) && !sim_fan_manual(1) && (!m4 || !ftst()));

  sim_fail = 1; wait_s(25);
  missed_at_max(m4, 1);
  sim_fail = 0; sim_temp = 107; wait_s(20);
  missed_at_max(m4, 0);

  // Forced sleep even while plugged in and blocked. CPU loss cancels early resume.
  sim_pss = 1; sim_caps = 9;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  capability(0, 0x19); wait_s(8);
  writes = sim_smc_writes;
  capability(19, 0); wait_s(5);
  CHECK(sim_ack_safe && sim_smc_writes == writes && has("\"state\":\"asleep\"") && sim_pss_reads == 1);
  CHECK(logged("the Mac is going to sleep:") == 3);
  int gaps = logged("an unannounced sleep");
  sim_slept += 2;
  capability(0, 0x19); wait_s(2);
  CHECK(has("\"dark\":true") && logged("CPU back after 2 s: resuming (video off)") == 1 &&
        logged("woke after 2 s") == 0 && logged("an unannounced sleep") == gaps);
  wait_s(8);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));

  // Without a current assertion or on battery, even a dark target alone is insufficient.
  for (int i = 0; i < 3; i++) {
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    sim_pss = 1;
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    capability(0, 0x19); wait_s(7);
    if (i == 0) sim_pss = 0;
    if (i == 1) sim_pss = -1;
    if (i == 2) sim_battery = 1;
    wait_s(10);
    CHECK(has("\"state\":\"asleep\"") && logged("resuming in DarkWake") == 1);
  }
  CHECK(sim_pss_reads == 3 && !sim_stray && !sim_order_bad);
  // CPU loss can be first. This used to expect the park to survive a late dark
  // target. A fresh CPU-on after CPU loss now ends it, even below the clock threshold.
  sim_battery = 0;
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  sim_temp = 107; wait_s(24);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1));
  if (m4) sim_ftst_stuck = 1;
  capability(20, 0);
  CHECK(m4 ? ftst() == 1 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5777 && tg(1) == 6100 &&
             has("\"fans_by\":\"max_held\"") : sim_ack_safe);
  sim_ftst_stuck = 0;
  vt_sync();
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  wait_s(2);
  CHECK(!sim_fan_manual(0) && !sim_fan_manual(1) && (!m4 || !ftst()) && has("\"state\":\"asleep\""));
  unsigned sleep_seq = ev_seq;
  sim_pss = 0;
  sim_slept += 0.328;
  capability(0, 0x19); wait_s(8);
  CHECK(ev_seq == sleep_seq + 1 && ev_type == EV_WAKE && has("\"state\":\"running\"") && has("\"dark\":true"));
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && tg(0) == 5777 && tg(1) == (m4 ? 6100 : 5777));
  CHECK(sim_pss_reads == 3 && !sim_order_bad && logged("CPU back after 0 s: resuming (video off)") == 1);

  // Initial or repeated CPU-on notices without a CPU-off wait do not transition or hand back.
  unsigned wake_seq = ev_seq;
  int returns = logged("CPU back after ");
  writes = sim_smc_writes;
  capability(0, 0x19);
  capability(0, 0x1b);
  CHECK(ev_seq == wake_seq && dark_wake && sim_smc_writes == writes);
  CHECK(logged("CPU back after ") == returns);

  // After that return, the next real sleep is announced only through WillSleep.
  int legacy_acks = sim_sleep_allowed, cpu_acks = sim_acks;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(sim_sleep_allowed == legacy_acks + 1 && sim_acks == cpu_acks &&
        ev_seq == wake_seq + 1 && ev_type == EV_SLEEP && has("\"state\":\"asleep\""));
  CHECK(m4 ? !ftst() && MD(0) == 3 && MD(1) == 3 : !md(0) && !md(1));
  sim_slept += 4; wait_s(8);
  CHECK(ev_seq == wake_seq + 2 && ev_type == EV_WAKE && logged("woke after 4 s of sleep") == 1);
  CHECK(has("\"dark\":true") && sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));

  // Abort before sleeping, once returning to DarkWake and once returning to full wake.
  for (int full = 0; full < 2; full++) {
    capability(24 + full, 0);
    CHECK(sim_ack_safe && has("\"state\":\"asleep\""));
    sleep_seq = ev_seq;
    sim_caps = full ? 15 : 9;
    capability(0, full ? 0x1b : 0x19); wait_s(8);
    CHECK(ev_seq == sleep_seq + 1 && ev_type == EV_WAKE && has("\"state\":\"running\""));
    CHECK(has(full ? "\"dark\":false" : "\"dark\":true") && sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));
    CHECK(logged("CPU back after ") == returns + full + 1);
  }

  // After a real gap, either full-wake notice can be first. Only the first resumes.
  for (int legacy_first = 0; legacy_first < 2; legacy_first++) {
    capability(26 + legacy_first, 0);
    CHECK(sim_ack_safe && has("\"state\":\"asleep\""));
    sleep_seq = ev_seq;
    const char *legacy_log = legacy_first ? "full wake: System Capabilities" : "full wake (control had already resumed)";
    int legacy_wakes = logged(legacy_log);
    int cpu_wakes = logged("CPU back after 3 s: resuming (video on)");
    sim_caps = 15; sim_slept += 3;
    if (legacy_first) on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    else capability(0, 0x1b);
    CHECK(ev_seq == sleep_seq + 1 && ev_type == EV_WAKE && !dark_wake);
    if (legacy_first) capability(0, 0x1b);
    else on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(8);
    CHECK(ev_seq == sleep_seq + 1 && has("\"state\":\"running\"") && has("\"dark\":false"));
    CHECK(logged(legacy_log) == legacy_wakes + 1 && logged("CPU back after 3 s: resuming (video on)") == cpu_wakes + !legacy_first);
    CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));
  }

  // Close the lid again and stay in DarkWake without CPU loss. This gets a fresh 10 s check.
  sim_caps = 9; sim_clamshell = 1; sim_pss = 1;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  capability(0, 0x19); wait_s(9.9);
  CHECK(has("\"state\":\"asleep\"") && sim_pss_reads == 3);
  wait_s(1.2);
  CHECK(has("\"dark\":true") && has("\"state\":\"running\"") && sim_pss_reads == 4);
  wait_s(7);
  CHECK(sim_fan_manual(0) && sim_fan_manual(1) && (!m4 || ftst() == 1));

  // The event records a clock-confirmed sleep separately from the short and aborted returns.
  uint32_t next, count;
  uint8_t *b = load_ring("events.ring", "FTEV", EVENT_REC, 4096, &next, &count);
  int observed = 0, unobserved = 0;
  for (uint32_t i = 0; b && i < count; i++) {
    int pair = ev_type_arg(b, i);
    observed += pair == EV_WAKE * 256;
    unobserved += pair == EV_WAKE * 256 + WAKE_NO_SLEEP;
  }
  CHECK(observed == 8 && unobserved == 5);
  free(b);
  sim_ack_error = 1;
  capability(21, 0); capability(22, 0);
  sim_ack_error = 0;
  capability(0, 0x19); wait_s(12);
  CHECK(logged("IOPMConnection acknowledgement failed") == 1);
  CHECK(has("\"state\":\"asleep\"") && sim_pss_reads == 4);
  term(th);
  if (m4) {
    printf("sleep-dark-m4: longest time with Ftst at 1 and a fan on automatic %.3f s\n", sim_unmanaged_max);
    CHECK(sim_unmanaged_max < 1 && !sim_order_bad && !sim_stray);
  }
}

static void cpu_off_during_query(void) {
  sim_on_status = NULL;
  if (pthread_mutex_trylock(&smc_lock)) return;  // fail the token check below instead of hanging
  pthread_mutex_unlock(&smc_lock);
  sim_notice(NULL, &sim_connection, 23, 0);
}

static void new_sleep_during_query(void) {
  sim_on_status = NULL;
  if (pthread_mutex_trylock(&smc_lock)) return;
  pthread_mutex_unlock(&smc_lock);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_notice(NULL, &sim_connection, 0, 0x19);
}

static void test_sleep_fallback(pthread_t th) {
  sim_temp = 107; wait_s(30);
  // A void SetDispatchQueue can fail silently. The callback must actually arrive to use the shortcut.
  if (sim_registration_error) CHECK(!sim_connection.live && !sim_scheduled && logged("IOPMConnection registration failed") == 1);
  else CHECK(sim_connection.live == 1 && sim_scheduled && !logged("IOPMConnection"));
  sim_pss = 1; sim_caps = 9;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  wait_s(59);
  CHECK(!md(0) && !md(1) && has("\"state\":\"asleep\"") && sim_pss_reads == !sim_registration_error);
  CHECK(logged("IOPMConnection") == 1 && logged("DarkWake delivery failed") == !sim_registration_error);
  wait_s(7);
  CHECK(md(0) && md(1) && has("\"dark\":true") && logged("the announced sleep did not arrive") == 1);
  sim_temp = 45; sim_slept += 110; wait_s(7);
  CHECK(!md(0) && !md(1) && logged("an unannounced sleep of 110 s") == 1 && ctl.avg < 50);
  if (!sim_registration_error) {
    // One missed delivery must not disable later 10 s resumes. Another miss still logs only once.
    for (int i = 0; i < 2; i++) {
      on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
      on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
      if (i) capability(0, 0x19);
      wait_s(12);
      CHECK(sim_pss_reads == i + 2 && logged("DarkWake delivery failed") == 1);
      CHECK(i ? has("\"state\":\"running\"") && logged("resuming in DarkWake after 10") == 1 : has("\"state\":\"asleep\""));
    }
    // A CPU-off callback must run and acknowledge while the query is outstanding.
    // Its result supersedes the earlier snapshot, even though the assertion still reads 1.
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    capability(0, 0x19);
    sim_on_status = cpu_off_during_query;
    wait_s(12);
    CHECK(sim_token == 23 && sim_ack_safe && has("\"state\":\"asleep\""));
    CHECK(sim_pss_reads == 4 && logged("resuming in DarkWake") == 1);

    // A second WillSleep with the same target must get its own full 10 s wait.
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    capability(0, 0x19);
    sim_on_status = new_sleep_during_query;
    wait_s(18);
    CHECK(sim_pss_reads == 5 && has("\"state\":\"asleep\""));
    wait_s(4);
    CHECK(sim_pss_reads == 6 && logged("resuming in DarkWake after 10") == 2 && has("\"state\":\"running\""));
  }
  term(th);
}

// (6 Dec, T01) A daemon that starts inside a DarkWake never saw the sleep: launchd restarts it after a crash, or after
// it left because the SMC could not be reopened. It used to count as a fully awake Mac: fans left to Apple with the
// Apple profile, keep-awake assertion taken. Now the root domain's capabilities say so at start, and when they cannot
// be read (unsure) it is a DarkWake too, until the full wake or a command from the app.
static void wake_start_fixture(int unsure) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  if (f) { fputs("profile_ac=apple\nprofile_battery=apple\n", f); fclose(f); }
  sim_temp = 85; sim_caps = unsure ? -1 : kIOPMSystemCapabilityCPU | kIOPMSystemCapabilityNetwork;
}
static void test_wake_start(pthread_t th, int unsure) {
  wait_s(12);
  CHECK(has("\"dark\":true") && has("\"profile\":\"apple\"") && has("\"reason\":\"curve\"") && !has("\"reason\":\"apple\""));
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 4000 && tg(1) == 4000 && logged("-> 4000 rpm, rpm 4000/4000 (written) (Power Nap: moderate curve)") == 1);
  // (6 Dec, log audit) the start line gives the value read and the rules chosen; it used to say only "not fully awake"
  CHECK(logged(unsure ? "start: System Capabilities not readable: Power Nap rules until the full wake"
                      : "start: System Capabilities 9, graphics off: Power Nap rules until the full wake") == 1);
  CHECK(sim_assertions == 0 && logged("keeping the Mac awake") == 0 && has("\"keep_awake\":{\"enabled\":true,\"active\":false}"));
  if (unsure) CHECK(!strcmp(ask("keep-awake on"), "ok\n"));  // a command from the app: somebody is at the Mac
  else on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(1.5);
  if (!unsure) sim_caps = 15;  // the property catches up with the notification
  wait_s(5.5);
  // Keeping the Mac awake came with the full wake. It now waits for the average to have been hot for 30 s in a row,
  // the seconds in the DarkWake included: 15 so far.
  CHECK(has("\"dark\":false") && has("\"reason\":\"apple\"") && md(0) == 0 && md(1) == 0 && sim_assertions == 0);
  wait_s(25);
  CHECK(sim_assertions == 1 && logged("chip hot: keeping the Mac awake (average ") == 1);
  if (unsure) CHECK(logged("Power Nap rules end: a command from the app (System Capabilities not readable)") == 1);
  else CHECK(logged("full wake (control had already resumed): System Capabilities 9, graphics off at the notification") == 1 &&
             logged("System Capabilities 15, graphics on, 1.") == 1 && logged("s after the full-wake notification") == 1 &&
             logged("after the start") == 0);
  wait_s(85);  // unsure: the watch from the start ends at two minutes, once; it ended at the full wake otherwise
  CHECK(logged("System Capabilities") == 3 && (!unsure || logged("System Capabilities still not readable 120 s after the start") == 1));
  term(th);
  CHECK(md(0) == 0 && md(1) == 0 && sim_assertions == 0);
}

// (6 Dec, E02) The daemon died during a call with the mode from before it saved (2), and in that minute the user chose
// Low Power in System Settings. The first read after the restart used to write 2 back. A mode that is neither the
// call's Automatic nor the saved one was set by somebody else: it stays and becomes the choice.
static void energy_crash_fixture(void) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  if (f) { fputs("user_powermode_ac=2\nsaved_powermode_ac=2\npending_powermode_ac=0\n", f); fclose(f); }
  pm_set("1\n");
}
static void test_energy_crash(pthread_t th) {
  wait_s(12);
  CHECK(pm_is('1', '0') && pm_sets() == 0 && keys_are("-1", "-1", "1", "-1") && strstr(settings_file(), "pending_powermode_ac=0\n"));
  CHECK(has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}") && has("\"energy_mode_pending\":{\"ac\":null,"));
  CHECK(logged("power mode (ac): changed outside fancurve to powermode 1: left as it is") == 1);
  CHECK(logged("power mode (ac) at start: macOS has powermode 1: adopted as the choice: a call had saved powermode 2, and macOS has neither it nor Automatic") == 1);
  CHECK(logged("power mode (battery) at start: macOS has powermode 0: no choice made: left as it is") == 1);
  wait_s(70);  // the next minute's read leaves it too
  CHECK(pm_is('1', '0') && pm_sets() == 0);
  term(th);
  CHECK(pm_is('1', '0') && pm_sets() == 0 && keys_are("-1", "-1", "1", "-1"));
}

// (8 Dec, F1) The same death, but the app renews the call before the first read ends (the read hangs for 2 s): the
// call is on when the daemon first sees Low Power. It stays Low Power, becomes the choice, and the end of the call
// does not write High Power over it.
static void energy_crash_call_fixture(void) {
  FILE *f = fopen(SETTINGS_DIR "/settings", "w");
  if (f) { fputs("user_powermode_ac=2\nsaved_powermode_ac=2\npending_powermode_ac=0\ncall_powermode_ac=0\n", f); fclose(f); }
  pm_set("1\n");
  fclose(fopen(RUN_DIR "/pm_hang", "w"));
}
static void test_energy_crash_call(pthread_t th) {
  wait_s(0.5);
  CHECK(!strcmp(ask("quiet 150"), "ok\n"));
  wait_s(2.5);
  unlink(RUN_DIR "/pm_hang");
  wait_s(10);
  CHECK(pm_is('1', '0') && pm_sets() == 0 && keys_are("-1", "-1", "1", "-1") && strstr(settings_file(), "call_powermode_ac=-1\n"));
  CHECK(logged("power mode (ac) at start: macOS has powermode 1: adopted as the choice") == 1);
  CHECK(!strcmp(ask("quiet off"), "ok\n"));
  wait_s(5);
  CHECK(pm_is('1', '0') && pm_sets() == 0 && !strstr(read_file(RUN_DIR "/pm_log"), "powermode 2"));
  term(th);
  CHECK(pm_is('1', '0') && pm_sets() == 0);
}

// (6 Dec) The app's plist sends stderr to fancurve.err and no newsyslog rule comes with it: over 1 MB at start the
// file becomes .old, replacing the one before, and stderr starts a new one. "link": fancurve.err is a link to the
// file stderr writes to, and nothing is touched. "dir": .old cannot be replaced, and the file is emptied where it is.
// "small": 1 MB exactly is left alone. "fallback": the log cannot be opened, so its lines go to stderr, and the file
// that was at 1 MB at start is capped as soon as they take it over.
enum { ERR_BIG = (1 << 20) + 1 };
static int real_stderr = -1;
static void errcap_fixture(const char *kind) {
  const char *file = strcmp(kind, "link") ? RUN_DIR "/fancurve.err" : RUN_DIR "/elsewhere";
  if (!strcmp(kind, "link")) symlink(file, RUN_DIR "/fancurve.err");
  if (!strcmp(kind, "dir")) mkdir(RUN_DIR "/fancurve.err.old", 0755);
  else { FILE *f = fopen(RUN_DIR "/fancurve.err.old", "w"); if (f) { fputs("older\n", f); fclose(f); } }
  if (!strcmp(kind, "fallback")) symlink(RUN_DIR "/nowhere", RUN_DIR "/fancurve.log");
  int fd = open(file, O_WRONLY | O_APPEND | O_CREAT, 0600);
  if (fd < 0 || ftruncate(fd, strcmp(kind, "small") && strcmp(kind, "fallback") ? ERR_BIG : ERR_BIG - 1)) abort();
  fflush(stderr); real_stderr = dup(2); dup2(fd, 2); close(fd);
}
static void test_errcap(pthread_t th, const char *kind) {
  struct stat err, old, now;
  wait_s(2);
  CHECK(write(2, "x", 1) == 1 && fstat(2, &now) == 0);
  int has_err = lstat(RUN_DIR "/fancurve.err", &err) == 0, has_old = lstat(RUN_DIR "/fancurve.err.old", &old) == 0;
  CHECK(has_err && has_old);
  if (!strcmp(kind, "link")) {
    CHECK(S_ISLNK(err.st_mode) && now.st_size == ERR_BIG + 1 && S_ISREG(old.st_mode) && old.st_size == 6);
    CHECK(stat(RUN_DIR "/elsewhere", &err) == 0 && err.st_ino == now.st_ino && (err.st_mode & 0777) == 0600);
  } else if (!strcmp(kind, "small")) {
    CHECK(err.st_ino == now.st_ino && now.st_size == ERR_BIG && (err.st_mode & 0777) == 0600 && old.st_size == 6);
  } else if (!strcmp(kind, "dir")) {
    CHECK(S_ISREG(err.st_mode) && err.st_ino == now.st_ino && now.st_size == 1 && S_ISDIR(old.st_mode));
  } else if (!strcmp(kind, "fallback")) {
    CHECK(S_ISREG(err.st_mode) && err.st_ino == now.st_ino && now.st_size < ERR_BIG && (err.st_mode & 0777) == 0644);
    CHECK(S_ISREG(old.st_mode) && old.st_size >= ERR_BIG && access(RUN_DIR "/nowhere", F_OK) != 0);
  } else {
    CHECK(S_ISREG(err.st_mode) && err.st_ino == now.st_ino && now.st_size == 1 && (err.st_mode & 0777) == 0644);
    CHECK(S_ISREG(old.st_mode) && old.st_size == ERR_BIG && (old.st_mode & 0777) == 0600);
  }
  // (6 Dec, log audit) what the cap did, with the size before: in the log, or in the new fancurve.err when the log
  // cannot be opened
  if (!strcmp(kind, "")) CHECK(logged("fancurve.err was 1048577 bytes: it is now fancurve.err.old and a new one starts") == 1);
  else if (!strcmp(kind, "dir")) CHECK(logged("fancurve.err was 1048577 bytes and could not become fancurve.err.old (Is a directory): emptied") == 1);
  else if (!strcmp(kind, "fallback")) CHECK(strstr(read_file(RUN_DIR "/fancurve.err"), "bytes: it is now fancurve.err.old and a new one starts\n") != NULL);
  else CHECK(logged("fancurve.err was") == 0);
  term(th);
  dup2(real_stderr, 2); close(real_stderr);
  CHECK(md(0) == 0 && md(1) == 0);
}

// (6 Dec, M10) Without newsyslog (the app's service) fancurve.log becomes .old past 50 MB. When the rename fails
// (fails) the log used to keep growing: now it is emptied where it is, and the cap holds all the same.
enum { LOG_BIG = (50 << 20) + 1 };
static void logcap_fixture(int fails) {
  int fd = open(RUN_DIR "/fancurve.log", O_WRONLY | O_CREAT, 0644);
  if (fd < 0 || ftruncate(fd, LOG_BIG)) abort();  // a sparse file: no 50 MB are written
  close(fd);
  sim_no_log_old = fails;
}
static void test_logcap(pthread_t th, int fails) {
  struct stat log, old;
  wait_s(12);
  CHECK(stat(RUN_DIR "/fancurve.log", &log) == 0 && log.st_size > 0 && log.st_size < 1 << 20 && logged("start: 2 fans") == 1);
  if (fails) CHECK(stat(RUN_DIR "/fancurve.log.old", &old) != 0);
  else CHECK(stat(RUN_DIR "/fancurve.log.old", &old) == 0 && old.st_size == LOG_BIG);
  // (6 Dec, log audit) the new file starts by saying why, with the size and the error
  CHECK(logged(fails ? "fancurve.log was 52428801 bytes and could not become fancurve.log.old (Permission denied): emptied"
                     : "fancurve.log was 52428801 bytes: it is now fancurve.log.old and a new one starts") == 1);
  term(th);
  CHECK(logged("stopped: fans on automatic") == 1 && stat(RUN_DIR "/fancurve.log", &log) == 0 && log.st_size < 1 << 20);
}

// The size of the log over a day (6 Dec, log audit): 17 hours awake, each with half an hour of a build at 86 °C and
// the rest idle between 46 and 58 °C, a call of 40 minutes, a profile switched and back, two energy choices, two hours
// on battery, then 7 hours of sleep with a DarkWake of two minutes in the middle. "day-faults": the same day on a Mac
// whose fans macOS never gives up, with a pmset whose writes all hang. Prints the lines and bytes the log got.
static void test_day(pthread_t th, int faults) {
  struct stat sb;
  wait_s(12);
  if (faults) { sim_refuse = 1; fclose(fopen(RUN_DIR "/pm_hang_writes", "w")); CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); }
  unsigned seed = 7;
  for (int h = 0; h < 17; h++) {
    if (h == 5) CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
    if (h == 9) CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
    if (h == 6) CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
    if (h == 10) CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
    if (h == 8) sim_battery = 1;
    if (h == 10) sim_battery = 0;
    for (int m = 0; m < 60; m++) {
      seed = seed * 1103515245 + 12345;
      int build = m >= 25 && m < 55;
      sim_temp = build ? 84 + (float)(seed >> 16 & 3) : 46 + (float)(seed >> 16 & 7) + (m >= 55 ? 4 : 0);
      if (m == 25) sim_proc(0, "compiler", 6);
      if (m == 55) sim_proc(0, "compiler", -1);
      if (h == 3 && m < 40) CHECK(!strcmp(ask("quiet 150"), "ok\n"));
      if (h == 3 && m == 40) CHECK(!strcmp(ask("quiet off"), "ok\n"));
      wait_s(60);
    }
  }
  sim_temp = 50;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3.5 * 3600; wait_s(120);  // a DarkWake: no notification, the clocks tell
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3.5 * 3600; wait_s(2);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(10);
  int lines = logged("\n");
  // The budget: about 45 KB a day on the owner's Mac. The faults day used to write 132 KB, 1686 lines of them from a
  // pmset that timed out every minute.
  CHECK(stat(RUN_DIR "/fancurve.log", &sb) == 0 && sb.st_size <= (faults ? 64000 : 45000));
  if (faults) CHECK(logged("power mode (ac): powermode 2, was 0") <= 3 && logged("macOS does not give up the fans") <= 20);
  printf("%s: %d lines, %lld bytes in a day\n", faults ? "day-faults" : "day", lines, (long long)sb.st_size);
  unlink(RUN_DIR "/pm_hang_writes");
  term(th);
}

static const char power_path[] = DB_DIR "/" POWER_RING;
static const char power_tmp[] = DB_DIR "/" POWER_RING_TMP;
static const char power_victim[] = DB_DIR "/victim";
static void power_fixture(const char *mode) {
  if (!strcmp(mode, "desktop")) return;
  sim_power_history = 1;
  if (!strcmp(mode, "history") || !strcmp(mode, "clock-day") || !strcmp(mode, "clock-hour") ||
      !strcmp(mode, "clock-jitter")) return;
  if (!strcmp(mode, "symlink") || !strcmp(mode, "hardlink")) {
    FILE *f = fopen(power_victim, "w");
    CHECK(f != NULL);
    if (!f) return;
    fputs("keep me", f); fclose(f);
    CHECK((!strcmp(mode, "symlink") ? symlink(power_victim, power_path) : link(power_victim, power_path)) == 0);
    return;
  }
  FILE *f = fopen(power_path, "wb");
  CHECK(f != NULL);
  if (!f) return;
  uint8_t h[RING_HEADER], raw[POWER_REC];
  int wrap = !strcmp(mode, "wrap"), future = !strcmp(mode, "clock-restart");
  if (future) vt_now = vt_limit = 1020;
  uint32_t count = wrap ? POWER_CAP - 1 : future ? 3 : !strcmp(mode, "record") ? 1 : 0;
  ring_header_pack(h, "FP1M", POWER_REC, POWER_CAP, count, count);
  if (!strcmp(mode, "version")) h[4] = 2;
  if (!strcmp(mode, "magic")) h[0] = 'Z';
  if (!strcmp(mode, "counters")) h[19] = 255;
  CHECK(fwrite(h, 1, sizeof h, f) == sizeof h);
  if (strcmp(mode, "short")) {
    CHECK(ftruncate(fileno(f), RING_HEADER + POWER_CAP * POWER_REC + !strcmp(mode, "large")) == 0);
    PowerReading sample = power_values(30, 45, -15, 65, 80, 1);
    for (uint32_t i = 0; i < count; i++) {
      double end = wrap ? 1800000000 - 60.0 * (count - i) : i == 2 ? 1800001620 : 1800000900 + i * 60;
      power_pack(raw, end, &sample);
      if (!wrap && !future) raw[24] = 125;  // A corrupt record, independent of the current clock.
      if (fwrite(raw, 1, sizeof raw, f) != sizeof raw) { CHECK(0); break; }
    }
  }
  CHECK(fclose(f) == 0);
}
static uint8_t *power_test_ring(uint32_t *next, uint32_t *count) {
  return load_ring(POWER_RING, "FP1M", POWER_REC, POWER_CAP, next, count);
}
static float power_test_watts(const uint8_t *p) {
  uint32_t bits = u32(p);
  float value;
  memcpy(&value, &bits, sizeof value);
  return value;
}
static void test_power_ring(pthread_t th, const char *mode) {
  struct stat st;
  uint32_t next = 0, count = 0;
  wait_s(5);
  if (!strcmp(mode, "desktop")) {
    wait_s(180);
    CHECK(lstat(power_path, &st) != 0 && errno == ENOENT && sim_power_reads == 0);
    term(th);
    return;
  }
  if (!strcmp(mode, "history")) {
    sim_power_in = 50000;
    wait_s(31);
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count == 1 && next == 1);
    if (b) {
      const uint8_t *v = b + RING_HEADER;
      CHECK(power_test_watts(v + 8) == 40 && power_test_watts(v + 12) == 45 && power_test_watts(v + 16) == -15);
      CHECK(power_test_watts(v + 20) == 65 && v[24] == 80 && v[25] == 1);
      free(b);
    }
    sim_battery = 1;
    wait_s(60);
    b = power_test_ring(&next, &count);
    CHECK(b && count == 2 && next == 2);
    double before = 0;
    if (b) {
      const uint8_t *v = b + RING_HEADER + POWER_REC;
      before = get_f64(v);
      CHECK(before - get_f64(b + RING_HEADER) == 60 && power_test_watts(v + 8) == 0 && v[25] == 0);
      free(b);
    }
    int reads = sim_power_reads;
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 180;
    wait_s(65);
    CHECK(sim_power_reads == reads);
    b = power_test_ring(&next, &count);
    CHECK(b && count == 2 && next == 2);
    free(b);
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(125);
    b = power_test_ring(&next, &count);
    CHECK(b && count == 3 && next == 3 && get_f64(b + RING_HEADER + 2 * POWER_REC) - before > 180);
    free(b);
    FILE *victim = fopen(power_victim, "w");
    CHECK(victim != NULL);
    if (victim) { fputs("keep me", victim); fclose(victim); }
    CHECK(symlink(power_victim, power_tmp) == 0);
    sim_peer = 501; set_unsigned(1);
    CHECK(!strcmp(ask_answering("purge-power-history\n", "response %s\n", NULL), "error permission denied\n"));
    CHECK(lstat(power_path, &st) == 0 && lstat(power_tmp, &st) == 0);
    set_unsigned(0);
    CHECK(!strcmp(ask_answering("purge-power-history\n", "response %s\n", NULL), "ok\n"));
    wait_s(55);
    CHECK(lstat(power_path, &st) != 0 && errno == ENOENT);
    CHECK(lstat(power_tmp, &st) != 0 && errno == ENOENT && !strcmp(read_file(power_victim), "keep me"));
    CHECK(stat(DB_DIR "/temps-5s.ring", &st) == 0);
    wait_s(70);
    b = power_test_ring(&next, &count);
    CHECK(b && count == 1 && next == 1);
    double last = b ? get_f64(b + RING_HEADER) : 0;
    free(b);
    // A sleep inside a single minute still breaks the contiguous series.
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 4;
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    wait_s(105);
    b = power_test_ring(&next, &count);
    CHECK(b && count == 2 && next == 2 && get_f64(b + RING_HEADER + POWER_REC) - last == 120);
    free(b);
  } else if (!strcmp(mode, "clock-jitter")) {
    // Sample on each side of a 500 ms correction while the virtual cycle is parked. The first reading
    // starts a fresh minute. The second must stay in that bucket even though it crosses the minute boundary.
    pthread_mutex_lock(&smc_lock);
    double boundary = power_minute.end + POWER_MINUTE;
    sim_wall_shift += boundary + 0.25 - wall();
    power_poll(mono(), 1);
    CHECK(power_minute.end == boundary + POWER_MINUTE && power_minute.samples == 1);
    sim_power_in = 50000;
    sim_wall_shift -= 0.5;
    CHECK(wall() == boundary - 0.25);
    power_poll(mono(), 1);
    CHECK(power_minute.end == boundary + POWER_MINUTE && power_minute.samples == 2);
    pthread_mutex_unlock(&smc_lock);
    wait_s(75);
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count == 1 && next == 1 && get_f64(b + RING_HEADER) == boundary + POWER_MINUTE);
    if (b) {
      float average = power_test_watts(b + RING_HEADER + 8);
      CHECK(average > 30 && average < 50);
    }
    CHECK(logged("wall clock moved backwards, restarting minute sampling") == 0);
    free(b);
  } else if (!strcmp(mode, "clock-restart")) {
    wait_s(70);
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count == 4 && next == 4);
    if (b) {
      const uint8_t *raw = b + RING_HEADER;
      CHECK(get_f64(raw) == 1800000900 && get_f64(raw + POWER_REC) == 1800000960);
      CHECK(get_f64(raw + 2 * POWER_REC) == 1800001620 && get_f64(raw + 3 * POWER_REC) == 1800001080);
    }
    CHECK(logged("wall clock moved backwards, restarting minute sampling") == 1);
    free(b);
  } else if (!strcmp(mode, "clock-day") || !strcmp(mode, "clock-hour")) {
    wait_s(35);
    int day = !strcmp(mode, "clock-day");
    if (day) { sim_wall_shift = 86400; wait_s(75); }
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count > 0 && next == count);
    uint32_t prior_count = count;
    double prior = b && count ? get_f64(b + RING_HEADER + (count - 1) * POWER_REC) : 0;
    CHECK(prior > (day ? 1800086400 : 1800000000));
    free(b);
    sim_wall_shift = day ? 0 : -3600;
    wait_s(80);
    b = power_test_ring(&next, &count);
    CHECK(b && count > prior_count && next == count);
    if (b && count > prior_count && prior_count > 0) {
      const uint8_t *raw = b + RING_HEADER;
      CHECK(get_f64(raw + (prior_count - 1) * POWER_REC) == prior);
      double resumed = get_f64(raw + prior_count * POWER_REC);
      CHECK(resumed < prior && resumed <= wall() && wall() - resumed <= 80);
    }
    CHECK(logged("wall clock moved backwards, restarting minute sampling") == 1);
    free(b);
  } else if (!strcmp(mode, "wrap")) {
    wait_s(155);
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count == POWER_CAP && next == 2);
    free(b);
  } else {
    uint8_t *b = power_test_ring(&next, &count);
    CHECK(b && count == 0 && next == 0);
    free(b);
    CHECK(lstat(power_path, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1);
    if (!strcmp(mode, "symlink") || !strcmp(mode, "hardlink")) CHECK(!strcmp(read_file(power_victim), "keep me"));
  }
  term(th);
}

#include "soak.inc"

int main(int argc, char **argv) {
  const char *machine = argc > 1 && (argv[1][0] < '0' || argv[1][0] > '9') ? argv[1] : NULL;
  int second = argc > 1 && !machine;
  int rounds = 0;
  if (machine && (!strcmp(machine, "soak") || !strcmp(machine, "cli-soak") || !strcmp(machine, "proc-nomem"))) {
    char *end = NULL;
    long n = argc == 3 ? strtol(argv[2], &end, 10) : 0;
    if (!end || *end || n < 1 || n > 100000 || (!strcmp(machine, "proc-nomem") && n > 2)) return 2;
    rounds = (int)n;
  }
  pthread_t th; struct stat sb;
  sim_virtual = 1;
  sim_peer = getuid();
  if (machine) {
    static const char *const m4[] = {"m4", "stuck", "lowtg", "ftst", "stuck2", "restart", "cli", "soak", "cli-soak", "stall-m4", "m4-limits", "sleep-dark-m4"};
    int is_m4 = 0;
    for (size_t i = 0; i < sizeof m4 / sizeof *m4; i++) is_m4 |= !strcmp(machine, m4[i]);
    is_m4 |= !strncmp(machine, "lid-", 4);
    sim_use(is_m4 ? SIM_M4 : !strcmp(machine, "m1") || !strcmp(machine, "m1-limits") ? SIM_M1 : SIM_M5);
    sim_no_fans = !strcmp(machine, "air") || !strcmp(machine, "lid-guard-air"); sim_no_mode = !strcmp(machine, "nomode"); sim_refuse = !strcmp(machine, "refuse");
  }
  if (machine && (!strcmp(machine, "m6") || !strcmp(machine, "m6mini"))) { sim_table(keys_m6, sizeof keys_m6 / sizeof *keys_m6); sim_fans = machine[2] ? 1 : 2; }
  if (machine && (!strcmp(machine, "neo") || !strcmp(machine, "neofan"))) { sim_table(keys_neo, sizeof keys_neo / sizeof *keys_neo); sim_fans = machine[3] ? 1 : 0; }
  if (machine && (!strcmp(machine, "fans10") || !strcmp(machine, "stop10"))) {
    sim_table(keys_f10, keys_f10_make());
    for (int f = 2; f < 10; f++) { char k[5]; snprintf(k, 5, "F%dMn", f); setf(k, f == 9 ? 4000 : 1200); snprintf(k, 5, "F%dMx", f); setf(k, f == 9 ? 7000 : 6000); }
    setf("F0Mn", 1200); setf("F0Mx", 6000); setf("F1Mn", 1200); setf("F1Mx", 6000);
  } else {
    // (9 Dec 2026) fan 0 is a reference fan of the curves, the 16" M2 to M5's: 5777 rpm at most, so its levels are the
    // curve's own rpm, as the checks were written. Until then fan 0 went to 5700 and fan 1 to 6100, and the levels now
    // follow each fan's limits (on 6100, 2500 is 2640): the maximums and the manual rpm of these checks moved. Fan 1 is a
    // reference fan too, except on the M4 laptop (Ftst), "refuse" and "sensors", where it keeps 6100: there the two
    // fans have different maximums and levels (level_rpm), so max cooling, the hold at maximum and the CLI show which
    // fan got which. Fans with other maximums: "levels", "stall", "fans10".
    int f1_6100 = sim_machine == SIM_M4 || (machine && (!strcmp(machine, "refuse") || !strcmp(machine, "sensors")));
    setf("F0Mn", 1200); setf("F0Mx", 5777);
    if (key_named("F1Mn")) { setf("F1Mn", 1300); setf("F1Mx", f1_6100 ? 6100 : 5777); }
    if (machine && !strcmp(machine, "m4-limits")) setf("F1Mx", 65535);  // no plausible limits until the scenario says
    if (machine && !strcmp(machine, "m1-limits")) setf("F0Mx", 65535);  // the one fan: none until the scenario says
  }
  if (machine && (!strcmp(machine, "stall") || !strncmp(machine, "levels", 6))) {  // the 16" M1 Pro and its fans
    sim_use(SIM_M1); sim_table(keys_m1pro, sizeof keys_m1pro / sizeof *keys_m1pro);
    setf("F0Mn", 1499); setf("F0Mx", 4296); setf("F1Mn", 1499); setf("F1Mx", 4744);
    if (!strcmp(machine, "levels-bad")) setf("F1Mx", NAN);  // fan 1's maximum is not a number until the scenario says
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (machine && (!strcmp(machine, "descent") || !strcmp(machine, "ring") || !strcmp(machine, "ringkill") || !strcmp(machine, "soak"))) old_ring();
  if (machine && !strcmp(machine, "ring")) {
    FILE *f = fopen(DB_DIR "/victim", "w");
    if (f) { fputs("not a ring", f); fclose(f); }
    symlink(DB_DIR "/victim", DB_DIR "/temps-5s.ring.tmp");
    sim_ring_read_fails = 1; sim_ring_nomem = 1;
  }
  if (machine && !strcmp(machine, "ringkill")) sim_ring_die = 1;
  if (machine && !strncmp(machine, "migrate-", 8)) migration_fixture(atoi(machine + 8), 1);
  if (machine && !strcmp(machine, "choice")) choice_old_settings();
  if (machine && (!strcmp(machine, "lowpower") || !strcmp(machine, "lowpower2"))) fclose(fopen(RUN_DIR "/pm_low", "w"));  // no High Power
  if (machine && !strcmp(machine, "lowpower")) lowpower_fixture();
  if (machine && !strncmp(machine, "wake-", 5)) wake_start_fixture(!strcmp(machine, "wake-unsure"));
  if (machine && !strcmp(machine, "energy-crash")) energy_crash_fixture();
  if (machine && !strcmp(machine, "energy-crash-call")) energy_crash_call_fixture();
  if (machine && !strncmp(machine, "logcap", 6)) logcap_fixture(!strcmp(machine, "logcap-fail"));
  if (machine && !strcmp(machine, "m5x")) sim_fans = 1;
  if (machine && ((!strncmp(machine, "lid-", 4) && strcmp(machine, "lid-guard-desktop")) || !strcmp(machine, "soak"))) {
    static Key laptop[sizeof keys_m4 / sizeof *keys_m4 + 4];
    memcpy(laptop, keys_m4, sizeof keys_m4);
    memcpy(laptop + sizeof keys_m4 / sizeof *keys_m4, keys_lid + sizeof keys_lid / sizeof *keys_lid - 4, 4 * sizeof *laptop);
    sim_table(laptop, sizeof laptop / sizeof *laptop);
    sim_clamshell = !strcmp(machine, "lid-reboot") || !strcmp(machine, "lid-dock-restart") || !strcmp(machine, "lid-guard-restart") || !strcmp(machine, "lid-guard-reboot");
    sim_causes = !sim_clamshell;
    key_named("MSLD")->b[0] = (uint8_t)sim_clamshell;
    if (strcmp(machine, "soak")) sim_temp = 60;
  }
  if (machine && (!strcmp(machine, "lid-l3-restart") || !strcmp(machine, "lid-l3-malformed")))
    lid_shutdown_restart_fixture(!strcmp(machine, "lid-l3-malformed"));
  if (machine && (!strcmp(machine, "lid-guard-flow") || !strcmp(machine, "lid-guard-crash") || !strcmp(machine, "lid-guard-stop"))) pm_set("2\n");
  if (machine && !strcmp(machine, "lid-guard-keep")) {
    FILE *f = fopen(SETTINGS_DIR "/settings", "w");  // old settings, with a saved ladder enable and no guard key
    CHECK(f != NULL);
    if (f) { fputs("lid_awake=1\nlid_trip=85\nkeep_awake=0\n", f); fclose(f); }
  }
  if (machine && !strncmp(machine, "sleep-dark", 10)) {
    // These notice/clock tests model macOS's handback with no thermal sleep owner.
    // lid-guard-wake models the same notices while the guard owns the attempt.
    FILE *f = fopen(SETTINGS_DIR "/settings", "w");
    CHECK(f != NULL);
    if (f) { fputs("lid_guard=0\n", f); fclose(f); }
  }
  if (machine && !strcmp(machine, "lid")) { sim_table(keys_lid, sizeof keys_lid / sizeof *keys_lid); sim_clamshell = 0; sim_causes = 1; }
  if (machine && !strcmp(machine, "dev")) {
    sim_table(keys_lid, sizeof keys_lid / sizeof *keys_lid); sim_clamshell = 0; sim_causes = 1; key_named("TB1T")->value = 30.5;
  }
  if (machine && !strcmp(machine, "term")) sim_temp = 90;  // fans on the curve: the stop has them to hand back
  if (machine && !strcmp(machine, "restart")) {  // what a daemon stopped with Ftst stuck leaves behind
    key_named("Ftst")->b[0] = 1; key_named("F0Md")->b[0] = key_named("F1Md")->b[0] = 1;
    setf("F0Tg", 5777); setf("F1Tg", 6100); sim_ftst_stuck = 1; sim_temp = 77;
  }
  // The CLI scenarios have no daemon: the program runs here, on the same fake SMC.
  if (machine && !strcmp(machine, "cli-soak")) { soak_cli(rounds); printf("cli completed: %d checks, %d failed\n", checks, failures); return failures != 0; }
  if (machine && !strcmp(machine, "cli")) { test_cli4(); return failures != 0; }
  if (machine && !strcmp(machine, "cli5")) { test_cli5(); return failures != 0; }
  if (machine && !strcmp(machine, "no-power-notifications")) {
    sim_power_unavailable = 1;
    key_named("F0md")->b[0] = 1; setf("F0Tg", 2500);
    int rc = (int)(intptr_t)daemon_thread(RUN_DIR "/fancurve.log");
    CHECK(rc != 0 && !stop && md(0) == 0 && md(1) == 0);
    printf("%s: %d checks, %d failed\n", machine, checks, failures);
    return failures != 0;
  }
  if (machine && !strcmp(machine, "pm-stall")) fclose(fopen(RUN_DIR "/pm_hang", "w"));
  if (machine && !strcmp(machine, "sleep-fallback")) sim_registration_error = 1;
  if (machine && !strcmp(machine, "mode-refused")) sim_note_refused = 1;
  if (machine && !strcmp(machine, "power-queue")) queue_released = dispatch_semaphore_create(0);
  if (machine && !strcmp(machine, "peer-no-thread")) fail_peer_start = 1;
  if (machine && !strcmp(machine, "proc-nomem")) fail_proc_alloc = rounds;
  if (machine && !strncmp(machine, "errcap", 6)) errcap_fixture(machine[6] ? machine + 7 : "");
  int power_test = machine && !strncmp(machine, "power-ring-", 11);
  if (power_test) power_fixture(machine + 11);
  if (machine && !strcmp(machine, "soak")) sim_power_history = 1;
  pthread_create(&th, NULL, daemon_thread, RUN_DIR "/fancurve.log");

  if (machine) {
    if (power_test) test_power_ring(th, machine + 11);
    else if (!strcmp(machine, "power-queue")) {
      wait_s(12); CHECK(!dispatch_semaphore_wait(queue_released, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))); term(th);
    } else if (!strcmp(machine, "peer-no-thread")) {
      wait_s(12); CHECK(!peer_up && peer_wake[0] == -1 && peer_wake[1] == -1); term(th);
    } else if (!strcmp(machine, "proc-nomem")) {
      wait_s(12); CHECK(!procs && !procs_old); term(th);
    } else if (!strcmp(machine, "soak")) soak_daemon(th, rounds);
    else if (!strncmp(machine, "migrate-", 8)) {
      wait_s(12); migration_fixture(atoi(machine + 8), 0);
      term(th); migration_fixture(atoi(machine + 8), 0);
    }
    else if (!strncmp(machine, "sleep-dark", 10)) test_dark_sleep(th, sim_machine == SIM_M4);
    else if (!strcmp(machine, "sleep-fallback") || !strcmp(machine, "sleep-silent")) test_sleep_fallback(th);
    else if (!strcmp(machine, "wake-start") || !strcmp(machine, "wake-unsure")) test_wake_start(th, !strcmp(machine, "wake-unsure"));
    else if (!strcmp(machine, "energy-crash")) test_energy_crash(th);
    else if (!strcmp(machine, "energy-crash-call")) test_energy_crash_call(th);
    else if (!strcmp(machine, "day") || !strcmp(machine, "day-faults")) test_day(th, machine[3] != 0);
    else if (!strncmp(machine, "errcap", 6)) test_errcap(th, machine[6] ? machine + 7 : "");
    else if (!strcmp(machine, "logcap") || !strcmp(machine, "logcap-fail")) test_logcap(th, !strcmp(machine, "logcap-fail"));
    else if (!strcmp(machine, "pm-stall")) test_pm_stall(th);
    else if (!strcmp(machine, "pm-timeout")) test_pm_timeout(th);
    else if (!strncmp(machine, "mode-", 5)) test_mode(th, machine + 5);
    else if (!strcmp(machine, "pm-stop")) test_pm_stop(th);
    else if (!strcmp(machine, "quiet")) test_quiet();
    else if (!strcmp(machine, "quiet2")) test_quiet2(th);
    else if (!strcmp(machine, "descent")) test_descent(th);
    else if (!strcmp(machine, "first-step")) test_first_step(th);
    else if (!strcmp(machine, "awake-wait")) test_awake_wait(th);
    else if (!strcmp(machine, "ring")) test_ring(th);
    else if (!strcmp(machine, "ringkill")) test_ringkill();
    else if (!strcmp(machine, "ringkill2")) test_ringkill2(th);
    else if (!strcmp(machine, "energy")) test_energy();
    else if (!strcmp(machine, "energy2")) test_energy2(th);
    else if (!strcmp(machine, "release")) test_release(th);
    else if (!strcmp(machine, "release2")) test_release2(th);
    else if (!strcmp(machine, "choice")) test_choice(th);
    else if (!strcmp(machine, "choice2")) test_choice2(th);
    else if (!strcmp(machine, "lowpower")) test_lowpower(th);
    else if (!strcmp(machine, "lowpower2")) test_lowpower2(th);
    else if (!strcmp(machine, "lowpower-flip")) test_lowpower_flip(th);
    else if (!strcmp(machine, "m6")) test_research(th, machine, 2, 30, "Te0c");
    else if (!strcmp(machine, "m6mini")) test_research(th, machine, 1, 30, "Te0c");
    else if (!strcmp(machine, "neofan")) test_research(th, machine, 1, 9, "Tp0D");
    else if (!strcmp(machine, "neo")) test_neo(th);
    else if (!strcmp(machine, "fans10")) test_fans10(th);
    else if (!strcmp(machine, "peer")) test_peer(th);
    else if (!strcmp(machine, "term")) test_term(th);
    else if (!strcmp(machine, "term2")) test_term2(th);
    else if (!strcmp(machine, "term3")) test_term3(th);
    else if (!strcmp(machine, "term-owned") || !strcmp(machine, "term-owned-restart")) test_term_owned(th, !strcmp(machine, "term-owned-restart"));
    else if (!strcmp(machine, "stuck")) test_stuck(th);
    else if (!strcmp(machine, "ftst")) test_ftst(th);
    else if (!strcmp(machine, "stuck2")) test_stuck2(th);
    else if (!strcmp(machine, "restart")) test_restart(th);
    else if (!strcmp(machine, "m5x")) test_m5x(th);
    else if (!strcmp(machine, "lid")) test_lid(th);
    else if (!strncmp(machine, "lid-guard-", 10)) test_lid_guard(th, machine + 10);
    else if (!strncmp(machine, "lid-dock", 8)) test_lid_dock(th, machine + (machine[8] ? 9 : 8));
    else if (!strncmp(machine, "lid-", 4)) test_lid_phase4(th, machine + 4);
#ifdef DEV_PROBES
    else if (!strcmp(machine, "dev")) test_dev(th);
#endif
    else if (!strcmp(machine, "stop10")) test_stop10(th);
    else if (!strcmp(machine, "lowtg")) test_lowtg(th);
    else if (!strcmp(machine, "sensors")) test_sensors(th);
    else if (!strcmp(machine, "stall") || !strcmp(machine, "stall-m4")) test_stall(th, !strcmp(machine, "stall-m4"));
    else if (!strcmp(machine, "levels")) test_levels(th);
    else if (!strcmp(machine, "levels-bad")) test_levels_bad(th);
    else if (!strcmp(machine, "m4-limits")) test_m4_limits(th);
    else if (!strcmp(machine, "m1-limits")) test_m1_limits(th);
    else if (sim_machine == SIM_M4) test_m4(th);
    else if (sim_machine == SIM_M1) test_m1(th);
    else if (sim_no_fans) test_air(th);
    else if (sim_no_mode) test_nomode(th);
    else if (sim_refuse) test_refuse(th);
    else { printf("unknown machine: %s\n", machine); return 1; }
    printf("%s: %d checks, %d failed\n", machine, checks, failures);
    return failures != 0;
  }

  if (!second) test_migration();
  if (second) {  // second start: settings and event numbering resume from where they were
    unsigned before = (unsigned)atoi(argv[1]);
    wait_s(12);
    CHECK(has("\"profile_ac\":\"aggressive\"") && has("\"profile\":\"aggressive\"") && has("\"keep_awake\":{\"enabled\":false"));
    char want[64]; snprintf(want, sizeof want, "\"event\":{\"seq\":%u,\"type\":\"manual_off\"", before);
    CHECK(has(want));
    CHECK(!strcmp(ask("manual 10 0"), "ok\n"));
    wait_s(3);
    snprintf(want, sizeof want, "\"event\":{\"seq\":%u,\"type\":\"manual_on\"", before + 1);
    CHECK(has(want) && md(0) == 1 && fabsf(tg(0) - 1657.7f) < 1);
    stop = 1; pthread_join(th, NULL);
    CHECK(md(0) == 0 && md(1) == 0);
    printf("second start: %d checks, %d failed\n", checks, failures);
    return failures != 0;
  }

  // 0. "procs" before the second sampling: empty list, updated and interval at 0 (probe A of the review)
  wait_s(1.5);
  CHECK(!strcmp(ask("procs"), "{\"updated\":0.0,\"interval\":0.0,\"total_watts\":0.00,\"processes\":[]}\n"));
  // 1. start at 50 °C: fans to Apple, version 2 state, socket 0666, history files of the right size
  wait_s(11);
  CHECK(has("{\"version\":2,") && has("\"state\":\"running\"") && has("\"profile\":\"moderate\"") && has("\"power_source\":\"ac\""));
  CHECK(has("\"level\":0,\"curve_level\":0,\"target_rpm\":0") && has("\"event\":{\"seq\":0,\"type\":\"\",\"time\":0.0}"));
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  CHECK(md(0) == 0 && md(1) == 0 && sim_smc_writes == 0 && sim_assertions == 0);
  CHECK(stat(RUN_DIR "/fancurve.sock", &sb) == 0 && S_ISSOCK(sb.st_mode) && (sb.st_mode & 0777) == 0666);
  CHECK(stat(DB_DIR "/temps-5s.ring", &sb) == 0 && sb.st_size == 32 + 17280 * 48);  // 24 hours at 5 s (it was 1 hour, 720)
  CHECK(stat(DB_DIR "/temps-1m.ring", &sb) == 0 && sb.st_size == 32 + 10080 * 48);
  CHECK(stat(DB_DIR "/events.ring", &sb) == 0 && sb.st_size == 32 + 4096 * 16);
  CHECK(stat(DB_DIR "/procs-1m.ring", &sb) == 0 && sb.st_size == 32 + 10080 * 400);

  // 2. at 80 °C the average rises: 3200 rpm with "moderate", and on the charger the Mac is kept awake
  sim_temp = 80; wait_s(65);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 3200 && tg(1) == 3200 && sim_assertions == 1);
  CHECK(has("\"keep_awake\":{\"enabled\":true,\"active\":true}") && has("\"target_rpm\":3200"));

  // 2b. on battery with nothing chosen: the default profile is moderate, the curve stays (probe B of the review).
  // The Mac used to be kept awake on the charger only (sim_assertions == 0 here); now on battery too while the charge
  // is above 20 % (80 here). The battery levels are in the "descent" scenario
  sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && has("\"profile\":\"moderate\"") && tg(0) == 3200 && sim_assertions == 1);
  CHECK(has("\"keep_awake_blocked\":null"));
  sim_battery = 0; wait_s(7);
  CHECK(sim_assertions == 1 && has("\"event\":{\"seq\":0,"));  // same profile on both sources: no event

  // 3. aggressive profile: applied at once (immediate cycle), saved, "profile" event
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(2);
  CHECK(tg(0) == 4300 && tg(1) == 4300 && has("\"profile\":\"aggressive\"") && has("\"type\":\"profile\""));
  CHECK(has("\"thresholds\":[62,68,74,80,86]") && has("\"hold_far\":60") && has("\"step_slow\":30"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "profile_ac=aggressive\nprofile_battery=moderate\nkeep_awake=1\n"));
  CHECK(stat(SETTINGS_DIR "/settings", &sb) == 0 && (sb.st_mode & 0777) == 0644);

  // 4. manual at 50 % of each fan's travel
  CHECK(!strcmp(ask("manual 50 0"), "ok\n"));
  wait_s(2);
  CHECK(fabsf(tg(0) - 3488.5f) < 1 && fabsf(tg(1) - 3538.5f) < 1 && md(0) == 1);
  CHECK(has("\"manual\":{\"active\":true,\"percent\":50,\"until\":null}") && has("\"target_rpm\":3488,\"reason\":\"manual\"") && has("\"type\":\"manual_on\""));

  // 5. a client that is not Fan Monitor: can only ask for the processes. (5 Dec: it was "not an administrator"; the
  // user no longer decides, the program's signature does: scenario "peer". Another user's Fan Monitor is accepted.)
  set_unsigned(1);
  CHECK(!strcmp(ask("auto"), "error permission denied\n") && !strcmp(ask("profile ac apple"), "error permission denied\n"));
  CHECK(!strcmp(ask("keep-awake off"), "error permission denied\n") && !strcmp(ask("manual 0 0"), "error permission denied\n"));
  const char *pj = ask("procs");
  CHECK(!strncmp(pj, "{\"updated\":", 11) && strstr(pj, "\"processes\":[") && pj[strlen(pj) - 1] == '\n' && strchr(pj, '\n') == pj + strlen(pj) - 1);
  CHECK(strstr(pj, "\"processes\":[{\"pid\":") && strstr(pj, "\",\"hint\":\"\",\"watts\":"));  // without root it sees only the user's own
  int listed[SIM_PROCS] = {0};
  CHECK(sim_listallpids(listed, sizeof listed) == 1 && listed[0] == SIM_PID + SIM_PROCS - 1);
  CHECK(strstr(pj, "\"name\":\"sim-background\"") && !strstr(pj, "},{"));
  printf("procs: %.300s...\n", pj);
  sim_peer = 0; CHECK(!strcmp(ask("keep-awake on"), "ok\n"));  // root can
  sim_peer = 4294967294u; set_unsigned(0);
  CHECK(!strcmp(ask("keep-awake on"), "ok\n"));  // and so can Fan Monitor run by a user who is not an administrator
  sim_peer = getuid();
  wait_s(2);
  CHECK(has("\"manual\":{\"active\":true,\"percent\":50") && fabsf(tg(0) - 3488.5f) < 1);

  // 6. wrong requests: error reply and nothing changes; the cycle never stops
  char big[400]; memset(big, 'a', sizeof big); big[299] = '\n';
  CHECK(!strcmp(ask("bogus"), "error unknown command\n") && !strcmp(ask("manual 101 0"), "error bad value\n"));
  CHECK(!strcmp(ask("profile ac turbo"), "error unknown profile\n") && !strcmp(ask(""), "error malformed\n"));
  CHECK(!strcmp(ask_raw("auto\nauto\n", 10, 0), "error malformed\n"));
  CHECK(!strncmp(ask_raw(big, 300, 0), "error too long\n", 15) || !reply[0]);  // with unread bytes the close can eat the reply
  CHECK(!strcmp(ask_raw("aut", 3, 1), "error malformed\n"));   // closed halfway through the line
  int slow = open_client("auto", 4), mute = open_client("", 0);  // a line never finished, and one never started: 2 s
  wait_s(1.9);
  CHECK(!strcmp(answer(slow), "") && !strcmp(answer(mute), ""));
  wait_s(0.2);
  CHECK(!strcmp(answer(slow), "error timeout\n") && !strcmp(answer(mute), "error timeout\n"));
  close(slow); close(mute);
  { // ten mute connections together (the slots are 8): all expire, the two queued ones 2 s later; meanwhile the cycle runs
    int fds[10]; char up0[64], up1[64];
    snprintf(up0, sizeof up0, "%.40s", strstr(st(), "\"updated\""));
    for (int i = 0; i < 10; i++) CHECK((fds[i] = open_client("", 0)) >= 0);
    wait_s(2.1);
    for (int i = 0; i < 10; i++) CHECK(!strcmp(answer(fds[i]), i < 8 ? "error timeout\n" : ""));
    wait_s(6);
    snprintf(up1, sizeof up1, "%.40s", strstr(st(), "\"updated\""));
    CHECK(strcmp(up0, up1));
    for (int i = 0; i < 10; i++) { if (i >= 8) CHECK(!strcmp(answer(fds[i]), "error timeout\n")); close(fds[i]); }
  }
  CHECK(!strcmp(ask("procs x"), "error malformed\n") && has("\"manual\":{\"active\":true,\"percent\":50"));

  // 7. silent sensors in manual: maximum at the third failed reading, then manual again. 47 s: past the 30 s
  // the history keeps recording the silent-sensor records (D07 of the final review, checked at point 18)
  sim_fail = 1; wait_s(47);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"sensors\"") && has("\"manual\":{\"active\":true"));
  sim_fail = 0; wait_s(7);
  CHECK(fabsf(tg(0) - 3488.5f) < 1 && has("\"reason\":\"manual\""));

  // 8. 106 °C twice: manual ends for good, fans at maximum, event to notify
  sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"manual\":{\"active\":false") && has("\"reason\":\"emergency\""));
  CHECK(has("\"type\":\"manual_off_max_cooling\"") && has("\"level\":6"));
  CHECK(!strcmp(ask("manual 10 0"), "error max-cooling\n") && has("\"manual\":{\"active\":false"));
  // 8b. charger unplugged in full emergency: the maximum stays (probe B2 of the review)
  sim_battery = 1; wait_s(7);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"emergency\"") && has("\"power_source\":\"battery\""));
  sim_battery = 0; wait_s(7);
  CHECK(tg(0) == 5777 && has("\"reason\":\"emergency\""));
  // 9. under 100: the emergency ends and the curve stays (here still at maximum, but because of the average)
  sim_temp = 90; wait_s(7);
  CHECK(has("\"reason\":\"curve\"") && has("\"type\":\"max_cooling_off\"") && has("\"manual\":{\"active\":false") && tg(0) == 5777);

  // 10. timed manual: 20 % for 10 s, then the profile comes back
  CHECK(!strcmp(ask("manual 20 10"), "ok\n"));
  wait_s(3);
  CHECK(fabsf(tg(0) - 2115.4f) < 1 && has("\"percent\":20,\"until\":18") && !has("\"percent\":20,\"until\":null"));
  wait_s(10);
  CHECK(tg(0) == 5777 && has("\"manual\":{\"active\":false") && has("\"type\":\"manual_off\""));

  // 11. sleep and wake with manual on: fans to Apple before sleep, manual resumed after; in DarkWake
  // the Mac is not kept awake, from full wake it is
  CHECK(!strcmp(ask("manual 30 0"), "ok\n"));
  wait_s(2);
  CHECK(fabsf(tg(0) - 2573.1f) < 1 && sim_assertions == 1);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && sim_assertions == 0 && has("\"state\":\"asleep\"") && has("\"type\":\"sleep\""));
  wait_s(8);
  CHECK(md(0) == 0 && has("\"state\":\"asleep\""));  // while "asleep" the cycle does not touch the fans
  CHECK(!strcmp(ask("procs x"), "error malformed\n"));  // the socket answers all the same
  sim_slept += 600; sim_caps = kIOPMSystemCapabilityCPU | kIOPMSystemCapabilityNetwork;  // what a DarkWake powers
  wait_s(12);
  CHECK(logged("woke after 600 s of sleep: Power Nap rules until the full wake (System Capabilities 9, graphics off)") == 1);
  sim_caps = 15;
  // DarkWake (no full-wake notification): manual is suspended and the curve drives (probe C of the review)
  CHECK(has("\"state\":\"running\"") && has("\"type\":\"wake\"") && md(0) == 1 && tg(0) == 5777 && tg(1) == 5777);
  CHECK(has("\"dark\":true") && has("\"manual\":{\"active\":true,\"percent\":30") && has("\"reason\":\"curve\""));
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":true,\"active\":false}"));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  // Keeping the Mac awake came back with the full wake; now once the average has been hot for 30 s in a row, and it
  // has been for 14 (7 of them in the DarkWake, where the 30 s count but nothing is taken).
  CHECK(sim_assertions == 0 && has("\"dark\":false") && fabsf(tg(0) - 2573.1f) < 1 && has("\"reason\":\"manual\""));
  wait_s(20);
  CHECK(sim_assertions == 1 && has("\"active\":true}") && fabsf(tg(0) - 2573.1f) < 1 && has("\"reason\":\"manual\""));
  CHECK(logged("start: System Capabilities 15, graphics on: full wake rules") == 1 && logged("full wake (control had already resumed): System Capabilities 15, graphics on at the notification") == 1);
  // the same with a cold chip and manual at 100 %: in DarkWake the fans stay with Apple
  sim_temp = 50; CHECK(!strcmp(ask("manual 100 0"), "ok\n"));
  wait_s(100);
  CHECK(tg(0) == 5777 && has("\"reason\":\"manual\""));
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3600; wait_s(12);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"dark\":true") && has("\"manual\":{\"active\":true,\"percent\":100"));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(tg(0) == 5777 && tg(1) == 5777 && has("\"reason\":\"manual\""));
  sim_temp = 90; wait_s(60);
  // timed manual expired during sleep: at wake it does not resume
  CHECK(!strcmp(ask("manual 40 100"), "ok\n"));
  wait_s(2);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 600; wait_s(12);
  CHECK(has("\"manual\":{\"active\":false") && has("\"state\":\"running\"") && tg(0) == 5777);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(27);  // it was 7: the Mac is kept awake again once the average has been hot for 30 s in a row

  // 12. "keep awake" setting. Turned back on with a chip hot all along, it is taken at once: the 30 s have passed
  CHECK(sim_assertions == 1 && !strcmp(ask("keep-awake off"), "ok\n"));
  wait_s(2);
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":false,\"active\":false}"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "keep_awake=0\n"));
  CHECK(!strcmp(ask("keep-awake on"), "ok\n"));
  wait_s(2);
  CHECK(sim_assertions == 1);

  // Hang a read while the chip warms up. Socket time, sensor readings and the fan target use the simulator clock.
  sim_temp = 50; wait_s(220);
  sim_temp = 106; wait_s(5.1);  // first hot reading; the second must drive both fans to maximum
  fclose(fopen(RUN_DIR "/pm_hang", "w"));
  CHECK(!strcmp(ask("energy-mode ac 1"), "ok pending\n"));
  wait_s(1.1);
  int probe = open_client("procs\n", 6);
  wait_s(0.1);
  CHECK(strstr(answer(probe), "\"total_watts\"") != NULL);
  close(probe);
  CHECK(has("\"energy_mode_pending\":{\"ac\":1,") && has("\"reason\":\"emergency\"") && tg(0) == 5777);
  wait_s(5.2);
  CHECK(has("\"error\":\"pmset timed out\"") && has("\"energy_mode\":{\"ac\":-1,\"battery\":-1,"));
  CHECK(!strstr(read_file(RUN_DIR "/pm_log"), "powermode"));
  unlink(RUN_DIR "/pm_hang");
  sim_temp = 90; wait_s(65);
  // Refused or missing mode, durable save before a call, and retry after an unwritable disk.
  CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('2', '0') && keys_are("-1", "-1", "2", "-1"));
  size_t sets = pm_sets();
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n") && !strcmp(ask("profile battery apple"), "ok\n"));
  wait_s(4);
  CHECK(pm_sets() == sets && pm_is('2', '0') && md(0) == 1);
  fclose(fopen(RUN_DIR "/pm_noline", "w")); wait_s(65);
  CHECK(!strcmp(ask("energy-mode ac 1"), "error no powermode\n"));
  CHECK(pm_sets() == sets && has("\"energy_mode\":{\"ac\":-1,\"battery\":-1,"));
  unlink(RUN_DIR "/pm_noline"); wait_s(65);
  chmod(SETTINGS_DIR, 0500);
  CHECK(!strcmp(ask("profile ac apple"), "error cannot save settings\n"));
  CHECK(!strcmp(ask("keep-awake off"), "error cannot save settings\n"));
  CHECK(!strcmp(ask("energy-mode ac 1"), "error cannot save settings\n"));
  CHECK(!strcmp(ask("quiet 150"), "ok\n")); wait_s(4);
  CHECK(has("\"error\":\"cannot save settings\"") && pm_sets() == sets);
  CHECK(has("\"profile_ac\":\"moderate\"") && has("\"keep_awake\":{\"enabled\":true"));
  chmod(SETTINGS_DIR, 0755); wait_s(65);
  CHECK(pm_is('0', '0') && keys_are("2", "-1", "2", "-1"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log") + sets, "-c powermode 0 saved:saved_powermode_ac=2 "));
  CHECK(!strcmp(ask("quiet off"), "ok\n")); wait_s(4);
  CHECK(pm_is('2', '0') && keys_are("-1", "-1", "2", "-1"));
  CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n")); wait_s(4);
  CHECK(pm_is('0', '0') && sim_assertions == 1);

  // 15. on battery: the battery profile (apple), fans to Apple. The Mac was no longer kept awake there
  // (sim_assertions == 0); now it still is, with the battery at 80 %.
  // (The fans used to be Apple's within the cycle: "curve":null and md(0) == 0 after wait_s(7). A profile change
  // now comes down one level at a time, also when it is the power source that changes it and the new profile is
  // Apple: on moderate's speeds with the chip still at 90 °C, 20 s each at 4800, 4000, 3200 and 2500, and only
  // then Apple.)
  sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && has("\"profile\":\"apple\"") && md(0) == 1 && tg(0) == 4800 && tg(1) == 4800 && sim_assertions == 1);
  CHECK(has("\"reason\":\"curve\",\"down_in\":") && has("\"down_to_rpm\":4000,\"down_hold\":20,") && has("\"curve\":{\"thresholds\":[68,75,82,88,94]"));
  CHECK(has("\"descent\":{\"reason\":\"no_process\",\"process\":null}") && logged("profile apple: coming down one level at a time") == 1);
  wait_s(23); CHECK(tg(0) == 4000 && tg(1) == 4000);
  wait_s(20); CHECK(tg(0) == 3200);
  wait_s(20); CHECK(md(0) == 1 && tg(0) == 2500 && tg(1) == 2500 && has("\"reason\":\"curve\"") && has("\"down_to_rpm\":0,\"down_hold\":20,"));
  wait_s(20);
  CHECK(has("\"profile\":\"apple\"") && has("\"reason\":\"apple\"") && has("\"curve\":null") && md(0) == 0 && md(1) == 0 && sim_assertions == 1);
  // manual with an Apple profile and chip at 106: it ends, maximum until it drops below 100, then Apple again
  CHECK(!strcmp(ask("manual 0 0"), "ok\n"));
  wait_s(2);
  CHECK(md(0) == 1 && tg(0) == 1200 && tg(1) == 1300);
  sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5777 && has("\"type\":\"manual_off_max_cooling\"") && has("\"reason\":\"emergency\""));
  sim_temp = 99; wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"apple\",\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,\"curve\":null"));
  // Apple profile in DarkWake with a hot chip: the moderate curve runs, with its safeguards (probe B of the review)
  sim_temp = 90;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3600; wait_s(12);
  CHECK(md(0) == 1 && tg(0) == 4800 && tg(1) == 4800 && has("\"reason\":\"curve\"") && has("\"profile\":\"apple\""));
  CHECK(has("\"dark\":true") && has("\"curve\":{\"thresholds\":[68,75,82,88,94]"));
  sim_fail = 1; wait_s(17);
  CHECK(tg(0) == 5777 && has("\"reason\":\"sensors\""));
  sim_fail = 0; sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5777 && has("\"reason\":\"emergency\""));
  sim_temp = 90; wait_s(7);
  CHECK(has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"apple\"") && has("\"dark\":false") && has("\"curve\":null"));
  // one-second sleep and wake without notification: it is a DarkWake all the same (B02 of the final review)
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 1; wait_s(12);
  CHECK(has("\"dark\":true") && has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false") && has("\"reason\":\"apple\"") && md(0) == 0);
  // On battery a sleep blocker cannot justify the new 10 s shortcut. Keep testing the 60 s fallback.
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  wait_s(67);
  CHECK(has("\"dark\":true") && has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false") && has("\"reason\":\"apple\"") && md(0) == 0);
  sim_battery = 0; sim_temp = 97; wait_s(40);
  CHECK(has("\"power_source\":\"ac\"") && has("\"profile\":\"moderate\"") && tg(0) == 5777 && sim_assertions == 1);

  // 16. load over, drop to 50 °C. It used to be: maximum for 1 minute, then straight to Apple. Now nobody is named
  // (no process is busy here), so: maximum for the same minute, then one level every 30 s, the lowest speed for
  // 90 s, then Apple
  sim_temp = 50; wait_s(30);
  CHECK(tg(0) == 5777 && has("\"down_hold\":60,") && has("\"down_to_rpm\":4800,") && !has("\"down_in\":null"));
  CHECK(has("\"descent\":{\"reason\":\"no_process\",\"process\":null}"));
  wait_s(45); CHECK(tg(0) == 4800 && tg(1) == 4800 && has("\"down_hold\":30,"));
  wait_s(30); CHECK(tg(0) == 4000);
  wait_s(30); CHECK(tg(0) == 3200);
  wait_s(30); CHECK(tg(0) == 2500 && tg(1) == 2500 && has("\"down_to_rpm\":0,\"down_hold\":90,"));
  wait_s(65); CHECK(md(0) == 1 && tg(0) == 2500);
  wait_s(25);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"level\":0") && has("\"descent\":null"));

  // 16b. the 5 s history cannot be written (disk full for a moment): a one-minute gap, then it resumes by itself (C01
  // of Claude's final review). The descriptor becomes read-only, so pwrite fails as with a full disk.
  pthread_mutex_lock(&smc_lock);
  uint32_t before5 = ring_5s.count; int ro = open("/dev/null", O_RDONLY); dup2(ro, ring_5s.fd); close(ro);
  pthread_mutex_unlock(&smc_lock);
  wait_s(20);
  pthread_mutex_lock(&smc_lock); int down = ring_5s.fd < 0 && ring_5s.count == before5; pthread_mutex_unlock(&smc_lock);
  CHECK(down);  // from there no records
  wait_s(60);
  pthread_mutex_lock(&smc_lock); int back = ring_5s.fd >= 0 && ring_5s.retry == 0 && ring_5s.count > before5 + 2; pthread_mutex_unlock(&smc_lock);
  CHECK(back);

  // 17. profile and setting for the second start; then stop: fans to Apple, state "stopped", socket removed
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n") && !strcmp(ask("keep-awake off"), "ok\n") && !strcmp(ask("manual 60 0"), "ok\n"));
  wait_s(3);
  CHECK(md(0) == 1 && !strcmp(ask("auto"), "ok\n"));
  wait_s(3);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"state\":\"stopped\"") && stat(RUN_DIR "/fancurve.sock", &sb) != 0);

  // 18. history files
  uint32_t next, count; uint8_t *b;
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 17280, &next, &count))) {
    CHECK(count > 50 && count < 400 && next == count);
    double prev = 0, mute_from = 0, mute = 0; int flags = 0, gaps = 0, maxlevel = 0;
    for (uint32_t i = 0; i < count; i++) {
      const uint8_t *r = b + 32 + i * 48; double t; float f[6];
      memcpy(&t, r, 8); memcpy(f, r + 8, 24);
      CHECK(t > prev && f[1] <= f[2] && r[33] < 5);
      if (prev && t - prev > 300) gaps++;
      flags |= r[34]; if (r[32] > maxlevel) maxlevel = r[32];
      if (r[34] & 8) { if (!mute_from) mute_from = t; if (t - mute_from > mute) mute = t - mute_from; } else mute_from = 0;
      prev = t;
    }
    CHECK(mute >= 40);  // the 47 s of silent sensors of point 7 are all there, not only the first 30
    CHECK(flags == 31 && gaps == 4 && maxlevel == 6);  // manual, emergency, awake, silent sensors and (new, bit 4) DarkWake seen; two sleeps as gaps
    float f[6]; memcpy(f, b + 32 + 8, 24);
    CHECK(f[0] == 50 && f[1] == 50 && f[2] == 50 && f[3] == 0 && f[5] == 0);
    printf("temps-5s: %u records\n", count);
  }
  if ((b = load_ring("temps-1m.ring", "FT1M", 48, 10080, &next, &count))) { CHECK(count >= 5 && count < 30); printf("temps-1m: %u records\n", count); }
  unsigned last_seq = 0;
  if ((b = load_ring("events.ring", "FTEV", 16, 4096, &next, &count))) {
    char seen[400] = ""; 
    for (uint32_t i = 0; i < count; i++) {
      const uint8_t *r = b + 32 + i * 16; double t; memcpy(&t, r, 8);
      CHECK(u32(r + 8) == i + 1 && t > 1.8e9 && r[12] <= EV_QUIET_OFF);
      snprintf(seen + strlen(seen), sizeof seen - strlen(seen), "%d", r[12]);
      if (i == 1) CHECK(r[12] == 1 && r[14] == 50);   // manual_on with the percentage
      if (i == 0) CHECK(r[12] == 0 && r[14] == 4);    // profile with aggressive's index
    }
    last_seq = count;
    printf("events: %s\n", seen);
    // profile, manual 50, (emergency on, manual ended by the emergency), emergency off, timed manual and expiry, sleep and wake...
    // ...and at the end the one-second sleep and the one that is not seen (B02), before the profiles of point 16
    CHECK(!strncmp(seen, "0143005121671671672", 19) && strstr(seen, "1435674567670012"));
  }
  if ((b = load_ring("procs-1m.ring", "FTP1", 400, 10080, &next, &count))) {
    CHECK(count >= 5);
    float tw; memcpy(&tw, b + 32 + 12, 4);
    printf("procs-1m: %u records, first: total %.3f W, top \"%s\"\n", count, tw, (char *)b + 32 + 16);
  }
  printf("%d checks, %d failed; last event %u\n", checks, failures, last_seq);
  FILE *f = fopen(RUN_DIR "/last_seq", "w"); fprintf(f, "%u\n", last_seq); fclose(f);
  return failures != 0;
}
