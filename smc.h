// smc.h: lettura e scrittura dell'SMC (il chip che comanda ventole e sensori) sui Mac Apple Silicon. Non sui Mac Intel:
// lì i giri sono in un altro formato (fpe2) e le chiavi di modalità e sensori sono altre.
// Usato da fans.c e fancurve.c. Leggere non richiede privilegi, scrivere sì (sudo).
#ifndef SMC_H
#define SMC_H

#if !defined(__arm64__) && !defined(__aarch64__)
#error "mac-fans funziona solo sui Mac Apple Silicon (arm64): sui Mac Intel chiavi e formati dell'SMC sono altri"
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
static uint8_t smc_result;  // esito dell'ultima chiamata: 0 ok, SMC_NOT_FOUND se la chiave non esiste, 0xFF se non è partita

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

// Sensori del chip: core CPU (Tp, e Te per i core E da M1 a M4), GPU (Tg), memoria e fabric del SoC (Tm, Tf), punti
// caldi (TPD, TCM, TVD, TVV). Restano fuori le chiavi TVM*, TVm*, TVS* e simili: non sono sensori, a riposo stanno
// ferme su valori tondi (40, 61 °C). Fuori anche Tf<cifra>5 e Tf<cifra>6 (M2 Pro/Max, M3, M4, M5 Max): sono il minimo
// e il massimo toccati dall'avvio, fermi anche a 96 °C con il chip freddo.
// Usata da fancurve e dall'app Fan Monitor, così contano gli stessi sensori.
static inline int is_chip_sensor(const char *k) {
  static const char *prefixes[] = {"Tp", "Te", "Tg", "Tm", "Tf", "TPD", "TCM", "TVD", "TVV"};
  if (k[0] == 'T' && k[1] == 'f' && k[2] >= '0' && k[2] <= '9' && (k[3] == '5' || k[3] == '6')) return 0;
  for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
    if (!strncmp(k, prefixes[i], strlen(prefixes[i]))) return 1;
  return 0;
}

// --- Ventole -------------------------------------------------------------------------------

enum { FAN_MAX_COUNT = 4 };

// Numero di ventole (FNum), al massimo FAN_MAX_COUNT; -1 se non leggibile. 0 se non ce ne sono: sui Mac senza ventole
// (MacBook Air) la chiave FNum non esiste proprio.
static inline int fan_count(void) {
  int n;
  if (smc_u8("FNum", &n)) return smc_result == SMC_NOT_FOUND ? 0 : -1;
  return n > FAN_MAX_COUNT ? FAN_MAX_COUNT : n;
}

// what: "Ac" giri attuali, "Tg" target, "Mn" minimo, "Mx" massimo.
static inline int fan_value(int f, const char *what, float *out) {
  char k[5]; snprintf(k, sizeof k, "F%d%s", f, what);
  return smc_float(k, out);
}

// La chiave della modalità cambia nome con il Mac: "F0md" (M5, Mac Studio M4) o "F0Md" (da M1 a M4). Si prova sulla
// ventola 0 e si tiene la lettera ('m' o 'M'); 0 finché nessuna delle due risponde.
static char fan_md_letter;
static inline int fan_md_key(int f, char k[5]) {
  int m;
  if (!fan_md_letter) fan_md_letter = !smc_u8("F0md", &m) ? 'm' : !smc_u8("F0Md", &m) ? 'M' : 0;
  if (!fan_md_letter) return -1;
  snprintf(k, 5, "F%d%cd", f, fan_md_letter);
  return 0;
}

// Il valore della chiave: 0 automatico, 1 manuale, 3 automatico tenuto da macOS (portatili M3 e M4); -1 non leggibile.
static inline int fan_mode_raw(int f) {
  char k[5]; int m;
  return fan_md_key(f, k) || smc_u8(k, &m) ? -1 : m;
}

// 0 automatico (la comanda Apple: valori 0 e 3), 1 manuale, -1 non leggibile o valore sconosciuto.
static inline int fan_mode(int f) {
  int m = fan_mode_raw(f);
  return m == 3 ? 0 : m == 0 || m == 1 ? m : -1;
}

// Ftst, sui portatili M3 e M4: a 1 macOS (thermalmonitord) lascia le ventole e il manuale si può scrivere; a 0 se le
// riprende in pochi secondi. Vale per tutte le ventole insieme: con Ftst a 1 nessuna va lasciata in automatico, perché
// lì non è provato che qualcuno la comandi. -1 se la chiave non c'è (M1, M2, M5, i fissi) o non si legge.
static inline int fan_ftst(void) { int v; return smc_u8("Ftst", &v) ? -1 : v; }
static inline int fan_ftst_set(int on) { uint8_t v = (uint8_t)on; return smc_write("Ftst", "ui8 ", &v, 1); }

