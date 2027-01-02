module http1

import io
import net
import net.mbedtls
import os
import strconv
import sync.stdatomic
import time
import hub
import vix
import vix.socket_server
import vix.plugin.sse
import vix.plugin.ws
import vix.rt

struct TlsState {}

@[heap]
struct TlsHubState {
mut:
	loop   &hub.Pool   = unsafe { nil }
	stream &sse.Stream = unsafe { nil }
}

const tls_cert_path = 'src/socket_server/testdata/tls_cert.pem'
const tls_key_path = 'src/socket_server/testdata/tls_key.pem'
const tls_ec_cert_path = 'src/socket_server/testdata/tls_ec_cert.pem'
const tls_ec_key_path = 'src/socket_server/testdata/tls_ec_key.pem'
const tls_test_file_path = '/tmp/vix_socket_server_tls_test_file.txt'

fn tls_app() !&vix.App {
	app := vix.new(&TlsState{})
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello tls')
		})!
		r.post('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.post('/view', fn (mut c vix.Ctx) ! {
			body := c.req.body_bytes()!
			c.resp.bytes_view(body)
		})!
		r.get('/big', fn (mut c vix.Ctx) ! {
			c.resp.text('x'.repeat(100 * 1024))
		})!
		r.get('/stream', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.Stream{
				produce: fn (mut w io.Writer) ! {
					w.write('one'.bytes())!
					w.write('two'.bytes())!
					w.write('three'.bytes())!
				}
			}
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nraw!'.bytes())!
		})!
		r.get('/takebig', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			body := 'z'.repeat(100 * 1024)
			conn.write('HTTP/1.1 200 OK\r\nContent-Length: ${body.len}\r\n\r\n'.bytes())!
			conn.write(body.bytes())!
		})!
		r.get('/file', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: tls_test_file_path
			}
		})!
		r.get('/file-range', fn (mut c vix.Ctx) ! {
			c.resp.file_range(tls_test_file_path, vix.FileRange{
				offset: 5
				length: 4
			})
		})!
	})!
	return app
}

fn tls_app_with_detach(app &vix.App) ! {
	app.routes(fn [app] (mut r vix.Router) ! {
		r.get('/rt', fn [app] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			rt.serve(app, conn, fn (mut conn vix.Conn) ! {
				conn.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nrt'.bytes())!
			}) or {
				conn.close() or {}
				return err
			}
		})!
	})!
}

struct TlsFlag {
mut:
	set u64
}

struct TlsTestServer {
mut:
	server &Server
	flag   &TlsFlag
	addr   string
}

fn tls_free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	listener.close() or {}
	return '127.0.0.1:${port}'
}

fn tls_limits() vix.Limits {
	return vix.Limits{
		max_body_size:    1 << 20
		max_header_count: 100
		max_header_size:  65534
	}
}

fn start_tls_server(app &vix.App, opts socket_server.Options) !TlsTestServer {
	mut server_opts := opts
	if server_opts.listen.len == 0 {
		server_opts.listen = socket_server.listen_for_test(tls_free_addr()!)
	}
	mut s := new_server(server_opts.resolved())
	mut flag := &TlsFlag{}
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           tls_limits()
	}
	spawn fn [s, app, app_opts, flag] () {
		s.run(app, app_opts) or { eprintln('tls test server: ${err.msg()}') }
		stdatomic.store_u64(&flag.set, 1)
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	bound := s.bound_addr()
	if bound == '' {
		return error('the TLS server did not bind')
	}
	return TlsTestServer{
		server: s
		flag:   flag
		addr:   bound
	}
}

fn (t TlsTestServer) stop() ! {
	t.server.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&t.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
	return error('the TLS accept loop did not return')
}

struct TlsClient {
mut:
	conn &mbedtls.SSLConn
	buf  []u8
}

fn tls_dial(addr string, alpn []string) !TlsClient {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { return error('bad port') })
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   2 * time.second
		write_timeout:  2 * time.second
		alpn_protocols: alpn
	})!
	conn.dial(host, port)!
	return TlsClient{
		conn: conn
	}
}

