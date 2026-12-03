# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# sysbench for tests/bench.sh. Wolfi does not package it; 1.0.20 is the latest
# release (the tarball has no upstream checksum, so the hash pins what we saw).
ARG BASE_IMAGE=cgr.dev/chainguard/wolfi-base:latest@sha256:37b0731176b66bf79b928f00b7f0c650d18c633a862ac6b131eef58d2072e709
FROM ${BASE_IMAGE} AS build
ARG SYSBENCH_VERSION=1.0.20
ARG SYSBENCH_SHA256=e8ee79b1f399b2d167e6a90de52ccc90e52408f7ade1b9b7135727efe181347f
RUN apk add --no-cache autoconf automake bash build-base curl libaio-dev libtool luajit-dev mariadb-connector-c-dev pkgconf pkgconf-dev
RUN set -eux; \
    curl -fsSL -o /tmp/sb.tar.gz "https://github.com/akopytov/sysbench/archive/refs/tags/${SYSBENCH_VERSION}.tar.gz"; \
    echo "${SYSBENCH_SHA256}  /tmp/sb.tar.gz" | sha256sum -c -; \
    mkdir /src; tar -xzf /tmp/sb.tar.gz -C /src --strip-components=1; cd /src; \
    ./autogen.sh; \
    ./configure --prefix=/usr --with-mysql --without-pgsql --with-system-luajit; \
    make -j"$(nproc)"; make install DESTDIR=/out

FROM ${BASE_IMAGE}
RUN apk add --no-cache libaio luajit mariadb-connector-c
COPY --from=build /out/usr/ /usr/
ENTRYPOINT ["sysbench"]
