// Simulatore: fancurve.c intero con SMC, orologi, alimentazione, asserzioni e pmset finti. Si lancia con sim/run.sh.
// Due modi di far passare il tempo:
// - virtuale (sim_virtual = 1, le prove qui sotto): l'orologio avanza solo quando le prove lo dicono (wait_s) e il
//   demone lo consuma nelle sue attese, quindi ogni giro cade sempre nello stesso istante, qualunque sia il carico
//   della macchina;
// - reale, 20 volte più veloce (sim_virtual = 0): per chi include solo la parte sopra "--- prove ---" e parla con il
//   demone da fuori (app/scripts/integration.sh).
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <membership.h>
#include <poll.h>
#include <pthread.h>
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
static volatile int sim_fail, sim_battery, sim_assertions, sim_smc_writes;
// Gli altri Mac (sim/run.sh li prova uno per volta): quale SMC finto, e i suoi guasti.
enum { SIM_M5, SIM_M4, SIM_M1 };
static volatile int sim_machine;   // SIM_M5: il Mac di sviluppo
static volatile int sim_no_fans;   // le chiavi delle ventole non esistono (MacBook Air)
static volatile int sim_no_mode;   // manca la chiave della modalità
static volatile int sim_refuse;    // M4: macOS non cede le ventole nemmeno con Ftst a 1; M5: il manuale è rifiutato
static volatile int sim_tg_drop;   // M4: la ventola 1 non prende il target
static volatile int sim_stray;     // scritture che su quel Mac non vanno fatte: un target mentre la ventola è di Apple
static volatile double sim_ftst_at;  // M4: da quando Ftst è a 1
static volatile int sim_ftst_stuck;  // M4: Ftst non torna a 0
static volatile int sim_dead;        // i primi sim_dead sensori danno 0
// M4: il tempo più lungo passato con Ftst a 1 e una ventola in automatico (modalità 0), dove non la comanda nessuno.
static double sim_unmanaged_since = -1, sim_unmanaged_max;
static volatile uid_t sim_peer;
static volatile double sim_slept;
static volatile int sim_virtual;
static pthread_mutex_t vt_lock = PTHREAD_MUTEX_INITIALIZER;
static double vt_now = 1000, vt_limit = 1000;  // ora virtuale, e fin dove il demone può farla avanzare
static volatile unsigned long vt_parks;         // quante volte il demone si è trovato fermo al limite senza niente da fare
static int sim_poll(struct pollfd *p, nfds_t n, int ms);
static int sim_usleep(useconds_t us);
static int sim_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at,
                     char *const argv[], char *const envp[]);

// Un sensore (chiave T) dà sim_temp + value, oppure value fisso (fixed).
typedef struct { char name[5], type[5]; int size; uint8_t b[4]; int fixed; float value; } Key;
static Key keys_m5[] = {
  {"#KEY", "ui32", 4, {0, 0, 0, 0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1md", "ui8 ", 1, {0}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Tg0f", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}},
  {"TVMX", "flt ", 4, {0}}, {"TaLP", "flt ", 4, {0}},
};
// Portatile M4 Pro: modalità in F0Md, a 3 finché le ventole le tiene macOS, sblocco con Ftst. Il core E (Te05) è il più
// caldo; un banco di core è spento (0, -4, 3,4 °C: un terzo dei sensori) e Tf06 è il massimo dall'avvio, fermo a 96 °C.
static Key keys_m4[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {2}}, {"Ftst", "ui8 ", 1, {0}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0Md", "ui8 ", 1, {3}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1Md", "ui8 ", 1, {3}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Te05", "flt ", 4, {0}, 0, 3}, {"Tg0G", "flt ", 4, {0}},
  {"TCMz", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"Tf04", "flt ", 4, {0}}, {"Tm0p", "flt ", 4, {0}},
  {"Tp1i", "flt ", 4, {0}, 1, -4}, {"Tp1j", "flt ", 4, {0}, 1, 3.4f}, {"Tp1k", "flt ", 4, {0}, 1, 0}, {"Tg0H", "flt ", 4, {0}, 1, 0},
  {"Tf06", "flt ", 4, {0}, 1, 96}, {"Tf05", "flt ", 4, {0}, 1, 20}, {"TVMX", "flt ", 4, {0}, 1, 40}, {"TaLP", "flt ", 4, {0}},
};
// MacBook Pro 13" M1: una ventola, modalità in F0Md, niente Ftst; sensori a quadruple (a, b, x, z), due chiavi Tg
// ferme a 0, e chiavi Th/Ts più calde che fancurve non legge.
static Key keys_m1[] = {
  {"#KEY", "ui32", 4, {0}}, {"FNum", "ui8 ", 1, {1}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0Md", "ui8 ", 1, {0}},
  {"Tp2a", "flt ", 4, {0}, 0, -9}, {"Tp2b", "flt ", 4, {0}}, {"Tp2x", "flt ", 4, {0}, 0, -15}, {"Tp2z", "flt ", 4, {0}},
  {"Te3z", "flt ", 4, {0}, 0, 1}, {"TCMz", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}, 0, -12}, {"TVD0", "flt ", 4, {0}, 0, -12},
  {"Tg1b", "flt ", 4, {0}, 1, 0}, {"Tg4b", "flt ", 4, {0}, 1, 0}, {"Th1z", "flt ", 4, {0}, 0, 9}, {"Ts1z", "flt ", 4, {0}, 0, 9},
  {"TaLP", "flt ", 4, {0}},
};
static Key *keys = keys_m5;
static int NKEYS = sizeof keys_m5 / sizeof *keys_m5;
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

#define IOConnectCallStructMethod(conn, sel, in, insz, out, outsz) sim_smc(in, out)
#define IOServiceGetMatchingService(a, b) 1
#define IOServiceMatching(x) NULL
#define IOServiceOpen(s, t, ty, c) (*(c) = 1, KERN_SUCCESS)
#define IOObjectRelease(x) (void)0
#define IOServiceClose(x) (void)0
#define geteuid() 0
#define getpeereid sim_getpeereid
#define IOPSGetProvidingPowerSourceType(x) (sim_battery ? CFSTR("Battery Power") : CFSTR("AC Power"))
#define IOPMAssertionCreateWithName(a, b, c, d) (sim_assertions++, *(d) = 7, kIOReturnSuccess)
#define IOPMAssertionRelease(id) (void)(sim_assertions--)
#define IORegisterForSystemPower(a, b, c, d) 0
#define IOAllowPowerChange(a, b) (void)0
#define clock_gettime sim_clock_gettime
#define poll sim_poll
#define usleep sim_usleep
#define sleep(x) sim_usleep((x) * 1000000)
#define posix_spawn sim_spawn
#define main fancurve_main
#include "fancurve.c"
#undef main
#undef clock_gettime
#undef poll
#undef usleep
#undef sleep
#undef posix_spawn
#undef geteuid
#undef getpeereid

static int sim_clock_gettime(clockid_t c, struct timespec *ts) {
  static struct timespec t0;
  struct timespec r;
  clock_gettime(CLOCK_MONOTONIC, &r);
  if (!t0.tv_sec) t0 = r;
  double t = ((r.tv_sec - t0.tv_sec) + (r.tv_nsec - t0.tv_nsec) / 1e9) * SPEED + 1000;
  if (sim_virtual) { pthread_mutex_lock(&vt_lock); t = vt_now; pthread_mutex_unlock(&vt_lock); }
  if (c == CLOCK_MONOTONIC) t += sim_slept;
  if (c == CLOCK_REALTIME) t += 1.8e9 + sim_slept;
  ts->tv_sec = (time_t)t; ts->tv_nsec = (long)((t - (double)ts->tv_sec) * 1e9);
  return 0;
}

