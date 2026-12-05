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
// Come parla con l'app Fan Monitor (profili, manuale, socket, file di stato e di storia): PROTOCOL.md.
//
// Temperatura usata: la più alta tra i sensori del chip (core CPU, GPU, punti caldi del SoC), in media
// mobile su ~30 s. Curva del profilo "moderate": <68 °C automatico Apple · 68-75 2500 · 75-82 3200 · 82-88 4000 ·
// 88-94 4800 · da 94 massimo. Il profilo "aggressive" parte prima e gira più forte (media su ~15 s); i tre profili
// Apple (low-power, apple, high-power) lasciano le ventole ad Apple. Un profilo per l'alimentatore, uno per la batteria.
// Sale subito; scende solo quando la media è sotto la soglia di almeno 4 °C per 3 minuti di fila, o per 1 minuto
// se nel frattempo è crollata di due livelli o più.
// Mai sotto Apple: se in automatico Apple fa già girare una ventola almeno quanto la curva, resta a lui. (Una volta
// in manuale la curva non vede più cosa vorrebbe Apple: da lì in poi conta solo la curva.)
// Emergenza (per l'utente "max cooling"): se la lettura istantanea resta ≥105 °C per due letture di fila, massimo
// finché non scende sotto 100.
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

// --- Profili e curve --------------------------------------------------------------------------------------------
// L'ordine è quello di PROTOCOL.md: l'indice finisce nei file di storia.
enum { P_LOW, P_APPLE, P_HIGH, P_MODERATE, P_AGGRESSIVE, NPROFILES };
static const char *const PROFILE_ID[NPROFILES] = {"low-power", "apple", "high-power", "moderate", "aggressive"};
int profile_index(const char *id) {
  for (int p = 0; p < NPROFILES; p++) if (!strcmp(id, PROFILE_ID[p])) return p;
  return -1;
}

enum { NLEVELS = 6, LEVEL_MAX = NLEVELS, HYST = 4, HOLD = 180, HOLD_FAR = 60, GAP = 30, MAX_FAILS = 3, HOT_READS = 2, WARM = 5,
       WARM_MAX_S = 10 };
// rpm: 0 = automatico Apple, -1 = massimo della ventola. keep: quanto resta della media vecchia dopo un campione a 5 s
// (5/6 = media su ~30 s, 2/3 = su ~15 s).
typedef struct { float thresh[NLEVELS - 1], rpm[NLEVELS], keep; } Curve;
static const Curve MODERATE = {{68, 75, 82, 88, 94}, {0, 2500, 3200, 4000, 4800, -1}, 5.0f / 6.0f};
static const Curve AGGRESSIVE = {{62, 68, 74, 80, 86}, {0, 2800, 3500, 4300, 5000, -1}, 2.0f / 3.0f};
static const float EMERG_ON = 105, EMERG_OFF = 100;

// Curva del profilo; NULL per i tre profili Apple, che non toccano le ventole.
const Curve *profile_curve(int p) { return p == P_MODERATE ? &MODERATE : p == P_AGGRESSIVE ? &AGGRESSIVE : NULL; }
// Curva con cui si tiene la media anche quando il profilo non ne ha una: la media serve comunque (tenere sveglio il
// Mac, manuale, storia).
const Curve *tracking_curve(int p) { return p == P_AGGRESSIVE ? &AGGRESSIVE : &MODERATE; }
// Curva che comanda le ventole adesso. In DarkWake (Power Nap, dark = 1) i profili Apple usano quella di moderate con
// tutte le sue sicurezze: è proprio lì che macOS tiene le ventole ferme sotto carico, fino al Thermal Emergency Sleep.
const Curve *running_curve(int p, int dark) { const Curve *c = profile_curve(p); return !c && dark ? &MODERATE : c; }

static int level_for(const Curve *c, float t) {
  int l = 0;
  while (l < NLEVELS - 1 && t >= c->thresh[l]) l++;
  return l;
}

// Livello nuovo dato quello attuale: sale subito, scende con isteresi.
int next_level(const Curve *c, int cur, float t) {
  int up = level_for(c, t), down = level_for(c, t + HYST);
  if (up > cur) return up;
  if (down < cur) return down;
  return cur;
}

// Quanto aspettare prima di scendere: HOLD, oppure HOLD_FAR se la media chiede già due livelli o più sotto. L'attesa
// serve a non oscillare vicino a una soglia, non a tenere il massimo dopo un crollo di 30 °C a carico finito.
int hold_for(const Curve *c, int cur, float t) { return cur - next_level(c, cur, t) >= 2 ? HOLD_FAR : HOLD; }

// Come next_level, ma scende solo se il livello più basso resta valido per tutta l'attesa (hold_for), contata
// sempre dalla prima richiesta di scendere: se la media risale e il salto torna di un livello solo, vale di nuovo
// HOLD dallo stesso inizio. *low_since è l'istante di quella prima richiesta (0 = nessuna).
int held_level(const Curve *c, int cur, float t, double now, double *low_since) {
  int cand = next_level(c, cur, t);
  if (cand >= cur) { *low_since = 0; return cand; }
  if (*low_since == 0) *low_since = now;
  if (now - *low_since >= hold_for(c, cur, t)) { *low_since = 0; return cand; }
  return cur;
}

// Media mobile esponenziale: su circa 30 s per "moderate" (con un campione ogni 5 s quello nuovo pesa 1/6), su circa
// 15 s per "aggressive" (pesa 1/3). Se dall'ultimo sono passati dt secondi (pausa, letture fallite) pesa quanto
// avrebbero pesato i campioni mancati.
float smooth(const Curve *c, float avg, float t, double dt) { return avg + (t - avg) * (1 - powf(c->keep, (float)(dt / 5))); }

typedef struct {
  const Curve *c;    // curva in uso (mai NULL: con i profili Apple serve solo per la media)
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
void start(State *s, const Curve *c, double now) { memset(s, 0, sizeof *s); s->c = c; s->last = now; }

// 1 mentre raccoglie le letture della ripartenza: il ciclo legge ogni secondo invece che ogni 5.
int warming(const State *s) { return s->warm < WARM; }

// Cambio di profilo: il livello della curva nuova viene dalla media di adesso, senza isteresi né attese (le soglie
// sono altre: il livello di prima non dice niente).
void use_curve(State *s, const Curve *c) {
  if (s->c == c) return;
  s->c = c; s->low_since = 0;
  if (!warming(s)) s->level = level_for(c, s->avg);
}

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
      s->avg = s->wsum / s->warm; s->level = level_for(s->c, s->avg); s->low_since = 0; s->warm = WARM;
    } else {
      int l = level_for(s->c, s->wmax);
      s->level = l < s->wfrom ? l : s->wfrom;
    }
  } else {
    s->avg = smooth(s->c, s->avg, t, now - s->last);
    s->level = held_level(s->c, s->level, s->avg, now, &s->low_since);
  }
  s->last = now;
  if (t >= EMERG_ON) { if (++s->hot >= HOT_READS) s->emergency = 1; }
  else { s->hot = 0; if (t < EMERG_OFF) s->emergency = 0; }
  return s->emergency ? LEVEL_MAX : s->level;
}

// Cosa fare di una ventola in modalità mode (0 auto, 1 manuale, -1 non letta) con target tg, se la curva vuole want:
// 0 = è già a posto, 2 = resta ad Apple, che in automatico la fa già girare almeno quanto la curva (nel dubbio,
// più rumoroso), 1 = va scritto. Un target non leggibile (NaN, infinito) non prova niente: si scrive.
// unlocked: Ftst è a 1 (vedi take_step), macOS ha lasciato le ventole e in automatico non resta nessuna.
int fan_decision(int mode, float tg, float want, int unlocked) {
  if (!isfinite(tg)) return 1;
  if (mode < 0 && tg >= want - 50) return 0;  // Apple o noi, gira già almeno così: non la si abbassa alla cieca
  if (mode == 1 && fabsf(tg - want) <= 50) return 0;
  if (mode == 0 && tg >= want - 50 && !unlocked) return 2;
  return 1;
}

// --- Ventole che macOS non cede ----------------------------------------------------------------------------------
// Sui portatili M3 e M4 macOS (thermalmonitord) tiene le ventole: il manuale si scrive solo dopo aver messo la chiave
// Ftst a 1 e atteso qualche secondo che le lasci. Se entro UNLOCK_MAX secondi non le lascia (sotto carico pesante può
// non farlo), o se si riprende più di LOST_MAX volte in LOST_WINDOW secondi una ventola che comandavamo, per YIELD_FOR
// secondi le ventole restano ad Apple: non ci si contende le ventole con macOS. Tranne quando servono al massimo
// (top): lì la pausa non si prende mai, si ridà tutto e si riprova dal giro dopo.
// Una ventola rifiutata risulta in errore nello stato: subito se Ftst non c'è, dopo UNLOCK_GRACE secondi se c'è (lo
// sblocco normale ne dura circa 4).
enum { UNLOCK_MAX = 30, UNLOCK_GRACE = 10, YIELD_FOR = 600, LOST_MAX = 3, LOST_WINDOW = 300 };
enum { TAKE_NONE, TAKE_UNLOCK, TAKE_WAIT, TAKE_YIELD };
// fast: c'è Ftst, si riprova ogni secondo (macOS cede in pochi secondi); senza, ogni giro normale.
typedef struct { int waiting, lost, fast; double since, until, first; } Take;
// Dopo aver provato a comandare le ventole. refused: almeno una non ha accettato il manuale; ftst: valore della chiave
// (-1 se non c'è). TAKE_UNLOCK: mettere Ftst a 1; TAKE_WAIT: riprovare al giro dopo; TAKE_YIELD: ridare tutto ad Apple.
int take_step(Take *t, int refused, int ftst, int top, double now) {
  if (!refused) { t->waiting = 0; return TAKE_NONE; }
  if (!t->waiting) { t->waiting = 1; t->fast = ftst >= 0; t->since = now; return ftst == 0 ? TAKE_UNLOCK : TAKE_WAIT; }
  if (now - t->since < UNLOCK_MAX) return TAKE_WAIT;
  t->waiting = 0; t->until = top ? 0 : now + YIELD_FOR;
  return TAKE_YIELD;
}
// Una ventola che comandavamo è tornata in automatico da sola. 1 se è successo troppe volte: ridare tutto ad Apple.
int take_lost(Take *t, double now) {
  if (t->lost == 0 || now - t->first > LOST_WINDOW) { t->first = now; t->lost = 0; }
  if (++t->lost <= LOST_MAX) return 0;
  t->lost = 0; t->waiting = 0; t->until = now + YIELD_FOR;
  return 1;
}

// Lettura dei sensori, un valore alla volta: tiene il più caldo tra quelli plausibili (10-130 °C). Un sensore che non
// risponde, o che dà 130 °C o più o un non-numero (NaN, più o meno infinito), conta come guasto. Uno a 10 °C o meno è
// spento: su M2 Pro/Max, M3 e M4 i sensori dei core fermi stanno a 0 o a pochi gradi sopra o sotto, anche un terzo di
// tutti insieme. La lettura fallisce (-1) con più di un quarto di guasti, perché i più caldi potrebbero essere proprio
// quelli, o con meno di un terzo di sensori vivi.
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
// I sensori spenti di un Mac sono sempre quelli. base = i vivi alla prima lettura buona: se poi scendono sotto la metà,
// l'SMC sta dando 0 su sensori che prima rispondevano, forse proprio i più caldi, e la lettura non vale.
int reading_lost(const Reading *r, int base) { return reading_live(r) * 2 < base; }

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

// --- Manuale ----------------------------------------------------------------------------------------------------
// L'utente fissa le ventole a una percentuale della corsa di ciascuna, per un tempo o finché non torna indietro.
// until: scadenza sull'orologio monotono, che conta anche lo stop (0 = nessuna); until_wall: la stessa, come ora
// Unix, per l'app. hold_max: il manuale è finito per emergenza e il massimo resta finché l'emergenza non passa,
// anche con un profilo Apple (che di suo non avrebbe un massimo nostro).
typedef struct { int active, percent; double until, until_wall; int hold_max; } Manual;
enum { ACT_APPLE, ACT_CURVE, ACT_MAX, ACT_MANUAL };
// Eventi, nell'ordine di PROTOCOL.md: il numero finisce in events.ring.
enum { EV_NONE = -1, EV_PROFILE, EV_MANUAL_ON, EV_MANUAL_OFF, EV_MANUAL_OFF_MAX, EV_MAX_ON, EV_MAX_OFF, EV_SLEEP,
       EV_WAKE, NEVENTS };
static const char *const EVENT_ID[NEVENTS] = {"profile", "manual_on", "manual_off", "manual_off_max_cooling",
                                              "max_cooling_on", "max_cooling_off", "sleep", "wake"};

void manual_on(Manual *m, int percent, int seconds, double now, double wall) {
  m->active = 1; m->percent = percent;
  m->until = seconds > 0 ? now + seconds : 0;
  m->until_wall = seconds > 0 ? wall + seconds : 0;
}
// 1 se era attivo.
int manual_off(Manual *m) { int was = m->active; m->active = 0; return was; }

float manual_rpm(float mn, float mx, int percent) { return mn + (float)percent / 100 * (mx - mn); }

// Dopo step(): cosa fare delle ventole in questo giro (ACT_*). has_curve: c'è una curva che comanda (running_curve).
// *ended = EV_MANUAL_OFF se il manuale finisce qui perché il tempo è scaduto, EV_MANUAL_OFF_MAX se lo chiude
// l'emergenza; altrimenti resta com'è. L'emergenza si guarda per prima: se il tempo scade nello stesso giro della
// seconda lettura a 105 °C vale lei, con il suo massimo. Sensori muti in manuale: massimo finché non tornano, poi di
// nuovo il manuale. In DarkWake (dark) il manuale è sospeso: comanda la curva, a qualunque temperatura, perché dal
// DarkWake il Mac torna a dormire senza avvisare e le ventole resterebbero forzate in borsa (o ferme sotto carico).
// Riprende al risveglio completo, se il suo tempo non è scaduto.
int decide(Manual *m, const State *s, int has_curve, int dark, double now, int *ended) {
  if (m->active && s->emergency && !dark) { m->active = 0; m->hold_max = 1; *ended = EV_MANUAL_OFF_MAX; }
  if (m->active && m->until > 0 && now >= m->until) { m->active = 0; *ended = EV_MANUAL_OFF; }
  if (!s->emergency) m->hold_max = 0;
  if (m->active && !dark) return s->fails >= MAX_FAILS ? ACT_MAX : ACT_MANUAL;
  if (!has_curve) return m->hold_max ? ACT_MAX : ACT_APPLE;
  if (s->emergency || s->fails >= MAX_FAILS) return ACT_MAX;
  return s->c->rpm[s->level] == 0 ? ACT_APPLE : ACT_CURVE;
}

// --- Tenere sveglio il Mac mentre è caldo -------------------------------------------------------------------------
// Con la media da AWAKE_ON in su si tiene sveglio; si lascia quando resta sotto AWAKE_OFF per HOLD secondi di fila.
// allowed = impostazione accesa e alimentatore collegato: senza, si lascia subito.
static const float AWAKE_ON = 68, AWAKE_OFF = 64;
typedef struct { int active; double low_since; } Awake;
int awake_step(Awake *a, int allowed, int avg_ok, float avg, double now) {
  if (!allowed) { a->active = 0; a->low_since = 0; return 0; }
  if (!avg_ok) return a->active;  // ripartenza: la media non c'è ancora, resta com'è
  if (avg >= AWAKE_ON) { a->active = 1; a->low_since = 0; }
  else if (a->active && avg < AWAKE_OFF) {
    if (a->low_since == 0) a->low_since = now;
    if (now - a->low_since >= HOLD) { a->active = 0; a->low_since = 0; }
  } else a->low_since = 0;
  return a->active;
}

// --- Impostazioni e modalità energetica ----------------------------------------------------------------------------
// Indice 0 = alimentatore, 1 = batteria.
typedef struct { int profile[2], keep_awake, saved_powermode[2]; } Settings;
static const Settings SETTINGS_DEFAULT = {{P_MODERATE, P_MODERATE}, 1, {-1, -1}};

static void settings_set(Settings *s, const char *key, const char *val) {
  int src = !strcmp(key, "profile_battery") || !strcmp(key, "saved_powermode_battery");
  if (!strcmp(key, "profile_ac") || !strcmp(key, "profile_battery")) {
    int p = profile_index(val);
    if (p >= 0) s->profile[src] = p;
  } else if (!strcmp(key, "keep_awake")) {
    if (!strcmp(val, "1") || !strcmp(val, "0")) s->keep_awake = val[0] == '1';
  } else if (!strcmp(key, "saved_powermode_ac") || !strcmp(key, "saved_powermode_battery")) {
    if (!strcmp(val, "-1")) s->saved_powermode[src] = -1;
    else if (val[0] >= '0' && val[0] <= '2' && !val[1]) s->saved_powermode[src] = val[0] - '0';
  }
}
// File delle impostazioni: righe chiave=valore. Quello che manca o non è valido resta al valore predefinito.
void settings_parse(const char *text, Settings *out) {
  *out = SETTINGS_DEFAULT;
  while (*text) {
    const char *end = strchr(text, '\n');
    size_t n = end ? (size_t)(end - text) : strlen(text);
    char line[64], *eq;
    if (n < sizeof line) {
      memcpy(line, text, n); line[n] = 0;
      if ((eq = strchr(line, '='))) { *eq = 0; settings_set(out, line, eq + 1); }
    }
    text += n + (end ? 1 : 0);
  }
}
int settings_format(char *buf, size_t n, const Settings *s) {
  int w = snprintf(buf, n, "profile_ac=%s\nprofile_battery=%s\nkeep_awake=%d\nsaved_powermode_ac=%d\n"
                   "saved_powermode_battery=%d\n", PROFILE_ID[s->profile[0]], PROFILE_ID[s->profile[1]],
                   s->keep_awake, s->saved_powermode[0], s->saved_powermode[1]);
  return w < 0 || (size_t)w >= n ? -1 : w;
}

// Modalità energetica che il profilo vuole per la sua sorgente (pmset powermode): 1 risparmio, 2 prestazioni,
// -1 = il profilo non la tocca.
int energy_want(int profile) { return profile == P_LOW ? 1 : profile == P_HIGH ? 2 : -1; }

// Cosa chiedere a pmset per una sorgente: la modalità da impostare, o -1 se non c'è niente da fare. cur = quella di
// adesso (-1 non letta), *saved = quella trovata prima del nostro primo cambio (-1 = niente da rimettere): la salva
// quando serve cambiarla e la fa rimettere quando il profilo non la vuole più. Va richiamata dopo aver riletto: a
// modalità rimessa dimentica *saved; se ritorna ancora un valore, pmset non l'ha accettato.
int energy_plan(int profile, int cur, int *saved) {
  int want = energy_want(profile);
  if (cur < 0) return -1;
  if (want >= 0) {
    if (cur == want) return -1;
    if (*saved < 0) *saved = cur;
    return want;
  }
  if (*saved < 0) return -1;
  if (cur == *saved) { *saved = -1; return -1; }
  return *saved;
}

