#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# restraining-bolt.sh — find processes that keep a CPU busy for no reason
# ("rogue" processes) and let you decide what happens to them (gum-free,
# flag-driven CLI engine).
#
# Nothing measures "rogue" directly: a compiler or a model server at 100% is
# fine, a file-manager helper spinning on a dead FTP connection at 100% is
# not. So `scan` compares each of your processes' CPU time with the previous
# scan and flags a busy one (CPU_THRESHOLD % of one core or more, on average,
# since the last scan) only when one of these also holds:
#
#   dead-socket  it holds a TCP connection in CLOSE-WAIT: the other end hung
#                up and the process never closed its side. Busy plus that is
#                almost always a loop on a dead connection (the case this was
#                written for: a KDE kio_ftp worker at 100% for nine hours).
#   helper       its name matches HELPERS - background helpers that should be
#                idle (KIO workers, portals, indexers, plugin hosts) - and it
#                has been busy for HELPER_MINUTES.
#   away         you are away (logind idle hint or a locked screen) and it has
#                been busy for AWAY_MINUTES.
#   long         it has been busy for LONG_MINUTES, whatever it is.
#   hot          the CPU sensor reads HOT_TEMP or more and it has been busy for
#                HOT_MINUTES (off until HOT_TEMP is set).
#
# A flagged process is never killed by default. scan sends one desktop
# notification per episode with "Kill" and "Ignore" buttons ("Ignore" adds the
# name to the allowlist), prints a line on stdout, and exits 10. Only a
# process matching an autokill rule you added (a reason and a name pattern) is
# killed without asking. Processes on the allowlist are never flagged.
#
# Prompt-free: every command is driven by flags, so it runs from a systemd
# user timer (install-timer), cron (cron-line) or a TUI alike. The interactive
# experience lives in a separate front-end (scomp-link) that drives this
# engine - the astromech / holonet-sync pattern.
#
# Requirements: Linux (/proc), bash >= 4.3. Optional: ss (iproute2) for
# dead-socket, notify-send (libnotify >= 0.7.9) for notifications, loginctl
# or busctl for away, systemctl for install-timer, flock for the run lock.
#
# Config:  ~/.config/restraining-bolt/restraining-bolt.conf (key=value)
#          ~/.config/restraining-bolt/allow.list     (one pattern per line)
#          ~/.config/restraining-bolt/autokill.list  (<reason> <pattern>)
# State:   ~/.local/state/restraining-bolt/
# -----------------------------------------------------------------------------

# namerefs, associative arrays: bash 4.3. macOS's bash 3.2 would fail later,
# with far less obvious errors - and there is no /proc there anyway.
if [[ "${BASH_VERSINFO[0]:-0}" -lt 4 || ( "${BASH_VERSINFO[0]}" -eq 4 && "${BASH_VERSINFO[1]}" -lt 3 ) ]]; then
    echo "[error] bash 4.3+ required (you have ${BASH_VERSION})" >&2
    exit 1
fi

set -euo pipefail
shopt -s nullglob

SCRIPT_NAME="restraining-bolt"
VERSION="0.1.1"

# ---- gum-free status output (stderr; stdout stays clean for data) ------------
_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Unattended runs (a timer, cron) get a leading UTC timestamp, since a log has
# no other clock; a terminal already has one, and gets colour instead.
if [[ -t 2 ]]; then
    C_G=$'\033[0;32m'; C_Y=$'\033[0;33m'; C_R=$'\033[0;31m'; C_C=$'\033[0;36m'; C_N=$'\033[0m'
    _pfx() { printf ''; }
else
    C_G=""; C_Y=""; C_R=""; C_C=""; C_N=""
    _pfx() { printf '%s ' "$(_ts)"; }
fi

info()    { printf '%s%s[info]%s  %s\n' "$(_pfx)" "$C_C" "$C_N" "$*" >&2; }
success() { printf '%s%s[ok]%s    %s\n' "$(_pfx)" "$C_G" "$C_N" "$*" >&2; }
warn()    { printf '%s%s[warn]%s  %s\n' "$(_pfx)" "$C_Y" "$C_N" "$*" >&2; }
error()   { printf '%s%s[error]%s %s\n' "$(_pfx)" "$C_R" "$C_N" "$*" >&2; }
die()     { error "$*"; exit 1; }
usage_die() { error "$*"; echo "Run '${SCRIPT_NAME} --help' for usage." >&2; exit 2; }

# ---- paths -------------------------------------------------------------------
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/restraining-bolt"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/restraining-bolt"
CONF_FILE="${CONF_DIR}/restraining-bolt.conf"
ALLOW_FILE="${CONF_DIR}/allow.list"
AUTOKILL_FILE="${CONF_DIR}/autokill.list"
STATE_FILE="${STATE_DIR}/samples"
FLAGGED_FILE="${STATE_DIR}/flagged"
EVENTS_FILE="${STATE_DIR}/events.log"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

