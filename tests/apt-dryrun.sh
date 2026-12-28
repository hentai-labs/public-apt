#!/usr/bin/env bash
# Local apt check of a dry-run site produced by tests/publish-dryrun.sh:
# proves apt parses the dual-architecture index (arm64 entries become visible
# on an amd64 host with arm64 added as a foreign architecture) and that the
# signatures are accepted from the throwaway key only.
#
# Usage: tests/apt-dryrun.sh <site-dir> <keyring.asc>
set -euo pipefail

SITE="$(cd "${1:?site dir}" && pwd)"
KEYRING="$(cd "$(dirname "${2:?keyring}")" && pwd)/$(basename "${2}")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/public-apt-aptdryrun.XXXXXX")"
chmod 0755 "$WORK" # apt's _apt sandbox user must be able to read its lists dir
SERVER_PID=""
cleanup() {
	if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
	rm -rf "$WORK"
}
trap cleanup EXIT

log() { printf '\n=== %s\n' "$*"; }
fail() {
	printf '  FAIL %s\n' "$*" >&2
	exit 1
}

port=$((20000 + RANDOM % 20000))
python3 -m http.server --bind 127.0.0.1 --directory "$SITE" "$port" > /dev/null 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 40); do
	curl -fsS -o /dev/null "http://127.0.0.1:${port}/keyring.asc" 2>/dev/null && break
	sleep 0.25
done
curl -fsS -o /dev/null "http://127.0.0.1:${port}/keyring.asc" || fail "local server did not start"
BASE="http://127.0.0.1:${port}"

log "host: $(. /etc/os-release && echo "$PRETTY_NAME") / $(dpkg --print-architecture), architectures before: $(dpkg --print-foreign-architectures | tr '\n' ' ')"
dpkg --add-architecture arm64
pass() { printf '  ok   %s\n' "$*"; }
pass "dpkg --print-foreign-architectures: $(dpkg --print-foreign-architectures | tr '\n' ' ')"

# Isolated apt configuration: only the dry-run site, signed by the throwaway key.
cat > "$WORK/sources.list" <<EOF
deb [arch=amd64,arm64 signed-by=${KEYRING}] ${BASE}/ bookworm main
deb [arch=amd64,arm64 signed-by=${KEYRING}] ${BASE}/ trixie main
EOF
APT() {
	apt-get -o Dir::Etc::sourcelist="$WORK/sources.list" -o Dir::Etc::sourceparts=- \
		-o Dir::State::lists="$WORK/lists" -o Dir::Cache="$WORK/cache" \
		-o APT::Get::List-Cleanup=0 -o Debug::NoLocking=1 "$@"
}
APTQ() {
	apt-cache -o Dir::Etc::sourcelist="$WORK/sources.list" -o Dir::Etc::sourceparts=- \
		-o Dir::State::lists="$WORK/lists" -o Dir::Cache="$WORK/cache" \
		-o Debug::NoLocking=1 "$@"
}
mkdir -p "$WORK/lists/partial" "$WORK/cache/archives/partial"

log "apt-get update (bookworm + trixie, amd64 + arm64)"
APT update 2>&1 | sed 's/^/      /' | tee "$WORK/update.log"
if grep -Eq '^(W|E):' "$WORK/update.log"; then fail "apt-get update emitted warnings/errors"; fi
grep -q "arm64 Packages" "$WORK/update.log" || fail "arm64 Packages was not fetched"
pass "apt-get update succeeded without warnings, fetched amd64 and arm64 Packages for both suites"

log "apt-cache policy caddy-hetzner (native amd64)"
pol="$(APTQ policy caddy-hetzner)"
printf '%s\n' "$pol" | sed 's/^/      /'
grep -q "2.11.9-2" <<<"$pol" || fail "amd64 2.11.9-2 not visible"
grep -q "2.11.9-1" <<<"$pol" || fail "legacy amd64 2.11.9-1 not visible"

log "apt-cache policy caddy-hetzner:arm64 (foreign architecture)"
pol="$(APTQ policy caddy-hetzner:arm64)"
printf '%s\n' "$pol" | sed 's/^/      /'
grep -q "2.11.9-2" <<<"$pol" || fail "arm64 2.11.9-2 not visible"
if grep -q "2.11.9-1" <<<"$pol"; then fail "arm64 2.11.9-1 must not exist"; fi
pass "arm64 entry parsed from binary-arm64/Packages (2.11.9-2 only; legacy 2.11.9-1 is amd64-only)"

log "apt-cache madison caddy-hetzner / caddy-hetzner:arm64"
APTQ madison caddy-hetzner | sed 's/^/      /'
APTQ madison caddy-hetzner:arm64 | sed 's/^/      /'

log "apt-get download caddy-hetzner (amd64) and caddy-hetzner:arm64"
cd "$WORK"
# The test runs as root in a throwaway container; keep apt from warning about
# its _apt download sandbox for the current directory.
APTDL() { APT -o APT::Sandbox::User="$(id -un)" download "$@"; }
APTDL caddy-hetzner > /dev/null
APTDL caddy-hetzner:arm64 > /dev/null
find "$WORK" -maxdepth 1 -name '*.deb' -printf '      %f\n' | LC_ALL=C sort
[ -f "$WORK/caddy-hetzner_2.11.9-2_amd64.deb" ] || fail "amd64 download missing"
[ -f "$WORK/caddy-hetzner_2.11.9-2_arm64.deb" ] || fail "arm64 download missing"
pass "apt fetched both pool files through the dual-arch index (amd64 Filename from binary-amd64, arm64 Filename from binary-arm64)"

log "signature acceptance: the same sources line with a wrong key must fail"
mkdir -m 0700 "$WORK/wrong"
gpg --homedir "$WORK/wrong" --batch --passphrase '' --quick-gen-key "wrong key" ed25519 sign never > /dev/null 2>&1
gpg --homedir "$WORK/wrong" --armor --export > "$WORK/wrong.asc"
sed "s|${KEYRING}|$WORK/wrong.asc|" "$WORK/sources.list" > "$WORK/sources-wrong.list"
mkdir -p "$WORK/lists-wrong/partial"
if apt-get -o Dir::Etc::sourcelist="$WORK/sources-wrong.list" -o Dir::Etc::sourceparts=- \
	-o Dir::State::lists="$WORK/lists-wrong" -o Debug::NoLocking=1 update > "$WORK/update-wrong.log" 2>&1; then
	fail "apt-get update accepted a repo signed by a different key"
fi
grep -q "is not signed" "$WORK/update-wrong.log" || fail "expected NO_PUBKEY / not signed error: $(head -5 "$WORK/update-wrong.log")"
pass "apt-get update rejected the site with a non-matching key ($(grep -m1 'is not signed' "$WORK/update-wrong.log" | cut -c1-80)...)"
sed 's/^/      /' "$WORK/sources.list"
log "APT CHECKS PASSED"