// Le attese del demone. Con il tempo virtuale non dormono: consumano ora virtuale fino al limite dato dalle prove;
// arrivato al limite il demone resta a servire il socket a colpi di 1 ms veri, con l'ora ferma.
static int sim_poll(struct pollfd *p, nfds_t n, int ms) {
  if (!sim_virtual) return poll(p, n, (ms + SPEED - 1) / SPEED);
  int r = poll(p, n, 0);
  if (r) return r;
  pthread_mutex_lock(&vt_lock);
  if (vt_now + ms / 1000.0 <= vt_limit) { vt_now += ms / 1000.0; pthread_mutex_unlock(&vt_lock); return poll(p, n, 0); }
  if (vt_now < vt_limit) vt_now = vt_limit;
  vt_parks++;
  pthread_mutex_unlock(&vt_lock);
  return poll(p, n, 1);
}
static int sim_usleep(useconds_t us) {
  if (!sim_virtual) return usleep(us / SPEED);
  pthread_mutex_lock(&vt_lock); vt_now += us / 1e6; pthread_mutex_unlock(&vt_lock);
  return 0;
}
// Il pmset finto è un processo vero e ci mette tempo vero: con l'ora virtuale si aspetta qui che finisca (senza
// raccoglierlo), così per il demone è istantaneo. Se deve bloccarsi (pm_hang) non si aspetta: lo ucciderà il demone.
static int sim_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa, const posix_spawnattr_t *at,
                     char *const argv[], char *const envp[]) {
  int rc = posix_spawn(pid, path, fa, at, argv, envp);
  if (rc || !sim_virtual || access(RUN_DIR "/pm_hang", F_OK) == 0) return rc;
  for (int i = 0; i < 20000; i++) {
    siginfo_t si; memset(&si, 0, sizeof si);
    if (waitid(P_PID, (id_t)*pid, &si, WEXITED | WNOHANG | WNOWAIT) || si.si_pid) break;
    usleep(500);
  }
  return 0;
}

// macOS (thermalmonitord) si riprende le ventole del portatile M4: modalità 3, ferme, Ftst a 0.
static void macos_takes(void) {
  key_named("F0Md")->b[0] = 3; key_named("F1Md")->b[0] = 3; key_named("Ftst")->b[0] = 0;
  setf("F0Tg", 0); setf("F1Tg", 0);
}
static void sim_watch(void) {
  if (sim_machine != SIM_M4) return;
  pthread_mutex_lock(&vt_lock); double now = vt_now; pthread_mutex_unlock(&vt_lock);
  if (!key_named("Ftst")->b[0] || (key_named("F0Md")->b[0] && key_named("F1Md")->b[0])) sim_unmanaged_since = -1;
  else if (sim_unmanaged_since < 0) sim_unmanaged_since = now;
  else if (now - sim_unmanaged_since > sim_unmanaged_max) sim_unmanaged_max = now - sim_unmanaged_since;
}
static int sim_smc(const void *vin, void *vout) {
  const SMCKeyData *in = vin; SMCKeyData *out = vout;
  memset(out, 0, sizeof *out);
  sim_watch();
  if (in->data8 == SMC_KEY_AT) {
    if (in->data32 >= (uint32_t)NKEYS) { out->result = 0x84; return 0; }
    out->key = k32(keys[in->data32].name);
    return 0;
  }
  Key *k = NULL;
  for (int i = 0; i < NKEYS; i++) if (k32(keys[i].name) == in->key) k = &keys[i];
  int fan = k && k->name[0] == 'F', mode_key = fan && (k->name[2] | 32) == 'm' && k->name[3] == 'd';
  if (!k || (fan && sim_no_fans) || (mode_key && sim_no_mode)) { out->result = 0x84; return 0; }
  if (in->data8 == SMC_INFO) { out->keyInfo.dataSize = (uint32_t)k->size; out->keyInfo.dataType = k32(k->type); return 0; }
  // M4: con Ftst a 1 da 4 secondi macOS lascia le ventole, e la modalità passa da 3 a 0.
  if (sim_machine == SIM_M4 && mode_key && k->b[0] == 3 && key_named("Ftst")->b[0] && !sim_refuse) {
    pthread_mutex_lock(&vt_lock); double now = vt_now; pthread_mutex_unlock(&vt_lock);
    if (now - sim_ftst_at >= 4) k->b[0] = 0;
  }
  if (in->data8 == SMC_READ) {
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
    if (k->name[0] == 'F' && k->name[2] == 'A') { char tg[5]; snprintf(tg, 5, "F%cTg", k->name[1]); memcpy(out->bytes, key_named(tg)->b, 4); return 0; }
    memcpy(out->bytes, k->b, (size_t)k->size);
    return 0;
  }
  if (in->data8 == SMC_WRITE) {
    sim_smc_writes++;
    if (sim_machine == SIM_M5 && sim_refuse && mode_key && in->bytes[0] == 1) { out->result = 0x82; return 0; }
    if (sim_machine != SIM_M5 && fan && k->name[1] >= '0' && k->name[1] <= '9') {
      char md[5]; snprintf(md, 5, "F%cMd", k->name[1]);
      int mode = key_named(md)->b[0];
      float v; memcpy(&v, in->bytes, 4);
      if (mode_key && mode == 3) {  // la tiene macOS: 0x82, e uno 0 scritto lì è una scrittura di troppo
        if (!in->bytes[0]) sim_stray++;
        out->result = 0x82; return 0;
      }
      if (k->name[2] == 'T' && mode != 1 && v != 0) sim_stray++;  // un target nostro su una ventola di Apple
      if (k->name[2] == 'T' && mode == 3) { out->result = 0x82; return 0; }
      if (k->name[2] == 'T' && sim_machine == SIM_M4 && k->name[1] == '1') {  // su M4 a volte dà errore e il valore passa
        if (!sim_tg_drop) memcpy(k->b, in->bytes, 4);
        out->result = 0x87; return 0;
      }
    }
    if (sim_machine == SIM_M4 && !strcmp(k->name, "Ftst") && sim_ftst_stuck && !in->bytes[0]) { out->result = 0x82; return 0; }
    if (sim_machine == SIM_M4 && !strcmp(k->name, "Ftst")) {
      if (in->bytes[0] && !k->b[0]) { pthread_mutex_lock(&vt_lock); sim_ftst_at = vt_now; pthread_mutex_unlock(&vt_lock); }
      if (!in->bytes[0]) { macos_takes(); return 0; }
    }
    memcpy(k->b, in->bytes, (size_t)k->size);
    if (k->name[2] == 'm' && k->b[0] == 0) { char tg[5]; snprintf(tg, 5, "F%cTg", k->name[1]); setf(tg, 0); }  // in automatico Apple la tiene ferma
    return 0;
  }
  out->result = 1;
  return 0;
}

// --- prove ---
static int checks, failures;
#define CHECK(c) do { checks++; if (!(c)) { failures++; printf("FAIL riga %d: %s\n", __LINE__, #c); } } while (0)
// Aspetta che il demone abbia finito quello che ha da fare con l'ora ferma: due passaggi a vuoto dal suo poll.
static void settle(void) {
  unsigned long c = vt_parks;
  while (vt_parks < c + 2) usleep(200);
}
// Fa passare sim_seconds di ora virtuale e torna quando il demone li ha consumati tutti ed è di nuovo fermo.
// La modalità energetica dell'alimentatore cambiata a mano (Impostazioni di Sistema), per il pmset finto di run.sh.
static void pm_set(const char *mode) { FILE *f = fopen(RUN_DIR "/pm_ac", "w"); if (f) { fputs(mode, f); fclose(f); } }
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
static int md(int f) { return key_named(f ? "F1md" : "F0md")->b[0]; }
static float tg(int f) { return getf(f ? "F1Tg" : "F0Tg"); }
// Sugli altri Mac: la modalità sta in F0Md, e c'è (o no) Ftst.
static int MD(int f) { return key_named(f ? "F1Md" : "F0Md")->b[0]; }
static int ftst(void) { return key_named("Ftst")->b[0]; }
// Quante volte il log contiene sub.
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

