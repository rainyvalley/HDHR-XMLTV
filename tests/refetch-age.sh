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

D=$(mktemp -d)
mkdir "$D/www"
printf '%s\n' "$OLD" > "$D/www/guide.xml"
touch -d '-1 hour' "$D/www/guide.xml"
run_loop "$D"
if ! grep -q 'old-guide' "$D/www/guide.xml" || ! grep -q 'less than 20h old' "$D/log"; then
  echo "1h-old guide.xml was refetched instead of kept:"; cat "$D/log"; rc=1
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

exit $rc
