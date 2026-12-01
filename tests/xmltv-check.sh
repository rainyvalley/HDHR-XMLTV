#!/bin/sh
# Checks for what fetch-guide.sh accepts and logs:
#   - a download cut off before </tv> is rejected and the old guide kept
#   - counts in the log are tags, not lines (one-line XMLTV: 5 channels, 7 programmes)
#   - a tuner DeviceID with a newline or escape cannot forge a log line
#   - API_BASE must be https (localhost http is allowed for the mock), and
#     URL userinfo cannot smuggle a remote host past that gate
#   - an https API_BASE really attempts TLS (plain http mock must fail)
#   - a gzip response decodes and counts; a gzip bomb is rejected by the
#     decoded-size cap; a cut-off gzip stream leaves no temp file
#   - retry delay doubles from 15 min and is capped at 6 h
# Needs MOCK_URL pointing at a running tests/mock_server.py.
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
require_mock
MOCK_PORT="${MOCK_URL##*:}"

# truncated download
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" /trunc ""); then fail "truncated XMLTV accepted"; fi
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by truncated download"
rm -rf "$D"

# counts on a one-line file
D=$(mktemp -d)
out=$(run_fetch "$D" /mini "") || fail "one-line XMLTV rejected: $out"
echo "$out" | grep -q '5 channels, 7 programmes' || fail "wrong counts: $out"
rm -rf "$D"

# forged DeviceID
D=$(mktemp -d)
out=$(run_fetch "$D" "" /evilid)
echo "$out" | grep -q '^FORGED' && fail "DeviceID newline forged a log line"
printf '%s' "$out" | LC_ALL=C grep -q "$(printf '[\001-\010\013-\037]')" && fail "raw control characters in log"
echo "$out" | grep -q 'tuner DeviceID=FAKE' || fail "DeviceID not logged: $out"
rm -rf "$D"

# https only
D=$(mktemp -d)
if out=$(env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="http://192.0.2.1" DATA_DIR="$D" sh "$SCRIPT" 2>&1); then
  fail "plain http API_BASE accepted"
fi
echo "$out" | grep -q 'API_BASE must start with https://' || fail "no https error: $out"
rm -rf "$D"

# A hostname that merely starts with 127.0.0.1 is not localhost.
D=$(mktemp -d)
if out=$(env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="http://127.0.0.1.evil" DATA_DIR="$D" sh "$SCRIPT" 2>&1); then
  fail "http://127.0.0.1.evil accepted"
fi
echo "$out" | grep -q 'API_BASE must start with https://' || fail "no https error for .evil host: $out"
rm -rf "$D"

# Userinfo must never pass: curl would send the token to the host after '@'.
for api in \
  'http://localhost@evil.example' \
  'http://127.0.0.1:80@evil.example' \
  'http://localhost:80@evil.example' \
  'http://127.0.0.1:999@127.0.0.1:8982'; do
  D=$(mktemp -d)
  if out=$(env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$api" DATA_DIR="$D" sh "$SCRIPT" 2>&1); then
    fail "API_BASE with userinfo accepted: $api"
  fi
  echo "$out" | grep -q 'userinfo' || fail "no userinfo error for $api: $out"
  [ ! -e "$D/www/guide.xml" ] || fail "guide published for API_BASE with userinfo: $api"
  rm -rf "$D"
done

# https:// against the plain-http mock must fail: proves TLS is attempted and
# the fetcher does not silently fall back to cleartext.
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
if out=$(env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="https://127.0.0.1:$MOCK_PORT" DATA_DIR="$D" sh "$SCRIPT" 2>&1); then
  fail "https API_BASE against a plain-http server was accepted"
fi
echo "$out" | grep -q 'XMLTV download failed' || fail "TLS attempt not reported as a download failure: $out"
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced after failed TLS fetch"
rm -rf "$D"

# gzip response (the real API serves gzip): decoded, validated and counted
D=$(mktemp -d)
out=$(run_fetch "$D" /gz "") || fail "gzip XMLTV rejected: $out"
grep -q '<programme' "$D/www/guide.xml" || fail "gzip guide not published"
echo "$out" | grep -q '1 channels, 2 programmes' || fail "wrong gzip counts: $out"
rm -rf "$D"

# gzip bomb: curl's --max-filesize bounds compressed bytes only; the cap must
# be enforced on the decoded file, and the old guide must survive untouched.
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1.1"><display-name>old-guide</display-name></channel><programme start="1" stop="2" channel="1.1"><title>old</title></programme></tv>' > "$D/www/guide.xml"
cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" /bomb "" MAX_FILESIZE=65536); then fail "gzip bomb accepted"; fi
echo "$out" | grep -q 'over MAX_FILESIZE' || fail "gzip bomb not reported as oversize: $out"
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by gzip bomb"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after gzip bomb: $(ls -A "$D/.tmp")"
rm -rf "$D"

# cut-off gzip stream: only a partial body can be decoded (curl may exit 0
# having written the partial plain text), so the completeness gate must reject
# it and nothing may be published or left behind
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" /gztrunc ""); then fail "truncated gzip stream accepted"; fi
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by truncated gzip stream"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after truncated gzip stream: $(ls -A "$D/.tmp")"
rm -rf "$D"

# MAX_FILESIZE is used as a byte count and must be a positive integer
for bad in 0 abc 100k; do
  D=$(mktemp -d)
  if out=$(run_fetch "$D" "" "" MAX_FILESIZE="$bad"); then fail "MAX_FILESIZE=$bad accepted"; fi
  echo "$out" | grep -q 'MAX_FILESIZE must be a positive integer' || fail "no MAX_FILESIZE error for $bad: $out"
  rm -rf "$D"
done

# A failing count pass must fail closed: an old guide stays, nothing is
# published, and no temp file is left behind.
D=$(mktemp -d); mkdir "$D/www" "$D/bin"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
printf '#!/bin/sh\nexit 2\n' > "$D/bin/awk"; chmod +x "$D/bin/awk"
if out=$(run_fetch "$D" "" "" "PATH=$D/bin:$PATH"); then
  fail "guide published although the count command failed"
fi
echo "$out" | grep -q 'could not inspect download' || fail "count failure not reported: $out"
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced after count failure"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after count failure: $(ls -A "$D/.tmp")"
rm -rf "$D"

# retry delay
fn=$(mktemp)
sed -n '/^retry_delay()/,/^}/p' "$SCRIPT" > "$fn"
# shellcheck disable=SC1090
. "$fn"
rm -f "$fn"
got=$(for n in 1 2 3 4 5 6 20; do retry_delay $n; done | tr '\n' ' ')
[ "$got" = "900 1800 3600 7200 14400 21600 21600 " ] || fail "retry delays: $got"
exit $rc
