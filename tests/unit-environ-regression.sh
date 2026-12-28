#!/usr/bin/env bash
#
# Regression check for the removal of `--environ` from the shipped systemd
# units (caddy.service, caddy-api.service).
#
#   1  static   scripts/check-units.sh: pinned sha256 of caddy.service,
#               caddy-api.service and Caddyfile, no `--environ`, exact
#               ExecStart lines, and proof that removing `--environ` is the
#               only delta vs the Debian original. Also checks that README.md
#               quotes the same three sha256 values and no stale
#               `caddy run --environ ...` description.
#   2  systemd  `systemd-analyze verify` on both units when available. The
#               only tolerated output is the container-only message
#               `Command /usr/bin/caddy is not executable: No such file or
#               directory`, and only when no caddy binary is installed; any
#               other line (ExecStart syntax, unknown keys, ...) fails.
#               Without systemd-analyze: syntax check of the unit files
#               (sections, `Key=Value` lines, ExecStart/ExecReload format).
#   3  dynamic  starts a caddy binary with HETZNER_DNS_API_TOKEN=TESTTOKEN123
#               (a dummy value, not a secret) and a minimal localhost config
#               in a scrubbed environment: once WITH `--environ` - the token
#               MUST appear in the captured stdout+stderr, that is the leak
#               the unit fix closes - and once WITHOUT it - the token MUST
#               NOT appear, while the output must be non-empty so the run
#               really happened. The service runs the command without the
#               flag, which is exactly what the shipped units do.
#
# Usage: tests/unit-environ-regression.sh
#   CADDY_BIN   caddy binary for part 3. Default: `command -v caddy`, else
#               tests/mock-caddy-environ.sh - a SIMULATION that only mimics
#               the --environ behaviour; the test reports loudly which binary
#               it used. scripts/build-deb.sh runs this test with the freshly
#               built binary, so the real check executes in CI at build time.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNITS=("$ROOT/packaging/debian/caddy.service" "$ROOT/packaging/debian/caddy-api.service")
CADDYFILE_SRC="$ROOT/packaging/debian/Caddyfile"
TOKEN="TESTTOKEN123" # dummy value, never a real credential
CADDY_PORT="${CADDY_PORT:-18080}"

fail() {
	printf 'FAIL %s\n' "$*" >&2
	exit 1
}
pass() { printf '  ok   %s\n' "$*"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/unit-environ-regression.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home"

# --- 1. static -----------------------------------------------------------------
printf '\n=== static: scripts/check-units.sh\n'
"$ROOT/scripts/check-units.sh"

for f in "${UNITS[@]}" "$CADDYFILE_SRC"; do
	grep -qF "$(sha256sum -- "$f" | awk '{print $1}')" "$ROOT/README.md" \
		|| fail "README.md does not quote the sha256 of $(basename "$f") (Provenance section is stale)"
done
pass "README.md quotes the sha256 of both units and the Caddyfile"

if grep -n -E 'caddy run --environ --(config|resume)' "$ROOT/README.md"; then
	fail "README.md still describes the units as running 'caddy run --environ ...'"
fi
pass "README.md has no stale 'caddy run --environ ...' unit description"

# --- 2. systemd ----------------------------------------------------------------
printf '\n=== systemd unit validation\n'
if command -v systemd-analyze >/dev/null 2>&1; then
	set +e
	verify_out="$(systemd-analyze verify "${UNITS[@]}" 2>&1)"
	verify_rc=$?
	set -e
	verify_filtered="$verify_out"
	if [ ! -x /usr/bin/caddy ]; then
		# Container-only: the package's binary is not installed here.
		verify_filtered="$(printf '%s\n' "$verify_out" | grep -v -E '^caddy(-api)?\.service: Command /usr/bin/caddy is not executable: No such file or directory$' || true)"
	fi
	if [ -n "$(printf '%s' "$verify_filtered" | tr -d '[:space:]')" ]; then
		printf '%s\n' "$verify_filtered" >&2
		fail "systemd-analyze verify reported problems beyond the missing container binary"
	fi
	tolerated="$(printf '%s\n' "$verify_out" | grep -c 'Command /usr/bin/caddy is not executable' || true)"
	pass "systemd-analyze verify: no unit errors (rc=${verify_rc} only because /usr/bin/caddy is not installed here; ${tolerated} tolerated 'not executable' line(s))"
else
	for u in "${UNITS[@]}"; do
		grep -qx '\[Unit\]' "$u" || fail "$u: missing [Unit]"
		grep -qx '\[Service\]' "$u" || fail "$u: missing [Service]"
		grep -qx '\[Install\]' "$u" || fail "$u: missing [Install]"
		grep -qx 'Type=notify' "$u" || fail "$u: Type=notify missing"
		bad="$(grep -v -E '^($|#.*|\[[A-Za-z]+\]|[A-Za-z]+=.*)$' "$u" || true)"
		[ -z "$bad" ] || fail "$u: unparsable lines: $bad"
		grep -qxE 'ExecStart=/[^ ]+ .*' "$u" || fail "$u: ExecStart format"
		pass "$(basename "$u"): sections, Key=Value lines, Type=notify and ExecStart format valid (systemd-analyze not available)"
	done
fi

# --- 3. dynamic ----------------------------------------------------------------
printf '\n=== dynamic: --environ leaks the environment, no flag does not\n'
CADDY_BIN="${CADDY_BIN:-}"
if [ -z "$CADDY_BIN" ]; then
	if command -v caddy >/dev/null 2>&1; then
		CADDY_BIN="$(command -v caddy)"
	else
		CADDY_BIN="$ROOT/tests/mock-caddy-environ.sh"
	fi
fi
[ -x "$CADDY_BIN" ] || fail "CADDY_BIN '$CADDY_BIN' is not executable"
case "$CADDY_BIN" in
*mock-caddy-environ.sh)
	printf '  NOTE: no caddy binary available - using %s\n' "$CADDY_BIN"
	printf '  NOTE: this is a SIMULATION of "caddy run --environ", not a caddy build.\n'
	printf '  NOTE: scripts/build-deb.sh runs this test with the real binary in CI.\n'
	binary_kind="SIMULATION (tests/mock-caddy-environ.sh)"
	;;
