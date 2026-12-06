#!/bin/sh
# Checks for what fetch-guide.sh accepts and logs:
#   - a download cut off before </tv> is rejected and the old guide kept
#   - </tv> followed by junk is rejected; trailing whitespace after it is accepted
#   - counts in the log are tags, not lines (one-line XMLTV: 5 channels, 7 programmes)
#   - a tuner DeviceID with a newline, escape or backslash sequence cannot forge,
#     truncate or inject control bytes into a log line
#   - API_BASE must be https (localhost http is allowed for the mock), and
#     URL userinfo cannot smuggle a remote host past that gate
#   - an https API_BASE really attempts TLS (plain http mock must fail)
#   - a gzip response decodes and counts; a gzip bomb is rejected by the
#     decoded-size cap; a cut-off gzip stream leaves no temp file
#   - an incomplete download is rejected before the tag-count pass (which
#     would otherwise buffer a '<'-free body as one record)
#   - the tag-count pass runs under a bounded address space and is
#     interruptible (SIGTERM exits 143 at once, leaving no temp file)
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

# </tv> followed by junk is not a complete guide: the closing tag must be last
# (ignoring whitespace), or a malformed tail could replace a working guide.
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" /tailjunk ""); then fail "XMLTV with junk after </tv> accepted"; fi
echo "$out" | grep -q "doesn't look like complete XMLTV" || fail "junk after </tv> not rejected: $out"
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by response with junk after </tv>"
rm -rf "$D"

# Trailing whitespace after </tv> is still a complete guide (and must not be
# rejected just because it falls outside a small tail window).
D=$(mktemp -d)
out=$(run_fetch "$D" /pad "") || fail "XMLTV padded after </tv> rejected: $out"
grep -q '<programme' "$D/www/guide.xml" || fail "padded guide not published"
echo "$out" | grep -q '1 channels, 2 programmes' || fail "wrong padded counts: $out"
rm -rf "$D"

# counts on a one-line file
D=$(mktemp -d)
out=$(run_fetch "$D" /mini "") || fail "one-line XMLTV rejected: $out"
echo "$out" | grep -q '5 channels, 7 programmes' || fail "wrong counts: $out"
rm -rf "$D"

# The completeness gate rejects two bodies that pass the </tv> tail check: a
# <tv> with no programmes, and a document that ends in </tv> but never opened
# <tv. Without this the gate's has_tv/progs clauses could be weakened and a
# 0-programme guide would replace a working one with the suite still green.
for api in /empty /notv; do
  D=$(mktemp -d); mkdir "$D/www"
  printf '%s\n' '<tv><channel id="1.1"/><programme start="1" stop="2" channel="1.1"><title>old</title></programme></tv>' > "$D/www/guide.xml"
  cp "$D/www/guide.xml" "$D/expected"
  if out=$(run_fetch "$D" "$api" ""); then fail "$api response accepted as complete XMLTV"; fi
  echo "$out" | grep -q "doesn't look like complete XMLTV" || fail "$api not rejected with the completeness message: $out"
  cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by $api response"
  [ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after $api response: $(ls -A "$D/.tmp")"
  rm -rf "$D"
done

# forged DeviceID
D=$(mktemp -d)
out=$(run_fetch "$D" "" /evilid)
# printf, not echo: the log itself now contains literal backslash sequences,
# and echo would expand them a second time here.
printf '%s\n' "$out" | grep -q '^FORGED' && fail "DeviceID escape forged a log line"
printf '%s\n' "$out" | grep -q '^FORGED2' && fail "DeviceID backslash-newline forged a log line"
printf '%s' "$out" | LC_ALL=C grep -q "$(printf '[\001-\010\013-\037]')" && fail "raw control characters in log"
printf '%s\n' "$out" | grep -q 'tuner DeviceID=FAKE' || fail "DeviceID not logged: $out"
# The literal sequences must survive: under dash, echo would have turned \033
# into ESC and stopped the line at \c.
printf '%s\n' "$out" | grep -qF 'FORGED2\033[31m\cEND' || fail "DeviceID backslash sequences were interpreted by the logger: $out"
rm -rf "$D"

# The tuner probe must bypass an HTTP proxy inherited from the host (the Docker
# CLI injects http_proxy/HTTP_PROXY from its config). Point DEVICE_URL at
# 127.0.0.1, which no_proxy=localhost does not cover, and API_BASE at localhost,
# which it does: only --noproxy on the discover request can make this pass with
# an unreachable proxy in the environment.
D=$(mktemp -d)
if out=$(env http_proxy=http://127.0.0.1:1 HTTP_PROXY=http://127.0.0.1:1 \
    no_proxy=localhost NO_PROXY=localhost \
    RUN_ONCE=1 DEVICE_IP=192.0.2.50 \
    DEVICE_URL="http://127.0.0.1:$MOCK_PORT" API_BASE="http://localhost:$MOCK_PORT" \
    DATA_DIR="$D" sh "$SCRIPT" 2>&1); then
  [ -s "$D/www/guide.xml" ] || fail "proxy test published no guide"
else
  fail "fetch failed with an HTTP proxy in the environment (discover must bypass it): $out"
fi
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

# gzip bomb: curl's --max-filesize bounds compressed bytes only, so the decoded
# body is also capped while it is written (ulimit -f in the fetch). The download
# therefore fails from curl instead of growing a decompressed file far past the
# cap and being rejected afterwards; either way the old guide must survive.
D=$(mktemp -d); mkdir "$D/www"
printf '%s\n' '<tv><channel id="1.1"><display-name>old-guide</display-name></channel><programme start="1" stop="2" channel="1.1"><title>old</title></programme></tv>' > "$D/www/guide.xml"
cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" /bomb "" MAX_FILESIZE=65536); then fail "gzip bomb accepted"; fi
echo "$out" | grep -q 'XMLTV download failed' || fail "gzip bomb not stopped while writing: $out"
echo "$out" | grep -q 'over MAX_FILESIZE' && fail "decoded gzip body was written in full before the cap was checked"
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

# An incomplete download must be rejected before the tag-count pass runs: a
# body with no '<' is a single record to awk, which buffers it whole. Shim awk
# to leave a marker and assert it is never invoked.
D=$(mktemp -d); mkdir "$D/www" "$D/bin"
printf '%s\n' '<tv><channel id="1"/></tv>' > "$D/www/guide.xml"; cp "$D/www/guide.xml" "$D/expected"
printf '#!/bin/sh\ntouch %s\nexit 0\n' "$D/awk-ran" > "$D/bin/awk"; chmod +x "$D/bin/awk"
if out=$(run_fetch "$D" "/ctrl" "" "PATH=$D/bin:$PATH"); then fail "incomplete response accepted"; fi
echo "$out" | grep -q "doesn't look like complete XMLTV" || fail "incomplete response not rejected before counting: $out"
[ ! -e "$D/awk-ran" ] || fail "tag-count pass ran on an incomplete download"
cmp "$D/www/guide.xml" "$D/expected" || fail "guide replaced by incomplete download"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after incomplete download: $(ls -A "$D/.tmp")"
rm -rf "$D"

# The count pass must run with a bounded address space, so a pathological
# record (a long run with no '<') fails closed instead of buffering the whole
# download and OOM-killing the container. Shim awk to report its RLIMIT_AS; a
# legitimate guide still publishes with the shim's counts.
D=$(mktemp -d); mkdir "$D/bin"
printf '#!/bin/sh\nulimit -v > %s\necho "1 5 7"\n' "$D/awk-limit" > "$D/bin/awk"; chmod +x "$D/bin/awk"
out=$(run_fetch "$D" "" "" "PATH=$D/bin:$PATH") || fail "fetch with count shim failed: $out"
lim=$(cat "$D/awk-limit" 2>/dev/null)
case "$lim" in
  ''|*[!0-9]*) fail "count pass has no address-space limit (ulimit -v: ${lim:-empty})" ;;
  *) [ "$lim" -le 262144 ] || fail "count pass address-space limit is $lim KiB, want a fixed small bound" ;;
