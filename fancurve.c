// fancurve: lascia le ventole in automatico finché il chip è tiepido e le alza prima di Apple quando scalda,
// a piccoli passi. Obiettivo: chip più fresco di quanto lo tenga Apple con i giri più bassi possibili;
// il massimo solo sotto carico pesante e prolungato. Nel dubbio, più rumoroso.
//
//   sudo ./install.sh        compila, prova e installa come servizio che parte all'avvio
//   sudo ./uninstall.sh      lo toglie e rimette le ventole in automatico
//   sudo ./fancurve          a mano, finché non lo fermi (Ctrl-C o Ctrl-Z); --log FILE per scrivere su file.
//                            Se il servizio è già attivo esce: due copie litigherebbero sulle ventole.
//   ./fancurve               senza sudo: legge e dice cosa farebbe, senza scrivere niente
//   cc -DTEST -o fancurve-test fancurve.c && ./fancurve-test     prova la logica
//
// Temperatura usata: la più alta tra i sensori del chip (core CPU, GPU, punti caldi del SoC), in media
// mobile su ~30 s. Curva: <68 °C automatico Apple · 68-75 2500 · 75-82 3200 · 82-88 4000 · 88-94 4800 ·
// da 94 massimo.
// Sale subito; scende solo quando la media è sotto la soglia di almeno 4 °C per 3 minuti di fila.
// Mai sotto Apple: se in automatico Apple fa già girare una ventola almeno quanto la curva, resta a lui. (Una volta
// in manuale la curva non vede più cosa vorrebbe Apple: da lì in poi conta solo la curva.)
// Emergenza: se la lettura istantanea resta ≥105 °C per due letture di fila, massimo finché non scende sotto 100.
// Se i sensori non rispondono (o non risponde più di un quarto) per 3 letture di fila: massimo finché non tornano.
// Partenza e risveglio (più di 30 s senza letture): 5 letture a 1 s, e il livello viene dalla loro media; nel
// frattempo il livello può solo scendere, così un picco del risveglio non accende le ventole. Dopo una pausa più
// breve la lettura nuova pesa in proporzione al tempo passato.
// Prima che il Mac vada in stop ridà le ventole ad Apple, così non girano in borsa.
// Quando si ferma rimette le ventole in automatico. Se l'SMC non lo accetta, ne mette il target al massimo.
#include <math.h>
#include <stdio.h>
#include <string.h>

static const float THRESH[] = {68, 75, 82, 88, 94};
static const float RPM[] = {0, 2500, 3200, 4000, 4800, -1};  // 0 = automatico Apple, -1 = massimo della ventola
enum { NLEVELS = 6, LEVEL_MAX = NLEVELS, HYST = 4, HOLD = 180, GAP = 30, MAX_FAILS = 3, HOT_READS = 2, WARM = 5 };
static const float EMERG_ON = 105, EMERG_OFF = 100;

// Sensori del chip: core CPU (Tp), GPU (Tg), memoria e fabric del SoC (Tm, Tf), punti caldi (TPD, TCM, TVD, TVV).
// Restano fuori le chiavi TVM*, TVm*, TVS* e simili: non sono sensori, a riposo stanno ferme su valori tondi (40, 61 °C).
int is_chip_sensor(const char *k) {
  static const char *prefixes[] = {"Tp", "Tg", "Tm", "Tf", "TPD", "TCM", "TVD", "TVV"};
  for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
    if (!strncmp(k, prefixes[i], strlen(prefixes[i]))) return 1;
  return 0;
}

static int level_for(float t) {
  int l = 0;
  while (l < NLEVELS - 1 && t >= THRESH[l]) l++;
  return l;
}

// Livello nuovo dato quello attuale: sale subito, scende con isteresi.
int next_level(int cur, float t) {
  int up = level_for(t), down = level_for(t + HYST);
  if (up > cur) return up;
  if (down < cur) return down;
  return cur;
}

// Come next_level, ma scende solo se il livello più basso resta valido per HOLD secondi di fila.
// *low_since è l'istante della prima richiesta di scendere (0 = nessuna).
int held_level(int cur, float t, double now, double *low_since) {
  int cand = next_level(cur, t);
  if (cand >= cur) { *low_since = 0; return cand; }
  if (*low_since == 0) *low_since = now;
  if (now - *low_since >= HOLD) { *low_since = 0; return cand; }
  return cur;
}

