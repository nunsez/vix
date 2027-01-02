module http1

import net.unix
import os
import sync.stdatomic
import time
import vix
import vix.socket_server

@[heap]
struct UnixState {}

struct UnixFlag {
mut:
	set u64
}

fn unix_path() string {
	return '/tmp/vix_http1_${os.getpid()}.sock'
}

fn unix_app() !&vix.App {
	app := vix.new(&UnixState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello unix')
		})!
		r.get('/peer', fn (mut c vix.Ctx) ! {
			ip := c.req.client_ip() or { 'none' }
			c.resp.text(ip)
		})!
	})!
	return app
}

fn unix_read_until(mut conn unix.StreamConn, needle string) !string {
	mut data := []u8{}
	mut chunk := []u8{len: 4096}
	for {
		text := data.bytestr()
		if text.contains(needle) {
			return text
		}
		n := conn.read(mut chunk)!
		if n <= 0 {
			return error('the Unix connection closed before "${needle}" arrived; got ${text}')
		}
		data << chunk[..n]
	}
}

fn test_http1_keepalive_and_empty_peer_over_unix() ! {
	path := unix_path()
	os.rm(path) or {}
	app := unix_app()!
	mut s := new_server(socket_server.Options{
		listen: [socket_server.unix(path)]
	}.resolved())
	mut flag := &UnixFlag{}
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           vix.Limits{}.resolved()
	}
	spawn fn [s, app, app_opts, flag] () {
		s.run(app, app_opts) or {}
		stdatomic.store_u64(&flag.set, 1)
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	assert s.bound_addr() == path, 'expected ${path}, got ${s.bound_addr()}'
	mut conn := unix.connect_stream(path)!
	defer {
		conn.close() or {}
	}
	conn.write('GET /hello HTTP/1.1\r\nHost: x\r\n\r\nGET /peer HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'.bytes())!
	text := unix_read_until(mut conn, 'none')!
	assert text.count('HTTP/1.1 200 OK') == 2, text
	assert text.ends_with('none'), text
	s.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if flag.set != 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert !os.exists(path), 'shutdown did not remove the Unix socket path'
}
