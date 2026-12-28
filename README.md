# hentai-labs public apt repository

Signed apt repository for the `caddy-hetzner` package, served from GitHub
Pages: **https://hentai-labs.github.io/public-apt/**

- Suites: `bookworm` (Debian 12) and `trixie` (Debian 13), architecture `amd64`
  only.
- Package: `caddy-hetzner` — the Caddy web server built from upstream source
  with the Hetzner DNS provider module compiled in (`dns.providers.hetzner`),
  so automatic HTTPS can solve ACME DNS-01 challenges through the Hetzner DNS
  API without any dynamic module loading.
- Current pins: Caddy `v2.11.9`, `github.com/caddy-dns/hetzner/v2@v2.0.1`
  (built with `xcaddy v0.4.7`, packaged with `nfpm v2.49.2`).
- Signing key: `keyring.asc` at the site root —
  fingerprint `77D9 B32C 7AA5 F1B4 5297 E53A B8E7 7594 E19F B84B`,
  uid `hentai-labs public-apt signing` (expires 2031-12-27).

## Install

Debian 12 (bookworm) and Debian 13 (trixie), amd64 only:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://hentai-labs.github.io/public-apt/keyring.asc | sudo tee /etc/apt/keyrings/hentai-labs-public-apt.asc >/dev/null
sudo chmod 0644 /etc/apt/keyrings/hentai-labs-public-apt.asc
echo "deb [signed-by=/etc/apt/keyrings/hentai-labs-public-apt.asc] https://hentai-labs.github.io/public-apt/ $(. /etc/os-release && echo "$VERSION_CODENAME") main" | sudo tee /etc/apt/sources.list.d/hentai-labs-public-apt.list
sudo apt update
sudo apt install caddy-hetzner
```

`$(. /etc/os-release && echo "$VERSION_CODENAME")` resolves to `bookworm` on
Debian 12 and `trixie` on Debian 13.

### Package details

- The package `Conflicts` with, `Replaces` and `Provides` Debian's `caddy`
  package. If the distribution `caddy` package is installed, `apt install
  caddy-hetzner` replaces it (your `/etc/caddy/Caddyfile` is a conffile and is
  kept on upgrade; back it up if you want to be safe).
- Files:
  - `/usr/bin/caddy` — static `linux/amd64` binary: `caddy version` reports
    `v2.11.9`, `caddy list-modules` contains `dns.providers.hetzner v2.0.1`.
  - `/lib/systemd/system/caddy.service` and
    `/lib/systemd/system/caddy-api.service` — Debian's unit files, verbatim.
  - `/etc/caddy/Caddyfile` — stock Debian/upstream Caddyfile (conffile).
  - `/usr/share/bash-completion/completions/caddy`,
    `/usr/share/zsh/vendor-completions/_caddy`,
    `/usr/share/fish/vendor_completions.d/caddy.fish`, man pages under
    `/usr/share/man/man8/`, and `/usr/share/doc/caddy-hetzner/`.
- Service account and state: system user/group `caddy` (home
  `/var/lib/caddy`, shell `/usr/sbin/nologin`, added to `www-data` when that
  group exists), `/var/log/caddy`. The main unit runs
  `caddy run --environ --config /etc/caddy/Caddyfile`; `caddy-api.service` runs
  `caddy run --environ --resume` for API-driven configurations.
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

The token is read from the environment (`caddy run --environ` passes the unit's
environment through). Supply it per host, for example with a systemd drop-in
(`sudo systemctl edit caddy`):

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

The repository keeps only the **5 most recently published releases** in
`pool/`. On every publish the previous index is fetched from this site, the
existing packages are re-collected, the new package is added, only the newest 5
Debian versions (always including the one being released) are kept, and the
index is rebuilt from the resulting pool. Rollback (`apt install
caddy-hetzner=<older-version>`) works within that 5-release window; anything
older has been removed from the pool and from the index.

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
amd64`, `Components: main` and the checksums of `main/binary-amd64/Packages`
and `Packages.gz`.

## Repository layout

```
keyring.asc                                        public signing key (verification)
pool/main/c/caddy-hetzner/caddy-hetzner_<version>_amd64.deb
dists/<suite>/Release                              unsigned release file
dists/<suite>/InRelease                            clearsigned (SHA256) Release
dists/<suite>/Release.gpg                          armored detached signature
dists/<suite>/main/binary-amd64/Packages           index for the shared pool
dists/<suite>/main/binary-amd64/Packages.gz
```

`<suite>` is `bookworm` or `trixie`. Both suites index the same amd64 pool:
the package is built once on Debian 12 (bookworm) and works on Debian 13 too.

## Cutting a release

- `.github/workflows/apt.yml` is the source of truth for the package pins:
  `CADDY_VERSION`, `CADDY_DNS_MODULE`, `XCADDY_VERSION`, `NFPM_VERSION` and the
  pinned builder image `golang:1.27.5-bookworm@sha256:…` (Debian 12 + Go 1.27.5,
  which satisfies Caddy v2.11.9's `go 1.26.0` minimum).
- To release a new build, bump the pins in a PR and merge it. Then push a tag
  `v<Caddy version without v>-<deb revision>`, e.g. `v2.11.9-1` for Debian
  version `2.11.9-1`. The tag **must** match
  `^v<CADDY_VERSION without v>-[0-9]+$`; any other tag fails the workflow
  immediately.
- Alternatively run the workflow manually (`workflow_dispatch`) with the
  `version` input (e.g. `2.11.9-1`), which is validated against the same
  pattern.
- The workflow then: builds the `.deb` in the Debian 12 + Go 1.27.5 builder
  with `xcaddy` (`CGO_ENABLED=0`) and packages it with `nfpm`; recovers the
  previously published pool from this site, retains the newest 5 versions,
  rebuilds both suites' indexes with `apt-ftparchive`, writes per-suite `Release`
  files, signs them in a temporary `GNUPGHOME` (`InRelease` clearsigned and
  `Release.gpg` armored detached, SHA256), and deploys the site with
  `actions/upload-pages-artifact` + `actions/deploy-pages`.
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

- systemd units and stock Caddyfile are copied verbatim from the Debian `caddy`
  source package `2.6.2-12+deb13u1` and stored in `packaging/debian/`:
  - `caddy.service` — `dist/init/caddy.service`
    (https://sources.debian.org/src/caddy/2.6.2-12+deb13u1/dist/init/caddy.service/),
    sha256 `df2189b76e606ba16f620a348a4ecab446c6760234363566d473a2a51636ebe7`
  - `caddy-api.service` — `dist/init/caddy-api.service`
    (https://sources.debian.org/src/caddy/2.6.2-12+deb13u1/dist/init/caddy-api.service/),
    sha256 `e1522046019c912af380dccfb6ac1a558b4c4df24fe0716bbdc6ad451bb598aa`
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
