#!/usr/bin/env bash
set -eo pipefail
shopt -s nullglob

# logging functions
mysql_log() {
  local type="$1"; shift
  local text="$*"; if [ "$#" -eq 0 ]; then text="$(cat)"; fi
  local dt; dt="$(date '+%Y-%m-%d %H:%M:%S%z')"
  printf '%s [%s] [Entrypoint]: %s\n' "$dt" "$type" "$text"
}
mysql_note() { mysql_log Note "$@"; }
mysql_warn() { mysql_log Warn "$@" >&2; }
mysql_error(){ mysql_log ERROR "$@" >&2; exit 1; }
# Non-fatal: used by the background bootstrap, which must never take the server down.
mysql_err()  { mysql_log ERROR "$@" >&2; }

# usage: file_env VAR [DEFAULT]
file_env() {
  local var="$1"
  local fileVar="${var}_FILE"
  local def="${2:-}"
  if [ "${!var:-}" ] && [ "${!fileVar:-}" ]; then
    mysql_error "Both $var and $fileVar are set (but are exclusive)"
  fi
  local val="$def"
  if   [ "${!var:-}"     ]; then val="${!var}"
  elif [ "${!fileVar:-}" ]; then val="$(< "${!fileVar}")"
  fi
  export "$var"="$val"
  unset "$fileVar"
}

# usage: _sql_str VALUE -> VALUE escaped for a '...' SQL string literal
_sql_str() {
  local v="${1//\\/\\\\}"
  v="${v//$'\n'/\\n}"
  printf '%s' "${v//\'/\\\'}"
}

# usage: _sql_ident VALUE -> VALUE escaped for a `...` SQL identifier
_sql_ident() { printf '%s' "${1//\`/\`\`}"; }

_is_sourced() {
  [ "${#FUNCNAME[@]}" -ge 2 ] \
    && [ "${FUNCNAME[0]}" = '_is_sourced' ] \
    && [ "${FUNCNAME[1]}" = 'source' ]
}

docker_process_init_files() {
  # shellcheck disable=SC2034 # read by the sourced init scripts
  mysql=( docker_process_sql )
  echo
  local f
  for f; do
    case "$f" in
      *.sh)
        if [ -x "$f" ]; then
          mysql_note "$0: running $f"; "$f"
        else
          mysql_note "$0: sourcing $f"
          # shellcheck source=/dev/null
          . "$f"
        fi
        ;;
      *.sql)     mysql_note "$0: running $f"; docker_process_sql < "$f"; echo ;;
      *.sql.bz2) mysql_note "$0: running $f"; bunzip2 -c "$f" | docker_process_sql; echo ;;
      *.sql.gz)  mysql_note "$0: running $f"; gunzip  -c "$f" | docker_process_sql; echo ;;
      *.sql.xz)  mysql_note "$0: running $f"; xzcat        "$f" | docker_process_sql; echo ;;
      *.sql.zst) mysql_note "$0: running $f"; zstd  -dc    "$f" | docker_process_sql; echo ;;
      *)         mysql_warn "$0: ignoring $f" ;;
    esac
    echo
  done
}

_verboseHelpArgs=( --verbose --help --log-bin-index="$(mktemp -u)" )

mysql_check_config() {
  local toRun=( "$@" "${_verboseHelpArgs[@]}" ) errors
  if ! errors="$("${toRun[@]}" 2>&1 >/dev/null)"; then
    mysql_error $'mysqld failed while attempting to check config\n\tcommand was: '"${toRun[*]}"$'\n\t'"$errors"
  fi
}

mysql_get_config() {
  local conf="$1"; shift
  "$@" "${_verboseHelpArgs[@]}" 2>/dev/null \
    | awk -v conf="$conf" '$1 == conf && /^[^ \t]/ { sub(/^[^ \t]+[ \t]+/, ""); print; exit }'
}

mysql_socket_fix() {
  local defaultSocket
  defaultSocket="$(mysql_get_config 'socket' mysqld --no-defaults)"
  if [ "$defaultSocket" != "$SOCKET" ]; then
    ln -sfTv "$SOCKET" "$defaultSocket" || :
  fi
}

docker_temp_server_start() {
  # read-only/super-read-only off: the temp server exists to initialise this
  # datadir, and on a node started as a standby (MYSQL_SUPER_READ_ONLY=ON)
  # every statement below would otherwise be refused, root included.
  if ! "$@" --daemonize --skip-networking --default-time-zone=SYSTEM --socket="${SOCKET}" \
       --read-only=OFF --super-read-only=OFF; then
    mysql_error "Unable to start server."
  fi
}

docker_temp_server_stop() {
  if ! mysqladmin --defaults-extra-file=<( _mysql_passfile ) shutdown -uroot --socket="${SOCKET}"; then
    mysql_error "Unable to shut down server."
  fi
}

