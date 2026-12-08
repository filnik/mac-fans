# fake pmset: keeps the power mode in two files; pm_hang, pm_hang_write (the next write only: it changes nothing and
# hangs), pm_hang_writes (every write, while the file is there), pm_noline, pm_refuse and pm_no2 (a Mac without High Power: only powermode 2 is refused) simulate the faults.
# pmset_fake FILE FOLDER: the one for the tests is in $W, the one for the other Macs in $W/o.
# pm_log: every write, with the saved and call modes the settings file had on disk when pmset ran.
pmset_fake() {
cat > "$1" <<EOS
#!/bin/sh
R=$2/run
[ -f \$R/pm_hang ] && exec /bin/sleep 3
[ -f \$R/pm_ac ] || echo 0 > \$R/pm_ac
[ -f \$R/pm_batt ] || echo 0 > \$R/pm_batt
if [ "\$1" = -g ]; then
  echo "Battery Power:"; echo " sleep                1"
  [ -f \$R/pm_noline ] || echo " powermode            \$(/bin/cat \$R/pm_batt)"
  echo "AC Power:"; echo " Sleep On Power Button 1"
  [ -f \$R/pm_noline ] || echo " powermode            \$(/bin/cat \$R/pm_ac)"
  exit 0
fi
echo "\$* saved:\$(/usr/bin/grep -E '^(saved|call)_powermode_' $2/set/settings | /usr/bin/tr '\n' ' ')" >> \$R/pm_log
[ -f \$R/pm_hang_write ] && { /bin/rm -f \$R/pm_hang_write; exec /bin/sleep 3; }
[ -f \$R/pm_hang_writes ] && exec /bin/sleep 3
[ -f \$R/pm_refuse ] && exit 1
[ -f \$R/pm_no2 ] && [ "\$3" = 2 ] && exit 1
case "\$1" in -c) echo "\$3" > \$R/pm_ac;; -b) echo "\$3" > \$R/pm_batt;; *) exit 1;; esac
while [ -f \$R/pm_hold_write ]; do /bin/sleep 0.01; done
EOS
chmod +x "$1"
}
