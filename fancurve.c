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
// Se i sensori non rispondono (o più di un quarto non risponde o dà valori assurdi) per 3 letture di fila: massimo
// finché non tornano.
// Partenza e risveglio (più di 30 s senza letture): 5 letture a 1 s, e il livello viene dalla loro media; nel
// frattempo resta al più quello di prima dello stop, e scende solo se anche la lettura più alta lo permette: un picco
// del risveglio non accende le ventole, una sola lettura bassa non le spegne. Dopo 10 s chiude comunque con le
// letture che ha. Dopo una pausa più breve la lettura nuova pesa in proporzione al tempo passato.
// Prima che il Mac vada in stop ridà le ventole ad Apple, così non girano in borsa. Al risveglio, anche in DarkWake
// (che non manda notifiche), riprende entro un secondo.
// Quando si ferma rimette le ventole in automatico. Se l'SMC non lo accetta, ne mette il target al massimo.
#include "smc.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static const float THRESH[] = {68, 75, 82, 88, 94};
static const float RPM[] = {0, 2500, 3200, 4000, 4800, -1};  // 0 = automatico Apple, -1 = massimo della ventola
enum { NLEVELS = 6, LEVEL_MAX = NLEVELS, HYST = 4, HOLD = 180, GAP = 30, MAX_FAILS = 3, HOT_READS = 2, WARM = 5,
       WARM_MAX_S = 10 };
static const float EMERG_ON = 105, EMERG_OFF = 100;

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
  float wsum, wmax;  // somma e massimo di quelle letture
  int wfrom;         // livello all'inizio della ripartenza: durante la ripartenza non si va sopra
  double wstart;     // istante della prima lettura della ripartenza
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
    s->low_since = 0;  // un buco di letture interrompe i 3 minuti prima di scendere; la serie dei 105 °C invece resta
    if (++s->fails >= MAX_FAILS) return LEVEL_MAX;
    return s->emergency ? LEVEL_MAX : s->level;
  }
  s->fails = 0;
  if (now - s->last > GAP) {  // risveglio, o un lungo buco di letture: si riparte
    s->warm = 0; s->wsum = 0; s->wmax = 0; s->wfrom = s->level; s->hot = 0;
  }
  if (s->warm < WARM) {
    // Ripartenza: il livello viene dalla media delle prime WARM letture. Intanto resta al più quello di prima
    // (un picco del risveglio non accende le ventole) e scende solo quanto permette la lettura più alta (se il chip
    // si è raffreddato durante lo stop si torna subito giù, ma una sola lettura bassa non spegne le ventole).
    if (s->warm == 0) s->wstart = now;
    s->wsum += t; s->warm++;
    if (t > s->wmax) s->wmax = t;
    if (s->warm == WARM || now - s->wstart >= WARM_MAX_S) {  // letture intermittenti: non si aspetta all'infinito
      s->avg = s->wsum / s->warm; s->level = level_for(s->avg); s->low_since = 0; s->warm = WARM;
    } else {
      int l = level_for(s->wmax);
      s->level = l < s->wfrom ? l : s->wfrom;
    }
  } else {
    s->avg = smooth(s->avg, t, now - s->last);
    s->level = held_level(s->level, s->avg, now, &s->low_since);
  }
  s->last = now;
  if (t >= EMERG_ON) { if (++s->hot >= HOT_READS) s->emergency = 1; }
  else { s->hot = 0; if (t < EMERG_OFF) s->emergency = 0; }
  return s->emergency ? LEVEL_MAX : s->level;
}

// Cosa fare di una ventola in modalità mode (0 auto, 1 manuale, -1 non letta) con target tg, se la curva vuole want:
// 0 = è già a posto, 2 = resta ad Apple, che in automatico la fa già girare almeno quanto la curva (nel dubbio,
// più rumoroso), 1 = va scritto. Un target non leggibile (NaN, infinito) non prova niente: si scrive.
int fan_decision(int mode, float tg, float want) {
  if (!isfinite(tg)) return 1;
  if (mode == 1 && fabsf(tg - want) <= 50) return 0;
  if (mode == 0 && tg >= want - 50) return 2;
  return 1;
}

