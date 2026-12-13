// smc.h: reads and writes the SMC (the chip that drives fans and sensors) on Apple Silicon Macs. Not on Intel Macs:
// there rpm are in another format (fpe2) and the mode and sensor keys are different.
// Used by fans.c and fancurve.c. Reading needs no privileges, writing does (sudo).
#ifndef SMC_H
#define SMC_H

#if !defined(__arm64__) && !defined(__aarch64__)
#error "mac-fans works only on Apple Silicon Macs (arm64): on Intel Macs the SMC keys and formats are different"
#endif

#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } SMCVers;
typedef struct { uint16_t version, length; uint32_t cpuPLimit, gpuPLimit, memPLimit; } SMCPLimit;
typedef struct { uint32_t dataSize; uint32_t dataType; uint8_t dataAttributes; } SMCKeyInfo;
typedef struct {
  uint32_t key; SMCVers vers; SMCPLimit pLimitData; SMCKeyInfo keyInfo;
  uint8_t result, status, data8; uint32_t data32; uint8_t bytes[32];
} SMCKeyData;

enum { SMC_READ = 5, SMC_WRITE = 6, SMC_KEY_AT = 8, SMC_INFO = 9 };
enum { SMC_NOT_FOUND = 0x84 };

static io_connect_t smc_conn;
static uint8_t smc_result;  // result of the last call: 0 ok, SMC_NOT_FOUND if the key does not exist, 0xFF if it did not go out

static inline int smc_open(void) {
  io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
  if (!s) return -1;
  kern_return_t r = IOServiceOpen(s, mach_task_self(), 0, &smc_conn);
  IOObjectRelease(s);
  return r == KERN_SUCCESS ? 0 : -1;
}

static inline uint32_t smc_key(const char *s) { return ((uint32_t)s[0] << 24) | ((uint32_t)s[1] << 16) | ((uint32_t)s[2] << 8) | (uint32_t)s[3]; }
static inline void smc_name(uint32_t k, char out[5]) { out[0] = k >> 24; out[1] = k >> 16; out[2] = k >> 8; out[3] = k; out[4] = 0; }

static inline int smc_call(SMCKeyData *in, SMCKeyData *out) {
  size_t sz = sizeof(SMCKeyData);
  kern_return_t r = IOConnectCallStructMethod(smc_conn, 2, in, sizeof(SMCKeyData), out, &sz);
  smc_result = r != KERN_SUCCESS ? 0xFF : out->result;
  return smc_result ? -1 : 0;
}

static inline int smc_info(uint32_t key, SMCKeyInfo *ki) {
  SMCKeyData in = {0}, out = {0};
  in.key = key; in.data8 = SMC_INFO;
  if (smc_call(&in, &out)) return -1;
  *ki = out.keyInfo;
  return 0;
}

// A key's type and size do not change while the Mac is on: after the first good read they are remembered, so a read
// is one call to the SMC instead of two (the chip sensors are read every cycle). A read that fails forgets them, and
// the next one asks again. Only reads use this: smc_write asks every time. Like the rest of this file, one thread at a time.
enum { SMC_CACHE = 1024, SMC_CACHE_PROBES = 8 };
typedef struct { uint32_t key; SMCKeyInfo info; uint8_t known; } SMCCached;
static SMCCached smc_cache[SMC_CACHE];
// The key's slot, taking a free one nearby if it has none yet; NULL when there is no room: that key is never remembered.
static inline SMCCached *smc_cached(uint32_t key) {
  uint32_t h = (key * 2654435761u) >> 22;
  for (uint32_t i = 0; i < SMC_CACHE_PROBES; i++) {
    SMCCached *c = &smc_cache[(h + i) % SMC_CACHE];
    if (c->key == key) return c;
    if (!c->key) { c->key = key; c->known = 0; return c; }
  }
  return NULL;
}

static inline int smc_read(uint32_t key, uint8_t buf[32], SMCKeyInfo *ki) {
  SMCCached *c = smc_cached(key);
  if (c && c->known) *ki = c->info;
  else if (smc_info(key, ki) || ki->dataSize > 32) return -1;
  SMCKeyData in = {0}, out = {0};
  in.key = key; in.keyInfo.dataSize = ki->dataSize; in.data8 = SMC_READ;
  if (smc_call(&in, &out)) { if (c) c->known = 0; return -1; }
  if (c && ki->dataSize > 0 && ki->dataType) { c->info = *ki; c->known = 1; }
  memcpy(buf, out.bytes, 32);
  return 0;
}