docker_verify_minimum_env() {
  if [ -z "$MYSQL_ROOT_PASSWORD" ] && [ -z "$MYSQL_ALLOW_EMPTY_PASSWORD" ] && [ -z "$MYSQL_RANDOM_ROOT_PASSWORD" ]; then
    mysql_error <<-'EOF'
Database is uninitialized and password option is not specified
    You need to specify one of the following as an environment variable:
    - MYSQL_ROOT_PASSWORD
    - MYSQL_ALLOW_EMPTY_PASSWORD
    - MYSQL_RANDOM_ROOT_PASSWORD
EOF
  fi
  if [ "$MYSQL_USER" = 'root' ]; then
    mysql_error <<-'EOF'
MYSQL_USER="root" is not allowed. Use MYSQL_ROOT_PASSWORD / MYSQL_ALLOW_EMPTY_PASSWORD / MYSQL_RANDOM_ROOT_PASSWORD.
EOF
  fi
  if [ -n "$MYSQL_USER" ] && [ -z "$MYSQL_PASSWORD" ]; then
    mysql_warn 'MYSQL_USER specified, but missing MYSQL_PASSWORD; MYSQL_USER will not be created'
  elif [ -z "$MYSQL_USER" ] && [ -n "$MYSQL_PASSWORD" ]; then
    mysql_warn 'MYSQL_PASSWORD specified, but missing MYSQL_USER; MYSQL_PASSWORD will be ignored'
  fi
}

docker_create_db_directories() {
  local user; user="$(id -u)"
  local -A dirs=( ["$DATADIR"]=1 )
  local dir
  dir="$(dirname "$SOCKET")"; dirs["$dir"]=1

  local conf
  for conf in general-log-file pid-file secure-file-priv; do
    dir="$(mysql_get_config "$conf" "$@")"
    [ -z "$dir" ] || [ "$dir" = 'NULL' ] && continue
    case "$conf" in
      secure-file-priv) ;;
      *) dir="$(dirname "$dir")" ;;
    esac
    dirs["$dir"]=1
  done

  mkdir -p "${!dirs[@]}"
  if [ "$user" = "0" ]; then
    find "${!dirs[@]}" \! -user mysql -exec chown --no-dereference mysql '{}' +
  fi
}

docker_init_database_dir() {
  mysql_note "Initializing database files"
  "$@" --initialize-insecure --default-time-zone=SYSTEM --autocommit=1
  mysql_note "Database files initialized"
}

docker_setup_env() {
  declare -g DATADIR SOCKET
  DATADIR="$(mysql_get_config 'datadir' "$@")"
  SOCKET="$(mysql_get_config 'socket'  "$@")"

  # file_env 'MYSQL_ROOT_HOST' '172.%.%.%'
  file_env 'MYSQL_ROOT_HOST' '%'
  file_env 'MYSQL_DATABASE'
  file_env 'MYSQL_USER'
  file_env 'MYSQL_PASSWORD'
  file_env 'MYSQL_ROOT_PASSWORD'
  file_env 'MYSQL_BACKUP_USER' 'xtrabackup'
  file_env 'MYSQL_BACKUP_PASSWORD'
  file_env 'MYSQL_BACKUP_HOST'

  # Checked here, not in the start-time bootstrap: there an error only ends a
  # background job and the server runs on without the account.
  case "$MYSQL_BACKUP_USER" in
    ''|*[!A-Za-z0-9_]*) mysql_error "MYSQL_BACKUP_USER may only contain letters, digits and _ , got '$MYSQL_BACKUP_USER'" ;;
  esac
  case "$MYSQL_BACKUP_HOST" in
    *[!A-Za-z0-9.:_%-]*) mysql_error "MYSQL_BACKUP_HOST is not a valid host pattern: '$MYSQL_BACKUP_HOST'" ;;
  esac
  case "${MYSQL_ALWAYS_TIMEOUT:-900}" in
    ''|*[!0-9]*) mysql_error "MYSQL_ALWAYS_TIMEOUT must be a number of seconds, got '$MYSQL_ALWAYS_TIMEOUT'" ;;
  esac

  declare -g DATABASE_ALREADY_EXISTS
  if [ -d "$DATADIR/mysql" ]; then
    DATABASE_ALREADY_EXISTS='true'
  fi
}

docker_process_sql() {
  passfileArgs=()
  if [ '--dont-use-mysql-root-password' = "$1" ]; then
    passfileArgs+=( "$1" ); shift
  fi
  if [ -n "$MYSQL_DATABASE" ]; then
    set -- --database="$MYSQL_DATABASE" "$@"
  fi
  mysql --defaults-extra-file=<( _mysql_passfile "${passfileArgs[@]}" ) \
        --protocol=socket -uroot -hlocalhost --socket="${SOCKET}" --comments "$@"
}