// Dall'uscita di "pmset -g custom" la powermode di alimentatore [0] e batteria [1]: -1 se la sezione o la riga non
// c'è. Una riga che manca non vuol dire 0: non si sa, e una modalità che non si conosce non si tocca.
void parse_powermode(const char *text, int mode[2]) {
  int sec = -1;
  mode[0] = mode[1] = -1;
  while (*text) {
    const char *end = strchr(text, '\n');
    size_t n = end ? (size_t)(end - text) : strlen(text);
    char line[128], key[32]; int v;
    if (n < sizeof line) {
      memcpy(line, text, n); line[n] = 0;
      if (line[0] != ' ' && line[0] != '\t') {
        sec = !strcmp(line, "AC Power:") ? 0 : !strcmp(line, "Battery Power:") ? 1 : -1;
      } else if (sec >= 0 && sscanf(line, " %31s %d", key, &v) == 2 && !strcmp(key, "powermode") && v >= 0 && v <= 2)
        mode[sec] = v;
    }
    text += n + (end ? 1 : 0);
  }
}

// --- Comandi dal socket --------------------------------------------------------------------------------------------
// Una riga ASCII per connessione, al massimo REQ_MAX byte compreso il fine riga. Tutto ciò che non è esattamente un
// comando previsto viene rifiutato: chi scrive qui può essere qualunque processo del Mac.
enum { REQ_MAX = 256 };
enum { CMD_PROFILE, CMD_MANUAL, CMD_AUTO, CMD_KEEP_AWAKE, CMD_PROCS };
typedef struct { int kind, source, profile, percent, seconds, on; } Command;

// Dai byte arrivati finora: 1 = riga completa, lunga *n senza il fine riga; 0 = ne servono altri; -1 = da rifiutare
// (*err dice perché): troppo lunga, o altri byte dopo il fine riga.
int request_scan(const char *buf, size_t len, size_t *n, const char **err) {
  const char *nl = memchr(buf, '\n', len);
  if (!nl) { *err = "too long"; return len >= REQ_MAX ? -1 : 0; }
  if (nl + 1 != buf + len) { *err = "malformed"; return -1; }
  *n = (size_t)(nl - buf);
  return 1;
}

// Intero decimale senza segno, senza zeri davanti, tra 0 e max.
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

// La riga (senza fine riga) in un comando. NULL se va bene, altrimenti il motivo del rifiuto. Parole separate da un
// solo spazio, niente spazi in testa o in coda, solo ASCII stampabile.
const char *parse_command(const char *line, size_t len, Command *c) {
  char buf[REQ_MAX], *tok[3];
  int n = 0;
  if (len >= REQ_MAX) return "too long";
  for (size_t i = 0; i < len; i++) if ((unsigned char)line[i] < 0x20 || (unsigned char)line[i] > 0x7e) return "malformed";
  memcpy(buf, line, len); buf[len] = 0;
  tok[n++] = buf;
  for (char *p = buf; *p; p++)
    if (*p == ' ') {
      if (n == 3) return "malformed";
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
  } else if (!strcmp(tok[0], "auto") || !strcmp(tok[0], "procs")) {
    if (n != 1) return "malformed";
    c->kind = tok[0][0] == 'a' ? CMD_AUTO : CMD_PROCS;
  } else return "unknown command";
  return NULL;
}

// Un comando valido che in questo momento va rifiutato: il motivo, o NULL. Il manuale non si accende mentre il chip
// è in emergenza (≥105 °C due volte, non ancora sotto 100): finirebbe al primo giro, con il massimo. E nemmeno su un
// Mac senza ventole.
const char *command_refusal(const Command *c, const State *s, int nfans) {
  if (c->kind != CMD_MANUAL) return NULL;
  return nfans == 0 ? "no fans" : s->emergency ? "max-cooling" : NULL;
}

// Chi è amministratore, ricordato per ADMIN_TTL secondi per uid: la domanda vera va a opendirectoryd e può farsi
// aspettare, e nessuno deve poterla far ripetere a ogni richiesta. Vale anche per i no, e per le domande fallite
// (opendirectoryd lento o fermo), che contano come no per ADMIN_FAIL_TTL secondi.
enum { ADMIN_SLOTS = 8, ADMIN_TTL = 300, ADMIN_FAIL_TTL = 30 };
typedef struct { unsigned uid; int member; double until; } AdminSlot;  // until = 0: posto libero
typedef struct { AdminSlot e[ADMIN_SLOTS]; int next; } AdminCache;
// 1 o 0 se la risposta per uid è ancora valida, -1 se va chiesta.
int admin_cached(const AdminCache *c, unsigned uid, double now) {
  for (int i = 0; i < ADMIN_SLOTS; i++)
    if (c->e[i].until > now && c->e[i].uid == uid) return c->e[i].member;
  return -1;
}
void admin_remember(AdminCache *c, unsigned uid, int member, double now, double ttl) {
  int at = -1;
  for (int i = 0; i < ADMIN_SLOTS; i++) if (c->e[i].until > 0 && c->e[i].uid == uid) at = i;
  if (at < 0) { at = c->next; c->next = (c->next + 1) % ADMIN_SLOTS; }
  c->e[at] = (AdminSlot){uid, member, now + ttl};
}

// 1 se è ora di un giro: alla scadenza (next), o prima se un comando lo chiede (kick), ma mai a meno di 1 s dal giro
// prima (last). Ogni giro conta come una lettura: una raffica di comandi non deve poter fare di un solo picco le
// "due letture a 105 °C", né chiudere la ripartenza in pochi millisecondi.
int cycle_due(double now, double next, double last, int kick) { return now >= next || (kick && now - last >= 1); }

// --- File di storia ad anello ----------------------------------------------------------------------------------------
// Dimensione fissa, scritti sul posto un record alla volta (PROTOCOL.md). I campi sono impacchettati a mano, byte
// per byte in little endian: il formato non dipende da come il compilatore allinea le struct.
enum { RING_HEADER = 32, TEMP_REC = 48, EVENT_REC = 16, PROCS_REC = 400, PROCS_TOP = 8, PROCS_NAME = 32 };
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
// 0 se l'intestazione è di questo anello ed è coerente; altrimenti il file va rifatto.
int ring_header_parse(const uint8_t h[RING_HEADER], const char *magic, uint32_t rec, uint32_t cap, uint32_t *next,
                      uint32_t *count) {
  if (memcmp(h, magic, 4) || get_u32(h + 4) != 1 || get_u32(h + 8) != rec || get_u32(h + 12) != cap) return -1;
  *next = get_u32(h + 16); *count = get_u32(h + 20);
  return *next < cap && *count <= cap ? 0 : -1;
}

// Un campione o un record di temps-*.ring. flags: bit 0 manuale, 1 emergenza, 2 Mac tenuto sveglio, 3 sensori muti.
// Come campione di un giro: rmin = rmax = lettura; lettura, media e giri < 0 = non disponibili.
typedef struct { double time; float avg, rmin, rmax, rpm[2], target; uint8_t level, profile, flags; } TempRec;
void temp_pack(uint8_t out[TEMP_REC], const TempRec *r) {
  memset(out, 0, TEMP_REC);
  uint8_t *p = put_f32(put_f32(put_f32(put_f64(out, r->time), r->avg), r->rmin), r->rmax);
  p = put_f32(put_f32(put_f32(p, r->rpm[0]), r->rpm[1]), r->target);
  p[0] = r->level; p[1] = r->profile; p[2] = r->flags;
}

void event_pack(uint8_t out[EVENT_REC], double time, uint32_t seq, int type, int arg) {
  put_u16(put_u16(put_u32(put_f64(out, time), seq), (uint16_t)type), (uint16_t)arg);
}
void event_unpack(const uint8_t in[EVENT_REC], double *time, uint32_t *seq, int *type) {
  *time = get_f64(in); *seq = get_u32(in + 8); *type = in[12] | (in[13] << 8);
}

// Il numero più alto tra gli n record di events.ring in recs (0 se non ce ne sono di validi), con tipo e ora di
// quell'evento: dopo un riavvio la numerazione continua da lì. Un record mai scritto ha l'ora a zero.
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

// Raccoglie i campioni dei giri e ne fa un record ogni span secondi (5 s e 1 minuto): media della media, minimo e
// massimo delle letture, media dei giri; target, livello e profilo sono gli ultimi; i flag si sommano.
typedef struct {
  double since, avg, rpm[2];
  int n, navg, nread, nrpm[2];
  float rmin, rmax;
  TempRec last;
  uint8_t flags;
} TempAcc;
void temp_acc_reset(TempAcc *a, double now) { memset(a, 0, sizeof *a); a->since = now; }
void temp_acc_add(TempAcc *a, const TempRec *x) {
  a->n++; a->last = *x; a->flags |= x->flags;
  if (x->avg >= 0) { a->avg += x->avg; a->navg++; }
  if (x->rmin >= 0) {
    if (!a->nread || x->rmin < a->rmin) a->rmin = x->rmin;
    if (!a->nread || x->rmax > a->rmax) a->rmax = x->rmax;
    a->nread++;
  }
  for (int i = 0; i < 2; i++) if (x->rpm[i] >= 0) { a->rpm[i] += x->rpm[i]; a->nrpm[i]++; }
}
// 1 se l'intervallo è finito (mezzo secondo di tolleranza sul passo del ciclo) e c'è un record da scrivere in *out.
int temp_acc_close(TempAcc *a, double now, double span, double wall, TempRec *out) {
  if (now - a->since < span - 0.5) return 0;
  int n = a->n;
  if (n) {
    *out = a->last; out->time = wall; out->flags = a->flags;
    out->avg = a->navg ? (float)(a->avg / a->navg) : 0;
    out->rmin = a->nread ? a->rmin : 0; out->rmax = a->nread ? a->rmax : 0;
    for (int i = 0; i < 2; i++) out->rpm[i] = a->nrpm[i] ? (float)(a->rpm[i] / a->nrpm[i]) : 0;
  }
  temp_acc_reset(a, now);
  return n > 0;
}

// --- Processi ----------------------------------------------------------------------------------------------------
// Un processo a un campionamento. start, energy_nj, cpu_ns e memory vengono da proc_pid_rusage; watts e cpu (%) sono
// calcolati sull'intervallo dal campionamento prima.
typedef struct {
  int pid; unsigned uid;
  uint64_t start, energy_nj, cpu_ns, memory;
  char name[33];
  const char *hint;  // "" o una descrizione nota (java_hint)
  float watts, cpu;
  uint8_t counted;   // già contato tra i pid del suo nome in questo minuto
} Proc;

// Consumo e CPU di cur sull'intervallo di dt secondi. prev = lo stesso pid al campionamento prima (NULL se non
// c'era), prev_abs = l'istante di quel campionamento nell'unità di start. Un pid riusato da un altro processo si
// riconosce da start diverso; un processo nato dentro l'intervallo conta per intero; di uno più vecchio mai visto
// non si sa quanto ha consumato in questo intervallo: zero.
void proc_rate(Proc *cur, const Proc *prev, uint64_t prev_abs, double dt) {
  uint64_t e0 = 0, c0 = 0;
  cur->watts = cur->cpu = 0;
  if (dt <= 0) return;
  if (prev && prev->start == cur->start) { e0 = prev->energy_nj; c0 = prev->cpu_ns; }
  else if (cur->start < prev_abs) return;
  if (cur->energy_nj > e0) cur->watts = (float)((double)(cur->energy_nj - e0) / 1e9 / dt);
  if (cur->cpu_ns > c0) cur->cpu = (float)((double)(cur->cpu_ns - c0) / 1e9 / dt * 100);
}

// v è ordinato per pid.
const Proc *proc_find(const Proc *v, int n, int pid) {
  int lo = 0, hi = n - 1;
  while (lo <= hi) {
    int mid = (lo + hi) / 2;
    if (v[mid].pid == pid) return &v[mid];
    if (v[mid].pid < pid) lo = mid + 1; else hi = mid - 1;
  }
  return NULL;
}

// Gli indici dei k processi che consumano di più, dal maggiore. Ritorna quanti ne ha messi.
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

// Dal buffer di sysctl KERN_PROCARGS2 (argc, percorso dell'eseguibile, riempimento, argomenti, ambiente) di un
// processo java: cosa sta girando, se è una delle classi note. Guarda solo gli argomenti, non l'ambiente.
const char *java_hint(const char *b, size_t len) {
  int argc;
  if (len < sizeof argc) return "";
  memcpy(&argc, b, sizeof argc);
  size_t i = sizeof argc;
  while (i < len && b[i]) i++;
  while (i < len && !b[i]) i++;
  for (int a = 0; a < argc && i < len; a++) {
    size_t n = strnlen(b + i, len - i);
    if (n == len - i) break;  // argomento tagliato dal buffer
    if (a > 0 && memmem(b + i, n, "KotlinCompileDaemon", 19)) return "Kotlin daemon";
    if (a > 0 && memmem(b + i, n, "GradleDaemon", 12)) return "Gradle daemon";
    i += n + 1;
  }
  return "";
}

// Claude Code, installato col suo installer, gira da ~/.local/share/claude/versions/<versione>, quindi il processo
// si chiama solo "2.1.334". Se path è quel file, name diventa "Claude Code 2.1.334"; altrimenti resta com'è.
void claude_name(char name[33], const char *path) {
  static const char dir[] = "/.local/share/claude/versions/";
  const char *v = strstr(path, dir);
  if (!v || strcmp(v + sizeof dir - 1, name)) return;
  char out[33];
  snprintf(out, sizeof out, "Claude Code %s", name);
  memcpy(name, out, sizeof out);
}

// Nome per procs-1m.ring: il nome del processo più " (descrizione)" se c'è, in ASCII stampabile, al più 31 caratteri.
void proc_label(char out[PROCS_NAME], const char *name, const char *hint) {
  snprintf(out, PROCS_NAME, hint && *hint ? "%s (%s)" : "%s", name, hint);
  for (char *p = out; *p; p++) if ((unsigned char)*p < 0x20 || (unsigned char)*p > 0x7e) *p = '?';
}

// Il minuto di procs-1m.ring: energia, CPU e memoria per nome (i processi brevi con lo stesso nome si sommano).
enum { NAMES_MAX = 1024 };  // su questo Mac ~600 nomi diversi in esecuzione
typedef struct { char name[PROCS_NAME]; double joules, cpu_s, mem_s; int count; } NameAcc;
typedef struct { NameAcc e[NAMES_MAX]; int n; double total_j, seconds; } MinuteAcc;

// Un processo in un intervallo di dt secondi. first = questo pid non è ancora stato contato nel minuto. Oltre
// NAMES_MAX nomi diversi il consumo finisce solo nel totale, cioè in "altro".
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
// Chiude il minuto: i PROCS_TOP nomi che hanno consumato di più, in media sul minuto, e il resto in other_watts.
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
    e->count = -1;  // già preso
  }
  out->other_watts = (float)((m->total_j > top_j ? m->total_j - top_j : 0) / sec);
  memset(m, 0, sizeof *m);
}

// --- JSON --------------------------------------------------------------------------------------------------------
#define ADD(...) do { int w_ = snprintf(buf + len, n - len, __VA_ARGS__); \
                      if (w_ < 0 || (size_t)w_ >= n - len) return -1; len += (size_t)w_; } while (0)

// Lunghezza della sequenza UTF-8 valida che comincia in s (1-4), 0 se non lo è.
static int utf8_len(const unsigned char *s) {
  int n = s[0] < 0x80 ? 1 : s[0] >= 0xc2 && s[0] <= 0xdf ? 2 : s[0] >= 0xe0 && s[0] <= 0xef ? 3 : s[0] >= 0xf0 && s[0] <= 0xf4 ? 4 : 0;
  for (int i = 1; i < n; i++) if ((s[i] & 0xc0) != 0x80) return 0;
  if ((s[0] == 0xe0 && s[1] < 0xa0) || (s[0] == 0xed && s[1] > 0x9f) || (s[0] == 0xf0 && s[1] < 0x90) || (s[0] == 0xf4 && s[1] > 0x8f)) return 0;
  return n;
}
// s tra virgolette come stringa JSON. Nomi e percorsi dei processi li sceglie chi li lancia: i caratteri di controllo
// vengono scritti come \u00XX e i byte che non sono UTF-8 valido come '?', così la riga resta una e resta leggibile.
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

// Risposta al comando "procs": una riga di JSON. paths[i] = percorso dell'eseguibile di v[i] ("" se non si sa).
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

// Stato per l'app Fan Monitor, in JSON su una riga, versione 2 (chi lo legge: app/Sources/FanMonitor/FancurveStatus.swift).
// state: "running", "asleep", "stopped"; act: cosa è applicato (ACT_*); t < 0: lettura fallita; manual_rpm: giri
// chiesti in manuale alla ventola 0. reason dice chi comanda: "curve", "manual", "apple" (profilo senza curva),
// "sensors" (massimo per sensori muti), "emergency" (massimo per temperatura: il nome resta quello della versione 1); energy: powermode letta per alimentatore e batteria (-1 non letta),
// energy_error: "" se va tutto bene; ev_seq = 0: nessun evento ancora.
typedef struct {
  const State *s; const char *state; int act; float t; const char *sensor; double now, wall; int pid;
  int nfans; const int *by_apple, *error;
  float manual_rpm;
  int on_battery, profile; const Settings *set;
  int energy[2]; const char *energy_error;
  const Manual *man;
  int awake, dark;  // dark: DarkWake (Power Nap), manuale sospeso e profili Apple sulla curva di moderate
  unsigned ev_seq; int ev_type; double ev_time;
} Status;

