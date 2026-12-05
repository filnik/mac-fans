#!/bin/sh
# Compila, prova e installa fancurve come servizio di sistema che parte all'avvio. Va lanciato con sudo.
# I programmi finiscono in /usr/local/libexec, di proprietà di root: nessun processo dell'utente
# può sostituire i file che poi girano come root. Installa anche 'fans', che uninstall.sh usa per
# controllare che le ventole siano tornate in automatico.
set -e
[ "$(id -u)" = 0 ] || { echo "lancialo con sudo"; exit 1; }
DIR=$(cd "$(dirname "$0")" && pwd)
LABEL=dev.neednerd.fancurve
LOG=/var/log/fancurve.log
# Il servizio registrato da Fan Monitor (SMAppService) ha la stessa etichetta: da qui non lo si ferma né lo si
# sostituisce. Lo si riconosce dal programma dentro un'app, o dal fatto che è caricato senza il plist di install.sh.
managed_by_app() {  # $1: l'uscita di 'launchctl print system/$LABEL'
  [ -n "$1" ] || return 1
  printf '%s\n' "$1" | grep -Eq '^[[:space:]]*(program|path) = .*\.app/Contents/' && return 0
  [ ! -f /Library/LaunchDaemons/$LABEL.plist ]
}
if managed_by_app "$(launchctl print system/$LABEL 2>/dev/null)"; then
  echo "il servizio fancurve in funzione è quello installato dall'app Fan Monitor: non lo tocco."
  echo "Toglilo prima da Fan Monitor › Settings › Fan service › Remove, poi rilancia install.sh."
  exit 1
fi
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

cc -DTEST -o "$BUILD/fancurve-test" "$DIR/fancurve.c"
"$BUILD/fancurve-test"
cc -O2 -Wall -framework IOKit -o "$BUILD/fancurve" "$DIR/fancurve.c"
cc -O2 -Wall -framework IOKit -o "$BUILD/fans" "$DIR/fans.c"
plutil -lint "$DIR/$LABEL.plist" >/dev/null
newsyslog -n -f "$DIR/$LABEL.newsyslog.conf" >/dev/null  # sintassi della rotazione dei log

# Ferma la versione già installata e aspetta che launchd l'abbia tolta davvero.
launchctl bootout system/$LABEL 2>/dev/null || true
i=0
while launchctl print system/$LABEL >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -gt 30 ] && { echo "il servizio vecchio non si ferma"; exit 1; }
  sleep 0.5
done

install -d -o root -g wheel -m 755 /usr/local/libexec
# Storia (file ad anello di dimensione fissa) e impostazioni: solo root ci scrive, tutti leggono.
install -d -o root -g wheel -m 755 /var/db/fancurve "/Library/Application Support/fancurve"
install -o root -g wheel -m 755 "$BUILD/fancurve" /usr/local/libexec/fancurve
install -o root -g wheel -m 755 "$BUILD/fans" /usr/local/libexec/fans
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
# Rotazione dei log: un file al giorno, le ultime 3 settimane (vedi il file).
install -o root -g wheel -m 644 "$DIR/$LABEL.newsyslog.conf" /etc/newsyslog.d/$LABEL.conf
if [ -f $LOG ]; then N=$(wc -l < $LOG); else N=0; fi
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
sleep 8
# Il log può essere stato ruotato nel frattempo (a 10 MB o dopo 24 ore): allora le righe nuove sono tutto il file.
if [ -f $LOG ] && [ "$(wc -l < $LOG)" -lt "$N" ]; then N=0; fi
NEW=$(tail -n +$((N + 1)) $LOG 2>/dev/null || true)
if ! launchctl print system/$LABEL 2>/dev/null | grep -q 'state = running'; then
  echo "il servizio è installato ma NON è in funzione. Righe nuove di $LOG:"
  echo "${NEW:-(nessuna)}"
  echo "guarda anche /var/log/fancurve.err e 'launchctl print system/$LABEL'"
  exit 1
fi
echo "installato e in funzione. Righe nuove di $LOG:"
echo "${NEW:-(nessuna)}"
