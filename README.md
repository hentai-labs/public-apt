# hentai-labs public apt repository

Signed apt repository for the `caddy-hetzner` package, served from GitHub
Pages: **https://hentai-labs.github.io/public-apt/**

- Suites: `bookworm` (Debian 12) and `trixie` (Debian 13), architectures
  `amd64` and `arm64`. Each suite ships a `binary-amd64` and a `binary-arm64`
  package index over the same package pool; apt picks the entry for the host
  architecture automatically from the `Architectures` field of `Release`.
- Package: `caddy-hetzner` — the Caddy web server built from upstream source
  with the Hetzner DNS provider module compiled in (`dns.providers.hetzner`),
  so automatic HTTPS can solve ACME DNS-01 challenges through the Hetzner DNS
  API without any dynamic module loading. Built separately per architecture
  (amd64 on the regular GitHub-hosted runner, arm64 natively on GitHub's
  ARM64 runner), with the same pins and checks on both.
- Current pins: Caddy `v2.11.9`, `github.com/caddy-dns/hetzner/v2@v2.0.1`
  (built with `xcaddy v0.4.7`, packaged with `nfpm v2.49.2`).
- Signing key: `keyring.asc` at the site root —
  fingerprint `77D9 B32C 7AA5 F1B4 5297 E53A B8E7 7594 E19F B84B`,
  uid `hentai-labs public-apt signing` (expires 2031-12-27).

## Install

Debian 12 (bookworm) and Debian 13 (trixie) on `amd64` or `arm64`
(including Armbian on a Debian bookworm arm64 userland — use the same
keyring and sources line, no `[arch=...]` restriction needed):

```sh
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://hentai-labs.github.io/public-apt/keyring.asc | sudo tee /etc/apt/keyrings/hentai-labs-public-apt.asc >/dev/null
sudo chmod 0644 /etc/apt/keyrings/hentai-labs-public-apt.asc
echo "deb [signed-by=/etc/apt/keyrings/hentai-labs-public-apt.asc] https://hentai-labs.github.io/public-apt/ $(. /etc/os-release && echo "$VERSION_CODENAME") main" | sudo tee /etc/apt/sources.list.d/hentai-labs-public-apt.list
sudo apt update
sudo apt install caddy-hetzner
```

`$(. /etc/os-release && echo "$VERSION_CODENAME")` resolves to `bookworm` on
Debian 12 and `trixie` on Debian 13. On an `arm64` host `apt install
caddy-hetzner` installs the `arm64` package (check with `apt-cache policy
caddy-hetzner`; the candidate line ends in `arm64 Packages`). `v2.11.9-1` was
published before `arm64` support existed and is `amd64`-only; `arm64` hosts
install from `v2.11.9-2` on.

### Package details

- The package `Conflicts` with, `Replaces` and `Provides` Debian's `caddy`
  package. If the distribution `caddy` package is installed, `apt install
  caddy-hetzner` replaces it (your `/etc/caddy/Caddyfile` is a conffile and is
  kept on upgrade; back it up if you want to be safe).
- Files (identical layout on both architectures; only the binary and the
  files generated from it — completions, man page, changelog — differ):
  - `/usr/bin/caddy` — static `linux/amd64` or `linux/arm64` binary:
    `caddy version` reports `v2.11.9`, `caddy list-modules` contains
    `dns.providers.hetzner v2.0.1`.
  - `/lib/systemd/system/caddy.service` and
    `/lib/systemd/system/caddy-api.service` — Debian's unit files with one
    deliberate change: `--environ` removed from `ExecStart` (see Provenance).
  - `/etc/caddy/Caddyfile` — stock Debian/upstream Caddyfile (conffile).
  - `/usr/share/bash-completion/completions/caddy`,
    `/usr/share/zsh/vendor-completions/_caddy`,
    `/usr/share/fish/vendor_completions.d/caddy.fish`, man pages under
    `/usr/share/man/man8/`, and `/usr/share/doc/caddy-hetzner/`.