// Ritorna la lunghezza, -1 se buf è troppo piccolo (ne bastano 2 KB). Su un Mac senza ventole (nfans = 0) nessuna
// curva comanda: "curve" null, "reason" "apple", "fans" vuoto.
int status_json(char *buf, size_t n, const Status *st) {
  const State *s = st->s;
  const Curve *c = st->nfans ? running_curve(st->profile, st->dark) : NULL;
  size_t len = 0;
  char key[5] = "";
  for (int i = 0; st->t >= 0 && st->sensor && i < 4 && st->sensor[i]; i++) {  // chiave SMC: solo lettere e cifre nel JSON
    char ch = st->sensor[i];
    key[i] = (ch >= '0' && ch <= '9') || ((ch | 32) >= 'a' && (ch | 32) <= 'z') ? ch : '?';
    key[i + 1] = 0;
  }
  // level: quello applicato (LEVEL_MAX = massimo di sicurezza). Con un profilo Apple non c'è curva: livello 0.
  int max = st->act == ACT_MAX, warm = warming(s), level = c ? s->level : 0;
  int waiting = c && !warm && s->low_since > 0 && (st->act == ACT_CURVE || st->act == ACT_APPLE);
  float rpm = max ? -1 : st->act == ACT_MANUAL ? st->manual_rpm : st->act == ACT_CURVE && c ? c->rpm[level] : 0;
  ADD("{\"version\":2,\"pid\":%d,\"updated\":%.1f,\"state\":\"%s\",\"warming\":%s,\"warm_readings\":%d,",
      st->pid, st->wall, st->state, warm ? "true" : "false", s->warm);
  if (warm) ADD("\"average\":null,"); else ADD("\"average\":%.1f,", s->avg);
  if (st->t < 0) ADD("\"reading\":null,"); else ADD("\"reading\":%.1f,", st->t);
  ADD("\"sensor\":\"%s\",\"failed_readings\":%d,\"level\":%d,\"curve_level\":%d,\"target_rpm\":%.0f,\"reason\":\"%s\",",
      key, s->fails, max ? LEVEL_MAX : level, level, rpm,
      max ? (s->fails >= MAX_FAILS ? "sensors" : "emergency") : st->act == ACT_MANUAL ? "manual" : c ? "curve" : "apple");
  if (waiting) {
    int hold = hold_for(c, s->level, s->avg);
    double left = hold - (st->now - s->low_since);
    ADD("\"down_in\":%.0f,\"down_to_rpm\":%.0f,\"down_hold\":%d,", left > 0 ? left : 0,
        c->rpm[next_level(c, s->level, s->avg)], hold);
  } else ADD("\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,");
  if (c) {
    ADD("\"curve\":{\"thresholds\":[");
    for (int i = 0; i < NLEVELS - 1; i++) ADD("%s%.0f", i ? "," : "", c->thresh[i]);
    ADD("],\"rpm\":[");
    for (int i = 0; i < NLEVELS; i++) ADD("%s%.0f", i ? "," : "", c->rpm[i]);
    ADD("],\"hysteresis\":%d,\"hold\":%d,\"hold_far\":%d,\"emergency_on\":%.0f,\"emergency_off\":%.0f},", HYST, HOLD,
        HOLD_FAR, EMERG_ON, EMERG_OFF);
  } else ADD("\"curve\":null,");
  ADD("\"fans\":[");
  for (int f = 0; f < st->nfans; f++)
    ADD("%s{\"by_apple\":%s,\"error\":%s}", f ? "," : "", st->by_apple[f] ? "true" : "false", st->error[f] ? "true" : "false");
  ADD("],\"power_source\":\"%s\",\"profile\":\"%s\",\"profile_ac\":\"%s\",\"profile_battery\":\"%s\",",
      st->on_battery ? "battery" : "ac", PROFILE_ID[st->profile], PROFILE_ID[st->set->profile[0]],
      PROFILE_ID[st->set->profile[1]]);
  ADD("\"energy_mode\":{\"ac\":%d,\"battery\":%d,\"error\":", st->energy[0], st->energy[1]);
  if (st->energy_error && *st->energy_error) {
    int w = json_string(buf + len, n - len, st->energy_error);
    if (w < 0) return -1;
    len += (size_t)w;
  } else ADD("null");
  ADD("},\"manual\":{\"active\":%s,\"percent\":%d,\"until\":", st->man->active ? "true" : "false",
      st->man->active ? st->man->percent : 0);
  if (st->man->active && st->man->until > 0) ADD("%.1f", st->man->until_wall); else ADD("null");
  ADD("},\"keep_awake\":{\"enabled\":%s,\"active\":%s},\"dark\":%s,", st->set->keep_awake ? "true" : "false",
      st->awake ? "true" : "false", st->dark ? "true" : "false");
  ADD("\"event\":{\"seq\":%u,\"type\":\"%s\",\"time\":%.1f}}\n", st->ev_seq,
      st->ev_seq && st->ev_type >= 0 && st->ev_type < NEVENTS ? EVENT_ID[st->ev_type] : "", st->ev_seq ? st->ev_time : 0);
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

static void test_profiles(void) {
  const Curve *m = &MODERATE, *a = &AGGRESSIVE;
  assert(profile_index("low-power") == 0 && profile_index("apple") == 1 && profile_index("high-power") == 2);
  assert(profile_index("moderate") == 3 && profile_index("aggressive") == 4 && profile_index("Apple") == -1);
  assert(!profile_curve(P_LOW) && !profile_curve(P_APPLE) && !profile_curve(P_HIGH));
  assert(profile_curve(P_MODERATE) == m && profile_curve(P_AGGRESSIVE) == a && tracking_curve(P_APPLE) == m);
  // aggressive: soglie più basse e giri più alti a ogni livello; stessa isteresi
  float rpm[] = {0, 2800, 3500, 4300, 5000, -1}, at[] = {61, 62, 68, 74, 80, 86};
  for (int l = 0; l < NLEVELS; l++) assert(a->rpm[l] == rpm[l] && next_level(a, 0, at[l]) == l);
  assert(next_level(a, 2, 66) == 2 && next_level(a, 2, 63.9f) == 1);
  // la media di aggressive segue in fretta: un campione a 5 s pesa 1/3 invece di 1/6
  assert(fabsf(smooth(a, 60, 90, 5) - 70) < 0.01f && fabsf(smooth(m, 60, 90, 5) - 65) < 0.01f);
  assert(fabsf(smooth(a, 60, 90, 10) - (90 - 30 * 4.0f / 9)) < 0.01f);  // due campioni mancati: resta (2/3)^2
  // a 75 °C fissi: moderate va a 3200 quando la media ci arriva, aggressive a 4300 e ci arriva prima
  State s, g; double now = 1000, gnow = 1000;
  start(&s, m, now); start(&g, a, gnow);
  warm_up(&s, 50, &now); warm_up(&g, 50, &gnow);
  int sn = 0, gn = 0;
  while (sn < 100 && run(&s, 76, 1, &now) < 2) sn++;
  while (gn < 100 && run(&g, 76, 1, &gnow) < 3) gn++;
  assert(gn < sn && sn < 100 && g.c->rpm[g.level] == 4300 && s.c->rpm[s.level] == 3200);
  // cambio di profilo a caldo: il livello viene subito dalla media, senza i 3 minuti
  start(&s, m, now); warm_up(&s, 70, &now);
  assert(s.level == 1);
  use_curve(&s, a); assert(s.level == 2 && s.low_since == 0);
  use_curve(&s, m); assert(s.level == 1);
  run(&s, 50, 3, &now); assert(s.low_since > 0);  // in attesa di scendere: il cambio azzera l'attesa
  use_curve(&s, a); assert(s.low_since == 0 && s.level == level_for(a, s.avg));
}

static void test_manual(void) {
  State s; Manual m = {0}; double now = 1000; int ended = EV_NONE;
  start(&s, &MODERATE, now); warm_up(&s, 85, &now);
  // senza manuale: la curva, o Apple se il profilo non ne ha una
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_CURVE && decide(&m, &s, 0, 0, now, &ended) == ACT_APPLE);
  assert(manual_rpm(1200, 5700, 0) == 1200 && manual_rpm(1200, 5700, 100) == 5700 && manual_rpm(1000, 5000, 25) == 2000);
  // manuale a tempo: vale finché non scade, poi torna il profilo e lo dice una volta sola
  manual_on(&m, 40, 600, now, 5000);
  assert(m.until == now + 600 && m.until_wall == 5600);
  assert(decide(&m, &s, 1, 0, now + 599, &ended) == ACT_MANUAL && ended == EV_NONE);
  assert(decide(&m, &s, 1, 0, now + 600, &ended) == ACT_CURVE && ended == EV_MANUAL_OFF && !m.active);
  ended = EV_NONE;
  assert(decide(&m, &s, 1, 0, now + 605, &ended) == ACT_CURVE && ended == EV_NONE);
  // senza scadenza resta; "auto" lo spegne
  manual_on(&m, 0, 0, now, 5000);
  assert(m.until == 0 && decide(&m, &s, 0, 0, now + 1e6, &ended) == ACT_MANUAL);
  assert(manual_off(&m) == 1 && manual_off(&m) == 0 && decide(&m, &s, 0, 0, now, &ended) == ACT_APPLE);
  // sensori muti in manuale: massimo mentre mancano, poi di nuovo il manuale
  manual_on(&m, 30, 0, now, 5000);
  step(&s, -1, now += 5); step(&s, -1, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MANUAL);
  step(&s, -1, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MAX && m.active && ended == EV_NONE);
  step(&s, 85, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MANUAL);
  // emergenza: un picco solo non tocca il manuale, due di fila lo chiudono per sempre e mettono il massimo
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MANUAL && ended == EV_NONE);
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && !m.active);
  ended = EV_NONE;
  step(&s, 102, now += 5);
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MAX && ended == EV_NONE);
  step(&s, 98, now += 5);  // passata: riprende la curva, il manuale non torna da solo
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_CURVE && !m.active);
  // lo stesso con un profilo Apple: massimo finché l'emergenza non passa, poi di nuovo ad Apple
  manual_on(&m, 10, 0, now, 5000);
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && m.hold_max);
  step(&s, 103, now += 5);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_MAX);
  step(&s, 99, now += 5);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_APPLE && !m.hold_max);
  // profilo Apple senza manuale: nessun massimo nostro, nemmeno a 106 °C o con i sensori muti
  step(&s, 106, now += 5); step(&s, 106, now += 5);
  assert(s.emergency && decide(&m, &s, 0, 0, now, &ended) == ACT_APPLE);
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_APPLE && decide(&m, &s, 1, 0, now, &ended) == ACT_MAX);
  // chiesto con l'emergenza già in corso: finisce subito, con il massimo
  ended = EV_NONE; manual_on(&m, 50, 0, now, 5000);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX);
  // tempo scaduto nello stesso giro della seconda lettura a 106 °C, con un profilo Apple: vince l'emergenza, con il
  // suo massimo e il suo evento (prima le ventole tornavano ad Apple a 106 °C)
  start(&s, &MODERATE, now); warm_up(&s, 90, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 30, 10, now, 5000);
  step(&s, 106, now += 5);
  assert(decide(&m, &s, 0, 0, now, &ended) == ACT_MANUAL && ended == EV_NONE);
  step(&s, 106, now += 5);
  assert(now >= m.until && decide(&m, &s, 0, 0, now, &ended) == ACT_MAX && ended == EV_MANUAL_OFF_MAX && m.hold_max && !m.active);
  // DarkWake: il manuale è sospeso a qualunque temperatura e comanda la curva; al risveglio completo riprende
  start(&s, &MODERATE, now); warm_up(&s, 50, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 100, 0, now, 5000);
  assert(decide(&m, &s, 1, 1, now, &ended) == ACT_APPLE && m.active && ended == EV_NONE);  // chip freddo: ventole ad Apple, non al 100 %
  assert(decide(&m, &s, 1, 0, now, &ended) == ACT_MANUAL);
  manual_on(&m, 0, 0, now, 5000); run(&s, 90, 30, &now);                                   // manuale al minimo e carico in DarkWake
  assert(decide(&m, &s, 1, 1, now, &ended) == ACT_CURVE && s.level == 4 && m.active);
  step(&s, 106, now += 5); step(&s, 106, now += 5);                                        // emergenza in DarkWake: massimo dalla curva,
  assert(decide(&m, &s, 1, 1, now, &ended) == ACT_MAX && m.active && ended == EV_NONE);    // il manuale resta sospeso, non chiuso
  step(&s, 90, now += 5);
  assert(decide(&m, &s, 1, 1, now, &ended) == ACT_CURVE && decide(&m, &s, 1, 0, now, &ended) == ACT_MANUAL);
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);                              // sensori muti in DarkWake: massimo
  assert(decide(&m, &s, 1, 1, now, &ended) == ACT_MAX);
  manual_on(&m, 50, 60, now, 5000);                                                        // il tempo scade anche da sospeso
  assert(decide(&m, &s, 1, 1, now + 59, &ended) == ACT_MAX && m.active && decide(&m, &s, 1, 1, now + 60, &ended) == ACT_MAX);
  assert(!m.active && ended == EV_MANUAL_OFF);
  // in DarkWake i profili Apple hanno la curva di moderate; da svegli nessuna
  assert(running_curve(P_APPLE, 1) == &MODERATE && running_curve(P_LOW, 1) == &MODERATE && running_curve(P_HIGH, 1) == &MODERATE);
  assert(!running_curve(P_APPLE, 0) && running_curve(P_AGGRESSIVE, 1) == &AGGRESSIVE && running_curve(P_MODERATE, 0) == &MODERATE);
  // dopo lo stop (l'orologio monotono conta anche quello): riprende se il tempo non è scaduto
  start(&s, &MODERATE, now); warm_up(&s, 50, &now); ended = EV_NONE; m = (Manual){0};
  manual_on(&m, 60, 3600, now, 5000);
  assert(decide(&m, &s, 1, 0, now + 1800, &ended) == ACT_MANUAL);
  assert(decide(&m, &s, 1, 0, now + 7200, &ended) == ACT_APPLE && ended == EV_MANUAL_OFF);
}

static void test_awake(void) {
  Awake a = {0, 0};
  assert(!awake_step(&a, 1, 1, 67.9f, 100) && awake_step(&a, 1, 1, 68, 105));  // da 68 in su
  assert(awake_step(&a, 1, 1, 65, 110) && a.low_since == 0);                   // tra 64 e 68 resta, senza conto
  assert(awake_step(&a, 1, 1, 63, 200) && awake_step(&a, 1, 1, 63, 379));      // sotto 64: 3 minuti di fila
  assert(awake_step(&a, 1, 1, 64.5f, 380) && a.low_since == 0);                // risale sopra 64: il conto riparte
  assert(awake_step(&a, 1, 1, 60, 400) && awake_step(&a, 1, 1, 60, 579) && !awake_step(&a, 1, 1, 60, 580));
  assert(!awake_step(&a, 1, 1, 66, 600));                                      // spento, 66 non basta a riaccendere
  assert(awake_step(&a, 1, 1, 90, 605) && awake_step(&a, 1, 0, 0, 610));       // in ripartenza resta com'è
  assert(!awake_step(&a, 0, 1, 90, 615) && !a.active);                         // batteria o impostazione spenta: subito
}

static void test_settings(void) {
  Settings s; char buf[256];
  settings_parse("", &s);
  assert(s.profile[0] == P_MODERATE && s.profile[1] == P_MODERATE && s.keep_awake == 1);  // le sicurezze valgono anche a batteria
  assert(s.saved_powermode[0] == -1 && s.saved_powermode[1] == -1);
  settings_parse("profile_ac=aggressive\nprofile_battery=low-power\nkeep_awake=0\nsaved_powermode_ac=2\n"
                 "saved_powermode_battery=0\n", &s);
  assert(s.profile[0] == P_AGGRESSIVE && s.profile[1] == P_LOW && !s.keep_awake);
  assert(s.saved_powermode[0] == 2 && s.saved_powermode[1] == 0);
  assert(settings_format(buf, sizeof buf, &s) > 0);
  Settings back; settings_parse(buf, &back);
  assert(!memcmp(&s, &back, sizeof s) && settings_format(buf, 20, &s) == -1);
  // righe non valide, chiavi sconosciute, valori fuori campo, riga lunghissima, ultima riga senza fine riga
  char junk[600] = "profile_ac=turbo\nkeep_awake=2\nsaved_powermode_ac=3\nsaved_powermode_battery=-2\nnonsense\n=x\nfoo=bar\n";
  size_t n = strlen(junk);
  memset(junk + n, 'x', 400); strcpy(junk + n + 400, "\nprofile_battery=high-power");
  settings_parse(junk, &s);
  assert(s.profile[0] == P_MODERATE && s.profile[1] == P_HIGH && s.keep_awake == 1);
  assert(s.saved_powermode[0] == -1 && s.saved_powermode[1] == -1);
  settings_parse("keep_awake=0 \nprofile_ac= apple\n", &s);  // niente spazi tollerati
  assert(s.keep_awake == 1 && s.profile[0] == P_MODERATE);

  // modalità energetica: low-power la porta a 1 e salva quella trovata, una volta sola; cambiando profilo la rimette
  int saved = -1, mode[2];
  assert(energy_want(P_LOW) == 1 && energy_want(P_HIGH) == 2 && energy_want(P_APPLE) == -1 && energy_want(P_MODERATE) == -1);
  assert(energy_plan(P_MODERATE, 0, &saved) == -1 && saved == -1);
  assert(energy_plan(P_LOW, 0, &saved) == 1 && saved == 0);
  assert(energy_plan(P_LOW, 1, &saved) == -1 && saved == 0);         // riletta: è passata
  assert(energy_plan(P_HIGH, 1, &saved) == 2 && saved == 0);         // da low a high: resta salvata quella di partenza
  assert(energy_plan(P_HIGH, 1, &saved) == 2);                       // riletta e non è cambiata: pmset l'ha rifiutata
  assert(energy_plan(P_APPLE, 2, &saved) == 0 && saved == 0);        // si rimette quella salvata
  assert(energy_plan(P_APPLE, 0, &saved) == -1 && saved == -1);      // rimessa: dimenticata
  assert(energy_plan(P_LOW, 1, &saved) == -1 && saved == -1);        // era già in risparmio: niente da salvare
  assert(energy_plan(P_AGGRESSIVE, 1, &saved) == -1);                // e niente da rimettere
  assert(energy_plan(P_LOW, -1, &saved) == -1 && saved == -1);       // non letta: non si tocca
  parse_powermode("Battery Power:\n Sleep On Power Button 1\n powermode            1\n sleep                1\n"
                  "AC Power:\n sleep                0\n powermode            2\n", mode);
  assert(mode[0] == 2 && mode[1] == 1);
  parse_powermode("Battery Power:\n sleep 1\n powermode 0\nAC Power:\n sleep 0\n lowpowermode 1\nSystem-wide power settings:\n powermode 2\n", mode);
  assert(mode[0] == -1 && mode[1] == 0);  // la riga manca: non si sa (non è 0), e allora energy_plan non tocca niente
  saved = -1; assert(energy_plan(P_LOW, mode[0], &saved) == -1 && saved == -1);
  parse_powermode("AC Power:\n powermode 7\n powermode x\n", mode);
  assert(mode[0] == -1 && mode[1] == -1);  // Mac senza batteria; valori assurdi ignorati
  parse_powermode("", mode);
  assert(mode[0] == -1 && mode[1] == -1);
}

