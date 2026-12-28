# Apache httpd with mod_dav_fs for the webdav-compat CI job (design 9.2).
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update \
 && apt-get install -y --no-install-recommends apache2 apache2-utils \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /srv/www/dav \
 && chown -R www-data:www-data /srv/www
COPY httpd.conf /etc/save-sync/httpd.conf
COPY entrypoint.sh /entrypoint.sh
# Runs as www-data from the start, so Apache never switches users.
USER www-data
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
