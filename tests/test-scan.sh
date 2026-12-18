#!/usr/bin/env bash
# scan: what gets flagged, when, and for which reason; one notification per
# episode; the allowlist; a restarted pid; a gap between scans; dry runs.
# A fake /proc and a fixed clock: 100% of one core is 100 ticks a second.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cat > "$CONF/restraining-bolt.conf" <<'EOF'
# the test's thresholds
CPU_THRESHOLD = 50
HELPER_MINUTES=10
AWAY_MINUTES=15
LONG_MINUTES="20"
SAMPLE_SECONDS=0
EOF
echo "mangosd" > "$CONF/allow.list"

mkproc 101 kioworker 0 500 "kioworker /usr/lib/kf6/kio/kio_ftp.so ftp"
mkproc 102 firefox   0 510
mkproc 103 baloo_file 0 520
mkproc 104 mangosd   0 530 "./mangosd -c mangosd.conf"
mkproc 105 idle      0 540
mkproc 106 restarter 0 550
mkproc 107 "Web Content (x)" 0 560
closewait 101 kioworker 192.168.3.99:21

step() {   # five minutes of work
    burn 101 100 300; burn 102 100 300; burn 103 60 300; burn 104 100 300
    burn 105 10 300;  burn 106 100 300; burn 107 49 300
}

echo "-- first scan: nothing to compare with"
scan_at 0
check "exit 0"                     [ "$SCAN_RC" = 0 ]
check "no output"                  [ -z "$SCAN_OUT" ]
check "state written"              grep -q '^sampled 1800000000000$' "$STATE/samples"

echo "-- 5 minutes: a busy process on a dead connection is flagged at once"
step; scan_at 5
check "exit 10"                    [ "$SCAN_RC" = 10 ]
check "only 101"                   same "$(flagged_pids)" "101"
check "reason names the peer"      same "$(reason_of 101)" "dead-socket (192.168.3.99:21)"
check "row: pid cpu busy reasons comm cmdline" \
      same "$SCAN_OUT" $'101\t100%\t5m\tdead-socket (192.168.3.99:21)\tkioworker\tkioworker /usr/lib/kf6/kio/kio_ftp.so ftp'
check "one notification for 101"   [ "$(notified_count 101 1)" = 1 ]
check "the notification says why"  grep -q 'Rogue process: kioworker (101).*100% CPU for 5m: dead-socket' "$T/notified"
check "events log"                 grep -q 'flagged 101 kioworker cpu=100% busy=5m dead-socket' "$STATE/events.log"
check "list shows it"              same "$("$RB" list 2>/dev/null | cut -f1,5)" $'101\tkioworker'
check "list's row is scan's row"   same "$("$RB" list 2>/dev/null)" "$SCAN_OUT"

echo "-- 10 minutes: the helper joins; a restarted pid starts over"
step; mkproc 106 restarter 0 999
scan_at 10
check "101 and 103"                same "$(flagged_pids)" "101 103"
check "103 is a helper"            same "$(reason_of 103)" "helper"
check "101 not notified again"     [ "$(notified_count 101 1)" = 1 ]
check "103 notified"               [ "$(notified_count 103 1)" = 1 ]

echo "-- 15 minutes, away: the browser and the long-busy show up"
step; RB_AWAY=1 scan_at 15
check "101 102 103"                same "$(flagged_pids)" "101 102 103"
check "102 for away"               same "$(reason_of 102)" "away"
check "103 for both"               same "$(reason_of 103)" "helper, away"
check "allowlisted 104 never"      bash -c "! grep -q '^104' <<< '$SCAN_OUT'"
check "106 restarted 5m ago: no"   bash -c "! grep -q '^106' <<< '$SCAN_OUT'"
check "49% is not busy"            bash -c "! grep -q '^107' <<< '$SCAN_OUT'"
check "a name with spaces is read" grep -q '^p 107 560 ' "$STATE/samples"

echo "-- 20 minutes, back: long"
step; scan_at 20
check "102 for long"               same "$(reason_of 102)" "long"
check "102 still one notification" [ "$(notified_count 102 1)" = 1 ]

echo "-- a process that calms down and spins again is a new episode"
burn 101 0 300; burn 102 100 300; burn 103 60 300; scan_at 25
check "101 calm: not flagged"      bash -c "! grep -q '^101' <<< '$SCAN_OUT'"
burn 101 100 300; scan_at 30
check "101 again"                  same "$(reason_of 101)" "dead-socket (192.168.3.99:21)"
check "and notified again"         [ "$(notified_count 101 2)" = 2 ]

echo "-- a 40-minute gap: re-measured, no repeat notification"
step; scan_at 70
check "stale: re-measured, nothing flagged" [ "$SCAN_RC" = 0 ]
check "said so"                    grep -q 'previous scan too old' <<< "$SCAN_ERR"
step; scan_at 75
check "101 flagged again"          same "$(reason_of 101)" "dead-socket (192.168.3.99:21)"
check "same episode: still 2"      [ "$(notified_count 101 2)" = 2 ]

echo "-- dry run: state untouched, nothing sent"
step; mkproc 108 newcomer 0 600; closewait 108 newcomer 10.0.0.8:443; scan_at 80; step; burn 108 100 300
cp "$STATE/samples" "$T/samples.80"
sleep 0.5; n_before=$(wc -l < "$T/notified")
scan_at 85 --dry-run; sleep 0.5
check "dry run flags"              grep -q '^108' <<< "$SCAN_OUT"
check "dry run wrote no state"     same "$(cat "$STATE/samples")" "$(cat "$T/samples.80")"
check "dry run sent nothing"       [ "$(wc -l < "$T/notified")" = "$n_before" ]
check "dry run logged nothing"     bash -c "! grep -q 'flagged 108' '$STATE/events.log'"

echo "-- --quiet prints nothing on stdout, still exits 10"
scan_at 85 --quiet --no-notify
check "quiet"                      [ -z "$SCAN_OUT" ]
check "exit 10"                    [ "$SCAN_RC" = 10 ]

finish
