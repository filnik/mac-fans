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
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

cc -DTEST -o "$BUILD/fancurve-test" "$DIR/fancurve.c"
"$BUILD/fancurve-test"
cc -O2 -Wall -framework IOKit -o "$BUILD/fancurve" "$DIR/fancurve.c"
cc -O2 -Wall -framework IOKit -o "$BUILD/fans" "$DIR/fans.c"
plutil -lint "$DIR/$LABEL.plist" >/dev/null

# Ferma la versione già installata e aspetta che launchd l'abbia tolta davvero.
launchctl bootout system/$LABEL 2>/dev/null || true
i=0
while launchctl print system/$LABEL >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -gt 30 ] && { echo "il servizio vecchio non si ferma"; exit 1; }
  sleep 0.5
done

install -d -o root -g wheel -m 755 /usr/local/libexec
install -o root -g wheel -m 755 "$BUILD/fancurve" /usr/local/libexec/fancurve
install -o root -g wheel -m 755 "$BUILD/fans" /usr/local/libexec/fans
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
if [ -f $LOG ]; then N=$(wc -l < $LOG); else N=0; fi
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
sleep 8
echo "installato. Righe nuove di $LOG:"
NEW=$(tail -n +$((N + 1)) $LOG 2>/dev/null || true)
if [ -n "$NEW" ]; then echo "$NEW"; else echo "(nessuna: guarda /var/log/fancurve.err e 'launchctl print system/$LABEL')"; fi
