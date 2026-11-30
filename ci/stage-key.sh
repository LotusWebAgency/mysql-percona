#!/bin/sh
# stage-key.sh KIND SERIES [ARCH UARCH [TOOLCHAIN_LOCK]]
# Content key of one compiled stage: CI reuses the stage image tagged with it
# instead of rebuilding. KIND is sources, profile, server or xtrabackup. A key
# covers every file the stage reads, so a matching image is what a rebuild
# would produce from the same packages.
set -eu
cd "$(dirname "$0")/.."
kind="$1"; series="$2"; arch="${3:-}"; uarch="${4:-}"; lock="${5:-}"
pin="$(python3 -c 'import json,sys; print(json.dumps(json.load(open("patches/series.json"))[sys.argv[1]], sort_keys=True))' "$series")"
case "$kind" in
  sources)    paths="Dockerfile"; params="$pin" ;;
  profile)    paths="Dockerfile build config patches/$series/common patches/$series/server"
              params="$pin $arch $uarch $lock" ;;
  server)     paths="Dockerfile build config patches/$series/common patches/$series/server"
              params="$pin $arch $uarch $lock" ;;
  xtrabackup) paths="Dockerfile build patches/$series/common patches/$series/xtrabackup"
              params="$pin $arch $lock" ;;
  *) echo "stage-key.sh: unknown kind $kind" >&2; exit 1 ;;
esac
# The profile does not read what only the use build and staging read.
skip='^$'
[ "$kind" != profile ] || skip='^build/(stage\.sh|lto-pools\.cmake)$'
# shellcheck disable=SC2086
{
  printf '%s\n' "$kind" "$series" "$params"
  git ls-files --cached --others --exclude-standard -- $paths | grep -Ev "$skip" | LC_ALL=C sort \
    | while read -r f; do [ ! -f "$f" ] || printf '%s %s\n' "$(sha256sum < "$f" | cut -c1-64)" "$f"; done
} | sha256sum | cut -c1-16
