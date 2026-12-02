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

typedef struct { char name[5], type[5]; int size; uint8_t b[4]; } Key;
static Key keys[] = {
  {"#KEY", "ui32", 4, {0, 0, 0, 0}}, {"FNum", "ui8 ", 1, {2}},
  {"F0Ac", "flt ", 4, {0}}, {"F0Tg", "flt ", 4, {0}}, {"F0Mn", "flt ", 4, {0}}, {"F0Mx", "flt ", 4, {0}}, {"F0md", "ui8 ", 1, {0}},
  {"F1Ac", "flt ", 4, {0}}, {"F1Tg", "flt ", 4, {0}}, {"F1Mn", "flt ", 4, {0}}, {"F1Mx", "flt ", 4, {0}}, {"F1md", "ui8 ", 1, {0}},
  {"Tp01", "flt ", 4, {0}}, {"Tp05", "flt ", 4, {0}}, {"Tg0f", "flt ", 4, {0}}, {"TVD0", "flt ", 4, {0}}, {"TCMb", "flt ", 4, {0}},
  {"TVMX", "flt ", 4, {0}}, {"TaLP", "flt ", 4, {0}},
};
enum { NKEYS = sizeof keys / sizeof *keys };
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

static int sim_smc(const void *vin, void *vout) {
  const SMCKeyData *in = vin; SMCKeyData *out = vout;
  memset(out, 0, sizeof *out);
  if (in->data8 == SMC_KEY_AT) {
    if (in->data32 >= NKEYS) { out->result = 0x84; return 0; }
    out->key = k32(keys[in->data32].name);
    return 0;
  }
  Key *k = NULL;
  for (int i = 0; i < NKEYS; i++) if (k32(keys[i].name) == in->key) k = &keys[i];
  if (!k) { out->result = 0x84; return 0; }
  if (in->data8 == SMC_INFO) { out->keyInfo.dataSize = (uint32_t)k->size; out->keyInfo.dataType = k32(k->type); return 0; }
  if (in->data8 == SMC_READ) {
    if (k->name[0] == 'T') { if (sim_fail) { out->result = 1; return 0; } float t = sim_temp; memcpy(out->bytes, &t, 4); return 0; }
    if (!strcmp(k->name, "#KEY")) { out->bytes[3] = NKEYS; return 0; }
    if (k->name[0] == 'F' && k->name[2] == 'A') { char tg[5]; snprintf(tg, 5, "F%cTg", k->name[1]); memcpy(out->bytes, key_named(tg)->b, 4); return 0; }
    memcpy(out->bytes, k->b, (size_t)k->size);
    return 0;
  }
  if (in->data8 == SMC_WRITE) {
    sim_smc_writes++;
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

int main(int argc, char **argv) {
  int second = argc > 1;
  pthread_t th; struct stat sb;
  sim_virtual = 1;
  sim_peer = getuid();
  setf("F0Mn", 1200); setf("F0Mx", 5700); setf("F1Mn", 1300); setf("F1Mx", 6100);
  setvbuf(stdout, NULL, _IOLBF, 0);
  pthread_create(&th, NULL, daemon_thread, RUN_DIR "/fancurve.log");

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
