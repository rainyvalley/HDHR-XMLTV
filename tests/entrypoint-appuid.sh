#!/bin/sh
# entrypoint.sh must derive the app uid/gid from the image's `app` user instead
# of hardcoding 10001: if the Dockerfile uid/gid changes and only one side is
# updated, chown targets a stale owner while the fetcher runs as the new uid,
# so `mkdir -p` under /data fails and the container exits on startup.
# A PATH shim answers `id` for a fake app user and records chown/su, so no root
# or container is needed.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
rc=0
fail() { echo "FAIL: $*"; rc=1; }

D=$(mktemp -d); mkdir "$D/bin" "$D/data"
cat > "$D/bin/id" <<'EOF'
#!/bin/sh
case "$*" in
  "-u") echo 0 ;;
  "-u app") echo 4242 ;;
  "-g app") echo 4343 ;;
  *) echo "unexpected id args: $*" >&2; exit 1 ;;
esac
EOF
cat > "$D/bin/chown" <<EOF
#!/bin/sh
printf 'chown %s\n' "\$*" >> "$D/calls"
EOF
cat > "$D/bin/su" <<EOF
#!/bin/sh
printf 'su %s\n' "\$*" >> "$D/calls"
EOF
chmod +x "$D/bin/id" "$D/bin/chown" "$D/bin/su"

out=$(PATH="$D/bin:$PATH" DEVICE_URL=http://192.0.2.50 DATA_DIR="$D/data" sh "$ROOT/entrypoint.sh" 2>&1) \
  || fail "entrypoint failed: $out"
grep -q "chown -R 4242:4343 $D/data" "$D/calls" 2>/dev/null \
  || fail "DATA_DIR not chowned to the derived app ids: $(cat "$D/calls" 2>/dev/null)"
grep -q 'su -s /bin/sh app -c exec /fetch-guide.sh' "$D/calls" 2>/dev/null \
  || fail "did not drop to app via su: $(cat "$D/calls" 2>/dev/null)"
grep -q '10001' "$D/calls" 2>/dev/null && fail "hardcoded uid/gid still used: $(cat "$D/calls")"
printf '%s' "$out" | grep -q 'ERROR' && fail "unexpected error: $out"
rm -rf "$D"

# A missing app user must fail before any chown rather than chown to an empty
# uid. (A truncated Dockerfile is a build error; this is defence in depth.)
D=$(mktemp -d); mkdir "$D/bin" "$D/data"
cat > "$D/bin/id" <<'EOF'
#!/bin/sh
case "$*" in
  "-u") echo 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$D/bin/id"
out=$(PATH="$D/bin:$PATH" DEVICE_URL=http://192.0.2.50 DATA_DIR="$D/data" sh "$ROOT/entrypoint.sh" 2>&1) \
  && fail "entrypoint succeeded without an app user"
printf '%s' "$out" | grep -q 'no app user' || fail "missing app user not reported: $out"
rm -rf "$D"

# A chown failure must name the directory and the host-side fixes. The usual
# cause is a missing CAP_DAC_OVERRIDE (a ./data owned by another uid that is
# not world-readable), so the message must not leave the operator guessing.
D=$(mktemp -d); mkdir "$D/bin" "$D/data"
cat > "$D/bin/id" <<'EOF'
#!/bin/sh
case "$*" in
  "-u") echo 0 ;;
  "-u app") echo 4242 ;;
  "-g app") echo 4343 ;;
  *) exit 1 ;;
esac
EOF
cat > "$D/bin/chown" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$D/bin/id" "$D/bin/chown"
out=$(PATH="$D/bin:$PATH" DEVICE_URL=http://192.0.2.50 DATA_DIR="$D/data" sh "$ROOT/entrypoint.sh" 2>&1) \
  && fail "entrypoint succeeded although chown failed"
printf '%s' "$out" | grep -q "can't chown $D/data" || fail "chown failure not reported: $out"
printf '%s' "$out" | grep -q 'CAP_DAC_OVERRIDE' || fail "chown failure does not name the capability: $out"
printf '%s' "$out" | grep -q 'chmod o+rx' || fail "chown failure has no host-side fix: $out"
rm -rf "$D"

[ $rc -eq 0 ] && echo "entrypoint-appuid OK"
exit $rc