// Lettura dei sensori, un valore alla volta: tiene il più caldo tra quelli plausibili (10-130 °C). Un sensore che
// non risponde o dà un valore assurdo conta come guasto; con più di un quarto di guasti la lettura fallisce (-1):
// i più caldi potrebbero essere proprio quelli.
typedef struct { float max; int idx, bad, n; } Reading;
static const Reading READING_START = {-1, -1, 0, 0};
void reading_add(Reading *r, int ok, float x, int i) {
  r->n++;
  if (!ok || !(x > 10 && x < 130)) { r->bad++; return; }
  if (x > r->max) { r->max = x; r->idx = i; }
}
float reading_result(const Reading *r) { return r->n == 0 || r->bad * 4 > r->n ? -1 : r->max; }

// Lista dei sensori dopo una scansione: quelli trovati ora e, se la scansione ha avuto errori, anche quelli della
// lista vecchia che questa volta mancano, così un errore di passaggio non toglie un sensore. out: nnew + nold posti.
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

// Stato per l'app Fan Monitor, in JSON su una riga (chi lo legge: app/Sources/FanMonitor/FancurveStatus.swift). state: "running", "asleep",
// "stopped"; level: quello applicato (LEVEL_MAX = massimo di sicurezza); t < 0: lettura fallita. Ritorna la
// lunghezza, -1 se buf è troppo piccolo (ne bastano 2 KB).
#define ADD(...) do { int w_ = snprintf(buf + len, n - len, __VA_ARGS__); \
                      if (w_ < 0 || (size_t)w_ >= n - len) return -1; len += (size_t)w_; } while (0)
