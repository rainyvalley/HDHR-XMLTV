#!/bin/sh
# Output layout and hardening checks for fetch-guide.sh:
#   - the published guide is the only file in the served directory (www/),
#     temp files live outside it and are cleaned up
#   - a guide.xml left in DATA_DIR by older versions is moved into www/, but
#     never over an already published guide (the skip is logged)
#   - MAX_FILESIZE rejects an oversized download and keeps the old guide
#   - an interrupted (SIGTERM) fetch leaves no partial file in .tmp
#   - stopping the fetcher also stops its httpd child (no orphan on PORT)
#   - untrusted response bytes are sanitised before they reach the log
#   - the deployment-config and Dockerfile HEALTHCHECK contracts hold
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

# A legacy guide.xml must not overwrite an already published guide, and the
# skipped file must be logged so an operator notices it is not being served.
DL=$(mktemp -d); mkdir "$DL/www"
printf '%s\n' '<tv><channel id="9.9"><display-name>legacy</display-name></channel></tv>' > "$DL/guide.xml"
printf '%s\n' '<tv><channel id="1.1"><display-name>served</display-name></channel></tv>' > "$DL/www/guide.xml"
cp "$DL/www/guide.xml" "$DL/expected"
out=$(run_fetch "$DL" "/err" "") || :
[ -f "$DL/guide.xml" ] || fail "legacy guide.xml was moved over the published guide"
cmp "$DL/www/guide.xml" "$DL/expected" || fail "published guide overwritten by legacy guide.xml"
echo "$out" | grep -q 'legacy guide.xml' || fail "skipped legacy guide.xml not logged: $out"
rm -rf "$DL"

# oversized download: rejected, previous guide untouched
cp "$D/www/guide.xml" "$D/expected"
if out=$(run_fetch "$D" "" "" MAX_FILESIZE=100); then fail "oversized download accepted"; fi
cmp "$D/www/guide.xml" "$D/expected" || fail "guide changed after oversized download"
[ -z "$(ls -A "$D/.tmp")" ] || fail "temp left after oversized download"

# interrupted download (SIGTERM mid-fetch): no partial temp file survives
DI=$(mktemp -d)
DATA_DIR="$DI" RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL/slow" \
  sh "$SCRIPT" >/dev/null 2>&1 &
pid=$!
i=0
while [ $i -lt 100 ] && [ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ]; do
  sleep 0.1; i=$((i + 1))
done
[ $i -lt 100 ] || fail "interrupted fetch never created a temp file"
# Let the script get into the curl call; the temp file exists a moment before
# the download starts.
sleep 0.3
# Signal only the fetcher, as docker-init does to the container's main
# process. Signalling the whole process group would also kill curl and mask a
# deferred trap: the script must stop curl itself and remove the temp file.
# The mock's /slow route delays 5 s, so a trap deferred behind the foreground
# curl would still be running after 4 s.
kill "$pid" 2>/dev/null
i=0
while [ $i -lt 40 ] && kill -0 "$pid" 2>/dev/null; do
  sleep 0.1; i=$((i + 1))
done
if kill -0 "$pid" 2>/dev/null; then
  fail "SIGTERM during the download was deferred past the cleanup trap"
  kill -9 "$pid" 2>/dev/null
fi
wait "$pid" 2>/dev/null
st=$?
[ "$st" -eq 143 ] || fail "interrupted fetch exit was $st, want 143"
[ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ] || fail "interrupted fetch left temp files: $(ls -A "$DI/.tmp")"
[ ! -e "$DI/www/guide.xml" ] || fail "interrupted fetch published a guide"
rm -rf "$DI"

# interrupted discover probe: the tuner request must be interruptible too. The
# mock's /slow/discover.json delays 5 s before answering; with a foreground
# command substitution a SIGTERM is deferred until curl exits, so the script
# would still be alive after 4 s and docker stop would SIGKILL it (137).
DI=$(mktemp -d)
DATA_DIR="$DI" RUN_ONCE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL/slow" API_BASE="$MOCK_URL" \
  sh "$SCRIPT" >/dev/null 2>&1 &
pid=$!
i=0
while [ $i -lt 100 ] && [ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ]; do
  sleep 0.1; i=$((i + 1))
done
[ $i -lt 100 ] || fail "discover probe never created a temp file"
kill "$pid" 2>/dev/null
i=0
while [ $i -lt 40 ] && kill -0 "$pid" 2>/dev/null; do
  sleep 0.1; i=$((i + 1))
done
if kill -0 "$pid" 2>/dev/null; then
  fail "SIGTERM during the discover probe was deferred past the cleanup trap"
  kill -9 "$pid" 2>/dev/null
fi
wait "$pid" 2>/dev/null
st=$?
[ "$st" -eq 143 ] || fail "interrupted discover exit was $st, want 143"
[ -z "$(ls -A "$DI/.tmp" 2>/dev/null)" ] || fail "interrupted discover left temp files: $(ls -A "$DI/.tmp")"
rm -rf "$DI"

