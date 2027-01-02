// http1 TLS benchmark. It is gated behind VIX_BENCH so `v test .` stays fast and
// deterministic; the numbers are recorded in SPECIFICATION.md.
//
//	env VIX_BENCH=1 v -prod -stats test http1/tls_bench_test.v
module http1

import net
import net.mbedtls
import os
import strconv
import sync.stdatomic
import time
import vix
import vix.socket_server

@[heap]
struct TlsBenchApp {}

const tls_bench_cert = 'src/socket_server/testdata/tls_cert.pem'
const tls_bench_key = 'src/socket_server/testdata/tls_key.pem'

fn tls_bench_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

fn tls_bench_app() !&vix.App {
	app := vix.new(&TlsBenchApp{})
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ping', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
	})!
	return app
}

struct TlsBenchServer {
mut:
	server &Server
	flag   &TlsBenchFlag
	addr   string
}

struct TlsBenchFlag {
mut:
	set u64
}

fn tls_bench_start(app &vix.App, tls bool) !TlsBenchServer {
	opts := socket_server.Options{
		listen: socket_server.listen_for_test(tls_bench_addr()!)
		tls:    socket_server.TlsConfig{
			cert: if tls { tls_bench_cert } else { '' }
			key:  if tls { tls_bench_key } else { '' }
		}
	}
	mut s := new_server(opts.resolved())
	mut flag := &TlsBenchFlag{}
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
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
	return TlsBenchServer{
		server: s
		flag:   flag
		addr:   s.bound_addr()
	}
}

fn (mut b TlsBenchServer) stop() ! {
	b.server.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&b.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
}

struct TlsBenchClient {
mut:
	conn &mbedtls.SSLConn
	buf  []u8
}

fn tls_bench_dial(addr string) !TlsBenchClient {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return error('bad port') })
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   5 * time.second
		write_timeout:  5 * time.second
		alpn_protocols: ['http/1.1']
	})!
	conn.dial(host, port)!
	return TlsBenchClient{
		conn: conn
	}
}

fn (mut c TlsBenchClient) exchange(request string) ! {
	c.conn.write_string(request)!
	for {
		text := c.buf.bytestr()
		idx := text.index('\r\n\r\n') or { -1 }
		if idx >= 0 {
			head := text[..idx + 4]
			mut length := 0
			for line in head.split('\r\n') {
				if line.to_lower().starts_with('content-length:') {
					length = int(strconv.parse_int(line.all_after(':').trim_space(), 10, 32) or { 0 })
				}
			}
			if c.buf.len >= idx + 4 + length {
				c.buf = c.buf[idx + 4 + length..].clone()
				return
			}
		}
		mut buf := []u8{len: 4096}
		n := c.conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed')
		}
		c.buf << buf[..n]
	}
}

fn tls_bench_plain_exchange(mut conn net.TcpConn, mut carry []u8, request string) ! {
	conn.write_string(request)!
	for {
		text := carry.bytestr()
		idx := text.index('\r\n\r\n') or { -1 }
		if idx >= 0 {
			head := text[..idx + 4]
			mut length := 0
			for line in head.split('\r\n') {
				if line.to_lower().starts_with('content-length:') {
					length = int(strconv.parse_int(line.all_after(':').trim_space(), 10, 32) or { 0 })
				}
			}
			if carry.len >= idx + 4 + length {
				carry = carry[idx + 4 + length..].clone()
				return
			}
		}
		mut buf := []u8{len: 4096}
		n := conn.read(mut buf)!
		if n <= 0 {
			return error('connection closed')
		}
		carry << buf[..n]
	}
}

fn test_tls_bench() ! {
	if os.getenv('VIX_BENCH') == '' {
		return
	}
	app := tls_bench_app()!
	mut plain := tls_bench_start(app, false)!
	mut secure := tls_bench_start(app, true)!
	defer {
		plain.stop() or {}
		secure.stop() or {}
	}

	iterations := 2000
	request := 'GET /ping HTTP/1.1\r\nHost: bench\r\n\r\n'

	mut plain_conn := net.dial_tcp(plain.addr)!
	plain_conn.set_read_timeout(5 * time.second)
	plain_conn.set_write_timeout(5 * time.second)
	mut carry := []u8{}
	// Warmup.
	tls_bench_plain_exchange(mut plain_conn, mut carry, request)!
	mut start := time.sys_mono_now()
	for _ in 0 .. iterations {
		tls_bench_plain_exchange(mut plain_conn, mut carry, request)!
	}
	plain_ns := time.sys_mono_now() - start
	plain_conn.close() or {}

	mut tls_conn := tls_bench_dial(secure.addr)!
	tls_conn.exchange(request)!
	start = time.sys_mono_now()
	for _ in 0 .. iterations {
		tls_conn.exchange(request)!
	}
	tls_keep_ns := time.sys_mono_now() - start
	tls_conn.conn.close() or {}

	handshakes := 100
	start = time.sys_mono_now()
	for _ in 0 .. handshakes {
		mut c := tls_bench_dial(secure.addr)!
		c.exchange('GET /ping HTTP/1.1\r\nHost: bench\r\nConnection: close\r\n\r\n')!
		c.conn.close() or {}
	}
	tls_hs_ns := time.sys_mono_now() - start

	eprintln('TLS_BENCH plain_keepalive_ns=${plain_ns / iterations} tls_keepalive_ns=${tls_keep_ns / iterations} tls_handshake_request_ns=${tls_hs_ns / handshakes}')
}