// Un client: manda i byte (n) e legge la risposta fino alla chiusura. hold_s: secondi (simulati) di attesa prima di leggere.
static char reply[300000];
static const char *ask_raw(const char *data, size_t n, int half_close) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  reply[0] = 0;
  if (connect(fd, (struct sockaddr *)&a, sizeof a)) { close(fd); return strcpy(reply, "CONNECT FAILED"); }
  if (n && write(fd, data, n) < 0) { close(fd); return strcpy(reply, "WRITE FAILED"); }
  if (half_close) shutdown(fd, SHUT_WR);
  size_t len = 0; ssize_t r;
  while ((r = read(fd, reply + len, sizeof reply - 1 - len)) > 0) len += (size_t)r;
  reply[len] = 0;
  close(fd);
  settle();  // se il comando fa partire subito un giro, è finito prima di tornare
  return reply;
}
// Un client che manda n byte e resta lì: la risposta si legge dopo con answer().
static int open_client(const char *data, size_t n) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  strcpy(a.sun_path, RUN_DIR "/fancurve.sock");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) || (n && write(fd, data, n) < 0)) { close(fd); return -1; }
  settle();
  return fd;
}
// Quello che il demone ha mandato finora a quel client, senza aspettare; "" se niente.
static const char *answer(int fd) {
  ssize_t r = recv(fd, reply, sizeof reply - 1, MSG_DONTWAIT);
  reply[r > 0 ? r : 0] = 0;
  return reply;
}
static const char *ask(const char *line) { char b[400]; int n = snprintf(b, sizeof b, "%s\n", line); return ask_raw(b, (size_t)n, 0); }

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

// --- gli altri Mac -----------------------------------------------------------------------------------------------
static const char *BOTH_OK = "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":false,\"error\":false}]";
static const char *BOTH_APPLE = "\"fans\":[{\"by_apple\":true,\"error\":false},{\"by_apple\":true,\"error\":false}]";
static const char *BOTH_ERROR = "\"fans\":[{\"by_apple\":false,\"error\":true},{\"by_apple\":false,\"error\":true}]";

// Portatile M4 Pro: le ventole le tiene macOS e si sbloccano con Ftst.
static void test_m4(pthread_t th) {
  // 1. partenza a 50 °C: ventole di macOS (modalità 3), nessuna scrittura. Il più caldo è il core E; il banco spento
  // non fa fallire la lettura e il massimo dall'avvio (Tf06, 96 °C) non conta
  wait_s(12);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_smc_writes == 0);
  CHECK(has("\"reading\":53.0") && has("\"sensor\":\"Te05\"") && has(BOTH_OK));
  CHECK(logged("modalità in F0Md (ora 3), con Ftst") == 1 && logged("sensori vivi 8 su 12 (spenti 4, guasti 0)") == 1);
  // 2. chip a 80 °C con Apple che fa già girare le ventole a 4000: restano a lui e Ftst non si tocca
  setf("F0Tg", 4000); setf("F1Tg", 4000); sim_temp = 77; wait_s(65);
  CHECK(has(BOTH_APPLE) && has("\"target_rpm\":3200") && ftst() == 0 && sim_smc_writes == 0);
  // 3. Apple ferma la ventola 0: il manuale è rifiutato, Ftst a 1, dopo 4 s macOS cede e si prendono tutte e due.
  // Con Ftst a 1 la ventola 1 non resta in automatico, anche se Apple la teneva più alta; il suo target dà errore
  // 0x87 ma passa, e vale la rilettura
  setf("F0Tg", 0); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 3200 && tg(1) == 3200 && ftst() == 1 && sim_stray == 0);
  CHECK(has(BOTH_OK) && logged("chiedo lo sblocco") == 1 && logged("scrittura non riuscita") == 0);
  // 4. macOS se le riprende una volta: si riprendono
  macos_takes(); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(1) == 3200 && ftst() == 1 && logged("chiedo lo sblocco") == 2);
  // 5. profilo Apple: ventole ridate, poi Ftst a 0 e macOS torna a tenerle
  CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && tg(0) == 0 && logged("tolto lo sblocco") == 1);
  // 6. sotto carico pesante macOS non cede: 30 s di attesa (dopo i primi 10 lo stato le dà in errore), poi le ventole
  // restano ad Apple, in errore, e per 10 minuti non si riprova
  sim_refuse = 1; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(8);
  CHECK(ftst() == 1 && MD(0) == 3 && has(BOTH_OK));
  wait_s(12);
  CHECK(ftst() == 1 && MD(0) == 3 && has(BOTH_ERROR) && logged("aspetto che macOS le ceda") >= 1);
  wait_s(20);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS non cede le ventole: restano ad Apple") == 1);
  wait_s(6);
  CHECK(has(BOTH_ERROR) && has("\"reason\":\"curve\"") && logged("scrittura non riuscita") == 2);
  int writes = sim_smc_writes;
  wait_s(120);
  CHECK(sim_smc_writes == writes && ftst() == 0 && has(BOTH_ERROR));
  // 7. un comando dall'app fa riprovare subito
  sim_refuse = 0; CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && tg(0) > 0 && has(BOTH_OK) && logged("di nuovo comandata") == 2);
  // 8. la ventola 1 non prende il target: con Ftst a 1 resterebbe in manuale con un target non nostro, e in automatico
  // non la comanderebbe nessuno. Si ridanno subito tutte ad Apple, con Ftst a 0; finiti i 30 s dello sblocco restano sue
  sim_tg_drop = 1; macos_takes(); wait_s(15);
  CHECK(!(MD(1) == 1 && ftst() == 1) && sim_unmanaged_max < 1 && logged("non prende il target") == 1);
  wait_s(30);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS non cede le ventole") == 2);
  sim_tg_drop = 0; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(1) == 3200);
  // 9. macOS se le riprende di continuo (successo con macOS 27 su M4 Pro): tre volte in 5 minuti si riprendono,
  // alla quarta restano a lui; passati i 10 minuti si riprova
  wait_s(310);
  for (int i = 0; i < 3; i++) { macos_takes(); wait_s(12); CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1); }
  macos_takes(); wait_s(12);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && logged("macOS non cede le ventole") == 3);
  wait_s(560);
  CHECK(MD(0) == 3 && has(BOTH_ERROR));
  wait_s(50);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && has(BOTH_OK));
  // 10. stop del Mac: ventole ridate e Ftst a 0 prima di dormire; al risveglio si riprendono
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has("\"state\":\"asleep\""));
  sim_slept += 600; wait_s(12);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(20);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1 && logged("macOS non cede le ventole") == 3);
  // 11. fermato: tutto ad Apple, e mai un target scritto su una ventola che teneva macOS
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && sim_stray == 0 && has("\"state\":\"stopped\""));
  CHECK(sim_unmanaged_max < 1);
}