static const char *cmd_err(const char *line, Command *c) { return parse_command(line, strlen(line), c); }
static void test_commands(void) {
  Command c; size_t n = 0; const char *err = NULL;
  assert(!cmd_err("profile ac aggressive", &c) && c.kind == CMD_PROFILE && c.source == 0 && c.profile == P_AGGRESSIVE);
  assert(!cmd_err("profile battery low-power", &c) && c.source == 1 && c.profile == P_LOW);
  assert(!cmd_err("manual 0 0", &c) && c.kind == CMD_MANUAL && c.percent == 0 && c.seconds == 0);
  assert(!cmd_err("manual 100 86400", &c) && c.percent == 100 && c.seconds == 86400);
  assert(!cmd_err("auto", &c) && c.kind == CMD_AUTO && !cmd_err("procs", &c) && c.kind == CMD_PROCS);
  assert(!cmd_err("keep-awake on", &c) && c.kind == CMD_KEEP_AWAKE && c.on == 1);
  assert(!cmd_err("keep-awake off", &c) && c.on == 0);
  const char *bad[] = {"", " ", "auto ", " auto", "auto  ", "AUTO", "auto x", "procs 1", "profile", "profile ac",
                       "profile ac moderate x", "profile  ac moderate", "profile usb moderate", "profile ac turbo",
                       "manual", "manual 50", "manual 101 0", "manual 50 86401", "manual -1 0", "manual +5 0",
                       "manual 5.0 0", "manual 050 0", "manual 50 0x10", "manual 50 1e3", "manual 99999999999 0",
                       "manual 50 4294967296", "manual 50\t0", "keep-awake", "keep-awake yes", "keep-awake on off",
                       "shutdown", "auto\r", ("pr\xc3\xb2" "cs"), "manual 50 0;auto"};
  for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) assert(cmd_err(bad[i], &c));
  assert(!strcmp(cmd_err("profile ac turbo", &c), "unknown profile") && !strcmp(cmd_err("reboot", &c), "unknown command"));
  assert(!strcmp(cmd_err("manual 101 0", &c), "bad value") && !strcmp(cmd_err("auto ", &c), "malformed"));
  assert(parse_command("auto\0x", 6, &c));  // un NUL in mezzo non accorcia la riga
  char big[400]; memset(big, 'a', sizeof big);
  assert(!strcmp(parse_command(big, 256, &c), "too long") && !strcmp(parse_command(big, 255, &c), "unknown command"));
  // manuale chiesto in emergenza: rifiutato; gli altri comandi passano
  State hot = {.emergency = 1}, cool = {0};
  assert(!cmd_err("manual 50 0", &c) && !strcmp(command_refusal(&c, &hot, 2), "max-cooling") && !command_refusal(&c, &cool, 2));
  assert(!strcmp(command_refusal(&c, &cool, 0), "no fans"));  // Mac senza ventole
  assert(!cmd_err("auto", &c) && !command_refusal(&c, &hot, 2) && !cmd_err("profile ac apple", &c) && !command_refusal(&c, &hot, 0));
  // amministratori ricordati 5 minuti per uid, i no compresi; poi si richiede
  static AdminCache ac;
  assert(admin_cached(&ac, 501, 100) == -1 && admin_cached(&ac, 0, 100) == -1);
  admin_remember(&ac, 501, 1, 100, ADMIN_TTL); admin_remember(&ac, 502, 0, 100, ADMIN_TTL);
  assert(admin_cached(&ac, 501, 399) == 1 && admin_cached(&ac, 502, 399) == 0 && admin_cached(&ac, 503, 399) == -1);
  assert(admin_cached(&ac, 501, 400) == -1 && admin_cached(&ac, 502, 400) == -1);
  admin_remember(&ac, 501, 0, 400, ADMIN_TTL);  // richiesto di nuovo: la risposta nuova prende il posto della vecchia
  assert(admin_cached(&ac, 501, 401) == 0 && ac.next == 2);
  for (unsigned u = 600; u < 600 + ADMIN_SLOTS; u++) admin_remember(&ac, u, 1, 401, ADMIN_TTL);  // più uid che posti: escono i più vecchi
  assert(admin_cached(&ac, 501, 402) == -1 && admin_cached(&ac, 607, 402) == 1 && admin_cached(&ac, 600, 402) == 1);
  admin_remember(&ac, 700, 0, 500, ADMIN_FAIL_TTL);  // domanda fallita: no, ma solo per poco
  assert(admin_cached(&ac, 700, 529) == 0 && admin_cached(&ac, 700, 530) == -1);
  // giro chiesto da un comando: subito, ma mai a meno di 1 s da quello prima; senza comandi alla scadenza
  assert(cycle_due(105, 105, 100, 0) && !cycle_due(104.9, 105, 100, 0) && cycle_due(101, 105, 100, 1));
  assert(!cycle_due(100.02, 105, 100, 1) && !cycle_due(100.99, 105, 100, 1) && cycle_due(100.5, 100.4, 100, 0));
  // la riga dal socket: completa solo con il fine riga in fondo, entro 256 byte
  assert(request_scan("auto\n", 5, &n, &err) == 1 && n == 4);
  assert(request_scan("\n", 1, &n, &err) == 1 && n == 0);
  assert(request_scan("aut", 3, &n, &err) == 0 && request_scan("", 0, &n, &err) == 0);
  assert(request_scan("auto\nauto\n", 10, &n, &err) == -1 && !strcmp(err, "malformed"));
  assert(request_scan(big, 255, &n, &err) == 0);
  assert(request_scan(big, 256, &n, &err) == -1 && !strcmp(err, "too long"));
  big[255] = '\n';
  assert(request_scan(big, 256, &n, &err) == 1 && n == 255);
}

static void test_rings(void) {
  uint8_t h[RING_HEADER], want_h[RING_HEADER] = {'F', 'T', '5', 'S', 1, 0, 0, 0, 48, 0, 0, 0, 0xd0, 2, 0, 0, 7, 0, 0, 0, 0xd0, 2};
  uint32_t next = 9, count = 9;
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 7, 720);
  assert(sizeof h == 32 && !memcmp(h, want_h, 32));
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count) == 0 && next == 7 && count == 720);
  assert(ring_header_parse(h, "FT1M", TEMP_REC, 720, &next, &count) && ring_header_parse(h, "FT5S", 40, 720, &next, &count));
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 10080, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 720, 3);   // next fuori dall'anello
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));
  ring_header_pack(h, "FT5S", TEMP_REC, 720, 3, 721);   // più record della capacità
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));
  h[4] = 2;                                             // versione sconosciuta
  assert(ring_header_parse(h, "FT5S", TEMP_REC, 720, &next, &count));

  // record delle temperature: 48 byte, ogni campo al suo posto
  uint8_t t[TEMP_REC + 1]; t[TEMP_REC] = 0xee;
  TempRec r = {1796209975.5, 71.5f, 60, 80, {2500, 2600}, -1, 6, 4, 0x0b};
  temp_pack(t, &r);
  double d; float f[6];
  memcpy(&d, t, 8); memcpy(f, t + 8, 24);  // la macchina è little endian come il file
  assert(sizeof t == 49 && t[TEMP_REC] == 0xee && d == r.time);
  assert(f[0] == 71.5f && f[1] == 60 && f[2] == 80 && f[3] == 2500 && f[4] == 2600 && f[5] == -1);
  assert(t[32] == 6 && t[33] == 4 && t[34] == 0x0b);
  for (int i = 35; i < TEMP_REC; i++) assert(t[i] == 0);
  assert(t[8] == 0 && t[9] == 0 && t[10] == 0x8f && t[11] == 0x42);  // 71.5f = 0x428f0000, byte basso per primo

  // evento: 16 byte
  uint8_t e[EVENT_REC + 1]; e[EVENT_REC] = 0xee;
  event_pack(e, 1796209975.5, 0x01020304, EV_MANUAL_ON, 40);
  memcpy(&d, e, 8);
  uint8_t tail[] = {4, 3, 2, 1, 1, 0, 40, 0};
  assert(sizeof e == 17 && d == 1796209975.5 && !memcmp(e + 8, tail, 8) && e[EVENT_REC] == 0xee);
  uint32_t seq; int type;
  event_unpack(e, &d, &seq, &type);
  assert(d == 1796209975.5 && seq == 0x01020304 && type == EV_MANUAL_ON);
  assert(EV_PROFILE == 0 && EV_MANUAL_OFF_MAX == 3 && EV_MAX_OFF == 5 && EV_WAKE == 7);
  // ripresa della numerazione: vale il numero più alto, ovunque sia nell'anello; record vuoti o assurdi non contano
  uint8_t evs[5 * EVENT_REC] = {0};
  assert(events_last(evs, 5, &type, &d) == 0 && events_last(evs, 0, &type, &d) == 0);
  event_pack(evs, 300, 4099, EV_SLEEP, 0); event_pack(evs + EVENT_REC, 310, 4100, EV_WAKE, 0);  // l'anello ha fatto il giro
  event_pack(evs + 2 * EVENT_REC, 100, 4097, EV_MANUAL_ON, 30); event_pack(evs + 3 * EVENT_REC, 200, 4098, EV_MANUAL_OFF, 0);
  event_pack(evs + 4 * EVENT_REC, 400, 9999, 77, 0);                                           // tipo sconosciuto
  assert(events_last(evs, 5, &type, &d) == 4100 && type == EV_WAKE && d == 310);
  assert(events_last(evs + 2 * EVENT_REC, 2, &type, &d) == 4098 && type == EV_MANUAL_OFF && d == 200);
  assert(!strcmp(EVENT_ID[EV_MANUAL_OFF_MAX], "manual_off_max_cooling"));

  // processi del minuto: 400 byte, 8 voci da 48; il nome resta chiuso da NUL anche se riempie i 32 byte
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

  // raccolta dei campioni: un record ogni 5 s anche con giri a 1 s; letture mancanti fuori da minimo e massimo
  TempAcc a; TempRec out;
  temp_acc_reset(&a, 100);
  assert(!temp_acc_close(&a, 105, 5, 1, &out));  // nessun campione: nessun record, e l'intervallo riparte
  TempRec x = {0, 70, 72, 72, {2000, -1}, 2500, 1, 3, 1};
  temp_acc_add(&a, &x);
  assert(!temp_acc_close(&a, 107, 5, 1, &out));
  x.avg = 72; x.rmin = x.rmax = 90; x.rpm[0] = 3000; x.target = 3200; x.level = 2; x.flags = 4;
  temp_acc_add(&a, &x);
  x.avg = -1; x.rmin = x.rmax = -1; x.rpm[0] = -1; x.flags = 8;
  temp_acc_add(&a, &x);
  assert(temp_acc_close(&a, 109.6, 5, 1234.5, &out));
  assert(out.time == 1234.5 && out.avg == 71 && out.rmin == 72 && out.rmax == 90 && out.rpm[0] == 2500 && out.rpm[1] == 0);
  assert(out.target == 3200 && out.level == 2 && out.profile == 3 && out.flags == 13);
  assert(a.n == 0 && a.since == 109.6);
  x.flags = 8; temp_acc_add(&a, &x);  // solo letture fallite: zeri, con il flag dei sensori
  assert(temp_acc_close(&a, 115, 5, 1240, &out) && out.avg == 0 && out.rmin == 0 && out.rmax == 0 && out.flags == 8);
}

static void test_procs(void) {
  // consumo dai contatori: stesso processo, pid riusato, nato nell'intervallo, mai visto prima
  Proc prev = {.pid = 10, .start = 500, .energy_nj = 1000000000, .cpu_ns = 2000000000};
  Proc cur = {.pid = 10, .start = 500, .energy_nj = 11000000000, .cpu_ns = 32000000000};
  proc_rate(&cur, &prev, 900, 5);
  assert(cur.watts == 2 && cur.cpu == 600);
  cur.start = 950; proc_rate(&cur, &prev, 900, 5);   // pid riusato da un processo nato dopo: conta per intero
  assert(fabsf(cur.watts - 2.2f) < 1e-5f);
  proc_rate(&cur, NULL, 900, 5); assert(fabsf(cur.watts - 2.2f) < 1e-5f);
  cur.start = 100; proc_rate(&cur, NULL, 900, 5);    // più vecchio del campione prima e mai visto: zero
  assert(cur.watts == 0 && cur.cpu == 0);
  cur.start = 500; cur.energy_nj = 5; proc_rate(&cur, &prev, 900, 5);  // contatore tornato indietro: zero
  assert(cur.watts == 0);
  cur.energy_nj = 11000000000; proc_rate(&cur, &prev, 900, 0); assert(cur.watts == 0);  // primo campionamento
  Proc v[5] = {{.pid = 3, .watts = 1}, {.pid = 7, .watts = 9}, {.pid = 20, .watts = 0}, {.pid = 21, .watts = 4}, {.pid = 90, .watts = 9}};
  assert(proc_find(v, 5, 21) == &v[3] && proc_find(v, 5, 3) == &v[0] && proc_find(v, 5, 90) == &v[4]);
  assert(!proc_find(v, 5, 8) && !proc_find(v, 0, 3));
  int idx[3];
  assert(top_procs(v, 5, idx, 3) == 3 && idx[0] == 1 && idx[1] == 4 && idx[2] == 3);
  assert(top_procs(v, 2, idx, 3) == 2 && idx[0] == 1 && idx[1] == 0 && top_procs(v, 0, idx, 3) == 0);

  // java: la classe principale tra gli argomenti; l'ambiente non conta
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

  // Claude Code: il processo si chiama come la versione, il percorso dice cos'è
  char cname[33] = "2.1.334";
  claude_name(cname, "/Users/u/.local/share/claude/versions/2.1.334"); assert(!strcmp(cname, "Claude Code 2.1.334"));
  strcpy(cname, "2.1.334"); claude_name(cname, "/opt/tool/2.1.334"); assert(!strcmp(cname, "2.1.334"));
  claude_name(cname, "/Users/u/.local/share/claude/versions/2.1.333"); assert(!strcmp(cname, "2.1.334"));

  // il minuto: 12 campioni da 5 s, 10 nomi; restano i primi 8 e il resto va in "altro"
  static MinuteAcc m; ProcsRec r; char name[16];
  for (int t = 0; t < 12; t++) {
    m.seconds += 5;
    for (int i = 0; i < 10; i++) {
      snprintf(name, sizeof name, "p%d", i);
      minute_add(&m, name, i + 1, 10 * i, 1048576.0 * 100, 5, t == 0);
    }
    minute_add(&m, "cc", 6.5, 50, 1048576.0 * 20, 5, 1);  // compilatori brevi: ogni volta un pid nuovo, stesso nome
    if (t < 6) minute_add(&m, "p9", 2, 0, 0, 5, t == 0);  // un secondo p9, per mezzo minuto
  }
  minute_close(&m, 777, &r);
  assert(r.time == 777 && fabsf(r.total_watts - 62.5f) < 1e-3f && fabsf(r.other_watts - (1 + 2 + 3)) < 1e-3f);
  assert(!strcmp(r.top[0].name, "p9") && fabsf(r.top[0].watts - 11) < 1e-4f && r.top[0].count == 2);
  assert(fabsf(r.top[0].cpu - 90) < 1e-3f && fabsf(r.top[0].memory_mb - 100) < 1e-3f);
  assert(!strcmp(r.top[1].name, "p8") && !strcmp(r.top[7].name, "p3") && r.top[7].watts == 4);
  int cc = 0;
  for (int i = 0; i < PROCS_TOP; i++) if (!strcmp(r.top[i].name, "cc")) cc = i;
  assert(cc == 4 && r.top[cc].count == 12 && fabsf(r.top[cc].watts - 6.5f) < 1e-4f && fabsf(r.top[cc].memory_mb - 20) < 1e-3f);
  assert(m.n == 0 && m.total_j == 0);  // pronto per il minuto dopo
  // meno di 8 nomi: le voci libere hanno il nome vuoto; chi non ha consumato non entra
  m.seconds = 60; minute_add(&m, "solo", 3, 1, 0, 60, 1); minute_add(&m, "idle", 0, 0, 5e8, 60, 1);
  minute_close(&m, 778, &r);
  assert(!strcmp(r.top[0].name, "solo") && r.top[0].watts == 3 && r.top[1].name[0] == 0 && r.other_watts == 0);
  // più nomi di quanti ne tiene: il consumo in più resta nel totale e finisce in "altro"
  m.seconds = 60;
  for (int i = 0; i < NAMES_MAX + 4; i++) { snprintf(name, sizeof name, "n%d", i); minute_add(&m, name, 1, 0, 0, 60, 1); }
  minute_close(&m, 779, &r);
  assert(fabsf(r.total_watts - (NAMES_MAX + 4)) < 1e-3f && fabsf(r.other_watts - (NAMES_MAX - 4)) < 1e-3f);

  // risposta a "procs": una riga, nomi e percorsi con caratteri scomodi resi innocui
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
}