esac
[ -s "$D/www/guide.xml" ] || fail "guide not published with a bounded count pass"
rm -rf "$D"

# SIGTERM during the count pass must run the cleanup trap at once: the pass is
# a background child, so `docker stop` is not deferred until awk finishes and
# then SIGKILLed at the grace deadline, leaving a full-size temp behind.
D=$(mktemp -d); mkdir "$D/bin"
printf '#!/bin/sh\ntouch %s\nsleep 5\necho "1 5 7"\n' "$D/awk-started" > "$D/bin/awk"; chmod +x "$D/bin/awk"
env RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL" DATA_DIR="$D" PATH="$D/bin:$PATH" \
  sh "$SCRIPT" > "$D/log" 2>&1 &
pid=$!
i=0
while [ $i -lt 100 ] && [ ! -e "$D/awk-started" ]; do sleep 0.1; i=$((i + 1)); done
if [ ! -e "$D/awk-started" ]; then
  fail "count pass never started"
  kill -9 "$pid" 2>/dev/null
else
  kill "$pid" 2>/dev/null
  i=0
  while [ $i -lt 30 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    fail "SIGTERM during the count pass was deferred past the cleanup trap"
    kill -9 "$pid" 2>/dev/null
  else
    wait "$pid" 2>/dev/null
    st=$?
    [ "$st" -eq 143 ] || fail "interrupted count pass exit was $st, want 143"
    [ -z "$(ls -A "$D/.tmp" 2>/dev/null)" ] || fail "interrupted count pass left temp files: $(ls -A "$D/.tmp")"
    [ ! -e "$D/www/guide.xml" ] || fail "interrupted count pass published a guide"
  fi
fi
rm -rf "$D"

# check_httpd must notice a dead web server and restart it during the long
# waits. A regression (wrong PID, or dropping the nap call) would leave
# guide.xml unserved until a manual restart while the suite stayed green.
# Extract the function body (same technique as retry_delay below) and stub the
# helpers it calls so no real httpd is needed.
fn=$(mktemp)
sed -n '/^check_httpd()/,/^}/p' "$SCRIPT" > "$fn"
D=$(mktemp -d)
sleep 0.05 & dead=$!
wait "$dead" 2>/dev/null
# shellcheck disable=SC2317,SC2329 # called indirectly by the extracted check_httpd
start_httpd() { : > "$D/restarted"; }
# shellcheck disable=SC2317,SC2329 # called indirectly by the extracted check_httpd
log() { printf '%s\n' "$*"; }
# shellcheck disable=SC1090
. "$fn"
out=$(SERVE=1 HTTPD_PID=$dead check_httpd)
[ -e "$D/restarted" ] || fail "check_httpd did not restart a dead HTTP server"
echo "$out" | grep -q 'HTTP server stopped, restarting' || fail "httpd restart not logged: $out"
rm -rf "$D" "$fn"

# retry delay
fn=$(mktemp)
sed -n '/^retry_delay()/,/^}/p' "$SCRIPT" > "$fn"
# shellcheck disable=SC1090
. "$fn"
rm -f "$fn"
got=$(for n in 1 2 3 4 5 6 20; do retry_delay $n; done | tr '\n' ' ')
[ "$got" = "900 1800 3600 7200 14400 21600 21600 " ] || fail "retry delays: $got"
exit $rc