// Portatile M4 il cui Ftst non torna a 0: le ventole non restano in automatico con Ftst a 1, dove non le comanda
// nessuno. Tornano in manuale al massimo e Ftst si riprova a ogni giro.
static void test_stuck(pthread_t th) {
  wait_s(12); sim_temp = 77; wait_s(70);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  // 1. profilo Apple con Ftst bloccato: manuale al massimo, in errore, una riga sola nel log
  sim_ftst_stuck = 1; CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5700 && tg(1) == 6100 && ftst() == 1 && has(BOTH_ERROR));
  wait_s(60);
  CHECK(MD(0) == 1 && MD(1) == 1 && tg(0) == 5700 && ftst() == 1 && logged("Ftst NON torna a 0") == 1);
  // 2. Ftst si sblocca: al giro dopo le ventole tornano a macOS
  sim_ftst_stuck = 0; wait_s(6);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has(BOTH_OK) && logged("Ftst di nuovo a 0") == 1);
  // 3. macOS non cede (la ventola 1 non prende il target) e Ftst è bloccato: nei 10 minuti in cui le ventole
  // sarebbero di Apple restano in manuale al massimo, e Ftst si riprova a ogni giro
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  sim_ftst_stuck = 1; sim_tg_drop = 1; key_named("F1Md")->b[0] = 3; setf("F1Tg", 0);
  wait_s(45);
  CHECK(logged("macOS non cede le ventole") == 1 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5700 && ftst() == 1);
  sim_tg_drop = 0;
  int writes = sim_smc_writes; wait_s(300);
  CHECK(sim_smc_writes - writes >= 50 && MD(0) == 1 && MD(1) == 1 && tg(0) == 5700 && tg(1) == 6100 && ftst() == 1);
  CHECK(has(BOTH_ERROR) && logged("Ftst NON torna a 0") == 2);
  sim_ftst_stuck = 0; wait_s(6);
  CHECK(MD(0) == 3 && MD(1) == 3 && ftst() == 0 && has(BOTH_ERROR));
  writes = sim_smc_writes; wait_s(60);
  CHECK(sim_smc_writes == writes);
  // 4. fermato con Ftst bloccato: meglio al massimo in manuale che in automatico senza nessuno, e launchd lo rilancia
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(12);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  void *rc; sim_ftst_stuck = 1; stop = 1; pthread_join(th, &rc);
  CHECK(rc != NULL && MD(0) == 1 && MD(1) == 1 && tg(0) == 5700 && tg(1) == 6100 && ftst() == 1);
  CHECK(sim_unmanaged_max < 1);
}

// MacBook Pro 13" M1: una ventola, manuale diretto, niente Ftst.
static void test_m1(pthread_t th) {
  // 1. partenza: una ventola sola nello stato; legge il core E e non le chiavi Th/Ts, le due Tg a 0 sono spente
  wait_s(12);
  CHECK(MD(0) == 0 && sim_smc_writes == 0 && has("\"fans\":[{\"by_apple\":false,\"error\":false}]"));
  CHECK(has("\"reading\":51.0") && has("\"sensor\":\"Te3z\""));
  CHECK(logged("avvio: 1 ventole, 10 sensori") == 1 && logged("modalità in F0Md (ora 0), senza Ftst") == 1);
  // 2. a 80 °C: manuale diretto, e nessun target scritto mentre la ventola era ancora di Apple
  sim_temp = 79; wait_s(65);
  CHECK(MD(0) == 1 && tg(0) == 3200 && sim_stray == 0 && logged("chiedo lo sblocco") == 0);
  // 3. profilo Apple: la ventola torna in automatico e il target lo azzeriamo noi (questo SMC non lo fa da solo)
  CHECK(!strcmp(ask("profile ac apple"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 0 && tg(0) == 0);
  // 4. Apple la fa girare più della curva: resta a lui
  setf("F0Tg", 4000); CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(7);
  CHECK(MD(0) == 0 && tg(0) == 4000 && has("\"fans\":[{\"by_apple\":true,\"error\":false}]"));
  // 5. manuale dall'app al 50 %: a metà tra minimo e massimo
  CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(3);
  CHECK(MD(0) == 1 && fabsf(tg(0) - 3450) < 1 && sim_stray == 0);
  // 6. fermato: in automatico, target azzerato; nella storia la ventola che non c'è resta a 0 giri
  stop = 1; pthread_join(th, NULL);
  CHECK(MD(0) == 0 && tg(0) == 0 && sim_stray == 0);
  uint32_t next, count; uint8_t *b = load_ring("temps-5s.ring", "FT5S", 48, 720, &next, &count);
  float f[6] = {0};
  if (b) memcpy(f, b + 32 + 8, 24);
  CHECK(b && count > 10 && f[3] == 0 && f[4] == 0);
}

// MacBook Air: le chiavi delle ventole non esistono. fancurve resta in funzione per sensori, storia e processi.
static void test_air(pthread_t th) {
  // 1. partenza: nessuna ventola, nessuna curva
  wait_s(12);
  CHECK(has("\"fans\":[]") && has("\"curve\":null") && has("\"reason\":\"apple\"") && has("\"reading\":50.0"));
  CHECK(logged("avvio: 0 ventole") == 1 && logged("nessuna ventola (FNum manca o vale 0)") == 1);
  // 2. chip a 106 °C: niente massimo, niente scritture; la storia si scrive
  sim_temp = 106; wait_s(70);
  CHECK(sim_smc_writes == 0 && has("\"reason\":\"apple\"") && has("\"level\":0") && has("\"reading\":106.0") && !logged("massimo"));
  // 3. il manuale si rifiuta, i profili energetici restano
  CHECK(!strcmp(ask("manual 50 0"), "error no fans\n") && !strcmp(ask("profile ac low-power"), "ok\n"));
  wait_s(7);
  CHECK(has("\"profile\":\"low-power\"") && has("\"manual\":{\"active\":false"));
  // 4. l'SMC all'avvio non era pronto e le ventole compaiono dopo: entro un minuto le trova e la curva le prende
  sim_temp = 80; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); sim_no_fans = 0; wait_s(70);
  CHECK(logged("ventole trovate: 2") == 1 && md(0) == 1 && md(1) == 1 && has(BOTH_OK) && has("\"reason\":\"curve\""));
  // 5. fermato senza errori: launchd non lo rilancia
  void *rc; stop = 1; pthread_join(th, &rc);
  CHECK(rc == NULL && md(0) == 0 && md(1) == 0);
  uint32_t next, count;
  CHECK(load_ring("temps-5s.ring", "FT5S", 48, 720, &next, &count) && count > 20);
}

// Un Mac con le ventole ma senza la chiave della modalità: nessuna scrittura, restano ad Apple e risultano in errore.
static void test_nomode(pthread_t th) {
  sim_temp = 80; wait_s(80);
  CHECK(sim_smc_writes == 0 && has(BOTH_ERROR) && logged("modalità delle ventole non trovata (né F0md né F0Md)") == 1);
  stop = 1; pthread_join(th, NULL);
  CHECK(sim_smc_writes == 0);
}

// Il Mac di sviluppo, se il suo SMC rifiutasse il manuale: non c'è Ftst da provare, lo stato le dà subito in errore e
// dopo 30 s le ventole restano ad Apple. Il target scritto prima della modalità non resta lì a sembrare di Apple.
static void test_refuse(pthread_t th) {
  sim_temp = 80; wait_s(20);
  CHECK(md(0) == 0 && has(BOTH_ERROR) && logged("aspetto che macOS le ceda") >= 1 && logged("macOS non cede") == 0);
  wait_s(30);
  CHECK(md(0) == 0 && md(1) == 0 && tg(0) == 0 && tg(1) == 0 && has(BOTH_ERROR) && logged("macOS non cede le ventole") == 1);
  CHECK(logged("chiedo lo sblocco") == 0 && logged("Apple le tiene più alte") == 0);
  sim_refuse = 0; CHECK(!strcmp(ask("profile ac aggressive"), "ok\n")); wait_s(7);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) > 0 && has(BOTH_OK));
  // al massimo (105 °C) la pausa di 10 minuti non si prende mai: si riprova a ogni giro, con lo stato in errore
  sim_refuse = 1; sim_temp = 106; wait_s(100);
  CHECK(md(0) == 0 && md(1) == 0 && has(BOTH_ERROR) && has("\"reason\":\"emergency\""));
  CHECK(logged("riprovo tra 10 minuti") == 1 && logged("riprovo a ogni giro") == 1);
  int writes = sim_smc_writes; wait_s(60);
  CHECK(sim_smc_writes - writes >= 12 && sim_smc_writes - writes <= 80);
  sim_refuse = 0; wait_s(6);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 5700 && tg(1) == 6100 && has(BOTH_OK));
  // il massimo interrompe anche una pausa già presa
  sim_temp = 80; CHECK(!strcmp(ask("profile ac moderate"), "ok\n")); wait_s(200);
  sim_refuse = 1; CHECK(!strcmp(ask("manual 50 0"), "ok\n")); wait_s(50);
  CHECK(md(0) == 0 && logged("riprovo tra 10 minuti") == 2);
  sim_refuse = 0; sim_temp = 106; wait_s(12);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 5700);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// Sensori che smettono di rispondere a metà (l'SMC dà 0): la lettura fallisce e le ventole vanno al massimo.
