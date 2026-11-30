#!/bin/sh
# pgo-oltp.sh: adds a sysbench OLTP run to the profile pgo-train.sh left in /pgo.
# MTR covers breadth, but each test runs a statement or two against a fresh
# server; this is the hot path of a loaded server: many connections, the
# shipped config (binlog, GTID, connection_control), a warm buffer pool.
# Counters add up in the existing .gcda files when the server exits cleanly.
set -eu
inst=/opt/pgo-inst
DESTDIR="$inst" cmake --install /build >/dev/null
data=/mtr/oltp
mkdir -p "$data" /mtr/tmp /mtr/ssl /mtr/files /mtr/log
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=pgo \
  -keyout /mtr/ssl/server-key.pem -out /mtr/ssl/server-cert.pem 2>/dev/null
cp /mtr/ssl/server-cert.pem /mtr/ssl/ca.pem
# sysbench 1.0 --mysql-ssl=on loads these three names from the working directory.
cp /mtr/ssl/server-cert.pem /mtr/ssl/cacert.pem
cp /mtr/ssl/server-cert.pem /mtr/ssl/client-cert.pem
cp /mtr/ssl/server-key.pem /mtr/ssl/client-key.pem
{
  echo '!includedir /cnf/common/'
  [ ! -d "/cnf/$SERIES" ] || echo "!includedir /cnf/$SERIES/"
  cat <<EOF
[mysqld]
user = root
basedir = $inst/usr
plugin-dir = $inst/usr/lib/mysql/plugin
lc-messages-dir = $inst/usr/share/mysql
datadir = $data
socket = /mtr/mysqld.sock
pid-file = /mtr/mysqld.pid
tmpdir = /mtr/tmp
replica-load-tmpdir = /mtr/tmp
secure-file-priv = /mtr/files
secure-log-path = /mtr/log
log-error = /mtr/error.log
bind-address = 127.0.0.1
ssl-ca = /mtr/ssl/ca.pem
ssl-cert = /mtr/ssl/server-cert.pem
ssl-key = /mtr/ssl/server-key.pem
admin_ssl_ca = /mtr/ssl/ca.pem
admin_ssl_cert = /mtr/ssl/server-cert.pem
admin_ssl_key = /mtr/ssl/server-key.pem
innodb-buffer-pool-size = 2G
max-connections = 200
EOF
} > /mtr/my.cnf
bin="$inst/usr/bin"
"$inst/usr/sbin/mysqld" --defaults-file=/mtr/my.cnf --initialize-insecure
"$inst/usr/sbin/mysqld" --defaults-file=/mtr/my.cnf &
pid=$!
i=0
until "$bin/mysqladmin" --no-defaults --socket=/mtr/mysqld.sock -uroot ping >/dev/null 2>&1; do
  i=$((i + 1)); [ "$i" -lt 120 ] || { tail -30 /mtr/error.log; exit 1; }
  sleep 1
done
"$bin/mysql" --no-defaults --socket=/mtr/mysqld.sock -uroot -e "
  CREATE DATABASE sbtest;
  CREATE USER sb@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY 'sb';
  GRANT ALL ON sbtest.* TO sb@'127.0.0.1';"
# TCP like a client in another container. The connector is MariaDB's, whose
# caching_sha2_password needs TLS or the server's RSA key: TLS throughout.
sb() {
  ( cd /mtr/ssl && sysbench "$@" --db-driver=mysql --mysql-host=127.0.0.1 --mysql-port=3306 --mysql-user=sb \
    --mysql-password=sb --mysql-db=sbtest --mysql-ssl=on --tables=8 --table-size=50000 )
}
o="$(sb oltp_read_write --threads=8 prepare 2>&1)" || { echo "$o"; tail -20 /mtr/error.log; exit 1; }
for w in oltp_point_select oltp_read_only oltp_read_write oltp_write_only \
         oltp_update_index oltp_update_non_index oltp_insert oltp_delete; do
  for t in 1 16; do
    o="$(sb "$w" --threads="$t" --time="${OLTP_SECONDS:-20}" run 2>&1)" || { echo "$o"; exit 1; }
    echo "$o" | awk -v w="$w" -v t="$t" '/transactions:/ {print w, t, $0; ok=1} END {exit !ok}' || { echo "$o"; exit 1; }
  done
done
"$bin/mysqladmin" --no-defaults --socket=/mtr/mysqld.sock -uroot shutdown
wait "$pid"
grep -E '\[ERROR\]' /mtr/error.log | head -5 || true
echo "gcda files: $(find /pgo -name '*.gcda' | wc -l)"