fn (mut c TlsClient) close() {
	c.conn.close() or {}
}

fn (mut c TlsClient) send(text string) ! {
	c.conn.write_string(text)!
}

fn (mut c TlsClient) fill() ! {
	mut buf := []u8{len: 8192}
	n := c.conn.read(mut buf)!
	if n <= 0 {
		return error('connection closed')
	}
	c.buf << buf[..n]
}

fn (mut c TlsClient) read_response() !string {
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
				out := c.buf[..idx + 4 + length].bytestr()
				c.buf = c.buf[idx + 4 + length..].clone()
				return out
			}
		}
		c.fill()!
	}
}

fn (mut c TlsClient) read_until_close() string {
	for {
		mut buf := []u8{len: 8192}
		n := c.conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		c.buf << buf[..n]
	}
	out := c.buf.bytestr()
	c.buf.clear()
	return out
}

fn (mut c TlsClient) read_n(n int) !string {
	for c.buf.len < n {
		c.fill()!
	}
	out := c.buf[..n].bytestr()
	c.buf = c.buf[n..].clone()
	return out
}

fn (mut c TlsClient) read_head() !string {
	for {
		text := c.buf.bytestr()
		idx := text.index('\r\n\r\n') or { -1 }
		if idx >= 0 {
			head := c.buf[..idx + 4].bytestr()
			c.buf = c.buf[idx + 4..].clone()
			return head
		}
		c.fill()!
	}
}

fn tls_masked_text(text string) []u8 {
	mask := [u8(0x37), 0xfa, 0x21, 0x3d]
	bytes := text.bytes()
	mut frame := []u8{cap: bytes.len + 6}
	frame << u8(0x81)
	frame << u8(0x80 | u8(bytes.len))
	frame << mask
	for i, b in bytes {
		frame << b ^ mask[i % 4]
	}
	return frame
}

fn test_tls_config_validation_errors() ! {
	app := vix.new(&TlsState{})
	opts := vix.Options{
		shutdown_timeout: 100 * time.millisecond
		workers:          1
		limits:           tls_limits()
	}
	mut no_key := new_server(socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
		}
	}.resolved())
	no_key.prepare(app, opts) or {
		assert err.msg().contains('TlsConfig.key'), err.msg()
	}
	mut no_cert := new_server(socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			alpn: ['h2']
		}
	}.resolved())
	no_cert.prepare(app, opts) or {
		assert err.msg().contains('TlsConfig.alpn requires'), err.msg()
	}
	mut mismatch := new_server(socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_ec_key_path
		}
	}.resolved())
	mismatch.prepare(app, opts) or {
		assert err.msg().contains('not the key'), err.msg()
	}
	mut missing := new_server(socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: 'src/socket_server/testdata/missing.pem'
			key:  tls_key_path
		}
	}.resolved())
	missing.prepare(app, opts) or {
		assert err.msg().contains('missing.pem'), err.msg()
	}
	mut no_addr := new_server(socket_server.Options{}.resolved())
	no_addr.prepare(app, vix.Options{
		shutdown_timeout: 100 * time.millisecond
		workers:          1
		limits:           tls_limits()
	}) or {
		assert err.msg().contains('Options.listen'), err.msg()
	}
}

