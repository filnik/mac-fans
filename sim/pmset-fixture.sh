# fake pmset: keeps the power mode in two files; pm_hang, pm_hang_write (the next write only: it changes nothing and
# hangs), pm_hang_writes (every write, while the file is there), pm_noline, pm_refuse and pm_no2 (a Mac without High Power: only powermode 2 is refused) simulate the faults.
# pm_hold_write and pm_hold_read keep a write that is done, or a read that is printed, from ending while the file is there.
# pm_low (9 Dec 2026): a Mac without High Power as macOS really shows one (16" M1 Pro, macOS 27.2): no powermode at all,
# only lowpowermode, 0 Automatic or 1 Low Power. A write must name the key the Mac has, with a value that key takes:
# powermode 0-2, or lowpowermode 0-1 with pm_low; anything else is refused (exit 1) and changes nothing. pm_low put on a
# Mac left in High Power (a pmset that leaves the powermode line out) shows it as lowpowermode 0: not Low Power.
# pmset_fake FILE FOLDER: the one for the tests is in $W, the one for the other Macs in $W/o.
# pm_log: every write, with the saved and call modes the settings file had on disk when pmset ran.
pmset_fake() {
cat > "$1" <<EOS
#!/bin/sh
R=$2/run
[ -f \$R/pm_hang ] && exec /bin/sleep 3
[ -f \$R/pm_ac ] || echo 0 > \$R/pm_ac
[ -f \$R/pm_batt ] || echo 0 > \$R/pm_batt
KEY=powermode; [ -f \$R/pm_low ] && KEY=lowpowermode
shown() { V=\$(/bin/cat \$1); [ \$KEY = lowpowermode ] && [ "\$V" = 2 ] && V=0; echo "\$V"; }
if [ "\$1" = -g ]; then
  echo "Battery Power:"; echo " sleep                1"
  [ -f \$R/pm_noline ] || printf ' %-20s %s\n' \$KEY "\$(shown \$R/pm_batt)"
  echo "AC Power:"; echo " Sleep On Power Button 1"
  [ -f \$R/pm_noline ] || printf ' %-20s %s\n' \$KEY "\$(shown \$R/pm_ac)"
  while [ -f \$R/pm_hold_read ]; do /bin/sleep 0.01; done
  exit 0
fi
echo "\$* saved:\$(/usr/bin/grep -E '^(saved|call)_powermode_' $2/set/settings | /usr/bin/tr '\n' ' ')" >> \$R/pm_log
[ -f \$R/pm_hang_write ] && { /bin/rm -f \$R/pm_hang_write; exec /bin/sleep 3; }
[ -f \$R/pm_hang_writes ] && exec /bin/sleep 3
[ -f \$R/pm_refuse ] && exit 1
[ -f \$R/pm_no2 ] && [ "\$3" = 2 ] && exit 1
[ "\$2" = \$KEY ] || exit 1
case "\$KEY \$3" in powermode\ [012]|lowpowermode\ [01]) ;; *) exit 1;; esac
case "\$1" in -c) echo "\$3" > \$R/pm_ac;; -b) echo "\$3" > \$R/pm_batt;; *) exit 1;; esac
while [ -f \$R/pm_hold_write ]; do /bin/sleep 0.01; done
EOS
chmod +x "$1"
}
