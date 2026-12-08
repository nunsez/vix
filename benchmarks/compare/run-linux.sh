#!/usr/bin/env bash
# Runs the cross-framework comparison on Linux, inside a podman container.
#
#   benchmarks/compare/run-linux.sh
#
# The container gets V 0.5.3 and Go 1.27.4, builds every server and drives the
# matrix with the bundled loadgen over the container's loopback. The repository
# is mounted read-write, so the run leaves `results.tsv` and `bin/` behind.
# `IMAGE` overrides the image (default `fedora:42`).
set -euo pipefail

cd "$(dirname "$0")"
repo=$(cd ../.. && pwd)

if ! command -v podman >/dev/null 2>&1; then
	echo 'podman is required: https://podman.io' >&2
	exit 1
fi

# On macOS and Windows podman runs in a VM; start its default machine. A native
# Linux host has no machine and `podman machine list` prints nothing.
if podman machine list --format '{{.Name}}' 2>/dev/null | grep -q .; then
	podman machine start >/dev/null 2>&1 || true
fi

# Forward the measurement knobs so `DURATION=10s ./run-linux.sh` works.
env_args=()
for name in DURATION REPS WARMUP RTT_CONNS PIPE_CONNS PIPE_DEPTH SERVERS OUT; do
	if [ -n "${!name:-}" ]; then
		env_args+=(-e "${name}=${!name}")
	fi
done

exec podman run --rm --network host --security-opt label=disable \
	${env_args[@]+"${env_args[@]}"} \
	-v "$repo":/src \
	-v "$PWD/container-setup.sh":/setup.sh:ro \
	"${IMAGE:-fedora:42}" sh /setup.sh