docker_setup_db() {
  # 1) timezone tables
  if [ -z "$MYSQL_INITDB_SKIP_TZINFO" ]; then
    mysql_tzinfo_to_sql /usr/share/zoneinfo \
      | sed 's/Local time zone must be set--see zic manual page/FCTY/' \
      | docker_process_sql --dont-use-mysql-root-password --database=mysql
  fi

  # 2) root password
  if [ -n "$MYSQL_RANDOM_ROOT_PASSWORD" ]; then
    MYSQL_ROOT_PASSWORD="$(openssl rand -base64 24)"; export MYSQL_ROOT_PASSWORD
    mysql_note "GENERATED ROOT PASSWORD: $MYSQL_ROOT_PASSWORD"
  fi

  # Every value from the environment goes into SQL escaped.
  local root_pass root_host
  root_pass="$(_sql_str "$MYSQL_ROOT_PASSWORD")"
  root_host="$(_sql_str "$MYSQL_ROOT_HOST")"

  local root_block_nonlocal=""
  if [ -n "$MYSQL_ROOT_HOST" ] && [ "$MYSQL_ROOT_HOST" != 'localhost' ]; then
    read -r -d '' root_block_nonlocal <<-EOSQL || true
      CREATE USER IF NOT EXISTS 'root'@'${root_host}' IDENTIFIED BY '${root_pass}';
      GRANT ALL ON *.* TO 'root'@'${root_host}' WITH GRANT OPTION;
EOSQL
  fi

  read -r -d '' root_block_local <<-EOSQL || true
    ALTER USER 'root'@'localhost' IDENTIFIED BY '${root_pass}';
    GRANT ALL ON *.* TO 'root'@'localhost' WITH GRANT OPTION;
EOSQL

  # 3) healthcheck user: created here as well, so a node that starts as a
  # super_read_only standby (the start-time bootstrap skips those) has it too.
  local ping_block=""
  if [ -z "${MYSQL_HEALTHCHECK_DISABLE:-}" ]; then
    ping_block="$(_mysql_healthcheck_sql)"
  fi

  docker_process_sql --dont-use-mysql-root-password --database=mysql <<-EOSQL
    SET autocommit = 1;
    SET @@SESSION.SQL_LOG_BIN=0;

    ${root_block_local}
    ${root_block_nonlocal}
    ${ping_block}

    DROP DATABASE IF EXISTS test;
EOSQL

  local db user pass grant_db
  db="$(_sql_ident "$MYSQL_DATABASE")"
  if [ -n "$MYSQL_DATABASE" ]; then
    mysql_note "Creating database ${MYSQL_DATABASE}"
    docker_process_sql --database=mysql <<<"CREATE DATABASE IF NOT EXISTS \`${db}\`;"
  fi

  if [ -n "$MYSQL_USER" ] && [ -n "$MYSQL_PASSWORD" ]; then
    user="$(_sql_str "$MYSQL_USER")"
    pass="$(_sql_str "$MYSQL_PASSWORD")"
    mysql_note "Creating user ${MYSQL_USER}"
    docker_process_sql --database=mysql <<<"CREATE USER IF NOT EXISTS '${user}'@'%' IDENTIFIED BY '${pass}';"
    if [ -n "$MYSQL_DATABASE" ]; then
      # _ and % are wildcards in a GRANT's database name.
      grant_db="${db//\\/\\\\}"; grant_db="${grant_db//_/\\_}"; grant_db="${grant_db//%/\\%}"
      mysql_note "Granting ${MYSQL_USER} access to ${MYSQL_DATABASE}"
      docker_process_sql --database=mysql <<<"GRANT ALL ON \`${grant_db}\`.* TO '${user}'@'%';"
    fi
  fi
}

# Option-file value in double quotes: \\ and \" are its escapes (my_default.cc).
_mysql_passfile() {
  if [ '--dont-use-mysql-root-password' != "$1" ] && [ -n "$MYSQL_ROOT_PASSWORD" ]; then
    local v="${MYSQL_ROOT_PASSWORD//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//$'\n'/\\n}"
    printf '[client]\npassword="%s"\n' "$v"
  fi
}

mysql_expire_root_user() {
  if [ -n "$MYSQL_ONETIME_PASSWORD" ]; then
    docker_process_sql --database=mysql <<-EOSQL
      ALTER USER IF EXISTS 'root'@'localhost' PASSWORD EXPIRE;
      ALTER USER IF EXISTS 'root'@'$(_sql_str "$MYSQL_ROOT_HOST")' PASSWORD EXPIRE;
EOSQL
  fi
}

