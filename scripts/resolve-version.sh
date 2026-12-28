#!/usr/bin/env bash
#
# Resolve and validate the Debian package version for this run.
#
#   push of tag v<X>-<N>         ->  RELEASE_VERSION=<X>-<N>
#   workflow_dispatch input      ->  RELEASE_VERSION as given (e.g. 2.11.9-1)
#
# The Caddy version pinned in .github/workflows/apt.yml (CADDY_VERSION) is the
# source of truth: any tag or input that does not match
# ^<CADDY_VERSION without v>-[0-9]+$ fails the run.
#
# Writes RELEASE_VERSION to $GITHUB_ENV when set, and always prints it.
set -euo pipefail

: "${CADDY_VERSION:?CADDY_VERSION must be set}"

event="${GITHUB_EVENT_NAME:-}"
if [ "$event" = "push" ]; then
	tag="${GITHUB_REF_NAME:?GITHUB_REF_NAME must be set for tag pushes}"
	case "$tag" in
		v*) raw="${tag#v}" ;;
		*)
			echo "ERROR: tag '$tag' must start with 'v' (expected v${CADDY_VERSION#v}-<N>)" >&2
			exit 1
			;;
	esac
	source_desc="tag '$tag'"
elif [ "$event" = "workflow_dispatch" ]; then
	raw="${INPUT_VERSION:-}"
	[ -n "$raw" ] || {
		echo "ERROR: workflow_dispatch requires the 'version' input (e.g. ${CADDY_VERSION#v}-1)" >&2
		exit 1
	}
	source_desc="workflow_dispatch input"
else
	echo "ERROR: unsupported event '$event' (only tag push and workflow_dispatch are allowed)" >&2
	exit 1
fi

base="${CADDY_VERSION#v}"
pattern="^${base//./\\.}-[0-9]+\$"
if ! [[ "$raw" =~ $pattern ]]; then
	echo "ERROR: ${source_desc} yields '$raw', which does not match ${pattern} (Caddy is pinned to ${CADDY_VERSION})" >&2
	exit 1
fi

echo "RELEASE_VERSION=${raw}"
if [ -n "${GITHUB_ENV:-}" ]; then
	echo "RELEASE_VERSION=${raw}" >> "$GITHUB_ENV"
fi