int main(void) {
  const Curve *m = &MODERATE;
  // sensori
  assert(is_chip_sensor("Tp00") && is_chip_sensor("TPD0") && is_chip_sensor("TCMb") && is_chip_sensor("TVD0"));
  assert(!is_chip_sensor("TVMX") && !is_chip_sensor("TVmS") && !is_chip_sensor("TVS1") && !is_chip_sensor("TaLP"));
  // gli altri chip: core E (M1-M4), le quadruple di M1 base, TCMz; i minimi e massimi dall'avvio di Tf no
  assert(is_chip_sensor("Te05") && is_chip_sensor("Tp2z") && is_chip_sensor("Te3z") && is_chip_sensor("TCMz"));
  assert(is_chip_sensor("Tf04") && is_chip_sensor("Tf0E") && is_chip_sensor("TfC5") && is_chip_sensor("TfCD"));
  assert(!is_chip_sensor("Tf06") && !is_chip_sensor("Tf16") && !is_chip_sensor("Tf45") && !is_chip_sensor("Th1z"));

  // curva e isteresi; il livello più alto è il massimo
  assert(m->rpm[0] == 0 && m->rpm[NLEVELS - 1] < 0);
  assert(next_level(m, 0, 50) == 0 && next_level(m, 0, 69) == 1 && next_level(m, 0, 99) == NLEVELS - 1);
  assert(next_level(m, 2, 73) == 2);   // 73 < 75 ma non di 4 gradi: resta
  assert(next_level(m, 2, 70) == 1);   // 70 + 4 < 75: scende
  assert(next_level(m, 3, 40) == 0);   // raffreddato del tutto: automatico in un colpo
  double ls = 0;
  assert(held_level(m, 2, 70, 100, &ls) == 2 && held_level(m, 2, 70, 250, &ls) == 2);  // un livello: attende 3 minuti
  assert(held_level(m, 2, 77, 260, &ls) == 2 && ls == 0);                              // risale: l'attesa riparte
  assert(held_level(m, 2, 70, 270, &ls) == 2 && held_level(m, 2, 70, 449, &ls) == 2 && held_level(m, 2, 70, 450, &ls) == 1);
  // due livelli o più sotto: basta 1 minuto, e scende al livello che la media chiede
  assert(hold_for(m, 3, 76) == HOLD && hold_for(m, 3, 70) == HOLD_FAR && hold_for(m, 3, 85) == HOLD);
  assert(held_level(m, 3, 60, 100, &ls) == 3 && held_level(m, 3, 60, 159, &ls) == 3 && held_level(m, 3, 60, 160, &ls) == 0);
  // crollo che a metà torna un salto di un livello solo: 3 minuti interi, contati dall'inizio di prima
  assert(ls == 0 && held_level(m, 3, 60, 100, &ls) == 3 && held_level(m, 3, 76, 130, &ls) == 3 && ls == 100);
  assert(held_level(m, 3, 76, 165, &ls) == 3 && held_level(m, 3, 76, 279, &ls) == 3 && held_level(m, 3, 76, 280, &ls) == 2);
  // crollo interrotto dalla media che torna sopra soglia meno isteresi: l'attesa riparte da capo, come sempre
  assert(held_level(m, 3, 60, 100, &ls) == 3 && held_level(m, 3, 79, 130, &ls) == 3 && ls == 0);
  assert(held_level(m, 3, 60, 140, &ls) == 3 && held_level(m, 3, 60, 199, &ls) == 3 && held_level(m, 3, 60, 200, &ls) == 0);
  assert(smooth(m, 60, 90, 5) < 66);   // un picco di 5 s sposta poco la media
  assert(smooth(m, 70, 100, 20) > 84); // dopo 20 s senza letture quella nuova pesa di più (sarebbe 75 con 1/6)

  State s; double now = 1000;
  // partenza con un picco (91 °C) e poi chip tiepido: resta in automatico, la media delle 5 letture è 58
  start(&s, m, now);
  float spike[] = {91, 50, 50, 50, 50};
  for (int i = 0; i < WARM; i++) { assert(warming(&s)); assert(step(&s, spike[i], now += 1) == 0); }
  assert(!warming(&s) && s.avg > 58 && s.avg < 59);
  // a 99 °C prolungati la curva arriva da sola al massimo
  assert(run(&s, 99, 30, &now) == NLEVELS - 1);
  // l'emergenza vale anche durante la partenza: 106 due volte di fila -> massimo subito
  start(&s, m, now);
  assert(step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0 && step(&s, 50, now += 1) == 0);
  assert(step(&s, 106, now += 1) == 0 && step(&s, 106, now += 1) == LEVEL_MAX);
  // partenza con il chip caldo: alla quinta lettura il livello giusto, senza isteresi né attese
  start(&s, m, now);
  assert(warm_up(&s, 85, &now) == 3);
  // emergenza su picchi veri: da tiepido (60), un solo picco a 106 non basta, due di fila sì;
  // tra 100 e 105 resta il massimo; sotto 100 si torna alla curva (qui 3200) senza attese
  now += 3600; start(&s, m, now);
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
  start(&s, m, now); warm_up(&s, 85, &now);
  now += 3600;
  for (int i = 0; i < WARM - 1; i++) assert(step(&s, 90, now += 1) == 3);
  assert(step(&s, 90, now += 1) == 4);
  // partenza senza sensori: alla terza lettura fallita, massimo
  start(&s, m, now);
  assert(step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == 0 && step(&s, -1, now += 1) == LEVEL_MAX);
  // risveglio caldo con una prima lettura bassa: un secondo ad Apple, poi di nuovo il livello di prima (4000), e
  // alla quinta lettura quello della media (88.4 -> 4800)
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  float low_first[] = {62, 95, 95, 95, 95}; int want_low_first[] = {0, 3, 3, 3, 4};
  for (int i = 0; i < WARM; i++) assert(step(&s, low_first[i], now += 1) == want_low_first[i]);
  // a fine ripartenza conta la media delle 5 letture, non l'ultima (60) né il livello di prima (4000): 88 -> 4800
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  float last_low[] = {95, 95, 95, 95, 60};
  for (int i = 0; i < WARM; i++) step(&s, last_low[i], now += 1);
  assert(s.level == 4);
  // letture intermittenti durante la ripartenza: dopo 10 s chiude con quelle che ha
  start(&s, m, now); warm_up(&s, 85, &now); now += 3600;
  assert(step(&s, 90, now += 1) == 3 && step(&s, -1, now += 1) == 3 && step(&s, -1, now += 5) == 3);
  assert(step(&s, 90, now += 5) == 4 && !warming(&s));
  // una lettura fallita in mezzo non interrompe la serie dei 105 °C
  start(&s, m, now); warm_up(&s, 60, &now);
  assert(step(&s, 106, now += 5) == 0 && step(&s, -1, now += 5) == 0 && step(&s, 106, now += 5) == LEVEL_MAX);

  // il caso del 2 dic: al massimo con la media a 95, il carico finisce e le letture crollano a 60. Le ventole
  // restano al massimo 1 minuto dall'inizio dell'attesa (non 3), poi vanno dritte ad Apple; vale per le due curve
  const Curve *both[] = {&MODERATE, &AGGRESSIVE};
  for (int k = 0; k < 2; k++) {
    start(&s, both[k], now); warm_up(&s, 97, &now);
    assert(s.level == NLEVELS - 1);
    double since = 0; int n = 0;
    while (n++ < 100 && s.level == NLEVELS - 1) { step(&s, 60, now += 5); if (!since) since = s.low_since; }
    assert(since > 0 && now - since == HOLD_FAR && s.avg > 60 && s.avg < 65);
    assert(s.level == (k ? 1 : 0));  // 64 °C: Apple per moderate, il primo gradino (da 62) per aggressive
  }
  // e lo stato dice quale attesa vale: a 20 s dall'inizio di un crollo manca 40 s, non 160
  char fjs[2048]; int fa[2] = {0, 0};
  Settings fset = SETTINGS_DEFAULT; Manual fman = {0};
  start(&s, m, now); warm_up(&s, 97, &now);
  while (!s.low_since) step(&s, 60, now += 5);
  run(&s, 60, 4, &now);
  Status far = {.s = &s, .state = "running", .act = ACT_CURVE, .t = 60, .sensor = "TVD0", .now = now, .wall = 1.5e9,
                .nfans = 2, .by_apple = fa, .error = fa, .profile = P_MODERATE, .set = &fset, .energy_error = "", .man = &fman};
  assert(hold_for(m, s.level, s.avg) == HOLD_FAR && status_json(fjs, sizeof fjs, &far) > 0);
  assert(strstr(fjs, "\"target_rpm\":-1,\"reason\":\"curve\",\"down_in\":40,\"down_to_rpm\":") && strstr(fjs, ",\"down_hold\":60,"));

  // ventola: resta ad Apple solo se in automatico gira già almeno quanto la curva
  assert(fan_decision(0, 4800, 2500, 0) == 2 && fan_decision(0, 2460, 2500, 0) == 2);
  assert(fan_decision(0, 0, 2500, 0) == 1 && fan_decision(-1, 4800, 2500, 0) == 0 && fan_decision(-1, 1200, 2500, 0) == 1);
  assert(fan_decision(0, NAN, 2500, 0) == 1 && fan_decision(0, INFINITY, 2500, 0) == 1);
  assert(fan_decision(1, 2550, 2500, 0) == 0 && fan_decision(1, 3200, 2500, 0) == 1);
  // con Ftst a 1 nessuna ventola resta in automatico; quelle già nostre non si riscrivono
  assert(fan_decision(0, 4800, 2500, 1) == 1 && fan_decision(1, 2550, 2500, 1) == 0);
  // macOS che non cede le ventole: sblocco con Ftst, attesa, poi 10 minuti ad Apple
  Take tk = {0};
  assert(take_step(&tk, 0, 0, 0, 100) == TAKE_NONE && !tk.waiting);
  assert(take_step(&tk, 1, 0, 0, 105) == TAKE_UNLOCK && tk.waiting && tk.fast);
  assert(take_step(&tk, 1, 1, 0, 106) == TAKE_WAIT && take_step(&tk, 1, 1, 0, 134) == TAKE_WAIT);
  assert(take_step(&tk, 0, 1, 0, 135) == TAKE_NONE && !tk.waiting && tk.until == 0);  // ha ceduto in tempo
  assert(take_step(&tk, 1, 0, 0, 200) == TAKE_UNLOCK && take_step(&tk, 1, 1, 0, 229) == TAKE_WAIT);
  assert(take_step(&tk, 1, 1, 0, 230) == TAKE_YIELD && !tk.waiting && tk.until == 230 + YIELD_FOR);
  // al massimo (top) la pausa non si prende: dopo l'attesa si ridà tutto e il giro dopo si ricomincia
  tk = (Take){0};
  assert(take_step(&tk, 1, -1, 1, 0) == TAKE_WAIT && !tk.fast && take_step(&tk, 1, -1, 1, 29) == TAKE_WAIT);
  assert(take_step(&tk, 1, -1, 1, 30) == TAKE_YIELD && tk.until == 0 && take_step(&tk, 1, -1, 1, 35) == TAKE_WAIT);
  tk = (Take){0};  // senza la chiave Ftst (-1), o con Ftst già a 1: si aspetta soltanto
  assert(take_step(&tk, 1, -1, 0, 0) == TAKE_WAIT && take_step(&tk, 1, -1, 0, 30) == TAKE_YIELD && tk.until == 30 + YIELD_FOR);
  tk = (Take){0};
  assert(take_step(&tk, 1, 1, 0, 0) == TAKE_WAIT);
  // ventole riprese da macOS: tre volte in 5 minuti si riprendono, alla quarta si cede; quelle vecchie non contano
  tk = (Take){0};
  assert(!take_lost(&tk, 1000) && !take_lost(&tk, 1100) && !take_lost(&tk, 1200) && take_lost(&tk, 1290));
  assert(tk.until == 1290 + YIELD_FOR && tk.lost == 0);
  assert(!take_lost(&tk, 2000) && !take_lost(&tk, 2100) && !take_lost(&tk, 2200) && !take_lost(&tk, 2301) && tk.lost == 1);
  // lettura dei sensori: sensori muti e valori troppo alti contano come guasti; oltre un quarto, lettura fallita
  Reading r = READING_START;
  for (int i = 0; i < 137; i++) reading_add(&r, 1, 50 + i % 7, i);
  reading_add(&r, 1, 0, 137);  // TfCB su questo Mac sta fisso a 0: spento, non guasto
  assert(reading_result(&r) == 56 && r.bad == 0 && r.off == 1 && reading_live(&r) == 137);
  r = READING_START;
  reading_add(&r, 1, 80, 0); reading_add(&r, 1, 90, 1); reading_add(&r, 0, 0, 2); reading_add(&r, 1, NAN, 3);
  assert(reading_result(&r) == -1 && r.bad == 2);
  r = READING_START;
  assert(reading_result(&r) == -1);
  // M4 Pro a riposo: 51 sensori su 160 spenti (0, -4, 3,4 °C) e gli altri vivi, la lettura vale
  r = READING_START;
  for (int i = 0; i < 109; i++) reading_add(&r, 1, 40 + i % 9, i);
  for (int i = 0; i < 51; i++) reading_add(&r, 1, (float[]){0, -4, 3.4f}[i % 3], 109 + i);
  assert(reading_result(&r) == 48 && r.off == 51 && r.bad == 0);
  // ...ma con meno di un terzo di sensori vivi no, e nemmeno con 130 °C o più su oltre un quarto
  r = READING_START;
  for (int i = 0; i < 9; i++) reading_add(&r, 1, i < 3 ? 60 : 0, i);
  assert(reading_result(&r) == 60);
  reading_add(&r, 1, 5, 9);
  assert(reading_result(&r) == -1);
  r = READING_START;
  for (int i = 0; i < 4; i++) reading_add(&r, 1, i < 2 ? 131 : 70, i);
  assert(reading_result(&r) == -1 && r.bad == 2);
  // un non-numero è un guasto, mai un sensore spento
  r = READING_START;
  reading_add(&r, 1, -INFINITY, 0); reading_add(&r, 1, INFINITY, 1); reading_add(&r, 1, NAN, 2); reading_add(&r, 1, 70, 3);
  assert(r.bad == 3 && r.off == 0 && reading_result(&r) == -1);
  // guardia: 160 sensori di cui 109 vivi alla prima lettura (M4 Max); se ne spengono altri, sotto la metà di 109 non vale
  r = READING_START;
  for (int i = 0; i < 160; i++) reading_add(&r, 1, i < 55 ? 60 : 0, i);
  assert(reading_result(&r) == 60 && !reading_lost(&r, 109) && !reading_lost(&r, 0));
  r = READING_START;
  for (int i = 0; i < 160; i++) reading_add(&r, 1, i < 54 ? 60 : 0, i);
  assert(reading_result(&r) == 60 && reading_lost(&r, 109));
  // scansione dei sensori: con errori tiene anche quelli che mancano, senza errori vale la lista nuova
  uint32_t old_keys[] = {1, 2, 3}, found[] = {2, 4}, merged[5];
  assert(merge_keys(old_keys, 3, found, 2, 1, merged) == 4 && merged[2] == 1 && merged[3] == 3);
  assert(merge_keys(old_keys, 3, found, 2, 0, merged) == 2);

  // stato per l'app: media nulla mentre misura, lettura fallita senza sensore
  char js[2048]; int apple[2] = {0, 1}, err[2] = {0, 0};
  Settings set = SETTINGS_DEFAULT; Manual man = {0};
  Status st = {.s = &s, .state = "running", .act = ACT_APPLE, .t = -1, .sensor = "TVD0", .now = now, .wall = 1.5e9,
               .pid = 42, .nfans = 2, .by_apple = apple, .error = err, .profile = P_MODERATE, .set = &set,
               .energy = {0, 0}, .energy_error = "", .man = &man, .ev_type = EV_NONE};
  start(&s, m, now);
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "{\"version\":2,\"pid\":42,") && js[strlen(js) - 1] == '\n' && strchr(js, '\n') == js + strlen(js) - 1);
  assert(strstr(js, "\"average\":null") && strstr(js, "\"reading\":null") && strstr(js, "\"sensor\":\"\""));
  assert(strstr(js, "\"fans\":[{\"by_apple\":false,\"error\":false},{\"by_apple\":true,\"error\":false}]"));
  assert(strstr(js, "\"curve\":{\"thresholds\":[68,75,82,88,94],\"rpm\":[0,2500,3200,4000,4800,-1],\"hysteresis\":4,"
                    "\"hold\":180,\"hold_far\":60,\"emergency_on\":105,\"emergency_off\":100}"));
  assert(strstr(js, "\"power_source\":\"ac\",\"profile\":\"moderate\",\"profile_ac\":\"moderate\",\"profile_battery\":\"moderate\","
                    "\"energy_mode\":{\"ac\":0,\"battery\":0,\"error\":null},"
                    "\"manual\":{\"active\":false,\"percent\":0,\"until\":null},"
                    "\"keep_awake\":{\"enabled\":true,\"active\":false},\"dark\":false,"
                    "\"event\":{\"seq\":0,\"type\":\"\",\"time\":0.0}}\n"));
  // Mac senza ventole: nessuna curva comanda, anche con il profilo moderate
  st.nfans = 0;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"reason\":\"apple\"") && strstr(js, "\"curve\":null,\"fans\":[],"));
  st.nfans = 2;
  // in attesa di scendere: quanto manca e dove scenderà (media 77 a 4000 giri -> 3200 tra 130 s)
  warm_up(&s, 85, &now); run(&s, 60, 2, &now);
  st.act = ACT_CURVE; st.t = 60; st.now = now + 50;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":4000,\"reason\":\"curve\""));
  assert(strstr(js, "\"down_in\":130,\"down_to_rpm\":3200,\"down_hold\":180,") && strstr(js, "\"sensor\":\"TVD0\""));
  // manuale a tempo, Mac tenuto sveglio, ultimo evento; in manuale niente conto alla rovescia della curva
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
  // profilo Apple sulla batteria: nessuna curva, livello 0; errore della modalità energetica
  set.profile[1] = P_LOW; set.keep_awake = 0;
  st.act = ACT_APPLE; st.on_battery = 1; st.profile = P_LOW; st.awake = 0; st.energy[1] = 0;
  st.energy_error = "powermode 1 refused on battery";
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":0,\"curve_level\":0,\"target_rpm\":0,\"reason\":\"apple\",\"down_in\":null,\"down_to_rpm\":null,\"down_hold\":null,\"curve\":null,"));
  // un'istantanea fra il passaggio a un profilo senza curva e il giro che lo applica: act è ancora la curva (B03)
  st.act = ACT_CURVE;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":0,\"reason\":\"apple\""));
  st.act = ACT_APPLE;
  st.act = ACT_MANUAL; st.manual_rpm = 1200;  // manuale con un profilo Apple
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":0,\"curve_level\":0,\"target_rpm\":1200,\"reason\":\"manual\"") && strstr(js, "\"curve\":null"));
  assert(strstr(js, "\"power_source\":\"battery\",\"profile\":\"low-power\",\"profile_ac\":\"moderate\",\"profile_battery\":\"low-power\""));
  assert(strstr(js, "\"error\":\"powermode 1 refused on battery\"}") && strstr(js, "\"keep_awake\":{\"enabled\":false,\"active\":false}"));
  // profilo Apple in DarkWake: gira la curva di moderate e lo stato lo dice, con il profilo che resta quello
  st.act = ACT_CURVE; st.dark = 1;
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"level\":3,\"curve_level\":3,\"target_rpm\":4000,\"reason\":\"curve\"") && strstr(js, "\"dark\":true,"));
  assert(strstr(js, "\"curve\":{\"thresholds\":[68,75,82,88,94]") && strstr(js, "\"profile\":\"low-power\""));
  st.act = ACT_MANUAL; st.dark = 0;
  // massimo per emergenza con un profilo Apple (manuale appena chiuso) e per sensori muti con una curva
  st.act = ACT_MAX;
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"level\":6,\"curve_level\":0,\"target_rpm\":-1,\"reason\":\"emergency\""));
  for (int i = 0; i < MAX_FAILS; i++) step(&s, -1, now += 5);
  st.profile = P_AGGRESSIVE; st.on_battery = 0; st.t = -1; st.sensor = "";
  assert(status_json(js, sizeof js, &st) > 0);
  assert(strstr(js, "\"target_rpm\":-1,\"reason\":\"sensors\"") && strstr(js, "\"thresholds\":[62,68,74,80,86],\"rpm\":[0,2800,3500,4300,5000,-1]"));
  man.active = 1;  // sensori muti in manuale: massimo, e lo dice
  assert(status_json(js, sizeof js, &st) > 0 && strstr(js, "\"target_rpm\":-1,\"reason\":\"sensors\"") && strstr(js, "\"manual\":{\"active\":true"));
  man.active = 0;
  assert(status_json(js, 100, &st) == -1);

  test_profiles();
  test_manual();
  test_awake();
  test_settings();
  test_commands();
  test_rings();
  test_procs();
  printf("ok\n");
  return 0;
}

#else
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <membership.h>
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

// CFSTR e CFEqual stanno in CoreFoundation: lo si chiede al linker da qui, così per compilare basta "-framework IOKit".
__asm__(".linker_option \"-framework\", \"CoreFoundation\"");

// Dove stanno i file. Si cambiano solo compilando (lo fa il simulatore delle prove), mai dall'ambiente: un servizio
// di root non si fa dire da chi lo lancia dove scrivere.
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