- Service account and state: system user/group `caddy` (home
  `/var/lib/caddy`, shell `/usr/sbin/nologin`, added to `www-data` when that
  group exists), `/var/log/caddy`. The main unit runs
  `caddy run --config /etc/caddy/Caddyfile`; `caddy-api.service` runs
  `caddy run --resume` for API-driven configurations. Neither passes
  `--environ` (see the token section below).
- The package ships no configuration beyond the stock Caddyfile and no
  credentials. The Hetzner DNS API token is never part of this repository, the
  package or the site.

## Minimal Hetzner DNS TLS example

`/etc/caddy/Caddyfile`:

```caddyfile
example.com {
	tls {
		dns hetzner {env.HETZNER_DNS_API_TOKEN}
	}
	root * /usr/share/caddy
	file_server
}
```

The token is read from the process environment: systemd hands the variables
of the unit's `EnvironmentFile=`/`Environment=` settings to the `caddy`
process, and the Caddyfile reads them with `{env.HETZNER_DNS_API_TOKEN}` —
no Caddy flag is involved (`--environ` does not pass anything through, it
only prints the environment to the log). The shipped units therefore
deliberately do **not** pass `--environ`: it would write
`HETZNER_DNS_API_TOKEN` into the journal (`journalctl -u caddy`) on every
start. `caddy-hetzner` up to `2.11.9-2` still carried Debian's
`ExecStart=... run --environ ...`; upgrade to `2.11.9-3` or later and
check the journal for the token before rotating it. Supply the token per
host, for example with a systemd drop-in (`sudo systemctl edit caddy`):

```ini
[Service]
EnvironmentFile=/etc/caddy/hetzner.env
```

with `/etc/caddy/hetzner.env` containing
`HETZNER_DNS_API_TOKEN=<project-scoped Hetzner DNS API token>` and permissions
`0600` owned by root. Restart with `sudo systemctl restart caddy`. The token is
never written to the repository.

## Version pinning and rollback

List available versions:

```sh
sudo apt update
apt-cache madison caddy-hetzner
```

Install a specific version:

```sh
sudo apt install caddy-hetzner=2.11.9-1
```

The repository keeps only the **5 most recently published Debian versions**
in `pool/`, counted over the union of versions across both architectures;
every architecture's `.deb` of a kept version is kept together (and a version
published for one architecture only, like the `amd64`-only `2.11.9-1`, is kept
as that single `.deb`). On every publish the previous per-architecture indexes
are fetched from this site, the existing packages are re-collected, the new
`amd64` and `arm64` packages are added (publishing requires both), only the
newest 5 Debian versions (always including the one being released) are kept,
and both architectures' indexes are rebuilt from the resulting pool. Rollback
(`apt install caddy-hetzner=<older-version>`) works within that 5-release
window; anything older has been removed from the pool and from the index.

## Verify the repository metadata manually

```sh
tmp=$(mktemp -d)
gpg --homedir "$tmp" --import /etc/apt/keyrings/hentai-labs-public-apt.asc
for suite in bookworm trixie; do
  curl -fsSL -o "$tmp/InRelease"  "https://hentai-labs.github.io/public-apt/dists/$suite/InRelease"
  curl -fsSL -o "$tmp/Release"    "https://hentai-labs.github.io/public-apt/dists/$suite/Release"
  curl -fsSL -o "$tmp/Release.gpg" "https://hentai-labs.github.io/public-apt/dists/$suite/Release.gpg"
  gpg --homedir "$tmp" --verify "$tmp/InRelease"
  gpg --homedir "$tmp" --verify "$tmp/Release.gpg" "$tmp/Release"
done
rm -r "$tmp"
```

Both suites must report `Good signature from "hentai-labs public-apt signing"`
with primary key fingerprint `77D9B32C7AA5F1B45297E53AB8E77594E19FB84B`.
`Release` carries `Suite`/`Codename` set to the suite name, `Architectures:
amd64 arm64`, `Components: main` and the checksums of
`main/binary-amd64/Packages`, `main/binary-amd64/Packages.gz`,
`main/binary-arm64/Packages` and `main/binary-arm64/Packages.gz`.

## Repository layout