int status_json(char *buf, size_t n, const State *s, const char *state, int level, float t, const char *sensor,
                double now, double wall, int pid, int nfans, const int *by_apple, const int *error) {
  size_t len = 0;
  char key[5] = "";
  for (int i = 0; t >= 0 && sensor && i < 4 && sensor[i]; i++) {  // chiave SMC: solo lettere e cifre nel JSON
    key[i] = (sensor[i] >= '0' && sensor[i] <= '9') || ((sensor[i] | 32) >= 'a' && (sensor[i] | 32) <= 'z') ? sensor[i] : '?';
    key[i + 1] = 0;
  }
  int max = level == LEVEL_MAX, warm = warming(s), waiting = !warm && s->low_since > 0;
  ADD("{\"version\":1,\"pid\":%d,\"updated\":%.1f,\"state\":\"%s\",\"warming\":%s,\"warm_readings\":%d,",
      pid, wall, state, warm ? "true" : "false", s->warm);
  if (warm) ADD("\"average\":null,"); else ADD("\"average\":%.1f,", s->avg);
  if (t < 0) ADD("\"reading\":null,"); else ADD("\"reading\":%.1f,", t);
  ADD("\"sensor\":\"%s\",\"failed_readings\":%d,\"level\":%d,\"curve_level\":%d,\"target_rpm\":%.0f,\"reason\":\"%s\",",
      key, s->fails, level, s->level, max ? -1 : RPM[level],
      !max ? "curve" : s->fails >= MAX_FAILS ? "sensors" : "emergency");
  if (waiting) {
    double left = HOLD - (now - s->low_since);
    ADD("\"down_in\":%.0f,\"down_to_rpm\":%.0f,", left > 0 ? left : 0, RPM[next_level(s->level, s->avg)]);
  } else ADD("\"down_in\":null,\"down_to_rpm\":null,");
  ADD("\"curve\":{\"thresholds\":[");
  for (int i = 0; i < NLEVELS - 1; i++) ADD("%s%.0f", i ? "," : "", THRESH[i]);
  ADD("],\"rpm\":[");
  for (int i = 0; i < NLEVELS; i++) ADD("%s%.0f", i ? "," : "", RPM[i]);
  ADD("],\"hysteresis\":%d,\"hold\":%d,\"emergency_on\":%.0f,\"emergency_off\":%.0f},\"fans\":[",
      HYST, HOLD, EMERG_ON, EMERG_OFF);
  for (int f = 0; f < nfans; f++)
    ADD("%s{\"by_apple\":%s,\"error\":%s}", f ? "," : "", by_apple[f] ? "true" : "false", error[f] ? "true" : "false");
  ADD("]}\n");
  return (int)len;
}
#undef ADD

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
  // risveglio caldo con una prima lettura bassa: un secondo ad Apple, poi di nuovo il livello di prima (4000), e
  // alla quinta lettura quello della media (88.4 -> 4800)
  start(&s, now); warm_up(&s, 85, &now); now += 3600;
  float low_first[] = {62, 95, 95, 95, 95}; int want_low_first[] = {0, 3, 3, 3, 4};
  for (int i = 0; i < WARM; i++) assert(step(&s, low_first[i], now += 1) == want_low_first[i]);
  // a fine ripartenza conta la media delle 5 letture, non l'ultima (60) né il livello di prima (4000): 88 -> 4800
  start(&s, now); warm_up(&s, 85, &now); now += 3600;
  float last_low[] = {95, 95, 95, 95, 60};
  for (int i = 0; i < WARM; i++) step(&s, last_low[i], now += 1);
  assert(s.level == 4);
  // letture intermittenti durante la ripartenza: dopo 10 s chiude con quelle che ha
  start(&s, now); warm_up(&s, 85, &now); now += 3600;
  assert(step(&s, 90, now += 1) == 3 && step(&s, -1, now += 1) == 3 && step(&s, -1, now += 5) == 3);
  assert(step(&s, 90, now += 5) == 4 && !warming(&s));
  // una lettura fallita in mezzo non interrompe la serie dei 105 °C
  start(&s, now); warm_up(&s, 60, &now);
  assert(step(&s, 106, now += 5) == 0 && step(&s, -1, now += 5) == 0 && step(&s, 106, now += 5) == LEVEL_MAX);

  // ventola: resta ad Apple solo se in automatico gira già almeno quanto la curva
  assert(fan_decision(0, 4800, 2500) == 2 && fan_decision(0, 2460, 2500) == 2);
  assert(fan_decision(0, 0, 2500) == 1 && fan_decision(-1, 4800, 2500) == 1);
  assert(fan_decision(0, NAN, 2500) == 1 && fan_decision(0, INFINITY, 2500) == 1);
  assert(fan_decision(1, 2550, 2500) == 0 && fan_decision(1, 3200, 2500) == 1);
  // lettura dei sensori: valori assurdi e sensori muti contano come guasti; oltre un quarto, lettura fallita
  Reading r = READING_START;
  for (int i = 0; i < 137; i++) reading_add(&r, 1, 50 + i % 7, i);
  reading_add(&r, 1, 0, 137);  // TfCB su questo Mac sta fisso a 0
  assert(reading_result(&r) == 56 && r.bad == 1);
  r = READING_START;
  reading_add(&r, 1, 80, 0); reading_add(&r, 1, 90, 1); reading_add(&r, 0, 0, 2); reading_add(&r, 1, NAN, 3);
  assert(reading_result(&r) == -1);
  r = READING_START;
  assert(reading_result(&r) == -1);
  // scansione dei sensori: con errori tiene anche quelli che mancano, senza errori vale la lista nuova
  uint32_t old_keys[] = {1, 2, 3}, found[] = {2, 4}, merged[5];
  assert(merge_keys(old_keys, 3, found, 2, 1, merged) == 4 && merged[2] == 1 && merged[3] == 3);
  assert(merge_keys(old_keys, 3, found, 2, 0, merged) == 2);
  // stato per l'app: media nulla mentre misura, lettura fallita senza sensore
  char js[2048]; int apple[2] = {0, 1}, err[2] = {0, 0};
  start(&s, now);
  assert(status_json(js, sizeof js, &s, "running", 0, -1, "TVD0", now, 1.5e9, 42, 2, apple, err) > 0);
  assert(strstr(js, "\"average\":null") && strstr(js, "\"reading\":null") && strstr(js, "\"sensor\":\"\""));
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":true,\"error\":false}]"));
  // in attesa di scendere: quanto manca e dove scenderà (media 77 a 4000 giri -> 3200 tra 130 s)
  warm_up(&s, 85, &now); run(&s, 60, 2, &now);
  assert(status_json(js, sizeof js, &s, "running", s.level, 60, "TVD0", now + 50, 1.5e9, 42, 2, apple, err) > 0);
  assert(strstr(js, "\"down_in\":130,\"down_to_rpm\":3200") && strstr(js, "\"sensor\":\"TVD0\""));
  // massimo per sensori muti
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);
  assert(status_json(js, sizeof js, &s, "running", LEVEL_MAX, -1, "", now, 1.5e9, 42, 2, apple, err) > 0);
  assert(strstr(js, "\"target_rpm\":-1,\"reason\":\"sensors\""));
  assert(status_json(js, 100, &s, "running", 0, 50, "TVD0", now, 1.5e9, 42, 2, apple, err) == -1);
  printf("ok\n");
  return 0;
}

