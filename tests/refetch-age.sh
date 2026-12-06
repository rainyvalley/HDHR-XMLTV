#!/bin/sh
# Restart-path checks for the refetch loop (SERVE=0, no RUN_ONCE):
#   - a guide.xml with a future mtime must be refetched, not trusted as fresh
#   - a guide.xml that is 1h old must be kept and not refetched
#   - a failing delay generator falls back to a sane wait instead of spinning
# Needs MOCK_URL pointing at a running tests/mock_server.py.
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
require_mock
OLD='<tv><channel id="1.1"><display-name>old-guide</display-name></channel></tv>'

# Run the loop in its own session for a few seconds, then kill the whole
# process group (the loop ends up in a long `sleep`).
run_loop() { # run_loop <data dir> [extra env assignments...]
  d=$1; shift
  env DATA_DIR="$d" SERVE=0 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL" \
    "$@" setsid sh "$SCRIPT" > "$d/log" 2>&1 &
  pid=$!
  i=0
  while [ $i -lt 50 ] && ! grep -q 'next fetch in' "$d/log" 2>/dev/null; do
    sleep 0.2; i=$((i + 1))
  done
  kill -- "-$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
}

D=$(mktemp -d)
mkdir "$D/www"
printf '%s\n' "$OLD" > "$D/www/guide.xml"
touch -d '+30 days' "$D/www/guide.xml"
run_loop "$D"
if grep -q 'old-guide' "$D/www/guide.xml" || ! grep -q 'published' "$D/log"; then
  echo "future-mtime guide.xml was not refetched:"; cat "$D/log"; rc=1
fi
rm -rf "$D"

# A 1h-old guide is kept, and the wait must be the 20-28h window minus its age.
# Pin the random base (72000 s = 20h, the shortest window) with an awk shim so
# the arithmetic itself is checked: a sign flip or a dropped subtraction would
# leave the message intact but clamp the wait to 60 s and refetch every minute.
D=$(mktemp -d); mkdir "$D/www" "$D/bin"
REAL_AWK=$(command -v awk)
cat > "$D/bin/awk" <<EOF
#!/bin/sh
for a in "\$@"; do case "\$a" in *srand*) echo 72000; exit 0 ;; esac; done
exec "$REAL_AWK" "\$@"
EOF
chmod +x "$D/bin/awk"
printf '%s\n' "$OLD" > "$D/www/guide.xml"
touch -d '-1 hour' "$D/www/guide.xml"
run_loop "$D" "PATH=$D/bin:$PATH"
if ! grep -q 'old-guide' "$D/www/guide.xml" || ! grep -q 'less than 20h old' "$D/log"; then
  echo "1h-old guide.xml was refetched instead of kept:"; cat "$D/log"; rc=1
fi
n=$(sed -n 's/.*next fetch in \([0-9][0-9]*\) s.*/\1/p' "$D/log" | head -1)
case "$n" in
  ''|*[!0-9]*) echo "1h-old guide.xml has no numeric next fetch interval:"; cat "$D/log"; rc=1 ;;
  *)
    if [ "$n" -lt 68300 ] || [ "$n" -gt 68400 ]; then
      echo "1h-old guide.xml wait is $n s, want 68300-68400 (20h minus 1h)"
      rc=1
    fi
    ;;
esac
rm -rf "$D"

# A failed fetch must back off, not spin. With no guide the loop fetches first;
# an unreachable tuner fails it and the retry must wait 15 min (the first step
# of the doubling backoff). Dropping the nap or the continue would turn an API
# outage into a tight request loop against the tuner and api.hdhomerun.com.
D=$(mktemp -d)
env DATA_DIR="$D" SERVE=0 DEVICE_IP=192.0.2.50 DEVICE_URL="http://127.0.0.1:1" API_BASE="$MOCK_URL" \
  sh "$SCRIPT" > "$D/log" 2>&1 &