```
keyring.asc                                        public signing key (verification)
pool/main/c/caddy-hetzner/caddy-hetzner_<version>_<arch>.deb   <arch> = amd64 | arm64
dists/<suite>/Release                              unsigned release file (Architectures: amd64 arm64)
dists/<suite>/InRelease                            clearsigned (SHA256) Release
dists/<suite>/Release.gpg                          armored detached signature
dists/<suite>/main/binary-amd64/Packages           amd64 stanzas of the shared pool
dists/<suite>/main/binary-amd64/Packages.gz
dists/<suite>/main/binary-arm64/Packages           arm64 stanzas of the shared pool
dists/<suite>/main/binary-arm64/Packages.gz
```

`<suite>` is `bookworm` or `trixie`. Both suites index the same pool: the
package is built once per architecture on Debian 12 (bookworm) and works on
Debian 13 too.

## Local dry-run (no GitHub, no Go, no real key)

`tests/publish-dryrun.sh` exercises `scripts/publish.sh` end to end with
synthetic `amd64`/`arm64` `.deb`s, a locally served copy of a previously
published site and an ephemeral throwaway signing key: bootstrap over an
`amd64`-only site, pool retention, re-publishing an older version, recovery
from a dual-arch site and the failure modes (missing `arm64` package, wrong
`Architecture`, sha256 mismatch, path traversal). `DRYRUN_KEEP_SITE=<dir>
tests/publish-dryrun.sh` keeps the resulting site, and
`tests/apt-dryrun.sh <dir> ../dryrun-keyring.asc` checks it with a real
`apt-get update` for `amd64` + foreign `arm64` on a Debian host (needs
`dpkg --add-architecture arm64`, i.e. root in a throwaway container).

`tests/unit-environ-regression.sh` needs only bash (plus `systemd-analyze`
when installed) and checks the `--environ` fix: the pinned sha256 values and
`ExecStart` lines of both units via `scripts/check-units.sh` (including the
proof that `--environ` is the only delta vs the Debian originals), the same
hashes quoted in this README, `systemd-analyze verify` on both units, and a
live run of a caddy binary with a dummy `HETZNER_DNS_API_TOKEN` — with
`--environ` the value shows up in the captured output, without it (as the
shipped units run) it does not. Set `CADDY_BIN=<binary>` to use a real build;
without one the test falls back to the clearly labelled simulation
`tests/mock-caddy-environ.sh`. `scripts/build-deb.sh` runs
`scripts/check-units.sh` (on the repository files and again on the staged
package tree) and the regression test with the freshly built binary, so the
real check executes in CI for both architectures.

## Cutting a release

- `.github/workflows/apt.yml` is the source of truth for the package pins:
  `CADDY_VERSION`, `CADDY_DNS_MODULE`, `XCADDY_VERSION`, `NFPM_VERSION` and the
  pinned builder images `golang:1.27.5-bookworm@sha256:…` (Debian 12 + Go
  1.27.5, which satisfies Caddy v2.11.9's `go 1.26.0` minimum; one digest of
  the multi-arch tag for `amd64`, the `linux/arm64/v8` manifest digest of the
  same tag for `arm64`).
- To release a new build, bump the pins in a PR and merge it. Then push a tag
  `v<Caddy version without v>-<deb revision>`, e.g. `v2.11.9-2` for Debian
  version `2.11.9-2`. The tag **must** match
  `^v<CADDY_VERSION without v>-[0-9]+$`; any other tag fails the workflow
  immediately.
- Alternatively run the workflow manually (`workflow_dispatch`) with the
  `version` input (e.g. `2.11.9-2`), which is validated against the same
  pattern.
- The workflow then: verifies the shipped systemd units and Caddyfile against
  the pinned sha256 values (`scripts/check-units.sh`, no `--environ`), builds
  one `.deb` per architecture in the Debian 12 +
  Go 1.27.5 builder with `xcaddy` (`CGO_ENABLED=0`, `linux/<arch>`) and
  packages it with `nfpm` as `caddy-hetzner_<version>_<arch>.deb` — the
  `amd64` job on `ubuntu-latest`, the `arm64` job on GitHub's `ubuntu-24.04-arm`
  runner, where the built arm64 binary itself is executed for the
  `caddy version` / `list-modules` checks, the shell completions and the man
  page; recovers the previously published pool from this site (both
  architecture indexes), retains the newest 5 versions with all their `.deb`s,
  rebuilds both suites' per-architecture indexes with `apt-ftparchive`, writes
  per-suite `Release` files (`Architectures: amd64 arm64`), signs them in a
  temporary `GNUPGHOME` (`InRelease` clearsigned and `Release.gpg` armored
  detached, SHA256), and deploys the site with `actions/upload-pages-artifact`
  + `actions/deploy-pages`.