mysql_generate_ssl_certs() {
  local ssl_dir="/etc/mysql/ssl"
  if [ -f "$ssl_dir/server-cert.pem" ]; then
    mysql_note "SSL certificates already exist, skipping generation"
    return
  fi
  # A throwaway CA signs one ECDSA P-256 server certificate, and its key is
  # deleted right away: clients can verify against ca.pem (ssl-mode=VERIFY_CA),
  # and nothing left in the container can sign another certificate. For
  # VERIFY_IDENTITY or a CA of your own, mount your files here instead.
  mysql_note "Generating TLS certificates"
  local ca_key="$ssl_dir/ca-key.pem"
  if ! ( umask 077
         openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -days 3650 \
           -keyout "$ca_key" -out "$ssl_dir/ca.pem" -subj "/CN=mysql-percona auto-generated CA" 2>/dev/null &&
         openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -days 3650 \
           -CA "$ssl_dir/ca.pem" -CAkey "$ca_key" \
           -keyout "$ssl_dir/server-key.pem" -out "$ssl_dir/server-cert.pem" \
           -subj "/CN=mysql-percona server" -addext basicConstraints=critical,CA:FALSE \
           -addext extendedKeyUsage=serverAuth -addext subjectAltName=DNS:localhost,IP:127.0.0.1 2>/dev/null ); then
    rm -f "$ca_key"
    mysql_error "TLS certificate generation failed"
  fi
  rm -f "$ca_key"
  chmod 644 "$ssl_dir/ca.pem" "$ssl_dir/server-cert.pem"
  mysql_note "TLS certificates generated"
}

# ---------------------------------------------------------------------------
# Environment-driven server identity
# ---------------------------------------------------------------------------
# Rendered into /etc/mysql/env.d/, which /etc/my.cnf includes last, so these win
# over the image defaults and over anything mounted into /etc/mysql/conf.d/.
# Node identity and the standby role are then part of the container's
# environment instead of a cnf forked per node: promoting a standby is an env
# change plus a restart, not an edit to a mounted file.

ENV_CONFIG_DIR='/etc/mysql/env.d'
ENV_CONFIG_FILE="${ENV_CONFIG_DIR}/99-env.cnf"

# usage: _mysql_bool VALUE  -> ON|OFF on stdout, non-zero exit if unparseable
_mysql_bool() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    on|1|true|yes)  echo 'ON'  ;;
    off|0|false|no) echo 'OFF' ;;
    *) return 1 ;;
  esac
}

mysql_render_env_config() {
  file_env 'MYSQL_SERVER_ID'
  file_env 'MYSQL_REPORT_HOST'
  file_env 'MYSQL_READ_ONLY'
  file_env 'MYSQL_SUPER_READ_ONLY'

  local body='' value=''

  if [ -n "$MYSQL_SERVER_ID" ]; then
    case "$MYSQL_SERVER_ID" in
      *[!0-9]*|'') mysql_error "MYSQL_SERVER_ID must be a non-negative integer, got '$MYSQL_SERVER_ID'" ;;
    esac
    body+="server_id = ${MYSQL_SERVER_ID}"$'\n'
  fi

  if [ -n "$MYSQL_REPORT_HOST" ]; then
    # Keep it to what a hostname can hold: the value goes into a config file.
    case "$MYSQL_REPORT_HOST" in
      *[!A-Za-z0-9.:_-]*) mysql_error "MYSQL_REPORT_HOST may only contain letters, digits and .:_- , got '$MYSQL_REPORT_HOST'" ;;
    esac
    body+="report_host = ${MYSQL_REPORT_HOST}"$'\n'
  fi

  if [ -n "$MYSQL_READ_ONLY" ]; then
    value="$(_mysql_bool "$MYSQL_READ_ONLY")" || mysql_error "MYSQL_READ_ONLY must be ON or OFF, got '$MYSQL_READ_ONLY'"
    body+="read_only = ${value}"$'\n'
  fi

  if [ -n "$MYSQL_SUPER_READ_ONLY" ]; then
    value="$(_mysql_bool "$MYSQL_SUPER_READ_ONLY")" || mysql_error "MYSQL_SUPER_READ_ONLY must be ON or OFF, got '$MYSQL_SUPER_READ_ONLY'"
    body+="super_read_only = ${value}"$'\n'
  fi

  if [ -z "$body" ]; then
    # Nothing set: drop a file left over from an earlier start, so unsetting a
    # variable actually unsets the option.
    rm -f "$ENV_CONFIG_FILE" 2>/dev/null || :
    return
  fi

  if [ ! -w "$ENV_CONFIG_DIR" ]; then
    mysql_error "$ENV_CONFIG_DIR is not writable — cannot apply MYSQL_SERVER_ID/MYSQL_REPORT_HOST/MYSQL_READ_ONLY/MYSQL_SUPER_READ_ONLY"
  fi

  # 0640: mysqld silently ignores a world-writable config file.
  ( umask 0137; printf '%s\n%s' '[mysqld]' "$body" > "$ENV_CONFIG_FILE" )
  mysql_note "Rendered $ENV_CONFIG_FILE from the environment:"
  sed 's/^/    /' "$ENV_CONFIG_FILE"
}