// Media mobile esponenziale su circa 30 s. Con un campione ogni 5 s quello nuovo pesa 1/6; se dall'ultimo
// sono passati dt secondi (pausa, letture fallite) pesa quanto avrebbero pesato i campioni mancati.
float smooth(float avg, float t, double dt) { return avg + (t - avg) * (1 - powf(5.0f / 6.0f, (float)(dt / 5))); }

typedef struct {
  int level;         // livello della curva, 0..NLEVELS-1
  float avg;         // media mobile (valida finita la ripartenza)
  double low_since;  // per l'attesa prima di scendere
  double last;       // istante dell'ultima lettura buona (orologio monotono, conta anche durante lo stop)
  int warm;          // letture raccolte dall'ultima ripartenza; da WARM in poi la media è pronta
  float wsum;        // somma di quelle letture
  int hot;           // letture di fila sopra EMERG_ON
  int emergency;     // 1 = massimo per temperatura
  int fails;         // letture fallite di fila
} State;

// Partenza: livello 0 (automatico Apple) finché la ripartenza non ha le sue WARM letture.
void start(State *s, double now) { memset(s, 0, sizeof *s); s->last = now; }

// 1 mentre raccoglie le letture della ripartenza: il ciclo legge ogni secondo invece che ogni 5.
int warming(const State *s) { return s->warm < WARM; }

// Un passo per lettura. t = temperatura più alta letta ora (< 0 se i sensori non hanno risposto).
// Ritorna il livello da applicare: 0..NLEVELS-1, oppure LEVEL_MAX per il massimo.
int step(State *s, float t, double now) {
  if (t < 0) {
    if (++s->fails >= MAX_FAILS) return LEVEL_MAX;
    return s->emergency ? LEVEL_MAX : s->level;
  }
  s->fails = 0;
  if (now - s->last > GAP) { s->warm = 0; s->wsum = 0; }  // risveglio, o un lungo buco di letture: si riparte
  if (s->warm < WARM) {
    // Ripartenza: il livello viene dalla media delle prime WARM letture. Intanto può solo scendere: un picco
    // non accende le ventole, e se il chip si è raffreddato durante lo stop si torna subito giù.
    s->wsum += t; s->warm++;
    int l = level_for(s->wsum / s->warm);
    if (s->warm == WARM) { s->avg = s->wsum / WARM; s->level = l; s->low_since = 0; }
    else if (l < s->level) s->level = l;
  } else {
    s->avg = smooth(s->avg, t, now - s->last);
    s->level = held_level(s->level, s->avg, now, &s->low_since);
  }
  s->last = now;
  if (t >= EMERG_ON) { if (++s->hot >= HOT_READS) s->emergency = 1; }
  else { s->hot = 0; if (t < EMERG_OFF) s->emergency = 0; }
  return s->emergency ? LEVEL_MAX : s->level;
}

#ifdef TEST
#include <assert.h>

static int run(State *s, float t, int n, double *now) {  // n letture a 5 s alla stessa temperatura
  int l = 0;
  for (int i = 0; i < n; i++) { *now += 5; l = step(s, t, *now); }
  return l;
}
static int warm_up(State *s, float t, double *now) {  // le WARM letture a 1 s di una ripartenza
  int l = 0;
  for (int i = 0; i < WARM; i++) { *now += 1; l = step(s, t, *now); }
  return l;
}