// Due orologi: il monotono conta anche il tempo passato in stop, l'uptime no. La differenza dice se il Mac ha dormito.
static double clock_s(clockid_t c) { struct timespec ts; clock_gettime(c, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }
static double mono(void) { return clock_s(CLOCK_MONOTONIC); }
static double uptime(void) { return clock_s(CLOCK_UPTIME_RAW); }
static double wall(void) { return clock_s(CLOCK_REALTIME); }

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

// Sostituisce path per intero: scritto accanto (tmp) e poi rinominato, così chi legge non trova mai un file a metà.
// Con sync aspetta che file e cartella (dir) siano sul disco: per ciò che deve sopravvivere a un crash subito dopo.
static int replace_file(const char *dir, const char *path, const char *tmp, const char *data, size_t n, int sync) {
  FILE *f = fopen(tmp, "w");
  int ok = f && fchmod(fileno(f), 0644) == 0 && fwrite(data, 1, n, f) == n && fflush(f) == 0;
  if (ok && sync) ok = fsync(fileno(f)) == 0;
  if (f && fclose(f)) ok = 0;
  ok = ok && rename(tmp, path) == 0;
  if (ok && sync) {
    int d = open(dir, O_RDONLY | O_CLOEXEC);
    ok = d >= 0 && fsync(d) == 0;
    if (d >= 0) close(d);
  }
  return ok ? 0 : -1;
}

// --- Storia ----------------------------------------------------------------------------------------------------
// Quattro file ad anello in DB_DIR, di dimensione fissa (in tutto ~4,6 MB): un record alla volta, scritto sul posto,
// poi l'intestazione con la posizione nuova. Se un file non si apre o non si scrive (disco pieno), quella storia si
// ferma per un minuto (una riga nel log), poi il file si riapre e si riprova: un buco, non una storia ferma fino al
// riavvio. Il resto va avanti: le ventole non dipendono da qui.
typedef struct { const char *file, *magic; uint32_t rec, cap, next, count; int fd; double retry; } Ring;
static Ring ring_5s = {"temps-5s.ring", "FT5S", TEMP_REC, 720, 0, 0, -1};
static Ring ring_1m = {"temps-1m.ring", "FT1M", TEMP_REC, 10080, 0, 0, -1};
static Ring ring_ev = {"events.ring", "FTEV", EVENT_REC, 4096, 0, 0, -1};
static Ring ring_pr = {"procs-1m.ring", "FTP1", PROCS_REC, 10080, 0, 0, -1};

static void ring_fail(Ring *r, const char *what) {
  if (!r->retry) logf_("storia %s: %s non riuscita (%s), riprovo ogni minuto", r->file, what, strerror(errno));
  if (r->fd >= 0) close(r->fd);
  r->fd = -1; r->retry = mono() + 60;
}
static void ring_open(Ring *r) {
  char path[256]; uint8_t h[RING_HEADER]; struct stat st;
  off_t size = RING_HEADER + (off_t)r->rec * r->cap;
  snprintf(path, sizeof path, "%s/%s", DB_DIR, r->file);
  if ((r->fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644)) < 0) { ring_fail(r, "apertura"); return; }
  fchmod(r->fd, 0644);
  if (fstat(r->fd, &st) == 0 && st.st_size == size && pread(r->fd, h, sizeof h, 0) == (ssize_t)sizeof h &&
      ring_header_parse(h, r->magic, r->rec, r->cap, &r->next, &r->count) == 0) return;
  // Nuovo, di un'altra versione o rovinato: si riparte da un file vuoto della dimensione giusta.
  r->next = r->count = 0;
  ring_header_pack(h, r->magic, r->rec, r->cap, 0, 0);
  if (ftruncate(r->fd, 0) || ftruncate(r->fd, size) || pwrite(r->fd, h, sizeof h, 0) != (ssize_t)sizeof h)
    ring_fail(r, "creazione");
}
static void ring_append(Ring *r, const uint8_t *rec) {
  uint8_t h[RING_HEADER];
  if (r->fd < 0) {
    if (!r->retry || mono() < r->retry) return;
    ring_open(r);  // riletta dal disco: se l'intestazione non era stata scritta, si riparte da quella buona
    if (r->fd < 0) return;
  }
  if (pwrite(r->fd, rec, r->rec, RING_HEADER + (off_t)r->next * r->rec) != (ssize_t)r->rec) { ring_fail(r, "scrittura"); return; }
  r->next = (r->next + 1) % r->cap;
  if (r->count < r->cap) r->count++;
  ring_header_pack(h, r->magic, r->rec, r->cap, r->next, r->count);
  if (pwrite(r->fd, h, sizeof h, 0) != (ssize_t)sizeof h) { ring_fail(r, "scrittura"); return; }
  if (r->retry) { logf_("storia %s: di nuovo a posto", r->file); r->retry = 0; }
}

// Eventi: l'ultimo va nel file di stato (l'app notifica una volta per numero nuovo), tutti in events.ring.
static unsigned ev_seq;
static int ev_type = EV_NONE;
static double ev_time;
static void event(int type, int arg) {
  uint8_t rec[EVENT_REC];
  ev_seq++; ev_type = type; ev_time = wall();
  event_pack(rec, ev_time, ev_seq, type, arg);
  ring_append(&ring_ev, rec);
}
// Dopo un riavvio la numerazione continua dal numero più alto nell'anello: l'app non rivede un numero già notificato.
static void events_resume(void) {
  size_t size = (size_t)ring_ev.cap * EVENT_REC;
  uint8_t *recs = ring_ev.fd >= 0 ? malloc(size) : NULL;
  if (recs && pread(ring_ev.fd, recs, size, RING_HEADER) == (ssize_t)size)
    ev_seq = events_last(recs, ring_ev.cap, &ev_type, &ev_time);
  free(recs);
}

// --- Impostazioni ------------------------------------------------------------------------------------------------
static Settings settings = {{P_MODERATE, P_MODERATE}, 1, {-1, -1}};  // = SETTINGS_DEFAULT (settings_load lo rimette)
static void settings_load(void) {
  char buf[1024] = "";
  int fd = open(SETTINGS_DIR "/settings", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd >= 0) {
    ssize_t n = read(fd, buf, sizeof buf - 1);
    buf[n > 0 ? n : 0] = 0;
    close(fd);
  }
  settings_parse(buf, &settings);
}
// 0 se le impostazioni sono sul disco (fsync compreso): chi cambia la modalità energetica conta su questo.
static int settings_save(void) {
  static int failed;
  char buf[256];
  int n = settings_format(buf, sizeof buf, &settings);
  int bad = n < 0 || replace_file(SETTINGS_DIR, SETTINGS_DIR "/settings", SETTINGS_DIR "/settings.tmp", buf, (size_t)n, 1);
  if (bad && !failed) logf_("non riesco a scrivere %s/settings: al riavvio tornano le impostazioni di prima", SETTINGS_DIR);
  failed = bad;
  return bad ? -1 : 0;
}

// --- Sensori e ventole ---------------------------------------------------------------------------------------------
// Chiavi dei sensori del chip, raccolte scorrendo tutte le chiavi dell'SMC (~0,6 s su 3500 chiavi). Se qualche
// chiave non risponde la scansione è incompleta (scan_complete = 0) e il ciclo la ripete ogni minuto; intanto la
// lista tiene anche i sensori della scansione prima che questa volta mancano (merge_keys).
static uint32_t *tkeys; static int ntkeys, scan_complete;
static int live_base, live_lost;  // reading_lost: i vivi alla prima lettura buona, e se ora sono sotto la metà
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
  if (total != ntkeys && !live_lost) live_base = 0;  // lista cambiata: il riferimento si riprende alla lettura dopo
  free(keys); free(tkeys); tkeys = merged; ntkeys = total;
  scan_complete = !errors;
}
// Temperatura più alta dei sensori del chip (reading_add): -1 se la lettura fallisce (reading_result, reading_lost).
// Il riferimento dei vivi non si rifà al risveglio: resta quello dell'avvio, così vale anche in DarkWake.
static Reading last_reading;
static float max_temp(char which[5]) {
  Reading r = READING_START;
  for (int i = 0; i < ntkeys; i++) { float x = 0; reading_add(&r, !smc_float_key(tkeys[i], &x), x, i); }
  if (r.idx >= 0) smc_name(tkeys[r.idx], which);
  last_reading = r;
  float t = reading_result(&r);
  if (t < 0) return -1;
  if (!live_base) live_base = reading_live(&r);
  int lost = reading_lost(&r, live_base);
  if (lost && !live_lost) logf_("sensori vivi scesi a %d (erano %d): l'SMC dà 0 su sensori che rispondevano, lettura non valida",
                               reading_live(&r), live_base);
  if (!lost && live_lost) logf_("sensori vivi di nuovo %d (riferimento %d)", reading_live(&r), live_base);
  live_lost = lost;
  return lost ? -1 : t;
}

static int nfans;
static Take take;
static int held[FAN_MAX_COUNT], fan_lost;  // held: in manuale per noi alla fine del giro scorso; fan_lost: una non lo è più

// Cosa si è trovato sull'SMC, per il log dell'avvio e per la prova senza sudo: è la prima cosa da guardare su un Mac
// mai provato.
static void smc_summary(char *buf, size_t n) {
  char k[5] = "";
  int ftst = fan_ftst(), live = reading_live(&last_reading);
  if (nfans == 0) snprintf(buf, n, "nessuna ventola (FNum manca o vale 0): solo sensori, storia e processi");
  else if (fan_md_key(0, k)) snprintf(buf, n, "modalità delle ventole non trovata (né F0md né F0Md): restano ad Apple");
  else snprintf(buf, n, "modalità in %s (ora %d), %s", k, fan_mode_raw(0),
                ftst < 0 ? "senza Ftst: manuale diretto" : "con Ftst: macOS tiene le ventole, si sbloccano con Ftst");
  size_t len = strlen(buf);
  snprintf(buf + len, n - len, "; sensori vivi %d su %d (spenti %d, guasti %d)", live, last_reading.n, last_reading.off,
           last_reading.bad);
}

// Con Ftst a 1 e le ventole da ridare: tutte in manuale al massimo, senza riscrivere quelle che ci sono già.
static void hold_max(void) {
  for (int f = 0; f < nfans; f++) {
    float mx, tg;
    held[f] = 0;
    if (fan_clamp(f, 1e9f, &mx)) continue;
    if (fan_mode(f) == 1 && !fan_value(f, "Tg", &tg) && fabsf(tg - mx) <= 50) continue;
    fan_manual_unlocked(f, mx);
  }
}

// Ridà tutte le ventole ad Apple: ognuna in automatico e subito dopo Ftst a 0. 0 se sono tutte in automatico.
// Se Ftst non torna a 0 macOS non se le riprende, e in automatico non le comanderebbe nessuno: tornano in manuale al
// massimo (ftst_stuck). Da lì ogni chiamata riprova prima Ftst, con le ventole ancora al massimo, e le ridà solo se
// passa; il ciclo richiama a ogni giro finché le ventole sono da ridare.
static int ftst_stuck;
static int give_back(void) {
  int bad = 0;
  if (ftst_stuck && fan_ftst_clear()) { hold_max(); return -1; }
  for (int f = 0; f < nfans; f++) { held[f] = 0; if (fan_release(f)) bad = 1; }
  if (fan_ftst_clear()) {
    if (!ftst_stuck) logf_("Ftst NON torna a 0: macOS non riprende le ventole. Le tengo in manuale al massimo e riprovo Ftst a ogni giro");
    ftst_stuck = 1;
    hold_max();
    return -1;
  }
  if (ftst_stuck) logf_("Ftst di nuovo a 0: ventole ad Apple");
  ftst_stuck = 0;
  return bad ? -1 : 0;
}
// Come give_back, e l'attesa che macOS ceda le ventole (take_step) riparte da capo.
static int release_all(void) { take.waiting = 0; return give_back(); }

// La ventola è in manuale con un target almeno pari a want (meno il margine della rilettura).
static int fan_holds(int f, float want) {
  float tg;
  return fan_mode(f) == 1 && !fan_value(f, "Tg", &tg) && tg >= want - 50;
}

// Porta la ventola a quanto deciso (act: ACT_*; value: i giri della curva, -1 per il massimo, o la percentuale in
// manuale); 1 se ha scritto, 0 se era già a posto, -1 se non ci è riuscita, -2 se l'SMC non accetta il manuale e la
// ventola è rimasta ad Apple (take_step). *target = i giri chiesti.
// *by_apple = 1 se la ventola resta ad Apple perché in automatico gira già almeno quanto la curva. In manuale no:
// lì l'utente ha chiesto quel valore, non "almeno".
static int apply(int f, int act, float value, int *by_apple, float *target) {
  int was_held = held[f];
  held[f] = 0;
  if (act == ACT_APPLE) {
    if (fan_mode(f) == 0) return 0;
    return fan_release(f) ? -1 : 1;
  }
  float want, tg = NAN;
  if (act == ACT_MANUAL) {
    // fan_clamp rilegge i limiti della ventola (o tiene gli ultimi buoni): la percentuale si applica a quelli.
    if (fan_clamp(f, 0, &want)) { fan_release(f); return -1; }
    value = manual_rpm(fan_limits[f][0], fan_limits[f][1], (int)value);
  }
  if (fan_clamp(f, value < 0 ? 1e9f : value, &want)) {
    fan_release(f);  // limiti della ventola mai letti: senza, il manuale non si può impostare. Resta ad Apple
    return -1;
  }
  *target = want;
  // Modalità e target: un errore di lettura di passaggio non deve togliere ad Apple una ventola che gira più forte.
  int mode = -1;
  for (int i = 0; i < 2; i++) {
    if (i) usleep(50000);
    mode = fan_mode(f);
    if (fan_value(f, "Tg", &tg)) tg = NAN;
    if (mode >= 0 && isfinite(tg)) break;
  }
  if (was_held && mode == 0) fan_lost = 1;
  int unlocked = fan_ftst() == 1;
  int d = fan_decision(mode, tg, want, unlocked);
  if (d == 2 && act != ACT_MANUAL) { *by_apple = 1; return 0; }
  if (d == 0) { held[f] = mode == 1; return 0; }
  int r = unlocked ? fan_manual_unlocked(f, want) : fan_manual(f, want);
  held[f] = r == 0;
  return r == 0 ? 1 : r;
}

// Con smc_lock, dopo aver provato a comandare le ventole (take_step). refused: almeno una non ha accettato il manuale.
// Al massimo (ACT_MAX) la pausa di 10 minuti non si prende: si ridà tutto e si riprova dal giro dopo, con una riga
// sola nel log finché dura (top_said).
static void take_after(int act, int refused, double now) {
  static int top_said;
  int ftst = fan_ftst(), top = act == ACT_MAX;
  if (!refused) top_said = 0;
  int todo = fan_lost && !top && take_lost(&take, now) ? TAKE_YIELD : take_step(&take, refused, ftst, top, now);
  if (todo == TAKE_UNLOCK) {
    if (!top_said) logf_("macOS tiene le ventole: chiedo lo sblocco (Ftst a 1) e riprovo per %d s", UNLOCK_MAX);
    if (fan_ftst_set(1) && !top_said) logf_("Ftst non si scrive");
  } else if (todo == TAKE_YIELD) {
    int bad = release_all();
    if (!top) logf_("macOS non cede le ventole: restano ad Apple, riprovo tra %d minuti%s", YIELD_FOR / 60,
                    bad ? " (NON sono riuscito a ridarle tutte)" : "");
    else if (!top_said) logf_("macOS non cede le ventole e servono al massimo: niente pausa, riprovo a ogni giro");
    if (top) top_said = 1;
  }
}

static void describe(char *buf, size_t n, int act, const State *s, int profile, int dark, int percent) {
  const Curve *c = running_curve(profile, dark);
  if (act == ACT_MAX) snprintf(buf, n, "massimo (%s)", s->fails >= MAX_FAILS ? "sensori non leggibili" : "emergenza");
  else if (act == ACT_MANUAL) snprintf(buf, n, "manuale al %d %%", percent);
  else if (act == ACT_APPLE && c) snprintf(buf, n, "automatico");
  else if (act == ACT_APPLE) snprintf(buf, n, "automatico (profilo %s)", PROFILE_ID[profile]);
  else if (c->rpm[s->level] < 0) snprintf(buf, n, "massimo (carico pesante)");
  else snprintf(buf, n, "%.0f giri", c->rpm[s->level]);
}

static const char *mode_name(int f) {
  int m = fan_mode(f);
  return m == 0 ? "in automatico" : m == 1 ? "in MANUALE" : "in uno stato non leggibile";
}

// 1 se il Mac va a batteria (o con un gruppo di continuità); nel dubbio alimentatore, che ha il profilo più prudente.
static int on_battery(void) {
  CFStringRef t = IOPSGetProvidingPowerSourceType(NULL);
  return t && (CFEqual(t, CFSTR(kIOPMBatteryPowerKey)) || CFEqual(t, CFSTR(kIOPMUPSPowerKey)));
}

// --- Tenere sveglio il Mac ---------------------------------------------------------------------------------------
// Un'asserzione PreventUserIdleSystemSleep: ferma solo lo stop per inattività; lo schermo si spegne lo stesso e il
// coperchio chiuso manda comunque in stop.
static IOPMAssertionID awake_id;
static int awake_held;
static void awake_set(int want) {
  static int failed;
  if (want && !awake_held) {
    int bad = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep, kIOPMAssertionLevelOn,
                                          CFSTR("fancurve: chip is hot"), &awake_id) != kIOReturnSuccess;
    if (bad && !failed) logf_("non riesco a tenere sveglio il Mac (asserzione rifiutata)");
    if (!bad) logf_("chip caldo: tengo sveglio il Mac");
    failed = bad; awake_held = !bad;
  } else if (!want && awake_held) {
    IOPMAssertionRelease(awake_id);
    awake_held = 0;
    logf_("non tengo più sveglio il Mac");
  }
}

// --- Stato condiviso ---------------------------------------------------------------------------------------------
// Le notifiche di stop arrivano su un'altra coda: smc_lock impedisce che il ciclo e la notifica scrivano insieme, e
// protegge tutto quello che il ciclo, i comandi del socket e le notifiche cambiano o leggono qui sotto.
static pthread_mutex_t smc_lock = PTHREAD_MUTEX_INITIALIZER;
static State s;
static Manual manual;
static Awake awake;
static char which[5] = "----";
static int cur_profile = -1, cur_battery, cur_act = ACT_APPLE, was_maxc;
static float cur_t = -1, cur_target;
static int last_err[FAN_MAX_COUNT], fan_apple[FAN_MAX_COUNT];  // ventole lasciate ad Apple perché più alte
static int energy_cur[2] = {-1, -1}, energy_due = 1, energy_retry;
static char energy_error[64];
static TempAcc acc_5s, acc_1m;
static int asleep, dark;  // vedi "Stop del Mac"

// Stato per l'app Fan Monitor: un solo file di ~1 KB, sostituito per intero a ogni giro. Non cresce: la storia sta
// nei file ad anello e nel log.
static int status_failed;
static void write_status(const char *state) {
  char js[4096];
  Status st = {.s = &s, .state = state, .act = cur_act, .t = cur_t, .sensor = which, .now = mono(), .wall = wall(),
               .pid = (int)getpid(), .nfans = nfans, .by_apple = fan_apple, .error = last_err, .manual_rpm = cur_target,
               .on_battery = cur_battery, .profile = cur_profile < 0 ? settings.profile[cur_battery] : cur_profile,
               .set = &settings, .energy = {energy_cur[0], energy_cur[1]}, .energy_error = energy_error,
               .man = &manual, .awake = awake_held, .dark = dark, .ev_seq = ev_seq, .ev_type = ev_type, .ev_time = ev_time};
  int n = status_json(js, sizeof js, &st);
  int ok = n > 0 && replace_file(RUN_DIR, RUN_DIR "/fancurve.json", RUN_DIR "/fancurve.json.tmp", js, (size_t)n, 0) == 0;
  if (!ok && !status_failed) logf_("non riesco a scrivere %s/fancurve.json: l'app Fan Monitor non vedrà lo stato", RUN_DIR);
  status_failed = !ok;
}

