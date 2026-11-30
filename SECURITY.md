# Security policy

## Reporting a vulnerability

Report privately, not in a public issue. Use
[GitHub private vulnerability reporting](https://github.com/LotusWebAgency/mysql-percona/security/advisories/new)
on this repository.

Useful in a report: the tag or digest, the CVE or a reproduction, and what an attacker gets. If you
have a fix, a pull request is welcome, but send the report first.

## How fixes ship

Fixes ship as a rebuild of the current tags, so `docker pull` is the upgrade path.

- **Wolfi packages** (the base, OpenSSL, jemalloc, and the other runtime libraries): the Monday rebuild
  installs the current packages. A fixable HIGH or CRITICAL finding in them blocks publishing until a
  rebuild picks up the fix.
- **Percona Server and XtraBackup:** a fix reaches the image when Percona releases it and the pinned
  version in this repository moves to that release. The new release gets a new version tag.
- **Our own code** (entrypoint, config, patches, build scripts): fixed in this repository and published
  by the next build from `main`.

Tag lifecycle and rebuild cadence: [SUPPORT.md](SUPPORT.md).

## What is automated

Every build runs a Trivy scan against the finished image and fails on any fixable HIGH or CRITICAL
finding, so such an image is not published. The scan is
[`tests/scan.sh`](tests/scan.sh), the same script you can run locally. No findings are suppressed: the
repository has no `.trivyignore`.

The base image, `cgr.dev/chainguard/wolfi-base`, is pinned by digest, and a Renovate configuration in
the repository proposes digest updates ahead of the Monday rebuild. The Percona Server and XtraBackup
sources are pinned by version and SHA-256 in [`patches/series.json`](patches/series.json).

Trivy reads the apk database. It does not see what is compiled into the binaries: the libcurl built
statically into the server (version pinned in the `Dockerfile`), and the third-party libraries that
Percona's source tree bundles. For those, the pinned source version is the record. Check Percona's
release notes for their fixes.

Each build also runs the ELF audit ([`tests/elf-audit.sh`](tests/elf-audit.sh)) on the shipped binaries
for PIE, RELRO, immediate binding, a non-executable stack, CET on amd64, and BTI and PAC on arm64.

Only `main` (on push, schedule or manual run) publishes to Docker Hub. Pull requests build and test and never
reach Docker Hub; pull requests from this repository and `develop` push build stages and test images to GHCR.

## Verifying what you pulled

Published digests carry an SBOM, SLSA provenance (`mode=max`) and a keyless Cosign signature. The build
verifies its own signature before it finishes.

```sh
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity 'https://github.com/LotusWebAgency/mysql-percona/.github/workflows/ci.yml@refs/heads/main' \
  lotuswebagency/mysql-percona:8.4
```

Verify by digest, not by tag, in production. The tag moves every week.

## Scope

In scope: anything shipped from this repository, and anything in a published
`lotuswebagency/mysql-percona` image that we add or change. That includes the entrypoint, the shipped
configuration, the patches, the build scripts, the CI workflow, and the way packages are assembled.

Out of scope:

- Vulnerabilities in Percona Server, XtraBackup or MySQL themselves. Report those to
  Percona or Oracle, and tell us so we can pin or patch around them. We build
  from their source and patch only what OpenSSL 4 and the compiler need.
- Findings that need an already-compromised host or Docker daemon.
- A tag or version that is no longer rebuilt (see [SUPPORT.md](SUPPORT.md)). That is a documented
  property of the tag.
- Behavior documented in the [README](README.md) as a default you can change: root accounts on host `%`,
  `require_secure_transport` and `validate_password` off, and the throwaway TLS certificate. Hardening
  these is the operator's choice.

In scope even though it is a configuration feature: a bypass of `connection_control`, of the limits on
the `ping` healthcheck account, or of the read-only root and dropped-capabilities run mode.
