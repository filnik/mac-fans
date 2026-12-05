#!/bin/sh
# Simulatore di fancurve: il demone vero (fancurve.c) con SMC, orologi, alimentazione, asserzioni e pmset finti, tempo
# 20 volte più veloce, file in una cartella temporanea. Prova socket, comandi, profili, manuale, Power Nap, file ad
# anello e un secondo avvio; poi gli SMC degli altri Mac (portatile M4 con Ftst, M1 con una ventola, MacBook Air senza
# ventole, chiave della modalità mancante, manuale rifiutato, Ftst che non torna a 0, sensori che si spengono). Non tocca il sistema e non serve sudo, ma deve poter aprire un socket Unix.
#   sim/run.sh            (la cartella di lavoro resta in $W, stampata alla fine)
F=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/fancurve-sim.XXXXXX") || exit 1
mkdir -p "$W/run" "$W/db" "$W/set" || exit 1
# pmset finto: tiene la modalità energetica in due file; pm_hang, pm_noline e pm_refuse simulano i guasti.
cat > "$W/pmset-fake" <<EOS
#!/bin/sh
R=$W/run
[ -f \$R/pm_hang ] && /bin/sleep 3
[ -f \$R/pm_ac ] || echo 0 > \$R/pm_ac
[ -f \$R/pm_batt ] || echo 0 > \$R/pm_batt
if [ "\$1" = -g ]; then
  echo "Battery Power:"; echo " sleep                1"
  [ -f \$R/pm_noline ] || echo " powermode            \$(/bin/cat \$R/pm_batt)"
  echo "AC Power:"; echo " Sleep On Power Button 1"
  [ -f \$R/pm_noline ] || echo " powermode            \$(/bin/cat \$R/pm_ac)"
  exit 0
fi
echo "\$* saved:\$(/usr/bin/grep saved_powermode_ $W/set/settings | /usr/bin/tr '\n' ' ')" >> \$R/pm_log
[ -f \$R/pm_refuse ] && exit 1
case "\$1" in -c) echo "\$3" > \$R/pm_ac;; -b) echo "\$3" > \$R/pm_batt;; *) exit 1;; esac
EOS
chmod +x "$W/pmset-fake"
cc -O1 -Wall -Wextra -Wno-unused-value -I"$F" -DRUN_DIR="\"$W/run\"" -DDB_DIR="\"$W/db\"" -DSETTINGS_DIR="\"$W/set\"" \
   -DPMSET="\"$W/pmset-fake\"" -framework IOKit -o "$W/sim" "$F/sim/sim.c" || exit 1
"$W/sim" || { echo "--- log"; tail -60 "$W/run/fancurve.log"; echo "cartella: $W"; exit 1; }
"$W/sim" "$(cat "$W/run/last_seq")" || { tail -20 "$W/run/fancurve.log"; echo "cartella: $W"; exit 1; }
# Gli altri Mac: lo stesso simulatore con le sue cartelle, vuotate a ogni giro; il log di ognuno resta in $W/<mac>.log.
cc -O1 -w -I"$F" -DRUN_DIR="\"$W/o/run\"" -DDB_DIR="\"$W/o/db\"" -DSETTINGS_DIR="\"$W/o/set\"" \
   -DPMSET="\"$W/pmset-fake\"" -framework IOKit -o "$W/sim-other" "$F/sim/sim.c" || exit 1
for M in m4 stuck lowtg m1 air nomode refuse sensors; do
  rm -rf "$W/o" && mkdir -p "$W/o/run" "$W/o/db" "$W/o/set" || exit 1
  "$W/sim-other" $M; RC=$?
  cp "$W/o/run/fancurve.log" "$W/$M.log" 2>/dev/null
  [ $RC = 0 ] || { echo "--- log"; tail -60 "$W/$M.log"; echo "cartella: $W"; exit 1; }
done
echo "cartella: $W"
