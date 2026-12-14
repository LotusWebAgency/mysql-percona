# Support and lifecycle

Image: [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona).
Platforms: `linux/amd64` and `linux/arm64`. Usage and configuration are in [README.md](README.md).

## Tags

| Tag | Contents |
|---|---|
| `latest` | The newest series, currently 9.7. Moves to a newer series when one is added. |
| `8.4`, `9.7` | The newest Percona Server release of that series. |
| `8.4.13-13`, `9.7.4-4` | One exact Percona Server release (these are the current ones). Republished in place by the weekly rebuild, with a new digest and the same tag, while it is the pinned release. |
| `<tag>-v3` | Each tag above built for a newer CPU baseline: `x86-64-v3` on amd64, `armv9-a` on arm64. |

Version tags are read out of the built image (`mysqld --version`) after the tests and the Trivy gate. A
tag cannot name a version the image does not contain.

The `-v3` images refuse to start on an amd64 CPU older than x86-64-v3. On arm64 they need Neoverse N2 or
V2 class cores (Graviton4, Axion, Cobalt 100, Grace) and die with `SIGILL` on older ones. See
[CPU baseline](README.md#cpu-baseline).

## Series

| Series | Percona Server | XtraBackup | Upstream support |
|---|---|---|---|
| 8.4 LTS | 8.4.13-13 | 8.4.0-8 | Follows Percona's LTS lifecycle. |
| 9.7 LTS | 9.7.4-4 | 9.7.2-3 | Follows Percona's LTS lifecycle. |

The image does not extend upstream support. Plan to move to a newer series before the one you run reaches
the end of its upstream life.

## Pinning

Name a series in production: `8.4` or `9.7`. The server upgrades a data directory on first start with a
newer release, and the upgrade is one-way. A `latest` that moves from 9.7 to a newer series would
upgrade your data on the next pull and restart. To stay on one release, pin the exact version tag. To get
the exact bytes you tested, pin the digest:

```dockerfile
FROM lotuswebagency/mysql-percona:8.4@sha256:...
```

Take a backup before any series or release change. Moving from 8.4 to 9.7 is a migration: see
[README.md](README.md#from-84-to-97).

## Rebuild cadence

CI rebuilds and republishes every tag on Mondays at 03:10 UTC, and on every merge to `main`. The runtime
packages (Wolfi's OpenSSL, jemalloc, libc, and the rest) are installed fresh on every build, so a rebuild
picks up Wolfi's security updates even when nothing in this repository changed. The Wolfi base image and
the Percona sources are pinned, and the toolchain lock is resolved once per ISO week.

Nothing publishes unless the tests, the ELF audit and the Trivy gate pass first. That is a check on the
new build, not a promise of compatibility with your application. A tag can change its Wolfi packages
between pulls, so pin the digest when you need the same bytes.

A new Percona release reaches the image when the pinned version in this repository moves to it. The
series tag then follows it, and a new version tag appears. The old version tag stays pullable but is not
rebuilt after that.

## What "supported" means

A tag is supported while it is being rebuilt: the series tags, `latest`, and the version tag of the
release currently pinned for each series. There is no long-term support line and no security patch
deadline beyond that. Security reports follow [SECURITY.md](SECURITY.md).

## Breaking changes

Anything that changes behavior you may depend on is described in the README under
[Migrating](README.md#migrating). The main ones are:

- A new series changes the data directory format one-way.
- MySQL 9 has no `mysql_native_password`. The 8.4 series enables it by default in this image.
- Removing a plugin or tool from the build (see [What is inside](README.md#what-is-inside)) counts as a
  breaking change.

## Getting help

Open an issue at
[github.com/LotusWebAgency/mysql-percona/issues](https://github.com/LotusWebAgency/mysql-percona/issues).
Include the tag and digest (`docker image inspect --format '{{.RepoDigests}}' <image>`), the `docker run`
or Compose settings, the container's memory and CPU limits, and the first `[ERROR]` lines of the server
log. Do not paste passwords or certificates.

Report suspected vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).

Problems in Percona Server itself (query results, optimizer behavior, replication bugs that also occur in
`percona/percona-server`) belong with Percona. We can help work out which side a problem is on.