fn test_tls_get_keepalive_alpn_and_bodies() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	})!
	defer {
		srv.stop() or {}
	}
	mut c := tls_dial(srv.addr, ['http/1.1'])!
	assert c.conn.negotiated_alpn() == 'http/1.1'
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
	first := c.read_response()!
	assert first.contains('200 OK'), first
	assert first.ends_with('hello tls'), first
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	second := c.read_response()!
	assert second.ends_with('hello tls'), second
	c.close()

	mut no_alpn := tls_dial(srv.addr, [])!
	assert no_alpn.conn.negotiated_alpn() == ''
	no_alpn.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	resp := no_alpn.read_response()!
	assert resp.ends_with('hello tls'), resp
	no_alpn.close()

	mut post := tls_dial(srv.addr, ['http/1.1'])!
	defer {
		post.close()
	}
	post.send('POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n\r\nabc123')!
	assert post.read_response()!.ends_with('abc123')
	post.send('POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n')!
	assert post.read_response()!.ends_with('hello world')
	big := 'a'.repeat(100 * 1024)
	post.send('POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: ${big.len}\r\n\r\n${big}')!
	large := post.read_response()!
	assert large.ends_with(big)
	post.send('GET /big HTTP/1.1\r\nHost: x\r\n\r\n')!
	big_resp := post.read_response()!
	assert big_resp.contains('Content-Length: 102400')
	assert big_resp.ends_with('x'.repeat(100 * 1024))
	view_small := 'borrowed over tls '.repeat(80)
	post.send('POST /view HTTP/1.1\r\nHost: x\r\nContent-Length: ${view_small.len}\r\n\r\n${view_small}')!
	view_small_resp := post.read_response()!
	assert view_small_resp.contains('Content-Length: ${view_small.len}'), view_small_resp[..120]
	assert view_small_resp.ends_with(view_small)
	view_large := 'v'.repeat(100 * 1024)
	post.send('POST /view HTTP/1.1\r\nHost: x\r\nContent-Length: ${view_large.len}\r\n\r\n${view_large}')!
	view_large_resp := post.read_response()!
	assert view_large_resp.contains('Content-Length: 102400')
	assert view_large_resp.ends_with(view_large)
	post.send('POST /view HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\none2')!
	view_one := post.read_response()!
	post.send('POST /view HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\ntwo3')!
	view_two := post.read_response()!
	assert view_one.ends_with('one2')
	assert view_two.ends_with('two3')
	post.send('POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n')!
	empty_cl := post.read_response()!
	assert empty_cl.contains('Content-Length: 0'), empty_cl
	post.send('POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n')!
	empty_chunk := post.read_response()!
	assert empty_chunk.contains('Content-Length: 0'), empty_chunk
	post.send('GET /hello HTTP/1.1\r\nHost: x\r\n\r\nGET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
	pipelined_one := post.read_response()!
	pipelined_two := post.read_response()!
	assert pipelined_one.ends_with('hello tls'), pipelined_one
	assert pipelined_two.ends_with('hello tls'), pipelined_two
}

fn test_tls_stream_takeover_file_and_detach_rt() ! {
	app := tls_app()!
	tls_app_with_detach(app)!
	os.write_file(tls_test_file_path, 'file over tls')!
	mut srv := start_tls_server(app, socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	})!
	defer {
		srv.stop() or {}
	}

	mut stream := tls_dial(srv.addr, ['http/1.1'])!
	stream.send('GET /stream HTTP/1.1\r\nHost: x\r\n\r\n')!
	streamed := stream.read_until_close()
	assert streamed.contains('Transfer-Encoding: chunked'), streamed
	assert streamed.contains('3\r\none\r\n'), streamed
	assert streamed.ends_with('0\r\n\r\n'), streamed
	stream.close()

	mut take := tls_dial(srv.addr, ['http/1.1'])!
	take.send('GET /take HTTP/1.1\r\nHost: x\r\n\r\n')!
	taken := take.read_until_close()
	assert taken == 'HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nraw!', taken
	take.close()

	mut take_big := tls_dial(srv.addr, ['http/1.1'])!
	take_big.send('GET /takebig HTTP/1.1\r\nHost: x\r\n\r\n')!
	taken_big := take_big.read_until_close()
	assert taken_big.contains('Content-Length: 102400'), taken_big[..100]
	assert taken_big.ends_with('z'.repeat(100 * 1024))
	take_big.close()

	mut file := tls_dial(srv.addr, ['http/1.1'])!
	file.send('GET /file HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	filed := file.read_until_close()
	assert filed.contains('200 OK'), filed
	assert filed.ends_with('file over tls'), filed
	file.close()

	mut ranged := tls_dial(srv.addr, ['http/1.1'])!
	ranged.send('GET /file-range HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	ranged_whole := ranged.read_until_close()
	assert ranged_whole.contains('200 OK'), ranged_whole
	assert ranged_whole.ends_with('\r\n\r\nover'), ranged_whole
	ranged.close()

	mut ranged_part := tls_dial(srv.addr, ['http/1.1'])!
	ranged_part.send('GET /file-range HTTP/1.1\r\nHost: x\r\nRange: bytes=1-2\r\nConnection: close\r\n\r\n')!
	ranged_slice := ranged_part.read_until_close()
	assert ranged_slice.contains('206 Partial Content'), ranged_slice
	assert ranged_slice.contains('Content-Range: bytes 1-2/4'), ranged_slice
	assert ranged_slice.ends_with('\r\n\r\nve'), ranged_slice
	ranged_part.close()

	mut detached := tls_dial(srv.addr, ['http/1.1'])!
	detached.send('GET /rt HTTP/1.1\r\nHost: x\r\n\r\n')!
	rt_resp := detached.read_until_close()
	assert rt_resp.ends_with('rt'), rt_resp
	detached.close()
}

fn test_tls_ec_certificate_serves_a_request() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_ec_cert_path
			key:  tls_ec_key_path
		}
	})!
	defer {
		srv.stop() or {}
	}
	mut c := tls_dial(srv.addr, ['http/1.1'])!
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	assert c.read_response()!.ends_with('hello tls')
	c.close()
}

