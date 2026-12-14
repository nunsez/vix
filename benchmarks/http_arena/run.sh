#!/usr/bin/env bash
# Runs the HttpArena profiles against this app with gcannon, the load generator
# the arena uses. gcannon is Linux-only (io_uring), so this script is meant for a
# Linux host or a container; on macOS only the build and `check.sh` work.
#
#	./run.sh                      # every profile this app answers
#	./run.sh baseline echo-ws     # named profiles, in the order given
#	FULL=1 ./run.sh               # the arena's own connection counts and threads
#
# Knobs: CONNS, WS_CONNS, ASYNC_CONNS, DB_CONNS, THREADS, DURATION, BIN
# (app or app_prealloc), PROFILES, PG (auto|0|1), HTTPARENA_DIR.
set -euo pipefail
cd "$(dirname "$0")"

CONNS=${CONNS:-256}
WS_CONNS=${WS_CONNS:-256}
ASYNC_CONNS=${ASYNC_CONNS:-4096}
DB_CONNS=${DB_CONNS:-256}
THREADS=${THREADS:-4}
DURATION=${DURATION:-5s}
BIN=${BIN:-app}
PG=${PG:-auto}
ADDR=${ADDR:-127.0.0.1:8080}
URL="http://${ADDR}"
PG_PORT=${PG_PORT:-55432}
PG_CONTAINER=${PG_CONTAINER:-http-arena-pg}
PG_IMAGE=${PG_IMAGE:-docker.io/library/postgres:18}

# FULL is the arena's own shape: 4096 connections and 64 threads on a 32-core
# bench host. A laptop runs the smaller defaults.
if [ "${FULL:-0}" = 1 ]; then
	CONNS=4096
	WS_CONNS=4096
	ASYNC_CONNS=32000
	DB_CONNS=1024
	THREADS=64
fi

PROFILES=${PROFILES:-${*:-baseline limited-conn pipeline json-comp json async async-db fortunes echo-ws echo-ws-pipeline echo-ws-limited}}

pkg_config_path() {
	if pkg-config --exists libpq 2>/dev/null; then
		return
	fi
	local prefix
	prefix=$(brew --prefix 2>/dev/null || true)
	for p in "$prefix/lib/postgresql@18/pkgconfig" "$prefix/lib/postgresql/pkgconfig" "$prefix/lib/pkgconfig"; do
		if [ -d "$p" ]; then
			export PKG_CONFIG_PATH="$p:${PKG_CONFIG_PATH:-}"
			return
		fi
	done
}

build() {
	pkg_config_path
	mkdir -p bin
	echo "== building bin/${BIN}"
	if [ "$BIN" = app_prealloc ]; then
		v -prod -gc none -prealloc -o "bin/${BIN}" .
	else
		v -prod -o "bin/${BIN}" .
	fi
}

# The json profile needs the 4096-body corpus, which HttpArena's own generator
# writes; it is deterministic and fingerprint-checked there, so there is no point
# in a second copy of it here.
corpus() {
	if [ -z "${HTTPARENA_DIR:-}" ] || [ ! -f "$HTTPARENA_DIR/scripts/json_bodies.py" ]; then
		return 1
	fi
	python3 "$HTTPARENA_DIR/scripts/json_bodies.py" --ensure corpus/json >&2
}

postgres_up() {
	if [ -n "${DATABASE_URL:-}" ]; then
		return 0
	fi
	if [ "$PG" = 0 ]; then
		return 1
	fi
	if [ "$PG" = auto ] && { ! command -v podman >/dev/null || ! command -v psql >/dev/null; }; then
		echo "== no podman or psql: the database profiles need DATABASE_URL" >&2
		return 1
	fi
	if podman container exists "$PG_CONTAINER" 2>/dev/null; then
		podman start "$PG_CONTAINER" >/dev/null
	else
		echo "== starting $PG_CONTAINER from $PG_IMAGE on port ${PG_PORT}"
		podman run -d --name "$PG_CONTAINER" \
			-e POSTGRES_USER=bench -e POSTGRES_PASSWORD=bench -e POSTGRES_DB=benchmark \
			-p "${PG_PORT}:5432" "$PG_IMAGE" >/dev/null
	fi
	for _ in $(seq 1 60); do
		podman exec "$PG_CONTAINER" pg_isready -U bench >/dev/null 2>&1 && break
		sleep 1
	done
	if [ "${PG_RESET:-0}" = 1 ] || [ "$(PGPASSWORD=bench psql -h 127.0.0.1 -p "$PG_PORT" -U bench -d benchmark -tAc \
		"select count(*) from items" 2>/dev/null || echo 0)" = 0 ]; then
		echo "== seeding 100 000 items and 200 fortunes"
		PGPASSWORD=bench psql -q -h 127.0.0.1 -p "$PG_PORT" -U bench -d benchmark \
			-v ON_ERROR_STOP=1 -f seed.sql >/dev/null
	fi
	export DATABASE_URL="postgres://bench:bench@127.0.0.1:${PG_PORT}/benchmark"
}

