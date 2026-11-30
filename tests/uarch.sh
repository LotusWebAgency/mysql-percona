#!/usr/bin/env bash
# x86-64-v3 gate checks for one image.
#
#   tests/uarch.sh IMAGE baseline|v3
#
# Runs the shipped binaries under qemu-user with a Nehalem CPU (x86-64-v2, no
# AVX2): a v3 image's mysqld and clients must refuse with exit 127 and the gate
# message, XtraBackup (always baseline) and every baseline binary must run.
set -uo pipefail
IMAGE="${1:?usage: $0 IMAGE baseline|v3}"; UARCH="${2:?usage: $0 IMAGE baseline|v3}"
QEMU="${QEMU:-$(command -v qemu-x86_64-static)}"
[ -x "$QEMU" ] || { echo "no qemu-x86_64-static on this host" >&2; exit 2; }
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
ko() { FAIL=$((FAIL + 1)); echo "  ✗ $1"; }
emu() {  # emu <binary> <args...>: prints "<exit>|<first stderr line>"
    docker run --rm --init --label claude.adhoc=1 --network none -v "$QEMU:/qemu:ro" --entrypoint /qemu "$IMAGE" \
        -cpu Nehalem "$@" >/dev/null 2>"$TMPF"; echo "$?|$(head -1 "$TMPF")"
}
TMPF="$(mktemp)"; trap 'rm -f "$TMPF"' EXIT
echo "$IMAGE ($UARCH) on an emulated Nehalem CPU"
for b in mysqld mysql mysqldump mysqladmin; do
    r="$(emu /usr/bin/$b --no-defaults --version)"
    if [ "$UARCH" = v3 ]; then
        [ "${r%%|*}" = 127 ] && grep -q 'requires an x86-64-v3 CPU' <<<"$r" && ok "$b refused: ${r#*|}" || ko "$b not refused ($r)"
    else
        [ "${r%%|*}" = 0 ] && ok "$b runs" || ko "$b failed ($r)"
    fi
done
for b in xtrabackup xbstream; do
    r="$(emu /usr/bin/$b --version)"
    [ "${r%%|*}" = 0 ] && ok "$b runs (always baseline)" || ko "$b failed ($r)"
done
r="$(docker run --rm --init --label claude.adhoc=1 --network none "$IMAGE" mysqld --no-defaults --version 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "mysqld runs natively: $r" || ko "mysqld fails natively ($rc)"
echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
