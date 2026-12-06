#!/bin/sh
# Pull DeviceAuth from an HDHomeRun on the LAN, download the SiliconDust XMLTV
# guide, and publish it as $DATA_DIR/www/guide.xml (served over HTTP by busybox
# httpd; only the www/ subdirectory is served).
#
# Env:
#   DEVICE_IP   tuner address                         (REQUIRED unless DEVICE_URL is set)
#   DEVICE_URL  tuner base URL, overrides DEVICE_IP   (default http://$DEVICE_IP)
#   PORT        HTTP port to serve www/ on (>1024)    (default 8088)
#   SERVE       1 = start httpd, 0 = don't            (default 1)
#               (true/false, yes/no, on/off are accepted too)
#   RUN_ONCE    1 = fetch once (forced) and exit      (default 0)
#               (true/false, yes/no, on/off are accepted too)
#   API_BASE    SiliconDust API base URL, https only  (default https://api.hdhomerun.com)
#               (plain http is accepted only for localhost/127.0.0.1, for tests)
#   DATA_DIR    state directory                       (default /data)
#   MAX_FILESIZE  max XMLTV download in bytes         (default 268435456)

DEVICE_IP="${DEVICE_IP:-}"
PORT="${PORT:-8088}"
SERVE="${SERVE:-1}"
RUN_ONCE="${RUN_ONCE:-0}"
API_BASE="${API_BASE:-https://api.hdhomerun.com}"
DATA_DIR="${DATA_DIR:-/data}"
MAX_FILESIZE="${MAX_FILESIZE:-268435456}"
# Only WWW_DIR is served. Temp files live in TMP_DIR, a sibling on the same
# filesystem (the final mv is a rename), never web-visible.
WWW_DIR="$DATA_DIR/www"
TMP_DIR="$DATA_DIR/.tmp"
OUT="$WWW_DIR/guide.xml"
if [ -z "${DEVICE_URL:-}" ]; then
  if [ -z "$DEVICE_IP" ]; then
    echo "ERROR: DEVICE_IP is not set - set DEVICE_IP to your HDHomeRun's address" >&2
    exit 1
  fi
  DEVICE_URL="http://$DEVICE_IP"
fi

# printf, not echo: a tuner-supplied DeviceID can contain backslash sequences
# (the sanitizer below keeps printable ASCII), and dash's echo expands \n, \033
# and \c, which would forge or truncate log lines.
log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# Boolean settings accept the spellings a YAML boolean or a person is likely to
# use, not just "1"/"0"; the Dockerfile healthcheck normalizes SERVE the same
# way. Anything else is a configuration error rather than a silent "off".
flag() { # flag VALUE -> 1|0, non-zero exit for anything else
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on|y) echo 1 ;;
    0|false|no|off|n) echo 0 ;;
    *) return 1 ;;
  esac
}
SERVE=$(flag "$SERVE") || { log "ERROR: SERVE must be 1 or 0 (also true/false, yes/no, on/off)"; exit 1; }
RUN_ONCE=$(flag "$RUN_ONCE") || { log "ERROR: RUN_ONCE must be 1 or 0 (also true/false, yes/no, on/off)"; exit 1; }

# Cleanup on stop. The long waits below (nap's sleep and the download) run the
# child in the background and `wait` on it: ash/dash run a trapped handler only
# after a *foreground* child exits, so a stop during those waits would otherwise
# burn the whole stop_grace_period and skip this cleanup. $kid is the child to
# stop, $tmp the download in progress and $ctmp the tag-count output (both
# empty when there is none).
kid=; tmp=; ctmp=; HTTPD_PID=
stop() {
  [ -n "$kid" ] && kill "$kid" 2>/dev/null
  # The web server is a child too; if it is not stopped, a supervisor that
  # TERMs only this script leaves it holding PORT, and the next start fails.
  [ -n "$HTTPD_PID" ] && kill "$HTTPD_PID" 2>/dev/null
  [ -n "$tmp" ] && rm -f "$tmp"
  [ -n "$ctmp" ] && rm -f "$ctmp"
  exit 143
}
trap stop HUP INT TERM

# The size cap is applied below to the decoded file, so it must be a plain
# positive number of bytes.
case "$MAX_FILESIZE" in
  ''|*[!0-9]*) echo "ERROR: MAX_FILESIZE must be a positive integer" >&2; exit 1 ;;
