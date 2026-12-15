# HttpArena harness

HttpArena's HTTP/1.1 and WebSocket profiles, served by `vix.viper`, with the load
generator that drives them: gcannon, the same one the arena uses.

The point is a number that can be compared with http-arena.com's board, so the
routes, the raw request templates and the answers are the arena's own, not
approximations of them.

## What is here

| path | what it is |
| --- | --- |
| `app.v` | the application: routes, state, `main` |
| `json_doc.v` | the `json` profile's route: reorder via `vix.jsondoc`, write back |
| `json_bench.v` | that document work alone, without a socket: `--bench-json` |
| `delay.v` | the `async` profile: a 10 ms timer on the hub, off the workers |
| `db.v` | the two database profiles on `db.pg` |
| `raw/` | gcannon's raw request templates, byte for byte from HttpArena |
| `data/dataset.json` | the 50 items `/json/{count}` serves |
| `seed.sql` | the Postgres schema and rows the database profiles read |
| `check.sh` | correctness checks, the shape of `scripts/validate.sh` |
| `run.sh` | builds the app and runs the profiles with gcannon |

## Profiles

| profile | route | here |
| --- | --- | --- |
| `baseline` | `GET`/`POST /baseline11?a=&b=` | runs |
| `limited-conn` | the same, `-r 10` | runs |
| `json-comp` | `GET /json/{count}?m=`, gzip on `Accept-Encoding` | runs |
| `json` | `POST /json?k=`, every array reversed and rotated | runs, needs the corpus |
| `async` | `GET /delay/{ms}` | runs |
| `async-db` | `GET /async-db?min=&max=&limit=` | runs, needs Postgres |
| `fortunes` | `GET /fortunes` | runs, needs Postgres |
| `echo-ws`, `echo-ws-pipeline`, `echo-ws-limited` | `GET /ws`, an echo | runs |
| `pipeline` | `GET /pipeline`, `-p 16` | runs; in the manual's command list, not in the current profile table |
| `latency-1m`, `latency-10k` | `GET /baseline11` | route covered; the profile needs zrk, a fixed-rate generator, not gcannon |
| `uneven-con`, `connections-1m` | `GET /baseline11` | route covered; the profiles need 64 000 and 1 000 000 held connections and a pinned bench host |
| `json-tls`, `static-tls`, `8gbit` | — | no TLS listener here: they need a second listener with its own certificate |
| `baseline-h2*`, `json-h2c`, `*-h3`, `gateway-*`, `unary-grpc*` | — | other protocols and other generators |
| `production-stack`, `static-*` | — | a proxy in front, or static files; viper speaks HTTP/1.1 only |

## Running

```sh
./check.sh                    # correctness, on any platform: starts the app itself
./run.sh                      # every profile, with gcannon
./run.sh baseline echo-ws     # named profiles
FULL=1 ./run.sh               # the arena's own counts: 4096 connections, 64 threads
BIN=app_prealloc ./run.sh     # the -gc none -prealloc build
```

Requirements:

- **V 0.5.3.** `libpq` has to be on the compile line, because `db.pg` is linked
  into the same binary; `run.sh` and `check.sh` add the Homebrew pkg-config path
  when `pkg-config --exists libpq` fails.
- **gcannon**, Linux only: it is built on io_uring, so it does not run on macOS.
  `run.sh` stops with that message and points at `check.sh`.
- **Postgres** for `async-db` and `fortunes`: `run.sh` starts a container from
  `docker.io/library/postgres:18` on port 55432 and seeds it, or uses
  `DATABASE_URL` if it is set. Without a database `/fortunes` answers 503, `/async-db`
  answers an empty list, and every other profile still runs.
- **`HTTPARENA_DIR`** for the `json` profile: the 4096 request bodies come from
  HttpArena's `scripts/json_bodies.py`, which is deterministic and
  fingerprint-checked there, so this repository does not carry a second copy.
  Without it the profile is skipped.

Knobs: `CONNS`, `WS_CONNS`, `ASYNC_CONNS`, `DB_CONNS`, `THREADS`, `DURATION`,
`ADDR`, `MAX_CONNS`, `READ_BUFFER`, `DATABASE_URL`, `PG=0`, `PG_RESET=1`.

## Reading a number from here

- **It is not the board's number.** The board measures on a 64-core Threadripper
  with gcannon pinned to its own 32 cores. A laptop, a container or a VM measures
  a fraction of that, and the ratio between two runs matters more than either
  absolute value.
- **`async` is answered by the application, not by a framework feature.** The
  transport has no way to answer a request later, so `delay.v` detaches the
  connection and speaks the little HTTP/1.1 the profile needs on the hub. What
  the profile measures is still the vix stack — the hub's timer heap and the
  event loop — but the last step is this file's, not the framework's.
- **The handover closure is created outside the request arena.** `delay.v` posts
  the attach to the loop, and the loop runs it after the handler returned: under
  `-prealloc` the request's arena is gone by then, so the closure is built after
  `c.detach()`, which puts the handler on the ordinary heap. A closure built
  before the detach is the arena's, and the loop runs it with another request's
  captures and attaches the wrong descriptor.
- **The `json` profile's answer is checked by HttpArena's strictness suite**
  (`validate-json.py`: the JSONTestSuite cases, 1 MiB bodies, numbers with their
  type). `check.sh` covers the round trip, the number types and a 4xx on a broken
  document, not that whole suite.
- **The `json` profile's cost is measured on its own by `bin/app --bench-json
  <corpus-dir>`**, which runs the corpus through the same parse, reorder and
  encode the route uses and reports the throughput of each phase. That number
  moves when the document code moves and does not depend on the transport, so a
  change to `vix/jsondoc` or the reorder is judged on it; the profile's own
  number is that work plus the transport, which on a laptop is mostly the
  transport.

## Sources

`raw/*.raw`, `data/dataset.json` and the shape of `seed.sql` come from
[HttpArena](https://github.com/http-arena/HttpArena) (MIT). The app, the delay
loop and the JSON document here are this repository's.
