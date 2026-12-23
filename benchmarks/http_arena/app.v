module main

// HttpArena's HTTP/1.1 and WebSocket profiles, served by `vix.viper`.
//
// The routes are the ones the profiles of http-arena.com drive, with the names
// and the answers the arena's own validation expects:
//
//	GET  /baseline11?a=&b=      a + b, text/plain          baseline, limited-conn
//	POST /baseline11?a=&b=      a + b + body, text/plain   baseline, limited-conn
//	GET  /delay/{ms}            a 200 after `ms`           async
//	GET  /json/{count}?m=       the first `count` items    json-comp
//	POST /json?k=               the body, every array      json
//	                            reversed and rotated by k
//	GET  /fortunes              the fortune table as HTML  fortunes
//	GET  /async-db?min=&max=    items in a price range     async-db
//	GET  /ws                    WebSocket echo             echo-ws, -pipeline, -limited
//
// Every profile is driven by gcannon on Linux; see README.md for which of them
// this app answers and what each needs.
//
//	ADDR=127.0.0.1:8080 v -prod run benchmarks/http_arena
import db.pg
import json2
import os
import strconv
import vix
import vix.hub
import vix.middleware.gzip
import vix.plugin.ws
import vix.viper

const content_type_json = 'application/json'
const default_addr = '0.0.0.0:8080'
const default_dataset = 'data/dataset.json'

// Rating and DatasetItem are the shape of `data/dataset.json`, the 50 items the
// `json-comp` profile asks for. The file is HttpArena's, so the answers can be
// compared with its own validator.
struct Rating {
	score i64
	count i64
}

struct DatasetItem {
	id       i64
	name     string
	category string
	price    i64
	quantity i64
	active   bool
	tags     []string
	rating   Rating
}

// DatasetOut is one item of the `json-comp` answer, with `total` added for the
// request's multiplier.
struct DatasetOut {
	id       i64
	name     string
	category string
	price    i64
	quantity i64
	active   bool
	tags     []string
	rating   Rating
	total    i64
}

struct DatasetResp {
	items []DatasetOut
	count int
}

// State is the application state. `dataset` is written once before the server
// starts and read by every worker without a lock; `sessions` is touched only by
// the hub loop, and `db` is a pool that is thread-safe by itself.
@[heap]
struct State {
mut:
	loop     &hub.Hub = unsafe { nil }
	db       &pg.DB   = unsafe { nil }
	sessions map[u64]&DelaySession
	dataset  []DatasetItem
}

fn env_int(name string, fallback int) int {
	raw := os.getenv_opt(name) or { return fallback }
	return int(strconv.parse_int(raw, 10, 32) or { fallback })
}

// append_i64 writes the decimal form of n into out without an intermediate
// string or allocation. It handles the i64 minimum without negating it.
fn append_i64(mut out []u8, n i64) {
	mut mag := u64(0)
	if n < 0 {
		out << u8(`-`)
		mag = u64(-(n + 1)) + 1
	} else {
		mag = u64(n)
	}
	if mag == 0 {
		out << u8(`0`)
		return
	}
	mut buf := [20]u8{}
	mut i := 20
	for mag > 0 {
		i--
		buf[i] = u8(int(`0`) + int(mag % 10))
		mag /= 10
	}
	for j in i .. 20 {
		out << buf[j]
	}
}

// baseline answers `a + b`, which is the whole of the profile's work. The
// answer is written into the response's reusable buffer and the content type
// is explicit so the serializer does not fall back to octet-stream for Bytes.
fn baseline(mut c vix.Ctx) ! {
	a := i64(c.req.query_i32('a') or { 0 })
	b := i64(c.req.query_i32('b') or { 0 })
	c.resp.body_buf.clear()
	append_i64(mut c.resp.body_buf, a + b)
	c.resp.body = vix.Bytes{}
	c.resp.content_type = 'text/plain; charset=utf-8'
}

// pipeline is the route the manual's `-p 16` command drives. The current profile
// table of the arena no longer runs it, but it is the only profile that measures
// HTTP/1.1 pipelining, so the route stays and `run.sh` can drive it.
fn pipeline(mut c vix.Ctx) ! {
	c.resp.text('ok')
}

