#!/usr/bin/env bash
# Cross-framework load comparison: vix, veb and Go over the same two routes.
#
#   benchmarks/compare/run.sh
#
# Every server answers `/` with no middleware and `/plugs` with five middleware
# layers that each add one response header. `loadgen` (loadgen/main.go) drives the
# load over loopback in two modes:
#
#   rtt   - one request per connection at a time, latency is reported
#   pipe  - a batch of 32 requests is written before the responses are read
#
# The rtt mode is what a normal client does. On a host with an endpoint security
# agent it saturates at a global request rate that has nothing to do with the
# framework (see README.md), so the pipe mode is the one that compares the
# per-request cost. Each row is measured three times and the median is reported.
set -euo pipefail

cd "$(dirname "$0")"

DURATION=${DURATION:-5s}
REPS=${REPS:-3}
WARMUP=${WARMUP:-1s}
PIPE_CONNS=${PIPE_CONNS:-32}
PIPE_DEPTH=${PIPE_DEPTH:-32}
RTT_CONNS=${RTT_CONNS:-64}
OUT=${OUT:-results.tsv}

echo '== building'
v -prod -o bin/vix_gc vix_app.v
v -prod -gc none -prealloc -o bin/vix_prealloc vix_app.v
v -prod -o bin/viper_gc viper_app.v
v -prod -gc none -prealloc -o bin/viper_prealloc viper_app.v
v -prod -o bin/veb_gc veb_app.v
v -prod -gc none -prealloc -o bin/veb_prealloc veb_app.v
v -prod -o bin/vfast_bare vfast_bare.v
go build -o bin/go_fasthttp ./go-fasthttp
go build -o bin/loadgen ./loadgen

# name:port:binary, in the order the table is read.
servers=(
	"vix_gc:18101:bin/vix_gc"
	"vix_prealloc:18102:bin/vix_prealloc"
	"viper_gc:18108:bin/viper_gc"
	"viper_prealloc:18109:bin/viper_prealloc"
	"veb_gc:18103:bin/veb_gc"
	"veb_prealloc:18104:bin/veb_prealloc"
	"go_fasthttp:18106:bin/go_fasthttp"
	"vfast_bare:18107:bin/vfast_bare"
)
# SERVERS limits the run to the named rows, for example
# `SERVERS="vix_gc go_fasthttp" ./run-linux.sh`; an unknown name is an error
# instead of an empty table.
if [ -n "${SERVERS:-}" ]; then
	selected=()
	for spec in "${servers[@]}"; do
		name=${spec%%:*}
		for want in $SERVERS; do
			if [ "$name" = "$want" ]; then
				selected+=("$spec")
			fi
		done
	done
	if [ ${#selected[@]} -eq 0 ]; then
		echo "SERVERS matched no row: $SERVERS" >&2
		exit 1
	fi
	servers=("${selected[@]}")
fi

routes=(/:0 /plugs:5)

: >"$OUT"

# field prints the value of a `key\tvalue` line of the loadgen output.
field() {
	awk -v key="$1" -F'\t' '$1 == key { print $2; exit }' <<<"$2"
}

# median prints the middle value of its sorted arguments.
median() {
	printf '%s\n' "$@" | sort -n | awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] }'
}

# measure runs one configuration REPS times and prints `rps p50 p99` of the
# medians. A missing value fails the run instead of producing a zero row.
measure() {
	local addr=$1 path=$2 conns=$3 depth=$4
	local -a rpss=() p50s=() p99s=()
	local report rps p50 p99
	for _ in $(seq 1 "$REPS"); do
		report=$(./bin/loadgen -addr "$addr" -path "$path" -c "$conns" -depth "$depth" \
			-d "$DURATION" -w "$WARMUP")
		rps=$(field rps "$report")
		p50=$(field p50_us "$report")
		p99=$(field p99_us "$report")
		if [ -z "$rps" ]; then
			echo "could not parse loadgen output for $addr$path:" >&2
			echo "$report" >&2
			exit 1
		fi
		rpss+=("$rps")
		p50s+=("${p50:--1}")
		p99s+=("${p99:--1}")
	done
	printf '%s %s %s\n' "$(median "${rpss[@]}")" "$(median "${p50s[@]}")" "$(median "${p99s[@]}")"
}

for spec in "${servers[@]}"; do
	IFS=: read -r name port bin <<<"$spec"
	echo "== $name on 127.0.0.1:$port"
	ADDR="127.0.0.1:$port" "./$bin" >/tmp/vix-compare-$name.log 2>&1 &
	pid=$!
	# The readiness probe doubles as the first warmup request.
	for _ in $(seq 1 100); do
		if curl -fsS -o /dev/null "http://127.0.0.1:$port/" 2>/dev/null; then
			break
		fi
		sleep 0.1
	done
	if ! kill -0 "$pid" 2>/dev/null; then
		echo "$name exited during startup:" >&2
		cat "/tmp/vix-compare-$name.log" >&2
		exit 1
	fi
	for route in "${routes[@]}"; do
		IFS=: read -r path layers <<<"$route"
		read -r rps p50 p99 <<<"$(measure "127.0.0.1:$port" "$path" "$RTT_CONNS" 1)"
		printf '%s\t%s\t%s\trtt\t%s\t%s\t%s\n' "$name" "$path" "$layers" "$rps" "$p50" "$p99" >>"$OUT"
		echo "   $path ($layers mw) rtt:  ${rps%.*} req/s, p50 ${p50} us, p99 ${p99} us"
		read -r rps p50 p99 <<<"$(measure "127.0.0.1:$port" "$path" "$PIPE_CONNS" "$PIPE_DEPTH")"
		printf '%s\t%s\t%s\tpipe\t%s\t-1\t-1\n' "$name" "$path" "$layers" "$rps" >>"$OUT"
		echo "   $path ($layers mw) pipe: ${rps%.*} req/s"
	done
	kill "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	sleep 1
done

echo "== $OUT"
column -t -s $'\t' "$OUT"
