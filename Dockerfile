# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# Percona Server for MySQL and Percona XtraBackup compiled from source on Wolfi.
# Building from source is what keeps the runtime small: the Debian packages
# hard-depend on curl, gnupg, perl, systemd, a telemetry agent and -dev headers.
ARG BASE_IMAGE=cgr.dev/chainguard/wolfi-base:latest@sha256:37b0731176b66bf79b928f00b7f0c650d18c633a862ac6b131eef58d2072e709

# SERIES picks patches/<series>/{common,server,xtrabackup}/ and the config/<series>/
# overlay; the versions must belong to it.
ARG SERIES=8.4
ARG PS_VERSION=8.4.13-13
ARG PS_SHA256=e69c12d5a59d528234a94df1e730691cba28cededf114c2c8ba3a67e1168ec9a
ARG PXB_VERSION=8.4.0-8
ARG PXB_SHA256=7a121e8c3f54b2c94d61f98f00bb5e09980c1dc56602d58dfa5eeeb7cabd08ca
ARG CURL_VERSION=8.23.0
ARG CURL_SHA256=e3de77cfa6367083c776a26647fc9f633b538c06c3baa73d931a252ac8f72b49

# baseline: x86-64-v2 / armv8-a. v3: x86-64-v3 / armv9-a. Only amd64 v3 refuses to start on an
# older CPU (build/isa-gate-x86-64-v3.c); arm64 v3 gets SIGILL below Neoverse N2/V2.
ARG UARCH=baseline
# on: profile-guided (MTR-trained) and LTO-linked server; off: plain -O2.
ARG PGO=on
ARG BUILD_JOBS=8
# Proof builds pass NINJA_ARGS="-k 0" to collect every compile error in one run.
ARG NINJA_ARGS=

# --- sources ---
# The Percona tarballs, fetched once on the build platform. CI builds this
# stage for both platforms and hands it to every job as a named context, since
# downloads.percona.com takes 9-12 minutes per tarball.
FROM --platform=$BUILDPLATFORM ${BASE_IMAGE} AS fetch
ARG PS_VERSION PS_SHA256 PXB_VERSION PXB_SHA256
RUN set -eux; \
    apk add --no-cache curl; \
    mkdir /dl; \
    ps="${PS_VERSION%.*}"; pxb="${PXB_VERSION%.*}"; \
    curl -fsSL --retry 5 --retry-all-errors -o /dl/ps.tar.gz \
      "https://downloads.percona.com/downloads/Percona-Server-${ps}/Percona-Server-${PS_VERSION}/source/tarball/percona-server-${PS_VERSION}.tar.gz"; \
    curl -fsSL --retry 5 --retry-all-errors -o /dl/pxb.tar.gz \
      "https://downloads.percona.com/downloads/Percona-XtraBackup-${pxb}/Percona-XtraBackup-${PXB_VERSION}/source/tarball/percona-xtrabackup-${PXB_VERSION}.tar.gz"; \
    printf '%s  %s\n' "${PS_SHA256}" /dl/ps.tar.gz "${PXB_SHA256}" /dl/pxb.tar.gz | sha256sum -c -
FROM scratch AS sources
COPY --from=fetch /dl/ /dl/

# --- toolchain ---
# build/toolchain.txt lists the packages. TOOLCHAIN_LOCK, when set, is the
# resolved "name=version" set of every package that list installs (CI's
# ci/toolchain-lock.sh): a PGO profile and the build that uses it run in
# separate CI jobs, and GCC rejects a profile from another compiler release.
FROM ${BASE_IMAGE} AS toolchain
ARG TOOLCHAIN_LOCK=
RUN --mount=type=bind,source=build/toolchain.txt,target=/tmp/toolchain.txt \
    set -eu; \
    if [ -n "${TOOLCHAIN_LOCK}" ]; then pkgs="${TOOLCHAIN_LOCK}"; else pkgs="$(grep -v '^#' /tmp/toolchain.txt)"; fi; \
    apk add --no-cache $pkgs; \
    gcc -v 2>&1 | tail -1 > /etc/compiler-release; cat /etc/compiler-release
# build/ is bind-mounted into the steps that use it, so editing a script does
# not invalidate the source downloads.

