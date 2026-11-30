#!/usr/bin/env bash
# CPU-bound sysbench comparison of server images.
#
#   tests/bench.sh IMAGE...        (results in $OUT, default .claude/tmp/bench-<time>)
#
# Every image runs at once with its datadir on tmpfs and a 1 GB buffer pool, so
# the working set is in memory and the disk is out of the measurement. Only the
# server under test is unpaused; the others are frozen (docker pause), so their
# background threads add no noise. The server gets CPUs 0-11 (six cores, both SMT threads),
# sysbench CPUs 12-15. Rounds rotate the image order, and the summary is the
# median of the rounds. sysbench reaches the server over a shared socket volume:
# no network is created.
set -uo pipefail

[ $# -ge 1 ] || { echo "usage: $0 IMAGE..." >&2; exit 2; }
IMAGES=("$@")
SYSBENCH="${SYSBENCH:-mysql-percona-bench:sysbench}"
DURATION="${DURATION:-45}"
WARMUP="${WARMUP:-20}"
ROUNDS="${ROUNDS:-3}"
THREADS="${THREADS:-1 16}"
WORKLOADS="${WORKLOADS:-oltp_point_select oltp_read_only oltp_read_write}"
TABLES="${TABLES:-8}"
TABLE_SIZE="${TABLE_SIZE:-100000}"
SERVER_CPUS="${SERVER_CPUS:-0-11}"
CLIENT_CPUS="${CLIENT_CPUS:-12-15}"
OUT="${OUT:-.claude/tmp/bench-$(date +%Y%m%d-%H%M%S)}"
RUN_ID="bench-$$"
PW=benchpw
mkdir -p "$OUT"
CSV="$OUT/results.csv"
echo "round,image,workload,threads,tps,qps,lat_avg_ms,lat_p95_ms" > "$CSV"

cleanup() {
    for i in "${!IMAGES[@]}"; do
        docker unpause "${RUN_ID}-$i" >/dev/null 2>&1
        docker rm -f "${RUN_ID}-$i" >/dev/null 2>&1
        docker volume rm -f "${RUN_ID}-sock-$i" >/dev/null 2>&1
    done
}
trap cleanup EXIT

ready() {  # healthcheck when the image has one; else the final server's (not the init one's) log line
    if docker inspect -f '{{if .State.Health}}y{{end}}' "$1" | grep -q y; then
        [ "$(docker inspect -f '{{.State.Health.Status}}' "$1")" = healthy ]
    else
        docker logs "$1" 2>&1 | grep -q 'ready for connections.*port: 3306'
    fi
}

sb() {  # sb <index> <sysbench args...>
    local i="$1"; shift
    docker run --rm --init --label claude.adhoc=1 --network none --cpuset-cpus "$CLIENT_CPUS" \
        -v "${RUN_ID}-sock-$i:/s" "$SYSBENCH" "$@" \
        --mysql-socket=/s/mysqld.sock --mysql-user=root --mysql-password="$PW" --mysql-db=sbtest \
        --tables="$TABLES" --table-size="$TABLE_SIZE"
}

for i in "${!IMAGES[@]}"; do
    img="${IMAGES[$i]}"
    echo "== start $i: $img"
    docker run -d --name "${RUN_ID}-$i" --label claude.adhoc=1 --network none --cpuset-cpus "$SERVER_CPUS" \
        --tmpfs /var/lib/mysql:size=3g,uid=1001,gid=1001,mode=0750 \
        -v "${RUN_ID}-sock-$i:/var/run/mysqld" \
        -e MYSQL_ROOT_PASSWORD="$PW" -e MYSQL_DATABASE=sbtest \
        "$img" mysqld --socket=/var/run/mysqld/mysqld.sock --innodb-buffer-pool-size=1G --innodb-flush-log-at-trx-commit=2 --sync-binlog=0 \
        --max-connections=500 >/dev/null || exit 1
    for _ in $(seq 1 90); do ready "${RUN_ID}-$i" && break; sleep 2; done
    ready "${RUN_ID}-$i" || { docker logs --tail 30 "${RUN_ID}-$i"; exit 1; }
    docker exec "${RUN_ID}-$i" mysqld --version | tee -a "$OUT/versions.txt"
    sb "$i" oltp_read_write --threads=8 prepare >/dev/null || exit 1
    docker pause "${RUN_ID}-$i" >/dev/null
done

n="${#IMAGES[@]}"
for r in $(seq 1 "$ROUNDS"); do
    for k in $(seq 0 $((n - 1))); do
        i=$(( (k + r - 1) % n ))
        img="${IMAGES[$i]}"
        docker unpause "${RUN_ID}-$i" >/dev/null
        sb "$i" oltp_read_only --threads=16 --time="$WARMUP" run >/dev/null
        for w in $WORKLOADS; do
            for t in $THREADS; do
                o="$(sb "$i" "$w" --threads="$t" --time="$DURATION" --percentile=95 run 2>&1)"
                tps="$(awk '/transactions:/ {gsub(/\(/,"",$3); print $3}' <<<"$o")"
                qps="$(awk '/queries:/ && /per sec/ {gsub(/\(/,"",$3); print $3}' <<<"$o")"
                avg="$(awk '$1=="avg:" {print $2}' <<<"$o")"
                p95="$(awk '/95th percentile:/ {print $3}' <<<"$o")"
                echo "$r,$img,$w,$t,$tps,$qps,$avg,$p95" | tee -a "$CSV"
            done
        done
        docker pause "${RUN_ID}-$i" >/dev/null
    done
done

python3 -I - "$CSV" "${IMAGES[0]}" > "$OUT/summary.md" <<'EOF'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1])))
ref = sys.argv[2]
med = {}
for r in rows:
    k = (r["image"], r["workload"], int(r["threads"]))
    med.setdefault(k, {"tps": [], "p95": []})
    med[k]["tps"].append(float(r["tps"] or 0)); med[k]["p95"].append(float(r["lat_p95_ms"] or 0))
images = list(dict.fromkeys(r["image"] for r in rows))
cases = sorted({(k[1], k[2]) for k in med})
print("| workload | threads | " + " | ".join(images) + " |")
print("|---|---:|" + "---:|" * len(images))
for w, t in cases:
    base = statistics.median(med[(ref, w, t)]["tps"])
    cells = []
    for im in images:
        v = statistics.median(med[(im, w, t)]["tps"])
        spread = max(med[(im, w, t)]["tps"]) - min(med[(im, w, t)]["tps"])
        rel = "" if im == ref else f" ({(v / base - 1) * 100:+.1f}%)"
        cells.append(f"{v:,.0f}{rel} ±{spread / v * 50:.1f}%")
    print(f"| {w} | {t} | " + " | ".join(cells) + " |")
print("\nMedian TPS of the rounds; ±: half the min-max spread. p95 latency (ms, median):\n")
print("| workload | threads | " + " | ".join(images) + " |")
print("|---|---:|" + "---:|" * len(images))
for w, t in cases:
    print(f"| {w} | {t} | " + " | ".join(f"{statistics.median(med[(im, w, t)]['p95']):.2f}" for im in images) + " |")
EOF
cat "$OUT/summary.md"
