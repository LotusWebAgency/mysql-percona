#!/usr/bin/env bash
# Drop-in and lockdown checks for lotuswebagency/mysql-percona.
#
#   IMAGE=<ref> [PREV_IMAGE=<ref>] tests/compat.sh
#
# 1. A datadir initialized by PREV_IMAGE (the image this one replaces, or
#    percona/percona-server) starts on IMAGE with its data, users and GTID
#    state intact.
# 2. IMAGE runs with a read-only root filesystem, no capabilities and
#    no-new-privileges.
# 3. InnoDB buffer pool and redo follow the container memory limit and the
#    thread pool its CPU quota; env, cnf and command-line values override them.
set -uo pipefail

IMAGE="${IMAGE:?set IMAGE to the image under test}"
PREV_IMAGE="${PREV_IMAGE:-dementev/mysql-percona:8.4.11-12}"
ROOT_PW=rootpw
RUN_ID="compat-$$"

GREEN='\033[0;32m'; RED='\033[0;31m'; BOLD='\033[1m'; NC='\033[0m'
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf "  ${GREEN}✓${NC} %s\n" "$1"; }
fail() { FAIL=$((FAIL + 1)); printf "  ${RED}✗${NC} %s\n" "$1"; }
step() { printf "\n${BOLD}%s${NC}\n" "$1"; }

cleanup() {
    docker rm -f "${RUN_ID}-prev" "${RUN_ID}-new" "${RUN_ID}-ro" "${RUN_ID}-sz" >/dev/null 2>&1
    docker volume rm -f "${RUN_ID}-data" "${RUN_ID}-ro-data" "${RUN_ID}-sz-data" >/dev/null 2>&1
}
trap cleanup EXIT

wait_healthy() {
    local name="$1"
    for _ in $(seq 1 90); do
        case "$(docker inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null)" in
            healthy) return 0 ;;
            # No healthcheck (percona/percona-server): the final server's log
            # line; the entrypoint's init server listens on port 0.
            "") docker logs "$name" 2>&1 | grep -q 'ready for connections.*port: 3306' && return 0 ;;
        esac
        sleep 2
    done
    docker logs --tail 40 "$name" 2>&1
    return 1
}

q() { docker exec -e MYSQL_PWD="$ROOT_PW" "$1" mysql -uroot -N -B -e "$2" 2>/dev/null; }

step "Upgrade in place from ${PREV_IMAGE}"
docker run -d --name "${RUN_ID}-prev" --network none --label claude.adhoc=1 \
    -e MYSQL_ROOT_PASSWORD="$ROOT_PW" -e MYSQL_DATABASE=shop \
    -v "${RUN_ID}-data:/var/lib/mysql" "$PREV_IMAGE" >/dev/null
if wait_healthy "${RUN_ID}-prev"; then
    q "${RUN_ID}-prev" "CREATE TABLE shop.t (id INT PRIMARY KEY, v VARCHAR(20)); INSERT INTO shop.t VALUES (1,'one'),(2,'two'); CREATE USER app@'%' IDENTIFIED BY 'apppw'; GRANT SELECT ON shop.* TO app@'%';"
    gtid_before="$(q "${RUN_ID}-prev" 'SELECT @@GLOBAL.gtid_executed')"
    docker stop -t 60 "${RUN_ID}-prev" >/dev/null
    pass "previous image initialized a datadir"
else
    fail "previous image did not become healthy"
fi

docker run -d --name "${RUN_ID}-new" --network none --label claude.adhoc=1 \
    -e MYSQL_ROOT_PASSWORD="$ROOT_PW" \
    -v "${RUN_ID}-data:/var/lib/mysql" "$IMAGE" >/dev/null
if wait_healthy "${RUN_ID}-new"; then
    pass "new image started on the old datadir"
    [ "$(q "${RUN_ID}-new" 'SELECT GROUP_CONCAT(v ORDER BY id) FROM shop.t')" = "one,two" ] \
        && pass "table data intact" || fail "table data differs"
    [ "$(docker exec -e MYSQL_PWD=apppw "${RUN_ID}-new" mysql -h127.0.0.1 -uapp -N -B -e 'SELECT COUNT(*) FROM shop.t' 2>/dev/null)" = 2 ] \
        && pass "pre-existing user logs in over TCP" || fail "pre-existing user cannot log in"
    gtid_after="$(q "${RUN_ID}-new" 'SELECT @@GLOBAL.gtid_executed')"
    # Empty when PREV_IMAGE runs with gtid_mode=OFF (percona/percona-server).
    [ "${gtid_before-unset}" = "$gtid_after" ] \
        && pass "GTID state carried over$([ -n "${gtid_before:-}" ] || echo ' (none: GTID was off)')" \
        || fail "GTID state changed: '${gtid_before-unset}' -> '$gtid_after'"
    [ "$(q "${RUN_ID}-new" "SELECT COUNT(*) FROM information_schema.plugins WHERE plugin_name='clone' AND plugin_status='ACTIVE'")" = 1 ] \
        && pass "clone plugin active" || fail "clone plugin not active"
    # A percona/percona-server datadir registers its telemetry component, which we
    # don't ship; the README documents the one-time UNINSTALL COMPONENT.
    errs="$(docker logs "${RUN_ID}-new" 2>&1 | grep -E '\[ERROR\]' | grep -v 'component_percona_telemetry' | head -5)"
    [ -z "$errs" ] && pass "no [ERROR] lines in the server log" || { fail "server logged errors"; printf '%s\n' "$errs"; }