# ---------------------------------------------------------------------------
# Sizing from the container's limits
# ---------------------------------------------------------------------------
# InnoDB: the compiled defaults (128M buffer pool, 100M redo) halve read
# throughput and cut writes by up to 3x once data outgrows them, and
# innodb_dedicated_server sizes from host RAM, ignoring the container's limit
# (OOM-killed under --memory=8g). So the buffer pool is 50% of the cgroup memory
# limit (the rest is per-connection buffers and temp tables, which grow with a
# load spike), with one instance per GB up to 8, and redo capacity equals the
# buffer pool, capped at 8G (disk, not memory; more only lengthens recovery).
#
# Threads: the shared cnf turns on the thread pool, and its size is the CPU
# quota (cpu.max), else the CPUs this container may run on. Under a quota,
# thread-per-connection or a pool sized to every visible CPU runs more threads
# than the quota allows and the kernel throttles them: a pool the size of the
# quota doubled point-select TPS at 16-512 connections on 4 of 8 CPUs.
#
# Precedence: an option on the mysqld command line (it beats every option
# file), then MYSQL_INNODB_BUFFER_POOL_SIZE, MYSQL_INNODB_REDO_LOG_CAPACITY,
# MYSQL_THREAD_HANDLING and MYSQL_THREAD_POOL_SIZE (written to env.d, the last
# option file), then the option in any other cnf, then the sizing here.

SIZING_CONFIG_FILE="${ENV_CONFIG_DIR}/50-sizing.cnf"

# usage: _mysql_bytes VALUE -> bytes on stdout; VALUE is digits with an optional K/M/G suffix
_mysql_bytes() {
  case "$1" in
    ''|*[!0-9KkMmGg]*|*[KkMmGg]?*|[KkMmGg]*) return 1 ;;
    *[Kk]) echo $(( ${1%?} << 10 )) ;;
    *[Mm]) echo $(( ${1%?} << 20 )) ;;
    *[Gg]) echo $(( ${1%?} << 30 )) ;;
    *)     echo "$1" ;;
  esac
}

# Memory limit of this container in bytes, empty when there is none.
_mysql_memory_limit() {
  local limit='' total
  if [ -r /sys/fs/cgroup/memory.max ]; then
    limit="$(< /sys/fs/cgroup/memory.max)"
  elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    limit="$(< /sys/fs/cgroup/memory/memory.limit_in_bytes)"
  fi
  case "$limit" in ''|max|*[!0-9]*) return 0 ;; esac
  # cgroup v1 reports "no limit" as a huge number.
  total="$(awk '/^MemTotal:/ { print $2 * 1024; exit }' /proc/meminfo)"
  [ -n "$total" ] && [ "$limit" -ge "$total" ] && return 0
  echo "$limit"
}

# CPUs this container may use: the quota rounded up, at most the CPUs it may run on.
_mysql_cpu_limit() {
  local cpus quota='' period=''
  cpus="$(nproc)"
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    read -r quota period < /sys/fs/cgroup/cpu.max
  elif [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then
    quota="$(< /sys/fs/cgroup/cpu/cpu.cfs_quota_us)"; period="$(< /sys/fs/cgroup/cpu/cpu.cfs_period_us)"
  fi
  case "$quota:$period" in
    *[!0-9:]*|:*|*:) ;;
    *) quota=$(( (quota + period - 1) / period )); [ "$quota" -ge "$cpus" ] || cpus="$quota" ;;
  esac
  [ "$cpus" -ge 1 ] || cpus=1
  echo "$cpus"
}

# usage: _mysql_option_set NAME -> true when a cnf or the command line sets mysqld
# option NAME; needs _MYSQL_GIVEN_OPTIONS from mysql_render_sizing_config.
_mysql_option_set() {
  grep -Eq -- "^--(loose[-_])?${1//[-_]/[-_]}(=|$)" <<<"$_MYSQL_GIVEN_OPTIONS"
}

# usage: _mysql_option_value NAME -> the last value a cnf or the command line gives NAME
_mysql_option_value() {
  grep -E -- "^--(loose[-_])?${1//[-_]/[-_]}=" <<<"$_MYSQL_GIVEN_OPTIONS" | tail -n 1 | cut -d= -f2-
}

