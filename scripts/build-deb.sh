#!/usr/bin/env bash
#
# Build the caddy-hetzner Debian package.
#
# Runs inside the pinned Debian 12 + Go builder image
# (golang:1.27.5-bookworm) with Go on PATH. Every version comes from the
# environment pinned at the top of .github/workflows/apt.yml:
#
#   CADDY_VERSION      upstream Caddy tag, e.g. v2.11.9
#   CADDY_DNS_MODULE   module path@version, e.g. github.com/caddy-dns/hetzner/v2@v2.0.1
#   XCADDY_VERSION     xcaddy tag, e.g. v0.4.7
#   NFPM_VERSION       nfpm tag, e.g. v2.49.2
#   RELEASE_VERSION    Debian package version, e.g. 2.11.9-1
#   ARCH               optional Debian architecture, amd64 (default) or arm64
#   OUTDIR             optional output directory (default <repo>/dist)
#
# The package is produced as dist/caddy-hetzner_<RELEASE_VERSION>_<ARCH>.deb.
# GOOS/GOARCH are set from ARCH, so the build is deterministic on every host;
# the verification steps below execute the freshly built binary (caddy
# version, list-modules, shell completions, man page, and the --environ
# regression test in tests/unit-environ-regression.sh), so the host must be
# able to run the target architecture - natively (amd64 builder, arm64 runner)
# or through binfmt/qemu. The shipped systemd units and Caddyfile are checked
# against pinned sha256 values by scripts/check-units.sh, both in the
# repository and after staging.
set -euo pipefail

for v in CADDY_VERSION CADDY_DNS_MODULE XCADDY_VERSION NFPM_VERSION RELEASE_VERSION; do
	[ -n "${!v:-}" ] || {
		echo "ERROR: ${v} must be set" >&2
		exit 1
	}
done

ARCH="${ARCH:-amd64}"
case "$ARCH" in
	amd64 | arm64) ;;
	*)
		echo "ERROR: ARCH must be amd64 or arm64, got '${ARCH}'" >&2
		exit 1
		;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTDIR="${OUTDIR:-$ROOT/dist}"
MODULE_VERSION="${CADDY_DNS_MODULE##*@}"
mkdir -p "$OUTDIR"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/caddy-hetzner.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Static build: the package then depends only on ca-certificates and the same
# binary is usable on both bookworm and trixie. GOOS/GOARCH for the Caddy build
# come from ARCH (the xcaddy/nfpm tools themselves are built for the host).
export CGO_ENABLED=0
export GOBIN="$WORK/bin"
export PATH="$GOBIN:$PATH"

log() { printf '==> %s\n' "$*"; }

log "checking shipped systemd units and Caddyfile against the pinned sha256 values (no --environ)"
"$ROOT/scripts/check-units.sh"

log "building for linux/${ARCH}: xcaddy ${XCADDY_VERSION}, nfpm ${NFPM_VERSION}"
go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}"
go install "github.com/goreleaser/nfpm/v2/cmd/nfpm@${NFPM_VERSION}"

log "building Caddy ${CADDY_VERSION} with ${CADDY_DNS_MODULE} for linux/${ARCH}"
if ! GOOS=linux GOARCH="$ARCH" xcaddy build "$CADDY_VERSION" --with "$CADDY_DNS_MODULE" --output "$WORK/caddy" > "$WORK/xcaddy.log" 2>&1; then
	tail -n 40 "$WORK/xcaddy.log" >&2
	echo "ERROR: xcaddy build failed" >&2
	exit 1
fi

version_out="$("$WORK/caddy" version)"
log "caddy version: ${version_out}"
case "$version_out" in
	"${CADDY_VERSION} "*) ;;
	*)
		echo "ERROR: built binary reports '${version_out}', expected ${CADDY_VERSION}" >&2
		exit 1
		;;
esac

modules="$("$WORK/caddy" list-modules --versions)"
if ! printf '%s\n' "$modules" | grep -qx "dns\.providers\.hetzner ${MODULE_VERSION}"; then
	echo "ERROR: dns.providers.hetzner ${MODULE_VERSION} is missing from 'caddy list-modules --versions'" >&2
	exit 1
fi
log "compiled-in module: dns.providers.hetzner ${MODULE_VERSION}"

