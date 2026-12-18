#!/usr/bin/env bash
# The real thing, no fakes: a process that spins while it holds a socket the
# other end has closed (CLOSE-WAIT), the state a stuck KDE FTP worker was in.
# Real /proc, real ss, real clock. Skipped (exit 0, said) without python3 or ss.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset RB_PROC RB_SS RB_HZ
rm -f "$T/bin/ss"   # lib.sh's stub would answer instead of the real one

command -v python3 >/dev/null || { echo "   skip - no python3"; exit 0; }
command -v ss >/dev/null      || { echo "   skip - no ss";      exit 0; }

# A listener that accepts one connection and closes it at once, and a client
# that never closes its end and burns a core. Both under one parent, exec'd
# by name so the test can find the spinner.
cat > "$T/rogue.py" <<'PY'
import os, socket, sys, time
srv = socket.socket(); srv.bind(("127.0.0.1", 0)); srv.listen(1)
port = srv.getsockname()[1]
cli = socket.create_connection(("127.0.0.1", port))
conn, _ = srv.accept(); conn.close(); srv.close()
time.sleep(0.2)
print(os.getpid(), flush=True)
sys.stdout.close()
while True:
    pass
PY
python3 "$T/rogue.py" > "$T/rogue.pid" 2>/dev/null &
rogue=$!
for _ in $(seq 30); do [[ -s "$T/rogue.pid" ]] && break; sleep 0.1; done
trap 'kill "$rogue" 2>/dev/null; rm -rf "$T"' EXIT

check "ss sees our CLOSE-WAIT"     grep -q "pid=${rogue}," <<< "$(ss -tanpH state close-wait)"
printf 'SAMPLE_SECONDS=1\nLONG_MINUTES=0\n' > "$CONF/restraining-bolt.conf"
out=$("$RB" scan --no-notify 2>/dev/null); rc=$?
check "flagged on the first scan"  grep -q "^${rogue}"$'\t'".*"$'\t''dead-socket (127.0.0.1:' <<< "$out"
check "exit 10"                    [ "$rc" = 10 ]
check "list shows it"              grep -q "^${rogue}"$'\t' <<< "$("$RB" list 2>/dev/null)"
check "kill stops it"              "$RB" kill --grace 2 "$rogue"
sleep 0.2
check "gone"                       bash -c "! kill -0 $rogue 2>/dev/null || grep -q '^[0-9]* (.*) Z' /proc/$rogue/stat"

finish
