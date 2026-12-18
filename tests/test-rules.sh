#!/usr/bin/env bash
# The rules one at a time: hot (and its sensor), autokill, --instant, the
# command-line patterns, and several dead sockets at once.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

reset() { rm -rf "$STATE" "$RB_PROC" "$T/notified"; mkdir -p "$RB_PROC"; : > "$T/closewait"; }

echo "-- hot: needs the sensor and HOT_TEMP"
mkdir -p "$RB_HWMON/hwmon0" "$RB_HWMON/hwmon6"
echo acpitz > "$RB_HWMON/hwmon0/name"; echo 99000 > "$RB_HWMON/hwmon0/temp1_input"
echo k10temp > "$RB_HWMON/hwmon6/name"
echo Tccd1 > "$RB_HWMON/hwmon6/temp3_label"; echo 50000 > "$RB_HWMON/hwmon6/temp3_input"
echo Tctl > "$RB_HWMON/hwmon6/temp1_label"; echo 70800 > "$RB_HWMON/hwmon6/temp1_input"
printf 'SAMPLE_SECONDS=0\nLONG_MINUTES=0\n' > "$CONF/restraining-bolt.conf"
reset; mkproc 201 cc1 0 10
scan_at 0; burn 201 100 300; scan_at 5
check "HOT_TEMP=0: off"            [ "$SCAN_RC" = 0 ]
check "status reads Tctl, not acpitz or Tccd1" grep -q $'^temperature\t70°C (auto)$' <<< "$("$RB" status)"
printf 'SAMPLE_SECONDS=0\nLONG_MINUTES=0\nHOT_TEMP=65\nHOT_MINUTES=5\n' > "$CONF/restraining-bolt.conf"
reset; mkproc 201 cc1 0 10
scan_at 0; burn 201 100 300; scan_at 5
check "hot at 70°C"                same "$(reason_of 201)" "hot (70°C)"
echo 60000 > "$RB_HWMON/hwmon6/temp1_input"
burn 201 100 300; scan_at 10
check "cooled to 60: not hot"      [ "$SCAN_RC" = 0 ]
printf 'SAMPLE_SECONDS=0\nTEMP_SENSOR=k10temp:Tccd1\n' > "$CONF/restraining-bolt.conf"
check "a named sensor"             grep -q $'^temperature\t50°C (k10temp:Tccd1)$' <<< "$("$RB" status)"
printf 'SAMPLE_SECONDS=0\nTEMP_SENSOR=nosuch:Tctl\n' > "$CONF/restraining-bolt.conf"
check "a missing sensor is said"   grep -q $'^temperature\tno sensor (nosuch:Tctl)$' <<< "$("$RB" status)"

echo "-- helper patterns match the command line too"
printf 'SAMPLE_SECONDS=0\nHELPERS=*kio_ftp.so*\nHELPER_MINUTES=5\nLONG_MINUTES=0\n' > "$CONF/restraining-bolt.conf"
reset; mkproc 301 kioworker 0 10 "kioworker /usr/lib/kio_ftp.so"; mkproc 302 kioworker 0 11 "kioworker /usr/lib/kio_file.so"
scan_at 0; burn 301 100 300; burn 302 100 300; scan_at 5
check "the ftp worker only"        same "$(flagged_pids)" "301"

echo "-- several dead sockets of one process"
printf 'SAMPLE_SECONDS=0\nLONG_MINUTES=0\n' > "$CONF/restraining-bolt.conf"
reset; mkproc 401 kioworker 0 10
closewait 401 kioworker 192.168.3.99:21; closewait 401 kioworker 192.168.3.99:21; closewait 999 other 10.0.0.1:80
scan_at 0; burn 401 80 300; scan_at 5
check "counted"                    same "$(reason_of 401)" "dead-socket (2× 192.168.3.99:21)"
: > "$T/closewait"; mkproc 402 idlewait 0 12; closewait 402 idlewait 10.0.0.2:22
burn 401 80 300; scan_at 10
check "CLOSE-WAIT but idle: no"    bash -c "! grep -q '^402' <<< '$SCAN_OUT'"

echo "-- --instant: every busy process, now, nothing kept"
printf 'SAMPLE_SECONDS=0\n' > "$CONF/restraining-bolt.conf"
reset; mkproc 501 busy 0 10
# One fake process cannot burn CPU while the engine measures it, so the
# instant measurement is checked against a real one below; here, that it
# keeps no state and sends nothing.
scan_at 0 --instant
check "no state"                   [ ! -f "$STATE/samples" ]
check "nothing sent"               [ ! -f "$T/notified" ]
unset RB_PROC
spin=$(bash -c 'while :; do :; done' >/dev/null 2>&1 & echo $!)
printf 'SAMPLE_SECONDS=1\nLONG_MINUTES=0\n' > "$CONF/restraining-bolt.conf"
out=$("$RB" scan --instant 2>/dev/null); rc=$?
kill "$spin" 2>/dev/null
check "a real spinning process is listed now" grep -q "^${spin}"$'\t'".*"$'\t''-'$'\t''busy'$'\t' <<< "$out"
check "exit 10"                    [ "$rc" = 10 ]
check "still no state"             [ ! -f "$STATE/samples" ]
export RB_PROC="$T/proc"

echo "-- autokill: only a matching reason and pattern, and only after a real scan"
printf 'SAMPLE_SECONDS=0\nLONG_MINUTES=0\nKILL_GRACE=2\n' > "$CONF/restraining-bolt.conf"
reset
victim=$(sleep 300 >/dev/null 2>&1 & echo $!)
bystander=$(sleep 300 >/dev/null 2>&1 & echo $!)
mkproc "$victim" kioworker 0 10 "kioworker kio_ftp.so"
mkproc "$bystander" kioworker 0 11 "kioworker kio_file.so"
closewait "$victim" kioworker 192.168.3.99:21; closewait "$bystander" kioworker 192.168.3.99:21
"$RB" autokill add dead-socket '*kio_ftp.so*' >/dev/null 2>&1
scan_at 0; burn "$victim" 100 300; burn "$bystander" 100 300
scan_at 5 --dry-run
check "dry run kills nothing"      kill -0 "$victim"
scan_at 5
sleep 0.3
check "the ftp worker is gone"     bash -c "! kill -0 $victim 2>/dev/null"
check "the file worker is not"     kill -0 "$bystander"
check "and is flagged instead"     same "$(flagged_pids)" "$bystander"
check "logged"                     grep -q "autokilled ${victim} kioworker cpu=100% busy=5m rule=\"dead-socket \*kio_ftp.so\*\"" "$STATE/events.log"
check "a plain notice, not a question" grep -q "Killed rogue process: kioworker (${victim})" "$T/notified"
"$RB" autokill add away kioworker >/dev/null 2>&1
burn "$bystander" 100 300; scan_at 7
check "a rule for another reason does not apply" kill -0 "$bystander"
kill "$bystander" 2>/dev/null

finish
