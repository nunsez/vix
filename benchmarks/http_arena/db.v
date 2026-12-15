module main

// The two database profiles.
//
// `async-db` asks for a price range over a 100 000-row table with no index on
// `price`, so every request is a sequential scan the answer has to wait for:
//
//	GET /async-db?min=10&max=50&limit=5
//
// `fortunes` reads a 200-row table, appends one row in memory, sorts the whole set
// and renders it as an HTML table with every message escaped:
//
//	GET /fortunes
//
// Both use `db.pg`'s pool, which is thread-safe, so the workers share one `&pg.DB`
// and the pool is sized by `DATABASE_MAX_CONN`. A run without a database still
// serves every other profile: the two routes answer 503 instead.
import db.pg
import json2
import os
import strconv
import strings
import vix

// injected_fortune is the row fortunes appends at request time, which is how the
// profile tells a rendered page from a cached one.
const injected_fortune = 'Additional fortune added at request time.'

struct DbItem {
	id       i64
	name     string
	category string
	price    i64
	quantity i64
	active   bool
	tags     []string
	rating   Rating
}

struct DbResp {
	items []DbItem
	count int
}

struct Fortune {
	id      i64
	message string
}

// connect_db opens the pool once, before the server starts. A database that is
// not there is reported and not fatal: the profiles that need it answer 503, and
// the rest of the app is still benchmarkable.
fn (mut s State) connect_db() {
	url := os.getenv_opt('DATABASE_URL') or { '' }
	if url == '' {
		eprintln('http_arena: DATABASE_URL is not set; /async-db and /fortunes are disabled')
		return
	}
	requested := int(strconv.parse_int(os.getenv_opt('DATABASE_MAX_CONN') or { '16' }, 10, 32) or {
		16
	})
	size := if requested < 1 {
		16
	} else if requested > 256 {
		256
	} else {
		requested
	}
	// `max_idle_conns` equals `max_open_conns` on purpose: the pool's default of two
	// idle connections closes and re-handshakes every other release, which is a
	// connect per request under this load.
	s.db = pg.connect(parse_db_url(url), pg.PoolConfig{
		max_open_conns: size
		max_idle_conns: size
	}) or {
		eprintln('http_arena: no database at ${url}: ${err.msg()}; /async-db and /fortunes answer 503')
		return
	}
}

fn async_db_route(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		if isnil(state.db) {
			c.resp.text('{"items":[],"count":0}')
			c.resp.set_header(.content_type, content_type_json)!
			return
		}
		min_s := c.req.query('min')
		max_s := c.req.query('max')
		limit_s := c.req.query('limit')
		min := if min_s == '' { i64(10) } else { qint(min_s) }
		max := if max_s == '' { i64(50) } else { qint(max_s) }
		mut limit := if limit_s == '' { i64(50) } else { qint(limit_s) }
		if limit < 1 {
			limit = 1
		}
		if limit > 50 {
			limit = 50
		}
		mut db := state.db
		rows := db.exec_param_many('SELECT id, name, category, price, quantity, active, tags, rating_score, rating_count FROM items WHERE price BETWEEN \$1 AND \$2 LIMIT \$3',
			[min.str(), max.str(), limit.str()]) or {
			c.resp.text('{"items":[],"count":0}')
			c.resp.set_header(.content_type, content_type_json)!
			return
		}
		mut items := []DbItem{cap: rows.len}
		for row in rows {
			items << row_to_item(row)
		}
		c.resp.text(json2.encode(DbResp{
			items: items
			count: items.len
		}))
		c.resp.set_header(.content_type, content_type_json)!
	}
}

fn fortunes_route(state &State) vix.Handler {
	return fn [state] (mut c vix.Ctx) ! {
		if isnil(state.db) {
			c.resp.status(503)
			c.resp.text('no database')
			return
		}
		mut db := state.db
		rows := db.exec_param_many('SELECT id, message FROM fortune', []) or {
			c.resp.status(500)
			c.resp.text('the query failed')
			return
		}
		mut fortunes := []Fortune{cap: rows.len + 1}
		for row in rows {
			fortunes << Fortune{
				id:      nn(row.vals[0]).i64()
				message: nn(row.vals[1])
			}
		}
		fortunes << Fortune{
			id:      0
			message: injected_fortune
		}
		fortunes.sort_with_compare(fn (a &Fortune, b &Fortune) int {
			return compare_strings(a.message, b.message)
		})
		c.resp.html(render_fortunes(fortunes))
	}
}

fn render_fortunes(fortunes []Fortune) string {
	mut sb := strings.new_builder(fortunes.len * 120)
	sb.write_string('<!doctype html><html><head><meta charset="utf-8"><title>Fortunes</title></head><body><table><tr><th>id</th><th>message</th></tr>')
	for f in fortunes {
		sb.write_string('<tr><td>')
		sb.write_decimal(f.id)
		sb.write_string('</td><td>')
		sb.write_string(escape_html(f.message))
		sb.write_string('</td></tr>')
	}
	sb.write_string('</table></body></html>')
	return sb.str()
}

fn row_to_item(row pg.Row) DbItem {
	return DbItem{
		id:       nn(row.vals[0]).i64()
		name:     nn(row.vals[1])
		category: nn(row.vals[2])
		price:    nn(row.vals[3]).i64()
		quantity: nn(row.vals[4]).i64()
		active:   nn(row.vals[5]) == 't'
		tags:     json2.decode[[]string](nn3(row.vals[6], '[]')) or { [] }
		rating:   Rating{
			score: nn(row.vals[7]).i64()
			count: nn(row.vals[8]).i64()
		}
	}
}

// nn reads a column that the driver may hand over as NULL, which is `''` here
// because none of the columns these queries read is nullable.
@[inline]
fn nn(v ?string) string {
	return v or { '' }
}

@[inline]
fn nn3(v ?string, fallback string) string {
	return v or { fallback }
}

// escape_html encodes the five characters that end a text node or an attribute.
// It is what the fortunes profile checks with its XSS row.
fn escape_html(s string) string {
	mut needed := false
	for i in 0 .. s.len {
		b := s[i]
		if b == `&` || b == `<` || b == `>` || b == `"` || b == `'` {
			needed = true
			break
		}
	}
	if !needed {
		return s
	}
	mut sb := strings.new_builder(s.len + 16)
	for i in 0 .. s.len {
		b := s[i]
		match b {
			`&` { sb.write_string('&amp;') }
			`<` { sb.write_string('&lt;') }
			`>` { sb.write_string('&gt;') }
			`"` { sb.write_string('&quot;') }
			`'` { sb.write_string('&apos;') }
			else { sb.write_u8(b) }
		}
	}
	return sb.str()
}

// parse_db_url turns `postgres://user:pass@host:port/db` into a config. It is the
// one form the profiles' `DATABASE_URL` uses.
fn parse_db_url(u string) pg.Config {
	mut s := u
	if s.contains('://') {
		s = s.all_after('://')
	}
	creds := s.all_before('@')
	rest := s.all_after('@')
	host_port := rest.all_before('/')
	mut port := 5432
	if host_port.contains(':') {
		port = strconv.parse_int(host_port.all_after(':'), 10, 32) or { 5432 }
	}
	return pg.Config{
		host:     host_port.all_before(':')
		port:     port
		user:     creds.all_before(':')
		password: creds.all_after(':')
		dbname:   rest.all_after('/')
	}
}