# Stopping the fetcher must also stop the httpd child. A supervisor that TERMs
# only the script (as docker-init does) would otherwise leave an orphan holding
# PORT, and the replacement would fail to start. A stub httpd records its PID.
DH=$(mktemp -d); mkdir "$DH/bin"
printf '#!/bin/sh\necho $$ > %s\nexec sleep 300\n' "$DH/httpd.pid" > "$DH/bin/httpd"
chmod +x "$DH/bin/httpd"
env RUN_ONCE=0 SERVE=1 DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL" DATA_DIR="$DH" \
  PATH="$DH/bin:$PATH" sh "$SCRIPT" >"$DH/log" 2>&1 &
hp=$!
i=0
while [ $i -lt 100 ] && { [ ! -s "$DH/httpd.pid" ] || [ ! -s "$DH/www/guide.xml" ]; }; do
  sleep 0.1; i=$((i + 1))
done
if [ ! -s "$DH/httpd.pid" ]; then
  fail "stub httpd never started"
  kill -9 "$hp" 2>/dev/null
else
  hpid=$(cat "$DH/httpd.pid")
  kill "$hp" 2>/dev/null
  i=0
  while [ $i -lt 40 ] && kill -0 "$hp" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$hp" 2>/dev/null; then
    fail "SIGTERM did not stop the fetcher"
    kill -9 "$hp" 2>/dev/null
  fi
  wait "$hp" 2>/dev/null
  st=$?
  [ "$st" -eq 143 ] || fail "stopped fetch exit was $st, want 143"
  i=0
  while [ $i -lt 20 ] && kill -0 "$hpid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$hpid" 2>/dev/null; then
    fail "SIGTERM left the httpd child running (it would keep PORT)"
    kill -9 "$hpid" 2>/dev/null
  fi
fi
rm -rf "$DH"

# Boolean spellings: RUN_ONCE=true must behave like 1 (fetch once and exit),
# and SERVE=false like 0. YAML booleans reach the container as true/false, and
# an unrecognised value must be a clear config error, not a silent "off".
DB=$(mktemp -d)
env RUN_ONCE=true SERVE=false DEVICE_IP=192.0.2.50 DEVICE_URL="$MOCK_URL" API_BASE="$MOCK_URL" DATA_DIR="$DB" \
  sh "$SCRIPT" >"$DB/log" 2>&1 &
bp=$!
i=0
while [ $i -lt 100 ] && kill -0 "$bp" 2>/dev/null; do
  sleep 0.1; i=$((i + 1))
done
if kill -0 "$bp" 2>/dev/null; then
  fail "RUN_ONCE=true did not exit after one fetch (fetch loop started)"
  kill -9 "$bp" 2>/dev/null
fi
wait "$bp" 2>/dev/null
st=$?
[ "$st" -eq 0 ] || fail "RUN_ONCE=true fetch exit was $st, want 0"
[ -s "$DB/www/guide.xml" ] || fail "RUN_ONCE=true did not publish a guide"
rm -rf "$DB"

DB=$(mktemp -d)
if out=$(run_fetch "$DB" "" "" SERVE=bogus); then fail "SERVE=bogus accepted"; fi
echo "$out" | grep -q 'SERVE must be' || fail "no SERVE validation error: $out"
rm -rf "$DB"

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