# The RB_* overrides exist for the test suite: a fake /proc and /sys tree, a
# stub ss, a fixed clock and a fixed away state. Nothing else should set them.
PROC="${RB_PROC:-/proc}"
HWMON="${RB_HWMON:-/sys/class/hwmon}"
SS="${RB_SS:-ss}"

REASONS="dead-socket helper away long hot"

# ---- config ------------------------------------------------------------------
CPU_THRESHOLD=50          # % of one core, averaged since the previous scan
DEADSOCK_MINUTES=0        # busy this long with a CLOSE-WAIT socket (0: first busy scan)
HELPER_MINUTES=10
AWAY_MINUTES=15
LONG_MINUTES=120          # 0 turns the rule off
HOT_TEMP=0                # °C; 0 turns the rule off
HOT_MINUTES=5
TEMP_SENSOR=auto          # <hwmon name>:<label>, e.g. k10temp:Tctl, or auto
HELPERS="kioworker kio_* kiod* kded* xdg-*-portal* baloo_file* plugin_host* tracker-miner* gvfsd*"
NOTIFY=1
MAX_GAP_MINUTES=30        # an older previous scan is not compared against
SAMPLE_SECONDS=3          # the fresh measurement when there is no usable previous scan
KILL_GRACE=5              # seconds between SIGTERM and SIGKILL
AWAY_CMD=""               # a command that exits 0 when you are away (replaces the default check)

NUMERIC_KEYS=" CPU_THRESHOLD DEADSOCK_MINUTES HELPER_MINUTES AWAY_MINUTES LONG_MINUTES HOT_TEMP HOT_MINUTES NOTIFY MAX_GAP_MINUTES SAMPLE_SECONDS KILL_GRACE "
TEXT_KEYS=" TEMP_SENSOR HELPERS AWAY_CMD "

# Read, never sourced: the file is data, and a typo should be named, not run.
load_config() {
    [[ -f "$CONF_FILE" ]] || return 0
    local line key val n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || die "${CONF_FILE}:${n}: expected key=value, got: ${line}"
        key="${line%%=*}"; key="${key%"${key##*[![:space:]]}"}"
        val="${line#*=}"; val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
        if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
        if [[ "$NUMERIC_KEYS" == *" $key "* ]]; then
            [[ "$val" =~ ^[0-9]+$ ]] || die "${CONF_FILE}:${n}: ${key} must be a whole number, got: ${val}"
        elif [[ "$TEXT_KEYS" != *" $key "* ]]; then
            die "${CONF_FILE}:${n}: unknown key ${key}"
        fi
        printf -v "$key" '%s' "$val"
    done < "$CONF_FILE"
    (( CPU_THRESHOLD > 0 )) || die "CPU_THRESHOLD must be above 0"
}

# read_list <file> <array name> - lines, blanks and # comments dropped.
read_list() {
    local -n _out="$2"; _out=()
    [[ -f "$1" ]] || return 0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        _out+=("$line")
    done < "$1"
}

# matches <comm> <cmdline> <pattern>... - a glob against the short name or the
# whole command line, so "kioworker" and "*kio_ftp.so*" both work.
matches() {
    local comm="$1" cmd="$2" p; shift 2
    for p in "$@"; do
        # shellcheck disable=SC2053  # the pattern is a glob on purpose
        [[ "$comm" == $p || "$cmd" == $p ]] && return 0
    done
    return 1
}

# ---- small helpers -----------------------------------------------------------
now_ms() {
    if [[ -n "${RB_NOW_MS:-}" ]]; then printf '%s' "$RB_NOW_MS"; return; fi
    if [[ -n "${EPOCHREALTIME:-}" ]]; then local s="${EPOCHREALTIME/[.,]/}"; printf '%s' "${s:0:13}"; return; fi
    date +%s%3N
}

fmt_dur() {   # milliseconds -> 45s, 12m, 3h05m
    local s=$(( $1 / 1000 ))
    if (( s < 60 )); then printf '%ds' "$s"
    elif (( s < 3600 )); then printf '%dm' $(( s / 60 ))
    else printf '%dh%02dm' $(( s / 3600 )) $(( s % 3600 / 60 )); fi
}

self_path() { readlink -f "${BASH_SOURCE[0]}"; }

log_event() {
    mkdir -p "$STATE_DIR"
    printf '%s %s\n' "$(_ts)" "$*" >> "$EVENTS_FILE"
    local n; n=$(wc -l < "$EVENTS_FILE")
    if (( n > 2000 )); then
        local tmp; tmp=$(mktemp "${STATE_DIR}/.events.XXXXXX")
        tail -n 1000 "$EVENTS_FILE" > "$tmp" && mv -f "$tmp" "$EVENTS_FILE"
    fi
}

take_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    exec 9> "${STATE_DIR}/lock"
    flock -n 9 || { info "another scan is running; leaving it to that one"; exit 0; }
}

