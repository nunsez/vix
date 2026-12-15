#!/usr/bin/env bash
# Correctness checks for the profiles this app answers, in the spirit of
# HttpArena's scripts/validate.sh and without docker.
#
#   ./check.sh                       # builds and starts the app itself
#   ADDR=127.0.0.1:18080 ./check.sh  # checks a server that is already running
#
# The database profiles are skipped when the server answers 503 for them.
set -uo pipefail
cd "$(dirname "$0")"

HOST=${HOST:-127.0.0.1}
PORT=${PORT:-18080}
BASE="http://${HOST}:${PORT}"
BIN=${BIN:-bin/app}
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf '  PASS %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

check() { # label expected actual
	if [ "$2" = "$3" ]; then ok "$1"; else no "$1: expected [$2], got [$3]"; fi
}

started=""
cleanup() {
	if [ -n "$started" ]; then
		kill "$started" 2>/dev/null
		wait "$started" 2>/dev/null
	fi
}
trap cleanup EXIT

if [ -z "${ADDR:-}" ]; then
	if [ ! -x "$BIN" ]; then
		echo "== building $BIN"
		# `db.pg` needs libpq on the compile line; pkg-config finds it when the
		# Homebrew prefix is not on the default path.
		if ! pkg-config --exists libpq 2>/dev/null; then
			for p in "$(brew --prefix 2>/dev/null)/lib/postgresql@18/pkgconfig" \
				"$(brew --prefix 2>/dev/null)/lib/postgresql/pkgconfig" \
				"$(brew --prefix 2>/dev/null)/lib/pkgconfig"; do
				[ -d "$p" ] && export PKG_CONFIG_PATH="$p:${PKG_CONFIG_PATH:-}"
			done
		fi
		mkdir -p bin
		v -prod -o "$BIN" . || {
			echo "build failed"
			exit 1
		}
	fi
	echo "== starting $BIN on ${HOST}:${PORT}"
	# One worker: a correctness run does not measure throughput, and a single
	# worker makes a request's arena reused by the next request on the same
	# thread, which is the shape that exposes a closure queued on the loop that
	# outlives its request.
	ADDR="${HOST}:${PORT}" MAX_CONNS=${MAX_CONNS:-4096} WORKERS=${WORKERS:-1} "$BIN" &
	started=$!
	for _ in $(seq 1 100); do
		if curl -s --max-time 1 -o /dev/null "${BASE}/baseline11?a=1&b=1"; then break; fi
		sleep 0.1
	done
fi

# ── baseline: GET, POST, chunked POST ────────────────────────────────────────
echo "[test] baseline"
check 'GET /baseline11?a=13&b=42' 55 "$(curl -s "${BASE}/baseline11?a=13&b=42")"
check 'POST /baseline11 body=20' 75 \
	"$(curl -s -X POST -H 'Content-Type: text/plain' -d '20' "${BASE}/baseline11?a=13&b=42")"
check 'POST /baseline11 chunked body=20' 75 \
	"$(curl -s -X POST -H 'Content-Type: text/plain' -H 'Transfer-Encoding: chunked' -d '20' \
		"${BASE}/baseline11?a=13&b=42")"
A=$((RANDOM % 900 + 100))
B=$((RANDOM % 900 + 100))
check "GET /baseline11?a=${A}&b=${B} (random)" $((A + B)) "$(curl -s "${BASE}/baseline11?a=${A}&b=${B}")"
BODY=$((RANDOM % 900 + 100))
check "POST /baseline11 body=${BODY} (random)" $((13 + 42 + BODY)) \
	"$(curl -s -X POST -H 'Content-Type: text/plain' -d "${BODY}" "${BASE}/baseline11?a=13&b=42")"
CT=$(curl -s -D- -o /dev/null "${BASE}/baseline11?a=1&b=1" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-type"{print $2}')
case "$CT" in
text/plain*) ok "GET /baseline11 Content-Type ($CT)" ;;
*) no "GET /baseline11 Content-Type: expected text/plain, got [$CT]" ;;
esac