fn test_tls_handshake_timeout() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen:         socket_server.listen_for_test('127.0.0.1:0')
		tls:            socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
		header_timeout: 100 * time.millisecond
	})!
	defer {
		srv.stop() or {}
	}
	mut raw := net.dial_tcp(srv.addr)!
	raw.set_read_timeout(2 * time.second)
	raw.write('\x16\x03\x01\x00\x64\x01'.bytes())!
	mut buf := []u8{len: 16}
	start := time.sys_mono_now()
	n := raw.read(mut buf) or { 0 }
	elapsed := time.sys_mono_now() - start
	raw.close() or {}
	assert n == 0, 'a silent TLS client must be closed, read ${n} bytes'
	assert elapsed >= u64(50 * time.millisecond), 'closed before the handshake timeout: ${elapsed}'
}

fn test_tls_multi_listener_run() ! {
	mut app := tls_app()!
	mut plain := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
	}.resolved())
	mut secure := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	}.resolved())
	done := chan string{cap: 1}
	spawn fn [mut app, plain, secure, done] () {
		mut msg := ''
		app.run(plain, secure) or { msg = err.msg() }
		done <- msg
	}()
	mut plain_addr := ''
	mut tls_addr := ''
	for _ in 0 .. 1000 {
		plain_addr = plain.bound_addr()
		tls_addr = secure.bound_addr()
		if plain_addr != '' && tls_addr != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	assert plain_addr != '' && tls_addr != '', 'both listeners must bind'
	mut raw := net.dial_tcp(plain_addr)!
	raw.write_string('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	raw.set_read_timeout(2 * time.second)
	mut plain_buf := []u8{len: 1024}
	n := raw.read(mut plain_buf)!
	raw.close() or {}
	assert plain_buf[..n].bytestr().ends_with('hello tls')
	mut c := tls_dial(tls_addr, ['http/1.1'])!
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	assert c.read_response()!.ends_with('hello tls')
	c.close()
	app.stop()!
	message := <-done
	assert message == '', message
}

fn test_multi_listener_on_shared_hub_loop() ! {
	mut app := tls_app()!
	_ := app.hub(workers: 1)!
	mut plain := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
	}.resolved())
	mut secure := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	}.resolved())
	done := chan string{cap: 1}
	spawn fn [mut app, plain, secure, done] () {
		mut msg := ''
		app.run(plain, secure) or { msg = err.msg() }
		done <- msg
	}()
	mut plain_addr := ''
	mut tls_addr := ''
	for _ in 0 .. 1000 {
		plain_addr = plain.bound_addr()
		tls_addr = secure.bound_addr()
		if plain_addr != '' && tls_addr != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	assert plain_addr != '' && tls_addr != '', 'both listeners must bind'
	mut raw := net.dial_tcp(plain_addr)!
	raw.set_read_timeout(2 * time.second)
	raw.write_string('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	mut plain_buf := []u8{len: 1024}
	n := raw.read(mut plain_buf)!
	raw.close() or {}
	assert plain_buf[..n].bytestr().ends_with('hello tls')
	mut c := tls_dial(tls_addr, ['http/1.1'])!
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	assert c.read_response()!.ends_with('hello tls')
	c.close()
	app.stop()!
	message := <-done
	assert message == '', message
}

fn test_tls_ws_and_sse_over_hub() ! {
	mut state := &TlsHubState{}
	mut app := vix.new(state)
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	state.loop = app.hub(workers: 1)!
	app.routes(fn [mut state] (mut r vix.Router) ! {
		r.get('/ws', ws.new(
			on_message: fn (mut w ws.Ws, msg ws.WsMessage) {
				w.write_text_bytes(msg.data) or {}
			}
		))!
		r.get('/events', fn [mut state] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			mut events := sse.attach(state.loop, conn, topics: ['news']) or {
				conn.close() or {}
				return err
			}
			events.send(vix.SSEEvent{
				data: 'welcome'
			})!
			state.stream = events
		})!
	})!
	mut secure := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	}.resolved())
	done := chan string{cap: 1}
	spawn fn [mut app, secure, done] () {
		mut msg := ''
		app.run(secure) or { msg = err.msg() }
		done <- msg
	}()
	mut addr := ''
	for _ in 0 .. 1000 {
		addr = secure.bound_addr()
		if addr != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	assert addr != '', 'the TLS hub server must bind'

	mut ws_client := tls_dial(addr, ['http/1.1'])!
	ws_client.send('GET /ws HTTP/1.1\r\nHost: ${addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n')!
	ws_head := ws_client.read_head()!
	assert ws_head.starts_with('HTTP/1.1 101 Switching Protocols\r\n'), ws_head
	ws_client.conn.write(tls_masked_text('hello'))!
	head := ws_client.read_n(2)!
	assert head.bytes() == [u8(0x81), u8(5)], 'unexpected frame head ${head.bytes()}'
	payload := ws_client.read_n(5)!
	assert payload == 'hello', payload
	ws_client.close()

	mut sse_client := tls_dial(addr, ['http/1.1'])!
	sse_client.send('GET /events HTTP/1.1\r\nHost: ${addr}\r\n\r\n')!
	sse_head := sse_client.read_head()!
	assert sse_head.contains('Content-Type: text/event-stream'), sse_head
	event := sse_client.read_n(15)!
	assert event == 'data: welcome\n\n', event
	sse_client.close()

	app.stop()!
	message := <-done
	assert message == '', message
}