static void test_sensors(pthread_t th) {
  wait_s(12);
  CHECK(logged("sensori vivi 5 su 5") == 1 && has("\"reading\":50.0") && md(0) == 0);
  // 1. due su cinque a 0: ne restano più della metà di prima, la lettura vale
  sim_dead = 2; wait_s(22);
  CHECK(has("\"reading\":50.0") && has("\"failed_readings\":0") && md(0) == 0);
  // 2. tre su cinque a 0: i più caldi potrebbero essere quelli. Lettura fallita, massimo, una riga nel log
  sim_dead = 3; wait_s(22);
  CHECK(has("\"reason\":\"sensors\"") && has("\"reading\":null") && md(0) == 1 && md(1) == 1 && tg(0) == 5700 && tg(1) == 6100);
  wait_s(60);
  CHECK(has("\"reason\":\"sensors\"") && logged("sensori vivi scesi") == 1);
  // 3. tornano
  sim_dead = 0; wait_s(22);
  CHECK(has("\"reading\":50.0") && has("\"reason\":\"curve\"") && md(0) == 0 && logged("sensori vivi di nuovo") == 1);
  // 4. stop e risveglio (DarkWake, poi completo): il riferimento resta quello, nessun falso allarme; e in DarkWake
  // la guardia vale lo stesso
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 600; wait_s(12);
  CHECK(has("\"dark\":true") && has("\"reading\":50.0") && has("\"failed_readings\":0"));
  sim_dead = 3; wait_s(22);
  CHECK(has("\"dark\":true") && has("\"reason\":\"sensors\"") && md(0) == 1 && tg(0) == 5700);
  sim_dead = 0; on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL); wait_s(22);
  CHECK(has("\"dark\":false") && has("\"reading\":50.0") && md(0) == 0 && logged("sensori vivi scesi") == 2);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0);
}

// Con Ftst a 1 una ventola non prende più il target e resta in manuale con lo 0 lasciato da fan_auto: le ventole
// tornano subito ad Apple, mai in manuale a 0 per più di un giro, e finito lo sblocco restano sue per la pausa.
static void test_lowtg(pthread_t th) {
  wait_s(12); sim_temp = 77; wait_s(70);
  CHECK(MD(0) == 1 && MD(1) == 1 && ftst() == 1);
  sim_tg_drop = 1; key_named("F1Md")->b[0] = 0; setf("F1Tg", 0);
  int low = 0;
  for (int i = 0; i < 40; i++) { wait_s(1); low += MD(1) == 1 && tg(1) < 1000 && ftst() == 1; }
  printf("lowtg: %d s in manuale a 0 con Ftst a 1; ora md %d %d ftst %d\n", low, MD(0), MD(1), ftst());
  CHECK(low <= 2 && logged("non prende il target") >= 1);
  CHECK(ftst() == 0 && MD(1) != 1 && logged("macOS non cede le ventole") == 1);
  stop = 1; pthread_join(th, NULL);
}