// --- Modalità energetica -------------------------------------------------------------------------------------------
// Lancia pmset con quegli argomenti (a3 può essere NULL) e ne raccoglie l'uscita in out, se c'è. 0 se è uscito con
// 0, -1 se è andata male, -2 se non ha finito entro end (orologio monotono): allora viene ucciso, perché finché si
// aspetta lui il ciclo non legge le temperature. Ambiente vuoto e nessun file aperto ereditato.
static int run_pmset(const char *a1, const char *a2, const char *a3, char *out, size_t n, double end) {
  int fd[2], status = 0;
  while (waitpid(-1, &status, WNOHANG) > 0) {}  // un pmset ucciso prima e non ancora raccolto
  if (out && n) out[0] = 0;
  if (mono() >= end) return -2;
  if (pipe(fd)) return -1;
  posix_spawn_file_actions_t fa; posix_spawnattr_t at;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_adddup2(&fa, fd[1], 1);
  posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
  posix_spawnattr_init(&at);
  posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);
  char *argv[] = {(char *)PMSET, (char *)a1, (char *)a2, (char *)a3, NULL}, *envp[] = {NULL};
  pid_t pid;
  int rc = posix_spawn(&pid, PMSET, &fa, &at, argv, envp);
  posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
  close(fd[1]);
  if (rc) { close(fd[0]); return -1; }
  size_t len = 0;
  fcntl(fd[0], F_SETFL, O_NONBLOCK);
  for (;;) {
    char tmp[512];
    ssize_t r = read(fd[0], tmp, sizeof tmp);
    if (r > 0) {
      if (out && len + (size_t)r < n) { memcpy(out + len, tmp, (size_t)r); len += (size_t)r; out[len] = 0; }
      continue;
    }
    if (r == 0 || (errno != EAGAIN && errno != EINTR) || mono() >= end) break;
    struct pollfd p = {fd[0], POLLIN, 0};
    poll(&p, 1, 100);
  }
  close(fd[0]);
  for (;;) {
    pid_t w = waitpid(pid, &status, WNOHANG);
    if (w == pid) return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
    if ((w < 0 && errno != EINTR) || mono() >= end) break;
    usleep(10000);
  }
  kill(pid, SIGKILL);
  for (int i = 0; i < 50 && waitpid(pid, &status, WNOHANG) == 0; i++) usleep(10000);  // al più mezzo secondo per raccoglierlo
  return -2;
}

static int energy_read(int cur[2], double end) {
  char out[4096];
  cur[0] = cur[1] = -1;
  int r = run_pmset("-g", "custom", NULL, out, sizeof out, end);
  if (r == 0) parse_powermode(out, cur);
  return r;
}

// Rilegge la modalità energetica delle due sorgenti e, con apply, la porta a quella che vuole il profilo di ciascuna
// (energy_plan); poi rilegge per controllare, come dice PROTOCOL.md: se pmset non l'ha accettata resta un errore
// nello stato, non si fa finta di niente. Una modalità che non si riesce a leggere non si tocca.
// La modalità trovata va sul disco prima di cambiarla: se il processo muore subito dopo, al riavvio (o disinstallando)
// si sa ancora cosa rimettere. Se non si riesce a salvarla, non si cambia.
// Gira nel ciclo principale senza smc_lock (lo stop del Mac non deve aspettare pmset); il lock serve per il log e
// per consegnare il risultato. Tutte le chiamate a pmset di un giro hanno 5 s in tutto: intanto il ciclo è fermo.
static int energy_sync(int apply) {
  static const char *const flag[2] = {"-c", "-b"}, *const name[2] = {"ac", "battery"};
  int cur[2], todo[2] = {-1, -1}, saved[2] = {settings.saved_powermode[0], settings.saved_powermode[1]}, did = 0;
  int before[2] = {saved[0], saved[1]}, retry = 0;
  char err[sizeof energy_error] = "";
  double end = mono() + 5;
  int bad = energy_read(cur, end);
  for (int i = 0; apply && !bad && i < 2; i++) todo[i] = energy_plan(settings.profile[i], cur[i], &saved[i]);
  if (saved[0] != settings.saved_powermode[0] || saved[1] != settings.saved_powermode[1]) {
    pthread_mutex_lock(&smc_lock);
    settings.saved_powermode[0] = saved[0]; settings.saved_powermode[1] = saved[1];
    if (settings_save()) {
      // Non è sul disco: in memoria si torna a prima, così il tentativo dopo prova di nuovo a salvarla prima di pmset.
      settings.saved_powermode[0] = saved[0] = before[0]; settings.saved_powermode[1] = saved[1] = before[1];
      todo[0] = todo[1] = -1; retry = 1;
      snprintf(err, sizeof err, "cannot save settings");
    }
    pthread_mutex_unlock(&smc_lock);
  }
  for (int i = 0; !bad && i < 2; i++) {
    if (todo[i] < 0) continue;
    char num[2] = {(char)('0' + todo[i]), 0};
    pthread_mutex_lock(&smc_lock);
    logf_("modalità energetica (%s): powermode %d, era %d", name[i], todo[i], cur[i]);
    pthread_mutex_unlock(&smc_lock);
    if (run_pmset(flag[i], "powermode", num, NULL, 0, end) == -2) bad = -2;
    did = 1;
  }
  if (did && !bad) bad = energy_read(cur, end);
  if (bad) {
    cur[0] = cur[1] = -1; retry = 1;
    snprintf(err, sizeof err, bad == -2 ? "pmset timed out" : "pmset -g custom failed");
  }
  for (int i = 0; i < 2 && !bad; i++) {
    // qui saved si può solo dimenticare (modalità rimessa), non prendere: quella va presa prima di cambiarla
    int keep = saved[i], m = energy_plan(settings.profile[i], cur[i], &saved[i]);
    if (keep < 0) saved[i] = -1;
    if (m >= 0 && !*err) snprintf(err, sizeof err, "powermode %d not in effect on %s", m, name[i]);
    if (cur[i] < 0 && (energy_want(settings.profile[i]) >= 0 || saved[i] >= 0) && !*err)
      snprintf(err, sizeof err, "no powermode for %s", name[i]);
  }
  pthread_mutex_lock(&smc_lock);
  if (strcmp(err, energy_error)) logf_(*err ? "modalità energetica: %s" : "modalità energetica: di nuovo a posto%s", err);
  energy_cur[0] = cur[0]; energy_cur[1] = cur[1];
  snprintf(energy_error, sizeof energy_error, "%s", err);
  if (saved[0] != settings.saved_powermode[0] || saved[1] != settings.saved_powermode[1]) {
    int old[2] = {settings.saved_powermode[0], settings.saved_powermode[1]};
    settings.saved_powermode[0] = saved[0]; settings.saved_powermode[1] = saved[1];
    if (settings_save()) {  // il disco dice ancora quella vecchia: in memoria resta lei, e si riprova
      settings.saved_powermode[0] = old[0]; settings.saved_powermode[1] = old[1];
      retry = 1;
    }
  }
  if (apply && cur_profile >= 0) write_status(asleep ? "asleep" : "running");  // l'app vede subito l'esito, non al giro dopo
  pthread_mutex_unlock(&smc_lock);
  return retry;
}

// --- Processi ----------------------------------------------------------------------------------------------------
// Ogni 5 s i contatori di energia, CPU e memoria di ogni processo (proc_pid_rusage): dalla differenza con il
// campionamento prima vengono watt e CPU. Li usano il comando "procs" e, in media sul minuto, procs-1m.ring.
// Gli intervalli si misurano con l'uptime, che come quei contatori non avanza durante lo stop.
enum { PROCS_MAX = 8192, PROCS_REPLY = 30 };
static Proc *procs, *procs_old;
static int nprocs;
static double procs_up, procs_wall, procs_dt, procs_total, minute_up;
static uint64_t procs_abs;
static MinuteAcc minute;

static int by_pid(const void *a, const void *b) { int x = *(const int *)a, y = *(const int *)b; return (x > y) - (x < y); }

// Cosa fa un processo java, dai suoi argomenti (java_hint). Il buffer è grande quanto il massimo degli argomenti:
// con uno più piccolo il kernel non dà l'inizio.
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