ldd_out="$(ldd "$WORK/caddy" 2>&1 || true)"
case "$ldd_out" in
	*"not a dynamic executable"* | *"statically linked"*)
		log "binary is statically linked"
		;;
	*)
		echo "ERROR: unexpected ldd output for caddy binary: ${ldd_out}" >&2
		exit 1
		;;
esac

# --- stage the package files ------------------------------------------------
STAGE="$WORK/stage"
install -d -m 0755 \
	"$STAGE/usr/bin" \
	"$STAGE/lib/systemd/system" \
	"$STAGE/etc/caddy" \
	"$STAGE/usr/share/bash-completion/completions" \
	"$STAGE/usr/share/zsh/vendor-completions" \
	"$STAGE/usr/share/fish/vendor_completions.d" \
	"$STAGE/usr/share/man/man8" \
	"$STAGE/usr/share/doc/caddy-hetzner"

install -m 0755 "$WORK/caddy" "$STAGE/usr/bin/caddy"
install -m 0644 "$ROOT/packaging/debian/caddy.service" "$STAGE/lib/systemd/system/caddy.service"
install -m 0644 "$ROOT/packaging/debian/caddy-api.service" "$STAGE/lib/systemd/system/caddy-api.service"
install -m 0644 "$ROOT/packaging/debian/Caddyfile" "$STAGE/etc/caddy/Caddyfile"

# The staged copies must be byte-identical to the checked repository files
# (same pins, no --environ) - this is what ends up in the .deb.
"$ROOT/scripts/check-units.sh" "$STAGE/lib/systemd/system" "$STAGE/etc/caddy/Caddyfile"
log "regression check: --environ would log HETZNER_DNS_API_TOKEN, the shipped units do not pass it"
CADDY_BIN="$STAGE/usr/bin/caddy" "$ROOT/tests/unit-environ-regression.sh"

"$STAGE/usr/bin/caddy" completion bash > "$STAGE/usr/share/bash-completion/completions/caddy"
"$STAGE/usr/bin/caddy" completion zsh > "$STAGE/usr/share/zsh/vendor-completions/_caddy"
"$STAGE/usr/bin/caddy" completion fish > "$STAGE/usr/share/fish/vendor_completions.d/caddy.fish"
"$STAGE/usr/bin/caddy" manpage --directory "$STAGE/usr/share/man/man8"

install -m 0644 "$ROOT/packaging/debian/copyright" "$STAGE/usr/share/doc/caddy-hetzner/copyright"
{
	printf 'caddy-hetzner (%s) unstable; urgency=medium\n\n' "$RELEASE_VERSION"
	printf '  * Caddy %s built with %s compiled in.\n\n' "$CADDY_VERSION" "$CADDY_DNS_MODULE"
	printf ' -- hentai-labs <hentai-labs@users.noreply.github.com>  %s\n' "$(date -Ru)"
} > "$STAGE/usr/share/doc/caddy-hetzner/changelog"
gzip -9n "$STAGE/usr/share/doc/caddy-hetzner/changelog"

# --- package ----------------------------------------------------------------
sed \
	-e "s|__VERSION__|${RELEASE_VERSION}|g" \
	-e "s|__CADDY_VERSION__|${CADDY_VERSION}|g" \
	-e "s|__ARCH__|${ARCH}|g" \
	-e "s|__STAGE__|${STAGE}|g" \
	-e "s|__REPO__|${ROOT}|g" \
	"$ROOT/packaging/nfpm.yaml.in" > "$WORK/nfpm.yaml"

log "packaging .deb with nfpm ${NFPM_VERSION}"
nfpm package --config "$WORK/nfpm.yaml" --target "$OUTDIR" --packager deb

DEB="$OUTDIR/caddy-hetzner_${RELEASE_VERSION}_${ARCH}.deb"
[ -f "$DEB" ] || {
	echo "ERROR: expected package ${DEB} was not produced" >&2
	exit 1
}
for field in "Package=caddy-hetzner" "Version=${RELEASE_VERSION}" "Architecture=${ARCH}"; do
	key="${field%%=*}"
	want="${field#*=}"
	got="$(dpkg-deb -f "$DEB" "$key")"
	if [ "$got" != "$want" ]; then
		echo "ERROR: ${DEB} control field ${key} is '${got}', expected '${want}'" >&2
		exit 1
	fi
done
log "created ${DEB} (Package caddy-hetzner, Version ${RELEASE_VERSION}, Architecture ${ARCH})"
sha256sum "$DEB"