mysql_render_sizing_config() {
  file_env 'MYSQL_INNODB_BUFFER_POOL_SIZE'
  file_env 'MYSQL_INNODB_REDO_LOG_CAPACITY'
  file_env 'MYSQL_THREAD_HANDLING'
  file_env 'MYSQL_THREAD_POOL_SIZE'
  # Our own file from an earlier start must not count as the user's setting.
  rm -f "$SIZING_CONFIG_FILE" 2>/dev/null || :
  # --print-defaults only works as the first option, and lists the cnf files'
  # options, not the command line's.
  _MYSQL_GIVEN_OPTIONS="$( { "$1" --print-defaults 2>/dev/null | tail -n +2 | tr ' ' '\n'; printf '%s\n' "${@:2}"; } )"

  local bp='' inst='' redo='' limit='' handling='' pool='' from='' body=''
  if [ -n "$MYSQL_INNODB_BUFFER_POOL_SIZE" ]; then
    bp="$(_mysql_bytes "$MYSQL_INNODB_BUFFER_POOL_SIZE")" \
      || mysql_error "MYSQL_INNODB_BUFFER_POOL_SIZE must be a size like 4G, 512M or bytes, got '$MYSQL_INNODB_BUFFER_POOL_SIZE'"
  fi
  if [ -n "$MYSQL_INNODB_REDO_LOG_CAPACITY" ]; then
    redo="$(_mysql_bytes "$MYSQL_INNODB_REDO_LOG_CAPACITY")" \
      || mysql_error "MYSQL_INNODB_REDO_LOG_CAPACITY must be a size like 2G, 512M or bytes, got '$MYSQL_INNODB_REDO_LOG_CAPACITY'"
  fi
  case "$MYSQL_THREAD_HANDLING" in
    ''|pool-of-threads|one-thread-per-connection) handling="$MYSQL_THREAD_HANDLING" ;;
    *) mysql_error "MYSQL_THREAD_HANDLING must be pool-of-threads or one-thread-per-connection, got '$MYSQL_THREAD_HANDLING'" ;;
  esac
  case "$MYSQL_THREAD_POOL_SIZE" in
    '') ;;
    *[!0-9]*|0) mysql_error "MYSQL_THREAD_POOL_SIZE must be a positive integer, got '$MYSQL_THREAD_POOL_SIZE'" ;;
    *) pool="$MYSQL_THREAD_POOL_SIZE" ;;
  esac

  if _mysql_option_set innodb_dedicated_server; then
    [ -z "$bp$redo" ] || mysql_error "MYSQL_INNODB_* sizing and innodb_dedicated_server are exclusive"
    mysql_warn "innodb_dedicated_server sizes InnoDB from the host's RAM, not this container's memory limit"
  else
    if [ -z "$bp" ] && ! _mysql_option_set innodb_buffer_pool_size; then
      limit="$(_mysql_memory_limit)"
      if [ -n "$limit" ]; then
        bp=$(( limit / 2 ))
        inst=$(( bp >> 30 )); [ "$inst" -ge 1 ] || inst=1; [ "$inst" -le 8 ] || inst=8
        # A multiple of chunk (128M) x instances: InnoDB rounds any other size up.
        bp=$(( bp / (inst << 27) * (inst << 27) ))
        [ "$bp" -ge $(( 128 << 20 )) ] || bp=$(( 128 << 20 ))
        _mysql_option_set innodb_buffer_pool_instances && inst=''
        from="$(( limit >> 20 ))M memory limit"
      else
        mysql_warn "No container memory limit: InnoDB keeps its 128M buffer pool. Set a memory limit or MYSQL_INNODB_BUFFER_POOL_SIZE."
      fi
    fi
    # Redo follows a buffer pool sized here; one set in a cnf is the user's own
    # tuning, which leaves redo to them too.
    if [ -z "$redo" ] && [ -n "$bp" ] \
       && ! _mysql_option_set innodb_redo_log_capacity && ! _mysql_option_set innodb_log_file_size; then
      redo=$(( bp < (8 << 30) ? bp : (8 << 30) ))
    fi
  fi

  [ -n "$handling" ] || handling="$(_mysql_option_value thread_handling)"
  if [ "$handling" = pool-of-threads ] && [ -z "$pool" ] && ! _mysql_option_set thread_pool_size; then
    pool="$(_mysql_cpu_limit)"
    from="${from:+$from, }$pool CPUs"
  fi

  [ -z "$bp" ]       || body+="innodb_buffer_pool_size = ${bp}"$'\n'
  [ -z "$inst" ]     || body+="innodb_buffer_pool_instances = ${inst}"$'\n'
  [ -z "$redo" ]     || body+="innodb_redo_log_capacity = ${redo}"$'\n'
  [ -z "$MYSQL_THREAD_HANDLING" ] || body+="thread_handling = ${handling}"$'\n'
  [ -z "$pool" ]     || body+="thread_pool_size = ${pool}"$'\n'
  [ -n "$body" ] || return 0

  if [ ! -w "$ENV_CONFIG_DIR" ]; then
    [ -z "$MYSQL_INNODB_BUFFER_POOL_SIZE$MYSQL_INNODB_REDO_LOG_CAPACITY$MYSQL_THREAD_HANDLING$MYSQL_THREAD_POOL_SIZE" ] \
      || mysql_error "$ENV_CONFIG_DIR is not writable — cannot apply the MYSQL_INNODB_* / MYSQL_THREAD_* settings"
    mysql_warn "$ENV_CONFIG_DIR is not writable: InnoDB and thread pool keep their compiled-in sizes"
    return 0
  fi
  ( umask 0137; printf '%s\n%s' '[mysqld]' "$body" > "$SIZING_CONFIG_FILE" )
  mysql_note "Sizing${from:+ from the $from}: $(sed -E 's/ = /=/' <<<"${body%$'\n'}" | tr '\n' ' ')"
}

# ---------------------------------------------------------------------------
# Start-time bootstrap
# ---------------------------------------------------------------------------
# /docker-entrypoint-initdb.d runs only when the datadir is created, so on any
# server that already has data it never runs again: accounts a deploy depends on
# (a monitoring user, a rotated password) are simply absent, and nothing says
# so. This pass runs against the real server on EVERY start, after mysqld is up,
# and is meant for statements written to be idempotent — CREATE USER IF NOT
# EXISTS followed by an unconditional ALTER USER, GRANT, and so on.
#
# It runs in the background: mysqld keeps PID 1 and is never delayed by it. A
# failure here leaves the server running and logs at [ERROR] — that is the
# signal, since the alternative is the silent drift this exists to prevent.