# ── pipeline: two requests in one write, two answers in order ───────────────
echo "[test] pipeline"
PIPE=$(python3 - "$HOST" "$PORT" <<'PY'
import socket, sys
s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5)
s.sendall(b'GET /pipeline HTTP/1.1\r\nHost: x\r\n\r\nGET /pipeline HTTP/1.1\r\nHost: x\r\n\r\n')
buf = b''
while buf.count(b'HTTP/1.1 200') < 2:
    chunk = s.recv(65536)
    if not chunk:
        break
    buf += chunk
print(buf.count(b'HTTP/1.1 200'), buf.count(b'ok'))
PY
)
check 'GET /pipeline x2 pipelined' '2 2' "$PIPE"

# ── json-comp: /json/{count}?m= against data/dataset.json ───────────────────
echo "[test] json-comp"
JSONC=$(python3 - "$BASE" data/dataset.json <<'PY'
import gzip, json, random, sys, urllib.request
base, dataset = sys.argv[1], json.load(open(sys.argv[2]))
bad = []
for _ in range(4):
    count, m = random.randint(1, 50), random.randint(2, 97)
    req = urllib.request.Request(f'{base}/json/{count}?m={m}')
    with urllib.request.urlopen(req, timeout=10) as r:
        doc = json.loads(r.read())
    if doc.get('count') != count or len(doc.get('items', [])) != count:
        bad.append(f'{count}: count mismatch')
        continue
    for got, src in zip(doc['items'], dataset[:count]):
        want = dict(src)
        want['total'] = src['price'] * src['quantity'] * m
        if got != want:
            bad.append(f'{count}/{m}: {got} != {want}')
            break
print('ok' if not bad else '; '.join(bad))
PY
)
check '/json/{count}?m= matches the dataset (4 draws)' ok "$JSONC"

ENC=$(curl -s -D- -o /dev/null -H 'Accept-Encoding: gzip, br' "${BASE}/json/50?m=1" | tr -d '\r' \
	| awk -F': ' 'tolower($1)=="content-encoding"{print $2}')
check 'Accept-Encoding: gzip, br answers gzip' gzip "$ENC"
ENC_NONE=$(curl -s -D- -o /dev/null "${BASE}/json/50?m=1" | tr -d '\r' \
	| awk -F': ' 'tolower($1)=="content-encoding"{print $2}')
check 'no Accept-Encoding answers identity' '' "$ENC_NONE"
GZOK=$(python3 - "$BASE" <<'PY'
import gzip, json, sys, urllib.request
req = urllib.request.Request(f'{sys.argv[1]}/json/50?m=6', headers={'Accept-Encoding': 'gzip'})
raw = urllib.request.urlopen(req, timeout=10).read()
doc = json.loads(gzip.decompress(raw))
print('ok' if doc['count'] == 50 and len(doc['items']) == 50 else 'bad')
PY
)
check 'the gzip body decompresses to the same JSON' ok "$GZOK"

# ── json: POST /json?k= ─────────────────────────────────────────────────────
echo "[test] json"
JSONPOST=$(python3 - "$BASE" <<'PY'
import json, sys, urllib.request

def transform(v, k):
    if isinstance(v, list):
        items = [transform(x, k) for x in reversed(v)]
        n = len(items)
        r = k % n if n else 0
        return items[n - r:] + items[:n - r] if r else items
    if isinstance(v, dict):
        return {key: transform(x, k) for key, x in v.items()}
    return v

def post(body, k):
    req = urllib.request.Request(f'{sys.argv[1]}/json?k={k}', data=body,
                                 headers={'Content-Type': 'application/json'}, method='POST')
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()

cases = [
    {'a': [1, 2, 3, 4], 'b': 'plain'},
    {'nested': [[1, 2], [3, 4], {'deep': [5, 6, 7]}]},
    {'numbers': [1.0, 2.5, -3, 1e10, 9007199254740991, 0.30000000000000004]},
    {'strings': ['say "hi"', 'back\\slash', 'tab\there', 'x\u0041', '🚀']},
    {'empty': [], 'object': {}},
]
bad = []
for doc in cases:
    for k in (0, 1, 3, 7):
        status, raw = post(json.dumps(doc).encode(), k)
        if status != 200:
            bad.append(f'k={k}: status {status}')
            continue
        got = json.loads(raw)
        want = transform(doc, k)
        if got != want or json.dumps(got) != json.dumps(want):
            bad.append(f'k={k}: {got} != {want}')
status, _ = post(b'{"a": [1,}', 1)
if status // 100 != 4:
    bad.append(f'invalid JSON answered {status}, expected 4xx')
print('ok' if not bad else '; '.join(bad))
PY
)
check 'POST /json?k= reverses and rotates every array' ok "$JSONPOST"