# --- libcurl ---
# Wolfi's libcurl links libldap (on a second OpenSSL), Kerberos, Heimdal, SASL,
# libpsl and libidn2. The keyring_vault/OIDC plugins and xbcloud only speak
# HTTPS, so they get a static HTTPS-only libcurl on the same OpenSSL instead,
# and no libcurl.so reaches the runtime. The bundled copies are older
# (server 8.14.1, XtraBackup 8.6.0).
FROM toolchain AS curl-build
ARG CURL_VERSION CURL_SHA256
RUN --mount=type=bind,source=build,target=/usr/local/lib/build \
    set -eux; \
    curl -fsSL -o /tmp/curl.tar.gz "https://curl.se/download/curl-${CURL_VERSION}.tar.gz"; \
    echo "${CURL_SHA256}  /tmp/curl.tar.gz" | sha256sum -c -; \
    mkdir /src; tar -xzf /tmp/curl.tar.gz -C /src --strip-components=1; rm /tmp/curl.tar.gz; \
    . /usr/local/lib/build/flags.sh baseline; \
    cd /src; \
    CPPFLAGS="$FORTIFY_FLAGS" ./configure --prefix=/opt/curl --disable-shared --enable-static --with-pic \
      --with-openssl --with-zlib --without-zstd --without-brotli \
      --without-libpsl --without-libidn2 --without-nghttp2 --without-nghttp3 --without-ngtcp2 \
      --without-libssh2 --without-librtmp --without-gssapi --disable-ldap --disable-ldaps \
      --disable-ftp --disable-file --disable-dict --disable-telnet --disable-tftp --disable-pop3 \
      --disable-imap --disable-smb --disable-smtp --disable-gopher --disable-mqtt --disable-rtsp \
      --disable-ipfs --disable-manual --disable-docs \
      --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt; \
    make -j"$(nproc)"; make install; \
    # cmake/curl.cmake links only the one file it finds under WITH_CURL, and
    # uses it as a build dependency. An implicit GNU ld script in its place
    # pulls in the archive together with what the archive needs, in order.
    mv /opt/curl/lib/libcurl.a /opt/curl/lib/libcurl-static.a; \
    echo 'INPUT(/opt/curl/lib/libcurl-static.a -lssl -lcrypto -lz)' > /opt/curl/lib/libcurl.a; \
    rm -f /opt/curl/lib/libcurl.la


# --- Percona Server ---
FROM toolchain AS server-src
ARG SERIES PS_VERSION PS_SHA256
COPY --from=curl-build /opt/curl /opt/curl
RUN --mount=type=bind,from=sources,source=/dl,target=/dl \
    set -eux; \
    series="${PS_VERSION%.*}"; [ "$series" = "$SERIES" ]; \
    echo "${PS_SHA256}  /dl/ps.tar.gz" | sha256sum -c -; \
    mkdir /src; tar -xzf /dl/ps.tar.gz -C /src --strip-components=1
