ARG BASE_IMAGE_VERSION=18

FROM postgres:${BASE_IMAGE_VERSION}

ARG WALG_VERSION=v3.0.7
ARG WALG_SHA256=acf0d27eb67c94fcb31b8bb51200c514aba90fdd66196234b14d2879cea85998

RUN apt-get update --quiet && \
    apt-get install -y --no-install-recommends ca-certificates curl file gzip openssl && \
    rm -rf /var/lib/apt/lists/*

RUN curl -fsSL -o /tmp/wal-g \
        "https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-ubuntu-24.04-amd64" && \
    echo "${WALG_SHA256}  /tmp/wal-g" | sha256sum -c - && \
    install -m 0755 /tmp/wal-g /usr/local/bin/wal-g && \
    rm /tmp/wal-g

COPY walg-spike.sh /usr/local/bin/walg-spike.sh

ENTRYPOINT ["/usr/local/bin/walg-spike.sh"]