# ── async: /delay/{ms} does not hold a worker ──────────────────────────────
echo "[test] async"
DELAY=$(curl -s -o /dev/null -w '%{time_total}' "${BASE}/delay/100")
if awk -v t="$DELAY" 'BEGIN { exit !(t >= 0.1 && t < 1.0) }'; then
	ok "GET /delay/100 waited ${DELAY}s"
else
	no "GET /delay/100: expected 0.1s <= t < 1s, got ${DELAY}s"
fi
DELAY_BODY=$(curl -s "${BASE}/delay/37")
check 'GET /delay/37 body' 37 "$DELAY_BODY"
DELAY_CT=$(curl -s -D- -o /dev/null "${BASE}/delay/37" | tr -d '\r' \
	| awk -F': ' 'tolower($1)=="content-type"{print $2}')
case "$DELAY_CT" in
text/plain*) ok "GET /delay/37 Content-Type ($DELAY_CT)" ;;
*) no "GET /delay/37 Content-Type: expected text/plain, got [$DELAY_CT]" ;;
esac
# 50 waits of 100 ms at once must finish in about 100 ms, not 50 x 100 ms: the
# whole measurement runs in one process, because `time.monotonic()` is not
# comparable across two of them.
ELAPSED=$(python3 - "$BASE" <<'PY2'
import sys, threading, time, urllib.request
base = sys.argv[1]
bad = []
def one():
    body = urllib.request.urlopen(f'{base}/delay/100', timeout=10).read()
    if body != b'100':
        bad.append(body)
start = time.monotonic()
threads = [threading.Thread(target=one) for _ in range(50)]
for t in threads:
    t.start()
for t in threads:
    t.join()
print(round(time.monotonic() - start, 3) if not bad else 'bad body')
PY2
)
if awk -v t="$ELAPSED" 'BEGIN { exit !(t >= 0.1 && t < 1.0) }'; then
	ok "50 concurrent /delay/100 finished in ${ELAPSED}s"
else
	no "50 concurrent /delay/100 took ${ELAPSED}s: the wait is holding the server"
