#!/usr/bin/env bash
# The compiled stages as GHCR images, so each CI job does one compile and every
# later run reuses what its inputs did not change.
#
#   ci/stage.sh ref    KIND SERIES [UARCH]   print the stage's image reference
#   ci/stage.sh ensure KIND SERIES [UARCH]   build and push it unless it exists
#
# KIND: sources (the tarballs, both platforms), profile (instrumented build and
# training), xtrabackup, server (PGO+LTO build from the profile). The tag
# carries ci/stage-key.sh's content key; ARCH is the runner's.
# Env: STAGE_REPO (ghcr.io/<owner>/mysql-percona/stage), TOOLCHAIN_LOCK (ci/lock.sh),
# FORCE=1 rebuilds an existing stage, PUSH=0 (fork PRs) refuses to build one.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="$1"; kind="$2"; series="$3"; uarch="${4:-baseline}"
repo="${STAGE_REPO:?}"; lock="${TOOLCHAIN_LOCK:-}"
[ "$kind" = sources ] || [ -n "$lock" ] || { echo "stage.sh: TOOLCHAIN_LOCK is not set" >&2; exit 1; }
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) echo "stage.sh: unsupported $(uname -m)" >&2; exit 1 ;; esac

ref() {
  case "$1" in
    sources)        echo "$repo:sources-$series-$(ci/stage-key.sh sources "$series")" ;;
    xtrabackup)     echo "$repo:xtrabackup-$series-$arch-$(ci/stage-key.sh xtrabackup "$series" "$arch" "" "$lock")" ;;
    profile|server) echo "$repo:$1-$series-$uarch-$arch-$(ci/stage-key.sh "$1" "$series" "$arch" "$uarch" "$lock")" ;;
    *) echo "stage.sh: unknown kind $1" >&2; exit 1 ;;
  esac
}
exists() { regctl manifest head "$1" >/dev/null 2>&1; }

target="$(ref "$kind")"
[ "$mode" = ref ] && { echo "$target"; exit 0; }
[ "$mode" = ensure ] || { echo "usage: $0 ref|ensure KIND SERIES [UARCH]" >&2; exit 1; }

if [ "${FORCE:-0}" != 1 ]; then
  if exists "$target"; then echo "reuse $target"; exit 0; fi
  if [ "$kind" = profile ] && exists "$(ref server)"; then echo "reuse $(ref server): no profile needed"; exit 0; fi
fi
[ "${PUSH:-1}" = 1 ] || { echo "stage.sh: $target is not built, and this run cannot push it (fork PR)" >&2; exit 1; }

pin() { python3 -c 'import json,sys; print(json.load(open("patches/series.json"))[sys.argv[1]][sys.argv[2]])' "$series" "$1"; }
args=(--build-arg SERIES="$series" --build-arg UARCH="$uarch" --build-arg BUILD_JOBS="$(nproc)"
      --build-arg PS_VERSION="$(pin percona-server)" --build-arg PS_SHA256="$(pin percona-server-sha256)"
      --build-arg PXB_VERSION="$(pin percona-xtrabackup)" --build-arg PXB_SHA256="$(pin percona-xtrabackup-sha256)"
      --build-arg TOOLCHAIN_LOCK="$lock" --provenance=false --sbom=false
      --output "type=image,name=$target,push=true,oci-mediatypes=true,compression=zstd")
case "$kind" in
  sources)    args+=(--target sources --platform "linux/amd64,linux/arm64") ;;
  profile)    args+=(--target pgo-on --build-context "sources=docker-image://$(ref sources)") ;;
  xtrabackup) args+=(--target xtrabackup-out --build-context "sources=docker-image://$(ref sources)") ;;
  server)     args+=(--target server-out --build-context "sources=docker-image://$(ref sources)"
                     --build-context "pgo-data=docker-image://$(ref profile)") ;;
esac
echo "build $target"
RETRY_KIND=registry,http,apk ci/retry.sh docker buildx build --progress=plain "${args[@]}" .
