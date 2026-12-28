#!/usr/bin/env bash
#
# Assemble and sign the public-apt site for one release.
#
# The workflow has no `contents: write`, so the published GitHub Pages site is
# the only durable pool: the previously published per-architecture Packages
# indexes are fetched from BASE_URL, their .deb files are downloaded into the
# fresh pool, the new .deb of every architecture is added, the newest
# KEEP_VERSIONS Debian versions are retained (all architectures of a kept
# version together), and the per-architecture indexes are rebuilt from the
# whole resulting pool. Both suites index the same pool.
#
# Required environment:
#   SITE_DIR         output directory for the site (must not exist yet)
#   NEW_DEB_<ARCH>   path to the .deb built by the build job for each arch in
#                    ARCHES, upper-cased: NEW_DEB_AMD64, NEW_DEB_ARM64
#   RELEASE_VERSION  Debian version of the new .debs, e.g. 2.11.9-1
#   KEYRING_SRC      path to the committed public keyring (keyring.asc)
#   SUITES           space-separated suite/codename list (e.g. "bookworm trixie")
#   ARCHES           space-separated Debian architecture list (e.g. "amd64 arm64")
#   BASE_URL         published site root (e.g. https://hentai-labs.github.io/public-apt)
#   GNUPGHOME        gpg home containing the imported signing secret key
#   KEEP_VERSIONS    optional, number of Debian versions kept (default 5)
set -euo pipefail

for v in SITE_DIR RELEASE_VERSION KEYRING_SRC SUITES ARCHES BASE_URL GNUPGHOME; do
	[ -n "${!v:-}" ] || {
		echo "ERROR: ${v} must be set" >&2
		exit 1
	}
done
KEEP_VERSIONS="${KEEP_VERSIONS:-5}"
[[ "$KEEP_VERSIONS" =~ ^[1-9][0-9]*$ ]] || {
	echo "ERROR: KEEP_VERSIONS must be a positive integer, got '${KEEP_VERSIONS}'" >&2
	exit 1
}
# Normalise whitespace in the list variables (single spaces, as written to Release).
# shellcheck disable=SC2086,SC2116
ARCHES="$(echo $ARCHES)"
# shellcheck disable=SC2086,SC2116
SUITES="$(echo $SUITES)"

POOL_REL="pool/main/c/caddy-hetzner"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/public-apt-publish.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