fi
# A connection that stays open and asks again is the shape the fifty above do
# not cover: the handover queues a closure on the loop, and the next request on
# the same worker reuses the arena that closure was built in. The race is not
# deterministic, so three rounds: a red round is a real failure, a green one only
# means the round did not lose.
KEEPALIVE=$(python3 - "$HOST" "$PORT" <<'PY2'
import socket, sys, threading
host, port = sys.argv[1], int(sys.argv[2])
bad = []
def one(i):
    try:
        s = socket.create_connection((host, port), timeout=10)
        for _ in range(10):
            s.sendall(b'GET /delay/10 HTTP/1.1\r\nHost: x\r\n\r\n')
            buf = b''
            while b'\r\n\r\n' not in buf:
                data = s.recv(4096)
                if not data:
                    bad.append(f'connection {i}: closed before the answer')
                    return
                buf += data
        s.close()
    except Exception as e:
        bad.append(f'connection {i}: {e!r}')
for _ in range(3):
    threads = [threading.Thread(target=one, args=(i,)) for i in range(16)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if bad:
        break
print('ok' if not bad else bad[0])
PY2
)
if [ "$KEEPALIVE" = "ok" ]; then
	ok "16 keep-alive connections answered 10 /delay/10 each, three rounds"
else
	no "keep-alive /delay/10: ${KEEPALIVE}"
fi

# ── WebSocket echo ─────────────────────────────────────────────────────────
echo "[test] ws"
WS=$(python3 - "$HOST" "$PORT" <<'PY'
import base64, os, socket, struct, sys
host, port = sys.argv[1], int(sys.argv[2])
s = socket.create_connection((host, port), timeout=10)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f'GET /ws HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\n'
           f'Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
buf = b''
while b'\r\n\r\n' not in buf:
    buf += s.recv(4096)
head, _, rest = buf.partition(b'\r\n\r\n')
if b'101' not in head.split(b'\r\n')[0]:
    print('no upgrade: ' + head.split(b'\r\n')[0].decode())
    raise SystemExit

def send(text):
    data, mask = text.encode(), os.urandom(4)
    frame = bytearray([0x81])
    frame.append(0x80 | len(data) if len(data) < 126 else 0x80 | 126)
    if len(data) >= 126:
        frame += struct.pack('>H', len(data))
    frame += mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    s.sendall(bytes(frame))

def read(pre):
    buf = bytearray(pre)
    while len(buf) < 2:
        buf += s.recv(4096)
    n, off = buf[1] & 0x7f, 2
    if n == 126:
        while len(buf) < 4:
            buf += s.recv(4096)
        n, off = struct.unpack('>H', bytes(buf[2:4]))[0], 4
    while len(buf) < off + n:
        buf += s.recv(4096)
    return bytes(buf[off:off + n]), bytes(buf[off + n:])

bad = []
for payload in ['hello', 'x' * 300, '🚀 unicode']:
    send(payload)
    data, rest = read(rest)
    if data != payload.encode():
        bad.append(f'{len(payload)} bytes came back as {data[:16]!r}')
print('ok' if not bad else '; '.join(bad))
PY
)
check 'GET /ws echoes text frames' ok "$WS"

# ── database profiles ──────────────────────────────────────────────────────
echo "[test] database"
if [ "$(curl -s -o /dev/null -w '%{http_code}' "${BASE}/fortunes")" != 200 ]; then
	echo '  SKIP no database: /fortunes answers 503 and /async-db answers an empty list'
else
	DB=$(python3 - "$BASE" <<'PY'
import json, sys, urllib.request
bad = []
with urllib.request.urlopen(f'{sys.argv[1]}/async-db?min=10&max=50&limit=5', timeout=10) as r:
    doc = json.loads(r.read())
if doc.get('count') != len(doc.get('items', [])):
    bad.append('async-db: count does not match the items')
for it in doc.get('items', []):
    if not (10 <= it['price'] <= 50):
        bad.append(f"async-db: price {it['price']} is out of the range asked for")
    if not isinstance(it.get('tags'), list) or not isinstance(it.get('active'), bool):
        bad.append('async-db: the item schema is wrong')
with urllib.request.urlopen(f'{sys.argv[1]}/fortunes', timeout=10) as r:
    body = r.read().decode()
tr = body.count('<tr')
if not 201 <= tr <= 210:
    bad.append(f'fortunes: {tr} <tr>, expected 201-210')
if not 18432 <= len(body) <= 65536:
    bad.append(f'fortunes: {len(body)} bytes, expected 18432-65536')
if 'Additional fortune added at request time.' not in body:
    bad.append('fortunes: the row added at request time is missing')
if '&lt;script&gt;' not in body or '<script>alert' in body:
    bad.append('fortunes: the XSS row is not escaped')
print('ok' if not bad else '; '.join(bad))
PY
)
	check '/async-db and /fortunes' ok "$DB"
fi

echo
printf 'PASS %d  FAIL %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
