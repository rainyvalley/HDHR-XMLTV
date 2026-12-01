#!/bin/sh
# Output layout and hardening checks for fetch-guide.sh:
#   - the published guide is the only file in the served directory (www/),
#     temp files live outside it and are cleaned up
#   - a guide.xml left in DATA_DIR by older versions is moved into www/
#   - MAX_FILESIZE rejects an oversized download and keeps the old guide
#   - an interrupted (SIGTERM) fetch leaves no partial file in .tmp
#   - untrusted response bytes are sanitised before they reach the log
# Needs MOCK_URL pointing at a running tests/mock_server.py.
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
require_mock

D=$(mktemp -d)
printf '%s\n' '<tv><channel id="1.1"><display-name>legacy</display-name></channel></tv>' > "$D/guide.xml"
out=$(run_fetch "$D" "" "") || fail "fetch failed: $out"
grep -q '<programme' "$D/www/guide.xml" || fail "guide not published to www/"
[ ! -e "$D/guide.xml" ] || fail "legacy guide.xml left behind in DATA_DIR"
echo "$out" | grep -q 'moved legacy' || fail "legacy migration not logged"
[ "$(ls -A "$D/www")" = "guide.xml" ] || fail "www/ holds more than guide.xml: $(ls -A "$D/www")"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp files left in .tmp: $(ls -A "$D/.tmp")"
[ "$(stat -c %a "$D/www/guide.xml")" = 644 ] || fail "guide.xml mode is $(stat -c %a "$D/www/guide.xml"), want 644"

# oversized download: rejected, previous guide untouched
cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" "" "" MAX_FILESIZE=100); then fail "oversized download accepted"; fi
cmp "$D/www/guide.xml" "$D/expected" || fail "guide changed after oversized download"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after oversized download"

# interrupted download (SIGTERM mid-fetch): no partial temp file survives
DI=$(mktemp -d)
DATA_DIR="$DI" RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL/slow" \
  setsid sh "$SCRIPT" >/dev/null 2>&1 &
pid=$!
i=0
while [ $i -lt 100 ] && [ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ]; do
  sleep 0.1; i=$((i + 1))
done
[ $i -lt 100 ] || fail "interrupted fetch never created a temp file"
# setsid made $pid a session and process-group leader; dash's kill only
# accepts a negative pgid when no signal option precedes it, so name no
# signal (TERM is the default) and keep the '--' separator.
kill -- "-$pid" 2>/dev/null
wait "$pid" 2>/dev/null
[ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ] || fail "interrupted fetch left temp files: $(ls -A "$DI/.tmp")"
[ ! -e "$DI/www/guide.xml" ] || fail "interrupted fetch published a guide"
rm -rf "$DI"

# unwritable destination: mv failure must not be logged as success
chmod 555 "$D/www"
if [ "$(id -u)" != 0 ]; then
  if out=$(run_fetch "$D" "" ""); then fail "success reported although mv failed"; fi
  echo "$out" | grep -q 'published' && fail "'published' logged although mv failed"
  [ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after failed mv"
fi
chmod 755 "$D/www"
rm -rf "$D"

# control bytes in a bad response never reach the log raw
D=$(mktemp -d)
out=$(run_fetch "$D" "/ctrl" "") && fail "control-byte response accepted"
if printf '%s' "$out" | LC_ALL=C grep -q "$(printf '[\001-\010\013-\037]')"; then
  fail "raw control characters in log output"
fi
echo "$out" | grep -q 'EVIL' || fail "sanitised response preview missing"
rm -rf "$D"
exit $rc
