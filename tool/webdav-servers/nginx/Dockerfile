# nginx with the dav and dav-ext modules for the webdav-compat CI job (design 9.3).
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
# The base image is pinned by digest and the packages by a Debian snapshot
# and their versions, so the server version only changes with a commit.
COPY debian-snapshot.sources /etc/apt/sources.list.d/debian.sources
RUN apt-get -o Acquire::Check-Valid-Until=false update \
 && apt-get install -y --no-install-recommends \
      nginx-light=1.22.1-9+deb12u12 nginx=1.22.1-9+deb12u12 nginx-common=1.22.1-9+deb12u12 \
      libnginx-mod-http-dav-ext=1:3.0.0-3 openssl \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /srv/dav /srv/.tmp \
 && chown -R www-data:www-data /srv
COPY nginx.conf /etc/save-sync/nginx.conf
COPY entrypoint.sh /entrypoint.sh
USER www-data
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
