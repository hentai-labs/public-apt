#!/usr/bin/env bash
#
# Verify the systemd units and the stock Caddyfile that go into the package.
#
# Checks, for every file:
#   - sha256 equals the pinned value below (the same values are documented in
#     README.md under "Provenance"; tests/unit-environ-regression.sh checks
#     that the README quotes them),
#   - neither unit contains `--environ` anywhere and has exactly one
#     `ExecStart=` line equal to the expected command,
#   - nothing else differs from the Debian original: re-inserting
#     `--environ ` into ExecStart must reproduce the sha256 of the unmodified
#     Debian caddy 2.6.2-12+deb13u1 unit, so any other edit fails here too.
#
# Why `--environ` must stay out: `caddy run --environ` prints the whole process
# environment to the log before starting. With the documented systemd drop-in
# `EnvironmentFile=/etc/caddy/hetzner.env` that writes HETZNER_DNS_API_TOKEN
# into the journal (`journalctl -u caddy`) on every start. systemd passes the
# unit's environment to the caddy process regardless of that flag; the
# Caddyfile reads it with `{env.HETZNER_DNS_API_TOKEN}`.
#
# Usage: scripts/check-units.sh [<unit-dir> [<Caddyfile>]]
#   Default: the repository files in packaging/debian/. scripts/build-deb.sh
#   runs it a second time on the staged package tree
#   (<stage>/lib/systemd/system, <stage>/etc/caddy/Caddyfile), so the check
#   covers the exact bytes that end up in the .deb.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="${1:-$ROOT/packaging/debian}"
CADDYFILE="${2:-$UNIT_DIR/Caddyfile}"

# sha256 of the files as shipped (and as packaged).
PIN_CADDY_SERVICE=5a20801dab9700f07616c177ddc0ebeb3f42a03d1f7f9d34ff2328bd35a26f68
PIN_CADDY_API_SERVICE=012535183fb9b44004328d64d4dee3c997a9f8092af48ea94a54484d09c74454
PIN_CADDYFILE=66177d46fa761acb07208065db9b0274cb1b12c02ac43b9bfc9857b698b1ccfe

# sha256 of the unmodified Debian originals, used only to prove that the
# removal of `--environ` is the single delta.
DEBIAN_ORIG_CADDY_SERVICE=df2189b76e606ba16f620a348a4ecab446c6760234363566d473a2a51636ebe7
DEBIAN_ORIG_CADDY_API_SERVICE=e1522046019c912af380dccfb6ac1a558b4c4df24fe0716bbdc6ad451bb598aa

EXECSTART_CADDY_SERVICE='/usr/bin/caddy run --config /etc/caddy/Caddyfile'
EXECSTART_CADDY_API_SERVICE='/usr/bin/caddy run --resume'

fail() {
	echo "ERROR: $*" >&2
	exit 1
}

sha256_of() { sha256sum -- "$1" | awk '{print $1}'; }

# check_unit <name> <file> <pinned sha256> <Debian-original sha256> <ExecStart command>
check_unit() {
	local name="$1" file="$2" pin="$3" orig="$4" execstart="$5"
	local got lines orig_got

	[ -f "$file" ] || fail "$name: $file is missing"

	got="$(sha256_of "$file")"
	[ "$got" = "$pin" ] || fail "$name: sha256 $got does not match pinned $pin"

	if grep -n -F -- '--environ' "$file" >/dev/null; then
		grep -n -F -- '--environ' "$file" >&2
		fail "$name: contains --environ (prints the environment, incl. HETZNER_DNS_API_TOKEN, to the journal)"
	fi

	lines="$(grep -c '^ExecStart=' "$file" || true)"
	[ "$lines" = "1" ] || fail "$name: expected exactly 1 ExecStart= line, found $lines"
	grep -qxF "ExecStart=${execstart}" "$file" || fail "$name: ExecStart is not 'ExecStart=${execstart}'"

	# Put the flag back exactly where Debian has it (after `run`): the result
	# must be the byte-identical Debian original, otherwise something else was
	# edited. ExecStart is already asserted above, so the anchor is safe.
	orig_got="$(sed 's|^ExecStart=/usr/bin/caddy run |ExecStart=/usr/bin/caddy run --environ |' "$file" | sha256sum | awk '{print $1}')"
	[ "$orig_got" = "$orig" ] || fail "$name: differs from the Debian original by more than the removed --environ (reconstructed sha256 $orig_got, Debian $orig)"

	echo "ok ${name}: sha256 ${got}, ExecStart=${execstart}, only delta vs Debian original: --environ removed"
}

check_unit caddy.service "$UNIT_DIR/caddy.service" "$PIN_CADDY_SERVICE" "$DEBIAN_ORIG_CADDY_SERVICE" "$EXECSTART_CADDY_SERVICE"
check_unit caddy-api.service "$UNIT_DIR/caddy-api.service" "$PIN_CADDY_API_SERVICE" "$DEBIAN_ORIG_CADDY_API_SERVICE" "$EXECSTART_CADDY_API_SERVICE"

[ -f "$CADDYFILE" ] || fail "Caddyfile: $CADDYFILE is missing"
caddyfile_got="$(sha256_of "$CADDYFILE")"
[ "$caddyfile_got" = "$PIN_CADDYFILE" ] || fail "Caddyfile: sha256 $caddyfile_got does not match pinned $PIN_CADDYFILE"
echo "ok Caddyfile: sha256 ${caddyfile_got} (verbatim Debian stock Caddyfile)"
