#!/bin/sh
# pgo-train.sh: runs the MTR suites Percona's own packages train PGO on
# (mysql-test/CMakeLists.txt MTR_TESTS_FOR_PROFILING, target run-profile-suite)
# against the instrumented build in /build, which writes .gcda files to /pgo.
# Test failures don't matter, only coverage; the run fails when MTR did not run
# or the server left too little profile data.
set -u
cd /build/mysql-test || exit 1
perl ./mysql-test-run.pl \
  --accept-test-fail --force --max-test-fail=0 --retry=0 --skip-rpl \
  --mysqld=--binlog-format=row --mysqld=--innodb-numa-interleave=OFF \
  --parallel="${MTR_PARALLEL:-12}" --vardir=/mtr --clean-vardir \
  --suite-timeout=300 \
  --suite=auth_sec,binlog,connection_control,encryption,gcol,gis,innodb,json,main,sysschema,x \
  > /tmp/mtr.log 2>&1
echo "mtr exit $?"
grep -E '^(Completed|All [0-9]+ tests)|^Failed [0-9]+/|tests were successful' /tmp/mtr.log | tail -3
grep -cE '\[ (pass|fail|skipped) \]' /tmp/mtr.log | sed 's/^/test results: /'
n="$(find /pgo -name '*.gcda' | wc -l)"
s="$(find /pgo -name '*.gcda' -path '*sql*' | wc -l)"
echo "gcda files: $n (sql/: $s)"
[ "$n" -gt 2000 ] && [ "$s" -gt 500 ] || { tail -50 /tmp/mtr.log; exit 1; }
