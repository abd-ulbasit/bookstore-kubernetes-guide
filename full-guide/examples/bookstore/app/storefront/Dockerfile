# syntax=docker/dockerfile:1
# Static storefront on nginx, running as the unprivileged "nginx" user (UID 101).
# Built and referenced by chapters as: bookstore/storefront:dev

# nginx stable 1.30.9 on Alpine. The tag is the line to follow, the digest is the
# content that was scanned; Dependabot moves both together.
FROM nginx:1.30-alpine@sha256:f0727776f9401cbf050049551a438f4a5343b007220b14c9432af54a0bb9a849

# The storefront never calls curl, and the base image ships it with libcurl,
# which bring their own CVE stream. Nothing else depends on either: remove them.
RUN apk del --no-cache curl libcurl

# The base carries two findings whose fixes the nginx image had not picked up:
# busybox 1.37.0-r31 (CVE-2026-140044, HIGH, fixed in r32) and zlib 1.3.2-r1
# (CVE-2026-4738, CRITICAL, fixed in 1.4-r0). Take the fixed packages from
# Alpine. Delete this once the base image ships them.
RUN apk upgrade --no-cache busybox busybox-binsh ssl_client zlib

# Replace the default config with our unprivileged one (listens on :8080,
# all temp paths under /tmp so it works with readOnlyRootFilesystem in k8s).
COPY nginx.conf /etc/nginx/nginx.conf
COPY index.html /usr/share/nginx/html/index.html

# Pre-create the writable temp dirs and hand ownership to the nginx user so the
# container can run with USER nonroot and a read-only root filesystem.
RUN mkdir -p /tmp/client_body /tmp/proxy /tmp/fastcgi /tmp/uwsgi /tmp/scgi \
    && chown -R nginx:nginx /tmp/client_body /tmp/proxy /tmp/fastcgi /tmp/uwsgi /tmp/scgi /usr/share/nginx/html \
    && chmod -R 0770 /tmp/client_body /tmp/proxy /tmp/fastcgi /tmp/uwsgi /tmp/scgi

# UID 101 == the "nginx" user in the official alpine image.
USER 101
EXPOSE 8080
STOPSIGNAL SIGQUIT
CMD ["nginx", "-g", "daemon off;"]
