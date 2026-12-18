# restraining-bolt

Finds processes that keep a CPU busy for no reason ("rogue" processes) and lets you decide what happens to them. It's a gum-free bash CLI made for a systemd user timer or cron. Its interactive front-end is in [scomp-link](https://github.com/malahmen/scomp-link).

It was written after a KDE `kio_ftp` worker spun at 100% for nine hours on a connection the FTP server had already closed. A Flatpak app held a file through the FTP mount, so the worker kept coming back after being killed. The machine was supposed to be idle and ran at 70 °C.

## How it decides

Nothing measures "rogue" directly. A compiler or a model server at 100% is fine; a file-manager helper at 100% is not. On each `scan`, the engine compares every process of yours with the previous scan. A process counts as **busy** at `CPU_THRESHOLD`% of one core or more (default 50), averaged since the last scan. A busy process is **flagged** only when one of these also holds:

| Reason | When | Default |
| --- | --- | --- |
| `dead-socket` | It holds a TCP socket in CLOSE-WAIT: the other end hung up and the process never closed its side. Busy plus that is almost always a loop on a dead connection. | at once |
| `helper` | Its name or command line matches `HELPERS`: background helpers that should be idle (KIO workers, portals, indexers, editor plugin hosts). | 10 min |
| `away` | You're away (logind's idle hint, or a locked screen). | 15 min |
| `long` | It has been busy this long, whatever it is. | 120 min |
| `hot` | The CPU sensor reads `HOT_TEMP` or more. | off |

Processes matching the **allowlist** are never flagged. Put things there that are meant to be busy: a game server, LM Studio, a build.

## What happens to a flagged process

- **By default it is never killed.** You get one desktop notification per episode with **Kill** and **Ignore** buttons. **Ignore** adds the process name to the allowlist. **Kill** sends SIGTERM, then SIGKILL after `KILL_GRACE` seconds, and first checks the process's start time, so a pid the system has since reused for another process is never killed.
- Each flagged process gets a line on stdout, an entry in the event log, and exit code **10**.
- **Autokill rules** let you kill without asking. A rule pairs a reason with a pattern, for example `dead-socket *kio_ftp.so*`. Only a process flagged for that reason *and* matching that pattern is killed. You get a plain notice afterwards.

## Install

```bash
git clone gitea:malahmen/restraining-bolt    # or the GitHub mirror
cd restraining-bolt
./restraining-bolt.sh status
./restraining-bolt.sh install-timer          # every 5 minutes, as a systemd user timer
```

If you use cron instead of the timer, add the line that `./restraining-bolt.sh cron-line` prints. That line sets `DBUS_SESSION_BUS_ADDRESS`, because cron has no session bus and notifications would not reach the desktop without it.

## Commands

```text
scan [--instant] [--dry-run] [--quiet] [--notify|--no-notify]
list                          what the last scan flagged that is still running
kill <pid> [--start <ticks>] [--grace <s>]
allow list | add <pattern> | remove <pattern>
autokill list | add <reason> <pattern> | remove <reason> <pattern>
log [n]                       the last n events
status                        settings, sensor, away state, timer, last scan
install-timer [--every 5min] | remove-timer | cron-line [minutes]
```

`scan --instant` measures for `SAMPLE_SECONDS` and lists every busy process at that moment. It can't know how long anything has been busy, so `long` is skipped and the other rules apply at once. It keeps no state, never autokills, and sends no notification unless you pass `--notify`. It's meant for "what is hot right now?", which is what the scomp-link front-end's "scan now" runs.

Patterns are shell globs, matched against the short process name (`kioworker`) or the whole command line (`*kio_ftp.so*`).

stdout rows are tab-separated: pid, CPU %, busy for, reasons, name, command line. Status messages go to stderr.

Exit codes:

| Code | Meaning |
| --- | --- |
| 0 | nothing flagged |
| 10 | something flagged |
| 1 | error |
| 2 | usage error |

The timer's unit treats 10 as success.

## Config

`~/.config/restraining-bolt/restraining-bolt.conf` holds one `key=value` per line. The file is read, never run, and an unknown key is an error, so a typo shows up instead of being silently ignored.

```ini
CPU_THRESHOLD=50        # % of one core
DEADSOCK_MINUTES=0
HELPER_MINUTES=10
AWAY_MINUTES=15
LONG_MINUTES=120        # 0: off
HOT_TEMP=0              # °C; 0: off
HOT_MINUTES=5
TEMP_SENSOR=auto        # <hwmon name>:<label>, e.g. k10temp:Tctl
HELPERS="kioworker kio_* kiod* kded* xdg-*-portal* baloo_file* plugin_host* tracker-miner* gvfsd*"
NOTIFY=1
MAX_GAP_MINUTES=30      # an older previous scan is not compared against
SAMPLE_SECONDS=3        # the fresh measurement when there is none to compare with
KILL_GRACE=5
AWAY_CMD=""             # a command that exits 0 when you are away
```

The lists live next to the config: `allow.list` (one pattern per line) and `autokill.list` (`<reason> <pattern>` per line). The `allow` and `autokill` commands edit them. State and the event log are in `~/.local/state/restraining-bolt/`.

## Limits

- It finds what fits the rules. Some things get past it:
  - a process that leaks memory without using CPU;
  - one that loops just under the threshold;
  - one that is busy but has no reason attached.

  `long` and `hot` are the backstops.
- It only sees your own processes, and only on Linux (`/proc`).
- `dead-socket` needs `ss` (iproute2) and only sees TCP.
- After a gap longer than `MAX_GAP_MINUTES` (a suspend, a stopped timer), it measures afresh and the busy durations start over.

## Requirements

- **Required:** Linux and bash 4.3 or newer.
- **Optional:**
  - `ss`, for `dead-socket`;
  - `notify-send` from libnotify 0.7.9 or newer, for the buttons;
  - `loginctl` or `busctl`, for `away`;
  - `systemctl`, for the timer;
  - `flock`, for the run lock.

## Tests

```bash
tests/run-all.sh
```

The tests need no network, no root and no desktop. Most of them run against a fake `/proc` and `/sys` tree with a fixed clock and stubbed `ss` and `notify-send`. `test-kill.sh` uses throwaway `sleep` processes. `test-live.sh` builds a real CLOSE-WAIT socket held by a spinning process and checks that a real scan flags it.

## License

MIT