fn test_tls_idle_timeout_after_handshake() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen:         socket_server.listen_for_test('127.0.0.1:0')
		tls:            socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
		header_timeout: 2 * time.second
		idle_timeout:   100 * time.millisecond
	})!
	defer {
		srv.stop() or {}
	}
	mut c := tls_dial(srv.addr, ['http/1.1'])!
	c.send('GET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert c.read_response()!.ends_with('hello tls')
	start := time.sys_mono_now()
	mut buf := []u8{len: 16}
	n := c.conn.read(mut buf) or { 0 }
	elapsed := time.sys_mono_now() - start
	c.close()
	assert n == 0, 'the idle TLS connection must close, read ${n} bytes'
	assert elapsed >= u64(50 * time.millisecond), 'closed before the idle timeout: ${elapsed}'
	assert elapsed < u64(1500 * time.millisecond), 'closed after the idle timeout: ${elapsed}'
}

fn test_tls_shutdown_closes_active_and_handshaking_connections() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen:         socket_server.listen_for_test('127.0.0.1:0')
		tls:            socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
		header_timeout: 5 * time.second
	})!
	mut active := tls_dial(srv.addr, ['http/1.1'])!
	active.send('GET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert active.read_response()!.ends_with('hello tls')
	mut raw := net.dial_tcp(srv.addr)!
	raw.write('\x16\x03\x01\x00\x64\x01'.bytes())!
	srv.server.shutdown(2 * time.second)!
	srv.stop() or {}
	mut buf := []u8{len: 16}
	n := active.conn.read(mut buf) or { 0 }
	active.close()
	assert n == 0, 'shutdown must close an active TLS connection'
	raw.set_read_timeout(2 * time.second)
	n2 := raw.read(mut buf) or { 0 }
	raw.close() or {}
	assert n2 == 0, 'shutdown must close a TLS connection still handshaking'
}

