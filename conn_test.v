module vix

import io
import time

// ConnAppState is the user struct of these tests: `vix.new` needs one, and a
// connection test only needs the app to exist.
@[heap]
struct ConnAppState {}

// ConnProbe counts the `on_status` calls a test sees, so a takeover can be proven
// to skip the hook.
struct ConnProbe {
mut:
	hooks int
}

fn (mut p ConnProbe) hit() {
	p.hooks++
}

// TestConn is the buffer-backed `Conn` of these tests: writes are recorded, reads
// come from a queue the test fills, and `close` is observable.
struct TestConn {
mut:
	reads         []u8
	writes        []u8
	closed        bool
	read_timeout  time.Duration
	write_timeout time.Duration
}

fn (mut c TestConn) read(mut buf []u8) !int {
	if c.reads.len == 0 {
		return io.Eof{}
	}
	n := copy(mut buf, c.reads)
	c.reads = c.reads[n..].clone()
	return n
}

fn (mut c TestConn) write(data []u8) !int {
	c.writes << data
	return data.len
}

fn (mut c TestConn) close() ! {
	c.closed = true
}

fn (mut c TestConn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
}

fn (mut c TestConn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
}

// conn_request builds the adapter-side request a handler reads, with a connection
// attached.
fn conn_request(path string, conn &TestConn) &RawRequest {
	return &RawRequest{
		method: 'GET'.bytes()
		path:   path.bytes()
		conn:   conn
	}
}

fn test_conn_sizes() {
	// The takeover mark fits the padding the response already had, and the
	// connection is one interface value per worker. The reusable body buffer added
	// 48 bytes to Response and Ctx; removing the per-request heap scope took 8 bytes
	// back from Ctx; the borrowed `BytesView` payload fits in the `Body` budget. A
	// ranged `File` adds 16 bytes to Body, so Response is 192 B and Ctx 456 B. The
	// request grew by the parsed-form pointer and the per-lane scratch store pointer.
	assert sizeof(Ctx) == 456
	assert sizeof(Response) == 192
	assert sizeof(RawRequest) == 384
	assert sizeof(Takeover) == 4
}

fn test_takeover_hands_over_the_connection_and_skips_on_status() {
	mut conn := &TestConn{}
	probe := &ConnProbe{}
	app := new(&ConnAppState{})
	app.on_status(fn [probe] (mut c Ctx) {
		probe.hit()
	})
	app.routes(fn (mut r Router) ! {
		r.get('/echo', fn (mut c Ctx) ! {
			mut taken := c.takeover()!
			taken.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
			mut buf := []u8{len: 8}
			n := taken.read(mut buf)!
			taken.write(buf[..n])!
		})!
	})!
	conn.reads = 'ping'.bytes()
	mut c := Ctx{}
	app.serve_into(mut c, conn_request('/echo', conn))
	assert c.resp.takeover_mode() == .takeover
	assert probe.hooks == 0, 'on_status must not run for a takeover, ran ${probe.hooks} times'
	assert conn.writes == 'HTTP/1.1 101 Switching Protocols\r\n\r\nping'.bytes()
	assert !conn.closed, 'the core must not close the connection it handed over'
}

fn test_detach_marks_the_connection_without_closing_it() {
	conn := &TestConn{}
	probe := &ConnProbe{}
	app := new(&ConnAppState{})
	app.on_status(fn [probe] (mut c Ctx) {
		probe.hit()
	})
	app.routes(fn (mut r Router) ! {
		r.get('/detach', fn (mut c Ctx) ! {
			mut taken := c.detach()!
			taken.write('hello'.bytes())!
		})!
	})!
	mut c := Ctx{}
	app.serve_into(mut c, conn_request('/detach', conn))
	assert c.resp.takeover_mode() == .detach
	assert probe.hooks == 0, 'on_status must not run for a detach, ran ${probe.hooks} times'
	assert conn.writes == 'hello'.bytes()
	assert !conn.closed, 'detach leaves the connection to the handler'
	// The next request reuses the context, so the mark must not survive it.
	app.serve_into(mut c, conn_request('/missing', conn))
	assert c.resp.takeover_mode() == .none, 'reset() must clear the mark'
}

fn test_a_second_claim_is_an_error() {
	conn := &TestConn{}
	mut c := Ctx{}
	c.req.raw = conn_request('/x', conn)
	mut first := c.takeover()!
	first.write('a'.bytes())!
	assert c.resp.takeover_mode() == .takeover
	if _ := c.detach() {
		assert false, 'detach() after takeover() must fail'
	} else {
		assert err.msg().contains('detach() called after takeover()'), err.msg()
	}
	if _ := c.takeover() {
		assert false, 'a second takeover() must fail'
	} else {
		assert err.msg().contains('takeover() called after takeover()'), err.msg()
	}
	assert c.resp.takeover_mode() == .takeover, 'a refused claim must not change the mark'
	assert !conn.closed, 'a refused claim must not close the connection'
}

fn test_takeover_after_detach_is_an_error() {
	conn := &TestConn{}
	mut c := Ctx{}
	c.req.raw = conn_request('/x', conn)
	mut taken := c.detach()!
	taken.write('x'.bytes())!
	if _ := c.takeover() {
		assert false, 'takeover() after detach() must fail'
	} else {
		assert err.msg().contains('takeover() called after detach()'), err.msg()
	}
	assert c.resp.takeover_mode() == .detach, 'a refused claim must not change the mark'
	assert !conn.closed
}

fn test_conn_reads_without_taking() {
	conn := &TestConn{}
	mut c := Ctx{
		req: Request{
			raw: conn_request('/x', conn)
		}
	}
	if taken := c.conn() {
		assert taken == Conn(conn), 'conn() must return the request connection'
	} else {
		assert false, 'conn() must find the attached connection'
	}
	assert c.resp.takeover_mode() == .none, 'conn() must not take the connection'
}

fn test_a_request_without_a_connection_is_an_error() {
	mut bare := Ctx{}
	bare.req.raw = &RawRequest{}
	if _ := bare.takeover() {
		assert false, 'takeover() must fail on a request with no connection'
	} else {
		assert err.msg().contains('needs a connection'), err.msg()
	}
	if _ := bare.detach() {
		assert false, 'detach() must fail on a request with no connection'
	} else {
		assert err.msg().contains('needs a connection'), err.msg()
	}
	assert bare.resp.takeover_mode() == .none, 'a failed takeover must not mark the response'
	// A context that was never dispatched has no raw request at all.
	mut empty := Ctx{}
	if _ := empty.conn() {
		assert false, 'conn() must return none without a request'
	}
	if _ := empty.takeover() {
		assert false, 'takeover() must fail without a request'
	}
}

fn test_the_in_process_request_has_no_connection() {
	app := new(&ConnAppState{})
	app.routes(fn (mut r Router) ! {
		r.get('/take', fn (mut c Ctx) ! {
			c.takeover()!
		})!
	})!
	resp := app.serve(&RawRequest{
		method: 'GET'.bytes()
		path:   '/take'.bytes()
	})
	assert resp.status == 500, 'a takeover without a connection is a 500, got ${resp.status}'
	assert conn_body_text(resp).contains('needs a connection'), conn_body_text(resp)
}

// conn_body_text returns the text of a text body, or `''` for any other variant.
// A test file is compiled on its own, so the helper of app_test.v is not visible
// here.
fn conn_body_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}
