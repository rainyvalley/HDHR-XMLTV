#!/bin/sh
# DeviceAuth must reach the API (the mock answers 403 otherwise) without ever
# appearing on a curl command line, where ps / /proc/<pid>/cmdline expose it.
# A curl shim on PATH records every argv and then runs the real curl.
# Needs MOCK_URL pointing at a running tests/mock_server.py.
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
require_mock
REAL_CURL="$(command -v curl)" || { echo "curl not found"; exit 1; }
TOKEN="$(curl -fsS "$MOCK_URL/discover.json" | jq -r .DeviceAuth)"
[ -n "$TOKEN" ] || { echo "mock server returned no DeviceAuth"; exit 1; }

W=$(mktemp -d)
mkdir "$W/bin" "$W/data"
cat > "$W/bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$W/argv"
exec "$REAL_CURL" "\$@"
EOF
chmod +x "$W/bin/curl"

out=$(run_fetch "$W/data" "" "" "PATH=$W/bin:$PATH") || {
  echo "fetch failed (DeviceAuth not delivered to the API?)"; echo "$out"; rc=1
}
grep -q '<programme' "$W/data/www/guide.xml" 2>/dev/null || { echo "no guide published"; rc=1; }
# The raw token and its percent-encoded spelling are the same credential:
# neither may reach curl's argv or the fetcher's log/stdout/stderr.
ENC=$(jq -rn --arg v "$TOKEN" '$v|@uri')
for needle in "$TOKEN" "$ENC"; do
  if grep -qF "$needle" "$W/argv"; then
    echo "DeviceAuth leaked into curl argv:"; cat "$W/argv"; rc=1
  fi
  if printf '%s' "$out" | grep -qF "$needle"; then
    echo "DeviceAuth leaked into fetch output"; rc=1
  fi
done
rm -rf "$W"
exit $rc