RUN --mount=type=bind,source=patches/${SERIES},target=/patches \
    set -eux; for p in /patches/common/*.patch /patches/server/*.patch; do \
      [ ! -e "$p" ] || patch -d /src -p1 --batch --forward --fuzz=0 --no-backup-if-mismatch < "$p"; \
    done

# sysbench for the OLTP part of the PGO training (PGO_TRAIN=oltp); Wolfi does
# not package it. Same pin as tests/bench/Dockerfile.
FROM ${BASE_IMAGE} AS sysbench-build
ARG SYSBENCH_VERSION=1.0.20
ARG SYSBENCH_SHA256=e8ee79b1f399b2d167e6a90de52ccc90e52408f7ade1b9b7135727efe181347f
RUN apk add --no-cache autoconf automake bash build-base curl libaio-dev libtool luajit-dev mariadb-connector-c-dev pkgconf pkgconf-dev
RUN set -eux; \
    curl -fsSL -o /tmp/sb.tar.gz "https://github.com/akopytov/sysbench/archive/refs/tags/${SYSBENCH_VERSION}.tar.gz"; \
    echo "${SYSBENCH_SHA256}  /tmp/sb.tar.gz" | sha256sum -c -; \
    mkdir /src; tar -xzf /tmp/sb.tar.gz -C /src --strip-components=1; cd /src; \
    ./autogen.sh; ./configure --prefix=/usr --with-mysql --without-pgsql --with-system-luajit; \
    make -j"$(nproc)"; make install DESTDIR=/out

# PGO=on: an instrumented build runs the MTR suites Percona trains its own
# packages on (build/pgo-train.sh), offline, and the server is rebuilt from
# that profile with LTO. Every published image is PGO: without it the server is
# ~20% slower than Percona's own (PGO+LTO) packages. PGO=off skips both stages
# for quick local iteration only.
FROM server-src AS pgo-train
ARG SERIES UARCH BUILD_JOBS TARGETARCH
# What MTR tests shell out to; the NUMA policy warnings a sandbox causes are
# switched off in pgo-train.sh, or every test fails its error-log check.
RUN apk add --no-cache libcap-utils openssl-4.0 perl-json
# Only the files each step reads are mounted, so editing another build/ script
# does not rerun the instrumented build or the training.
RUN --mount=type=cache,id=ccache-ps-${SERIES}-${TARGETARCH}-${UARCH},target=/root/.cache/ccache \
    --mount=type=bind,source=build/flags.sh,target=/usr/local/lib/build/flags.sh \
    --mount=type=bind,source=build/server-cmake.sh,target=/usr/local/lib/build/server-cmake.sh \
    --mount=type=bind,source=build/isa-gate-x86-64-v3.c,target=/usr/local/lib/build/isa-gate-x86-64-v3.c \
    set -eux; \
    sh /usr/local/lib/build/server-cmake.sh "${UARCH}" generate; \
    cmake --build /build -j"${BUILD_JOBS}"
RUN --network=none --mount=type=tmpfs,target=/mtr \
    --mount=type=bind,source=build/pgo-train.sh,target=/pgo-train.sh \
    MTR_PARALLEL="${BUILD_JOBS}" sh /pgo-train.sh
# PGO_TRAIN=oltp (default) adds a sysbench OLTP run (build/pgo-oltp.sh) to the
# MTR profile: +5-10% on sysbench OLTP, +3% on untrained point/range selects;
# mtr is Percona's own training set alone.
ARG PGO_TRAIN=oltp
RUN apk add --no-cache libaio luajit mariadb-connector-c
COPY --from=sysbench-build /out/usr/ /usr/
RUN --network=none --mount=type=tmpfs,target=/mtr \
    --mount=type=bind,source=build/pgo-oltp.sh,target=/pgo-oltp.sh \
    --mount=type=bind,source=config,target=/cnf \
    set -eu; [ "${PGO_TRAIN}" = mtr ] || SERIES="${SERIES}" sh /pgo-oltp.sh

# Only the profile leaves the training stage; CI pushes this stage as an image
# and the build that uses it gets it back as the named context pgo-data.
FROM scratch AS pgo-on
COPY --from=pgo-train /pgo/ /pgo/
COPY --from=pgo-train /etc/compiler-release /pgo/.compiler-release
FROM ${BASE_IMAGE} AS pgo-off
RUN mkdir /pgo
FROM pgo-${PGO} AS pgo-data

FROM server-src AS server-build
ARG SERIES UARCH PGO BUILD_JOBS NINJA_ARGS TARGETARCH
COPY --from=pgo-data /pgo /pgo
RUN --mount=type=cache,id=ccache-ps-${SERIES}-${TARGETARCH}-${UARCH},target=/root/.cache/ccache \
    --mount=type=bind,source=build,target=/usr/local/lib/build \
    set -eux; \
    case "${PGO}" in on) mode=use ;; off) mode=off ;; *) echo "PGO must be on or off" >&2; exit 1 ;; esac; \
    if [ "$mode" = use ] && ! cmp -s /pgo/.compiler-release /etc/compiler-release; then \
      echo "PGO profile from another compiler: $(cat /pgo/.compiler-release) vs $(cat /etc/compiler-release)" >&2; exit 1; \
    fi; \
    sh /usr/local/lib/build/server-cmake.sh "${UARCH}" "$mode"; \
    cmake --build /build -j"${BUILD_JOBS}" -- ${NINJA_ARGS}; \
    DESTDIR=/stage cmake --install /build; \
    ccache -s
RUN --mount=type=bind,source=build,target=/usr/local/lib/build \
    UARCH="${UARCH}" sh /usr/local/lib/build/stage.sh /stage server

# --- Percona XtraBackup ---
FROM toolchain AS xtrabackup-build
ARG SERIES PXB_VERSION PXB_SHA256 UARCH BUILD_JOBS NINJA_ARGS TARGETARCH
COPY --from=curl-build /opt/curl /opt/curl
RUN --mount=type=bind,from=sources,source=/dl,target=/dl \
    set -eux; \
    series="${PXB_VERSION%.*}"; [ "$series" = "$SERIES" ]; \
    echo "${PXB_SHA256}  /dl/pxb.tar.gz" | sha256sum -c -; \
    mkdir /src; tar -xzf /dl/pxb.tar.gz -C /src --strip-components=1
RUN --mount=type=bind,source=patches/${SERIES},target=/patches \
    set -eux; for p in /patches/common/*.patch /patches/xtrabackup/*.patch; do \
      [ ! -e "$p" ] || patch -d /src -p1 --batch --forward --fuzz=0 --no-backup-if-mismatch < "$p"; \
    done
# xtrabackup_release does not add the NDEBUG and _FORTIFY_SOURCE the server
# tree gets from MySQL's cmake, so the release flags carry them.
# XtraBackup is I/O- and compression-bound: it is always built baseline and
# shared by the baseline and -v3 images of a series.
RUN --mount=type=cache,id=ccache-pxb-${SERIES}-${TARGETARCH},target=/root/.cache/ccache \
    --mount=type=bind,source=build,target=/usr/local/lib/build \
    set -eux; \
    . /usr/local/lib/build/flags.sh baseline; \
    # keyring_kms includes curl/curl.h without the include dir curl.cmake found.
    export CPATH=/opt/curl/include; \
    cmake -S /src -B /build -G Ninja \
      -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
      -DBUILD_CONFIG=xtrabackup_release -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG $FORTIFY_FLAGS" -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG $FORTIFY_FLAGS" \
      -DCMAKE_INSTALL_PREFIX=/usr \
      -DINSTALL_PLUGINDIR=lib/xtrabackup/plugin -DINSTALL_MYSQLTESTDIR= \
      -DWITH_MAN_PAGES=OFF -DMINIMAL_RELWITHDEBINFO=OFF \
      -DMYSQL_UNIX_ADDR=/var/run/mysqld/mysqld.sock \
      -DWITH_SSL=system -DWITH_ZLIB=system -DWITH_ZSTD=system -DWITH_PROTOBUF=bundled \
      -DWITH_CURL=/opt/curl \
      -DDOWNLOAD_BOOST=1 -DWITH_BOOST=/boost \
      -DWITH_AUTHENTICATION_LDAP=OFF -DWITH_AUTHENTICATION_KERBEROS=OFF \
      -DWITH_AUTHENTICATION_WEBAUTHN=OFF -DWITH_AUTHENTICATION_CLIENT_PLUGINS=OFF \
      -DWITH_FIDO=none; \
    cmake --build /build -j"${BUILD_JOBS}" -- ${NINJA_ARGS}; \
    DESTDIR=/stage cmake --install /build; \
    ccache -s
RUN --mount=type=bind,source=build,target=/usr/local/lib/build sh /usr/local/lib/build/stage.sh /stage xtrabackup

# What the runtime takes from each compile; CI pushes these as images and
# assembles the runtime from them as named contexts.
FROM scratch AS server-out
COPY --from=server-build /stage/root/ /stage/root/
COPY --from=server-build /stage/runtime-deps /stage/runtime-deps
FROM scratch AS xtrabackup-out
COPY --from=xtrabackup-build /stage/root/ /stage/root/
COPY --from=xtrabackup-build /stage/runtime-deps /stage/runtime-deps

# --- runtime ---
FROM ${BASE_IMAGE} AS runtime
ARG SERIES PS_VERSION PXB_VERSION UARCH PGO

LABEL org.opencontainers.image.title="mysql-percona" \
      org.opencontainers.image.description="Percona Server for MySQL compiled from source on Wolfi, XtraBackup included, auto TLS, Docker-secrets support, unprivileged mysql user." \
      org.opencontainers.image.url="https://hub.docker.com/r/lotuswebagency/mysql-percona" \
      org.opencontainers.image.source="https://github.com/LotusWebAgency/mysql-percona" \
      org.opencontainers.image.vendor="Lotus Web Agency" \
      org.opencontainers.image.authors="Vasilii Dementev https://vasiliidementev.com" \
      org.opencontainers.image.licenses="MIT AND GPL-2.0-only" \
      com.lotuswebagency.percona-server="${PS_VERSION}" \
      com.lotuswebagency.percona-xtrabackup="${PXB_VERSION}" \
      com.lotuswebagency.uarch="${UARCH}" \
      com.lotuswebagency.pgo="${PGO}"

COPY --from=server-out /stage/runtime-deps /tmp/deps/server
COPY --from=xtrabackup-out /stage/runtime-deps /tmp/deps/xtrabackup
# Shared libraries come from the scan of what the binaries actually link
# (build/stage.sh); the rest is what the entrypoint and the healthcheck run.
RUN set -eux; \
    apk add --no-cache $(cat /tmp/deps/server /tmp/deps/xtrabackup | sort -u) \
      bash openssl-4.0 tzdata xz zstd lz4; \
    rm -rf /tmp/deps; \
    addgroup -S -g 1001 mysql; \
    adduser -S -D -H -u 1001 -G mysql -h /var/lib/mysql -s /sbin/nologin -g "Default Application User" mysql

COPY --from=server-out /stage/root/ /
COPY --from=xtrabackup-out /stage/root/ /

RUN set -eux; \
    # Busybox applets with no job in a database container: network tools, and
    # the login, privilege, namespace and kernel ones. adduser/addgroup stay
    # for derived images.
    for a in arping dnsdomainname microcom netstat ping ping6 traceroute traceroute6 tunctl vconfig wget nc telnet ftpget ftpput \
             su login getty passwd chpasswd cryptpw mkpasswd vlock add-shell remove-shell \
             chroot pivot_root nsenter setpriv mknod sysctl adjtimex beep setserial rdev; do \
      rm -f "/bin/$a" "/usr/bin/$a" "/sbin/$a" "/usr/sbin/$a"; \
    done; \
    find / -xdev -type f -perm /6000 -exec chmod a-s '{}' +; \
    install -d -m 0755 -o root -g root /etc/mysql /etc/mysql/conf.d /etc/my.cnf.d; \
    install -d -m 0755 -o mysql -g mysql /var/lib/mysql; \
    install -d -m 0750 -o mysql -g mysql \
      /var/log/mysql /var/run/mysqld /var/lib/mysql-files /docker-entrypoint-initdb.d \
      /docker-entrypoint-always.d /tmp-replica /backup /etc/mysql/ssl /etc/mysql/env.d; \
    # /etc/my.cnf.d is where percona/percona-server reads extra config; env.d
    # (the entrypoint's) stays last.
    printf '%s\n' \
      '!includedir /etc/mysql/mysql.conf.d/' \
      '!includedir /etc/mysql/conf.d/' \
      '!includedir /etc/my.cnf.d/' \
      '!includedir /etc/mysql/env.d/' > /etc/my.cnf; \
    chmod 0644 /etc/my.cnf; \
    mysqld --no-defaults --version; xtrabackup --no-defaults --version

ENV LANG=C.UTF-8

# Shared settings plus the series overlay; a series may have no overlay.
RUN --mount=type=bind,source=config,target=/tmp/config \
    set -eux; \
    install -d -m 0755 /etc/mysql/mysql.conf.d; \
    for f in /tmp/config/common/*.cnf /tmp/config/"${SERIES}"/*.cnf; do \
      [ ! -e "$f" ] || install -m 0644 -o root -g root "$f" /etc/mysql/mysql.conf.d/; \
    done
COPY --chown=root:root --chmod=0755 rootfs/usr/local/bin/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN ln -s /usr/local/bin/docker-entrypoint.sh /docker-entrypoint.sh

VOLUME ["/var/lib/mysql"]

# An authenticated statement, not `mysqladmin ping`: ping exits 0 on
# ER_ACCESS_DENIED. 'ping'@'localhost' authenticates by the socket's OS user
# (auth_socket), which ignores the password; 'pong' is only for a
# super_read_only standby whose datadir still has the older password account.
HEALTHCHECK --start-interval=15s --interval=10s --timeout=3s --start-period=60s --retries=3 \
    CMD MYSQL_PWD=pong mysql --protocol=socket --user=ping --connect-timeout=1 \
        --batch --skip-column-names --execute='SELECT 1' >/dev/null 2>&1

# Numeric, so Kubernetes runAsNonRoot can verify it without a runAsUser.
USER 1001:1001
EXPOSE 3306
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["mysqld"]
