#!/bin/sh
# Laptop test of the Neptune 4 Max's service supervisor
# (buildroot/package/neptune4max-system/rootfs/usr/lib/neptune/
# printer-common.sh, supervise and supervise_log_watch): a service that
# keeps running and writing has its output file kept small (copied to .1
# and emptied in place, the service writing on at the new end, no
# restart); one that exits is started again and the exit written down;
# SIGTERM stops the service and leaves no helper behind. Sizes and the
# check interval are made small (SUPERVISE_LOG_MAX, SUPERVISE_LOG_CHECK);
# printer_data is a temp folder.
# TEST_SH=PROGRAM: the shell that runs it (default: BusyBox sh, as on the
# printer, else sh).
# usage: sh tools/test_neptune_supervise.sh
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
COMMON=${TEST_COMMON:-$HERE/buildroot/package/neptune4max-system/rootfs/usr/lib/neptune/printer-common.sh}
T=$(mktemp -d)
SUP=
MARK=KILN_SUPERVISE_TEST=$$
# pids of the processes that carry this test's marker in their environment
marked() {
	for e in /proc/[0-9]*/environ; do
		{ tr '\0' '\n' < "$e" | grep -qx "$MARK"; } 2>/dev/null &&
			{ p=${e#/proc/}; echo "${p%/environ}"; }
	done
	return 0
}
cleanup() {
	[ -n "$SUP" ] && kill "$SUP" 2>/dev/null
	for p in $(marked); do kill "$p" 2>/dev/null; done
	rm -rf "$T"
}
trap cleanup EXIT
fails=0
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
size() { wc -c < "$1" | tr -d ' '; }

# The shell, as one program
if [ -n "${TEST_SH:-}" ]; then
	printf '#!/bin/sh\nexec %s "$@"\n' "$TEST_SH" > "$T/sh"
elif command -v busybox > /dev/null; then
	printf '#!/bin/sh\nexec busybox sh "$@"\n' > "$T/sh"
else
	printf '#!/bin/sh\nexec sh "$@"\n' > "$T/sh"
fi
chmod +x "$T/sh"

mkdir -p "$T/pd/logs"
# The supervisor as an init script runs it: "supervise NAME STOPSIG PIDFILE
# command...", here with printer-common.sh's settings made small
cat > "$T/run.sh" <<EOF
. "$COMMON"
PD=$T/pd
SUPERVISE_LOG_MAX=2000
SUPERVISE_LOG_CHECK=1
logger() { :; }
supervise "\$@"
EOF
# About 1 KB/s, never ending
cat > "$T/writer" <<'EOF'
i=0
while :; do
	echo "line $i ........................................"
	i=$((i + 1))
	sleep 0.05
done
EOF

# 1. A service that keeps writing and never ends
env "$MARK" "$T/sh" "$T/run.sh" writer TERM "$T/writer.pid" sh "$T/writer" &
SUP=$!
i=0
while [ ! -s "$T/writer.pid" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
p1=$(cat "$T/writer.pid" 2>/dev/null)
sleep 7
LOG=$T/pd/logs/writer-stdout.log
p2=$(cat "$T/writer.pid" 2>/dev/null)
if [ -n "$p1" ] && [ "$p1" = "$p2" ] && kill -0 "$p1" 2>/dev/null; then
	ok "a running service is not restarted to rotate its output"
else
	fail "the writer was restarted or is gone ($p1, $p2)"
fi
# at most SUPERVISE_LOG_MAX plus a check's worth (1 s, about 1 KB), and
# slack for a slow machine
if [ "$(size "$LOG")" -le 5000 ]; then
	ok "its output file stays small ($(size "$LOG") bytes after about 7 KB)"
else
	fail "output file $(size "$LOG") bytes"
fi
if [ -f "$LOG.1" ] && [ "$(size "$LOG.1")" -gt 2000 ]; then
	ok "the old part is in .1 ($(size "$LOG.1") bytes)"
else
	fail "no .1 over SUPERVISE_LOG_MAX"
fi
# a copy, as the service writes on
cp "$LOG" "$T/snap"
if [ "$(tr -d '\000' < "$T/snap" | wc -c | tr -d ' ')" = "$(size "$T/snap")" ] &&
	grep -q '^line [0-9]' "$T/snap"; then
	ok "the service writes on at the start of the emptied file (no hole)"
else
	fail "NUL bytes or no lines in the emptied file"
fi
first=$(grep -m1 '^line ' "$T/snap" | cut -d' ' -f2)
last=$(grep '^line ' "$T/snap" | tail -n 1 | cut -d' ' -f2)
if [ "${first:-0}" -gt 0 ] && [ "${last:-0}" -gt "$first" ]; then
	ok "the file goes on with later lines ($first to $last)"
else
	fail "lines $first to $last"
fi
if grep -q "exited" "$LOG" "$LOG.1"; then
	fail "an exit was logged for a service that kept running"
else
	ok "no exit logged"
fi
n=$(marked | wc -l)
# the supervisor, the service, the watcher, their sleeps
if [ "$n" -le 6 ]; then
	ok "one watcher ($n processes in all)"
else
	fail "$n processes"
fi
kill "$SUP"
wait "$SUP" 2>/dev/null
SUP=
sleep 2
left=$(marked)
if [ -z "$left" ]; then
	ok "SIGTERM stops the service, the watcher and its sleep"
else
	fail "left running: $left"
fi

# 2. A service that ends after a second: started again, the exit logged,
# no watcher left from its earlier runs
env "$MARK" "$T/sh" "$T/run.sh" quick TERM "$T/quick.pid" sh -c 'echo hello; sleep 1' &
SUP=$!
sleep 6
LOG=$T/pd/logs/quick-stdout.log
n=$(grep -c "^=== quick exited (status 0 after " "$LOG")
if [ "$n" -ge 2 ]; then
	ok "an ending service is started again, the exit logged ($n)"
else
	fail "$n exits logged"
fi
n=$(marked | wc -l)
if [ "$n" -le 4 ]; then
	ok "no watcher left from its earlier runs ($n processes)"
else
	fail "$n processes"
fi
kill "$SUP"
wait "$SUP" 2>/dev/null
SUP=
sleep 2
left=$(marked)
if [ -z "$left" ]; then
	ok "SIGTERM: nothing left"
else
	fail "left running: $left"
fi

if [ "$fails" -gt 0 ]; then
	echo "neptune supervise: $fails FAILED"
	exit 1
fi
echo "neptune supervise: all checks passed"