#else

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

// Due orologi: il monotono conta anche il tempo passato in stop, l'uptime no. La differenza dice se il Mac ha dormito.
static double clock_s(clockid_t c) { struct timespec ts; clock_gettime(c, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }
static double mono(void) { return clock_s(CLOCK_MONOTONIC); }
static double uptime(void) { return clock_s(CLOCK_UPTIME_RAW); }

// Log su stdout, oppure su file (--log). Il file viene aperto e chiuso a ogni riga, così newsyslog può ruotarlo
// senza avvisare il processo.
static const char *log_path;
static void logf_(const char *fmt, ...) {
  FILE *out = stdout;
  if (log_path) {
    struct stat st;
    // La rotazione vera la fa newsyslog (install.sh: un file al giorno, 3 settimane). Questa è solo una rete di
    // sicurezza, se newsyslog non girasse: oltre 50 MB il file diventa .old e si riparte.
    if (stat(log_path, &st) == 0 && st.st_size > (50 << 20)) {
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

// Chiavi dei sensori del chip, raccolte scorrendo tutte le chiavi dell'SMC (~0,6 s su 3500 chiavi). Se qualche
// chiave non risponde la scansione è incompleta (scan_complete = 0) e il ciclo la ripete ogni minuto; intanto la
// lista tiene anche i sensori della scansione prima che questa volta mancano (merge_keys).
static uint32_t *tkeys; static int ntkeys, scan_complete;
static void collect_tkeys(void) {
  int n = smc_key_count();
  if (n <= 0 || n > 100000) return;  // #KEY assurdo: meglio riprovare che scorrere milioni di chiavi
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
  free(keys); free(tkeys); tkeys = merged; ntkeys = total;
  scan_complete = !errors;
}
// Temperatura più alta dei sensori del chip (reading_add): -1 se più di un quarto non risponde o dà valori assurdi.
static float max_temp(char which[5]) {
  Reading r = READING_START;
  for (int i = 0; i < ntkeys; i++) { float x = 0; reading_add(&r, !smc_float_key(tkeys[i], &x), x, i); }
  if (r.idx >= 0) smc_name(tkeys[r.idx], which);
  return reading_result(&r);
}

static int nfans;
// Porta la ventola al livello; 1 se ha scritto, 0 se era già a posto, -1 se non ci è riuscita.
// *by_apple = 1 se la ventola resta ad Apple perché in automatico gira già almeno quanto la curva.
static int apply(int f, int level, int *by_apple) {
  if (level < LEVEL_MAX && RPM[level] == 0) {
    if (fan_mode(f) == 0) return 0;
    return fan_release(f) ? -1 : 1;
  }
  float want, tg = NAN;
  if (fan_clamp(f, level == LEVEL_MAX || RPM[level] < 0 ? 1e9f : RPM[level], &want)) {
    fan_release(f);  // limiti della ventola mai letti: senza, il manuale non si può impostare. Resta ad Apple
    return -1;
  }
  // Modalità e target: un errore di lettura di passaggio non deve togliere ad Apple una ventola che gira più forte.
  int mode = -1;
  for (int i = 0; i < 2; i++) {
    if (i) usleep(50000);
    mode = fan_mode(f);
    if (fan_value(f, "Tg", &tg)) tg = NAN;
    if (mode >= 0 && isfinite(tg)) break;
  }
  int d = fan_decision(mode, tg, want);
  if (d == 2) { *by_apple = 1; return 0; }
  if (d == 0) return 0;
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
// stop non le rimette in manuale. macOS manda la notifica del risveglio solo al risveglio completo, non in DarkWake
// (Power Nap: verificato nel sorgente di XNU, IOPMrootDomain.cpp), quindi il ciclo si accorge da solo del risveglio
// confrontando i due orologi, e riprende il controllo anche in DarkWake, dove Apple tiene le ventole al minimo.
// Nemmeno il ritorno allo stop da un DarkWake manda notifiche: se in DarkWake il chip scaldava, le ventole restano
// come le ha lasciate la curva fino al risveglio dopo. Se lo stop annunciato non arriva, riprende dopo 60 s.
static pthread_mutex_t smc_lock = PTHREAD_MUTEX_INITIALIZER;
static io_connect_t pm_root;
static int asleep;
static double asleep_mono, asleep_up;
static void write_status(const char *state);

static void on_power(void *ref, io_service_t svc, uint32_t msg, void *arg) {
  (void)ref; (void)svc;
  if (msg == kIOMessageCanSystemSleep) {
    IOAllowPowerChange(pm_root, (intptr_t)arg);
  } else if (msg == kIOMessageSystemWillSleep) {
    pthread_mutex_lock(&smc_lock);
    asleep = 1; asleep_mono = mono(); asleep_up = uptime();
    int ok = 1;
    for (int f = 0; f < nfans; f++) if (fan_release(f)) ok = 0;
    logf_(ok ? "il Mac va in stop: ventole ad Apple" : "il Mac va in stop: NON sono riuscito a ridare tutte le ventole ad Apple");
    write_status("asleep");
    pthread_mutex_unlock(&smc_lock);
    IOAllowPowerChange(pm_root, (intptr_t)arg);  // dopo: lo stop aspetta che le ventole siano state ridate
  } else if (msg == kIOMessageSystemHasPoweredOn) {
    pthread_mutex_lock(&smc_lock);
    logf_(asleep ? "risveglio completo" : "risveglio completo (il controllo era già ripreso)");
    asleep = 0;
    pthread_mutex_unlock(&smc_lock);
  }
}

// Con asleep = 1: 1 se il Mac ha dormito ed è di nuovo sveglio (anche in DarkWake), o se lo stop non è arrivato.
static int woke_up(void) {
  double slept = (mono() - asleep_mono) - (uptime() - asleep_up);
  if (slept > 2) { logf_("risveglio dopo %.0f s di stop: riprendo", slept); return 1; }
  if (mono() - asleep_mono > 60) { logf_("lo stop annunciato non è arrivato: riprendo"); return 1; }
  return 0;
}

// --- Ciclo ----------------------------------------------------------------------------------------------------
static State s;
static char which[5] = "----";
static int last_level = -1, last_err[FAN_MAX_COUNT], dead, was_warming = 1;
static double last_log, last_scan;
static int cur_level, fan_apple[FAN_MAX_COUNT];  // ultimo livello applicato; ventole lasciate ad Apple perché più alte
static float cur_t = -1;

// Stato per l'app Fan Monitor: un solo file di ~1 KB, sostituito per intero a ogni giro (scritto accanto e poi
// rinominato, così chi legge non trova mai un file a metà). Non cresce: la storia sta nel log.
static const char STATUS_PATH[] = "/var/run/fancurve.json", STATUS_TMP[] = "/var/run/fancurve.json.tmp";
static int status_failed;
static void write_status(const char *state) {
  char js[4096];
  struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
  int n = status_json(js, sizeof js, &s, state, cur_level, cur_t, which, mono(), ts.tv_sec + ts.tv_nsec / 1e9,
                      (int)getpid(), nfans, fan_apple, last_err);
  FILE *f = n > 0 ? fopen(STATUS_TMP, "w") : NULL;
  int ok = f && fchmod(fileno(f), 0644) == 0 && fwrite(js, 1, (size_t)n, f) == (size_t)n;
  if (f && fclose(f)) ok = 0;
  ok = ok && rename(STATUS_TMP, STATUS_PATH) == 0;
  if (!ok && !status_failed) logf_("non riesco a scrivere %s: l'app Fan Monitor non vedrà lo stato", STATUS_PATH);
  status_failed = !ok;
}

// Un giro: legge, decide, comanda le ventole, scrive il log. -1 se la connessione all'SMC non si riapre.
static int cycle(void) {
  double now = mono();
  if ((ntkeys == 0 || !scan_complete) && now - last_scan >= (ntkeys ? 60 : 10)) {
    int before = ntkeys;
    collect_tkeys(); last_scan = now;
    if (ntkeys != before) logf_("sensori del chip: %d%s", ntkeys, scan_complete ? "" : " (scansione ancora incompleta)");
  }
  float t = max_temp(which);
  int level = step(&s, t, now);
  int changed = 0, all_bad = t < 0, by_apple = 0;
  for (int f = 0; f < nfans; f++) {
    fan_apple[f] = 0;
    int r = apply(f, level, &fan_apple[f]);
    by_apple |= fan_apple[f];
    int err = r < 0;
    if (err && !last_err[f]) logf_("ventola %d: scrittura non riuscita, ora è %s", f, mode_name(f));
    if (!err && last_err[f]) logf_("ventola %d: di nuovo comandata", f);
    last_err[f] = err;
    changed |= r > 0;
    if (!err) all_bad = 0;
  }
  // Un minuto (12 giri a 5 s: con letture fallite il ciclo non va a 1 s) senza riuscire né a leggere né a scrivere:
  // se l'SMC non dà nemmeno il numero di ventole la connessione potrebbe essere morta. La riapre; se non si riapre
  // esce con errore e launchd lo rilancia.
  if (!all_bad) dead = 0;
  else if (++dead >= 12 && fan_count() > 0) dead = 0;  // l'SMC risponde: non è la connessione
  else if (dead >= 12) {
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
  cur_level = level; cur_t = t;
  write_status("running");
  return 0;
}

int main(int argc, char **argv) {
  // Un log scritto su una pipe chiusa (| tee) non deve uccidere il programma con le ventole in manuale.
  signal(SIGPIPE, SIG_IGN);
  // Con i privilegi, ogni modo di fermarlo passa dal ritorno all'automatico. Ctrl-Z (SIGTSTP) lo ferma invece
  // di sospenderlo: sospeso lascerebbe le ventole in manuale senza nessuno che le comanda.
  // Lo stesso per gli altri segnali che di norma terminano il processo; lanciato a mano in background, un terminale
  // non deve poterlo sospendere (SIGTTIN, SIGTTOU).
  if (geteuid() == 0) {
    int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP, SIGUSR1, SIGUSR2, SIGALRM, SIGXCPU, SIGXFSZ, SIGVTALRM, SIGPROF};
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) signal(sigs[i], on_signal);
    signal(SIGTTIN, SIG_IGN); signal(SIGTTOU, SIG_IGN);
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

  pthread_mutex_lock(&smc_lock);  // la notifica di stop può già arrivare e scrivere nel log
  start(&s, mono()); last_scan = mono();
  logf_("avvio: %d ventole, %d sensori del chip%s%s", nfans, ntkeys,
        scan_complete ? "" : " (scansione incompleta, riprovo ogni minuto)",
        pm_root ? "" : "; notifiche di stop NON disponibili: durante lo stop le ventole restano come sono");
  pthread_mutex_unlock(&smc_lock);

  while (!stop) {
    pthread_mutex_lock(&smc_lock);
    if (asleep && woke_up()) asleep = 0;
    int rc = asleep ? 0 : cycle();
    if (asleep) write_status("asleep");  // resta fresco anche se lo stop annunciato tarda
    // Una lettura al secondo durante la ripartenza (se i sensori rispondono) e in attesa del risveglio, così lo vede
    // subito; altrimenti ogni 5 s.
    int pause = asleep || (warming(&s) && !s.fails) ? 1 : 5;
    pthread_mutex_unlock(&smc_lock);
    if (rc) return 1;
    for (int i = 0; i < pause && !stop; i++) sleep(1);
  }

  // Fermato: l'automatico di Apple funziona (provato il 2 dic), quindi gli ridà il controllo.
  pthread_mutex_lock(&smc_lock);
  int ok = 1;
  for (int f = 0; f < nfans; f++)
    if (fan_release(f)) { ok = 0; logf_("ventola %d: NON sono riuscito a rimetterla in automatico, ora è %s", f, mode_name(f)); }
  logf_(ok ? "fermato: ventole in automatico" : "fermato con errori: controlla con 'fans'");
  write_status("stopped");
  pthread_mutex_unlock(&smc_lock);
  return ok ? 0 : 1;
}
#endif
