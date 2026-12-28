# nginx with the dav and dav-ext modules for the webdav-compat CI job (design 9.3).
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update \
 && apt-get install -y --no-install-recommends nginx-light libnginx-mod-http-dav-ext openssl \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /srv/dav /srv/.tmp \
 && chown -R www-data:www-data /srv
COPY nginx.conf /etc/save-sync/nginx.conf
COPY entrypoint.sh /entrypoint.sh
USER www-data
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
