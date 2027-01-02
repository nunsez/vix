module test

import vix

// ConnState is the app struct of this file: the handlers only touch the
// connection, so it carries no data and exists to satisfy `vix.new`.
@[heap]
struct ConnState {}

// conn_fixture returns an application whose routes take their connection over.
fn conn_fixture() !&vix.App {
	app := vix.new(&ConnState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/handshake', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 101 Switching Protocols\r\n\r\n'.bytes())!
			conn.write('hello'.bytes())!
		})!
		r.get('/echo', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			mut buf := []u8{len: 32}
			n := conn.read(mut buf)!
			conn.write(buf[..n])!
		})!
		r.get('/detach', fn (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			conn.write('later'.bytes())!
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			c.takeover()!
		})!
	})!
	return app
}

fn test_a_takeover_writes_through_the_attached_connection() {
	conn := &MemoryConn{}
	mut c := new(conn_fixture()!)
	r := c.attach_conn(conn).get('/handshake')
	assert conn.writes == 'HTTP/1.1 101 Switching Protocols\r\n\r\nhello'.bytes()
	assert !conn.closed, 'the client must not close a connection it handed over'
	taken := r.conn() or { panic('the response must keep the attached connection') }
	assert taken == vix.Conn(conn), 'conn() must return the connection the handler saw'
}

fn test_a_handler_reads_the_bytes_the_test_fed() {
	conn := &MemoryConn{
		reads: 'ping'.bytes()
	}
	mut c := new(conn_fixture()!)
	c.attach_conn(conn).get('/echo')
	assert conn.writes == 'ping'.bytes(), 'the handler must read what the test fed'
}

fn test_a_detach_leaves_the_connection_open() {
	conn := &MemoryConn{}
	mut c := new(conn_fixture()!)
	c.attach_conn(conn).get('/detach')
	assert conn.writes == 'later'.bytes()
	assert !conn.closed, 'the client must not close a detached connection'
}

fn test_a_request_without_a_connection_keeps_the_documented_error() {
	mut c := new(conn_fixture()!)
	r := c.get('/take')
	assert r.status() == 500, 'a takeover without a connection is a 500, got ${r.status()}'
	assert r.text().contains('needs a connection'), r.text()
	if _ := r.conn() {
		assert false, 'a request sent without a connection has none'
	}
}

fn test_the_connection_does_not_survive_the_request() {
	conn := &MemoryConn{}
	mut c := new(conn_fixture()!)
	c.attach_conn(conn).get('/handshake')
	r := c.get('/take')
	assert r.status() == 500, 'the client must drop the connection after the response'
	if _ := r.conn() {
		assert false, 'the next response must not carry the previous connection'
	}
}
