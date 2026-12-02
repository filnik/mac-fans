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
# Se un profilo aveva cambiato la modalità energetica, rimette quella trovata prima: tolte le impostazioni non lo
# saprebbe più nessuno.
SETTINGS="/Library/Application Support/fancurve"
# Se non ci riesce si ferma prima di togliere le impostazioni, che sono l'unico posto dove è scritta: si rilancia.
for pair in ac:-c battery:-b; do
  mode=$(sed -n "s/^saved_powermode_${pair%%:*}=\([0-2]\)\$/\1/p" "$SETTINGS/settings" 2>/dev/null | head -1)
  if [ -n "$mode" ] && ! pmset "${pair##*:}" powermode "$mode"; then
    echo "servizio fermato, ma non sono riuscito a rimettere la modalità energetica ($pair, powermode $mode):"
    echo "non ho tolto niente, riprova"
    exit 1
  fi
done
# Il file di lock resta: toglierlo lascerebbe partire una seconda copia accanto a una lanciata a mano.
if ! rm -f /Library/LaunchDaemons/$LABEL.plist /usr/local/libexec/fancurve /etc/newsyslog.d/$LABEL.conf \
          /var/run/fancurve.json /var/run/fancurve.json.tmp /var/run/fancurve.sock ||
   ! rm -rf "$SETTINGS" /var/db/fancurve; then
  echo "servizio fermato, ma non sono riuscito a togliere tutti i file: riprova"
  exit 1
fi
if [ ! -x $FANS ]; then
  echo "tolto, ma manca $FANS per controllare le ventole. Dalla cartella del progetto:"
  echo "  cc -O2 -framework IOKit -o fans fans.c && sudo ./fans auto"
  exit 1
fi
if ! $FANS auto; then
  echo "tolto, ma le ventole non risultano in automatico: riprova con 'sudo $FANS auto' o riavvia il Mac"
  exit 1
fi
rm -f $FANS
echo "tolto, ventole in automatico. I log restano in /var/log/fancurve.log*"