// Writes only if the key exists with the expected type and size. The dev build (-DDEV_PROBES) never writes the SMC.
static inline int smc_write(const char *name, const char *type, const void *v, uint32_t n) {
#ifdef DEV_PROBES
  (void)name; (void)type; (void)v; (void)n;
  return -1;
#endif
  SMCKeyInfo ki;
  if (smc_info(smc_key(name), &ki) || ki.dataSize != n || ki.dataType != smc_key(type)) return -1;
  SMCKeyData in = {0}, out = {0};
  in.key = smc_key(name); in.keyInfo.dataSize = n; in.data8 = SMC_WRITE;
  memcpy(in.bytes, v, n);
  return smc_call(&in, &out);
}

static inline int smc_float_key(uint32_t key, float *out) {
  uint8_t b[32]; SMCKeyInfo ki;
  if (smc_read(key, b, &ki) || ki.dataType != smc_key("flt ") || ki.dataSize != 4) return -1;
  memcpy(out, b, 4);  // the SMC's floats are in the machine's byte order
  return 0;
}
static inline int smc_float(const char *name, float *out) { return smc_float_key(smc_key(name), out); }

static inline int smc_u8(const char *name, int *out) {
  uint8_t b[32]; SMCKeyInfo ki;
  if (smc_read(smc_key(name), b, &ki) || ki.dataSize != 1) return -1;
  *out = b[0];
  return 0;
}

// Battery temperature in °C: the hottest plausible one of TB0T, TB1T, TB2T (MacBooks, one per cell or pack, flt; how
// many varies by model) and B0AT (some models). B0AT counts only as flt: its 2-byte form (deci-kelvin?) is absent until
// owner test R1 says what it holds. Desktops (mini, Studio, iMac) have none of them. A reading is plausible above 0 and
// below 90 °C. BATT_OK fills out (and key, the one read); BATT_NONE: no key exists; BATT_ODD: a key exists but none
// gives a plausible float (wrong type or size, NaN, out of range, a read that fails).
enum { BATT_ODD = -1, BATT_NONE = 0, BATT_OK = 1 };
static inline int battery_temp(float *out, char key[5]) {
  static const char *const keys[] = {"TB0T", "TB1T", "TB2T", "B0AT"};
  int seen = 0, ok = 0;
  for (int i = 0; i < 4; i++) {
    float v;
    if (smc_float(keys[i], &v)) { seen |= smc_result != SMC_NOT_FOUND; continue; }
    seen = 1;
    if (!isfinite(v) || v <= 0 || v >= 90 || (ok && v <= *out)) continue;
    *out = v; ok = 1;
    if (key) memcpy(key, keys[i], 5);
  }
  return ok ? BATT_OK : seen ? BATT_ODD : BATT_NONE;
}

// The lid from the SMC, MSLD (1 byte: 1 closed, 0 open), seen on M1 to M5 MacBooks; desktops do not have it. LID_SMC_NONE:
// no such key; LID_SMC_ODD: present with another size or a value other than 0 and 1. fancurve trusts the root domain's
// AppleClamshellState first: this is its fallback and its cross-check.
enum { LID_SMC_ODD = -2, LID_SMC_NONE = -1 };
static inline int lid_msld(void) {
  uint8_t b[32]; SMCKeyInfo ki;
  if (smc_read(smc_key("MSLD"), b, &ki)) return smc_result == SMC_NOT_FOUND ? LID_SMC_NONE : LID_SMC_ODD;
  return ki.dataSize == 1 && b[0] <= 1 ? b[0] : LID_SMC_ODD;
}