int main(void) {
  // sensori
  assert(is_chip_sensor("Tp00") && is_chip_sensor("TPD0") && is_chip_sensor("TCMb") && is_chip_sensor("TVD0"));
  assert(!is_chip_sensor("TVMX") && !is_chip_sensor("TVmS") && !is_chip_sensor("TVS1") && !is_chip_sensor("TaLP"));

  // curva e isteresi; il livello più alto è il massimo
  assert(RPM[0] == 0 && RPM[NLEVELS - 1] < 0);
  assert(next_level(0, 50) == 0 && next_level(0, 69) == 1 && next_level(0, 99) == NLEVELS - 1);
  assert(next_level(2, 73) == 2);   // 73 < 75 ma non di 4 gradi: resta
  assert(next_level(2, 70) == 1);   // 70 + 4 < 75: scende
  assert(next_level(3, 40) == 0);   // raffreddato del tutto: automatico in un colpo
  double ls = 0;
  assert(held_level(2, 57, 100, &ls) == 2 && held_level(2, 57, 250, &ls) == 2);  // attende 3 minuti
  assert(held_level(2, 77, 260, &ls) == 2 && ls == 0);                           // risale: l'attesa riparte
  assert(held_level(2, 57, 270, &ls) == 2 && held_level(2, 57, 450, &ls) == 0);
  assert(smooth(60, 90, 5) < 66);   // un picco di 5 s sposta poco la media
  assert(smooth(70, 100, 20) > 84); // dopo 20 s senza letture quella nuova pesa di più (sarebbe 75 con 1/6)

  State s; double now = 1000;
  // partenza con un picco (91 °C) e poi chip tiepido: resta in automatico, la media delle 5 letture è 58
  start(&s, now);
  float spike[] = {91, 50, 50, 50, 50};
  for (int i = 0; i < WARM; i++) { assert(warming(&s)); assert(step(&s, spike[i], now += 1) == 0); }
  assert(!warming(&s) && s.avg > 58 && s.avg < 59);
  // a 99 °C prolungati la curva arriva da sola al massimo
  assert(run(&s, 99, 30, &now) == NLEVELS - 1);
  // l'emergenza vale anche durante la partenza: 106 due volte di fila -> massimo subito
  start(&s, now);
  assert(step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0);
  assert(step(&s, 106, now += 1) == 0 && step(&s, 106, now += 1) == LEVEL_MAX);
  // partenza con il chip caldo: alla quinta lettura il livello giusto, senza isteresi né attese
  start(&s, now);
  assert(warm_up(&s, 85, &now) == 3);
  // emergenza su picchi veri: da tiepido (60), un solo picco a 106 non basta, due di fila sì;
  // tra 100 e 105 resta il massimo; sotto 100 si torna alla curva (qui 3200) senza attese
  now += 3600; start(&s, now);
  assert(warm_up(&s, 60, &now) == 0);
  assert(step(&s, 106, now += 5) == 0);
  assert(step(&s, 106, now += 5) == LEVEL_MAX);
  assert(step(&s, 102, now += 5) == LEVEL_MAX);
  assert(step(&s, 98, now += 5) == 2);
  // sensori muti: 2 letture si tiene il livello, alla terza massimo; quando tornano niente attesa di 3 minuti
  assert(step(&s, -1, now += 5) == 2 && step(&s, -1, now += 5) == 2);
  assert(step(&s, -1, now += 5) == LEVEL_MAX);
  assert(step(&s, 80, now += 5) == 2);
  // risveglio con il chip freddo: giù subito alla prima lettura, poi la media delle 5
  now += 3600;
  assert(step(&s, 45, now) == 0 && warming(&s));
  for (int i = 0; i < WARM - 1; i++) assert(step(&s, 45, now += 1) == 0);
  assert(!warming(&s));
  // risveglio con un picco (80 °C) e il chip freddo: le ventole non partono
  now += 3600;
  float wake[] = {80, 45, 45, 45, 45};
  for (int i = 0; i < WARM; i++) assert(step(&s, wake[i], now += 1) == 0);
  // risveglio con il chip ancora caldo: tiene il livello di prima (4000) e alla quinta lettura sale a 4800
  start(&s, now); warm_up(&s, 85, &now);
  now += 3600;
  for (int i = 0; i < WARM - 1; i++) assert(step(&s, 90, now += 1) == 3);
  assert(step(&s, 90, now += 1) == 4);
  // partenza senza sensori: alla terza lettura fallita, massimo
  start(&s, now);
  assert(step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == LEVEL_MAX);
  printf("ok\n");
  return 0;
}

#else

#include "smc.h"
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double mono(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }

// Log su stdout, oppure su file (--log) che a 1 MB viene spostato in .old.
static const char *log_path;
static void logf_(const char *fmt, ...) {
  FILE *out = stdout;
  if (log_path) {
    struct stat st;
    if (stat(log_path, &st) == 0 && st.st_size > (1 << 20)) {
      char old[1024]; snprintf(old, sizeof old, "%s.old", log_path); rename(log_path, old);
    }
    if (!(out = fopen(log_path, "a"))) out = stderr;
  }
  char ts[20]; time_t now = time(NULL); strftime(ts, sizeof ts, "%d/%m %H:%M:%S", localtime(&now));
  fprintf(out, "%s ", ts);
  va_list ap; va_start(ap, fmt); vfprintf(out, fmt, ap); va_end(ap);
  fputc('\n', out);
  if (out == stdout) fflush(out); else if (out != stderr) fclose(out);
}

