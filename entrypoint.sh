#!/bin/sh
# Container entrypoint. Started as root (the default), fix ownership of the
# data volume, then drop to the unprivileged app user. Started as any other uid (compose
# `user:` / docker run --user), just run the fetcher as that uid.
DATA_DIR="${DATA_DIR:-/data}"
# README documents this default for both compose and a plain `docker run`;
# compose also passes it, but a plain run only gets it here.
export TZ="${TZ:-America/Los_Angeles}"
# Fail fast, before any chown/privilege drop. DEVICE_URL is an alternative.
if [ -z "${DEVICE_IP:-}" ] && [ -z "${DEVICE_URL:-}" ]; then
  echo "ERROR: DEVICE_IP is not set - set DEVICE_IP to your HDHomeRun's address" >&2
  exit 1
fi

if [ "$(id -u)" = "0" ]; then
  # Derive the app account's ids from the image instead of repeating the
  # Dockerfile's literals: a uid/gid change there must not make this chown the
  # volume to a stale owner while the fetcher runs as the new one.
  APP_UID=$(id -u app) || { echo "ERROR: no app user in this image" >&2; exit 1; }
  APP_GID=$(id -g app) || { echo "ERROR: no app group in this image" >&2; exit 1; }
  mkdir -p "$DATA_DIR" || exit 1
  chown -R "$APP_UID:$APP_GID" "$DATA_DIR" || {
    echo "ERROR: can't chown $DATA_DIR" >&2
    echo "The init process needs CAP_DAC_OVERRIDE (docker-compose.yml grants it)" >&2
    echo "to chown a directory it cannot read. Alternatively, on the host run:" >&2
    echo "  chown -R $APP_UID:$APP_GID <data dir> && chmod o+rx <data dir>" >&2
    echo "or run the container as the directory's owner with user: \"<uid>:<gid>\"." >&2
    exit 1
  }
  # busybox su (no setpriv uid switch / su-exec in the image); the app user has
  # a nologin shell, so name a shell explicitly. Environment is preserved.
  exec su -s /bin/sh app -c "exec /fetch-guide.sh"
fi
exec /fetch-guide.sh "$@"
