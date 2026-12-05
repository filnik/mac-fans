// fans: legge o imposta a mano le ventole.
//   fans              giri, target e modalità di ogni ventola
//   sudo fans auto    ventole in automatico (le comanda Apple)
//   sudo fans max     ventole in manuale al massimo
//   sudo fans 3000    ventole in manuale a 3000 giri (limitato tra minimo e massimo di ciascuna)
// Solo Mac Apple Silicon. Compilare: cc -O2 -Wall -framework IOKit -o fans fans.c
#include "smc.h"
#include <fcntl.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

static void show(int n) {
  for (int f = 0; f < n; f++) {
    float ac = -1, tg = -1, mn = -1, mx = -1;
    fan_value(f, "Ac", &ac); fan_value(f, "Tg", &tg); fan_value(f, "Mn", &mn); fan_value(f, "Mx", &mx);
    int m = fan_mode_raw(f);
    printf("ventola %d: %4.0f giri, target %4.0f, min %4.0f, max %4.0f, modalità %s\n", f, ac, tg, mn, mx,
           m == 1 ? "MANUALE" : m == 0 ? "auto" : m == 3 ? "auto (3: la tiene macOS)" : "?");
  }
  // Cosa cambia da un Mac all'altro: il nome della chiave della modalità e la chiave Ftst (portatili M3 e M4).
  char k[5] = "";
  int ftst = fan_ftst();
  if (fan_md_key(0, k)) printf("chiave della modalità non trovata (né F0md né F0Md): le ventole non si possono comandare\n");
  else if (ftst < 0) printf("chiave della modalità %s, senza Ftst\n", k);
  else printf("chiave della modalità %s, Ftst = %d%s\n", k, ftst, ftst ? " (sblocco attivo: macOS non comanda le ventole)" : "");
}

// Ftst non torna a 0: macOS non riprende le ventole e in automatico non le comanderebbe nessuno. Meglio in manuale al
// massimo, finché un 'fans auto' riesce o il Mac si riavvia.
static void hold_max_all(int n) {
  fprintf(stderr, "Ftst non torna a 0: lascio le ventole in manuale al massimo; riprova 'sudo ./fans auto' o riavvia il Mac\n");
  for (int f = 0; f < n; f++) fan_manual_unlocked(f, 1e9f);
}

// Tutte le ventole in manuale a want; ritorna quelle non riuscite, un bit per ventola. Sui portatili M3 e M4 macOS le
// tiene: si mette Ftst a 1 e si riprova finché le lascia, al più 30 s. Con Ftst a 1 nessuna resta in automatico:
// se una non si prende, tornano tutte ad Apple.
static int take_all(int n, float want) {
  int left = 0;
  for (int f = 0; f < n; f++) if (fan_manual(f, want)) left |= 1 << f;
  if (!left || fan_ftst() < 0) return left;
  fprintf(stderr, "macOS tiene le ventole: chiedo lo sblocco (Ftst) e aspetto fino a 30 s\n");
  fan_ftst_set(1);
  for (int i = 0; i < 60 && left; i++) {
    usleep(500000);
    for (int f = 0; f < n; f++) if ((left >> f & 1) && !fan_manual(f, want)) left &= ~(1 << f);
  }
  if (left) {
    for (int f = 0; f < n; f++) fan_release(f);
    if (fan_ftst_clear()) hold_max_all(n);
  }
  return left;
}

int main(int c, char **v) {
  if (smc_open()) { fprintf(stderr, "AppleSMC non apribile\n"); return 1; }
  int n = fan_count();
  if (n < 0) { fprintf(stderr, "numero di ventole non leggibile\n"); return 1; }
  // Senza ventole "auto" va bene così com'è: uninstall.sh lo usa per controllare che siano tornate ad Apple.
  if (n == 0) { fprintf(stderr, "questo Mac non ha ventole\n"); return c >= 2 && strcmp(v[1], "auto") ? 1 : 0; }
  if (c < 2) { show(n); return 0; }

  float want = 0;
  char *end = NULL;
  int to_auto = !strcmp(v[1], "auto");
  if (!to_auto) want = !strcmp(v[1], "max") ? 1e9f : strtof(v[1], &end);
  if (!to_auto && (!(want > 0) || !isfinite(want) || (end && *end))) {  // rifiuta anche "nan", "inf", "3000abc"
    fprintf(stderr, "uso: fans [auto | max | giri]\n"); return 1;
  }
  if (geteuid() != 0) { fprintf(stderr, "per cambiare le ventole serve sudo\n"); return 1; }
  // fancurve in funzione tiene questo lock: entro pochi secondi riprenderebbe le ventole.
  int lock = open("/var/run/fancurve.lock", O_RDONLY);
  if (lock >= 0) {
    if (flock(lock, LOCK_EX | LOCK_NB)) fprintf(stderr, "attenzione: fancurve è in funzione e tra pochi secondi riprende "
                                                        "le ventole; per comandarle a mano toglilo con sudo ./uninstall.sh\n");
    close(lock);
  }

  int rc = 0, left = 0;
  if (to_auto) {
    for (int f = 0; f < n; f++) if (fan_release(f)) left |= 1 << f;
    if (fan_ftst_clear()) { hold_max_all(n); rc = 1; }
  } else left = take_all(n, want);
  for (int f = 0; f < n; f++) {
    if (left >> f & 1) {
      fprintf(stderr, "ventola %d: non riuscita, guarda la modalità qui sotto\n", f);
      rc = 1;
    }
  }
  show(n);
  return rc;
}
