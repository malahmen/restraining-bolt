# Shared by the test files: a temporary HOME, a fake /proc and /sys tree, a
# fixed clock, and stubs for ss and notify-send on PATH. Sourced, not run.
# shellcheck shell=bash
# shellcheck disable=SC2034  # STATE, SCAN_RC, SCAN_ERR: read by the files that source this

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RB="${RESTRAINING_BOLT:-${TEST_DIR}/../restraining-bolt.sh}"
[[ -f "$RB" ]] || { echo "restraining-bolt.sh not found at $RB" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" TMPDIR="$T/tmp"; mkdir -p "$HOME" "$TMPDIR"
unset XDG_CONFIG_HOME XDG_STATE_HOME
CONF="$HOME/.config/restraining-bolt"; STATE="$HOME/.local/state/restraining-bolt"
mkdir -p "$CONF"

export RB_PROC="$T/proc" RB_HWMON="$T/hwmon" RB_HZ=100 RB_AWAY=0 RB_SS="$T/bin/ss"
mkdir -p "$RB_PROC" "$RB_HWMON" "$T/bin"
export PATH="$T/bin:$PATH"

# ss: prints $T/closewait, a line per CLOSE-WAIT socket in ss's -H layout.
: > "$T/closewait"
cat > "$T/bin/ss" <<EOF
#!/usr/bin/env bash
cat "$T/closewait"
EOF
# notify-send: records its arguments, presses no button.
cat > "$T/bin/notify-send" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/notified"
EOF
chmod +x "$T/bin/ss" "$T/bin/notify-send"

FAILS=0
check() { local d="$1"; shift; if "$@"; then echo "   ok   - $d"; else echo "   FAIL - $d"; FAILS=$((FAILS + 1)); fi; }
same()  { if [[ "$1" == "$2" ]]; then return 0; fi; diff <(printf '%s\n' "$2") <(printf '%s\n' "$1") | sed 's/^/        /'; return 1; }
finish() { echo; if (( FAILS )); then echo "${FAILS} check(s) failed"; exit 1; fi; echo "all checks passed"; }

# mkproc <pid> <comm> <ticks> <start> [cmdline] - a process in the fake /proc.
# The stat fields are the kernel's: utime is the 14th, starttime the 22nd.
mkproc() {
    mkdir -p "$RB_PROC/$1"
    printf '%s (%s) S 1 %s %s 0 -1 0 0 0 0 0 %s 0 0 0 20 0 1 0 %s 100000 100\n' \
        "$1" "$2" "$1" "$1" "$3" "$4" > "$RB_PROC/$1/stat"
    printf '%s\0' ${5:-$2} > "$RB_PROC/$1/cmdline"
}
ticks() { local s; read -r s < "$RB_PROC/$1/stat"; s="${s##*) }"; local -a f; read -ra f <<< "$s"; echo "${f[11]}"; }
start() { local s; read -r s < "$RB_PROC/$1/stat"; s="${s##*) }"; local -a f; read -ra f <<< "$s"; echo "${f[19]}"; }
comm()  { local s; read -r s < "$RB_PROC/$1/stat"; s="${s#*(}"; echo "${s%)*}"; }
# burn <pid> <percent> <seconds> - CPU time spent since the last scan.
burn() { mkproc "$1" "$(comm "$1")" $(( $(ticks "$1") + $2 * $3 )) "$(start "$1")" "$(tr '\0' ' ' < "$RB_PROC/$1/cmdline")"; }
closewait() { printf '0      0      192.168.3.46:40000     %s     users:(("%s",pid=%s,fd=9))\n' "$3" "$2" "$1" >> "$T/closewait"; }

T0=1800000000000
# scan_at <minutes after T0> [args] - sets SCAN_OUT, SCAN_ERR, SCAN_RC.
scan_at() {
    local m="$1"; shift
    SCAN_RC=0
    SCAN_OUT=$(RB_NOW_MS=$(( T0 + m * 60000 )) "$RB" scan "$@" 2>"$T/err") || SCAN_RC=$?
    SCAN_ERR=$(< "$T/err")
}
flagged_pids() { [[ -n "$SCAN_OUT" ]] && cut -f1 <<< "$SCAN_OUT" | sort -n | tr '\n' ' ' | sed 's/ $//'; }
reason_of() { awk -F'\t' -v p="$1" '$1 == p { print $4 }' <<< "$SCAN_OUT"; }
# The notification waiters run detached; give them a moment.
notified_count() {
    local want="$2" i
    for (( i = 0; i < 30; i++ )); do
        [[ "$(grep -c "($1)" "$T/notified" 2>/dev/null)" -ge "$want" ]] && break
        sleep 0.1
    done
    sleep 0.2
    grep -c "($1)" "$T/notified" 2>/dev/null || true
}