else
    fail "new image did not start on the old datadir"
fi

step "Locked down: read-only rootfs, cap-drop ALL, no-new-privileges"
own="uid=1001,gid=1001,mode=0750"
docker run -d --name "${RUN_ID}-ro" --network none --label claude.adhoc=1 \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp:mode=1777 --tmpfs "/var/run/mysqld:$own" --tmpfs "/etc/mysql/env.d:$own" \
    --tmpfs "/etc/mysql/ssl:$own" --tmpfs "/var/log/mysql:$own" --tmpfs "/tmp-replica:$own" \
    -e MYSQL_ROOT_PASSWORD="$ROOT_PW" \
    -v "${RUN_ID}-ro-data:/var/lib/mysql" "$IMAGE" >/dev/null
if wait_healthy "${RUN_ID}-ro"; then
    pass "initializes and serves with a read-only root"
    [ "$(docker exec -e MYSQL_PWD="$ROOT_PW" "${RUN_ID}-ro" mysql -h127.0.0.1 -uroot -N -B -e "SHOW STATUS LIKE 'Ssl_cipher'" 2>/dev/null | cut -f2)" != "" ] \
        && pass "TCP connections use TLS" || fail "TCP connection is not encrypted"
else
    fail "does not start with a read-only root"
fi

step "Sizing from the container memory and CPU limits"
# sized LABEL "BP REDO HANDLING POOL" [docker run args...] [-- mysqld args...]
sized() {
    local label="$1" want="$2" name="${RUN_ID}-sz" got; shift 2
    local run=() srv=()
    while [ "$#" -gt 0 ] && [ "$1" != -- ]; do run+=("$1"); shift; done
    [ "$#" -eq 0 ] || { shift; srv=("$@"); }
    docker rm -f "$name" >/dev/null 2>&1; docker volume rm -f "${RUN_ID}-sz-data" >/dev/null 2>&1
    docker run -d --name "$name" --network none --label claude.adhoc=1 \
        -e MYSQL_ROOT_PASSWORD="$ROOT_PW" -v "${RUN_ID}-sz-data:/var/lib/mysql" \
        "${run[@]}" "$IMAGE" "${srv[@]}" >/dev/null
    if ! wait_healthy "$name"; then fail "$label: did not become healthy"; return; fi
    got="$(q "$name" 'SELECT CONCAT_WS(" ", @@innodb_buffer_pool_size DIV 1048576, @@innodb_redo_log_capacity DIV 1048576, @@thread_handling, @@thread_pool_size)')"
    [ "$got" = "$want" ] && pass "$label: $got" || fail "$label: expected '$want', got '$got'"
}
# thread_pool_size defaults to the CPUs mysqld sees, here all of the host.
cpus="$(docker run --rm --network none --label claude.adhoc=1 --entrypoint nproc "$IMAGE")"
sized "2g limit, 2 CPUs" "1024 1024 pool-of-threads 2" --memory=2g --cpus=2
sized "6g limit, 1.5 CPUs" "3072 3072 pool-of-threads 2" --memory=6g --cpus=1.5
sized "env overrides" "512 512 one-thread-per-connection $cpus" --memory=2g -e MYSQL_INNODB_BUFFER_POOL_SIZE=512M \
    -e MYSQL_THREAD_HANDLING=one-thread-per-connection
sized "env redo and pool size" "1024 256 pool-of-threads 3" --memory=2g -e MYSQL_INNODB_REDO_LOG_CAPACITY=256M \
    -e MYSQL_THREAD_POOL_SIZE=3
sized "command-line values" "256 100 pool-of-threads 5" --memory=2g -- mysqld --innodb-buffer-pool-size=256M --thread-pool-size=5
sized "no limits" "128 100 pool-of-threads $cpus"
# Captured first: grep -q exits on the match, and under pipefail docker logs'
# SIGPIPE would fail the check.
sz_log="$(docker logs "${RUN_ID}-sz" 2>&1)"
grep -q 'No container memory limit' <<<"$sz_log" \
    && pass "no limit: entrypoint warns" || fail "no limit: no warning logged"
docker rm -f "${RUN_ID}-sz" >/dev/null 2>&1; docker volume rm -f "${RUN_ID}-sz-data" >/dev/null 2>&1

printf "\n${BOLD}%d passed, %d failed${NC}\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