esac
[ "$MAX_FILESIZE" -gt 0 ] || { echo "ERROR: MAX_FILESIZE must be a positive integer" >&2; exit 1; }

# DeviceAuth goes to API_BASE in the query string, so it must be https.
# Plain http is allowed only for localhost (the test mock), with an optional
# numeric port and path.
# Userinfo is rejected outright: curl treats everything before '@' as
# credentials, so "http://127.0.0.1:999@attacker.example" would otherwise look
# like a localhost URL while the token is sent to attacker.example.
case "$API_BASE" in
  *@*) log "ERROR: API_BASE must not contain userinfo"; exit 1 ;;
esac
case "$API_BASE" in
  https://?*) ;;
  *)
    if ! printf '%s' "$API_BASE" | grep -Eq '^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/.*)?$'; then
      log "ERROR: API_BASE must start with https://"; exit 1
    fi
    ;;
esac

# Wait before the next try after a failed fetch: 15, 30, 60, 120, 240 min,
# capped at 6 h. $1 is the number of failures so far (1 or more).
retry_delay() {
  d=900; n=$1
  while [ "$n" -gt 1 ] && [ "$d" -lt 21600 ]; do d=$((d * 2)); n=$((n - 1)); done
  [ "$d" -gt 21600 ] && d=21600
  echo "$d"
}

# Sleep $1 seconds in short slices; restart httpd if it has died.
nap() {
  left=$1
  while [ "$left" -gt 0 ]; do
    n=60; [ "$left" -lt 60 ] && n=$left
    # Background + wait, so the TERM trap above runs at once (see its comment)
    sleep "$n" &
    kid=$!
    wait "$kid" 2>/dev/null
    kid=
    left=$((left - n))
    check_httpd
  done
}