*)
	binary_kind="real binary"
	;;
esac

cat >"$WORK/Caddyfile" <<EOF
{
	admin off
	http_port ${CADDY_PORT}
}

http://127.0.0.1:${CADDY_PORT} {
	respond "ok" 200
}
EOF

# Scrubbed environment so the captured --environ dump (which is printed
# below) contains nothing from the host or CI runner except the dummy token.
run_caddy() { # <flag or empty> -> sets RC, writes $WORK/out
	: >"$WORK/out"
	set +e
	timeout 5 env -i \
		PATH="$PATH" HOME="$WORK/home" \
		XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share" \
		HETZNER_DNS_API_TOKEN="$TOKEN" \
		"$CADDY_BIN" run ${1:+$1} --config "$WORK/Caddyfile" --adapter caddyfile \
		>"$WORK/out" 2>&1
	RC=$?
	set -e
}

count_token() { grep -c -F "$TOKEN" "$WORK/out" || true; }

printf 'binary: %s (%s)\n' "$CADDY_BIN" "$binary_kind"

# 3a. WITH --environ: the token is written to the log (= the journal under systemd).
run_caddy --environ
[ "$RC" -eq 124 ] || [ "$RC" -eq 0 ] || {
	cat "$WORK/out"
	fail "caddy run --environ exited ${RC} (expected 124 from timeout or 0)"
}
with_count="$(count_token)"
[ "$with_count" -ge 1 ] || fail "with --environ: ${TOKEN} not found in output - the leak this test demonstrates did not occur"
printf -- '-- with --environ: exit %s, %s output lines, %s occurrences of %s\n' "$RC" "$(wc -l <"$WORK/out")" "$with_count" "$TOKEN"
grep -F "$TOKEN" "$WORK/out" | sed 's/^/    /'
pass "with --environ the dummy token IS logged (demonstrates the leak)"

# 3b. WITHOUT --environ (what the shipped units run): the token stays out of the log.
run_caddy ""
[ "$RC" -eq 124 ] || [ "$RC" -eq 0 ] || {
	cat "$WORK/out"
	fail "caddy run (no --environ) exited ${RC} (expected 124 from timeout or 0)"
}
without_count="$(count_token)"
[ "$without_count" -eq 0 ] || fail "without --environ: ${TOKEN} found in output ${without_count}x"
[ -s "$WORK/out" ] || fail "without --environ: caddy produced no output - it did not run"
printf -- '-- without --environ: exit %s, %s output lines, %s occurrences of %s\n' "$RC" "$(wc -l <"$WORK/out")" "$without_count" "$TOKEN"
sed 's/^/    /' "$WORK/out"
pass "without --environ the dummy token is NOT logged, caddy still started"

printf '\n All checks passed (%s).\n' "$binary_kind"