int main(int argc, char **argv) {
  const char *machine = argc > 1 && (argv[1][0] < '0' || argv[1][0] > '9') ? argv[1] : NULL;
  int second = argc > 1 && !machine;
  pthread_t th; struct stat sb;
  sim_virtual = 1;
  sim_peer = getuid();
  if (machine) {
    sim_use(!strcmp(machine, "m4") || !strcmp(machine, "stuck") || !strcmp(machine, "lowtg") ? SIM_M4 : !strcmp(machine, "m1") ? SIM_M1 : SIM_M5);
    sim_no_fans = !strcmp(machine, "air"); sim_no_mode = !strcmp(machine, "nomode"); sim_refuse = !strcmp(machine, "refuse");
  }
  setf("F0Mn", 1200); setf("F0Mx", 5700);
  if (sim_machine != SIM_M1) { setf("F1Mn", 1300); setf("F1Mx", 6100); }
  setvbuf(stdout, NULL, _IOLBF, 0);
  pthread_create(&th, NULL, daemon_thread, RUN_DIR "/fancurve.log");

  if (machine) {
    if (!strcmp(machine, "stuck")) test_stuck(th);
    else if (!strcmp(machine, "lowtg")) test_lowtg(th);
    else if (!strcmp(machine, "sensors")) test_sensors(th);
    else if (sim_machine == SIM_M4) test_m4(th);
    else if (sim_machine == SIM_M1) test_m1(th);
    else if (sim_no_fans) test_air(th);
    else if (sim_no_mode) test_nomode(th);
    else if (sim_refuse) test_refuse(th);
    else { printf("macchina sconosciuta: %s\n", machine); return 1; }
    printf("%s: %d controlli, %d falliti\n", machine, checks, failures);
    return failures != 0;
  }

  if (second) {  // secondo avvio: impostazioni e numerazione degli eventi riprendono da dove erano
    unsigned before = (unsigned)atoi(argv[1]);
    wait_s(12);
    CHECK(has("\"profile_ac\":\"aggressive\"") && has("\"profile\":\"aggressive\"") && has("\"keep_awake\":{\"enabled\":false"));
    char want[64]; snprintf(want, sizeof want, "\"event\":{\"seq\":%u,\"type\":\"manual_off\"", before);
    CHECK(has(want));
    CHECK(!strcmp(ask("manual 10 0"), "ok\n"));
    wait_s(3);
    snprintf(want, sizeof want, "\"event\":{\"seq\":%u,\"type\":\"manual_on\"", before + 1);
    CHECK(has(want) && md(0) == 1 && fabsf(tg(0) - 1650) < 1);
    stop = 1; pthread_join(th, NULL);
    CHECK(md(0) == 0 && md(1) == 0);
    printf("secondo avvio: %d controlli, %d falliti\n", checks, failures);
    return failures != 0;
  }

  // 0. "procs" prima del secondo campionamento: lista vuota, updated e interval a 0 (sonda A della review)
  wait_s(1.5);
  CHECK(!strcmp(ask("procs"), "{\"updated\":0.0,\"interval\":0.0,\"total_watts\":0.00,\"processes\":[]}\n"));
  // 1. partenza a 50 °C: ventole ad Apple, stato versione 2, socket 0666, file di storia della misura giusta
  wait_s(11);
  CHECK(has("{\"version\":2,") && has("\"state\":\"running\"") && has("\"profile\":\"moderate\"") && has("\"power_source\":\"ac\""));
  CHECK(has("\"level\":0,\"curve_level\":0,\"target_rpm\":0") && has("\"event\":{\"seq\":0,\"type\":\"\",\"time\":0.0}"));
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  CHECK(md(0) == 0 && md(1) == 0 && sim_smc_writes == 0 && sim_assertions == 0);
  CHECK(stat(RUN_DIR "/fancurve.sock", &sb) == 0 && S_ISSOCK(sb.st_mode) && (sb.st_mode & 0777) == 0666);
  CHECK(stat(DB_DIR "/temps-5s.ring", &sb) == 0 && sb.st_size == 32 + 720 * 48);
  CHECK(stat(DB_DIR "/temps-1m.ring", &sb) == 0 && sb.st_size == 32 + 10080 * 48);
  CHECK(stat(DB_DIR "/events.ring", &sb) == 0 && sb.st_size == 32 + 4096 * 16);
  CHECK(stat(DB_DIR "/procs-1m.ring", &sb) == 0 && sb.st_size == 32 + 10080 * 400);

  // 2. a 80 °C la media sale: 3200 giri con "moderate", e sull'alimentatore il Mac viene tenuto sveglio
  sim_temp = 80; wait_s(65);
  CHECK(md(0) == 1 && md(1) == 1 && tg(0) == 3200 && tg(1) == 3200 && sim_assertions == 1);
  CHECK(has("\"keep_awake\":{\"enabled\":true,\"active\":true}") && has("\"target_rpm\":3200"));

  // 2b. a batteria senza aver scelto niente: il profilo predefinito è moderate, la curva resta (sonda B della review)
  sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && has("\"profile\":\"moderate\"") && tg(0) == 3200 && sim_assertions == 0);
  sim_battery = 0; wait_s(7);
  CHECK(sim_assertions == 1 && has("\"event\":{\"seq\":0,"));  // stesso profilo sulle due sorgenti: nessun evento

  // 3. profilo aggressive: applicato subito (giro immediato), salvato, evento "profile"
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
  wait_s(2);
  CHECK(tg(0) == 4300 && tg(1) == 4300 && has("\"profile\":\"aggressive\"") && has("\"type\":\"profile\""));
  CHECK(has("\"thresholds\":[62,68,74,80,86]") && has("\"hold_far\":60"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "profile_ac=aggressive\nprofile_battery=moderate\nkeep_awake=1\n"));
  CHECK(stat(SETTINGS_DIR "/settings", &sb) == 0 && (sb.st_mode & 0777) == 0644);

  // 4. manuale al 50 % della corsa di ciascuna ventola
  CHECK(!strcmp(ask("manual 50 0"), "ok\n"));
  wait_s(2);
  CHECK(fabsf(tg(0) - 3450) < 1 && fabsf(tg(1) - 3700) < 1 && md(0) == 1);
  CHECK(has("\"manual\":{\"active\":true,\"percent\":50,\"until\":null}") && has("\"target_rpm\":3450,\"reason\":\"manual\"") && has("\"type\":\"manual_on\""));

  // 5. un client che non è amministratore: può solo chiedere i processi
  sim_peer = 4294967294u;
  CHECK(!strcmp(ask("auto"), "error permission denied\n") && !strcmp(ask("profile ac apple"), "error permission denied\n"));
  CHECK(!strcmp(ask("keep-awake off"), "error permission denied\n") && !strcmp(ask("manual 0 0"), "error permission denied\n"));
  const char *pj = ask("procs");
  CHECK(!strncmp(pj, "{\"updated\":", 11) && strstr(pj, "\"processes\":[") && pj[strlen(pj) - 1] == '\n' && strchr(pj, '\n') == pj + strlen(pj) - 1);
  CHECK(strstr(pj, "\"processes\":[{\"pid\":") && strstr(pj, "\",\"hint\":\"\",\"watts\":"));  // senza root vede solo quelli dell'utente
  printf("procs: %.300s...\n", pj);
  sim_peer = 0; CHECK(!strcmp(ask("keep-awake on"), "ok\n"));  // root sì
  sim_peer = getuid();
  wait_s(2);
  CHECK(has("\"manual\":{\"active\":true,\"percent\":50") && fabsf(tg(0) - 3450) < 1);

  // 6. richieste sbagliate: risposta di errore e niente cambia; il ciclo non si ferma mai
  char big[400]; memset(big, 'a', sizeof big); big[299] = '\n';
  CHECK(!strcmp(ask("bogus"), "error unknown command\n") && !strcmp(ask("manual 101 0"), "error bad value\n"));
  CHECK(!strcmp(ask("profile ac turbo"), "error unknown profile\n") && !strcmp(ask(""), "error malformed\n"));
  CHECK(!strcmp(ask_raw("auto\nauto\n", 10, 0), "error malformed\n"));
  CHECK(!strncmp(ask_raw(big, 300, 0), "error too long\n", 15) || !reply[0]);  // con byte non letti la chiusura può mangiarsi la risposta
  CHECK(!strcmp(ask_raw("aut", 3, 1), "error malformed\n"));   // chiuso a metà riga
  int slow = open_client("auto", 4), mute = open_client("", 0);  // riga mai finita, e nemmeno cominciata: 2 s
  wait_s(1.9);
  CHECK(!strcmp(answer(slow), "") && !strcmp(answer(mute), ""));
  wait_s(0.2);
  CHECK(!strcmp(answer(slow), "error timeout\n") && !strcmp(answer(mute), "error timeout\n"));
  close(slow); close(mute);
  { // dieci connessioni mute insieme (i posti sono 8): scadono tutte, le due in coda 2 s dopo; intanto il ciclo gira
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

  // 7. sensori muti in manuale: massimo alla terza lettura fallita, poi di nuovo il manuale. 47 s: oltre i 30 s
  // la storia continua a registrare i record dei sensori muti (D07 della review finale, controllato al punto 18)
  sim_fail = 1; wait_s(47);
  CHECK(tg(0) == 5700 && tg(1) == 6100 && has("\"reason\":\"sensors\"") && has("\"manual\":{\"active\":true"));
  sim_fail = 0; wait_s(7);
  CHECK(fabsf(tg(0) - 3450) < 1 && has("\"reason\":\"manual\""));

  // 8. 106 °C due volte: il manuale finisce per sempre, ventole al massimo, evento da notificare
  sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5700 && tg(1) == 6100 && has("\"manual\":{\"active\":false") && has("\"reason\":\"emergency\""));
  CHECK(has("\"type\":\"manual_off_max_cooling\"") && has("\"level\":6"));
  CHECK(!strcmp(ask("manual 10 0"), "error max-cooling\n") && has("\"manual\":{\"active\":false"));
  // 8b. staccato l'alimentatore in piena emergenza: il massimo resta (sonda B2 della review)
  sim_battery = 1; wait_s(7);
  CHECK(tg(0) == 5700 && tg(1) == 6100 && has("\"reason\":\"emergency\"") && has("\"power_source\":\"battery\""));
  sim_battery = 0; wait_s(7);
  CHECK(tg(0) == 5700 && has("\"reason\":\"emergency\""));
  // 9. sotto 100: l'emergenza finisce e resta la curva (qui ancora al massimo, ma per la media)
  sim_temp = 90; wait_s(7);
  CHECK(has("\"reason\":\"curve\"") && has("\"type\":\"max_cooling_off\"") && has("\"manual\":{\"active\":false") && tg(0) == 5700);

  // 10. manuale a tempo: 20 % per 10 s, poi torna il profilo
  CHECK(!strcmp(ask("manual 20 10"), "ok\n"));
  wait_s(3);
  CHECK(fabsf(tg(0) - 2100) < 1 && has("\"percent\":20,\"until\":18") && !has("\"until\":null"));
  wait_s(10);
  CHECK(tg(0) == 5700 && has("\"manual\":{\"active\":false") && has("\"type\":\"manual_off\""));

  // 11. stop e risveglio con il manuale acceso: ventole ad Apple prima dello stop, manuale ripreso dopo; in DarkWake
  // il Mac non viene tenuto sveglio, dal risveglio completo sì
  CHECK(!strcmp(ask("manual 30 0"), "ok\n"));
  wait_s(2);
  CHECK(fabsf(tg(0) - 2550) < 1 && sim_assertions == 1);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && sim_assertions == 0 && has("\"state\":\"asleep\"") && has("\"type\":\"sleep\""));
  wait_s(8);
  CHECK(md(0) == 0 && has("\"state\":\"asleep\""));  // finché "dorme" il ciclo non tocca le ventole
  CHECK(!strcmp(ask("procs x"), "error malformed\n"));  // il socket risponde lo stesso
  sim_slept += 600;
  wait_s(12);
  // DarkWake (nessuna notifica di risveglio completo): il manuale è sospeso e comanda la curva (sonda C della review)
  CHECK(has("\"state\":\"running\"") && has("\"type\":\"wake\"") && md(0) == 1 && tg(0) == 5700 && tg(1) == 6100);
  CHECK(has("\"dark\":true") && has("\"manual\":{\"active\":true,\"percent\":30") && has("\"reason\":\"curve\""));
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":true,\"active\":false}"));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(sim_assertions == 1 && has("\"active\":true}") && has("\"dark\":false") && fabsf(tg(0) - 2550) < 1 && has("\"reason\":\"manual\""));
  // lo stesso con il chip freddo e il manuale al 100 %: in DarkWake le ventole restano ad Apple
  sim_temp = 50; CHECK(!strcmp(ask("manual 100 0"), "ok\n"));
  wait_s(100);
  CHECK(tg(0) == 5700 && has("\"reason\":\"manual\""));
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3600; wait_s(12);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"dark\":true") && has("\"manual\":{\"active\":true,\"percent\":100"));
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(tg(0) == 5700 && tg(1) == 6100 && has("\"reason\":\"manual\""));
  sim_temp = 90; wait_s(60);
  // manuale a tempo scaduto durante lo stop: al risveglio non riprende
  CHECK(!strcmp(ask("manual 40 100"), "ok\n"));
  wait_s(2);
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 600; wait_s(12);
  CHECK(has("\"manual\":{\"active\":false") && has("\"state\":\"running\"") && tg(0) == 5700);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);

  // 12. impostazione "tieni sveglio"
  CHECK(sim_assertions == 1 && !strcmp(ask("keep-awake off"), "ok\n"));
  wait_s(2);
  CHECK(sim_assertions == 0 && has("\"keep_awake\":{\"enabled\":false,\"active\":false}"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "keep_awake=0\n"));
  CHECK(!strcmp(ask("keep-awake on"), "ok\n"));
  wait_s(2);
  CHECK(sim_assertions == 1);

  // 12b. pmset che non finisce: ucciso dopo 5 s, errore nello stato, e il ciclo continua (sonda F della review)
  fclose(fopen(RUN_DIR "/pm_hang", "w"));
  CHECK(!strcmp(ask("profile ac low-power"), "ok\n"));
  double gap = 0, seen = mono(); char u0[48], u1[48];
  snprintf(u0, sizeof u0, "%.30s", strstr(st(), "\"updated\""));
  for (int i = 0; i < 60; i++) {
    wait_s(0.5);
    snprintf(u1, sizeof u1, "%.30s", strstr(st(), "\"updated\""));
    if (strcmp(u0, u1)) { if (mono() - seen > gap) gap = mono() - seen; seen = mono(); strcpy(u0, u1); }
  }
  printf("pmset bloccato: intervallo più lungo tra due giri %.1f s\n", gap);
  CHECK(gap < 13 && has("\"error\":\"pmset timed out\"") && has("\"energy_mode\":{\"ac\":-1,\"battery\":-1,"));
  CHECK(!strstr(read_file(RUN_DIR "/pm_log"), "powermode"));  // modalità non letta: non si tocca
  unlink(RUN_DIR "/pm_hang");
  // 13. low-power: ventole ad Apple, pmset -c powermode 1, modalità di prima salvata sul disco prima di cambiarla
  CHECK(!strcmp(ask("profile ac low-power"), "ok\n"));
  wait_s(4);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"curve\":null") && has("\"profile\":\"low-power\"") && has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}"));
  CHECK(strstr(read_file(RUN_DIR "/pm_ac"), "1") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=0\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 1 saved:saved_powermode_ac=0 ") && sim_assertions == 1);  // tenere sveglio vale con ogni profilo
  // 14. high-power rifiutato da pmset: errore nello stato; poi moderate rimette la modalità salvata
  fclose(fopen(RUN_DIR "/pm_refuse", "w"));
  CHECK(!strcmp(ask("profile ac high-power"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":\"powermode 2 not in effect on ac\"}") && has("\"profile\":\"high-power\""));
  unlink(RUN_DIR "/pm_refuse");
  CHECK(!strcmp(ask("profile ac high-power"), "ok\n"));  // richiesto di nuovo: riprova
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":2,\"battery\":0,\"error\":null}") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=0\n"));
  CHECK(!strcmp(ask("profile battery low-power"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":2,\"battery\":1,\"error\":null}") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_battery=0\n"));
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n") && !strcmp(ask("profile battery apple"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=-1\nsaved_powermode_battery=-1\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log"), "-c powermode 0 ") && strstr(status, "-b powermode 0 "));
  CHECK(strstr(status, "-b powermode 1 saved:saved_powermode_ac=0 saved_powermode_battery=0 "));
  CHECK(md(0) == 1 && tg(0) > 4000);  // di nuovo la curva di moderate, a 90 °C
  // 14b. pmset non dice la powermode: non si sa, quindi non si cambia e lo stato lo dice
  size_t sets = strlen(read_file(RUN_DIR "/pm_log"));
  fclose(fopen(RUN_DIR "/pm_noline", "w"));
  CHECK(!strcmp(ask("profile ac high-power"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":-1,\"battery\":-1,\"error\":\"no powermode for ac\"}"));
  CHECK(strlen(read_file(RUN_DIR "/pm_log")) == sets && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=-1\n"));
  unlink(RUN_DIR "/pm_noline");
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}") && strlen(read_file(RUN_DIR "/pm_log")) == sets);
  // 14c. impostazioni che non si salvano. Un profilo nuovo si rifiuta: al riavvio tornerebbe quello di prima (D02 della
  // review finale). Poi lo stesso profilo con la modalità di prima da salvare: la modalità non si cambia; quando il
  // disco torna, il minuto dopo si riprova, e pmset parte solo con la modalità di prima già sul disco
  chmod(SETTINGS_DIR, 0500);
  CHECK(!strcmp(ask("profile ac low-power"), "error cannot save settings\n"));
  CHECK(!strcmp(ask("keep-awake off"), "error cannot save settings\n"));
  wait_s(4);
  CHECK(has("\"profile_ac\":\"moderate\"") && has("\"keep_awake\":{\"enabled\":true"));
  CHECK(strstr(read_file(SETTINGS_DIR "/settings"), "profile_ac=moderate\n") && strlen(read_file(RUN_DIR "/pm_log")) == sets);
  chmod(SETTINGS_DIR, 0755);
  fclose(fopen(RUN_DIR "/pm_noline", "w"));
  CHECK(!strcmp(ask("profile ac low-power"), "ok\n"));  // salvato; pmset non dice la modalità: niente da fare
  wait_s(4);
  chmod(SETTINGS_DIR, 0500);
  unlink(RUN_DIR "/pm_noline");
  CHECK(!strcmp(ask("profile ac low-power"), "ok\n"));  // stesso profilo: niente da salvare, la modalità si riprova
  wait_s(4);
  CHECK(has("\"error\":\"cannot save settings\"") && strlen(read_file(RUN_DIR "/pm_log")) == sets);
  chmod(SETTINGS_DIR, 0755);
  wait_s(65);
  CHECK(has("\"energy_mode\":{\"ac\":1,\"battery\":0,\"error\":null}") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=0\n"));
  CHECK(strstr(read_file(RUN_DIR "/pm_log") + sets, "-c powermode 1 saved:saved_powermode_ac=0 "));
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));
  // 14d. Low Power già acceso a mano prima del profilo: fancurve non lo cambia, quindi non ha niente da rimettere,
  // nemmeno se nel frattempo l'utente cambia modalità a mano e passa un controllo periodico (D04 della review finale)
  pm_set("1\n");
  CHECK(!strcmp(ask("profile ac low-power"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":1,") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=-1\n"));
  pm_set("0\n");
  wait_s(65);
  CHECK(has("\"error\":\"powermode 1 not in effect on ac\"") && strstr(read_file(SETTINGS_DIR "/settings"), "saved_powermode_ac=-1\n"));
  pm_set("2\n");
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":2,\"battery\":0,\"error\":null}") && read_file(RUN_DIR "/pm_ac")[0] == '2');
  pm_set("0\n");
  CHECK(!strcmp(ask("profile ac moderate"), "ok\n"));
  wait_s(4);
  CHECK(has("\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null}"));

  // 15. a batteria: il profilo della batteria (apple), ventole ad Apple, niente più Mac tenuto sveglio
  sim_battery = 1; wait_s(7);
  CHECK(has("\"power_source\":\"battery\"") && has("\"profile\":\"apple\"") && has("\"curve\":null") && md(0) == 0 && sim_assertions == 0);
  // manuale con un profilo Apple e chip a 106: finisce, massimo finché non scende sotto 100, poi di nuovo Apple
  CHECK(!strcmp(ask("manual 0 0"), "ok\n"));
  wait_s(2);
  CHECK(md(0) == 1 && tg(0) == 1200 && tg(1) == 1300);
  sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5700 && has("\"type\":\"manual_off_max_cooling\"") && has("\"reason\":\"emergency\""));
  sim_temp = 99; wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"apple\",\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,\"curve\":null"));
  // profilo Apple in DarkWake con il chip caldo: gira la curva di moderate, con le sue sicurezze (sonda B della review)
  sim_temp = 90;
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 3600; wait_s(12);
  CHECK(md(0) == 1 && tg(0) == 4800 && tg(1) == 4800 && has("\"reason\":\"curve\"") && has("\"profile\":\"apple\""));
  CHECK(has("\"dark\":true") && has("\"curve\":{\"thresholds\":[68,75,82,88,94]"));
  sim_fail = 1; wait_s(17);
  CHECK(tg(0) == 5700 && has("\"reason\":\"sensors\""));
  sim_fail = 0; sim_temp = 106; wait_s(12);
  CHECK(tg(0) == 5700 && has("\"reason\":\"emergency\""));
  sim_temp = 90; wait_s(7);
  CHECK(has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"reason\":\"apple\"") && has("\"dark\":false") && has("\"curve\":null"));
  // stop di un secondo e risveglio senza notifica: è un DarkWake lo stesso (B02 della review finale)
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  sim_slept += 1; wait_s(12);
  CHECK(has("\"dark\":true") && has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false") && has("\"reason\":\"apple\"") && md(0) == 0);
  // stop annunciato che non si vede: dopo 60 s riprende, nel dubbio come in DarkWake, finché arriva la notifica
  on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
  wait_s(67);
  CHECK(has("\"dark\":true") && has("\"reason\":\"curve\"") && md(0) == 1);
  on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
  wait_s(7);
  CHECK(has("\"dark\":false") && has("\"reason\":\"apple\"") && md(0) == 0);
  sim_battery = 0; sim_temp = 97; wait_s(40);
  CHECK(has("\"power_source\":\"ac\"") && has("\"profile\":\"moderate\"") && tg(0) == 5700 && sim_assertions == 1);

  // 16. carico finito, crollo a 50 °C: dal massimo ad Apple dopo 1 minuto di attesa, non 3
  sim_temp = 50; wait_s(30);
  CHECK(tg(0) == 5700 && has("\"down_hold\":60,") && !has("\"down_in\":null"));
  wait_s(55);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"level\":0"));

  // 16b. la storia da 5 s non si scrive (disco pieno per un momento): un buco di un minuto, poi riprende da sola (C01
  // della review finale di Claude). Il descrittore diventa di sola lettura, così pwrite fallisce come col disco pieno.
  pthread_mutex_lock(&smc_lock);
  uint32_t before5 = ring_5s.count; int ro = open("/dev/null", O_RDONLY); dup2(ro, ring_5s.fd); close(ro);
  pthread_mutex_unlock(&smc_lock);
  wait_s(20);
  pthread_mutex_lock(&smc_lock); int down = ring_5s.fd < 0 && ring_5s.count == before5; pthread_mutex_unlock(&smc_lock);
  CHECK(down);  // da lì nessun record
  wait_s(60);
  pthread_mutex_lock(&smc_lock); int back = ring_5s.fd >= 0 && ring_5s.retry == 0 && ring_5s.count > before5 + 2; pthread_mutex_unlock(&smc_lock);
  CHECK(back);

  // 17. profilo e impostazione per il secondo avvio; poi fermo: ventole ad Apple, stato "stopped", socket tolto
  CHECK(!strcmp(ask("profile ac aggressive"), "ok\n") && !strcmp(ask("keep-awake off"), "ok\n") && !strcmp(ask("manual 60 0"), "ok\n"));
  wait_s(3);
  CHECK(md(0) == 1 && !strcmp(ask("auto"), "ok\n"));
  wait_s(3);
  stop = 1; pthread_join(th, NULL);
  CHECK(md(0) == 0 && md(1) == 0 && has("\"state\":\"stopped\"") && stat(RUN_DIR "/fancurve.sock", &sb) != 0);

  // 18. file di storia
  uint32_t next, count; uint8_t *b;
  if ((b = load_ring("temps-5s.ring", "FT5S", 48, 720, &next, &count))) {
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
    CHECK(mute >= 40);  // i 47 s di sensori muti del punto 7 ci sono tutti, non solo i primi 30
    CHECK(flags == 15 && gaps == 4 && maxlevel == 6);  // manuale, emergenza, sveglio e sensori muti visti; due stop come buchi
    float f[6]; memcpy(f, b + 32 + 8, 24);
    CHECK(f[0] == 50 && f[1] == 50 && f[2] == 50 && f[3] == 0 && f[5] == 0);
    printf("temps-5s: %u record\n", count);
  }
  if ((b = load_ring("temps-1m.ring", "FT1M", 48, 10080, &next, &count))) { CHECK(count >= 5 && count < 30); printf("temps-1m: %u record\n", count); }
  unsigned last_seq = 0;
  if ((b = load_ring("events.ring", "FTEV", 16, 4096, &next, &count))) {
    char seen[400] = ""; 
    for (uint32_t i = 0; i < count; i++) {
      const uint8_t *r = b + 32 + i * 16; double t; memcpy(&t, r, 8);
      CHECK(u32(r + 8) == i + 1 && t > 1.8e9 && r[12] < 8);
      snprintf(seen + strlen(seen), sizeof seen - strlen(seen), "%d", r[12]);
      if (i == 1) CHECK(r[12] == 1 && r[14] == 50);   // manual_on con la percentuale
      if (i == 0) CHECK(r[12] == 0 && r[14] == 4);    // profile con l'indice di aggressive
    }
    last_seq = count;
    printf("eventi: %s\n", seen);
    // profilo, manuale 50, (emergenza on, manuale spento dall'emergenza), emergenza off, manuale a tempo e scadenza, stop e risveglio...
    // ...e in fondo lo stop di un secondo e quello che non si vede (B02), prima dei profili del punto 16
    CHECK(!strncmp(seen, "0143005121671671672", 19) && strstr(seen, "1435674567670012"));
  }
  if ((b = load_ring("procs-1m.ring", "FTP1", 400, 10080, &next, &count))) {
    CHECK(count >= 5);
    float tw; memcpy(&tw, b + 32 + 12, 4);
    printf("procs-1m: %u record, primo: totale %.3f W, in testa \"%s\"\n", count, tw, (char *)b + 32 + 16);
  }
  printf("%d controlli, %d falliti; ultimo evento %u\n", checks, failures, last_seq);
  FILE *f = fopen(RUN_DIR "/last_seq", "w"); fprintf(f, "%u\n", last_seq); fclose(f);
  return failures != 0;
}
