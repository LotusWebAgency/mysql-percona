#!/bin/sh
# server-cmake.sh UARCH PGO [extra cmake args]
# Configures /src into /build. PGO is off, generate (instrumented, profile data
# to /pgo) or use (PGO from /pgo, which turns on LTO). The generate and use
# builds must share every other option: GCC rejects a profile whose functions
# no longer match (-Wcoverage-mismatch is an error by default).
set -eu
uarch="$1"; pgo="$2"; shift 2
here="$(dirname "$0")"
. "$here/flags.sh" "$uarch"
# keyring_kms includes curl/curl.h without the include dir curl.cmake found.
export CPATH=/opt/curl/include

exe_ldflags="$LDFLAGS"
if [ "$(uname -m):$uarch" = x86_64:v3 ]; then
  mkdir -p /opt/isa-gate
  ( . "$here/flags.sh" baseline; $CC $CFLAGS -O2 -fPIE -c "$here/isa-gate-x86-64-v3.c" -o /opt/isa-gate/isa-gate.o )
  exe_ldflags="$exe_ldflags /opt/isa-gate/isa-gate.o"
fi

case "$pgo" in
  off) pgo_args="" ;;
  generate) pgo_args="-DFPROFILE_GENERATE=ON -DFPROFILE_DIR=/pgo" ;;
  use) pgo_args="-DFPROFILE_USE=ON -DFPROFILE_DIR=/pgo -DWITH_LTO=ON -DCMAKE_PROJECT_INCLUDE=$here/lto-pools.cmake -DCMAKE_JOB_POOL_LINK=lto" ;;
  *) echo "server-cmake.sh: PGO must be off, generate or use" >&2; exit 1 ;;
esac

# -O3 over Oracle's and Percona's -O2: +6.5-11% sysbench TPS on the PGO build,
# and MTR fails the same tests as -O2 bar two that expect a stack overrun on
# 4000-deep queries and now get a later, clean error (2026-11-29). With -O3
# one bundled protobuf function's counters differ between the generate and use
# builds; the warning keeps the build going, GCC just skips that profile.
opt_flags="$FORTIFY_FLAGS -Wno-error=coverage-mismatch"

# shellcheck disable=SC2086
cmake -S /src -B /build -G Ninja \
  -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
  -DCMAKE_EXE_LINKER_FLAGS="$exe_ldflags" \
  -DBUILD_CONFIG=mysql_release -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS_RELEASE="-O3 $opt_flags" -DCMAKE_CXX_FLAGS_RELEASE="-O3 $opt_flags" \
  -DCOMPILATION_COMMENT="lotuswebagency/mysql-percona" \
  -DCMAKE_INSTALL_PREFIX=/usr \
  -DINSTALL_BINDIR=bin -DINSTALL_SBINDIR=sbin -DINSTALL_LIBDIR=lib \
  -DINSTALL_PRIV_LIBDIR=lib/mysql/private -DINSTALL_PLUGINDIR=lib/mysql/plugin \
  -DINSTALL_MYSQLSHAREDIR=share/mysql -DINSTALL_SUPPORTFILESDIR=share/mysql/support-files \
  -DINSTALL_INCLUDEDIR=include/mysql -DINSTALL_DOCDIR=share/doc/mysql \
  -DINSTALL_DOCREADMEDIR=share/doc/mysql -DINSTALL_MANDIR=share/man \
  -DINSTALL_MYSQLTESTDIR= \
  -DSYSCONFDIR=/etc -DMYSQL_DATADIR=/var/lib/mysql \
  -DMYSQL_UNIX_ADDR=/var/run/mysqld/mysqld.sock \
  -DWITH_PACKAGE_FLAGS=OFF -DWITH_SYSTEMD=OFF \
  -DWITH_SSL=system -DWITH_ZLIB=system -DWITH_ZSTD=system -DWITH_LZ4=system \
  -DWITH_CURL=/opt/curl \
  -DWITH_PROTOBUF=bundled -DWITH_ICU=bundled -DWITH_EDITLINE=bundled \
  -DWITH_LIBEVENT=bundled -DWITH_RAPIDJSON=bundled \
  -DWITH_NUMA=ON -DWITH_JEMALLOC=ON \
  -DWITH_ROUTER=OFF -DWITH_UNIT_TESTS=OFF -DWITH_NDB=OFF -DWITH_NDBCLUSTER_STORAGE_ENGINE=OFF \
  -DWITH_ROCKSDB=OFF -DWITHOUT_ROCKSDB=ON \
  -DWITH_AUTHENTICATION_LDAP=OFF -DWITH_PERCONA_AUTHENTICATION_LDAP=OFF \
  -DWITH_AUTHENTICATION_KERBEROS=OFF -DWITH_AUTHENTICATION_WEBAUTHN=OFF \
  -DWITH_AUTHENTICATION_CLIENT_PLUGINS=OFF -DWITH_FIDO=none -DWITH_PAM=OFF \
  -DWITH_PERCONA_TELEMETRY=OFF \
  $pgo_args "$@"
