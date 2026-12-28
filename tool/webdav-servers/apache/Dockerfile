# Apache httpd with mod_dav_fs for the webdav-compat CI job (design 9.2).
FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
# The base image is pinned by digest and the packages by a Debian snapshot
# and their versions, so the server version only changes with a commit.
COPY debian-snapshot.sources /etc/apt/sources.list.d/debian.sources
RUN apt-get -o Acquire::Check-Valid-Until=false update \
 && apt-get install -y --no-install-recommends \
      apache2=2.4.72-1~deb12u1 apache2-utils=2.4.72-1~deb12u1 \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /srv/www/dav \
 && chown -R www-data:www-data /srv/www
COPY httpd.conf /etc/save-sync/httpd.conf
COPY entrypoint.sh /entrypoint.sh
# Runs as www-data from the start, so Apache never switches users.
USER www-data
ENTRYPOINT ["/bin/sh", "/entrypoint.sh"]
