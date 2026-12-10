ARG BASE_IMAGE_VERSION=latest

FROM postgres:${BASE_IMAGE_VERSION}

ARG WAL_G_VERSION=v3.0.7/wal-g-pg-ubuntu-24.04-amd64

ENV POSTGRES_BACKUP_SOURCE_DB_HOST=""
ENV POSTGRES_BACKUP_SOURCE_DB_PORT=""
ENV POSTGRES_BACKUP_SOURCE_USER=""
ENV POSTGRES_BACKUP_SOURCE_PASSWORD=""
ENV POSTGRES_BACKUP_SOURCE_DB_NAME=""
ENV POSTGRES_BACKUP_AWS_ACCESS_KEY_ID=""
ENV POSTGRES_BACKUP_AWS_SECRET_ACCESS_KEY=""
ENV POSTGRES_BACKUP_AWS_DEFAULT_REGION=""
ENV POSTGRES_BACKUP_AWS_S3_BUCKET=""
ENV POSTGRES_BACKUP_AWS_S3_PATH=""
ENV POSTGRES_BACKUP_S3_ENDPOINT=""
ENV POSTGRES_BACKUP_S3_FORCE_PATH_STYLE=""
ENV POSTGRES_BACKUP_LIBSODIUM_KEY=""
ENV POSTGRES_BACKUP_LIBSODIUM_KEY_TRANSFORM=""

# A table instead of one ARG keeps the checksums in sync with postgres-wal-g;
# an unlisted version has no checksum and must fail the build.
COPY wal-g.sha256 /tmp/wal-g.sha256

RUN apt-get update --quiet && \
    apt-get install -y --no-install-recommends ca-certificates dos2unix gzip curl && \
    rm -rf /var/lib/apt/lists/* && \
    WAL_G_SHA256="$(awk -v v="${WAL_G_VERSION}" '$2 == v {print $1}' /tmp/wal-g.sha256)" && \
    if [ -z "$WAL_G_SHA256" ]; then echo "no SHA256 for WAL_G_VERSION=${WAL_G_VERSION} in wal-g.sha256" >&2; exit 1; fi && \
    curl -fsSL -o /usr/local/bin/wal-g "https://github.com/wal-g/wal-g/releases/download/${WAL_G_VERSION}" && \
    echo "${WAL_G_SHA256}  /usr/local/bin/wal-g" | sha256sum -c - && \
    chmod +x /usr/local/bin/wal-g && \
    rm /tmp/wal-g.sha256

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN dos2unix /usr/local/bin/entrypoint.sh && chmod +x /usr/local/bin/entrypoint.sh

VOLUME [ "/backup" ]

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]