pid=$!
i=0
while [ $i -lt 100 ] && ! grep -q 'retrying in' "$D/log" 2>/dev/null; do
  sleep 0.1; i=$((i + 1))
done
if ! grep -q 'retrying in 15 min' "$D/log" 2>/dev/null; then
  echo "failed fetch did not back off with a 15 min retry:"; cat "$D/log"; rc=1
  kill -9 "$pid" 2>/dev/null
else
  # The backoff wait must actually run: a second failure within 2 s means the
  # nap was skipped and the loop is hammering the tuner.
  sleep 2
  ntries=$(grep -c 'retrying in' "$D/log")
  if [ "$ntries" -ne 1 ]; then
    echo "failed fetch retried $ntries times within 2 s (no backoff wait)"
    rc=1
  fi
  kill -0 "$pid" 2>/dev/null || { echo "refetch loop exited instead of waiting after a failure"; rc=1; }
  kill "$pid" 2>/dev/null
  i=0
  while [ $i -lt 50 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    echo "SIGTERM during the retry wait was deferred (still running after 5s)"
    kill -9 "$pid" 2>/dev/null
    rc=1
  else
    wait "$pid" 2>/dev/null
    st=$?
    [ "$st" -eq 143 ] || { echo "SIGTERM during retry wait exit was $st, want 143"; rc=1; }
  fi
fi
rm -rf "$D"

# Delay generator failure: no guide yet, so the loop fetches and then needs a
# wait. An empty delay used to make nap return at once (a spin that also
# skipped check_httpd). The count pass must keep working, so the shim only
# fails awk invocations that call srand() and delegates everything else.
D=$(mktemp -d); mkdir "$D/bin"
REAL_AWK=$(command -v awk)
cat > "$D/bin/awk" <<EOF
#!/bin/sh
for a in "\$@"; do case "\$a" in *srand*) exit 2 ;; esac; done
exec "$REAL_AWK" "\$@"
EOF
chmod +x "$D/bin/awk"
run_loop "$D" "PATH=$D/bin:$PATH"
if ! grep -q 'next fetch in 72000 s' "$D/log"; then
  echo "failing delay generator did not fall back to a sane wait:"; cat "$D/log"; rc=1
fi
# A spin would flood the log while run_loop waits for the first 'next fetch'.
if [ "$(wc -l < "$D/log")" -gt 10 ]; then
  echo "refetch loop spun on an empty delay:"; head -5 "$D/log"; rc=1
fi
rm -rf "$D"

# SIGTERM during the long refetch wait must run the cleanup trap at once. The
# previous fetch installs the trap, so it is already active in the wait; when
# the sleep is a foreground child the shell defers the trap until it exits, so
# a 'docker stop' would burn its whole grace period and exit 137 instead of
# 143. Start with no guide so the loop really fetches first.
D=$(mktemp -d); mkdir "$D/www"
env DATA_DIR="$D" SERVE=0 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL" \
  sh "$SCRIPT" > "$D/log" 2>&1 &
pid=$!
i=0
while [ $i -lt 50 ] && ! grep -q 'next fetch in' "$D/log" 2>/dev/null; do
  sleep 0.1; i=$((i + 1))
done
if ! grep -q 'next fetch in' "$D/log" 2>/dev/null; then
  echo "refetch loop never reached its wait:"; cat "$D/log"; rc=1
else
  # Let the loop enter its sleep slice: the log line is printed just before
  # nap starts, and signalling in that gap would not exercise the deferral.
  sleep 0.5
  kill "$pid" 2>/dev/null
  i=0
  while [ $i -lt 50 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.1; i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "SIGTERM during the refetch wait was deferred (still running after 5s)"
    kill -9 "$pid" 2>/dev/null
    rc=1
  else
    wait "$pid" 2>/dev/null
    st=$?
    [ "$st" -eq 143 ] || { echo "SIGTERM exit was $st, want 143"; rc=1; }
  fi
fi
rm -rf "$D"

exit $rc
