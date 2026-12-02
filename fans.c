// fans: legge o imposta a mano le ventole.
//   fans              giri, target e modalità di ogni ventola
//   sudo fans auto    ventole in automatico (le comanda Apple)
//   sudo fans max     ventole in manuale al massimo
//   sudo fans 3000    ventole in manuale a 3000 giri (limitato tra minimo e massimo di ciascuna)
// Compilare: cc -O2 -Wall -framework IOKit -o fans fans.c
#include "smc.h"
#include <fcntl.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

static void show(int n) {
  for (int f = 0; f < n; f++) {
    float ac = -1, tg = -1, mx = -1;
    fan_value(f, "Ac", &ac); fan_value(f, "Tg", &tg); fan_value(f, "Mx", &mx);
    int m = fan_mode(f);
    printf("ventola %d: %4.0f giri, target %4.0f, max %4.0f, modalità %s\n", f, ac, tg, mx,
           m == 1 ? "MANUALE" : m == 0 ? "auto" : "?");
  }
}

int main(int c, char **v) {
  if (smc_open()) { fprintf(stderr, "AppleSMC non apribile\n"); return 1; }
  int n = fan_count();
  if (n <= 0) { fprintf(stderr, "nessuna ventola trovata\n"); return 1; }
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

  int rc = 0;
  for (int f = 0; f < n; f++) {
    if (to_auto ? fan_release(f) : fan_manual(f, want)) {
      fprintf(stderr, "ventola %d: non riuscita, guarda la modalità qui sotto\n", f);
      rc = 1;
    }
  }
  show(n);
  return rc;
}
