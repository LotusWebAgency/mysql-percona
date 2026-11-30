#!/bin/sh
# stage.sh STAGE COMPONENT
# Moves what the runtime needs from the `cmake --install` tree in STAGE into
# STAGE/root, strips it, and writes STAGE/runtime-deps: the Wolfi packages that
# own every shared library the staged ELF files link and do not carry themselves.
# libtirpc is swapped for its no-Kerberos build (same soname), which keeps
# the Kerberos libraries out of the image.
set -eu -o pipefail
stage="$1"; component="$2"; root="$stage/root"
cd "$stage"
echo "== installed tree" >&2
find usr -maxdepth 3 | sort >&2
mkdir -p "$root/usr/bin" "$root/usr/lib"

case "$component" in
  server)
    mkdir -p "$root/usr/lib/mysql" "$root/usr/share"
    # Wolfi is merged-usr: /usr/sbin is a symlink to bin.
    mv usr/sbin/mysqld "$root/usr/bin/"
    # Each client links the client library and its ~6 MB of charset tables
    # statically, so only the tools an operator or the entrypoint needs ship.
    for b in mysql mysqladmin mysqlbinlog mysqlcheck mysqldump mysqlimport mysqlshow \
             mysql_config_editor mysql_tzinfo_to_sql my_print_defaults ibd2sdi innochecksum; do
      mv "usr/bin/$b" "$root/usr/bin/"
    done
    for b in mysqlanalyze mysqloptimize mysqlrepair; do ln -s mysqlcheck "$root/usr/bin/$b"; done
    mv usr/lib/mysql/plugin "$root/usr/lib/mysql/"
    [ ! -d usr/lib/mysql/private ] || mv usr/lib/mysql/private "$root/usr/lib/mysql/"
    rm -rf "$root/usr/lib/mysql/plugin/debug"
    find "$root/usr/lib/mysql/plugin" -type f -name '*.so' \
      | grep -E '/(test_|.*_test|.*example|libtest_|qa_|component_test|component_udf_(un)?reg_|auth\.so$|conflicting_variables|ha_mock|mypluglib|adt_null)' \
      | xargs -r rm -f
    rm -f "$root/usr/lib/mysql/plugin/daemon_example.ini"
    mv usr/share/mysql "$root/usr/share/"
    rm -rf "$root/usr/share/mysql/support-files"
    ;;
  xtrabackup)
    for b in xtrabackup xbstream xbcloud xbcloud_osenv xbcrypt; do mv "usr/bin/$b" "$root/usr/bin/"; done
    mv usr/lib/xtrabackup "$root/usr/lib/"
    # The binaries carry RPATH $ORIGIN/../lib/private.
    [ ! -d usr/lib/private ] || mv usr/lib/private "$root/usr/lib/"
    ;;
  *) echo "stage.sh: unknown component $component" >&2; exit 1 ;;
esac

# GPL-2.0: the binaries ship with their license text (third-party notices included).
case "$component" in server) lic=percona-server ;; *) lic=percona-xtrabackup ;; esac
install -Dm644 /src/LICENSE "$root/usr/share/licenses/$lic/LICENSE"
[ ! -f /src/README ] || install -m644 /src/README "$root/usr/share/licenses/$lic/README"

scanelf -RBF '%F' "$root" | awk '{print $1}' | sort -u | xargs -r strip --strip-unneeded

# amd64 v3 executables must carry the x86-64-v3 startup gate
# (isa-gate-x86-64-v3.c) and baseline ones must not; XtraBackup is always baseline.
if [ "$(uname -m)" = x86_64 ]; then
  want=no; [ "$component:${UARCH:-baseline}" = server:v3 ] && want=yes
  for f in $(scanelf -BF '%F' -E ET_DYN "$root/usr/bin" | awk '{print $1}'); do
    [ -L "$f" ] && continue
    if grep -aqF 'this build requires an x86-64-v3 CPU' "$f"; then has=yes; else has=no; fi
    [ "$has" = "$want" ] || { echo "stage.sh: ${f##*/}: x86-64-v3 gate present=$has, expected $want" >&2; exit 1; }
  done
  echo "== x86-64-v3 gate in $component executables: $want" >&2
fi

# Bundled abseil libraries carry no SONAME, so file names count as provided too.
provided="$( { scanelf -RBF '%S' "$root" | awk '{print $1}'; find "$root" -name '*.so*' -exec basename {} \; ; } | grep -v '^$' | sort -u)"
scanelf -RBF '%n' "$root" | awk '{print $1}' | tr ',' '\n' | grep -v '^$' | sort -u | while read -r so; do
  printf '%s\n' "$provided" | grep -qxF "$so" && continue
  path=""
  for d in /usr/lib /lib /usr/lib64 /lib64; do
    if [ -e "$d/$so" ]; then path="$d/$so"; break; fi
  done
  [ -n "$path" ] || { echo "stage.sh: $so not found on the build system" >&2; exit 1; }
  apk info -qW "$(readlink -f "$path")" | sed 's/.* is owned by //'
done | sed 's/-[0-9][^-]*-r[0-9]*$//' \
  | sed 's/^libtirpc$/libtirpc-nokrb/' \
  | sort -u > "$stage/runtime-deps"
echo "== runtime deps of $component" >&2
cat "$stage/runtime-deps" >&2