// Rimette la ventola in automatico e aspetta fino a mezzo secondo che l'SMC lo confermi. Se la scrittura
// fallisce ma la ventola risulta già in automatico, va bene lo stesso.
static inline int fan_auto(int f) {
  char k[5], tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  uint8_t zero = 0; float none = 0;
  int failed = fan_md_key(f, k);
  // Da M1 a M4 su una ventola già di Apple non si scrive niente (in modalità 3 la tiene macOS). Su M5 sì, come sempre:
  // lì scrivere 0 azzera anche un target nostro rimasto dal tentativo di prenderla.
  if (!failed && fan_md_letter == 'M' && fan_mode(f) == 0) return 0;
  if (!failed) failed = smc_write(k, "ui8 ", &zero, 1);
  // Da M1 a M4 il target non si azzera da solo: se restasse il nostro, sembrerebbe che Apple la faccia girare così.
  if (!failed && fan_md_letter == 'M') smc_write(tg, "flt ", &none, 4);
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
// Senza la chiave della modalità non si scrive niente: la ventola non l'abbiamo mai potuta prendere.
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

// Toglie Ftst, se è a 1: macOS si riprende le ventole. Va fatto subito dopo averle rimesse tutte in automatico. 0 se
// ora non è a 1; se resta a 1 le ventole non vanno lasciate in automatico (fancurve: release_all).
static inline int fan_ftst_clear(void) {
  for (int i = 0; i < 3 && fan_ftst() == 1; i++) {
    if (i) usleep(100000);
    fan_ftst_set(0);
  }
  return fan_ftst() == 1 ? -1 : 0;
}

// Scrive manuale e target g (già dentro i limiti) e rilegge. 0 ok, -2 se l'SMC non accetta il manuale, -1 se la
// rilettura non conferma. Non ridà la ventola: lo decide chi chiama.
static inline int fan_manual_try(int f, float g) {
  char md[5], tg[5]; snprintf(tg, sizeof tg, "F%dTg", f);
  if (fan_md_key(f, md)) return -1;
  // Prima il target: su M5 l'SMC lo accetta già in automatico e il manuale non parte da 0. Da M1 a M4 no: in automatico
  // quel target lo scrive Apple, e il nostro rimasto lì sembrerebbe suo.
  if (fan_md_letter == 'm') smc_write(tg, "flt ", &g, 4);
  uint8_t one = 1;
  if (smc_write(md, "ui8 ", &one, 1)) return -2;
  smc_write(tg, "flt ", &g, 4);  // l'esito non conta (su M4 a volte dà errore e il valore passa): decide la rilettura
  for (int i = 0;; i++) {  // l'SMC può confermare con qualche decimo di ritardo (fino a 0,5 s)
    float back;
    if (fan_mode(f) == 1 && !fan_value(f, "Tg", &back) && fabsf(back - g) <= 50) return 0;
    if (i == 5) return -1;
    usleep(100000);
  }
}

// Ventola in manuale a rpm (limitato tra minimo e massimo). Se qualcosa non va la ridà ad Apple, così non resta mai
// in manuale con un target sbagliato. 0 ok, -1 errore, -2 se l'SMC non accetta il manuale e la ventola è rimasta ad
// Apple: sui portatili M3 e M4 macOS la tiene finché Ftst è a 0.
static inline int fan_manual(int f, float rpm) {
  float g;
  char md[5];
  if (fan_clamp(f, rpm, &g) || fan_md_key(f, md)) { fan_release(f); return -1; }
  int r = fan_manual_try(f, g);
  if (r == -2) return fan_release(f) ? -1 : -2;
  if (r) fan_release(f);
  return r;
}

// Come fan_manual, ma con Ftst a 1: lì la ventola non si ridà, perché in automatico non la comanderebbe nessuno. Se
// rpm non passa resta in manuale con il massimo scritto (nel dubbio, più rumorosa). -2: la tiene ancora macOS.
static inline int fan_manual_unlocked(int f, float rpm) {
  float g, mx;
  if (fan_clamp(f, rpm, &g) || fan_clamp(f, 1e9f, &mx)) return -1;
  int r = fan_manual_try(f, g);
  if (r == -1 && g != mx) fan_manual_try(f, mx);
  return r;
}

#endif
