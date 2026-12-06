# Alpine 3.24.4, pinned by digest. Bump the tag and the digest together
# (docker pull alpine:3.24; docker buildx imagetools inspect alpine:3.24).
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
# hadolint ignore=DL3018
# Package versions are not pinned; the base image is pinned instead.
RUN apk add --no-cache curl jq busybox-extras tzdata \
 && addgroup -g 10001 -S app \
 && adduser -u 10001 -S -D -H -G app -s /sbin/nologin app
COPY --chmod=0755 fetch-guide.sh entrypoint.sh /
VOLUME /data
# Unprivileged port (>1024), so httpd needs no root.
EXPOSE 8088
# One source for the default port: the healthcheck below reads it, and an
# override with `docker run -e PORT=...` reaches both it and the script.
ENV PORT=8088
# Healthy when httpd answers with the published guide. Not healthy until the
# first fetch has worked. With SERVE off there is no server to ask; SERVE is
# normalized exactly like fetch-guide.sh does (0/false/no/off/n = off), and the
# check then requires the published guide instead of passing unconditionally.
# curl --head asks for the headers only, never the up-to-256 MiB guide, and
# --noproxy keeps the loopback probe out of any HTTP proxy inherited from the
# host (a proxy would otherwise make a correctly serving container unhealthy).
# Exec form with an explicit shell: the check reads ${SERVE}, ${PORT} and
# ${DATA_DIR}.
HEALTHCHECK --interval=60s --timeout=5s --start-period=120s --retries=3 \
  CMD ["/bin/sh", "-c", "case \"$(printf '%s' \"${SERVE:-1}\" | tr '[:upper:]' '[:lower:]')\" in 0|false|no|off|n) test -s \"${DATA_DIR:-/data}/www/guide.xml\"; exit $? ;; esac; curl -fsS --noproxy '*' --head -o /dev/null \"http://127.0.0.1:${PORT}/guide.xml\""]
# Starts as root only to chown /data and then drops to the app user (busybox
# su); the ids come from the image, see entrypoint.sh.
ENTRYPOINT ["/entrypoint.sh"]