static void procs_sample(void) {
  static int pids[PROCS_MAX];
  static mach_timebase_info_data_t tb;
  double up = uptime();
  if (!procs || (procs_up > 0 && up - procs_up < 4.5)) return;  // un campione ogni 5 s anche se il ciclo va a 1 s
  if (!tb.denom) mach_timebase_info(&tb);
  uint64_t abs_now = mach_absolute_time();
  int n = proc_listallpids(pids, sizeof pids);
  if (n <= 0) return;
  if (n > PROCS_MAX) n = PROCS_MAX;
  qsort(pids, (size_t)n, sizeof *pids, by_pid);
  Proc *tmp = procs_old; procs_old = procs; procs = tmp;
  int nold = nprocs, m = 0;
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
    p->cpu_ns = (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;  // i tempi sono in unità di mach_absolute_time
    p->memory = ri.ri_phys_footprint;
    snprintf(p->name, sizeof p->name, "%s", bi.pbi_name[0] ? bi.pbi_name : bi.pbi_comm);
    if (p->name[0] >= '0' && p->name[0] <= '9') {  // forse Claude Code, che si chiama come la sua versione
      char path[PROC_PIDPATHINFO_MAXSIZE];
      if (proc_pidpath(p->pid, path, sizeof path) > 0) claude_name(p->name, path);
    }
    const Proc *old = proc_find(procs_old, nold, p->pid);
    if (old && old->start != p->start) old = NULL;
    proc_rate(p, old, procs_abs, dt);
    p->hint = strcmp(p->name, "java") ? "" : old && !strcmp(old->name, "java") ? old->hint : hint_for(p->pid);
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
}

// Risposta a "procs" (da liberare): i PROCS_REPLY processi che consumano di più all'ultimo campionamento.
static char *procs_reply(void) {
  static char paths[PROCS_REPLY][1025];
  const Proc *rows[PROCS_REPLY]; const char *pp[PROCS_REPLY];
  // Prima del secondo campionamento non c'è un intervallo su cui misurare: lista vuota, come dice PROTOCOL.md.
  int ready = procs && procs_dt > 0;
  int idx[PROCS_REPLY], n = ready ? top_procs(procs, nprocs, idx, PROCS_REPLY) : 0;
  size_t cap = 256 << 10;  // 30 percorsi da 1 KB, anche tutti di caratteri da scrivere come \u00XX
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

// --- Stop del Mac --------------------------------------------------------------------------------------------
// Da "sto per dormire" al risveglio (asleep = 1) il ciclo non tocca le ventole, così un ultimo giro prima dello
// stop non le rimette in manuale. macOS manda la notifica del risveglio solo al risveglio completo, non in DarkWake
// (Power Nap: verificato nel sorgente di XNU, IOPMrootDomain.cpp), quindi il ciclo si accorge da solo del risveglio
// confrontando i due orologi, e riprende il controllo anche in DarkWake, dove Apple tiene le ventole al minimo.
// Nemmeno il ritorno allo stop da un DarkWake manda notifiche: se in DarkWake il chip scaldava, le ventole restano
// come le ha lasciate la curva fino al risveglio dopo. Se lo stop annunciato non arriva, riprende dopo 60 s, come in
// DarkWake: se fosse sveglio del tutto la notifica del risveglio completo sarebbe arrivata.
// Il manuale dell'utente sopravvive allo stop: al risveglio il ciclo lo riapplica, se il suo tempo non è scaduto.
// Tenere sveglio il Mac invece no: l'asserzione si lascia prima dello stop e in DarkWake (dark = 1) non si riprende,
// altrimenti un Mac chiuso con il chip caldo non tornerebbe più a dormire. Si riprende al risveglio completo.
static io_connect_t pm_root;
static double asleep_mono, asleep_up;

// Con smc_lock. La storia riparte da qui: lo stop si vede come un buco, non come un record lungo ore.
static void resumed(void) {
  event(EV_WAKE, 0);
  temp_acc_reset(&acc_5s, mono()); temp_acc_reset(&acc_1m, mono());
}

static void on_power(void *ref, io_service_t svc, uint32_t msg, void *arg) {
  (void)ref; (void)svc;
  if (msg == kIOMessageCanSystemSleep) {
    IOAllowPowerChange(pm_root, (intptr_t)arg);
  } else if (msg == kIOMessageSystemWillSleep) {
    pthread_mutex_lock(&smc_lock);
    asleep = 1; asleep_mono = mono(); asleep_up = uptime();
    int ok = !release_all();
    logf_(ok ? "il Mac va in stop: ventole ad Apple" : "il Mac va in stop: NON sono riuscito a ridare tutte le ventole ad Apple");
    awake_set(0); awake = (Awake){0, 0};
    event(EV_SLEEP, 0);
    write_status("asleep");
    pthread_mutex_unlock(&smc_lock);
    IOAllowPowerChange(pm_root, (intptr_t)arg);  // dopo: lo stop aspetta che le ventole siano state ridate
  } else if (msg == kIOMessageSystemHasPoweredOn) {
    pthread_mutex_lock(&smc_lock);
    logf_(asleep ? "risveglio completo" : "risveglio completo (il controllo era già ripreso)");
    if (asleep) resumed();
    asleep = 0; dark = 0;
    pthread_mutex_unlock(&smc_lock);
  }
}

// Con asleep = 1: 1 se il Mac ha dormito ed è di nuovo sveglio (anche in DarkWake), 2 se lo stop non è arrivato.
static int woke_up(void) {
  double slept = (mono() - asleep_mono) - (uptime() - asleep_up);
  if (slept > 0.5) { logf_("risveglio dopo %.0f s di stop: riprendo", slept); return 1; }
  if (mono() - asleep_mono > 60) { logf_("lo stop annunciato non è arrivato: riprendo"); return 2; }
  return 0;
}

// --- Ciclo ----------------------------------------------------------------------------------------------------
// Con smc_lock. Il profilo attivo è quello della sorgente di adesso: cambia con un comando o attaccando e staccando
// l'alimentatore. Lo chiama anche il comando "profile", così l'evento esce nell'ordine dei comandi e non dopo quelli
// arrivati prima del giro seguente.
static void follow_profile(void) {
  int prof = settings.profile[cur_battery];
  if (prof == cur_profile) return;
  logf_("profilo %s (%s)", PROFILE_ID[prof], cur_battery ? "batteria" : "alimentatore");
  if (cur_profile >= 0) event(EV_PROFILE, prof);
  use_curve(&s, tracking_curve(prof));
  cur_profile = prof;
}

static int last_key = -1, dead, was_warming = 1;
static double last_log, last_scan, last_cycle, last_fans;

// Un giro: legge, decide, comanda le ventole, scrive storia, stato e log. -1 se la connessione all'SMC non si riapre.
static int cycle(void) {
  double now = mono();
  if ((ntkeys == 0 || !scan_complete) && now - last_scan >= (ntkeys ? 60 : 10)) {
    int before = ntkeys;
    collect_tkeys(); last_scan = now;
    if (ntkeys != before) logf_("sensori del chip: %d%s", ntkeys, scan_complete ? "" : " (scansione ancora incompleta)");
  }
  // Senza ventole si riguarda ogni minuto: se all'avvio l'SMC non era pronto, le trova qui.
  if (nfans == 0 && now - last_fans >= 60) {
    last_fans = now;
    if ((nfans = fan_count()) > 0) logf_("ventole trovate: %d", nfans);
    if (nfans < 0) nfans = 0;
  }
  cur_battery = on_battery();
  follow_profile();
  int prof = cur_profile;
  const Curve *c = nfans ? running_curve(prof, dark) : NULL;  // senza ventole nessuna curva comanda
  float t = max_temp(which);
  // Un DarkWake che torna in stop non manda notifiche: qui si vede solo come un buco. I record da 5 s e da 1 minuto
  // ripartono, così non mescolano le letture di prima con quelle di dopo.
  if (now - last_cycle > GAP) { temp_acc_reset(&acc_5s, now); temp_acc_reset(&acc_1m, now); }
  last_cycle = now;
  step(&s, t, now);
  int ended = EV_NONE, act = decide(&manual, &s, c != NULL, dark, now, &ended);
  int maxc = act == ACT_MAX && s.emergency;
  if (ended == EV_MANUAL_OFF) { logf_("manuale finito: tempo scaduto"); event(EV_MANUAL_OFF, 0); }
  if (maxc && !was_maxc) event(EV_MAX_ON, 0);
  if (!maxc && was_maxc) event(EV_MAX_OFF, 0);
  // Per ultimo: è l'evento che l'app notifica, e nel file di stato resta solo l'ultimo.
  if (ended == EV_MANUAL_OFF_MAX) { logf_("manuale spento: chip a %.0f °C, ventole al massimo", t); event(EV_MANUAL_OFF_MAX, 0); }
  was_maxc = maxc;

  float value = act == ACT_MANUAL ? (float)manual.percent : act == ACT_CURVE ? c->rpm[s.level] : act == ACT_MAX ? -1 : 0;
  float target0 = 0;
  int changed = 0, all_bad = t < 0, by_apple = 0, refused = 0;
  // macOS non cede le ventole (take_step): fino a take.until restano sue e risultano in errore. Al massimo no: la
  // pausa non vale, nemmeno una già presa.
  if (act == ACT_MAX) take.until = 0;
  int yielded = act != ACT_APPLE && now < take.until;
  // Con Ftst a 1 le ventole si ridanno tutte insieme e Ftst torna a 0 nello stesso momento (release_all): se non ci
  // torna restano in manuale al massimo, in errore, e si riprova a ogni giro.
  int giving = nfans && (yielded || act == ACT_APPLE) && (ftst_stuck || fan_ftst() == 1), was_stuck = ftst_stuck;
  int gave = giving ? release_all() : 0;
  if (giving && !gave && !was_stuck) logf_("ventole ad Apple: tolto lo sblocco (Ftst a 0)");
  fan_lost = 0;
  int low = 0;
  static int low_said;
  for (int f = 0; f < nfans; f++) {
    float target = 0;
    fan_apple[f] = 0;
    int r = giving ? (gave ? -1 : 1) : apply(f, yielded ? ACT_APPLE : act, value, &fan_apple[f], &target);
    int ftst = fan_ftst();
    // Rifiutata (-2): si aspetta che macOS la lasci. Con Ftst a 1 anche una ventola in errore fa partire l'attesa:
    // lì resta in manuale con il massimo scritto o, se nemmeno quello passa, si ridanno tutte subito (low, sotto).
    if (!giving && (r == -2 || (r < 0 && ftst == 1))) refused = 1;
    // Con Ftst a 1 una ventola che non ha preso il target, nemmeno il massimo, resta in manuale con quello di prima (da
    // M1 a M4 di solito lo 0 lasciato da fan_auto) o in automatico: non la comanda nessuno. Finito il giro si ridà
    // tutto subito (give_back), senza aspettare la fine dello sblocco.
    if (!giving && r == -1 && ftst == 1 && !fan_holds(f, target)) low = 1;
    by_apple |= fan_apple[f];
    // Una rifiutata è in errore subito se non c'è Ftst da provare, altrimenti passato il tempo di uno sblocco normale;
    // e lo resta finché non la si comanda davvero.
    int late = take.waiting && now - take.since >= UNLOCK_GRACE;
    int err = r == -1 || yielded || (r == -2 && (ftst < 0 || last_err[f] || late));
    if (err && !last_err[f]) logf_("ventola %d: scrittura non riuscita, ora è %s", f, mode_name(f));
    if (!err && last_err[f]) logf_("ventola %d: di nuovo comandata", f);
    last_err[f] = err;
    changed |= r > 0;
    if (!err) all_bad = 0;
    if (!err && f == 0) target0 = target;
  }
  // Un minuto (12 giri a 5 s: con letture fallite il ciclo non va a 1 s) senza riuscire né a leggere né a scrivere:
  // se l'SMC non dà nemmeno il numero di ventole la connessione potrebbe essere morta. La riapre; se non si riapre
  // esce con errore e launchd lo rilancia.
  if (low) {
    if (!low_said) logf_("con Ftst a 1 una ventola non prende il target: le ridò tutte ad Apple (Ftst a 0) e riprovo");
    give_back();
  }
  low_said = low;
  if (nfans && !yielded) take_after(act, refused, now);
  if (!all_bad) dead = 0;
  else if (++dead >= 12 && fan_count() >= 0) dead = 0;  // l'SMC risponde: non è la connessione
  else if (dead >= 12) {
    logf_("l'SMC non risponde da un minuto: riapro la connessione");
    IOServiceClose(smc_conn);
    if (smc_open()) { logf_("AppleSMC non riapribile: esco, launchd mi rilancia"); return -1; }
    dead = 0;
  }
  cur_act = act; cur_t = t;
  cur_target = act == ACT_MANUAL ? target0 : value;  // in manuale: i giri della ventola 0

  // In DarkWake no (vedi sopra); a batteria o con l'impostazione spenta nemmeno.
  awake_set(awake_step(&awake, settings.keep_awake && !cur_battery && !dark, !warming(&s), s.avg, now));

  // Storia: un campione per giro; finché la media non è pronta vale quella delle letture della ripartenza.
  float ac[2] = {-1, -1};
  for (int f = 0; f < 2 && f < nfans; f++) if (fan_value(f, "Ac", &ac[f])) ac[f] = -1;
  TempRec x = {.avg = !warming(&s) ? s.avg : s.warm ? s.wsum / (float)s.warm : -1, .rmin = t, .rmax = t,
               .rpm = {ac[0], ac[1]}, .target = cur_target, .level = (uint8_t)(act == ACT_MAX ? LEVEL_MAX : c ? s.level : 0),
               .profile = (uint8_t)prof,
               .flags = (uint8_t)((manual.active && !dark ? 1 : 0) | (maxc ? 2 : 0) | (awake_held ? 4 : 0) | (t < 0 ? 8 : 0))};
  TempRec out; uint8_t raw[TEMP_REC];
  temp_acc_add(&acc_5s, &x); temp_acc_add(&acc_1m, &x);
  if (temp_acc_close(&acc_5s, now, 5, wall(), &out)) { temp_pack(raw, &out); ring_append(&ring_5s, raw); }
  if (temp_acc_close(&acc_1m, now, 60, wall(), &out)) { temp_pack(raw, &out); ring_append(&ring_1m, raw); }
  procs_sample();

  int warmed = was_warming && !warming(&s);
  int key = dark * 100000 + act * 1000 + (act == ACT_CURVE ? s.level : act == ACT_MANUAL ? manual.percent : 0);
  was_warming = warming(&s);
  if (key != last_key || changed || warmed || now - last_log >= 300) {  // a ogni cambio e comunque ogni 5 minuti
    char avg[32], reading[40], desc[64];
    if (warming(&s)) snprintf(avg, sizeof avg, "media in calcolo");
    else snprintf(avg, sizeof avg, "media %.1f °C", s.avg);
    if (t < 0) snprintf(reading, sizeof reading, "sensori non leggibili");
    else snprintf(reading, sizeof reading, "lettura %.1f °C (%s)", t, which);
    describe(desc, sizeof desc, act, &s, prof, dark, manual.percent);
    logf_("%s, %s -> %s, giri %.0f/%.0f%s%s%s%s", avg, reading, desc, ac[0], ac[1],
          by_apple ? " (Apple le tiene più alte: restano a lui)" : "", changed ? " (scritto)" : "",
          yielded ? " (macOS non le cede: restano ad Apple)" : take.waiting ? " (aspetto che macOS le ceda)" : "",
          !dark ? "" : manual.active ? " (Power Nap: manuale sospeso)" : c && !profile_curve(prof) ? " (Power Nap: curva di moderate)" : "");
    last_key = key; last_log = now;
  }
  write_status("running");
  return 0;
}

// --- Socket dei comandi ------------------------------------------------------------------------------------------
// Chiunque sul Mac può connettersi (serve all'app, che non gira come root): per questo ogni connessione ha 2 s per
// mandare la sua riga, i posti sono pochi e fissi, niente qui dentro aspetta un client. Tutto passa da poll() nel
// ciclo principale, che così resta l'unico a comandare le ventole.
enum { NCLIENTS = 8 };
typedef struct { int fd; size_t nin, nout, sent; char in[REQ_MAX], *out; double deadline; } Client;
static Client clients[NCLIENTS];
static int listen_fd = -1;

static void socket_open(void) {
  static const char path[] = RUN_DIR "/fancurve.sock";
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  for (int i = 0; i < NCLIENTS; i++) clients[i].fd = -1;
  if (sizeof path > sizeof a.sun_path) return;
  memcpy(a.sun_path, path, sizeof path);
  unlink(path);  // quello di una copia precedente: chi è arrivato fin qui ha il lock, non ce n'è un'altra in funzione
  listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (listen_fd < 0 || bind(listen_fd, (struct sockaddr *)&a, sizeof a) || chmod(path, 0666) || listen(listen_fd, 16) ||
      fcntl(listen_fd, F_SETFL, O_NONBLOCK) || fcntl(listen_fd, F_SETFD, FD_CLOEXEC)) {
    logf_("socket %s non apribile (%s): l'app Fan Monitor non potrà mandare comandi", path, strerror(errno));
    if (listen_fd >= 0) close(listen_fd);
    listen_fd = -1;
  }
}

static void client_close(Client *c) {
  close(c->fd); free(c->out);
  memset(c, 0, sizeof *c);
  c->fd = -1;
}
// Manda quel che resta della risposta e chiude quando è finita, o se il client non la vuole più.
static void client_flush(Client *c) {
  while (c->sent < c->nout) {
    ssize_t w = write(c->fd, c->out + c->sent, c->nout - c->sent);
    if (w > 0) c->sent += (size_t)w;
    else if (w < 0 && errno == EAGAIN) return;  // il client legge piano: si riprende quando poll dice che c'è posto
    else if (!(w < 0 && errno == EINTR)) break;
  }
  client_close(c);
}
// text è allocato e passa al client; da qui ha altri 2 s per leggersi la risposta.
static void client_reply(Client *c, char *text) {
  if (!text) { client_close(c); return; }
  c->out = text; c->nout = strlen(text); c->sent = 0; c->deadline = mono() + 2;
  client_flush(c);
}
static void client_say(Client *c, const char *a, const char *b) {
  char *text = NULL;
  if (asprintf(&text, "%s%s\n", a, b) < 0) text = NULL;
  client_reply(c, text);
}

// Chi sta dall'altra parte può cambiare qualcosa solo se è root o un amministratore (gruppo admin, gid 80). Si chiede
// solo per i comandi che cambiano qualcosa, e la risposta vale 5 minuti per uid (admin_cached).
static int peer_may_change(int fd) {
  static AdminCache cache;
  uid_t uid; gid_t gid; uuid_t user, admin; int member = 0;
  if (getpeereid(fd, &uid, &gid)) return 0;
  if (uid == 0) return 1;
  int known = admin_cached(&cache, uid, mono());
  if (known >= 0) return known;
  if (mbr_uid_to_uuid(uid, user) || mbr_gid_to_uuid(80, admin) || mbr_check_membership(user, admin, &member)) {
    admin_remember(&cache, uid, 0, mono(), ADMIN_FAIL_TTL);
    return 0;
  }
  admin_remember(&cache, uid, member == 1, mono(), ADMIN_TTL);
  return member == 1;
}

// Con smc_lock. Le ventole le muove il giro che parte subito dopo. NULL, o l'errore da rispondere: un'impostazione
// che non si salva non si cambia nemmeno in memoria, altrimenti al riavvio tornerebbe quella di prima.
static const char *command(const Command *c) {
  switch (c->kind) {
  case CMD_PROFILE:
    if (settings.profile[c->source] != c->profile) {
      int old = settings.profile[c->source];
      settings.profile[c->source] = c->profile;
      if (settings_save()) { settings.profile[c->source] = old; return "cannot save settings"; }
      logf_("profilo per %s: %s", c->source ? "la batteria" : "l'alimentatore", PROFILE_ID[c->profile]);
    }
    if (manual_off(&manual)) { logf_("manuale spento: scelto un profilo"); event(EV_MANUAL_OFF, 0); }
    if (cur_profile >= 0) follow_profile();  // prima del primo giro la sorgente non si sa ancora: ci pensa lui
    energy_due = 1;  // anche a profilo uguale: se pmset aveva rifiutato, riprova
    break;
  case CMD_MANUAL:
    manual_on(&manual, c->percent, c->seconds, mono(), wall());
    if (c->seconds) logf_("manuale al %d %% per %d s", c->percent, c->seconds);
    else logf_("manuale al %d %% finché non lo spegni", c->percent);
    event(EV_MANUAL_ON, c->percent);
    break;
  case CMD_AUTO:
    if (manual_off(&manual)) { logf_("manuale spento"); event(EV_MANUAL_OFF, 0); }
    break;
  case CMD_KEEP_AWAKE:
    if (settings.keep_awake != c->on) {
      settings.keep_awake = c->on;
      if (settings_save()) { settings.keep_awake = !c->on; return "cannot save settings"; }
      logf_(c->on ? "tenere sveglio il Mac mentre è caldo: acceso" : "tenere sveglio il Mac mentre è caldo: spento");
    }
    break;
  }
  // Un comando accettato arriva dall'app, cioè da qualcuno davanti al Mac: se la notifica del risveglio completo si
  // fosse persa, il manuale non resta sospeso per sempre. E se macOS non cedeva le ventole, si riprova adesso.
  dark = 0; take.until = 0;
  return NULL;
}

// La riga è arrivata. 1 se ha cambiato qualcosa.
static int client_request(Client *c, size_t len) {
  Command cmd;
  const char *err = parse_command(c->in, len, &cmd);
  if (err) { client_say(c, "error ", err); return 0; }
  if (cmd.kind == CMD_PROCS) { client_reply(c, procs_reply()); return 0; }
  if (!peer_may_change(c->fd)) { client_say(c, "error ", "permission denied"); return 0; }
  pthread_mutex_lock(&smc_lock);
  err = command_refusal(&cmd, &s, nfans);
  if (!err) err = command(&cmd);
  pthread_mutex_unlock(&smc_lock);
  if (err) { client_say(c, "error ", err); return 0; }
  client_say(c, "ok", "");
  return 1;
}

static int client_read(Client *c) {
  size_t len = 0; const char *err = NULL;
  ssize_t r = read(c->fd, c->in + c->nin, sizeof c->in - c->nin);
  if (r < 0 && (errno == EAGAIN || errno == EINTR)) return 0;
  if (r < 0) { client_close(c); return 0; }
  if (r == 0) { client_say(c, "error ", "malformed"); return 0; }  // chiuso prima del fine riga
  c->nin += (size_t)r;
  int k = request_scan(c->in, c->nin, &len, &err);
  if (k < 0) client_say(c, "error ", err);
  return k > 0 ? client_request(c, len) : 0;
}

// Aspetta al più wait secondi (e mai più di 1, per accorgersi di un segnale) servendo il socket. 1 se un comando
// ha cambiato qualcosa: il giro va fatto subito.
static int serve(double wait) {
  struct pollfd p[NCLIENTS + 1]; Client *who[NCLIENTS + 1];
  int n = 0, changed = 0, room = 0;
  double now = mono();
  for (int i = 0; i < NCLIENTS; i++) {
    Client *c = &clients[i];
    if (c->fd < 0) { room = 1; continue; }
    if (c->deadline - now < wait) wait = c->deadline - now;
    who[n] = c; p[n++] = (struct pollfd){c->fd, c->out ? POLLOUT : POLLIN, 0};
  }
  if (listen_fd >= 0 && room) { who[n] = NULL; p[n++] = (struct pollfd){listen_fd, POLLIN, 0}; }  // posti finiti: gli altri aspettano in coda
  wait = wait > 1 ? 1 : wait < 0 ? 0 : wait;
  if (poll(p, (nfds_t)n, (int)(wait * 1000) + 1) < 0) return 0;
  now = mono();
  for (int i = 0; i < n; i++) {
    Client *c = who[i];
    if (!c) {
      for (int j = 0; j < NCLIENTS && (p[i].revents & POLLIN); j++) {
        if (clients[j].fd >= 0) continue;
        int fd = accept(listen_fd, NULL, NULL);
        if (fd < 0) break;
        if (fcntl(fd, F_SETFL, O_NONBLOCK) || fcntl(fd, F_SETFD, FD_CLOEXEC)) { close(fd); continue; }
        clients[j] = (Client){.fd = fd, .deadline = now + 2};
      }
      continue;
    }
    if (c->out) { if (p[i].revents) client_flush(c); }
    else if (p[i].revents) changed |= client_read(c);
    if (c->fd < 0 || now < c->deadline) continue;
    if (c->out) client_close(c);            // non si è letto la risposta in tempo
    else client_say(c, "error ", "timeout");  // non ha mandato la riga in tempo
  }
  return changed;
}

int main(int argc, char **argv) {
  // Un log scritto su una pipe chiusa (| tee), o una risposta a un client che ha già chiuso, non deve uccidere il
  // programma con le ventole in manuale.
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
  // Uscendo con errore launchd lo rilancia: se l'SMC all'avvio non era pronto, riprova da solo. Senza ventole (MacBook
  // Air) invece resta in funzione per sensori, storia e processi: uscire farebbe ripartire launchd all'infinito.
  if (nfans < 0) { logf_("numero di ventole non leggibile"); return 1; }
  collect_tkeys();
  settings_load();
  char found[200];

  if (geteuid() != 0) {  // prova senza privilegi: stessa partenza del servizio, nessuna scrittura
    int prof = settings.profile[on_battery()], ended = EV_NONE;
    start(&s, tracking_curve(prof), mono());
    for (int i = 0; i < WARM; i++) { if (i) sleep(1); step(&s, max_temp(which), mono()); }
    char desc[64], avg[40];
    describe(desc, sizeof desc, decide(&manual, &s, profile_curve(prof) != NULL, 0, mono(), &ended), &s, prof, 0, 0);
    if (warming(&s)) snprintf(avg, sizeof avg, "sensori non leggibili");
    else snprintf(avg, sizeof avg, "media di %d letture %.1f °C", WARM, s.avg);
    printf("senza sudo: %d ventole, %d sensori del chip%s, %s (più caldo: %s), profilo %s -> partirei da: %s\n",
           nfans, ntkeys, scan_complete ? "" : " (scansione incompleta)", avg, which, PROFILE_ID[prof],
           nfans ? desc : "niente, non ci sono ventole");
    smc_summary(found, sizeof found);
    printf("SMC: %s\n", found);
    return 0;
  }

  // Una copia sola: il servizio e una copia lanciata a mano si contenderebbero le ventole ogni 5 s.
  // Esce con errore, così launchd riprova ogni 10 s e prende il posto della copia a mano quando finisce.
  int lock = open(RUN_DIR "/fancurve.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0644);
  if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
    logf_("c'è già un fancurve in funzione (il servizio o una copia lanciata a mano): esco");
    return 1;
  }

  // Le cartelle le crea install.sh; lanciato a mano senza installare servono lo stesso.
  mkdir(DB_DIR, 0755); mkdir(SETTINGS_DIR, 0755);
  ring_open(&ring_5s); ring_open(&ring_1m); ring_open(&ring_ev); ring_open(&ring_pr);
  events_resume();
  procs = calloc(PROCS_MAX, sizeof *procs); procs_old = calloc(PROCS_MAX, sizeof *procs_old);
  if (!procs || !procs_old) procs = NULL;  // senza memoria niente lista dei processi; il resto funziona
  socket_open();

  IONotificationPortRef port = NULL; io_object_t notifier;
  pm_root = IORegisterForSystemPower(NULL, &port, on_power, &notifier);
  if (pm_root) IONotificationPortSetDispatchQueue(port, dispatch_queue_create("fancurve.power", NULL));

  pthread_mutex_lock(&smc_lock);  // la notifica di stop può già arrivare e scrivere nel log
  start(&s, &MODERATE, mono()); last_scan = mono();
  temp_acc_reset(&acc_5s, mono()); temp_acc_reset(&acc_1m, mono());
  logf_("avvio: %d ventole, %d sensori del chip%s%s", nfans, ntkeys,
        scan_complete ? "" : " (scansione incompleta, riprovo ogni minuto)",
        pm_root ? "" : "; notifiche di stop NON disponibili: durante lo stop le ventole restano come sono");
  max_temp(which);
  smc_summary(found, sizeof found);
  logf_("SMC: %s", found);
  pthread_mutex_unlock(&smc_lock);

  double next = 0, last = 0, energy_at = 0;
  int kick = 0;
  while (!stop) {
    if (cycle_due(mono(), next, last, kick)) {
      kick = 0; last = mono();
      pthread_mutex_lock(&smc_lock);
      if (asleep) {
        int w = woke_up();
        // Senza la notifica del risveglio completo è un DarkWake, anche quando lo stop non si è visto: nel dubbio
        // la curva (con le sue sicurezze), finché arriva la notifica o un comando dall'app.
        if (w) { asleep = 0; dark = 1; resumed(); }
      }
      int rc = asleep ? 0 : cycle();
      if (asleep) write_status("asleep");  // resta fresco anche se lo stop annunciato tarda
      // Una lettura al secondo durante la ripartenza (se i sensori rispondono) e in attesa del risveglio, così lo vede
      // subito; altrimenti ogni 5 s.
      int pause = asleep || (warming(&s) && !s.fails) || (take.waiting && take.fast) ? 1 : 5;
      int sleeping = asleep;
      pthread_mutex_unlock(&smc_lock);
      if (rc) return 1;
      next = mono() + pause;
      // Dopo il giro, così un cambio di profilo muove prima le ventole. Ogni minuto si rilegge soltanto, per
      // mostrare nell'app la modalità vera anche se l'ha cambiata qualcun altro.
      if (!sleeping && (energy_due || mono() - energy_at >= 60)) {
        // Un cambio fallito per pmset lento o per il disco si ritenta al minuto dopo. Gli altri errori no: se macOS
        // non applica la modalità, o l'utente l'ha cambiata a mano, riprovare ogni minuto gli farebbe la guerra.
        int apply_it = energy_due || energy_retry;
        energy_due = 0;
        energy_retry = energy_sync(apply_it) && apply_it;
        energy_at = mono();
      }
    }
    // Un comando fa partire subito il giro dopo, ma non prima di 1 s dal precedente (cycle_due).
    if (serve((kick && last + 1 < next ? last + 1 : next) - mono())) kick = 1;
  }

  // Fermato: l'automatico di Apple funziona (provato il 2 dic), quindi gli ridà il controllo.
  pthread_mutex_lock(&smc_lock);
  int ok = !release_all();
  for (int f = 0; f < nfans && !ok; f++)
    if (fan_mode(f) != 0) logf_("ventola %d: NON sono riuscito a rimetterla in automatico, ora è %s", f, mode_name(f));
  // Ftst rimasto a 1: uscendo le ventole restano in manuale al massimo, non in automatico dove non le comanda nessuno.
  if (ftst_stuck) logf_("Ftst è rimasto a 1: ventole lasciate in manuale al massimo. Se non riparto, riavvia il Mac");
  logf_(ok ? "fermato: ventole in automatico" : "fermato con errori: controlla con 'fans'");
  awake_set(0);
  manual_off(&manual); cur_act = ACT_APPLE;
  write_status("stopped");
  if (listen_fd >= 0) { close(listen_fd); unlink(RUN_DIR "/fancurve.sock"); }
  pthread_mutex_unlock(&smc_lock);
  return ok ? 0 : 1;
}
#endif
