#!/usr/bin/env bash
#
# Local dry-run of scripts/publish.sh without Go, GitHub or the real signing
# key. It builds *synthetic* caddy-hetzner .deb files with dpkg-deb (real
# control fields and package layout, placeholder binary), serves a simulated
# previously published site over HTTP (python3 http.server), signs with an
# ephemeral throwaway key in a temporary GNUPGHOME and asserts the resulting
# site for every scenario:
#
#   A  publish 2.11.9-2 amd64+arm64 over an amd64-only 2.11.9-1 site
#      (binary-arm64 index missing = HTTP 404, as on the pre-arm64 site)
#   B  pool retention: 7 prior versions -> only the newest 5 remain, all
#      architectures of a kept version together
#   C  an older re-published version is always kept
#   D  failure modes: missing arm64 .deb, wrong Architecture, sha256 mismatch,
#      path traversal in the prior index
#   E  recovery from an already dual-arch prior site (union + dedupe)
#
# Usage: tests/publish-dryrun.sh        (needs bash, dpkg-deb, apt-ftparchive,
#                                       gpg, curl, python3)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUBLISH="$ROOT/scripts/publish.sh"
POOL_REL="pool/main/c/caddy-hetzner"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/public-apt-dryrun.XXXXXX")"
SERVER_PID=""
cleanup() {
	if [ -n "$SERVER_PID" ]; then
		kill "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT

log() { printf '\n=== %s\n' "$*"; }
pass() { printf '  ok   %s\n' "$*"; }
fail() {
	printf '  FAIL %s\n' "$*" >&2
	exit 1
}

# --- synthetic packages -------------------------------------------------------
make_deb() { # <version> <arch> <outdir>
	local ver="$1" arch="$2" out="$3" d
	d="$WORK/deb.$$.$RANDOM"
	mkdir -p "$d/DEBIAN" "$d/usr/bin" "$d/lib/systemd/system" "$d/etc/caddy" \
		"$d/usr/share/doc/caddy-hetzner"
	# Placeholder for the static caddy binary: the dry-run never installs it.
	printf '#!/bin/sh\n# synthetic placeholder, not a caddy build (%s/%s)\n' "$ver" "$arch" > "$d/usr/bin/caddy"
	chmod 0755 "$d/usr/bin/caddy"
	for f in caddy.service caddy-api.service; do
		install -m 0644 "$ROOT/packaging/debian/$f" "$d/lib/systemd/system/$f"
	done
	install -m 0644 "$ROOT/packaging/debian/Caddyfile" "$d/etc/caddy/Caddyfile"
	install -m 0644 "$ROOT/packaging/debian/copyright" "$d/usr/share/doc/caddy-hetzner/copyright"
	printf 'caddy-hetzner (%s) unstable; urgency=medium\n\n  * synthetic dry-run package\n\n -- hentai-labs <hentai-labs@users.noreply.github.com>  Mon, 28 Dec 2026 00:00:00 +0000\n' "$ver" \
		| gzip -9n > "$d/usr/share/doc/caddy-hetzner/changelog.gz"
	for f in postinst prerm postrm; do
		install -m 0755 "$ROOT/packaging/debian/$f" "$d/DEBIAN/$f"
	done
	cat > "$d/DEBIAN/control" <<EOF
Package: caddy-hetzner
Version: $ver
Architecture: $arch
Maintainer: hentai-labs <hentai-labs@users.noreply.github.com>
Installed-Size: 1
Section: httpd
Priority: optional
Depends: ca-certificates
Provides: caddy
Conflicts: caddy
Replaces: caddy
Description: synthetic caddy-hetzner dry-run package (not a real build)
 Caddy web server with the Hetzner DNS provider compiled in.
EOF
	mkdir -p "$out"
	dpkg-deb --root-owner-group -b "$d" "$out/caddy-hetzner_${ver}_${arch}.deb" > /dev/null
	rm -rf "$d"
}

# Simulated prior site: debs given as "<version>:<arch>" arguments are indexed
# per architecture; architectures without debs get no binary-<arch> directory
# (so the server answers 404 for them, like the pre-arm64 site).
build_prior_site() { # <dir> [ver:arch ...]
	local dir="$1" arch
	shift
	mkdir -p "$dir/$POOL_REL"
	local -A arches=()
	for spec in "$@"; do
		local ver="${spec%%:*}" a="${spec##*:}"
		make_deb "$ver" "$a" "$dir/$POOL_REL"
		arches[$a]=1
	done
	(cd "$dir" && apt-ftparchive packages pool) > "$dir/Packages.all"
	for arch in "${!arches[@]}"; do
		local bindir="$dir/dists/bookworm/main/binary-$arch"
		mkdir -p "$bindir"
		awk -v arch="$arch" 'BEGIN { RS = ""; FS = "\n" } { m = 0; for (i = 1; i <= NF; i++) if ($i == "Architecture: " arch) m = 1; if (m) print $0 "\n" }' \
			"$dir/Packages.all" > "$bindir/Packages"
		gzip -9n -c "$bindir/Packages" > "$bindir/Packages.gz"
	done
	rm -f "$dir/Packages.all"
}

serve() { # <dir> -> sets BASE_URL, SERVER_PID
	local dir="$1" port tries=0
	while :; do
		port=$((20000 + RANDOM % 20000))
		tries=$((tries + 1))
		python3 -m http.server --bind 127.0.0.1 --directory "$dir" "$port" > /dev/null 2>&1 &
		SERVER_PID=$!
		for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
			curl -fsS -o /dev/null "http://127.0.0.1:${port}/" 2>/dev/null && break
			sleep 0.25
		done
		if curl -fsS -o /dev/null "http://127.0.0.1:${port}/" 2>/dev/null; then
			break
		fi
		kill "$SERVER_PID" 2>/dev/null || true
		[ "$tries" -lt 5 ] || fail "could not start local HTTP server"
	done
	BASE_URL="http://127.0.0.1:${port}"
}

# --- throwaway signing key -----------------------------------------------------
log "ephemeral throwaway signing key (temporary GNUPGHOME)"
GNUPGHOME="$WORK/gnupg"
mkdir -m 0700 "$GNUPGHOME"
gpg --homedir "$GNUPGHOME" --batch --passphrase '' --quick-gen-key "public-apt dry-run test" ed25519 sign never > /dev/null 2>&1
FPR="$(gpg --homedir "$GNUPGHOME" --batch --with-colons --list-secret-keys | awk -F: '$1 == "fpr" { print $10; exit }')"
gpg --homedir "$GNUPGHOME" --armor --export "$FPR" > "$WORK/test-keyring.asc"
pass "throwaway key ${FPR}"

# --- run publish.sh ------------------------------------------------------------
run_publish() { # <site-dir> <version> <prior-site-dir> [NEW_DEB_AMD64] [NEW_DEB_ARM64]
	local site="$1" ver="$2" prior="$3" amd64="${4:-}" arm64="${5:-}"
	rm -rf "$site"
	if [ -n "$SERVER_PID" ]; then
		kill "$SERVER_PID" 2>/dev/null || true
	fi
	sleep 0.3
	serve "$prior"
	# shellcheck disable=SC2086
	env SITE_DIR="$site" RELEASE_VERSION="$ver" KEYRING_SRC="$WORK/test-keyring.asc" \
		SUITES="bookworm trixie" ARCHES="amd64 arm64" BASE_URL="$BASE_URL" GNUPGHOME="$GNUPGHOME" \
		${amd64:+NEW_DEB_AMD64="$amd64"} ${arm64:+NEW_DEB_ARM64="$arm64"} \
		bash "$PUBLISH" > "$site.log" 2>&1 || {
			echo "--- publish.sh failed (last lines of ${site}.log):" >&2
			tail -n 15 "$site.log" >&2
			return 1
		}
}

pool_files() { (cd "$1/$POOL_REL" && find . -maxdepth 1 -type f -name '*.deb' -printf '%f\n' | LC_ALL=C sort); }
expect_pool() { # <site> <expected...>
	local site="$1" want got
	shift
	want="$(printf '%s\n' "$@" | LC_ALL=C sort)"
	got="$(pool_files "$site")"
	[ "$want" = "$got" ] || fail "$(printf '%b' "pool mismatch in $site\n--- want\n$want\n--- got\n$got")"
	pass "pool is exactly: $(printf '%s ' "$@" | sed 's/ $//')"
}

check_site() { # <site> <label>
	local site="$1" label="$2" suite arch n
	for suite in bookworm trixie; do
		grep -qx "Architectures: amd64 arm64" "$site/dists/$suite/Release" || fail "$label: $suite Release Architectures"
		n="$(grep -Ec '^ +[0-9a-f]{64} +[0-9]+ +main/binary-(amd64|arm64)/Packages(\.gz)?$' "$site/dists/$suite/Release")"
		[ "$n" = 4 ] || fail "$label: $suite Release lists $n of 4 Packages checksums"
		sig_out="$(gpg --homedir "$WORK/verify" --batch --verify "$site/dists/$suite/InRelease" 2>&1)"
		printf '%s\n' "$sig_out" | grep -q "Good signature" || fail "$label: $suite InRelease signature: $sig_out"
		gpg --homedir "$WORK/verify" --batch --verify "$site/dists/$suite/Release.gpg" "$site/dists/$suite/Release" 2>&1 | grep -q "Good signature" || fail "$label: $suite Release.gpg signature"
		printf '%s\n' "$sig_out" | tr -d ' ' | grep -q "fingerprint:${FPR}" || fail "$label: $suite signed by unexpected key: $sig_out"
		for arch in amd64 arm64; do
			if [ ! -s "$site/dists/$suite/main/binary-$arch/Packages" ] || [ ! -s "$site/dists/$suite/main/binary-$arch/Packages.gz" ]; then
				fail "$label: $suite binary-$arch index"
			fi
			awk '/^Architecture:/ { print $2 }' "$site/dists/$suite/main/binary-$arch/Packages" | grep -qv "^$arch$" && fail "$label: $suite binary-$arch has foreign stanzas"
			while read -r f; do [ -f "$site/$f" ] || fail "$label: $suite binary-$arch dangling $f"; done < <(awk '/^Filename:/ { print $2 }' "$site/dists/$suite/main/binary-$arch/Packages")
		done
		pass "$label: $suite -> Architectures: amd64 arm64, 4 index checksums, InRelease + Release.gpg Good signature (${FPR:0:8}...), per-arch indexes consistent"
	done
}

mkdir -m 0700 "$WORK/verify"
gpg --homedir "$WORK/verify" --batch --quiet --import "$WORK/test-keyring.asc"

# debs for the new release
make_deb 2.11.9-2 amd64 "$WORK/new"
make_deb 2.11.9-2 arm64 "$WORK/new"
NEW_AMD64="$WORK/new/caddy-hetzner_2.11.9-2_amd64.deb"
NEW_ARM64="$WORK/new/caddy-hetzner_2.11.9-2_arm64.deb"

# --- A: pre-arm64 site (amd64-only 2.11.9-1), publish 2.11.9-2 for both --------
log "A: publish 2.11.9-2 amd64+arm64 over the live-style amd64-only 2.11.9-1 site"
build_prior_site "$WORK/priorA" 2.11.9-1:amd64
run_publish "$WORK/siteA" 2.11.9-2 "$WORK/priorA" "$NEW_AMD64" "$NEW_ARM64"
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/dists/bookworm/main/binary-arm64/Packages" || true)"
[ "$code" = 404 ] || fail "A: simulated prior site should answer 404 for binary-arm64/Packages (got $code)"
grep -q "no previously published arm64 index (HTTP 404" "$WORK/siteA.log" || fail "A: arm64 404 not treated as bootstrap: $(head -5 "$WORK/siteA.log")"
grep -q "recovered 1 prior package" "$WORK/siteA.log" || fail "A: expected 1 recovered package"
expect_pool "$WORK/siteA" caddy-hetzner_2.11.9-1_amd64.deb caddy-hetzner_2.11.9-2_amd64.deb caddy-hetzner_2.11.9-2_arm64.deb
check_site "$WORK/siteA" A
[ "$(awk '/^Filename:/ { print $2 }' "$WORK/siteA/dists/bookworm/main/binary-amd64/Packages" | wc -l)" = 2 ] || fail "A: binary-amd64 should list 2 packages"
[ "$(awk '/^Filename:/ { print $2 }' "$WORK/siteA/dists/bookworm/main/binary-arm64/Packages" | wc -l)" = 1 ] || fail "A: binary-arm64 should list 1 package"
grep -q "^Filename: pool/main/c/caddy-hetzner/caddy-hetzner_2.11.9-2_arm64.deb$" "$WORK/siteA/dists/bookworm/main/binary-arm64/Packages" || fail "A: arm64 Filename"
pass "A: legacy amd64-only 2.11.9-1 kept alongside 2.11.9-2 amd64 + arm64 (2 versions <= KEEP_VERSIONS)"
grep -E '^(==> (keep|delete|recovering|no previously)|Architectures)' "$WORK/siteA.log" | sed 's/^/      /'

# --- B: retention over 7 prior versions ---------------------------------------
log "B: 7 prior versions (arm64 from 2.11.9-3 on), publish 2.11.9-8 -> keep newest 5 versions"
build_prior_site "$WORK/priorB" 2.11.9-1:amd64 2.11.9-2:amd64 2.11.9-3:amd64 2.11.9-3:arm64 \
	2.11.9-4:amd64 2.11.9-4:arm64 2.11.9-5:amd64 2.11.9-5:arm64 2.11.9-6:amd64 2.11.9-6:arm64 2.11.9-7:amd64 2.11.9-7:arm64
make_deb 2.11.9-8 amd64 "$WORK/new8"
make_deb 2.11.9-8 arm64 "$WORK/new8"
run_publish "$WORK/siteB" 2.11.9-8 "$WORK/priorB" "$WORK/new8/caddy-hetzner_2.11.9-8_amd64.deb" "$WORK/new8/caddy-hetzner_2.11.9-8_arm64.deb"
grep -q "recovered 12 prior package" "$WORK/siteB.log" || fail "B: expected 12 recovered packages"
expect_pool "$WORK/siteB" caddy-hetzner_2.11.9-4_amd64.deb caddy-hetzner_2.11.9-4_arm64.deb \
	caddy-hetzner_2.11.9-5_amd64.deb caddy-hetzner_2.11.9-5_arm64.deb \
	caddy-hetzner_2.11.9-6_amd64.deb caddy-hetzner_2.11.9-6_arm64.deb \
	caddy-hetzner_2.11.9-7_amd64.deb caddy-hetzner_2.11.9-7_arm64.deb \
	caddy-hetzner_2.11.9-8_amd64.deb caddy-hetzner_2.11.9-8_arm64.deb
check_site "$WORK/siteB" B
[ "$(grep -c '^==> delete' "$WORK/siteB.log")" = 4 ] || fail "B: expected 4 deletions (1,2 amd64 + 3 amd64/arm64)"
pass "B: versions 2.11.9-1..3 dropped with all their debs (4 files), 2.11.9-4..8 kept with both arches"
grep -E '^==> (keep|delete)' "$WORK/siteB.log" | sed 's/^/      /'

# --- C: re-published older version is always kept -----------------------------
log "C: prior 2.11.9-3..7 both arches, re-publish older 2.11.9-2 -> it is kept, 2.11.9-3 (oldest of the window) dropped"
build_prior_site "$WORK/priorC" 2.11.9-3:amd64 2.11.9-3:arm64 2.11.9-4:amd64 2.11.9-4:arm64 \
	2.11.9-5:amd64 2.11.9-5:arm64 2.11.9-6:amd64 2.11.9-6:arm64 2.11.9-7:amd64 2.11.9-7:arm64
run_publish "$WORK/siteC" 2.11.9-2 "$WORK/priorC" "$NEW_AMD64" "$NEW_ARM64"
expect_pool "$WORK/siteC" caddy-hetzner_2.11.9-2_amd64.deb caddy-hetzner_2.11.9-2_arm64.deb \
	caddy-hetzner_2.11.9-4_amd64.deb caddy-hetzner_2.11.9-4_arm64.deb \
	caddy-hetzner_2.11.9-5_amd64.deb caddy-hetzner_2.11.9-5_arm64.deb \
	caddy-hetzner_2.11.9-6_amd64.deb caddy-hetzner_2.11.9-6_arm64.deb \
	caddy-hetzner_2.11.9-7_amd64.deb caddy-hetzner_2.11.9-7_arm64.deb
check_site "$WORK/siteC" C
pass "C: newly published 2.11.9-2 kept although older than the pool; still 5 versions, dropped version 3 lost both arches"
grep -E '^==> (keep|delete)' "$WORK/siteC.log" | sed 's/^/      /'

# --- E: recovery from an already dual-arch site (union + dedupe, sha verify) ---
log "E: prior site already dual-arch (site B) -> union of both indexes, dedupe by filename, sha256 verified"
run_publish "$WORK/siteE" 2.11.9-8 "$WORK/siteB" "$WORK/new8/caddy-hetzner_2.11.9-8_amd64.deb" "$WORK/new8/caddy-hetzner_2.11.9-8_arm64.deb"
grep -q "recovered 8 prior package" "$WORK/siteE.log" || fail "E: expected 8 recovered packages (new 2.11.9-8 pair skipped)"
# shellcheck disable=SC2046
expect_pool "$WORK/siteE" $(pool_files "$WORK/siteB")
check_site "$WORK/siteE" E
pass "E: idempotent re-publish over a dual-arch site"

# --- D: failure modes ---------------------------------------------------------
log "D1: arm64 .deb missing -> must fail"
if run_publish "$WORK/siteD1" 2.11.9-2 "$WORK/priorA" "$NEW_AMD64" "" 2>/dev/null; then fail "D1: publish succeeded without arm64 deb"; fi
grep -q "ERROR: NEW_DEB_ARM64 must be set" "$WORK/siteD1.log" || fail "D1: wrong error: $(head -3 "$WORK/siteD1.log")"
[ ! -e "$WORK/siteD1" ] || fail "D1: site dir must not exist"
pass "D1: refused: $(grep ERROR "$WORK/siteD1.log")"

log "D2: arm64 .deb with wrong Architecture -> must fail"
make_deb 2.11.9-2 amd64 "$WORK/wrong"
if run_publish "$WORK/siteD2" 2.11.9-2 "$WORK/priorA" "$NEW_AMD64" "$WORK/wrong/caddy-hetzner_2.11.9-2_amd64.deb" 2>/dev/null; then fail "D2: publish succeeded"; fi
grep -q "Architecture is not arm64" "$WORK/siteD2.log" || fail "D2: wrong error"
pass "D2: refused: $(grep ERROR "$WORK/siteD2.log")"

log "D3: sha256 mismatch in prior index -> must fail"
build_prior_site "$WORK/priorD3" 2.11.9-1:amd64
sed -i 's/^SHA256: [0-9a-f]\{64\}$/SHA256: 0000000000000000000000000000000000000000000000000000000000000000/' "$WORK/priorD3/dists/bookworm/main/binary-amd64/Packages"
if run_publish "$WORK/siteD3" 2.11.9-2 "$WORK/priorD3" "$NEW_AMD64" "$NEW_ARM64" 2>/dev/null; then fail "D3: publish succeeded"; fi
grep -q "sha256 mismatch" "$WORK/siteD3.log" || fail "D3: wrong error"
pass "D3: refused: $(grep ERROR "$WORK/siteD3.log")"

log "D4: path traversal in prior index -> must fail"
build_prior_site "$WORK/priorD4" 2.11.9-1:amd64
sed -i "s#^Filename: pool/main/c/caddy-hetzner/caddy-hetzner_2.11.9-1_amd64.deb\$#Filename: pool/main/c/caddy-hetzner/../../../etc/passwd#" "$WORK/priorD4/dists/bookworm/main/binary-amd64/Packages"
if run_publish "$WORK/siteD4" 2.11.9-2 "$WORK/priorD4" "$NEW_AMD64" "$NEW_ARM64" 2>/dev/null; then fail "D4: publish succeeded"; fi
grep -q "refusing" "$WORK/siteD4.log" || fail "D4: wrong error"
pass "D4: refused: $(grep ERROR "$WORK/siteD4.log")"

# --- final: site tree + apt-facing metadata of scenario A ---------------------
log "site A tree"
(cd "$WORK/siteA" && find . -type f | LC_ALL=C sort | sed 's|^\./|      |')
log "site A dists/bookworm/Release"
sed 's/^/      /' "$WORK/siteA/dists/bookworm/Release"

# Keep scenario A around for the optional apt test (tests/apt-dryrun.sh).
if [ -n "${DRYRUN_KEEP_SITE:-}" ]; then
	rm -rf "$DRYRUN_KEEP_SITE"
	mkdir -p "$DRYRUN_KEEP_SITE"
	cp -a "$WORK/siteA/." "$DRYRUN_KEEP_SITE/"
	cp "$WORK/test-keyring.asc" "$DRYRUN_KEEP_SITE/../dryrun-keyring.asc"
	cp "$NEW_AMD64" "$DRYRUN_KEEP_SITE/../dryrun-new-amd64.deb"
	log "site A copied to $DRYRUN_KEEP_SITE (keyring: $(dirname "$DRYRUN_KEEP_SITE")/dryrun-keyring.asc)"
fi

log "ALL DRY-RUN CHECKS PASSED"
