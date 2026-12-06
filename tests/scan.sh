#!/usr/bin/env bash
# Trivy scan of local images (Wolfi's trivy, vulnerability DB cached in the
# `trivy-cache` volume). Prints the HIGH/CRITICAL counts, all and fixable.
#
#   tests/scan.sh IMAGE...
# Fails when an image has a fixable HIGH/CRITICAL finding or cannot be scanned.
set -uo pipefail
rc=0
D="$(mktemp -d "${TMPDIR:-/tmp}/scan-XXXXXX")"; trap 'rm -rf "$D"' EXIT
for img in "$@"; do
    docker save "$img" -o "$D/img.tar" || exit 1
    docker run --rm --init --label claude.adhoc=1 --network host -v "$D/img.tar:/img.tar:ro" \
        -v trivy-cache:/root/.cache/trivy --entrypoint sh \
        cgr.dev/chainguard/wolfi-base:latest@sha256:cc7d4006ee760d035bbfb8475cabbed324d2ee400bfce8972742a318608d31fd -c '
        apk add -q --no-cache trivy >/dev/null 2>&1 || exit 1
        trivy image -q --input /img.tar --scanners vuln --severity HIGH,CRITICAL --format json -o /tmp/r.json || exit 1
        all=$(grep -o "\"Severity\": *\"\(HIGH\|CRITICAL\)\"" /tmp/r.json | wc -l)
        trivy image -q --input /img.tar --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --format table -o /tmp/f.txt
        fixable=$(grep -cE "│ (HIGH|CRITICAL) " /tmp/f.txt)
        echo "'"$img"': HIGH/CRITICAL $all, fixable $fixable"
        [ "$fixable" -eq 0 ] || { grep -E "│ (HIGH|CRITICAL) " /tmp/f.txt | head -20; exit 3; }' || rc=1
    rm -f "$D/img.tar"
done
exit "$rc"
