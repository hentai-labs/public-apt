#!/usr/bin/env bash
#
# Assemble and sign the public-apt site for one release.
#
# The workflow has no `contents: write`, so the published GitHub Pages site is
# the only durable pool: the previously published Packages index is fetched
# from BASE_URL, its .deb files are downloaded into the fresh pool, the new
# .deb is added, the newest KEEP_VERSIONS Debian versions are retained, and
# the index is rebuilt from the whole resulting pool. Both suites index the
# same (amd64) pool.
#
# Required environment:
#   SITE_DIR         output directory for the site (must not exist yet)
#   NEW_DEB          path to the .deb built by the build job
#   RELEASE_VERSION  Debian version of NEW_DEB, e.g. 2.11.9-1
#   KEYRING_SRC      path to the committed public keyring (keyring.asc)
#   SUITES           space-separated suite/codename list (e.g. "bookworm trixie")
#   BASE_URL         published site root (e.g. https://hentai-labs.github.io/public-apt)
#   GNUPGHOME        gpg home containing the imported signing secret key
#   KEEP_VERSIONS    optional, number of Debian versions kept (default 5)
set -euo pipefail

for v in SITE_DIR NEW_DEB RELEASE_VERSION KEYRING_SRC SUITES BASE_URL GNUPGHOME; do
	[ -n "${!v:-}" ] || {
		echo "ERROR: ${v} must be set" >&2
		exit 1
	}
done
KEEP_VERSIONS="${KEEP_VERSIONS:-5}"

POOL_REL="pool/main/c/caddy-hetzner"
NEW_DEB_NAME="caddy-hetzner_${RELEASE_VERSION}_amd64.deb"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/public-apt-publish.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

log() { printf '==> %s\n' "$*"; }
die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

[ -f "$NEW_DEB" ] || die "new package not found: $NEW_DEB"
[ -f "$KEYRING_SRC" ] || die "public keyring not found: $KEYRING_SRC"
[ -d "$GNUPGHOME" ] || die "GNUPGHOME does not exist: $GNUPGHOME"
[ ! -e "$SITE_DIR" ] || die "SITE_DIR already exists: $SITE_DIR"

mkdir -p "$SITE_DIR/$POOL_REL"

# 1. The package being released always enters the pool.
log "adding new package ${NEW_DEB_NAME}"
install -m 0644 "$NEW_DEB" "$SITE_DIR/$POOL_REL/$NEW_DEB_NAME"

# 2. Recover the previously published pool from the live site.
prior_index="$WORK/prior-Packages"
prior_url="${BASE_URL%/}/dists/bookworm/main/binary-amd64/Packages"
code="$(curl -sS -o "$prior_index" -w '%{http_code}' --retry 3 --retry-delay 2 "$prior_url" || true)"
if [ "$code" = "200" ] && [ -s "$prior_index" ]; then
	log "recovering prior pool from ${prior_url}"
	retrieved=0
	while IFS=$'\t' read -r fname sha; do
		[ -n "$fname" ] || continue
		case "$fname" in
			"$POOL_REL"/caddy-hetzner_*_amd64.deb) ;;
			*) die "refusing unexpected Filename in prior index: ${fname}" ;;
		esac
		case "$fname" in
			*..*) die "refusing path traversal in prior index: ${fname}" ;;
		esac
		base="${fname##*/}"
		if [ "$base" = "$NEW_DEB_NAME" ]; then
			log "skipping prior ${base} (replaced by the new build)"
			continue
		fi
		url="${BASE_URL%/}/${fname}"
		curl -fsS --retry 3 --retry-delay 2 -o "$SITE_DIR/$fname" "$url" || die "failed to download ${url}"
		if [ -n "$sha" ]; then
			printf '%s  %s\n' "$sha" "$SITE_DIR/$fname" | sha256sum -c - > /dev/null || die "sha256 mismatch for ${fname}"
		fi
		retrieved=$((retrieved + 1))
	done < <(awk '
		function flush() { if (f != "") printf "%s\t%s\n", f, s; f = ""; s = "" }
		/^$/ { flush(); next }
		/^Filename:/ { f = $2 }
		/^SHA256:/ { s = $2 }
		END { flush() }
	' "$prior_index")
	log "recovered ${retrieved} prior package(s)"
elif [ "$code" = "404" ] || [ "$code" = "200" ]; then
	log "no previously published index (HTTP ${code} from ${prior_url}) - bootstrapping a new pool"
else
	die "unexpected HTTP ${code} fetching ${prior_url}"
fi

# 3. Pool retention: keep the newest KEEP_VERSIONS Debian versions, and always
#    keep the release being published.
log "applying pool retention (keep newest ${KEEP_VERSIONS} versions)"
deb_version() {
	local b="${1##*/}"
	b="${b#caddy-hetzner_}"
	printf '%s\n' "${b%_amd64.deb}"
}

deb_paths=()
while IFS= read -r p; do
	deb_paths+=("$p")
done < <(find "$SITE_DIR/$POOL_REL" -maxdepth 1 -type f -name 'caddy-hetzner_*_amd64.deb' | LC_ALL=C sort)
((${#deb_paths[@]} > 0)) || die "pool is empty"

# newest first, using dpkg's Debian version comparison
sorted=()
while ((${#deb_paths[@]} > 0)); do
	best_i=0
	for i in "${!deb_paths[@]}"; do
		if dpkg --compare-versions "$(deb_version "${deb_paths[$i]}")" gt "$(deb_version "${deb_paths[$best_i]}")"; then
			best_i=$i
		fi
	done
	sorted+=("${deb_paths[$best_i]}")
	unset 'deb_paths[best_i]'
	deb_paths=("${deb_paths[@]}")
done

keep=("${sorted[@]:0:$KEEP_VERSIONS}")
if ! printf '%s\n' "${keep[@]}" | grep -qxF "$SITE_DIR/$POOL_REL/$NEW_DEB_NAME"; then
	keep=("$SITE_DIR/$POOL_REL/$NEW_DEB_NAME" "${keep[@]:0:$((KEEP_VERSIONS - 1))}")
fi

for f in "${sorted[@]}"; do
	if printf '%s\n' "${keep[@]}" | grep -qxF "$f"; then
		log "keep   $(basename "$f")"
	else
		log "delete $(basename "$f")"
		rm -f -- "$f"
	fi
done

# 4. Published public key at the site root.
install -m 0644 "$KEYRING_SRC" "$SITE_DIR/keyring.asc"

# 5. Rebuild the index for every suite from the whole current pool.
for suite in $SUITES; do
	log "indexing suite '${suite}'"
	bindir="$SITE_DIR/dists/$suite/main/binary-amd64"
	mkdir -p "$bindir"
	(cd "$SITE_DIR" && apt-ftparchive packages pool) > "$bindir/Packages"
	[ -s "$bindir/Packages" ] || die "empty Packages index for suite ${suite}"
	gzip -9n -c "$bindir/Packages" > "$bindir/Packages.gz"

	(
		cd "$SITE_DIR/dists/$suite"
		apt-ftparchive \
			-o "APT::FTPArchive::Release::Origin=hentai-labs" \
			-o "APT::FTPArchive::Release::Label=hentai-labs public-apt" \
			-o "APT::FTPArchive::Release::Suite=$suite" \
			-o "APT::FTPArchive::Release::Codename=$suite" \
			-o "APT::FTPArchive::Release::Architectures=amd64" \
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

# 6. Self-check: verify the signatures using only the committed public keyring
#    (a clean, separate keyring proves the committed key matches the secret).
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
