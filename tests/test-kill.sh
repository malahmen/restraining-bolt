#!/usr/bin/env bash
# kill against real processes: the start-time check that keeps a recycled pid
# safe, SIGKILL after the grace period, and what it refuses.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset RB_PROC

# Started in a subshell that exits at once, so init reaps them, not us: a
# zombie child would still answer kill -0.
spawn() { bash -c "$1" >/dev/null 2>&1 & echo $!; }
start_of() { local s; read -r s < "/proc/$1/stat"; s="${s##*) }"; local -a f; read -ra f <<< "$s"; echo "${f[19]}"; }

p=$(spawn 'exec sleep 300'); sleep 0.2
st=$(start_of "$p")
out=$("$RB" kill --start $((st + 1)) "$p" 2>&1); rc=$?
check "a different start time is refused" [ "$rc" = 1 ]
check "and said"                   grep -q "is now a different process" <<< "$out"
check "still running"              kill -0 "$p"
out=$("$RB" kill --start "$st" "$p" 2>&1); rc=$?
check "the right one is stopped"   [ "$rc" = 0 ]
check "gone"                       bash -c "! kill -0 $p 2>/dev/null"
check "logged"                     grep -q "killed $p sleep TERM" "$STATE/events.log"

p=$(spawn 'trap "" TERM; while :; do sleep 0.1; done'); sleep 0.2
out=$("$RB" kill --grace 1 "$p" 2>&1); rc=$?
check "SIGTERM ignored: SIGKILL"   [ "$rc" = 0 ]
check "said so"                    grep -q "ignored SIGTERM for 1s; sending SIGKILL" <<< "$out"
check "gone"                       bash -c "! kill -0 $p 2>/dev/null"

# As root every process is yours, and this would signal init: never.
if [[ "$(id -u)" -ne 0 ]]; then
    out=$("$RB" kill 1 2>&1); rc=$?
    check "not yours: refused"     [ "$rc" = 1 ]
    check "said"                   grep -q "not yours" <<< "$out"
else
    echo "   skip - running as root: pid 1 is ours"
fi
out=$("$RB" kill 999999999 2>&1); rc=$?
check "no such process"            [ "$rc" = 1 ]
"$RB" kill abc >/dev/null 2>&1; rc=$?
check "not a pid: usage"           [ "$rc" = 2 ]
"$RB" kill >/dev/null 2>&1; rc=$?
check "no pid: usage"              [ "$rc" = 2 ]

finish