fetch() {
  # The discover request also runs as a background child with its output in a
  # file, so the stop trap is not deferred until curl exits (a foreground
  # command substitution here would burn the whole stop_grace_period).
  tmp=$(mktemp "$TMP_DIR/guide.XXXXXX") || { log "ERROR: can't create temp file in $TMP_DIR"; return 1; }
  # The tuner is always on the LAN, so the proxy inherited from the host
  # (Docker CLI injects http_proxy/HTTP_PROXY) must not be used: a proxy cannot
  # reach 192.168.x.x, and the response carries the DeviceAuth token.
  curl -fsS --noproxy '*' --max-time 15 --max-filesize 1048576 "$DEVICE_URL/discover.json" -o "$tmp" &
  kid=$!
  if ! wait "$kid"; then
    kid=
    rm -f "$tmp"; tmp=
    log "ERROR: can't reach tuner at $DEVICE_URL"; return 1
  fi
  kid=
  info=$(cat "$tmp")
  rm -f "$tmp"; tmp=
  id=$(printf '%s' "$info" | jq -r '.DeviceID // empty')
  auth=$(printf '%s' "$info" | jq -r '.DeviceAuth // empty')
  [ -n "$auth" ] || { log "ERROR: no DeviceAuth in discover.json"; return 1; }
  # untrusted: printable ASCII only and short
  id=$(printf '%s' "$id" | LC_ALL=C tr -c ' -~' '?' | head -c 64)
  log "tuner DeviceID=$id, got DeviceAuth (${#auth} chars)"

  tmp=$(mktemp "$TMP_DIR/guide.XXXXXX") || { log "ERROR: can't create temp file in $TMP_DIR"; return 1; }
  # A stop/restart during the download must not leave a partial file behind
  # (it is 0600 and would otherwise sit in .tmp for up to a day). $tmp names
  # the download for the stop trap; the pipeline runs in the background so the
  # trap is not deferred until curl finishes.
  # --data-urlencode via -G: DeviceAuth can contain characters that need encoding.
  # Fed on stdin (name@-) so the token never appears in curl's argv, which
  # any user on the host can read via ps / /proc/<pid>/cmdline.
  # --max-filesize only bounds the transferred (compressed) bytes, so the
  # decoded body must also be capped as it is written: ulimit -f makes the
  # kernel refuse writes past the cap (curl then fails) instead of letting a
  # small gzip body expand to hundreds of GiB in the data volume first. The
  # exact decoded-size check below stays as the correctness gate.
  printf '%s' "$auth" | ( ulimit -f $((MAX_FILESIZE / 512 + 2)); exec curl -fsS --compressed --max-time 300 --max-filesize "$MAX_FILESIZE" -G "$API_BASE/api/xmltv" \
       --data-urlencode "DeviceAuth@-" -o "$tmp" ) &
  kid=$!
  if ! wait "$kid"; then
    kid=
    log "ERROR: XMLTV download failed"
    rm -f "$tmp"; tmp=
    return 1
  fi
  kid=
  # --max-filesize bounds the transfer (compressed/Content-Length) bytes only;
  # --compressed decodes gzip, so enforce the documented cap on what was
  # actually written. Without this a small gzip body expands without limit.
  sz=$(wc -c < "$tmp") || { log "ERROR: could not size the download, keeping old guide"; rm -f "$tmp"; return 1; }
  if [ "$sz" -gt "$MAX_FILESIZE" ]; then
    log "ERROR: XMLTV is $sz bytes, over MAX_FILESIZE=$MAX_FILESIZE, keeping old guide"
    rm -f "$tmp"; return 1
  fi

  # A complete file ends with </tv>; a download cut short does not. The closing
  # tag must be last, ignoring trailing whitespace: a tail that merely contains
  # </tv> followed by junk is not a complete guide, and treating it as one would
  # publish a broken file over a working guide. Check this BEFORE the tag-count
  # pass: a body with no '<' is one giant record to awk, which buffers it
  # (several times its size in RAM), so an incomplete download must be rejected
  # without ever reaching that pass.
  has_end=0
  tail -c 1024 "$tmp" | LC_ALL=C tr -d '[:space:]' | grep -q '</tv>$' && has_end=1
  if [ "$has_end" -eq 0 ]; then
    log "ERROR: response doesn't look like complete XMLTV, keeping old guide"
    # untrusted bytes: printable ASCII only, short
    head -c 300 "$tmp" | LC_ALL=C tr -c ' -~' '?'; echo
    rm -f "$tmp"; tmp=
    return 1
  fi
  # Counts are tags, not lines, so a one-line (minified) file counts right.
  # tr puts each tag on its own line so awk streams instead of buffering one
  # huge record. Even a body that does end in </tv> can hide a long run with
  # no '<', so the pass runs in a subshell with its address space capped
  # (ulimit -v, KiB): a pathological record then makes awk exit "out of
  # memory" into the fail-closed path below instead of buffering it and
  # OOM-killing the container. The pass is a background child with its output
  # in a file, so the stop trap is not deferred until awk finishes (see the
  # trap's comment). If it produces anything but three numbers the gate below
  # fails closed rather than falling through to an "Illegal number".
  ctmp=$(mktemp "$TMP_DIR/guide.counts.XXXXXX") || {
    log "ERROR: can't create temp file in $TMP_DIR"; rm -f "$tmp"; tmp=; return 1
  }
  (
    # shellcheck disable=SC3045 # not POSIX, but ash (image) and dash (tests) have it
    ulimit -v 65536 2>/dev/null || :
    tr '<' '\n' < "$tmp" |
      awk '/^tv[ >]/{t=1} /^channel[ >]/{c++} /^programme[ >]/{p++} END{print t+0, c+0, p+0}'
  ) > "$ctmp" &
  kid=$!
  if wait "$kid"; then
    counts=$(cat "$ctmp") || counts=""
  else
    counts=""
  fi
  kid=
  rm -f "$ctmp"; ctmp=
  # shellcheck disable=SC2086 # deliberate splitting into $1 $2 $3
  set -- $counts
  valid=0
  if [ $# -eq 3 ]; then
    case "$1$2$3" in *[!0-9]*) ;; *) valid=1 ;; esac
  fi
  if [ "$valid" = 0 ]; then
    log "ERROR: could not inspect download, keeping old guide"
    rm -f "$tmp"; tmp=; return 1
  fi
  has_tv=$1; chans=$2; progs=$3
  if [ "$has_tv" -eq 0 ] || [ "$progs" -eq 0 ]; then
    log "ERROR: response doesn't look like complete XMLTV, keeping old guide"
    # untrusted bytes: printable ASCII only, short
    head -c 300 "$tmp" | LC_ALL=C tr -c ' -~' '?'; echo
    rm -f "$tmp"; tmp=; return 1
  fi
  # mktemp makes 0600; the guide is public (served over HTTP) and must be readable by
  # other uids, e.g. a bind-mount inspected from the host
  chmod 0644 "$tmp" || { log "ERROR: could not chmod temp file, keeping old guide"; rm -f "$tmp"; return 1; }
  mv "$tmp" "$OUT" || { log "ERROR: could not publish $OUT, keeping old guide"; rm -f "$tmp"; return 1; }
  log "published $OUT ($(wc -c < "$OUT") bytes, $chans channels, $progs programmes)"
}

