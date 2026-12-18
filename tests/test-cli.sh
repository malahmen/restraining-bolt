#!/usr/bin/env bash
# The command line: help, version, usage errors, the config parser, the
# allow and autokill lists, the timer and the cron line.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

rc_of() { "$RB" "$@" >/dev/null 2>&1; echo $?; }

echo "-- help, version, usage"
check "--help exits 0"             [ "$(rc_of --help)" = 0 ]
check "--help lists scan"          grep -q '^  scan ' <<< "$("$RB" --help)"
check "--version"                  grep -qE '^restraining-bolt [0-9]+\.[0-9]+\.[0-9]+$' <<< "$("$RB" --version)"
check "no command: 2"              [ "$(rc_of)" = 2 ]
check "unknown command: 2"         [ "$(rc_of frobnicate)" = 2 ]
check "unknown scan option: 2"     [ "$(rc_of scan --nope)" = 2 ]
check "log with a non-number: 2"   [ "$(rc_of log x)" = 2 ]
check "log with no events: 0"      [ "$(rc_of log)" = 0 ]
check "list with no scan: 0"       [ "$(rc_of list)" = 0 ]

echo "-- config is read, never run"
printf 'CPU_THRESHOLD=abc\n' > "$CONF/restraining-bolt.conf"
out=$("$RB" status 2>&1); rc=$?
check "a bad number: 1"            [ "$rc" = 1 ]
check "names the line"             grep -q 'restraining-bolt.conf:1: CPU_THRESHOLD must be a whole number' <<< "$out"
printf '# x\n\nCPU_TRESHOLD=10\n' > "$CONF/restraining-bolt.conf"
out=$("$RB" status 2>&1); rc=$?
check "a typo'd key: 1"            [ "$rc" = 1 ]
check "names it"                   grep -q ':3: unknown key CPU_TRESHOLD' <<< "$out"
printf 'AWAY_CMD=touch %s/ran\nNOTIFY=$(touch %s/ran2)\n' "$T" "$T" > "$CONF/restraining-bolt.conf"
"$RB" status >/dev/null 2>&1
check "a value is not run"         [ ! -e "$T/ran2" ]
printf 'CPU_THRESHOLD=30\nLONG_MINUTES=0\nHOT_TEMP=65\n' > "$CONF/restraining-bolt.conf"
out=$("$RB" status)
check "status shows the settings"  grep -q $'^threshold\t30% of one core$' <<< "$out"
check "status shows the rules"     grep -q $'^rules\tdead-socket 0m, helper 10m, away 15m, long off, hot 65°C for 5m$' <<< "$out"
rm -f "$CONF/restraining-bolt.conf"

echo "-- allow"
"$RB" allow add mangosd >/dev/null 2>&1
"$RB" allow add '*LM Studio*' >/dev/null 2>&1
out=$("$RB" allow add mangosd 2>&1)
check "a duplicate is not added"   grep -q 'already there' <<< "$out"
check "list"                       same "$("$RB" allow list)" $'mangosd\n*LM Studio*'
check "remove"                     [ "$(rc_of allow remove '*LM Studio*')" = 0 ]
check "removed"                    same "$("$RB" allow list)" "mangosd"
check "remove a missing one: 1"    [ "$(rc_of allow remove nosuch)" = 1 ]
check "add without a pattern: 2"   [ "$(rc_of allow add)" = 2 ]
check "logged"                     grep -q 'allowed mangosd' "$STATE/events.log"

echo "-- autokill"
check "an unknown reason: 2"       [ "$(rc_of autokill add slow kioworker)" = 2 ]
check "no pattern: 2"              [ "$(rc_of autokill add helper)" = 2 ]
"$RB" autokill add dead-socket kioworker >/dev/null 2>&1
"$RB" autokill add any '*kio_ftp.so*' >/dev/null 2>&1
check "list"                       same "$("$RB" autokill list)" $'dead-socket kioworker\nany *kio_ftp.so*'
"$RB" autokill remove any '*kio_ftp.so*' >/dev/null 2>&1
check "remove"                     same "$("$RB" autokill list)" "dead-socket kioworker"

echo "-- timer"
cat > "$T/bin/systemctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/systemctl.log"
EOF
chmod +x "$T/bin/systemctl"
check "a bad interval: 2"          [ "$(rc_of install-timer --every soon)" = 2 ]
check "install"                    [ "$(rc_of install-timer --every 2min)" = 0 ]
U="$HOME/.config/systemd/user"
check "runs this engine, quietly"  grep -qx "ExecStart=\"$(readlink -f "$RB")\" scan --quiet" "$U/restraining-bolt.service"
check "10 is success"              grep -qx 'SuccessExitStatus=10' "$U/restraining-bolt.service"
check "waiters survive the scan"   grep -qx 'KillMode=process' "$U/restraining-bolt.service"
check "every 2min"                 grep -qx 'OnUnitActiveSec=2min' "$U/restraining-bolt.timer"
check "enabled"                    grep -qx -- '--user enable --now restraining-bolt.timer' "$T/systemctl.log"
check "status sees it"             grep -q $'^timer\t.*(installed)$' <<< "$("$RB" status)"
check "remove"                     [ "$(rc_of remove-timer)" = 0 ]
check "files gone"                 [ ! -e "$U/restraining-bolt.timer" ] && [ ! -e "$U/restraining-bolt.service" ]
check "disabled"                   grep -qx -- '--user disable --now restraining-bolt.timer' "$T/systemctl.log"

echo "-- cron line"
check "default every 5 minutes"    grep -qx "\*/5 \* \* \* \* DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus \"$(readlink -f "$RB")\" scan --quiet" <<< "$("$RB" cron-line)"
check "out of range: 2"            [ "$(rc_of cron-line 90)" = 2 ]

finish