static volatile sig_atomic_t stop;
static void on_signal(int sig) { (void)sig; stop = 1; }

// Chiavi dei sensori del chip, raccolte scorrendo tutte le chiavi dell'SMC. Se qualche chiave non risponde la
// scansione è incompleta (scan_complete = 0) e il ciclo la ripete ogni minuto; la lista nuova prende il posto
// della vecchia solo se è completa o più lunga, così un errore di passaggio non toglie per sempre un sensore.
static uint32_t *tkeys; static int ntkeys, scan_complete;
static void collect_tkeys(void) {
  int n = smc_key_count();
  if (n <= 0 || n > 100000) return;  // #KEY assurdo: meglio riprovare che scorrere milioni di chiavi
  uint32_t *keys = malloc(sizeof *keys * (size_t)n);
  if (!keys) return;
  int found = 0, errors = 0;
  for (int i = 0; i < n; i++) {
    uint32_t key; char k[5]; SMCKeyInfo ki;
    if (smc_key_at((uint32_t)i, &key)) { errors++; continue; }
    smc_name(key, k);
    if (!is_chip_sensor(k)) continue;
    if (smc_info(key, &ki)) { errors++; continue; }
    if (ki.dataType == smc_key("flt ")) keys[found++] = key;
  }
  if (!errors || found > ntkeys) { free(tkeys); tkeys = keys; ntkeys = found; } else free(keys);
  scan_complete = !errors;
}
// Temperatura più alta tra i valori plausibili (10-130 °C). -1 se non legge niente, o se più di un quarto dei
// sensori non risponde: i più caldi potrebbero essere proprio quelli muti.
static float max_temp(char which[5]) {
  float m = -1; int bad = 0;
  for (int i = 0; i < ntkeys; i++) {
    float x;
    if (smc_float_key(tkeys[i], &x)) { bad++; continue; }
    if (!(x > 10 && x < 130) || x <= m) continue;
    m = x; smc_name(tkeys[i], which);
  }
  return bad * 4 > ntkeys ? -1 : m;
}

static int nfans;
// Porta la ventola al livello; 1 se ha scritto, 0 se era già a posto, -1 se non ci è riuscita.
// *by_apple = 1 se la ventola resta ad Apple perché in automatico gira già almeno quanto la curva.
static int apply(int f, int level, int *by_apple) {
  if (level < LEVEL_MAX && RPM[level] == 0) {
    if (fan_mode(f) == 0) return 0;
    return fan_release(f) ? -1 : 1;
  }
  float want, tg;
  if (fan_clamp(f, level == LEVEL_MAX || RPM[level] < 0 ? 1e9f : RPM[level], &want)) {
    fan_release(f);  // limiti della ventola non leggibili: meglio ridare il controllo ad Apple
    return -1;
  }
  int mode = fan_mode(f);
  if (!fan_value(f, "Tg", &tg)) {
    if (mode == 1 && fabsf(tg - want) < 50) return 0;
    if (mode == 0 && tg >= want - 50) { *by_apple = 1; return 0; }  // nel dubbio, più rumoroso: resta ad Apple
  }
  return fan_manual(f, want) ? -1 : 1;
}

static void describe(char *buf, size_t n, int level, const State *s) {
  if (level == LEVEL_MAX) snprintf(buf, n, "massimo (%s)", s->fails >= MAX_FAILS ? "sensori non leggibili" : "emergenza");
  else if (RPM[level] == 0) snprintf(buf, n, "automatico");
  else if (RPM[level] < 0) snprintf(buf, n, "massimo (carico pesante)");
  else snprintf(buf, n, "%.0f giri", RPM[level]);
}

static const char *mode_name(int f) {
  int m = fan_mode(f);
  return m == 0 ? "in automatico" : m == 1 ? "in MANUALE" : "in uno stato non leggibile";
}