mkdir -p "$WWW_DIR" "$TMP_DIR" || { log "ERROR: can't create directories under $DATA_DIR"; exit 1; }
# A guide.xml left directly in DATA_DIR is moved into the served directory so
# the freshness check still sees it.
if [ -f "$DATA_DIR/guide.xml" ] && [ ! -e "$OUT" ]; then
  mv "$DATA_DIR/guide.xml" "$OUT" && log "moved legacy guide.xml into $WWW_DIR"
elif [ -f "$DATA_DIR/guide.xml" ]; then
  log "WARNING: legacy guide.xml in $DATA_DIR not moved: $OUT already exists, keeping it"
fi
# Drop temp files orphaned by a crash (older than a day; never a live fetch)
find "$TMP_DIR" -name 'guide.*' -mmin +1440 -exec rm -f {} + 2>/dev/null

if [ "$RUN_ONCE" = "1" ]; then
  fetch; exit $?
fi

# httpd runs as a background job (-f keeps it in the foreground of that job) so
# we know its PID and can restart it if it dies.
start_httpd() {
  $HTTPD -f -p "$PORT" -h "$WWW_DIR" &
  HTTPD_PID=$!
  sleep 1
  kill -0 "$HTTPD_PID" 2>/dev/null
}
check_httpd() {
  [ "$SERVE" = "1" ] || return 0
  kill -0 "$HTTPD_PID" 2>/dev/null && return 0
  log "WARNING: HTTP server stopped, restarting"
  start_httpd || log "ERROR: HTTP server did not restart, will try again"
}

if [ "$SERVE" = "1" ]; then
  # Alpine ships httpd in busybox-extras, not in the base busybox
  if command -v httpd >/dev/null 2>&1; then HTTPD="httpd"
  elif command -v busybox-extras >/dev/null 2>&1; then HTTPD="busybox-extras httpd"
  else HTTPD=""; fi
  if [ -n "$HTTPD" ] && start_httpd; then
    log "serving $WWW_DIR on :$PORT  ->  http://<host>:$PORT/guide.xml"
  else
    log "ERROR: could not start the HTTP server (is PORT $PORT free and above 1024?)"
    exit 1
  fi
fi

fails=0
while true; do
  # SiliconDust asks for randomized 20-28h between requests. An empty or
  # non-numeric delay would make nap return at once and spin (and check_httpd
  # never run), so fall back to the shortest sane wait.
  s=$(awk 'BEGIN{srand(); print int(72000 + rand()*28800)}') || s=72000
  case "$s" in ''|*[!0-9]*) s=72000 ;; esac
  # skip the fetch on restart if the file is fresher than 20h, but
  # subtract its age so the gap stays in the 20-28h window. A future mtime
  # (clock skew, restored volume) counts as stale: otherwise its negative
  # age would push the next fetch out by however far ahead it is.
  age=-1
  [ -s "$OUT" ] && age=$(( $(date +%s) - $(stat -c %Y "$OUT") ))
  if [ "$age" -ge 0 ] && [ "$age" -lt 72000 ]; then
    s=$(( s - age ))
    [ "$s" -ge 60 ] || s=60
    log "guide.xml is less than 20h old, next fetch in $s s"
  elif ! fetch; then
    fails=$((fails + 1)); r=$(retry_delay "$fails")
    log "retrying in $((r / 60)) min"; nap "$r"; continue
  else
    fails=0
  fi
  # Never sleep on a non-numeric or non-positive value.
  case "$s" in ''|*[!0-9]*) s=72000 ;; esac
  [ "$s" -ge 60 ] || s=60
  log "next fetch in $s s"
  nap "$s"
done
