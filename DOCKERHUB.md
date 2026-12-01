# mysql-percona

Percona Server for MySQL 8.4 LTS and 9.7 LTS, compiled from sha256-pinned source on Wolfi
(`cgr.dev/chainguard/wolfi-base`, pinned by digest), with Percona XtraBackup included. The server is
built with profile-guided optimization (PGO) and link-time optimization (LTO), hardened at the ELF
level, and runs as UID 1001. The entrypoint sizes InnoDB and the thread pool from the container's
memory and CPU limits.

Docker Hub: [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona).
Source: [github.com/LotusWebAgency/mysql-percona](https://github.com/LotusWebAgency/mysql-percona).
Coming from `dementev/mysql-percona`? See [Migrating](https://github.com/LotusWebAgency/mysql-percona#migrating). Coming from
`percona/percona-server`? See [Coming from percona/percona-server](https://github.com/LotusWebAgency/mysql-percona#coming-from-perconapercona-server).

## Tags

| Tag | Meaning |
|---|---|
| `8.4.13-13`, `9.7.2-3` | Exact Percona Server version. Rebuilt weekly, so the same tag can carry newer Wolfi packages. |
| `8.4`, `9.7` | Series. Follows the newest release of that series. |
| `latest` | The newest series, currently `9.7`. |
| `<tag>-v3` | The same tags built for a newer CPU baseline, for example `8.4-v3`. See [CPU baseline](https://github.com/LotusWebAgency/mysql-percona#cpu-baseline). |

Every tag covers `linux/amd64` and `linux/arm64`. Version tags come from `mysqld --version` of the built
image, so a tag cannot name a version the image does not contain.

| Series | Percona Server | XtraBackup | Size (uncompressed) |
|---|---|---|---|
| `8.4` | 8.4.13-13 | 8.4.0-8 | about 307 MB |
| `9.7` | 9.7.2-3 | 9.7.2-3 | about 325 MB |

**Pin a series tag (`8.4` or `9.7`) for a database, never `latest`.** A newer server upgrades the data
directory on first start, and that upgrade is one-way: you cannot start the old series on the
upgraded files. Moving from 8.4 to 9.7 is a planned migration, not a tag bump. Take a backup first.

### CPU baseline

The default tags target `x86-64-v2` on amd64 and `armv8-a` on arm64, tuned for a generic CPU. They run on
every supported host.

The `-v3` tags target newer cores:

- **amd64:** `x86-64-v3` (AVX2, BMI2, FMA; Haswell and Zen 1 or newer). On an older CPU the server
  refuses to start with `this build requires an x86-64-v3 CPU` and exits with code 127.
- **arm64:** `armv9-a`, tuned for Neoverse V2. It needs Neoverse N2 or V2 class cores: AWS Graviton4, Google
  Axion, Azure Cobalt 100, NVIDIA Grace. There is no startup check on arm64, so an older core dies with
  `SIGILL`. Graviton2 and Graviton3, Ampere Altra and Apple silicon must use the default tag.

XtraBackup and the client tools always use the baseline. In our sysbench runs `-v3` showed no gain over the
baseline build, so measure before you use it.

## What is inside

- **Server:** Percona Server for MySQL from the upstream tarball pinned by version and SHA-256. Five small
  patches on 8.4 and three on 9.7 make it build on OpenSSL 4 and the compiler used; they are listed in
  [`patches/README.md`](https://github.com/LotusWebAgency/mysql-percona/blob/main/patches/README.md).
- **Backups:** XtraBackup of the same series (`xtrabackup`, `xbstream`, `xbcloud`, `xbcloud_osenv`, `xbcrypt`) and
  `component_mysqlbackup` for page-tracking incrementals.
- **Build:** `-O3`, PGO trained with Percona's MTR profile suite plus a sysbench OLTP run over TLS, and LTO.
  jemalloc is linked in.
- **Client tools:** `mysql`, `mysqladmin`, `mysqlbinlog`, `mysqlcheck`, `mysqldump`, `mysqlimport`,
  `mysqlshow`, `mysql_config_editor`, `mysql_tzinfo_to_sql`, `my_print_defaults`, `ibd2sdi`, `innochecksum`.
  Not shipped: `myisam*`, `mysqlslap`, `mysql_secure_installation`, `mysql_migrate_keyring`, `perror`.
- **Left out:** MyRocks, NDB, MySQL Router, the LDAP, SASL, Kerberos, PAM, FIDO, WebAuthn and OCI
  authentication plugins, Percona telemetry, and the PMM client (run `percona/pmm-client` as a sidecar).
- **Base:** Wolfi with busybox and `bash`. Setuid bits and the network, login and privilege busybox applets
  are removed. `apk` and `adduser` stay for derived images.

## Image contract

- User `mysql`, UID and GID 1001 (numeric, so Kubernetes `runAsNonRoot` works). Port `3306`; the X Plugin
  port `33060` is off; the admin port `33062` listens on `127.0.0.1` only.
- Volume `/var/lib/mysql`. Socket `/var/run/mysqld/mysqld.sock`. Entrypoint
  `/usr/local/bin/docker-entrypoint.sh`, command `mysqld`.
- Healthcheck built in: every 10 s, timeout 3 s, start period 60 s, 3 retries.
- Other directories: `/docker-entrypoint-initdb.d`, `/docker-entrypoint-always.d`, `/backup`,
  `/var/lib/mysql-files`, `/var/log/mysql`, `/tmp-replica`, `/etc/mysql/ssl`.
- Labels: `com.lotuswebagency.percona-server`, `.percona-xtrabackup`, `.uarch`, `.pgo`.

## Quick start

```sh
docker run -d --name db \
  --memory 2g --cpus 2 \
  -e MYSQL_ROOT_PASSWORD=change-me \
  -e MYSQL_DATABASE=app \
  -e MYSQL_USER=app \
  -e MYSQL_PASSWORD=change-me-too \
  -v mysql-data:/var/lib/mysql \
  lotuswebagency/mysql-percona:8.4
```

On an empty data directory you must set one of `MYSQL_ROOT_PASSWORD`, `MYSQL_ALLOW_EMPTY_PASSWORD` or
`MYSQL_RANDOM_ROOT_PASSWORD`. The generated password is printed to the log.

With Compose, a secret file, and limits that the entrypoint reads:

```yaml
services:
  db:
    image: lotuswebagency/mysql-percona:8.4
    restart: unless-stopped
    mem_limit: 4g          # buffer pool and redo log: 2 GB each
    cpus: 2                # thread pool size: 2
    environment:
      MYSQL_ROOT_PASSWORD_FILE: /run/secrets/mysql_root_password
      MYSQL_DATABASE: app
    secrets:
      - mysql_root_password
    volumes:
      - mysql-data:/var/lib/mysql
  app:
    image: your/app
    depends_on:
      db:
        condition: service_healthy   # the image's built-in healthcheck

secrets:
  mysql_root_password:
    file: ./secrets/mysql_root_password   # readable by UID 1001

volumes:
  mysql-data:
```

Files in `/docker-entrypoint-initdb.d` (`.sh`, `.sql`, and `.sql` compressed with gz, bz2, xz or zstd) run
once, when the data directory is created. Files in `/docker-entrypoint-always.d` run on every start (see
Start-time bootstrap below).

## Configuration

### Config files

`/etc/my.cnf` includes four directories, in this order. A later file wins.

| Directory | Purpose |
|---|---|
| `/etc/mysql/mysql.conf.d/` | Image defaults. Do not edit; override them below. |
| `/etc/mysql/conf.d/` | Your files. Mount a directory of `*.cnf` here. |
| `/etc/my.cnf.d/` | Also read, because `percona/percona-server` uses it. |
| `/etc/mysql/env.d/` | Written by the entrypoint from the environment variables below. Read last of the option files. |

Server defaults the image sets, so you do not have to:

- `utf8mb4` with `utf8mb4_0900_ai_ci`, GTID on (`gtid_mode`, `enforce_gtid_consistency`,
  `log_replica_updates`), and strict SQL mode (`STRICT_TRANS_TABLES`, `STRICT_ALL_TABLES`, `NO_ZERO_IN_DATE`,
  `NO_ZERO_DATE`, `ERROR_FOR_DIVISION_BY_ZERO`, `NO_ENGINE_SUBSTITUTION`).
- `thread_handling = pool-of-threads`, `skip-name-resolve`, `local_infile = OFF`.
- `bind-address = *` (IPv4 and IPv6), port 3306, `mysqlx = 0`.
- `innodb_numa_interleave = OFF`: Percona's default logs an `mbind` error for every chunk when the container
  lacks `CAP_SYS_NICE`. Set it to `ON` in your own file if you grant the capability.
- On 8.4, `mysql_native_password = ON`. MySQL 9 removed that plugin.

### Environment variables

Variables that carry a value also have a `_FILE` form that reads it from a file, for Docker secrets, for
example `MYSQL_ROOT_PASSWORD_FILE`. Setting both a variable and its `_FILE` form is an error. The on/off
switches (`MYSQL_ALLOW_EMPTY_PASSWORD`, `MYSQL_RANDOM_ROOT_PASSWORD`, `MYSQL_ONETIME_PASSWORD`,
`MYSQL_INITDB_SKIP_TZINFO`, `MYSQL_HEALTHCHECK_DISABLE`) and `MYSQL_ALWAYS_TIMEOUT` have none. Values are
escaped before they reach SQL.

| Variable | Default | Effect |
|---|---|---|
| `MYSQL_ROOT_PASSWORD` | | Root password. One of the three root options is required on an empty data directory. |
| `MYSQL_ALLOW_EMPTY_PASSWORD` | | Any non-empty value allows an empty root password. |
| `MYSQL_RANDOM_ROOT_PASSWORD` | | Any non-empty value generates a root password and prints it to the log. |
| `MYSQL_ROOT_HOST` | `%` | Host part of the root account. `localhost` means no remote root. |
| `MYSQL_DATABASE` | | Database to create on first start. |
| `MYSQL_USER`, `MYSQL_PASSWORD` | | Account created with all privileges on `MYSQL_DATABASE`. `MYSQL_USER` cannot be `root`. |
| `MYSQL_ONETIME_PASSWORD` | | Any non-empty value expires the root password after init. |
| `MYSQL_INITDB_SKIP_TZINFO` | | Any non-empty value skips loading the time zone tables. |
| `MYSQL_BACKUP_PASSWORD` | | Creates the backup account (below) with this password. |
| `MYSQL_BACKUP_USER` | `xtrabackup` | Backup account name. Letters, digits and `_` only. |
| `MYSQL_BACKUP_HOST` | | An extra host pattern for the backup account, for CLONE or remote backups. |
| `MYSQL_HEALTHCHECK_DISABLE` | | Any non-empty value skips creating the `ping` account. |
| `MYSQL_ALWAYS_TIMEOUT` | `900` | Seconds the start-time bootstrap waits for the server. |
| `MYSQL_SERVER_ID` | | Non-negative integer. Written to `env.d/99-env.cnf`. |
| `MYSQL_REPORT_HOST` | | `report_host` for replication. |
| `MYSQL_READ_ONLY`, `MYSQL_SUPER_READ_ONLY` | | `ON` or `OFF`. Also accepts `1`, `0`, `true`, `false`, `yes`, `no`. |
| `MYSQL_INNODB_BUFFER_POOL_SIZE` | auto | Digits with `K`, `M` or `G`. See [Sizing](https://github.com/LotusWebAgency/mysql-percona#sizing-from-container-limits). |
| `MYSQL_INNODB_REDO_LOG_CAPACITY` | auto | Digits with `K`, `M` or `G`. |
| `MYSQL_THREAD_HANDLING` | `pool-of-threads` | `pool-of-threads` or `one-thread-per-connection`. |
| `MYSQL_THREAD_POOL_SIZE` | auto | Positive integer. Used with `pool-of-threads`. |

A bad value stops the start with an error.

### Sizing from container limits

On every start the entrypoint reads the cgroup limits and writes `/etc/mysql/env.d/50-sizing.cnf`.
Precedence, highest first: an option on the `mysqld` command line, then the environment variable (it is
written to `env.d`, the last option file read), then a value in your cnf files, then the automatic value.

| Setting | Automatic value |
|---|---|
| `innodb_buffer_pool_size` | 50% of the container memory limit, rounded down to a multiple of chunk size times instances, at least 128 MB. One instance per GB of pool, 1 to 8. |
| `innodb_redo_log_capacity` | The buffer pool size, capped at 8 GB. Left to you if your cnf sets the buffer pool, `innodb_log_file_size` or `innodb_redo_log_capacity`. |
| `thread_pool_size` | The CPU quota (`--cpus`, rounded up, never above the CPUs the container sees). |

Example: `--memory=2g --cpus=2` gives a 1024 MB buffer pool, a 1024 MB redo log and a pool size of 2.

Edge cases:

- **No memory limit.** InnoDB keeps 128 MB and the entrypoint logs `No container memory limit`. Set
  `MYSQL_INNODB_BUFFER_POOL_SIZE` yourself.
- **`innodb_dedicated_server`.** It sizes from host RAM, which is wrong inside a container limit. The
  entrypoint warns if you set it, and stops if you combine it with `MYSQL_INNODB_*` variables.
- **Read-only `env.d`.** With sizing variables set, the entrypoint stops. Otherwise it warns.

### Start-time bootstrap

After `mysqld` is up, on every start and in the background, the entrypoint applies idempotent setup. It is
skipped when the server is `super_read_only`, because those writes arrive through replication. A failure is
logged at `[ERROR]` and does not stop `mysqld`.

- **Healthcheck account.** `'ping'@'localhost'` uses `auth_socket AS 'mysql'`, has `USAGE` only and
  `MAX_USER_CONNECTIONS 3`, and has no password and no network host. The healthcheck connects over the
  socket as this account. The older password-based `ping` accounts on `127.0.0.1` and `172.%.%.%` are dropped.
  `MYSQL_HEALTHCHECK_DISABLE` turns this off, which also removes the working healthcheck.
- **Components.** `component_mysqlbackup` for page tracking. On 9.x, `component_connection_control`.
- **Backup account.** When `MYSQL_BACKUP_PASSWORD` is set, the account exists for `localhost`, `127.0.0.1`,
  and `MYSQL_BACKUP_HOST` if set, with the grants XtraBackup and CLONE need (`BACKUP_ADMIN`, `PROCESS`,
  `RELOAD`, `LOCK TABLES`, `REPLICATION CLIENT`, and read access to a few status tables).
- **Always files.** `/docker-entrypoint-always.d/*` (`.sh`, `.sql`, and the compressed `.sql` forms) run in
  name order on every start. Write them to be idempotent: `CREATE USER IF NOT EXISTS`, then an
  unconditional `ALTER USER`.

### TLS

On first start, if `/etc/mysql/ssl/server-cert.pem` does not exist, the entrypoint creates a throwaway CA
(ECDSA P-256, 3650 days) and signs a server certificate for `localhost` and `127.0.0.1`. The CA key is
deleted right after signing. Files: `ca.pem`, `server-cert.pem`, `server-key.pem`. There is no client
certificate.

That suits `ssl-mode=VERIFY_CA` with `ca.pem` copied to the client. For `VERIFY_IDENTITY`, mount your own
certificate, key and CA at those three paths. TLS 1.2 and 1.3 are on; TLS 1.2 is limited to ECDHE with
AES-GCM or ChaCha20-Poly1305. `require_secure_transport` is off: turn it on in your cnf for production.

### Read-only root filesystem

The image starts with `--read-only`, all capabilities dropped and `no-new-privileges`. The data directory
is a volume. Everything else the server writes goes to tmpfs mounts that UID 1001 owns:

```sh
docker run -d --name db \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /tmp:mode=1777 \
  --tmpfs /var/run/mysqld:uid=1001,gid=1001,mode=0750 \
  --tmpfs /etc/mysql/env.d:uid=1001,gid=1001,mode=0750 \
  --tmpfs /etc/mysql/ssl:uid=1001,gid=1001,mode=0750 \
  --tmpfs /var/log/mysql:uid=1001,gid=1001,mode=0750 \
  --tmpfs /tmp-replica:uid=1001,gid=1001,mode=0750 \
  -e MYSQL_ROOT_PASSWORD=change-me \
  -v mysql-data:/var/lib/mysql \
  lotuswebagency/mysql-percona:8.4
```

A tmpfs for `/etc/mysql/ssl` means a new throwaway certificate on every start.

## Performance

Relative numbers from sysbench on a 12-thread Xeon, measured while the image was built. Your hardware and
workload will differ.

| Change | Result |
|---|---|
| PGO against a build without it | Without PGO the server was 18 to 25% slower than Percona's own packages. With PGO it matches them within +0 to 1.6%. |
| OLTP training on top of MTR-only training | sysbench OLTP +5 to 10%. Untrained `select_random_points` and `select_random_ranges` +3%. TPC-C within 1% (contention-bound at scale 8). |
| `-O3 -fno-plt -fno-semantic-interposition` | +6.5 to 11% on sysbench, +7 to 9% on a held-out set. |
| Buffer pool at 50% of memory against the 128 MB default | On disk with durable settings: +20 to 44% reads, +63 to 200% writes. |
| Thread pool sized to the CPU quota, under `--cpus=4` | +81 to 98% `point_select` and +9 to 15% `read_write` at 16 to 512 connections, with lower p95 than thread-per-connection. A pool sized to all visible CPUs gained about 0 to 24%. |
| Hardening cost | The hardened 8.4 build with MTR-only PGO was level with `percona/percona-server` (within 2%). |

`_GLIBCXX_ASSERTIONS` is off (it costs about 4%), and `performance_schema` stays on (off gains 3 to 8%, but PMM needs it).

## Security

- **Smaller attack surface.** The authentication plugins listed under What is inside are not built, and only the listed clients ship. libcurl is a
  static HTTPS-only build, so the image has no LDAP, Kerberos or SASL libraries.
- **Compiler hardening.** GCC's `-fhardened` set spelled out without `_GLIBCXX_ASSERTIONS`: stack protector,
  stack clash protection, `_FORTIFY_SOURCE=3`, `-ftrivial-auto-var-init=zero`, PIE, full RELRO, immediate
  binding and a non-executable stack. On amd64 the link fails if any object lacks CET (IBT and SHSTK). On
  arm64 the build uses `-mbranch-protection=standard` (BTI and PAC).
- **Account hygiene.** Root is `'root'@'%'` by default, as in the docker-library images. Set
  `MYSQL_ROOT_HOST=localhost` for no remote root. The healthcheck account cannot log in over TCP.
- **Brute force.** `connection_control` is on: after 5 failed connections from an account and host,
  further attempts are delayed, up to 30 seconds.
- **Admin port.** `admin_address` is `127.0.0.1`, port 33062, with the same TLS settings.
- **Off by choice.** `require_secure_transport` and `validate_password` are off. Enable them in your cnf.
- **No finite-field DH.** The system OpenSSL 4 has no finite-field Diffie-Hellman, so TLS 1.2 DHE suites are
  not offered. Clients that only speak DHE cannot connect. This is deliberate.

### Verifying images

Every published image is scanned with Trivy before it is pushed (the build fails on any fixable HIGH or
CRITICAL finding), signed with Cosign keyless signing, and carries an SBOM and SLSA provenance
(`mode=max`).

```sh
cosign verify lotuswebagency/mysql-percona:8.4 \
  --certificate-identity 'https://github.com/LotusWebAgency/mysql-percona/.github/workflows/ci.yml@refs/heads/main' \
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com'
```

Verify by digest in production. The weekly rebuild moves the tag. The SBOM and provenance are attached to
each image in the registry.

## Backups

XtraBackup runs inside the same container, at the same version as the server. Set `MYSQL_BACKUP_PASSWORD`
to create the account and mount a volume at `/backup`. These commands run in the test suite against both
series:

```sh
BKP='--user=xtrabackup --password=<backup password>'

# Full backup and prepare
docker exec db xtrabackup $BKP --backup --target-dir=/backup/full
docker exec db xtrabackup --prepare --target-dir=/backup/full
# Restore into an empty datadir with the server stopped:
#   cp -a /backup/full/. /var/lib/mysql/ && rm -f /var/lib/mysql/xtrabackup_* /var/lib/mysql/backup-my.cnf

# Page-tracking incremental (prepare the base with --apply-log-only first)
docker exec db xtrabackup $BKP --backup --page-tracking --register-redo-log-consumer \
  --incremental-basedir=/backup/full --target-dir=/backup/inc
docker exec db xtrabackup --prepare --apply-log-only --target-dir=/backup/full
docker exec db xtrabackup --prepare --target-dir=/backup/full --incremental-dir=/backup/inc

# Streamed and compressed
docker exec db sh -c 'xtrabackup --backup --user=xtrabackup --password=... \
  --stream=xbstream --compress=zstd --target-dir=/backup/tmp > /backup/stream.xbs'
docker exec db sh -c 'xbstream -x --decompress -C /backup/restore < /backup/stream.xbs'

# From a replica
docker exec replica xtrabackup $BKP --backup --safe-slave-backup --slave-info --target-dir=/backup/replica
```

**Point in time:** restore a prepared backup, start the server, then replay the source's binary logs over
it: `mysqlbinlog /backup/binlogs/binlog.0* | mysql -uroot`.

**CLONE:** the `clone` plugin is loaded. On the recipient, run
`SET GLOBAL clone_valid_donor_list='donor:3306'; CLONE INSTANCE FROM 'xtrabackup'@'donor':3306 IDENTIFIED BY '...';`.
CLONE ends by restarting the server, so run the recipient with `--restart unless-stopped`; you will see
`ERROR 3707`. To make it a replica, run `RESET PERSIST; RESET REPLICA ALL;` and then
`CHANGE REPLICATION SOURCE TO ... SOURCE_AUTO_POSITION=1, SOURCE_SSL=1`. `SOURCE_SSL=1` is required
because `caching_sha2_password` refuses plaintext connections.

## Migrating

### From `dementev/mysql-percona`

A drop-in successor: the UID and GID (1001), data directory, `/docker-entrypoint-*.d` directories and
`MYSQL_*` variables match. The tests start this image on a data directory created by
`dementev/mysql-percona:8.4.11-12` and check the data, users, GTID state and clone plugin. What changes:

- Wolfi instead of Debian: no `apt`, `useradd` or `groupadd`; use `apk`, `adduser` and `addgroup`.
- jemalloc is linked in. Remove any `LD_PRELOAD` you copied.
- InnoDB is sized from the container limits (the old image kept 128 MB), and `thread_handling` is
  `pool-of-threads`. Set `MYSQL_THREAD_HANDLING=one-thread-per-connection` for the old behavior.
- `ping` now uses `auth_socket`, and its old TCP accounts (password `pong`) are dropped.
- `connection_control` is on, TLS 1.2 is ECDHE with AEAD only, and the admin port `33062` is new.
- Some client tools are gone (see What is inside). 9.x has no `mysql_native_password`.

### Coming from `percona/percona-server`

A data directory from `percona/percona-server` starts here. Differences to expect:

- **Config directory.** `/etc/my.cnf.d` is read, as there. Files you mount there keep working. The image
  also reads `/etc/mysql/conf.d`.
- **Socket.** `/var/run/mysqld/mysqld.sock`, as in the docker-library layout. The path differs from
  `percona/percona-server`, so point clients and scripts at it.
- **No X Plugin.** Port `33060` is off. Remove it from your publish list if you use it.
- **Telemetry component.** A data directory created by `percona/percona-server` has
  `component_percona_telemetry` registered. This image does not ship it, so every start logs two
  `[ERROR]` lines about it until you remove it once:

  ```sql
  UNINSTALL COMPONENT 'file://component_percona_telemetry';
  ```

### From 8.4 to 9.7

The server upgrades the data directory on first start, and it cannot go back. Back up, rehearse the restore
on 9.7, and move accounts off `mysql_native_password` (removed in MySQL 9) first.

## Tests

Every build runs, before it is pushed: 32 backup and restore checks
([`tests.sh`](https://github.com/LotusWebAgency/mysql-percona/blob/main/tests.sh)), an upgrade from a previous image's data directory, a read-only
run and the sizing cases ([`tests/compat.sh`](https://github.com/LotusWebAgency/mysql-percona/blob/main/tests/compat.sh)), the `-v3` refusal on an old
CPU ([`tests/uarch.sh`](https://github.com/LotusWebAgency/mysql-percona/blob/main/tests/uarch.sh)), a binary hardening audit
([`tests/elf-audit.sh`](https://github.com/LotusWebAgency/mysql-percona/blob/main/tests/elf-audit.sh)) and a Trivy scan
([`tests/scan.sh`](https://github.com/LotusWebAgency/mysql-percona/blob/main/tests/scan.sh)).

## Related images

| Image | Role |
|---|---|
| [`dementev/angie`](https://hub.docker.com/r/dementev/angie) | Reverse proxy and TLS terminator |
| [`dementev/nginx`](https://hub.docker.com/r/dementev/nginx) | Static sites and SPAs behind that proxy |
| [`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) | PHP 7.0 to 8.5 compiled from source with PGO, hardened |
| [`lotuswebagency/nginx-nodejs`](https://hub.docker.com/r/lotuswebagency/nginx-nodejs) | Rootless Node.js runtime behind Nginx with sanitized logs and optional Loki delivery |
| **[`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona)** (this image) | Percona Server for MySQL 8.4 LTS and 9.7 LTS with XtraBackup, built from source with PGO, hardened |
| [`dementev/mysql-percona`](https://hub.docker.com/r/dementev/mysql-percona) | The earlier Debian-based image, superseded by this one |
| [`dementev/adminer`](https://hub.docker.com/r/dementev/adminer) | Adminer 6 with every supported driver |

## Maintainer and license

Built and maintained by [Vasilii Dementev](https://vasiliidementev.com) at
[Lotus Web Agency](https://lotuswebagency.com). Issues and pull requests:
[github.com/LotusWebAgency/mysql-percona](https://github.com/LotusWebAgency/mysql-percona). Security reports:
[SECURITY.md](https://github.com/LotusWebAgency/mysql-percona/blob/main/SECURITY.md). Tag lifecycle and rebuild cadence:
[SUPPORT.md](https://github.com/LotusWebAgency/mysql-percona/blob/main/SUPPORT.md).

Packaging in this repository is MIT licensed, see [LICENSE](https://github.com/LotusWebAgency/mysql-percona/blob/main/LICENSE). The images contain
Percona Server for MySQL and Percona XtraBackup under the GNU General Public License, version 2. License
texts are in `/usr/share/licenses/percona-server/` and `/usr/share/licenses/percona-xtrabackup/`. The
corresponding source is described in [NOTICE](https://github.com/LotusWebAgency/mysql-percona/blob/main/NOTICE). Other packages come from Wolfi under
their own licenses.