// --- Stop del Mac --------------------------------------------------------------------------------------------
// Le notifiche di stop arrivano su un'altra coda: smc_lock impedisce che il ciclo e la notifica scrivano insieme.
// Da "sto per dormire" al risveglio (asleep = 1) il ciclo non tocca le ventole, così un ultimo giro prima dello
// stop non le rimette in manuale. Se la notifica del risveglio non arrivasse (per esempio in un DarkWake), il ciclo
// riprende da solo dopo 60 s: l'orologio monotono conta anche il tempo passato in stop.
static pthread_mutex_t smc_lock = PTHREAD_MUTEX_INITIALIZER;
static io_connect_t pm_root;
static int asleep;
static double asleep_since;

static void on_power(void *ref, io_service_t svc, uint32_t msg, void *arg) {
  (void)ref; (void)svc;
  if (msg == kIOMessageCanSystemSleep) {
    IOAllowPowerChange(pm_root, (intptr_t)arg);
  } else if (msg == kIOMessageSystemWillSleep) {
    pthread_mutex_lock(&smc_lock);
    asleep = 1; asleep_since = mono();
    int ok = 1;
    for (int f = 0; f < nfans; f++) if (fan_release(f)) ok = 0;
    logf_(ok ? "il Mac va in stop: ventole ad Apple" : "il Mac va in stop: NON sono riuscito a ridare tutte le ventole ad Apple");
    pthread_mutex_unlock(&smc_lock);
    IOAllowPowerChange(pm_root, (intptr_t)arg);  // dopo: lo stop aspetta che le ventole siano state ridate
  } else if (msg == kIOMessageSystemHasPoweredOn) {
    pthread_mutex_lock(&smc_lock);
    if (asleep) { asleep = 0; logf_("risveglio"); }
    pthread_mutex_unlock(&smc_lock);
  }
}

// --- Ciclo ----------------------------------------------------------------------------------------------------
static State s;
static char which[5] = "----";
static int last_level = -1, last_err[FAN_MAX_COUNT], dead, was_warming = 1;
static double last_log, last_scan;

// Un giro: legge, decide, comanda le ventole, scrive il log. -1 se la connessione all'SMC non si riapre.
static int cycle(void) {
  double now = mono();
  if (ntkeys == 0 || (!scan_complete && now - last_scan >= 60)) {
    int before = ntkeys;
    collect_tkeys(); last_scan = now;
    if (ntkeys != before) logf_("sensori del chip: %d%s", ntkeys, scan_complete ? "" : " (scansione ancora incompleta)");
  }
  float t = max_temp(which);
  int level = step(&s, t, now);
  int changed = 0, all_bad = t < 0, by_apple = 0;
  for (int f = 0; f < nfans; f++) {
    int r = apply(f, level, &by_apple);
    int err = r < 0;
    if (err && !last_err[f]) logf_("ventola %d: scrittura non riuscita, ora è %s", f, mode_name(f));
    if (!err && last_err[f]) logf_("ventola %d: di nuovo comandata", f);
    last_err[f] = err;
    changed |= r > 0;
    if (!err) all_bad = 0;
  }
  // Un minuto senza riuscire né a leggere né a scrivere: la connessione all'SMC potrebbe essere morta.
  // La riapre; se non si riapre esce con errore e launchd lo rilancia.
  if (!all_bad) dead = 0;
  else if (++dead >= 12) {
    logf_("l'SMC non risponde da un minuto: riapro la connessione");
    IOServiceClose(smc_conn);
    if (smc_open()) { logf_("AppleSMC non riapribile: esco, launchd mi rilancia"); return -1; }
    dead = 0;
  }
  int warmed = was_warming && !warming(&s);
  was_warming = warming(&s);
  if (level != last_level || changed || warmed || now - last_log >= 300) {  // a ogni cambio e comunque ogni 5 minuti
    float a0 = -1, a1 = -1; fan_value(0, "Ac", &a0); if (nfans > 1) fan_value(1, "Ac", &a1);
    char avg[32], reading[40], desc[64];
    if (warming(&s)) snprintf(avg, sizeof avg, "media in calcolo");
    else snprintf(avg, sizeof avg, "media %.1f °C", s.avg);
    if (t < 0) snprintf(reading, sizeof reading, "sensori non leggibili");
    else snprintf(reading, sizeof reading, "lettura %.1f °C (%s)", t, which);
    describe(desc, sizeof desc, level, &s);
    logf_("%s, %s -> %s, giri %.0f/%.0f%s%s", avg, reading, desc, a0, a1,
          by_apple ? " (Apple le tiene più alte: restano a lui)" : "", changed ? " (scritto)" : "");
    last_level = level; last_log = now;
  }
  return 0;
}

