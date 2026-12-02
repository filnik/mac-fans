// smc.h: lettura e scrittura dell'SMC (il chip che comanda ventole e sensori) sui Mac Apple Silicon.
// Usato da fans.c e fancurve.c. Leggere non richiede privilegi, scrivere sì (sudo).
#ifndef SMC_H
#define SMC_H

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

static io_connect_t smc_conn;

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
  return (r != KERN_SUCCESS || out->result) ? -1 : 0;
}

static inline int smc_info(uint32_t key, SMCKeyInfo *ki) {
  SMCKeyData in = {0}, out = {0};
  in.key = key; in.data8 = SMC_INFO;
  if (smc_call(&in, &out)) return -1;
  *ki = out.keyInfo;
  return 0;
}

static inline int smc_read(uint32_t key, uint8_t buf[32], SMCKeyInfo *ki) {
  if (smc_info(key, ki) || ki->dataSize > 32) return -1;
  SMCKeyData in = {0}, out = {0};
  in.key = key; in.keyInfo.dataSize = ki->dataSize; in.data8 = SMC_READ;
  if (smc_call(&in, &out)) return -1;
  memcpy(buf, out.bytes, 32);
  return 0;
}

// Scrive solo se la chiave esiste con il tipo e la dimensione attesi.
static inline int smc_write(const char *name, const char *type, const void *v, uint32_t n) {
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
  memcpy(out, b, 4);  // i float dell'SMC sono nell'ordine dei byte della macchina
  return 0;
}
static inline int smc_float(const char *name, float *out) { return smc_float_key(smc_key(name), out); }

static inline int smc_u8(const char *name, int *out) {
  uint8_t b[32]; SMCKeyInfo ki;
  if (smc_read(smc_key(name), b, &ki) || ki.dataSize != 1) return -1;
  *out = b[0];
  return 0;
}

// Numero di chiavi dell'SMC (#KEY, intero a 32 bit big-endian); -1 se non leggibile.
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

// Sensori del chip: core CPU (Tp), GPU (Tg), memoria e fabric del SoC (Tm, Tf), punti caldi (TPD, TCM, TVD, TVV).
// Restano fuori le chiavi TVM*, TVm*, TVS* e simili: non sono sensori, a riposo stanno ferme su valori tondi (40, 61 °C).
// Usata da fancurve e dall'app Fan Monitor, così contano gli stessi sensori.
static inline int is_chip_sensor(const char *k) {
  static const char *prefixes[] = {"Tp", "Tg", "Tm", "Tf", "TPD", "TCM", "TVD", "TVV"};
  for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
    if (!strncmp(k, prefixes[i], strlen(prefixes[i]))) return 1;
  return 0;
}

// --- Ventole -------------------------------------------------------------------------------

enum { FAN_MAX_COUNT = 4 };

// Numero di ventole (FNum), al massimo FAN_MAX_COUNT; 0 se non ce ne sono, -1 se non leggibile.
static inline int fan_count(void) {
  int n;
  if (smc_u8("FNum", &n)) return -1;
  return n > FAN_MAX_COUNT ? FAN_MAX_COUNT : n;
}

// what: "Ac" giri attuali, "Tg" target, "Mn" minimo, "Mx" massimo.
static inline int fan_value(int f, const char *what, float *out) {
  char k[5]; snprintf(k, sizeof k, "F%d%s", f, what);
  return smc_float(k, out);
}

// 0 automatico, 1 manuale, -1 non leggibile.
static inline int fan_mode(int f) {
  char k[5]; snprintf(k, sizeof k, "F%dmd", f);
  int m;
  return smc_u8(k, &m) ? -1 : m;
}

// Rimette la ventola in automatico e aspetta fino a mezzo secondo che l'SMC lo confermi. Se la scrittura
// fallisce ma la ventola risulta già in automatico, va bene lo stesso.
static inline int fan_auto(int f) {
  char k[5]; snprintf(k, sizeof k, "F%dmd", f);
  uint8_t zero = 0;
  int failed = smc_write(k, "ui8 ", &zero, 1);
  for (int i = 0;; i++) {
    if (fan_mode(f) == 0) return 0;
    if (failed || i == 5) return -1;
    usleep(100000);
  }
}

// Limiti di ogni ventola, gli ultimi letti bene: se una lettura fallisce si usano questi, così un errore di
// passaggio non cambia cosa si comanda alla ventola.
static float fan_limits[FAN_MAX_COUNT][2];

// Porta rpm dentro i limiti della ventola. -1 se i limiti non sono mai stati letti bene, o se rpm non è un numero:
// in quel caso la ventola non va messa in manuale. (Controlli in positivo: un NaN li fallisce.)
static inline int fan_clamp(int f, float rpm, float *out) {
  float mn, mx;
  if (f < 0 || f >= FAN_MAX_COUNT || isnan(rpm)) return -1;
  if (!fan_value(f, "Mn", &mn) && !fan_value(f, "Mx", &mx) && mn > 0 && mx > mn && isfinite(mx)) {
    fan_limits[f][0] = mn; fan_limits[f][1] = mx;
  } else if (fan_limits[f][1] > 0) {
    mn = fan_limits[f][0]; mx = fan_limits[f][1];
  } else return -1;
  *out = rpm < mn ? mn : rpm > mx ? mx : rpm;
  return 0;
}

// Ridà la ventola ad Apple, con qualche tentativo. Se l'SMC non lo accetta, prova almeno a metterne il
// target al massimo: meglio rumorosa che ferma in manuale bassa con il chip caldo. 0 se è in automatico.
static inline int fan_release(int f) {
  for (int i = 0; i < 3; i++) {
    if (!fan_auto(f)) return 0;
    if (i < 2) usleep(200000);
  }
  float mx; char tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  if (fan_clamp(f, 1e9f, &mx) == 0) smc_write(tg, "flt ", &mx, 4);
  return -1;
}

// Ventola in manuale a rpm (limitato tra minimo e massimo). Se qualcosa non va la ridà ad Apple,
// così non resta mai in manuale con un target sbagliato. 0 ok, -1 errore.
static inline int fan_manual(int f, float rpm) {
  float g;
  if (fan_clamp(f, rpm, &g)) { fan_release(f); return -1; }
  char md[5], tg[5]; snprintf(md, sizeof md, "F%dmd", f); snprintf(tg, sizeof tg, "F%dTg", f);
  smc_write(tg, "flt ", &g, 4);  // prima il target: se l'SMC lo accetta già in automatico, il manuale non parte da 0
  uint8_t one = 1;
  if (!smc_write(md, "ui8 ", &one, 1) && !smc_write(tg, "flt ", &g, 4))
    for (int i = 0;; i++) {  // rilettura: l'SMC può confermare con qualche decimo di ritardo (fino a 0,5 s)
      float back;
      if (fan_mode(f) == 1 && !fan_value(f, "Tg", &back) && fabsf(back - g) <= 50) return 0;
      if (i == 5) break;
      usleep(100000);
    }
  fan_release(f);
  return -1;
}

#endif