ALWAYS_DIR='/docker-entrypoint-always.d'

docker_process_always_files() {
  local f
  for f in "$ALWAYS_DIR"/*; do
    case "$f" in
      *.sh)
        if [ -x "$f" ]; then
          mysql_note "$0: running $f"; "$f"
        else
          mysql_note "$0: sourcing $f"
          # shellcheck source=/dev/null
          . "$f"
        fi
        ;;
      *.sql)     mysql_note "$0: running $f"; docker_process_sql --database=mysql < "$f" ;;
      *.sql.bz2) mysql_note "$0: running $f"; bunzip2 -c "$f" | docker_process_sql --database=mysql ;;
      *.sql.gz)  mysql_note "$0: running $f"; gunzip  -c "$f" | docker_process_sql --database=mysql ;;
      *.sql.xz)  mysql_note "$0: running $f"; xzcat      "$f" | docker_process_sql --database=mysql ;;
      *.sql.zst) mysql_note "$0: running $f"; zstd  -dc  "$f" | docker_process_sql --database=mysql ;;
      *)         mysql_warn "$0: ignoring $f" ;;
    esac
  done
}

# The healthcheck account authenticates by the OS user on the other end of the
# socket (auth_socket, loaded in 30-variables.cnf), so it has no password to
# leak or guess and no network host. USAGE only, a few connections at most.
# Older datadirs carry it with the fixed password 'pong' on localhost,
# 127.0.0.1 and possibly 172.%.%.%: the ALTER and DROP replace those.
_mysql_healthcheck_sql() {
  cat <<-'EOSQL'
    CREATE USER IF NOT EXISTS 'ping'@'localhost' IDENTIFIED WITH auth_socket AS 'mysql';
    ALTER USER 'ping'@'localhost' IDENTIFIED WITH auth_socket AS 'mysql' WITH MAX_USER_CONNECTIONS 3;
    GRANT USAGE ON *.* TO 'ping'@'localhost';
    DROP USER IF EXISTS 'ping'@'127.0.0.1', 'ping'@'172.%.%.%';
EOSQL
}

# The healthcheck user has to exist on a datadir older than the healthcheck too.
# Local only (SQL_LOG_BIN=0): every node keeps its own.
mysql_ensure_healthcheck_user() {
  { echo 'SET @@SESSION.SQL_LOG_BIN=0;'; _mysql_healthcheck_sql; } | docker_process_sql --database=mysql
}

# XtraBackup ships in this image, so the server side it needs is set up here
# rather than left to whoever runs the backup: the mysqlbackup component that
# --page-tracking reads, and an account with the privileges a backup actually
# takes (the documented list is incomplete — page tracking also needs SELECT on
# mysql.component and SYSTEM_VARIABLES_ADMIN to set mysqlbackup.backupid, and
# --safe-slave-backup needs REPLICATION_SLAVE_ADMIN).
mysql_ensure_backup_support() {
  local have
  have="$(mysql_query_value "SELECT COUNT(*) FROM mysql.component WHERE component_urn='file://component_mysqlbackup'" 2>/dev/null || echo 0)"
  if [ "$have" = '0' ]; then
    mysql_note "Installing component_mysqlbackup (page-tracking incrementals)"
    docker_process_sql --database=mysql <<<"INSTALL COMPONENT 'file://component_mysqlbackup';"
  fi

  # 9.x replaces the connection_control plugin (8.4 loads it from its cnf) with
  # a component, which only INSTALL COMPONENT loads.
  if [ -e /usr/lib/mysql/plugin/component_connection_control.so ]; then
    have="$(mysql_query_value "SELECT COUNT(*) FROM mysql.component WHERE component_urn='file://component_connection_control'" 2>/dev/null || echo 0)"
    if [ "$have" = '0' ]; then
      mysql_note "Installing component_connection_control (failed-login throttling)"
      docker_process_sql --database=mysql <<<"INSTALL COMPONENT 'file://component_connection_control';"
    fi
  fi

  [ -n "${MYSQL_BACKUP_PASSWORD:-}" ] || return 0

  local pass="$MYSQL_BACKUP_PASSWORD"
  pass="${pass//\\/\\\\}"
  pass="${pass//\'/\\\'}"

  # localhost covers the socket (xtrabackup run inside this container), 127.0.0.1
  # a client on the same network namespace; MYSQL_BACKUP_HOST adds a remote one.
  local host
  for host in localhost 127.0.0.1 $MYSQL_BACKUP_HOST; do
    mysql_note "Ensuring backup user '${MYSQL_BACKUP_USER}'@'${host}'"
    docker_process_sql --database=mysql <<-EOSQL
      CREATE USER IF NOT EXISTS '${MYSQL_BACKUP_USER}'@'${host}' IDENTIFIED BY '${pass}';
      ALTER USER '${MYSQL_BACKUP_USER}'@'${host}' IDENTIFIED BY '${pass}';
      GRANT BACKUP_ADMIN, PROCESS, RELOAD, LOCK TABLES, REPLICATION CLIENT,
            REPLICATION_SLAVE_ADMIN, SYSTEM_VARIABLES_ADMIN ON *.* TO '${MYSQL_BACKUP_USER}'@'${host}';
      GRANT SELECT ON performance_schema.log_status TO '${MYSQL_BACKUP_USER}'@'${host}';
      GRANT SELECT ON performance_schema.keyring_component_status TO '${MYSQL_BACKUP_USER}'@'${host}';
      GRANT SELECT ON performance_schema.replication_group_members TO '${MYSQL_BACKUP_USER}'@'${host}';
      GRANT SELECT ON mysql.component TO '${MYSQL_BACKUP_USER}'@'${host}';
EOSQL
  done
}

mysql_query_value() {
  docker_process_sql --database=mysql --batch --skip-column-names <<<"$1"
}

mysql_bootstrap_on_start() {
  local timeout="${MYSQL_ALWAYS_TIMEOUT:-900}" waited=0 err=''

  while ! err="$(mysql_query_value 'SELECT 1' 2>&1 >/dev/null)"; do
    if [ "$waited" -ge "$timeout" ]; then
      mysql_err "start-time bootstrap: could not connect as root within ${timeout}s — ${ALWAYS_DIR} NOT applied. Last error: ${err}"
      return 1
    fi
    sleep 2
    waited=$(( waited + 2 ))
  done

  # super_read_only blocks root as well, which is the point of it on a standby:
  # its accounts and grants arrive over replication (or came with the CLONE),
  # they are not applied locally. read_only alone does not block root, so it is
  # not a reason to skip.
  if [ "$(mysql_query_value 'SELECT @@global.super_read_only' 2>/dev/null || echo 0)" = '1' ]; then
    mysql_note "start-time bootstrap: server is super_read_only, skipping (writes replicate from the primary)"
    return 0
  fi

  if [ -z "${MYSQL_HEALTHCHECK_DISABLE:-}" ]; then
    if ! mysql_ensure_healthcheck_user; then
      mysql_err "start-time bootstrap: could not create the 'ping' healthcheck user"
      return 1
    fi
  fi

  if ! mysql_ensure_backup_support; then
    mysql_err "start-time bootstrap: could not set up backup support (component / backup user)"
    return 1
  fi

  if ! docker_process_always_files; then
    mysql_err "start-time bootstrap FAILED — the server is up but ${ALWAYS_DIR} was not fully applied"
    return 1
  fi

  mysql_note "start-time bootstrap complete"
}

# Always runs: besides the healthcheck account it installs the backup and
# connection_control components and the backup account.
mysql_start_bootstrap() {
  mysql_bootstrap_on_start &
}

_mysql_want_help() {
  local arg
  for arg; do
    case "$arg" in
      -'?'|--help|--print-defaults|-V|--version) return 0 ;;
    esac
  done
  return 1
}

_main() {
  if [ "${1:0:1}" = '-' ]; then
    set -- mysqld "$@"
  fi

  if [ "$1" = 'mysqld' ] && ! _mysql_want_help "$@"; then
    mysql_note "Entrypoint script for MySQL Server ${MYSQL_VERSION} started."

    mysql_render_env_config
    mysql_render_sizing_config "$@"
    mysql_generate_ssl_certs
    mysql_check_config "$@"
    docker_setup_env "$@"
    docker_create_db_directories "$@"

    # Note: gosu is not installed in this image.
    # The container runs as USER mysql (see Dockerfile), so this block
    # is not reached. If root execution is needed, install gosu first.
    # if [ "$(id -u)" = "0" ]; then
    #   mysql_note "Switching to dedicated user 'mysql'"
    #   exec gosu mysql "$BASH_SOURCE" "$@"
    # fi

    if [ -z "$DATABASE_ALREADY_EXISTS" ]; then
      docker_verify_minimum_env
      ls /docker-entrypoint-initdb.d/ > /dev/null

      docker_init_database_dir "$@"

      mysql_note "Starting temporary server"
      docker_temp_server_start "$@"
      mysql_note "Temporary server started."

      mysql_socket_fix
      docker_setup_db
      docker_process_init_files /docker-entrypoint-initdb.d/*

      mysql_expire_root_user

      mysql_note "Stopping temporary server"
      docker_temp_server_stop
      mysql_note "Temporary server stopped"

      echo
      mysql_note "MySQL init process done. Ready for start up."
      echo
    else
      mysql_socket_fix
    fi

    # Backgrounded: waits for the server this exec is about to become, then
    # applies the start-time bootstrap. mysqld stays PID 1 and is not delayed.
    mysql_start_bootstrap
  fi

  exec "$@"
}

if ! _is_sourced; then
  _main "$@"
fi