@[heap]
struct TlsDetachState {
mut:
	conn     vix.Conn = vix.Conn(unsafe { nil })
	started  chan bool
	proceed  chan bool
	finished chan bool
}

fn test_closing_a_detached_tls_connection_unblocks_a_read() ! {
	mut state := &TlsDetachState{
		started:  chan bool{cap: 1}
		finished: chan bool{cap: 1}
	}
	mut app := vix.new(state)
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn [mut state, app] (mut r vix.Router) ! {
		r.get('/rtblock', fn [mut state, app] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			state.conn = conn
			rt.serve(app, conn, fn [mut state] (mut conn vix.Conn) ! {
				conn.set_read_timeout(0)
				state.started <- true
				mut buf := []u8{len: 16}
				conn.read(mut buf) or {
					state.finished <- true
					return
				}
				state.finished <- true
			}) or {
				conn.close() or {}
				return err
			}
		})!
	})!
	mut secure := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	}.resolved())
	done := chan string{cap: 1}
	spawn fn [mut app, secure, done] () {
		mut msg := ''
		app.run(secure) or { msg = err.msg() }
		done <- msg
	}()
	mut addr := ''
	for _ in 0 .. 1000 {
		addr = secure.bound_addr()
		if addr != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	assert addr != ''
	mut c := tls_dial(addr, ['http/1.1'])!
	c.send('GET /rtblock HTTP/1.1\r\nHost: x\r\n\r\n')!
	started := <-state.started
	assert started
	state.conn.close()!
	finished := <-state.finished
	assert finished
	c.close()
	app.stop()!
	message := <-done
	assert message == '', message
}

// test_a_detached_tls_session_outlives_the_worker_config proves the worker's
// TlsConfig is reference-counted: the worker loop stops and releases its
// reference, but the detached session can still write and close over TLS.
fn test_a_detached_tls_session_outlives_the_worker_config() ! {
	mut state := &TlsDetachState{
		started:  chan bool{cap: 1}
		proceed:  chan bool{cap: 1}
		finished: chan bool{cap: 1}
	}
	app := vix.new(state)
	app.configure(workers: 1, shutdown_timeout: 2 * time.second)
	app.routes(fn [mut state, app] (mut r vix.Router) ! {
		r.get('/rtlater', fn [mut state, app] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			state.conn = conn
			rt.serve(app, conn, fn [mut state] (mut conn vix.Conn) ! {
				state.started <- true
				_ := <-state.proceed
				conn.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nlate'.bytes())!
				conn.close() or {}
				state.finished <- true
			}) or {
				conn.close() or {}
				return err
			}
		})!
	})!
	mut s := new_server(socket_server.Options{
		listen: socket_server.listen_for_test(tls_free_addr()!)
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	}.resolved())
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           tls_limits()
	}
	done := chan string{cap: 1}
	worker := spawn fn [s, app, app_opts, done] () {
		mut msg := ''
		s.run(app, app_opts) or { msg = err.msg() }
		done <- msg
	}()
	for _ in 0 .. 500 {
		if s.bound_addr() != '' {
			break
		}
		time.sleep(time.millisecond)
	}
	mut c := tls_dial(s.bound_addr(), ['http/1.1'])!
	c.send('GET /rtlater HTTP/1.1\r\nHost: x\r\n\r\n')!
	started := <-state.started
	assert started
	s.shutdown(2 * time.second)!
	message := <-done
	worker.wait()
	assert message == '', message
	state.proceed <- true
	response := c.read_until_close()
	finished := <-state.finished
	c.close()
	assert finished
	assert response.ends_with('late'), response
	app.stop()!
}

