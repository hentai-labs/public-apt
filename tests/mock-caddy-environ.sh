#!/usr/bin/env bash
#
# SIMULATION of `caddy run` for tests/unit-environ-regression.sh, used only
# when no real caddy binary is available (the test selects it automatically
# and prints a loud notice). This is NOT a caddy build: it reproduces exactly
# the one behaviour under test - `caddy run --environ` logs the process
# environment (as key/value fields of "environ" JSON log lines) before
# starting, and without the flag nothing from the environment is logged.
# Upstream: https://caddyserver.com/docs/command-line#caddy-run
#
# For the real check run the test with CADDY_BIN=<caddy binary>;
# scripts/build-deb.sh does this with the freshly built binary in CI.
set -euo pipefail

environ=0
config="Caddyfile"
prev=""
for arg in "$@"; do
	case "$prev" in
	--config | --adapter) [ "$prev" = "--config" ] && config="$arg" ;;
	esac
	[ "$arg" = "--environ" ] && environ=1
	prev="$arg"
done

stamp() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }

printf '{"level":"info","ts":"%s","logger":"caddy","msg":"using adjacent configuration file","file":"%s"}\n' "$(stamp)" "$config"
if [ "$environ" = 1 ]; then
	# What the real binary does with --environ: dump every environment
	# variable of the process into the log. Nothing is redacted.
	while IFS= read -r kv; do
		printf '{"level":"info","ts":"%s","logger":"caddy","msg":"environ","%s":"%s"}\n' \
			"$(stamp)" "${kv%%=*}" "${kv#*=}"
	done < <(env | LC_ALL=C sort)
fi
printf '{"level":"info","ts":"%s","logger":"caddy","msg":"serving initial configuration"}\n' "$(stamp)"
