#!/bin/sh
# Toglie il servizio fancurve. Fermandosi, fancurve rimette le ventole in automatico; poi 'fans auto'
# lo ricontrolla. Va lanciato con sudo.
[ "$(id -u)" = 0 ] || { echo "lancialo con sudo"; exit 1; }
LABEL=dev.neednerd.fancurve
FANS=/usr/local/libexec/fans
launchctl bootout system/$LABEL 2>/dev/null
i=0
while launchctl print system/$LABEL >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -gt 30 ] && { echo "il servizio non si ferma: non ho tolto niente, riprova"; exit 1; }
  sleep 0.5
done
rm -f /Library/LaunchDaemons/$LABEL.plist /usr/local/libexec/fancurve /var/run/fancurve.lock
if [ ! -x $FANS ]; then
  echo "tolto, ma manca $FANS per controllare le ventole: lancia 'sudo fans auto' dalla cartella del progetto"
  exit 1
fi
if ! $FANS auto; then
  echo "tolto, ma le ventole non risultano in automatico: riprova con 'sudo $FANS auto' o riavvia il Mac"
  exit 1
fi
rm -f $FANS
echo "tolto, ventole in automatico. I log restano in /var/log/fancurve.log"