// baseline_post adds the body to the query sum. The body arrives decoded whether
// it was sent with `Content-Length` or chunked, so the two templates share this
// handler.
fn baseline_post(mut c vix.Ctx) ! {
	body := c.req.body_str() or { '' }
	n := strconv.parse_int(body.trim_space(), 10, 64) or {
		c.resp.status(400)
		c.resp.text('the body is not an integer')
		return
	}
	a := i64(c.req.query_i32('a') or { 0 })
	b := i64(c.req.query_i32('b') or { 0 })
	c.resp.body_buf.clear()
	append_i64(mut c.resp.body_buf, a + b + n)
	c.resp.body = vix.Bytes{}
	c.resp.content_type = 'text/plain; charset=utf-8'
}

// json_items is the `json-comp` answer: the first `count` items of the dataset
// with `total` computed from the request's multiplier. The body is serialized
// from the current items on every request, never cached.
fn (s &State) json_items(count int, m i64) DatasetResp {
	mut items := []DatasetOut{cap: count}
	for i in 0 .. count {
		it := s.dataset[i]
		items << DatasetOut{
			id:       it.id
			name:     it.name
			category: it.category
			price:    it.price
			quantity: it.quantity
			active:   it.active
			tags:     it.tags
			rating:   it.rating
			total:    it.price * it.quantity * m
		}
	}
	return DatasetResp{
		items: items
		count: count
	}
}

// json_route answers the `json-comp` profile. The body is serialized with the
// framework's `Response.json` on every request; the gzip middleware installed on
// the route compresses it when the client accepts gzip.
fn json_route(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		n := int(c.req.param_i32('count') or { 0 })
		mut m := i64(c.req.query_i32('m') or { 0 })
		if m == 0 {
			m = 1
		}
		count := if n < 0 {
			0
		} else if n > state.dataset.len {
			state.dataset.len
		} else {
			n
		}
		c.resp.json(state.json_items(count, m))
	}
}

// ws_route is the `echo-ws` family: every text frame goes back unchanged, which
// is what gcannon's `--ws` counts. The socket runs on the hub, not on a worker.
fn ws_route(state &State) vix.Handler {
	return ws.new(state.loop, ws.WsHandler{
		on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
			if msg.text {
				w.write_text_bytes(msg.data) or {}
			} else {
				w.write_binary(msg.data) or {}
			}
		}
	})
}

fn load_dataset(path string) ![]DatasetItem {
	raw := os.read_file(path)!
	return json2.decode[[]DatasetItem](raw)!
}

fn build() !&vix.App {
	dataset_path := os.getenv_opt('DATASET') or { default_dataset }
	dataset := load_dataset(dataset_path) or {
		return error('http_arena: cannot read the dataset at ${dataset_path}: ${err}')
	}
	mut state := &State{
		dataset:  dataset
		sessions: map[u64]&DelaySession{}
	}
	mut app := vix.new(state)
	state.loop = app.hub(user_data: voidptr(state))!
	state.connect_db()
	app.routes(fn [state] (mut r vix.Router) ! {
		r.get('/baseline11', baseline)!
		r.post('/baseline11', baseline_post)!
		r.get('/pipeline', pipeline)!
		r.get('/delay/{ms}', delay_route(state))!
		gz := gzip.new()
		r.group('/json', fn [state, gz] (mut g vix.Group) ! {
			g.use(gz)
			g.get('/{count}', json_route(state))!
		})!
		r.post('/json', json_route_post)!
		r.get('/fortunes', fortunes_route(state))!
		r.get('/async-db', async_db_route(state))!
		r.get('/ws', ws_route(state))!
	})!
	return app
}

fn main() {
	mut app := build() or {
		eprintln(err.msg())
		exit(1)
	}
	// `-prealloc` frees a request's arena when the request ends, and `json2`
	// initialises a process-global the first time a type is encoded or decoded. A
	// request that paid for that initialisation would put it in the arena that is
	// freed right after it, so the types the request path uses are warmed up
	// before the first request.
	_ := json2.decode[[]string]('[]') or { [] }
	_ := json2.encode(DbResp{})
	_ := json2.encode(DatasetResp{})
	addr := os.getenv_opt('ADDR') or { default_addr }
	workers := env_int('WORKERS', 0)
	max_conns := env_int('MAX_CONNS', 0)
	read_buffer := env_int('READ_BUFFER', 0)
	app.configure(addr: addr, workers: workers)
	app.run(viper.new(max_conns: max_conns, read_buffer: read_buffer)) or {
		eprintln(err.msg())
		exit(1)
	}
}
