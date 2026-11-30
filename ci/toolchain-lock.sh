#!/bin/sh
# toolchain-lock.sh [BASE_IMAGE]
# Prints the "name=version" set apk resolves for build/toolchain.txt on the
# Dockerfile's base image, for the build argument TOOLCHAIN_LOCK. The profile
# and the build that uses it must get the same compiler, and Wolfi keeps every
# published version in its index, so the pin still resolves hours later.
set -eu
cd "$(dirname "$0")/.."
base="${1:-$(sed -n 's/^ARG BASE_IMAGE=//p' Dockerfile)}"
grep -v '^#' build/toolchain.txt \
  | docker run --rm -i --network host "$base" sh -c 'apk add --simulate --no-cache $(cat) 2>&1' \
  | sed -n 's/^([0-9]*\/[0-9]*) Installing \([^ ]*\) (\([^)]*\)).*/\1=\2/p' \
  | sort | tr '\n' ' ' | sed 's/ $/\n/'
