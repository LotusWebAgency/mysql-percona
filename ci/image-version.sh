#!/usr/bin/env bash
# Prints the Percona Server version the built image reports, and fails when it
# is not the series pin: tags come from the image, never from the Dockerfile.
#
#   ci/image-version.sh IMAGE SERIES
set -euo pipefail
cd "$(dirname "$0")/.."
image="$1"; series="$2"
want="$(python3 -c 'import json,sys; print(json.load(open("patches/series.json"))[sys.argv[1]]["percona-server"])' "$series")"
got="$(docker run --rm --network none --entrypoint mysqld "$image" --no-defaults --version \
  | sed -n 's/.* Ver \([0-9][0-9.]*-[0-9][0-9]*\).*/\1/p')"
[ "$got" = "$want" ] || { echo "image-version.sh: $image reports '$got', series $series pins $want" >&2; exit 1; }
echo "$got"