log() { printf '==> %s\n' "$*"; }
die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}
upper() { printf '%s' "$1" | tr 'abcdefghijklmnopqrstuvwxyz' 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'; }
deb_arch() {
	local b="${1##*/}"
	b="${b%.deb}"
	printf '%s\n' "${b##*_}"
}
deb_version() {
	local b="${1##*/}"
	b="${b#caddy-hetzner_}"
	printf '%s\n' "${b%_*}"
}

[ -f "$KEYRING_SRC" ] || die "public keyring not found: $KEYRING_SRC"
[ -d "$GNUPGHOME" ] || die "GNUPGHOME does not exist: $GNUPGHOME"
[ ! -e "$SITE_DIR" ] || die "SITE_DIR already exists: $SITE_DIR"
for tool in apt-ftparchive curl dpkg-deb dpkg gpg gzip; do
	command -v "$tool" > /dev/null 2>&1 || die "required tool not found: $tool"
done

# Exactly one new .deb per configured architecture, each with matching control
# fields - publishing must fail if any architecture is missing.
declare -A NEW_DEB NEW_DEB_NAME
for arch in $ARCHES; do
	var="NEW_DEB_$(upper "$arch")"
	val="${!var:-}"
	[ -n "$val" ] || die "${var} must be set (new ${arch} package of ${RELEASE_VERSION})"
	[ -f "$val" ] || die "new package not found: $val"
	[ "$(dpkg-deb -f "$val" Package)" = "caddy-hetzner" ] || die "${val}: Package is not caddy-hetzner"
	[ "$(dpkg-deb -f "$val" Version)" = "$RELEASE_VERSION" ] || die "${val}: Version is not ${RELEASE_VERSION}"
	[ "$(dpkg-deb -f "$val" Architecture)" = "$arch" ] || die "${val}: Architecture is not ${arch}"
	NEW_DEB[$arch]="$val"
	NEW_DEB_NAME[$arch]="caddy-hetzner_${RELEASE_VERSION}_${arch}.deb"
	log "new ${arch} package: $val"
done

mkdir -p "$SITE_DIR/$POOL_REL"

# 1. The packages being released always enter the pool.
for arch in $ARCHES; do
	log "adding new package ${NEW_DEB_NAME[$arch]}"
	install -m 0644 "${NEW_DEB[$arch]}" "$SITE_DIR/$POOL_REL/${NEW_DEB_NAME[$arch]}"
done

# 2. Recover the previously published pool from the live site, architecture by
#    architecture (a site published before an architecture existed answers 404
#    for its index - that is a bootstrap for this file, not an error).
declare -A seen
recovered=0
for arch in $ARCHES; do
	prior_index="$WORK/prior-Packages-${arch}"
	prior_url="${BASE_URL%/}/dists/bookworm/main/binary-${arch}/Packages"
	code="$(curl -sS -o "$prior_index" -w '%{http_code}' --retry 3 --retry-delay 2 "$prior_url" || true)"
	if [ "$code" = "404" ] || { [ "$code" = "200" ] && [ ! -s "$prior_index" ]; }; then
		log "no previously published ${arch} index (HTTP ${code} from ${prior_url}) - bootstrapping"
		continue
	elif [ "$code" != "200" ]; then
		die "unexpected HTTP ${code} fetching ${prior_url}"
	fi
	log "recovering prior ${arch} packages from ${prior_url}"
	while IFS=$'\t' read -r fname sha; do
		[ -n "$fname" ] || continue
		case "$fname" in
			/*) die "refusing absolute path in prior index: ${fname}" ;;
		esac
		case "/${fname}/" in
			*/../* | */./* | *//*) die "refusing path traversal in prior index: ${fname}" ;;
		esac
		ok=0
		for a in $ARCHES; do
			case "$fname" in "$POOL_REL"/caddy-hetzner_*_"$a".deb) ok=1 ;; esac
		done
		[ "$ok" = 1 ] || die "refusing unexpected Filename in prior index: ${fname}"
		base="${fname##*/}"
		if [ -n "${seen[$fname]:-}" ]; then
			continue
		fi
		seen[$fname]=1
		replaced=""
		for a in $ARCHES; do
			[ "$base" = "${NEW_DEB_NAME[$a]}" ] && replaced=1
		done
		if [ -n "$replaced" ]; then
			log "skipping prior ${base} (replaced by the new build)"
			continue
		fi
		url="${BASE_URL%/}/${fname}"
		curl -fsS --retry 3 --retry-delay 2 -o "$SITE_DIR/$fname" "$url" || die "failed to download ${url}"
		if [ -n "$sha" ]; then
			printf '%s  %s\n' "$sha" "$SITE_DIR/$fname" | sha256sum -c - > /dev/null || die "sha256 mismatch for ${fname}"
		fi
		recovered=$((recovered + 1))
	done < <(awk '
		function flush() { if (f != "") printf "%s\t%s\n", f, s; f = ""; s = "" }
		/^$/ { flush(); next }
		/^Filename:/ { f = $2 }
		/^SHA256:/ { s = $2 }
		END { flush() }
	' "$prior_index")
done
log "recovered ${recovered} prior package(s)"

# 3. Pool retention: the version set is the union of versions across all
#    architectures in the pool; keep the newest KEEP_VERSIONS versions and
#    keep every architecture's .deb of a kept version together. The release
#    being published is always kept.
log "applying pool retention (keep newest ${KEEP_VERSIONS} versions, all architectures together)"
deb_paths=()
while IFS= read -r p; do
	deb_paths+=("$p")
done < <(find "$SITE_DIR/$POOL_REL" -maxdepth 1 -type f -name 'caddy-hetzner_*.deb' | LC_ALL=C sort)
((${#deb_paths[@]} > 0)) || die "pool is empty"
for p in "${deb_paths[@]}"; do
	ok=0
	for a in $ARCHES; do
		case "${p##*/}" in caddy-hetzner_*_"$a".deb) ok=1 ;; esac
	done
	[ "$ok" = 1 ] || die "unexpected package in pool: ${p}"
done

versions=()
for p in "${deb_paths[@]}"; do
	v="$(deb_version "$p")"
	known=0
	for k in ${versions+"${versions[@]}"}; do [ "$k" = "$v" ] && known=1; done
	[ "$known" = 1 ] || versions+=("$v")
done

# newest first, using dpkg's Debian version comparison
sorted=()
while ((${#versions[@]} > 0)); do
	best_i=0
	for i in "${!versions[@]}"; do
		if dpkg --compare-versions "${versions[$i]}" gt "${versions[$best_i]}"; then
			best_i=$i
		fi
	done
	sorted+=("${versions[$best_i]}")
	unset 'versions[best_i]'
	versions=("${versions[@]}")
done

keep=("${sorted[@]:0:$KEEP_VERSIONS}")
new_kept=0
for k in "${keep[@]}"; do [ "$k" = "$RELEASE_VERSION" ] && new_kept=1; done
if [ "$new_kept" != 1 ]; then
	keep=("$RELEASE_VERSION" "${keep[@]:0:$((KEEP_VERSIONS - 1))}")
fi

for p in "${deb_paths[@]}"; do
	v="$(deb_version "$p")"
	kept=0
	for k in "${keep[@]}"; do [ "$k" = "$v" ] && kept=1; done
	if [ "$kept" = 1 ]; then
		log "keep   $(basename "$p")"
	else
		log "delete $(basename "$p")"
		rm -f -- "$p"
	fi
done

# 4. Published public key at the site root.
install -m 0644 "$KEYRING_SRC" "$SITE_DIR/keyring.asc"

# 5. Rebuild the per-architecture indexes for every suite from the whole pool:
#    dists/<suite>/main/binary-<arch>/Packages{,.gz} contain only the stanzas
#    of their own Architecture, then Release covers every binary-<arch> dir.
for suite in $SUITES; do
	log "indexing suite '${suite}'"
	(cd "$SITE_DIR" && apt-ftparchive packages pool) > "$WORK/Packages-all"
	[ -s "$WORK/Packages-all" ] || die "apt-ftparchive produced an empty index for suite ${suite}"
	for arch in $ARCHES; do
		bindir="$SITE_DIR/dists/$suite/main/binary-$arch"
		mkdir -p "$bindir"
		awk -v arch="$arch" '
			BEGIN { RS = ""; FS = "\n" }
			{
				mine = 0
				for (i = 1; i <= NF; i++) if ($i == "Architecture: " arch) mine = 1
				if (mine) print $0 "\n"
			}
		' "$WORK/Packages-all" > "$bindir/Packages"
		[ -s "$bindir/Packages" ] || die "empty Packages index for suite ${suite} architecture ${arch}"
		gzip -9n -c "$bindir/Packages" > "$bindir/Packages.gz"
	done

	(
		cd "$SITE_DIR/dists/$suite"
		apt-ftparchive \
			-o "APT::FTPArchive::Release::Origin=hentai-labs" \
			-o "APT::FTPArchive::Release::Label=hentai-labs public-apt" \
			-o "APT::FTPArchive::Release::Suite=$suite" \
			-o "APT::FTPArchive::Release::Codename=$suite" \
			-o "APT::FTPArchive::Release::Architectures=${ARCHES}" \
			-o "APT::FTPArchive::Release::Components=main" \
			-o "APT::FTPArchive::Release::Date=$(date -Ru)" \
			-o "APT::FTPArchive::Release::Description=hentai-labs public apt repository (caddy-hetzner)" \
			release .
	) > "$WORK/Release"
	[ -s "$WORK/Release" ] || die "empty Release file for suite ${suite}"
	mv "$WORK/Release" "$SITE_DIR/dists/$suite/Release"

	# Sign with the key imported into GNUPGHOME by the workflow.
	(
		cd "$SITE_DIR/dists/$suite"
		gpg --batch --yes --clearsign --digest-algo SHA256 -o InRelease Release
		gpg --batch --yes --armor --detach-sign --digest-algo SHA256 -o Release.gpg Release
	)
done

# 6. Self-check.
#    a) every architecture index exists, is non-empty and lists exactly the
#       pool packages of that architecture; every Filename resolves inside the
#       site (no orphan .deb, no dangling index entry);
#    b) Release lists all architectures and the checksums of every
#       binary-<arch>/Packages{,.gz}, and those checksums match the files;
#    c) the signatures verify with only the committed public keyring (a clean,
#       separate keyring proves the committed key matches the secret).
log "verifying site structure"
site_real="$(cd "$SITE_DIR" && pwd -P)"
for suite in $SUITES; do
	release="$SITE_DIR/dists/$suite/Release"
	grep -qx "Architectures: ${ARCHES}" "$release" || die "Release for ${suite} does not list 'Architectures: ${ARCHES}'"
	for arch in $ARCHES; do
		bindir="$SITE_DIR/dists/$suite/main/binary-$arch"
		for f in Packages Packages.gz; do
			[ -s "$bindir/$f" ] || die "missing or empty ${bindir#"$SITE_DIR"/}/$f"
			grep -Eq "^ +[0-9a-f]+ +[0-9]+ +main/binary-$arch/$f\$" "$release" \
				|| die "Release for ${suite} has no checksum entry for main/binary-$arch/$f"
		done
		gzip -dc "$bindir/Packages.gz" | cmp -s - "$bindir/Packages" || die "$bindir/Packages.gz differs from Packages"

		count=0
		while IFS= read -r fname; do
			[ -n "$fname" ] || continue
			target="$(realpath -m "$SITE_DIR/$fname")"
			case "$target" in
				"$site_real"/*) ;;
				*) die "Filename escapes the site: ${fname}" ;;
			esac
			[ -f "$target" ] || die "indexed package does not exist in site: ${fname}"
			[ "$(deb_arch "$fname")" = "$arch" ] || die "binary-${arch} index lists foreign package: ${fname}"
			count=$((count + 1))
		done < <(awk '/^Filename:/ { print $2 }' "$bindir/Packages")

		# Every pool .deb of this architecture must be indexed exactly once,
		# in this architecture's index only.
		for p in "$SITE_DIR/$POOL_REL"/caddy-hetzner_*_"$arch".deb; do
			[ -e "$p" ] || continue
			rel="${p#"$SITE_DIR"/}"
			n="$(grep -c "^Filename: ${rel}\$" "$bindir/Packages" || true)"
			[ "$n" = 1 ] || die "${rel} listed ${n} times in binary-${arch} index of ${suite} (expected 1)"
			for other in $ARCHES; do
				[ "$other" = "$arch" ] && continue
				grep -q "^Filename: ${rel}\$" "$SITE_DIR/dists/$suite/main/binary-$other/Packages" \
					&& die "${rel} also listed in binary-${other} index of ${suite}"
			done
		done
		log "${suite}/binary-${arch}: ${count} indexed package(s), all Filenames resolve"
	done

	# Checksums in Release must match the files on disk.
	while read -r sum size name; do
		[ -f "$SITE_DIR/dists/$suite/$name" ] || die "Release lists missing file: $name"
		echo "$sum  $SITE_DIR/dists/$suite/$name" | sha256sum -c - > /dev/null || die "sha256 mismatch for $name"
		[ "$(stat -c %s "$SITE_DIR/dists/$suite/$name")" = "$size" ] || die "size mismatch for $name"
	done < <(awk '/^SHA256:/ { in_sha = 1; next } /^[A-Za-z0-9-]+:/ { in_sha = 0 } in_sha && NF == 3 { print }' "$release")
done

log "verifying InRelease and Release.gpg against $(basename "$KEYRING_SRC")"
verify_home="$WORK/verify-gnupg"
mkdir -m 0700 "$verify_home"
gpg --homedir "$verify_home" --batch --quiet --import "$KEYRING_SRC"
for suite in $SUITES; do
	gpg --homedir "$verify_home" --batch --quiet --verify "$SITE_DIR/dists/$suite/InRelease"
	gpg --homedir "$verify_home" --batch --quiet --verify "$SITE_DIR/dists/$suite/Release.gpg" "$SITE_DIR/dists/$suite/Release"
done
log "all signatures verified"

log "site tree:"
(cd "$SITE_DIR" && find . -type f | LC_ALL=C sort | sed 's|^\./||')