int main(int argc, char **argv) {
  // Un log scritto su una pipe chiusa (| tee) non deve uccidere il programma con le ventole in manuale.
  signal(SIGPIPE, SIG_IGN);
  // Con i privilegi, ogni modo di fermarlo passa dal ritorno all'automatico. Ctrl-Z (SIGTSTP) lo ferma invece
  // di sospenderlo: sospeso lascerebbe le ventole in manuale senza nessuno che le comanda.
  if (geteuid() == 0) {
    int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP};
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) signal(sigs[i], on_signal);
  }
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "--log") && i + 1 < argc) log_path = argv[++i];
  if (smc_open()) { logf_("AppleSMC non apribile"); return 1; }
  nfans = fan_count();
  // Uscendo con errore launchd lo rilancia: se l'SMC all'avvio non era pronto, riprova da solo.
  if (nfans <= 0) { logf_(nfans < 0 ? "numero di ventole non leggibile" : "nessuna ventola trovata (FNum = 0)"); return 1; }
  collect_tkeys();

  if (geteuid() != 0) {  // prova senza privilegi: stessa partenza del servizio, nessuna scrittura
    start(&s, mono());
    int level = 0;
    for (int i = 0; i < WARM; i++) { if (i) sleep(1); level = step(&s, max_temp(which), mono()); }
    char desc[64], avg[40];
    describe(desc, sizeof desc, level, &s);
    if (warming(&s)) snprintf(avg, sizeof avg, "sensori non leggibili");
    else snprintf(avg, sizeof avg, "media di %d letture %.1f °C", WARM, s.avg);
    printf("senza sudo: %d ventole, %d sensori del chip%s, %s (più caldo: %s) -> partirei da: %s\n",
           nfans, ntkeys, scan_complete ? "" : " (scansione incompleta)", avg, which, desc);
    return 0;
  }

  // Una copia sola: il servizio e una copia lanciata a mano si contenderebbero le ventole ogni 5 s.
  // Esce con errore, così launchd riprova ogni 10 s e prende il posto della copia a mano quando finisce.
  int lock = open("/var/run/fancurve.lock", O_RDWR | O_CREAT, 0644);
  if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
    logf_("c'è già un fancurve in funzione (il servizio o una copia lanciata a mano): esco");
    return 1;
  }

  IONotificationPortRef port = NULL; io_object_t notifier;
  pm_root = IORegisterForSystemPower(NULL, &port, on_power, &notifier);
  if (pm_root) IONotificationPortSetDispatchQueue(port, dispatch_queue_create("fancurve.power", NULL));

  start(&s, mono()); last_scan = mono();
  logf_("avvio: %d ventole, %d sensori del chip%s%s", nfans, ntkeys,
        scan_complete ? "" : " (scansione incompleta, riprovo ogni minuto)",
        pm_root ? "" : "; notifiche di stop NON disponibili: durante lo stop le ventole restano come sono");

  while (!stop) {
    pthread_mutex_lock(&smc_lock);
    if (asleep && mono() - asleep_since > 60) { asleep = 0; logf_("risveglio (senza notifica): riprendo"); }
    int rc = asleep ? 0 : cycle();
    pthread_mutex_unlock(&smc_lock);
    if (rc) return 1;
    int pause = warming(&s) ? 1 : 5;  // durante la ripartenza una lettura al secondo
    for (int i = 0; i < pause && !stop; i++) sleep(1);
  }

  // Fermato: l'automatico di Apple funziona (provato il 2 dic), quindi gli ridà il controllo.
  pthread_mutex_lock(&smc_lock);
  int ok = 1;
  for (int f = 0; f < nfans; f++)
    if (fan_release(f)) { ok = 0; logf_("ventola %d: NON sono riuscito a rimetterla in automatico, ora è %s", f, mode_name(f)); }
  logf_(ok ? "fermato: ventole in automatico" : "fermato con errori: controlla con 'fans'");
  pthread_mutex_unlock(&smc_lock);
  return ok ? 0 : 1;
}
#endif
