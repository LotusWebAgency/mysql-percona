#!/usr/bin/env bash
# Prints this ISO week's TOOLCHAIN_LOCK for the runner's architecture.
#
#   STAGE_REPO=<repo> [PUSH=1] ci/lock.sh
#
# The lock is a stage key input, so a fresh one would rebuild every stage
# whenever Wolfi published any toolchain package (daily). It is resolved once a
# week instead and kept in GHCR as an artifact; the weekly rebuild picks up the
# new compiler and libraries. PUSH=0 (fork PRs) only reads it.
set -euo pipefail
cd "$(dirname "$0")/.."
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) echo "lock.sh: unsupported $(uname -m)" >&2; exit 1 ;; esac
ref="${STAGE_REPO:?}:lock-$arch-$(date -u +%G-w%V)"
if lock="$(regctl artifact get "$ref" 2>/dev/null)" && [ -n "$lock" ]; then
  echo "lock.sh: $ref" >&2
  echo "$lock"
  exit 0
fi
lock="$(ci/toolchain-lock.sh)"
[ -n "$lock" ] || { echo "lock.sh: empty toolchain lock" >&2; exit 1; }
if [ "${PUSH:-1}" = 1 ]; then
  printf '%s\n' "$lock" | regctl artifact put --artifact-type application/vnd.lotuswebagency.toolchain-lock.v1 \
    --file-media-type text/plain "$ref" >&2
  echo "lock.sh: resolved and pushed $ref" >&2
fi
echo "$lock"