- Signing uses the repository secret `APT_SIGNING_PRIVATE_KEY` (ASCII-armored
  Ed25519 private key, no passphrase, fingerprint
  `77D9B32C7AA5F1B45297E53AB8E77594E19FB84B`, expires 2031-12-27). The
  workflow imports it into a temporary `GNUPGHOME` (mode 0700, removed
  afterwards), refuses to sign if the imported key's fingerprint or the
  committed `keyring.asc` fingerprint does not match the pinned fingerprint,
  and never prints or stores the key. Rotate/renew the key before 2031-12-27
  and update the fingerprint in the workflow and `keyring.asc`.
- No signing secret is needed by the build job; only `deploy` imports the key.

## Provenance

- systemd units and stock Caddyfile come from the Debian `caddy` source
  package `2.6.2-12+deb13u1` and are stored in `packaging/debian/`. The
  `Caddyfile` is verbatim. The two units are Debian's files with a **single
  deliberate change**: `--environ` is removed from `ExecStart` (Debian's
  originals run `caddy run --environ …`), because `--environ` prints the
  whole process environment to the log at start-up and would write
  `HETZNER_DNS_API_TOKEN` from the documented `EnvironmentFile` drop-in into
  the journal. Nothing else was edited: putting `--environ ` back reproduces
  the sha256 of the Debian originals (`caddy.service`
  `df2189b76e606ba16f620a348a4ecab446c6760234363566d473a2a51636ebe7`,
  `caddy-api.service`
  `e1522046019c912af380dccfb6ac1a558b4c4df24fe0716bbdc6ad451bb598aa`),
  which `scripts/check-units.sh` proves at build time together with the
  pins below (sha256 of the files as shipped, in the repository and in the
  `.deb`):
  - `caddy.service` — `dist/init/caddy.service`
    (https://sources.debian.org/src/caddy/2.6.2-12+deb13u1/dist/init/caddy.service/),
    sha256 `5a20801dab9700f07616c177ddc0ebeb3f42a03d1f7f9d34ff2328bd35a26f68`
  - `caddy-api.service` — `dist/init/caddy-api.service`
    (https://sources.debian.org/src/caddy/2.6.2-12+deb13u1/dist/init/caddy-api.service/),
    sha256 `012535183fb9b44004328d64d4dee3c997a9f8092af48ea94a54484d09c74454`
  - `Caddyfile` — `dist/config/Caddyfile`
    (https://sources.debian.org/src/caddy/2.6.2-12+deb13u1/dist/config/Caddyfile/),
    sha256 `66177d46fa761acb07208065db9b0274cb1b12c02ac43b9bfc9857b698b1ccfe`
- Maintainer scripts (`packaging/debian/postinst`, `prerm`, `postrm`) are modeled
  on the Debian caddy package's `dist/scripts/postinstall.sh` (sha256
  `61e41b0b9aa3409abada3ec3f589592bebb83eb631d2168feca45e8c3614c926`),
  `preremove.sh` (sha256
  `7bc9264d9c99efd82ed9527b7a827f407abf970744a7f7925ed57081d79e8401`) and
  `postremove.sh` (sha256
  `168ed13b8ad21e72780561f14d15a7633680269948b4f61598a28f46acbabd62`), with
  every `deb-systemd-*`/`systemctl` call guarded so they succeed with `set -e`
  in containers without a running systemd, and with the units disabled on
  removal in addition to stopped.
- Shell completions and man pages are generated at build time from the built
  `caddy` binary; `copyright` and `changelog.gz` are generated by
  `scripts/build-deb.sh`.