// test_tls_listener_refuses_over_the_limit_without_plaintext proves a TLS
// listener never writes a plaintext 503 into a client's handshake: an over-limit
// connection is simply closed.
fn test_tls_listener_refuses_over_the_limit_without_plaintext() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen:    socket_server.listen_for_test('127.0.0.1:0')
		tls:       socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
		max_conns: 1
	})!
	defer {
		srv.stop() or {}
	}
	mut first := tls_dial(srv.addr, ['http/1.1'])!
	first.send('GET /hello HTTP/1.1\r\nHost: x\r\n\r\n')!
	assert first.read_response()!.ends_with('hello tls')
	mut raw := net.dial_tcp(srv.addr)!
	raw.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 64}
	n := raw.read(mut buf) or { 0 }
	raw.close() or {}
	first.close()
	assert n == 0, 'a TLS listener must close an over-limit connection, got ${buf[..n].bytestr()}'
}

fn tls_openssl_run(openssl string, addr string, extra []string) (string, int) {
	request_path := '/tmp/vix_socket_server_tls_openssl_request.txt'
	os.write_file(request_path, 'GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n') or {
		return '', -1
	}
	mut p := os.new_process(openssl)
	mut args := ['s_client', '-connect', addr, '-servername', 'localhost', '-ign_eof']
	args << extra
	p.set_args(args)
	p.set_stdin_path(request_path)
	p.set_redirect_stdio_merged()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	code := p.code
	p.close()
	return out, code
}

fn test_tls_protocol_cipher_and_alpn_policy_with_openssl() ! {
	openssl := os.find_abs_path_of_executable('openssl') or { return }
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
		}
	})!
	defer {
		srv.stop() or {}
	}
	tls13, tls13_code := tls_openssl_run(openssl, srv.addr, ['-tls1_3', '-alpn', 'http/1.1'])
	assert tls13_code == 0, tls13
	assert tls13.contains('TLSv1.3'), tls13
	assert tls13.contains('http/1.1'), tls13
	assert tls13.contains('hello tls'), tls13

	tls12, tls12_code := tls_openssl_run(openssl, srv.addr, ['-tls1_2', '-alpn', 'http/1.1'])
	assert tls12_code == 0, tls12
	assert tls12.contains('TLSv1.2'), tls12
	assert tls12.contains('hello tls'), tls12

	no_alpn, no_alpn_code := tls_openssl_run(openssl, srv.addr, ['-tls1_3'])
	assert no_alpn_code == 0, no_alpn
	assert no_alpn.contains('TLSv1.3'), no_alpn
	assert no_alpn.contains('hello tls'), no_alpn

	old_tls, _ := tls_openssl_run(openssl, srv.addr, ['-tls1_1'])
	assert !old_tls.contains('hello tls'), old_tls

	weak, _ := tls_openssl_run(openssl, srv.addr, ['-tls1_2', '-cipher', 'AES128-SHA:@SECLEVEL=0'])
	assert !weak.contains('hello tls'), weak
}

fn test_tls_configured_alpn_preference() ! {
	app := tls_app()!
	mut srv := start_tls_server(app, socket_server.Options{
		listen: socket_server.listen_for_test('127.0.0.1:0')
		tls:    socket_server.TlsConfig{
			cert: tls_cert_path
			key:  tls_key_path
			alpn: ['http/1.1', 'h2']
		}
	})!
	defer {
		srv.stop() or {}
	}
	mut preferred := tls_dial(srv.addr, ['h2', 'http/1.1'])!
	assert preferred.conn.negotiated_alpn() == 'http/1.1', 'server preference must choose http/1.1'
	preferred.send('GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
	resp := preferred.read_response()!
	assert resp.contains('200 OK') && resp.ends_with('hello tls'), resp
	preferred.close()
}