# proc_stat <pid> -> sets PS_COMM PS_STATE PS_START PS_TICKS; 1 if unreadable.
proc_stat() {
    local line rest
    { read -r line < "${PROC}/$1/stat"; } 2>/dev/null || return 1
    [[ "$line" == *")"* ]] || return 1
    PS_COMM="${line#*\(}"; PS_COMM="${PS_COMM%\)*}"
    rest="${line##*\) }"
    local -a f; read -ra f <<< "$rest"
    (( ${#f[@]} > 19 )) || return 1
    PS_STATE="${f[0]}"; PS_TICKS=$(( f[11] + f[12] )); PS_START="${f[19]}"
}

proc_cmdline() {
    local c=""
    c=$(tr '\0' ' ' < "${PROC}/$1/cmdline" 2>/dev/null) || true
    c="${c% }"
    printf '%s' "${c:-[$2]}"
}

# Liveness from the real /proc: kill -0 also succeeds on a zombie.
alive() {
    kill -0 "$1" 2>/dev/null || return 1
    local line; { read -r line < "/proc/$1/stat"; } 2>/dev/null || return 1
    line="${line##*\) }"
    [[ "${line%% *}" != Z ]]
}

# ---- measurements ------------------------------------------------------------
declare -A CUR_ST=() CUR_TK=() CUR_COMM=()
CUR_MS=0

sample() {
    CUR_ST=(); CUR_TK=(); CUR_COMM=()
    local d pid
    for d in "$PROC"/[0-9]*; do
        pid="${d##*/}"
        [[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" ]] || continue
        [[ -O "$d" ]] || continue          # yours only; kernel threads are root's
        proc_stat "$pid" || continue
        [[ "$PS_STATE" == Z ]] && continue
        CUR_ST[$pid]="$PS_START"; CUR_TK[$pid]="$PS_TICKS"; CUR_COMM[$pid]="$PS_COMM"
    done
    CUR_MS=$(now_ms)
}

declare -A CW=()   # pid -> "N× peer" for CLOSE-WAIT sockets
close_wait() {
    CW=()
    command -v "$SS" >/dev/null 2>&1 || return 0
    local line rest peer p
    declare -A cw_n=() cw_first=()
    while IFS= read -r line; do
        read -r _ _ _ peer _ <<< "$line"
        rest="$line"
        while [[ "$rest" =~ pid=([0-9]+) ]]; do
            p="${BASH_REMATCH[1]}"
            cw_n[$p]=$(( ${cw_n[$p]:-0} + 1 )); cw_first[$p]="${cw_first[$p]:-$peer}"
            rest="${rest#*pid="$p"}"
        done
    done < <("$SS" -tanpH state close-wait 2>/dev/null || true)
    for p in "${!cw_n[@]}"; do
        if (( cw_n[$p] > 1 )); then CW[$p]="${cw_n[$p]}× ${cw_first[$p]}"; else CW[$p]="${cw_first[$p]}"; fi
    done
}

TEMP=""
read_temp() {
    TEMP=""
    local specs=() spec name label h l f v
    if [[ "$TEMP_SENSOR" == auto ]]; then specs=("k10temp:Tctl" "zenpower:Tctl" "coretemp:Package id 0")
    else specs=("$TEMP_SENSOR"); fi
    for spec in "${specs[@]}"; do
        name="${spec%%:*}"; label=""; [[ "$spec" == *:* ]] && label="${spec#*:}"
        for h in "$HWMON"/*; do
            [[ -r "$h/name" && "$(< "$h/name")" == "$name" ]] || continue
            f=""
            if [[ -n "$label" ]]; then
                for l in "$h"/temp*_label; do
                    [[ "$(< "$l")" == "$label" ]] && { f="${l%_label}_input"; break; }
                done
            else
                f="$h/temp1_input"
            fi
            if [[ -n "$f" && -r "$f" ]]; then
                v=$(< "$f"); [[ "$v" =~ ^-?[0-9]+$ ]] && { TEMP=$(( v / 1000 )); return 0; }
            fi
        done
    done
}

# Away: logind's idle hint for the user, or a locked screen.
is_away() {
    if [[ -n "${RB_AWAY:-}" ]]; then [[ "$RB_AWAY" == 1 ]]; return; fi
    if [[ -n "$AWAY_CMD" ]]; then bash -c "$AWAY_CMD" >/dev/null 2>&1; return; fi
    if command -v loginctl >/dev/null 2>&1 \
        && [[ "$(loginctl show-user "$(id -un)" -p IdleHint --value 2>/dev/null)" == yes ]]; then
        return 0
    fi
    if command -v busctl >/dev/null 2>&1 \
        && [[ "$(busctl --user call org.freedesktop.ScreenSaver /org/freedesktop/ScreenSaver \
                 org.freedesktop.ScreenSaver GetActive 2>/dev/null)" == "b true" ]]; then
        return 0
    fi
    return 1
}

# ---- notifications -----------------------------------------------------------
can_notify() { command -v notify-send >/dev/null 2>&1; }

# The waiter outlives the scan (the timer's unit uses KillMode=process): it
# blocks on the notification and runs the button's command, checking the start
# time so a recycled pid is never killed.
notify_flag() {   # pid start comm text
    local self; self=$(self_path)
    local title="Rogue process: $3 ($1)"
    # shellcheck disable=SC2016  # expanded by the waiter, not here
    local waiter='
        a=$(notify-send --app-name=restraining-bolt --icon=dialog-warning --urgency=critical \
            --action=kill=Kill --action=allow="Ignore $3" --wait "$4" "$5" 2>/dev/null) || exit 0
        case "$a" in
            kill)  exec "$0" kill --start "$2" "$1" ;;
            allow) exec "$0" allow add "$3" ;;
        esac'
    if command -v setsid >/dev/null 2>&1; then
        setsid -f bash -c "$waiter" "$self" "$1" "$2" "$3" "$title" "$4" </dev/null >/dev/null 2>&1 || true
    else
        bash -c "$waiter" "$self" "$1" "$2" "$3" "$title" "$4" </dev/null >/dev/null 2>&1 & disown
    fi
}

notify_plain() { can_notify && notify-send --app-name=restraining-bolt --icon=dialog-information "$1" "$2" >/dev/null 2>&1 || true; }

# ---- kill ----------------------------------------------------------------------
# kill_proc <pid> <expected start or ""> <grace> -> 0 gone, 1 failed
kill_proc() {
    local pid="$1" want="$2" grace="$3"
    [[ -d "${PROC}/${pid}" ]] || { error "no process ${pid}"; return 1; }
    [[ -O "${PROC}/${pid}" ]] || { error "process ${pid} is not yours"; return 1; }
    proc_stat "$pid" || { error "cannot read process ${pid}"; return 1; }
    if [[ -n "$want" && "$PS_START" != "$want" ]]; then
        error "pid ${pid} is now a different process (${PS_COMM}); not killed"; return 1
    fi
    local comm="$PS_COMM" i
    kill -TERM "$pid" 2>/dev/null || { alive "$pid" || { success "${comm} (${pid}) already gone"; return 0; }; error "could not signal ${pid}"; return 1; }
    for (( i = 0; i < grace * 10; i++ )); do
        alive "$pid" || { success "stopped ${comm} (${pid})"; log_event "killed ${pid} ${comm} TERM"; return 0; }
        sleep 0.1
    done
    alive "$pid" || { success "stopped ${comm} (${pid})"; log_event "killed ${pid} ${comm} TERM"; return 0; }
    warn "${comm} (${pid}) ignored SIGTERM for ${grace}s; sending SIGKILL"
    kill -KILL "$pid" 2>/dev/null || true
    for (( i = 0; i < 20; i++ )); do
        alive "$pid" || { success "killed ${comm} (${pid})"; log_event "killed ${pid} ${comm} KILL"; return 0; }
        sleep 0.1
    done
    error "${comm} (${pid}) is still running"; return 1
}

# ---- scan --------------------------------------------------------------------
cmd_scan() {
    local instant=0 dry=0 quiet=0 notify=""
    while (( $# )); do
        case "$1" in
            --instant) instant=1 ;;
            --dry-run) dry=1 ;;
            --quiet)   quiet=1 ;;
            --notify)  notify=1 ;;
            --no-notify) notify=0 ;;
            *) usage_die "scan: unknown option $1" ;;
        esac; shift
    done
    load_config
    [[ -n "$notify" ]] || { if (( instant || dry )); then notify=0; else notify="$NOTIFY"; fi; }
    local -a allow=() autokill=()
    read_list "$ALLOW_FILE" allow
    read_list "$AUTOKILL_FILE" autokill
    read -ra helpers <<< "$HELPERS"
    mkdir -p "$STATE_DIR"
    take_lock

    # The previous scan, when there is one recent enough to compare against.
    declare -A P_ST=() P_TK=() P_SINCE=() P_NOTE=() OLD_NOTE=()
    local prev_ms=0 k a b c d e
    if [[ -f "$STATE_FILE" ]]; then
        while read -r k a b c d e; do
            case "$k" in
                sampled) prev_ms="$a" ;;
                p) P_ST[$a]="$b"; P_TK[$a]="$c"; P_SINCE[$a]="$d"; P_NOTE[$a]="$e"; OLD_NOTE["$a:$b"]="$e" ;;
            esac
        done < "$STATE_FILE"
    fi
    local now; now=$(now_ms)
    if (( instant || prev_ms == 0 || now - prev_ms > MAX_GAP_MINUTES * 60000 || now < prev_ms )); then
        # No usable previous scan: measure now, over SAMPLE_SECONDS. Durations
        # start here, so only dead-socket can flag on this pass. A notification
        # already sent for the same process is remembered across the gap.
        (( instant )) || { (( prev_ms == 0 )) || info "previous scan too old; measuring over ${SAMPLE_SECONDS}s"; }
        sample
        P_ST=(); P_TK=(); P_SINCE=(); P_NOTE=()
        local p
        for p in "${!CUR_ST[@]}"; do
            P_ST[$p]="${CUR_ST[$p]}"; P_TK[$p]="${CUR_TK[$p]}"; P_SINCE[$p]=0
            P_NOTE[$p]="${OLD_NOTE["$p:${CUR_ST[$p]}"]:-0}"
        done
        prev_ms="$CUR_MS"
        sleep "$SAMPLE_SECONDS"
    fi
    sample
    local dms=$(( CUR_MS - prev_ms ))

    close_wait
    read_temp
    local away=0; is_away && away=1

    local hz="${RB_HZ:-$(getconf CLK_TCK 2>/dev/null || echo 100)}"
    local pid st cpu since note busy_ms cmd reason_text key
    local -a reasons keys state_lines=() flagged_lines=() out_lines=()
    local n_busy=0 n_flag=0 n_kill=0
    ge() { (( instant )) || (( busy_ms >= $1 * 60000 )); }

    for pid in "${!CUR_ST[@]}"; do
        st="${CUR_ST[$pid]}"; cpu=0; since=0; note=0
        if [[ "${P_ST[$pid]:-}" == "$st" ]]; then
            note="${P_NOTE[$pid]:-0}"
            # No time between the samples, no measurement: change nothing.
            if (( dms > 0 )); then
                cpu=$(( (CUR_TK[$pid] - P_TK[$pid]) * 100000 / (hz * dms) ))
                if (( cpu >= CPU_THRESHOLD )); then
                    since="${P_SINCE[$pid]:-0}"; (( since > 0 )) || since="$prev_ms"
                else
                    note=0
                fi
            fi
        fi
        if (( since > 0 )); then
            n_busy=$((n_busy + 1))
            busy_ms=$(( CUR_MS - since ))
            cmd=$(proc_cmdline "$pid" "${CUR_COMM[$pid]}")
            if ! matches "${CUR_COMM[$pid]}" "$cmd" "${allow[@]}"; then
                reasons=(); keys=()
                if [[ -n "${CW[$pid]:-}" ]] && ge "$DEADSOCK_MINUTES"; then reasons+=("dead-socket (${CW[$pid]})"); keys+=(dead-socket); fi
                if matches "${CUR_COMM[$pid]}" "$cmd" "${helpers[@]}" && ge "$HELPER_MINUTES"; then reasons+=(helper); keys+=(helper); fi
                if (( away )) && ge "$AWAY_MINUTES"; then reasons+=(away); keys+=(away); fi
                if (( LONG_MINUTES > 0 && ! instant )) && ge "$LONG_MINUTES"; then reasons+=(long); keys+=(long); fi
                if (( HOT_TEMP > 0 )) && [[ -n "$TEMP" ]] && (( TEMP >= HOT_TEMP )) && ge "$HOT_MINUTES"; then reasons+=("hot (${TEMP}°C)"); keys+=(hot); fi
                # An instant scan cannot know for how long: it lists every busy process.
                if (( instant && ${#reasons[@]} == 0 )); then reasons+=(busy); keys+=(busy); fi
                if (( ${#reasons[@]} )); then
                    reason_text=$(IFS=,; printf '%s' "${reasons[*]}"); reason_text="${reason_text//,/, }"
                    local dur; if (( instant )); then dur="-"; else dur=$(fmt_dur "$busy_ms"); fi
                    # An autokill rule matches a reason this process was flagged for.
                    local killer=""
                    if (( ! instant && ! dry )); then
                        local rule rr rp
                        for rule in "${autokill[@]}"; do
                            rr="${rule%%[[:space:]]*}"; rp="${rule#"$rr"}"; rp="${rp#"${rp%%[![:space:]]*}"}"
                            for key in "${keys[@]}"; do
                                if [[ "$rr" == "$key" || "$rr" == any ]] && matches "${CUR_COMM[$pid]}" "$cmd" "$rp"; then killer="$rule"; break 2; fi
                            done
                        done
                    fi
                    if [[ -n "$killer" ]]; then
                        warn "autokill (${killer}): ${CUR_COMM[$pid]} (${pid}) ${cpu}% for ${dur}: ${reason_text}"
                        if kill_proc "$pid" "$st" "$KILL_GRACE"; then
                            n_kill=$((n_kill + 1))
                            log_event "autokilled ${pid} ${CUR_COMM[$pid]} cpu=${cpu}% busy=${dur} rule=\"${killer}\" ${reason_text}"
                            (( notify )) && notify_plain "Killed rogue process: ${CUR_COMM[$pid]} (${pid})" "${cpu}% CPU for ${dur}: ${reason_text}"
                            continue
                        fi
                    fi
                    n_flag=$((n_flag + 1))
                    out_lines+=("$(printf '%s\t%s%%\t%s\t%s\t%s\t%s' "$pid" "$cpu" "$dur" "$reason_text" "${CUR_COMM[$pid]}" "${cmd:0:300}")")
                    flagged_lines+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$pid" "$st" "$cpu" "$dur" "$reason_text" "${CUR_COMM[$pid]}" "${cmd:0:300}")")
                    if (( note == 0 )); then
                        warn "flagged ${CUR_COMM[$pid]} (${pid}): ${cpu}% for ${dur}: ${reason_text}"
                        if (( ! dry && ! instant )); then
                            log_event "flagged ${pid} ${CUR_COMM[$pid]} cpu=${cpu}% busy=${dur} ${reason_text}"
                            note=1
                        fi
                        (( notify )) && can_notify && notify_flag "$pid" "$st" "${CUR_COMM[$pid]}" "${cpu}% CPU for ${dur}: ${reason_text}"$'\n'"${cmd:0:200}"
                    fi
                fi
            fi
        fi
        state_lines+=("p ${pid} ${st} ${CUR_TK[$pid]} ${since} ${note}")
    done

    if (( ! instant && ! dry )); then
        local tmp; tmp=$(mktemp "${STATE_DIR}/.samples.XXXXXX")
        { printf 'sampled %s\n' "$CUR_MS"; printf '%s\n' "${state_lines[@]}"; } > "$tmp"
        mv -f "$tmp" "$STATE_FILE"
        tmp=$(mktemp "${STATE_DIR}/.flagged.XXXXXX")
        { printf 'scanned %s\n' "$CUR_MS"; if (( ${#flagged_lines[@]} )); then printf '%s\n' "${flagged_lines[@]}"; fi; } > "$tmp"
        mv -f "$tmp" "$FLAGGED_FILE"
    fi

    if (( ! quiet && ${#out_lines[@]} )); then printf '%s\n' "${out_lines[@]}" | sort -t$'\t' -k2,2nr; fi
    if [[ -t 2 ]] || (( n_flag || n_kill )); then
        info "${#CUR_ST[@]} processes, ${n_busy} busy, ${n_flag} flagged, ${n_kill} killed${TEMP:+, ${TEMP}°C}$( (( away )) && printf ', away')"
    fi
    (( n_flag == 0 )) || exit 10
}

# ---- list / log / status -------------------------------------------------------
cmd_list() {
    (( $# == 0 )) || usage_die "list takes no arguments"
    [[ -f "$FLAGGED_FILE" ]] || { info "no scan yet"; return 0; }
    local first pid st cpu dur reasons comm cmd n=0
    read -r _ first < "$FLAGGED_FILE" || true
    while IFS=$'\t' read -r pid st cpu dur reasons comm cmd; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        proc_stat "$pid" 2>/dev/null && [[ "$PS_START" == "$st" ]] || continue
        # The same row as scan prints (the file keeps the bare number).
        printf '%s\t%s%%\t%s\t%s\t%s\t%s\n' "$pid" "${cpu%\%}" "$dur" "$reasons" "$comm" "$cmd"; n=$((n + 1))
    done < "$FLAGGED_FILE"
    [[ -t 2 ]] && info "${n} flagged, from the scan $(fmt_dur $(( $(now_ms) - ${first:-0} ))) ago"
    return 0
}

cmd_log() {
    local n="${1:-20}"
    [[ "$n" =~ ^[0-9]+$ ]] || usage_die "log: expected a number of lines, got $n"
    [[ -f "$EVENTS_FILE" ]] || { info "no events yet"; return 0; }
    tail -n "$n" "$EVENTS_FILE"
}

cmd_status() {
    load_config
    read_temp
    local away=no; is_away && away=yes
    local timer="not installed"
    if [[ -f "${UNIT_DIR}/restraining-bolt.timer" ]]; then
        timer="installed"
        command -v systemctl >/dev/null 2>&1 && timer="$(systemctl --user is-active restraining-bolt.timer 2>/dev/null || true) (installed)"
    fi
    local last="never" flagged=0 s
    if [[ -f "$FLAGGED_FILE" ]]; then
        read -r _ s < "$FLAGGED_FILE" || true
        [[ "${s:-}" =~ ^[0-9]+$ ]] && last="$(fmt_dur $(( $(now_ms) - s ))) ago"
        flagged=$(grep -c $'^[0-9]\+\t' "$FLAGGED_FILE" || true)
    fi
    local -a allow=() autokill=()
    read_list "$ALLOW_FILE" allow; read_list "$AUTOKILL_FILE" autokill
    printf 'version\t%s\n' "$VERSION"
    printf 'config\t%s%s\n' "$CONF_FILE" "$([[ -f "$CONF_FILE" ]] || printf ' (defaults)')"
    printf 'threshold\t%s%% of one core\n' "$CPU_THRESHOLD"
    printf 'rules\tdead-socket %sm, helper %sm, away %sm, long %s, hot %s\n' "$DEADSOCK_MINUTES" "$HELPER_MINUTES" "$AWAY_MINUTES" \
        "$( (( LONG_MINUTES > 0 )) && printf '%sm' "$LONG_MINUTES" || printf off)" \
        "$( (( HOT_TEMP > 0 )) && printf '%s°C for %sm' "$HOT_TEMP" "$HOT_MINUTES" || printf off)"
    if [[ -n "$TEMP" ]]; then printf 'temperature\t%s°C (%s)\n' "$TEMP" "$TEMP_SENSOR"
    else printf 'temperature\tno sensor (%s)\n' "$TEMP_SENSOR"; fi
    printf 'away\t%s\n' "$away"
    printf 'notify\t%s\n' "$( (( NOTIFY )) && { can_notify && printf on || printf 'on (notify-send missing)'; } || printf off)"
    printf 'allowlist\t%s\n' "${#allow[@]}"
    printf 'autokill rules\t%s\n' "${#autokill[@]}"
    printf 'timer\t%s\n' "$timer"
    printf 'last scan\t%s\n' "$last"
    printf 'flagged\t%s\n' "$flagged"
}

# ---- kill / allow / autokill ---------------------------------------------------
cmd_kill() {
    local start="" pid=""
    load_config
    local grace="$KILL_GRACE"
    while (( $# )); do
        case "$1" in
            --start) [[ -n "${2:-}" ]] || usage_die "--start needs a value"; start="$2"; shift ;;
            --grace) [[ "${2:-}" =~ ^[0-9]+$ ]] || usage_die "--grace needs a number of seconds"; grace="$2"; shift ;;
            -*) usage_die "kill: unknown option $1" ;;
            *) [[ -z "$pid" ]] || usage_die "kill takes one pid"; pid="$1" ;;
        esac; shift
    done
    [[ "$pid" =~ ^[0-9]+$ ]] || usage_die "kill: expected a pid"
    kill_proc "$pid" "$start" "$grace"
}

list_edit() {   # <file> <add|remove|list> <line>
    local file="$1" op="$2" line="${3:-}"
    local -a items=(); read_list "$file" items
    case "$op" in
        list) (( ${#items[@]} == 0 )) || printf '%s\n' "${items[@]}" ;;
        add)
            local i; for i in "${items[@]}"; do [[ "$i" == "$line" ]] && { info "already there: ${line}"; return 0; }; done
            mkdir -p "$(dirname "$file")"
            printf '%s\n' "$line" >> "$file"
            success "added: ${line}" ;;
        remove)
            local found=0 tmp; tmp=$(mktemp "$(dirname "$file")/.list.XXXXXX")
            local raw t
            while IFS= read -r raw || [[ -n "$raw" ]]; do
                t="${raw#"${raw%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
                if [[ "$t" == "$line" ]]; then found=1; continue; fi
                printf '%s\n' "$raw"
            done < "$file" > "$tmp"
            if (( found )); then mv -f "$tmp" "$file"; success "removed: ${line}"
            else rm -f "$tmp"; error "not in the list: ${line}"; return 1; fi ;;
    esac
}

cmd_allow() {
    local op="${1:-list}"; shift || true
    case "$op" in
        list) list_edit "$ALLOW_FILE" list ;;
        add|remove)
            (( $# >= 1 )) || usage_die "allow ${op}: expected a pattern"
            local pat="$*"
            [[ -n "${pat// /}" ]] || usage_die "allow ${op}: empty pattern"
            list_edit "$ALLOW_FILE" "$op" "$pat"
            [[ "$op" == add ]] && log_event "allowed ${pat}"
            return 0 ;;
        *) usage_die "allow: expected list, add or remove" ;;
    esac
}

cmd_autokill() {
    local op="${1:-list}"; shift || true
    case "$op" in
        list) list_edit "$AUTOKILL_FILE" list ;;
        add|remove)
            (( $# >= 2 )) || usage_die "autokill ${op}: expected <reason> <pattern>"
            local reason="$1"; shift
            [[ " $REASONS any " == *" $reason "* ]] || usage_die "autokill: reason must be one of: ${REASONS} any"
            list_edit "$AUTOKILL_FILE" "$op" "${reason} $*" ;;
        *) usage_die "autokill: expected list, add or remove" ;;
    esac
}

# ---- timer / cron ---------------------------------------------------------------
cmd_install_timer() {
    local every="5min"
    while (( $# )); do
        case "$1" in
            --every) [[ "${2:-}" =~ ^[0-9]+(s|min|h)$ ]] || usage_die "--every takes e.g. 90s, 5min or 1h"; every="$2"; shift ;;
            *) usage_die "install-timer: unknown option $1" ;;
        esac; shift
    done
    command -v systemctl >/dev/null 2>&1 || die "systemctl not found; use '${SCRIPT_NAME} cron-line' instead"
    local self; self=$(self_path)
    mkdir -p "$UNIT_DIR"
    cat > "${UNIT_DIR}/restraining-bolt.service" <<EOF
[Unit]
Description=restraining-bolt: flag processes that keep a CPU busy for no reason

[Service]
Type=oneshot
ExecStart="${self}" scan --quiet
# 10 means "something is flagged", which is the job working, not failing.
SuccessExitStatus=10
# The notification waiters outlive the scan; they hold the Kill button.
KillMode=process
Nice=10
EOF
    cat > "${UNIT_DIR}/restraining-bolt.timer" <<EOF
[Unit]
Description=Run restraining-bolt every ${every}

[Timer]
OnBootSec=${every}
OnUnitActiveSec=${every}
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now restraining-bolt.timer
    success "timer installed: every ${every} (${UNIT_DIR}/restraining-bolt.timer)"
}

cmd_remove_timer() {
    local had=0
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now restraining-bolt.timer >/dev/null 2>&1 || true
    fi
    for f in "${UNIT_DIR}/restraining-bolt.timer" "${UNIT_DIR}/restraining-bolt.service"; do
        [[ -f "$f" ]] && { rm -f "$f"; had=1; }
    done
    command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload || true
    if (( had )); then success "timer removed"; else info "no timer was installed"; fi
}

# cron has no session bus; without one, notify-send cannot reach the desktop.
cmd_cron_line() {
    local every="${1:-5}"
    if [[ ! "$every" =~ ^[0-9]+$ ]] || (( every < 1 || every > 59 )); then usage_die "cron-line: minutes between 1 and 59"; fi
    printf '*/%s * * * * DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/%s/bus "%s" scan --quiet\n' "$every" "$(id -u)" "$(self_path)"
}

# ---- help / dispatch -------------------------------------------------------------
usage() {
    cat <<EOF
${SCRIPT_NAME} ${VERSION} - flag processes that keep a CPU busy for no reason

Usage: ${SCRIPT_NAME} <command> [options]

Commands:
  scan [--instant] [--dry-run] [--quiet] [--notify|--no-notify]
        Measure every process of yours against the previous scan and flag the
        rogue ones (one line each on stdout: pid, cpu, busy for, reasons,
        name, command line). Exits 10 when something is flagged.
          --instant   measure now over SAMPLE_SECONDS and list every busy
                      process (durations unknown: "long" is skipped, the
                      other rules apply at once, the rest show as "busy");
                      state untouched, no autokill, no notification unless
                      --notify
          --dry-run   no state written, no autokill, no notification
          --quiet     nothing on stdout (cron)
  list                What the last scan flagged that is still running.
  kill <pid> [--start <ticks>] [--grace <s>]
                      SIGTERM, then SIGKILL after the grace period. --start
                      refuses a pid that now belongs to another process.
  allow list | add <pattern> | remove <pattern>
                      Never flag a match (glob on the name or command line).
  autokill list | add <reason> <pattern> | remove <reason> <pattern>
                      Kill without asking when flagged for <reason>
                      (${REASONS// /, } or any) and matching <pattern>.
  log [n]             The last n events (default 20).
  status              Settings, sensor, away state, timer, last scan.
  install-timer [--every 5min]
                      A systemd user timer running 'scan --quiet'.
  remove-timer        Remove it.
  cron-line [minutes] A crontab line instead of the timer (default 5).
  --help, --version

Reasons a busy process (CPU_THRESHOLD % of one core or more) is flagged:
  dead-socket  holds a TCP socket in CLOSE-WAIT
  helper       matches HELPERS and busy for HELPER_MINUTES
  away         you are idle or locked and it is busy for AWAY_MINUTES
  long         busy for LONG_MINUTES
  hot          sensor at HOT_TEMP or more and busy for HOT_MINUTES

Config: ${CONF_FILE}
Lists:  ${ALLOW_FILE}, ${AUTOKILL_FILE}
State:  ${STATE_DIR}
EOF
}

main() {
    local cmd="${1:-}"; shift || true
    case "$cmd" in
        scan)          cmd_scan "$@" ;;
        list)          cmd_list "$@" ;;
        kill)          cmd_kill "$@" ;;
        allow)         cmd_allow "$@" ;;
        autokill)      cmd_autokill "$@" ;;
        log)           cmd_log "$@" ;;
        status)        cmd_status "$@" ;;
        install-timer) cmd_install_timer "$@" ;;
        remove-timer)  cmd_remove_timer "$@" ;;
        cron-line)     cmd_cron_line "$@" ;;
        -h|--help|help) usage ;;
        -V|--version)  printf '%s %s\n' "$SCRIPT_NAME" "$VERSION" ;;
        "")            usage >&2; exit 2 ;;
        *)             usage_die "unknown command: ${cmd}" ;;
    esac
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