// Number of SMC keys (#KEY, 32-bit big-endian integer); -1 if not readable.
static inline int smc_key_count(void) {
  uint8_t b[32]; SMCKeyInfo ki;
  if (smc_read(smc_key("#KEY"), b, &ki) || ki.dataSize != 4) return -1;
  return (int)(((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3]);
}

static inline int smc_key_at(uint32_t i, uint32_t *key) {
  SMCKeyData in = {0}, out = {0};
  in.data8 = SMC_KEY_AT; in.data32 = i;
  if (smc_call(&in, &out)) return -1;
  *key = out.key;
  return 0;
}

// Chip sensors: CPU cores (Tp, and Te for the E cores from M1 to M4, of the M6 and of the A18 Pro), GPU (Tg), memory
// and SoC fabric (Tm, Tf), hot spots (TPD, TCM, TVD, TVV). The keys TVM*, TVm*, TVS* and the like are left out: they
// are not sensors, at idle they sit still on round values (40, 61 °C). Also left out are Tf<digit>5 and Tf<digit>6
// (M2 Pro/Max, M3, M4, M5 Max): they are the minimum and maximum reached since boot, stuck even at 96 °C with a cold chip.
// M6 and A18 Pro (MacBook Neo), by research (the keys Stats lists for them): all Tp, Te and Tg, so they are in.
// Tm0P, which Stats calls "Mainboard" (an Intel-era name), stays in: the reading is the highest sensor, so one more
// can only make the fans louder, never quieter, and a board is cooler than the cores; on the M5 Pro the key does not
// exist (its 40 Tm keys are the memory on the chip package, all within 2 °C of each other).
// Used by fancurve and the Fan Monitor app, so the same sensors count.
static inline int is_chip_sensor(const char *k) {
  static const char *prefixes[] = {"Tp", "Te", "Tg", "Tm", "Tf", "TPD", "TCM", "TVD", "TVV"};
  if (k[0] == 'T' && k[1] == 'f' && k[2] >= '0' && k[2] <= '9' && (k[3] == '5' || k[3] == '6')) return 0;
  for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
    if (!strncmp(k, prefixes[i], strlen(prefixes[i]))) return 1;
  return 0;
}

// --- Fans ----------------------------------------------------------------------------------

enum { FAN_MAX_COUNT = 10 };  // one digit in the key names (F0Ac … F9Ac)

// Number of fans (FNum), at most FAN_MAX_COUNT; -1 if not readable. 0 if there are none: on Macs without fans
// (MacBook Air) the FNum key does not exist at all.
static inline int fan_count(void) {
  int n;
  if (smc_u8("FNum", &n)) return smc_result == SMC_NOT_FOUND ? 0 : -1;
  return n > FAN_MAX_COUNT ? FAN_MAX_COUNT : n;
}

// what: "Ac" current rpm, "Tg" target, "Mn" minimum, "Mx" maximum.
static inline int fan_value(int f, const char *what, float *out) {
  char k[5]; snprintf(k, sizeof k, "F%d%s", f, what);
  return smc_float(k, out);
}

// The mode key's name changes with the Mac: "F0md" (M5, Mac Studio M4; by research M6 and later) or "F0Md" (M1 to
// M4). It is tried on fan 0 and the letter ('m' or 'M') is kept; 0 until neither answers. No chip name is looked at:
// a new Mac is driven by what its SMC has (mode key, Ftst, FNum), so it needs no entry here.
static char fan_md_letter;
static inline int fan_md_key(int f, char k[5]) {
  int m;
  if (!fan_md_letter) fan_md_letter = !smc_u8("F0md", &m) ? 'm' : !smc_u8("F0Md", &m) ? 'M' : 0;
  if (!fan_md_letter) return -1;
  snprintf(k, 5, "F%d%cd", f, fan_md_letter);
  return 0;
}

// The key's value: 0 automatic, 1 manual, 3 automatic held by macOS (M3 and M4 laptops); -1 not readable.
static inline int fan_mode_raw(int f) {
  char k[5]; int m;
  return fan_md_key(f, k) || smc_u8(k, &m) ? -1 : m;
}

// 0 automatic (Apple drives it: values 0 and 3), 1 manual, -1 not readable or unknown value.
static inline int fan_mode(int f) {
  int m = fan_mode_raw(f);
  return m == 3 ? 0 : m == 0 || m == 1 ? m : -1;
}

// Ftst, on M3 and M4 laptops: at 1 macOS (thermalmonitord) lets go of the fans and manual can be written; at 0 it
// takes them back within a few seconds. It applies to all fans together: with Ftst at 1 none must be left on
// automatic, because there it is not proven that anyone drives it.
// FTST_ABSENT: this Mac has no such key (M1, M2, M5, desktops).
// FTST_UNREADABLE: the read failed: that is never proof that Ftst is 0. A key seen once is never absent again.
enum { FTST_ABSENT = -1, FTST_UNREADABLE = -2 };
static int fan_ftst_known;
static inline int fan_ftst(void) {
  uint8_t bytes[32]; SMCKeyInfo info;
  if (!smc_read(smc_key("Ftst"), bytes, &info)) {
    fan_ftst_known = 1;
    return info.dataSize == 1 && info.dataType == smc_key("ui8 ") ? bytes[0] : FTST_UNREADABLE;
  }
  if (!smc_result) fan_ftst_known = 1;  // the key exists but its size exceeded the read buffer
  return smc_result == SMC_NOT_FOUND && !fan_ftst_known ? FTST_ABSENT : FTST_UNREADABLE;
}
static inline int fan_ftst_set(int on) {
  uint8_t v = (uint8_t)on;
  int r = smc_write("Ftst", "ui8 ", &v, 1);
  if (!r) fan_ftst_known = 1;
  return r;
}

// Puts the fan back on automatic and waits up to half a second for the SMC to confirm. If the write
// fails but the fan already reads as automatic, that is fine too.
static inline int fan_auto(int f) {
  char k[5], tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  uint8_t zero = 0; float none = 0;
  int failed = fan_md_key(f, k);
  // From M1 to M4 nothing is written on a fan already Apple's (in mode 3 macOS holds it). On M5 it is, as always:
  // there writing 0 also clears a target of ours left over from the attempt to take it.
  if (!failed && fan_md_letter == 'M' && fan_mode(f) == 0) return 0;
  if (!failed) failed = smc_write(k, "ui8 ", &zero, 1);
  // From M1 to M4 the target does not clear by itself: if ours stayed, it would look like Apple spins it that way.
  if (!failed && fan_md_letter == 'M') smc_write(tg, "flt ", &none, 4);
  for (int i = 0;; i++) {
    if (fan_mode(f) == 0) return 0;
    if (failed || i == 5) return -1;
    usleep(100000);
  }
}

// Limits of each fan, the last ones read correctly: if a read fails these are used, so a passing error
// does not change what the fan is told.
static float fan_limits[FAN_MAX_COUNT][2];

// The maximums a fan can have (Apple's: 4296 to 7826 rpm). Outside them the reading is broken.
#define FAN_MAX_LOW 1000.0f
#define FAN_MAX_HIGH 20000.0f

// Limits a fan can have: a minimum above 0, a maximum above it and inside FAN_MAX_LOW..FAN_MAX_HIGH. (Positive
// checks: a NaN fails them, an infinity fails the upper bound.) Since 9 Dec 2026: any finite maximum above the minimum
// used to be taken, so a broken F1Mx of 65535 became the "last good" limit, and max cooling wrote 65535.
static inline int fan_limits_plausible(float mn, float mx) {
  return mn > 0 && mx > mn && mx >= FAN_MAX_LOW && mx <= FAN_MAX_HIGH;
}

// Reads fan f's limits into *mn and *mx (NaN where a read fails) and keeps them in fan_limits when they are plausible.
// 0 kept, -1 a read failed, -2 read but not plausible; in both of these fan_limits keeps the last good ones.
static inline int fan_limits_read(int f, float *mn, float *mx) {
  *mn = *mx = NAN;
  if (f < 0 || f >= FAN_MAX_COUNT || fan_value(f, "Mn", mn) || fan_value(f, "Mx", mx)) return -1;
  if (!fan_limits_plausible(*mn, *mx)) return -2;
  fan_limits[f][0] = *mn; fan_limits[f][1] = *mx;
  return 0;
}

// Brings rpm inside the fan's limits: the ones just read, or the last good ones. -1 if no plausible limits were ever
// read, or if rpm is not a number: in that case the fan must not be put in manual. Max cooling and failed sensors
// included: such a fan stays with Apple, the one exception to them (PROTOCOL.md), and with Ftst all the fans do
// (fancurve.c, limits_missing), since there a fan left on automatic would be driven by nobody.
static inline int fan_clamp(int f, float rpm, float *out) {
  float mn, mx;
  if (f < 0 || f >= FAN_MAX_COUNT || isnan(rpm)) return -1;
  fan_limits_read(f, &mn, &mx);
  if (!(fan_limits[f][1] > 0)) return -1;
  mn = fan_limits[f][0]; mx = fan_limits[f][1];
  *out = rpm < mn ? mn : rpm > mx ? mx : rpm;
  return 0;
}

// Gives the fan back to Apple, with a few attempts. If the SMC does not accept it, it at least tries to set its
// target to maximum: better loud than stuck in low manual with a hot chip. 0 if it is on automatic.
// Without the mode key nothing is written: we could never have taken the fan.
static inline int fan_release(int f) {
  char md[5];
  if (fan_md_key(f, md)) return -1;
  for (int i = 0; i < 3; i++) {
    if (!fan_auto(f)) return 0;
    if (i < 2) usleep(200000);
  }
  float mx; char tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  if (fan_clamp(f, 1e9f, &mx) == 0) smc_write(tg, "flt ", &mx, 4);
  return -1;
}

// Clears Ftst: macOS takes the fans back. Do it right after putting them all on automatic. 0 only when a read says
// Ftst is 0, or the Mac has no such key; -1 when it still reads 1, or cannot be read, after three writes: then the
// fans must not be left on automatic (fancurve: give_back).
static inline int fan_ftst_clear(void) {
  for (int i = 0;; i++) {
    int v = fan_ftst();
    if (v == 0 || v == FTST_ABSENT) return 0;
    if (i == 3) return -1;
    if (i) usleep(100000);
    fan_ftst_set(0);
  }
}

// Writes manual and target g (already inside the limits) and re-reads. 0 ok, -2 if the SMC does not accept manual, -1 if
// the re-read does not confirm. It does not give the fan back: the caller decides.
static inline int fan_manual_try(int f, float g) {
  char md[5], tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  if (fan_md_key(f, md)) return -1;
  // Target first: on M5 the SMC already accepts it on automatic and manual does not start from 0. Not on M1 to M4: on automatic
  // Apple writes that target, and ours left there would look like Apple's.
  if (fan_md_letter == 'm') smc_write(tg, "flt ", &g, 4);
  uint8_t one = 1;
  if (smc_write(md, "ui8 ", &one, 1)) return -2;
  smc_write(tg, "flt ", &g, 4);  // the outcome does not count (on M4 it sometimes errors and the value goes through): the re-read decides
  for (int i = 0;; i++) {  // the SMC may confirm a few tenths late (up to 0.5 s)
    float back;
    if (fan_mode(f) == 1 && !fan_value(f, "Tg", &back) && fabsf(back - g) <= 50) return 0;
    if (i == 5) return -1;
    usleep(100000);
  }
}

// Fan in manual at rpm (clamped between minimum and maximum). If anything goes wrong it gives it back to Apple, so it never
// stays in manual with a wrong target. 0 ok, -1 error, -2 if the SMC does not accept manual and the fan stayed with
// Apple: on M3 and M4 laptops macOS holds it while Ftst is 0.
static inline int fan_manual(int f, float rpm) {
  float g;
  char md[5];
  if (fan_clamp(f, rpm, &g) || fan_md_key(f, md)) { fan_release(f); return -1; }
  int r = fan_manual_try(f, g);
  if (r == -2) return fan_release(f) ? -1 : -2;
  if (r) fan_release(f);
  return r;
}

// Like fan_manual, but with Ftst at 1: there the fan is not given back, because on automatic nobody would drive it. If
// rpm does not go through it stays in manual with the maximum written (when in doubt, louder). -2: macOS still holds it.
static inline int fan_manual_unlocked(int f, float rpm) {
  float g, mx;
  if (fan_clamp(f, rpm, &g) || fan_clamp(f, 1e9f, &mx)) return -1;
  int r = fan_manual_try(f, g);
  // Exact on purpose: g is mx itself when rpm reached the maximum; any other target, however close, is retried at mx.
  if (r == -1 && islessgreater(g, mx)) fan_manual_try(f, mx);
  return r;
}

#endif