# Deployment-config checks, kept in this tracked script (not separate files) so
# the CI run cannot miss them when a new test file is not added to the commit.
(
  ROOT="$(cd "$(dirname "$0")/.." && pwd)"
  COMPOSE="$ROOT/docker-compose.yml"
  PUB="$ROOT/.github/workflows/docker-publish.yml"
  crc=0
  cfail() { echo "FAIL: $*"; crc=1; }

  # The patterns below quote shell syntax that must match literally in the YAML.
  # shellcheck disable=SC2016
  grep -qF 'SERVED="$(mktemp)"' "$PUB" \
    || cfail "serving smoke step has no runner-owned SERVED file"
  # shellcheck disable=SC2016
  grep -qF -- '-o "$SMOKE/served.xml"' "$PUB" \
    && cfail "serving smoke step writes inside the container-chowned bind mount"
  # shellcheck disable=SC2016
  grep -qF 'rm -rf "$SMOKE" || true' "$PUB" \
    || cfail "serving smoke cleanup fails when \$SMOKE is owned by uid 10001"

  grep -qE '^[[:space:]]+- KILL[[:space:]]*$' "$COMPOSE" \
    || cfail "docker-compose.yml does not grant CAP_KILL"
  [ "$(grep -cF -- '--cap-add KILL' "$PUB")" -ge 2 ] \
    || cfail "workflow smoke docker runs do not mirror the compose KILL capability"

  grep -qE '^[[:space:]]+- DAC_OVERRIDE[[:space:]]*$' "$COMPOSE" \
    || cfail "docker-compose.yml does not grant CAP_DAC_OVERRIDE"
  [ "$(grep -cF -- '--cap-add DAC_OVERRIDE' "$PUB")" -ge 2 ] \
    || cfail "workflow smoke docker runs do not mirror the compose DAC_OVERRIDE capability"

  # The long-running service must restart after unrelated crashes for its whole
  # lifetime. A bounded on-failure:N would stop it for good after N lifetime
  # crashes; one-shot fetches keep their clean exit by running via compose run.
  grep -qE '^[[:space:]]+restart:[[:space:]]+unless-stopped[[:space:]]*$' "$COMPOSE" \
    || cfail "compose restart policy is not unless-stopped (run one-shot fetches with docker compose run)"

  grep -qF "flavor: latest=\${{ github.ref_type != 'tag' }}" "$PUB" \
    || cfail "tag builds can still publish the shared latest tag"

  # The BuildKit daemon runs every RUN step with the job's credentials, so its
  # image must be pinned by digest like the Dockerfile base; the setup-buildx
  # default (moby/buildkit:buildx-stable-1) is a rolling tag.
  grep -qE '^[[:space:]]+driver-opts:.*image=[^[:space:]]*@sha256:[0-9a-f]{64}[[:space:]]*$' "$PUB" \
    || cfail "workflow BuildKit image is not pinned by digest"

  # busybox httpd has no read/idle timeout and forks per connection; without a
  # process and memory cap a stalled-connection flood exhausts the host.
  grep -qE '^[[:space:]]+pids_limit:[[:space:]]*[0-9]+[[:space:]]*$' "$COMPOSE" \
    || cfail "docker-compose.yml sets no pids_limit for the unbounded httpd"
  grep -qE '^[[:space:]]+mem_limit:[[:space:]]*[0-9]+[kmgKMG]?[[:space:]]*$' "$COMPOSE" \
    || cfail "docker-compose.yml sets no mem_limit for the unbounded httpd"

  exit "$crc"
) || fail "deployment-config checks failed"

# Dockerfile HEALTHCHECK contract, read from the shipped line so the test
# follows the real command rather than a copy of it: with SERVE off the check
# must require a published guide, and the loopback probe must bypass a proxy.
(
  HROOT="$(cd "$(dirname "$0")/.." && pwd)"
  hrc=0
  hfail() { echo "FAIL: $*"; hrc=1; }

  CMD=$(sed -n 's/^[[:space:]]*CMD //p' "$HROOT/Dockerfile" |
    python3 -I -c 'import json,sys; print(json.load(sys.stdin)[2])') ||
    { echo "FAIL: could not parse the HEALTHCHECK CMD from Dockerfile" >&2; exit 1; }
  [ -n "$CMD" ] || { echo "FAIL: HEALTHCHECK CMD is empty" >&2; exit 1; }

  HD=$(mktemp -d)
  hsrv=
  trap 'if [ -n "$hsrv" ]; then kill "$hsrv" 2>/dev/null; fi; rm -rf "$HD"' EXIT HUP INT TERM

  # SERVE off with no guide (or an empty one) must be unhealthy.
  if SERVE=0 DATA_DIR="$HD" sh -c "$CMD" >/dev/null 2>&1; then
    hfail "SERVE=0 reported healthy with no published guide"
  fi
  mkdir -p "$HD/www"
  : > "$HD/www/guide.xml"
  if SERVE=0 DATA_DIR="$HD" sh -c "$CMD" >/dev/null 2>&1; then
    hfail "SERVE=0 reported healthy with an empty guide.xml"
  fi
  printf '<tv><programme/></tv>\n' > "$HD/www/guide.xml"
  for v in 0 false no off n FALSE; do
    if ! SERVE=$v DATA_DIR="$HD" sh -c "$CMD" >/dev/null 2>&1; then
      hfail "SERVE=$v reported unhealthy with a published guide"
    fi
  done

  # Serving mode: a proxy in the environment must not break the loopback probe.
  HPORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); p=s.getsockname()[1]; s.close(); print(p)')
  python3 -I -m http.server "$HPORT" --bind 127.0.0.1 --directory "$HD/www" >/dev/null 2>&1 &
  hsrv=$!
  i=0
  while [ "$i" -lt 100 ]; do
    curl -fsS --noproxy '*' -o /dev/null "http://127.0.0.1:$HPORT/guide.xml" 2>/dev/null && break
    sleep 0.1
    i=$((i + 1))
  done
  if [ "$i" -ge 100 ]; then
    hfail "test HTTP server did not become ready"
  elif ! env -u no_proxy -u NO_PROXY \
      http_proxy=http://127.0.0.1:1 HTTP_PROXY=http://127.0.0.1:1 \
      SERVE=1 PORT="$HPORT" DATA_DIR="$HD" sh -c "$CMD" >/dev/null 2>&1; then
    hfail "healthcheck failed with a proxy in the environment"
  fi

  exit "$hrc"
) || fail "healthcheck contract checks failed"

exit $rc