# run_one <profile> <gcannon args...>
run_one() {
	local name=$1
	shift
	echo
	echo "=== ${name}: gcannon $*"
	gcannon "$@" || echo "--- ${name}: gcannon exited $?"
}

app_pid=""
cleanup() {
	if [ -n "$app_pid" ]; then
		kill "$app_pid" 2>/dev/null || true
		wait "$app_pid" 2>/dev/null || true
	fi
}
trap cleanup EXIT

if ! command -v gcannon >/dev/null; then
	echo "gcannon is not on PATH." >&2
	echo "It needs Linux with io_uring: build it there (https://gcannon.org/manual.html#install)" >&2
	echo "or run this script inside the Linux container. On macOS use ./check.sh instead." >&2
	exit 1
fi

build
postgres_up || true
corpus || echo "== no HTTPARENA_DIR: the json profile is skipped" >&2

max_conns=$((CONNS > WS_CONNS ? CONNS : WS_CONNS))
max_conns=$((max_conns > ASYNC_CONNS ? max_conns : ASYNC_CONNS))
max_conns=$((max_conns > DB_CONNS ? max_conns : DB_CONNS))
max_conns=$((max_conns + 1024))

echo "== starting bin/${BIN} on ${ADDR} (max_conns ${max_conns})"
ADDR="$ADDR" MAX_CONNS="$max_conns" READ_BUFFER=${READ_BUFFER:-0} "bin/${BIN}" &
app_pid=$!
for _ in $(seq 1 100); do
	if curl -s --max-time 1 -o /dev/null "${URL}/baseline11?a=1&b=1"; then break; fi
	sleep 0.1
done

RAW_GET="raw/get.raw,raw/post_cl.raw,raw/post_chunked.raw"
RAW_JSON="raw/json-gzip-25.raw,raw/json-gzip-40.raw,raw/json-gzip-50.raw"
RAW_DB="raw/async-db-5.raw,raw/async-db-10.raw,raw/async-db-20.raw,raw/async-db-35.raw,raw/async-db-50.raw"

for profile in $PROFILES; do
	case "$profile" in
		baseline)
			run_one baseline "$URL" --raw "$RAW_GET" -c "$CONNS" -t "$THREADS" -d "$DURATION" -p 1
			;;
		limited-conn)
			run_one limited-conn "$URL" --raw "$RAW_GET" -c "$CONNS" -t "$THREADS" -d "$DURATION" -p 1 -r 10
			;;
		pipeline)
			# From the manual's command list; the current profile table no longer
			# runs it, and it is the only command that measures pipelining.
			run_one pipeline "$URL/pipeline" -c "$CONNS" -t "$THREADS" -d "$DURATION" -p 16
			;;
		json-comp)
			run_one json-comp "$URL" --raw "$RAW_JSON" -c "$CONNS" -t "$THREADS" -d "$DURATION" -p 1 -r 25
			;;
		json)
			if [ ! -d corpus/json ]; then
				echo "--- json: skipped, no corpus"
				continue
			fi
			run_one json "$URL" --raw-dir corpus/json --seed 2026 -c "$CONNS" -t "$THREADS" -d "$DURATION" -p 1 -r 25
			;;
		async)
			run_one async "$URL" --raw raw/async-delay.raw -c "$ASYNC_CONNS" -t "$THREADS" -d 10s -p 1
			;;
		async-db)
			run_one async-db "$URL" --raw "$RAW_DB" -c "$DB_CONNS" -t "$THREADS" -d 10s -p 1 -r 25
			;;
		fortunes)
			run_one fortunes "$URL/fortunes" -c "$DB_CONNS" -t "$THREADS" -d "$DURATION" -p 1
			;;
		echo-ws)
			run_one echo-ws "$URL/ws" --ws -c "$WS_CONNS" -t "$THREADS" -d "$DURATION" -p 1
			;;
		echo-ws-pipeline)
			run_one echo-ws-pipeline "$URL/ws" --ws -c "$WS_CONNS" -t "$THREADS" -d "$DURATION" -p 16
			;;
		echo-ws-limited)
			run_one echo-ws-limited "$URL/ws" --ws -c "$WS_CONNS" -t "$THREADS" -d "$DURATION" -p 1 -r 10
			;;
		*)
			echo "unknown profile: ${profile}" >&2
			exit 1
			;;
	esac
done
