module http2

import io
import net
import os
import net.mbedtls
import sync
import sync.stdatomic
import time
import vix
import vix.rt
import vix.socket_server

struct H2State {}

struct H2TestFlag {
mut:
	set u64
}

struct H2TestServer {
mut:
	server &Server
	flag   &H2TestFlag
	addr   string
}

fn h2_free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := listener.addr()!.str().all_after_last(':')
	listener.close() or {}
	return '127.0.0.1:${port}'
}

const h2_test_file_path = '/tmp/vix_http2_test_file.txt'

const h2_test_empty_file_path = '/tmp/vix_http2_test_empty_file.txt'

fn h2_app() !&vix.App {
	app := vix.new(&H2State{})
	app.routes(fn [app] (mut r vix.Router) ! {
		r.get('/hello', fn (mut c vix.Ctx) ! {
			c.resp.text('hello h2')
		})!
		r.post('/echo', fn (mut c vix.Ctx) ! {
			c.resp.text(c.req.body_str()!)
		})!
		r.post('/ignore', fn (mut c vix.Ctx) ! {
			body := c.req.body_str() or { '' }
			c.resp.text(body)
		})!
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(120 * time.millisecond)
			c.resp.text('slow')
		})!
		r.get('/fast', fn (mut c vix.Ctx) ! {
			c.resp.text('fast')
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
		r.get('/no-stream', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.Stream{}
		})!
		r.get('/flow', fn (mut c vix.Ctx) ! {
			c.resp.text('abcdefgh')
		})!
		r.get('/file', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: h2_test_file_path
			}
		})!
		r.post('/file', fn (mut c vix.Ctx) ! {
			c.resp.body = vix.File{
				path: h2_test_file_path
			}
		})!
		r.get('/file-range', fn (mut c vix.Ctx) ! {
			c.resp.file_range(h2_test_file_path, vix.FileRange{
				offset: 6
				length: 5
			})
		})!
		r.get('/file-open', fn (mut c vix.Ctx) ! {
			c.resp.file_range(h2_test_file_path, vix.FileRange{
				offset: 6
			})
		})!
		r.get('/file-206', fn (mut c vix.Ctx) ! {
			c.resp.status = 206
			c.resp.file_range(h2_test_file_path, vix.FileRange{
				offset: 6
				length: 5
			})
		})!
		r.get('/file-empty', fn (mut c vix.Ctx) ! {
			c.resp.file(h2_test_empty_file_path)
		})!
		r.get('/file-416', fn (mut c vix.Ctx) ! {
			c.resp.status = 416
			c.resp.file(h2_test_file_path)
		})!
		r.get('/file-invalid', fn (mut c vix.Ctx) ! {
			c.resp.file_range(h2_test_file_path, vix.FileRange{
				offset: 6
				length: 99
			})
		})!
		r.get('/take', fn (mut c vix.Ctx) ! {
			mut conn := c.takeover()!
			conn.write('abc'.bytes())!
		})!
		r.get('/detach', fn [app] (mut c vix.Ctx) ! {
			mut conn := c.detach()!
			rt.serve(app, conn, fn (mut conn vix.Conn) ! {
				conn.write('det'.bytes())!
			}) or {
				conn.close() or {}
				return err
			}
		})!
		r.get('/bad-header', fn (mut c vix.Ctx) ! {
			c.resp.headers << 'Bad Name: value\r\n'.bytes()
			c.resp.text('bad')
		})!
	})!
	return app
}

fn h2_start(app &vix.App, opts Options) !H2TestServer {
	return h2_start_limits(app, opts, vix.Limits{
		max_body_size:    1 << 20
		max_header_count: 100
		max_header_size:  65534
	})
}

fn h2_start_limits(app &vix.App, opts Options, limits vix.Limits) !H2TestServer {
	mut server_opts := opts
	if server_opts.listen.len == 0 {
		server_opts.listen = socket_server.listen_for_test(h2_free_addr()!)
	}
	mut s := new_server(server_opts)
	mut flag := &H2TestFlag{}
	app_opts := vix.Options{
		shutdown_timeout: 2 * time.second
		workers:          1
		limits:           limits
	}
	spawn fn [s, app, app_opts, flag] () {
		s.run(app, app_opts) or { eprintln('h2 test server: ${err.msg()}') }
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
		return error('the h2 server did not bind')
	}
	return H2TestServer{
		server: s
		flag:   flag
		addr:   bound
	}
}

fn (t H2TestServer) stop() ! {
	t.server.shutdown(2 * time.second)!
	for _ in 0 .. 500 {
		if stdatomic.load_u64(&t.flag.set) != 0 {
			return
		}
		time.sleep(time.millisecond)
	}
	return error('the h2 server loop did not return')
}

struct TestFrame {
	header  FrameHeader
	payload []u8
}

struct H2Client {
mut:
	conn     &net.TcpConn     = unsafe { nil }
	tls_conn &mbedtls.SSLConn = unsafe { nil }
	buf      []u8
	encoder  HpackEncoder
	decoder  HpackDecoder
	next_sid u32 = 1
}

fn h2_open(addr string) !H2Client {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	mut c := H2Client{
		conn:    conn
		encoder: new_hpack_encoder()
		decoder: new_hpack_decoder()
	}
	c.send_preface()!
	return c
}

fn h2_open_tls(addr string, alpn []string) !H2Client {
	host := addr.all_before_last(':')
	port := int(strconv_parse(addr.all_after_last(':')))
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   5 * time.second
		write_timeout:  5 * time.second
		alpn_protocols: alpn
	})!
	conn.dial(host, port)!
	mut c := H2Client{
		tls_conn: conn
		encoder:  new_hpack_encoder()
		decoder:  new_hpack_decoder()
	}
	c.send_preface()!
	return c
}

fn (mut c H2Client) send_preface() ! {
	mut pre := []u8{}
	pre << client_preface.bytes()
	mut settings := []u8{}
	append_frame(mut settings, frame_settings, 0, 0, []u8{})!
	pre << settings
	c.write(pre)!
}

fn (mut c H2Client) close() {
	if !isnil(c.tls_conn) {
		c.tls_conn.close() or {}
		return
	}
	c.conn.close() or {}
}

fn (mut c H2Client) write(data []u8) ! {
	if !isnil(c.tls_conn) {
		c.tls_conn.write(data)!
		return
	}
	c.conn.write(data)!
}

fn (mut c H2Client) fill() ! {
	mut chunk := []u8{len: 8192}
	n := if !isnil(c.tls_conn) {
		c.tls_conn.read(mut chunk)!
	} else {
		c.conn.read(mut chunk)!
	}
	if n <= 0 {
		return error('connection closed')
	}
	c.buf << chunk[..n]
}

fn (mut c H2Client) read_frame() !TestFrame {
	for {
		if c.buf.len >= frame_header_size {
			hdr := decode_frame_header(c.buf, max_frame_size_limit)!
			total := frame_header_size + hdr.length
			if c.buf.len >= total {
				payload := c.buf[frame_header_size..total].clone()
				c.buf = c.buf[total..].clone()
				return TestFrame{
					header:  hdr
					payload: payload
				}
			}
		}
		c.fill()!
	}
}

fn (mut c H2Client) write_headers(sid u32, headers []HeaderField, end_stream bool) ! {
	mut block := []u8{}
	c.encoder.encode(headers, mut block)!
	mut flags := flag_end_headers
	if end_stream {
		flags |= flag_end_stream
	}
	mut frame := []u8{}
	append_frame(mut frame, frame_headers, flags, sid, block)!
	c.write(frame)!
}

fn (mut c H2Client) write_settings(settings []Setting) ! {
	mut payload := []u8{}
	append_settings_payload(mut payload, settings)
	mut frame := []u8{}
	append_frame(mut frame, frame_settings, 0, 0, payload)!
	c.write(frame)!
}

fn (mut c H2Client) write_window_update(sid u32, increment u32) ! {
	mut frame := []u8{}
	append_window_update_frame(mut frame, sid, increment)!
	c.write(frame)!
}

fn (mut c H2Client) write_trailers(sid u32, headers []HeaderField) ! {
	mut block := []u8{}
	c.encoder.encode(headers, mut block)!
	mut frame := []u8{}
	append_frame(mut frame, frame_headers, flag_end_headers | flag_end_stream, sid, block)!
	c.write(frame)!
}

fn (mut c H2Client) write_data(sid u32, data []u8, end_stream bool) ! {
	mut flags := u8(0)
	if end_stream {
		flags |= flag_end_stream
	}
	mut frame := []u8{}
	append_frame(mut frame, frame_data, flags, sid, data)!
	c.write(frame)!
}

struct H2Response {
	stream_id u32
	status    int
	headers   []HeaderField
	body      []u8
	end       bool
}

fn (mut c H2Client) read_response(sid u32) !H2Response {
	mut block := []u8{}
	mut headers := []HeaderField{}
	mut body := []u8{}
	mut got_headers := false
	mut status := 0
	mut end := false
	for !end {
		f := c.read_frame()!
		match f.header.ftype {
			frame_headers {
				if f.header.stream_id == sid {
					parsed := parse_headers_payload(f.payload, f.header.flags)!
					block << parsed.fragment
					if f.header.flags & flag_end_headers != 0 {
						c.decoder.decode(block, mut headers, 0)!
						got_headers = true
						for hf in headers {
							if hf.name == ':status' {
								status = int(strconv_parse(hf.value))
							}
						}
					}
					if f.header.flags & flag_end_stream != 0 {
						end = true
					}
				}
			}
			frame_continuation {
				if f.header.stream_id == sid {
					block << f.payload
					if f.header.flags & flag_end_headers != 0 {
						c.decoder.decode(block, mut headers, 0)!
						got_headers = true
						for hf in headers {
							if hf.name == ':status' {
								status = int(strconv_parse(hf.value))
							}
						}
					}
				}
			}
			frame_data {
				if f.header.stream_id == sid {
					data := parse_data_payload(f.payload, f.header.flags)!
					body << data
					if f.header.flags & flag_end_stream != 0 {
						end = true
					}
				}
			}
			else {}
		}
	}
	assert got_headers
	return H2Response{
		stream_id: sid
		status:    status
		headers:   headers
		body:      body
		end:       end
	}
}

fn strconv_parse(s string) i64 {
	mut n := i64(0)
	for b in s.bytes() {
		n = n * 10 + i64(b - `0`)
	}
	return n
}

fn request_headers(method string, path string) []HeaderField {
	return [
		HeaderField{
			name:  ':method'
			value: method
		},
		HeaderField{
			name:  ':scheme'
			value: 'http'
		},
		HeaderField{
			name:  ':path'
			value: path
		},
		HeaderField{
			name:  ':authority'
			value: 'localhost'
		},
	]
}

fn test_h2c_prior_knowledge_get() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/hello'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2c_multiplexed_streams() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	// Send the slow stream first and the fast stream right behind it. The fast
	// response must not wait for the slow handler.
	mut batch := []u8{}
	mut block1 := []u8{}
	c.encoder.encode(request_headers('GET', '/slow'), mut block1)!
	append_frame(mut batch, frame_headers, flag_end_headers | flag_end_stream, 1, block1)!
	mut block3 := []u8{}
	c.encoder.encode(request_headers('GET', '/fast'), mut block3)!
	append_frame(mut batch, frame_headers, flag_end_headers | flag_end_stream, 3, block3)!
	c.write(batch)!
	mut order := []u32{}
	mut bodies := map[u32]string{}
	mut statuses := map[u32]int{}
	for order.len < 2 {
		f := c.read_frame()!
		if f.header.ftype != frame_headers {
			continue
		}
		sid := f.header.stream_id
		if sid == 0 || sid in order {
			continue
		}
		parsed := parse_headers_payload(f.payload, f.header.flags)!
		mut headers := []HeaderField{}
		c.decoder.decode(parsed.fragment, mut headers, 0)!
		mut status := 0
		for hf in headers {
			if hf.name == ':status' {
				status = int(strconv_parse(hf.value))
			}
		}
		mut body := []u8{}
		mut end := f.header.flags & flag_end_stream != 0
		for !end {
			next := c.read_frame()!
			if next.header.ftype == frame_data && next.header.stream_id == sid {
				body << parse_data_payload(next.payload, next.header.flags)!
				if next.header.flags & flag_end_stream != 0 {
					end = true
				}
			}
		}
		order << sid
		bodies[sid] = body.bytestr()
		statuses[sid] = status
	}
	assert order.len == 2
	assert order[0] == 3, 'expected the fast stream first, got ${order}'
	assert statuses[1] == 200 && statuses[3] == 200
	assert bodies[1] == 'slow'
	assert bodies[3] == 'fast'
	c.close()
	t.stop()!
}

fn test_h2c_streaming_request_body() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut headers := request_headers('POST', '/echo')
	headers << HeaderField{
		name:  'content-length'
		value: '5'
	}
	c.write_headers(1, headers, false)!
	c.write_data(1, 'hel'.bytes(), false)!
	c.write_data(1, 'lo'.bytes(), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello'
	c.close()
	t.stop()!
}

fn test_h2c_streaming_response() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/stream'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'onetwothree'
	c.close()
	t.stop()!
}

fn test_h2c_stream_without_a_producer_is_a_500() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/no-stream'), true)!
	resp := c.read_response(1)!
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert resp.body.bytestr().contains('stream response carries no producer'), resp.body.bytestr()
	c.close()
	t.stop()!
}

fn test_plaintext_http1_fallback() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write('GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'.bytes())!
	mut buf := []u8{len: 4096}
	mut out := []u8{}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK'), text
	assert text.ends_with('hello h2'), text
	conn.close() or {}
	t.stop()!
}

fn test_tls_alpn_h2() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		tls: socket_server.TlsConfig{
			cert: 'socket_server/testdata/tls_cert.pem'
			key:  'socket_server/testdata/tls_key.pem'
		}
	})!
	mut c := h2_open_tls(t.addr, ['h2'])!
	assert c.tls_conn.negotiated_alpn() == 'h2'
	c.write_headers(1, request_headers('GET', '/hello'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2c_upgrade_get() ! {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write('GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: \r\n\r\n'.bytes())!
	mut buf := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := conn.read(mut tmp)!
		if n <= 0 {
			return error('closed before 101')
		}
		buf << tmp[..n]
		if buf.bytestr().contains('\r\n\r\n') {
			break
		}
	}
	text := buf.bytestr()
	idx := text.index('\r\n\r\n') or { return error('no 101 head') }
	head := text[..idx + 4]
	assert head.starts_with('HTTP/1.1 101 '), head
	leftover := buf[idx + 4..].clone()
	mut c := H2Client{
		conn:    conn
		buf:     leftover
		encoder: new_hpack_encoder()
		decoder: new_hpack_decoder()
	}
	c.send_preface()!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2c_upgrade_post_body() ! {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write('POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: \r\n\r\nhello'.bytes())!
	mut buf := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := conn.read(mut tmp)!
		if n <= 0 {
			return error('closed before 101')
		}
		buf << tmp[..n]
		if buf.bytestr().contains('\r\n\r\n') {
			break
		}
	}
	text := buf.bytestr()
	idx := text.index('\r\n\r\n') or { return error('no 101 head') }
	head := text[..idx + 4]
	assert head.starts_with('HTTP/1.1 101 '), head
	mut c := H2Client{
		conn:    conn
		buf:     buf[idx + 4..].clone()
		encoder: new_hpack_encoder()
		decoder: new_hpack_decoder()
	}
	c.send_preface()!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello'
	c.close()
	t.stop()!
}

fn test_h2c_upgrade_malformed_settings() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	conn.write('GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: !!!\r\n\r\n'.bytes())!
	mut buf := []u8{len: 4096}
	mut out := []u8{}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 400 '), text
	conn.close() or {}
	t.stop()!
}

fn test_h2c_flow_control_blocks_data() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_settings([
		Setting{
			id:    setting_initial_window_size
			value: 4
		},
	])!
	c.write_headers(1, request_headers('GET', '/flow'), true)!
	mut body := []u8{}
	mut got_headers := false
	mut sent_update := false
	mut end := false
	for !end {
		f := c.read_frame()!
		match f.header.ftype {
			frame_headers {
				if f.header.stream_id == 1 {
					got_headers = true
				}
			}
			frame_data {
				if f.header.stream_id == 1 {
					data := parse_data_payload(f.payload, f.header.flags)!
					body << data
					if f.header.flags & flag_end_stream != 0 {
						end = true
					}
				}
			}
			else {}
		}
		if got_headers && body.len == 4 && !sent_update {
			sent_update = true
			c.write_window_update(1, 4)!
		}
	}
	assert got_headers
	assert body.bytestr() == 'abcdefgh'
	c.close()
	t.stop()!
}

fn h2_header(resp H2Response, name string) string {
	for hf in resp.headers {
		if hf.name == name {
			return hf.value
		}
	}
	return ''
}

fn h2_headers_with(method string, path string, name string, value string) []HeaderField {
	mut headers := request_headers(method, path)
	headers << HeaderField{
		name:  name
		value: value
	}
	return headers
}

fn test_h2c_file_response() ! {
	os.write_file(h2_test_file_path, 'f'.repeat(1000)) or { return err }
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/file'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert h2_header(resp, 'accept-ranges') == 'bytes'
	assert h2_header(resp, 'content-length') == '1000'
	assert resp.body.len == 1000
	assert resp.body.bytestr() == 'f'.repeat(1000)
	c.close()
	t.stop()!
}

fn test_h2c_ranged_file_response() ! {
	os.write_file(h2_test_file_path, 'hello world') or { return err }
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/file-range'), true)!
	full := c.read_response(1)!
	assert full.status == 200, 'expected a 200, got ${full.status}'
	assert h2_header(full, 'content-length') == '5'
	assert h2_header(full, 'accept-ranges') == 'bytes'
	assert full.body.bytestr() == 'world', full.body.bytestr()

	c.write_headers(3, h2_headers_with('GET', '/file-range', 'range', 'bytes=1-3'), true)!
	partial := c.read_response(3)!
	assert partial.status == 206, 'expected a 206, got ${partial.status}'
	assert h2_header(partial, 'content-range') == 'bytes 1-3/5'
	assert h2_header(partial, 'accept-ranges') == 'bytes'
	assert h2_header(partial, 'content-length') == '3'
	assert partial.body.bytestr() == 'orl', partial.body.bytestr()

	c.write_headers(5, request_headers('GET', '/file-open'), true)!
	open_range := c.read_response(5)!
	assert open_range.status == 200
	assert h2_header(open_range, 'content-length') == '5'
	assert open_range.body.bytestr() == 'world', open_range.body.bytestr()

	c.write_headers(7, request_headers('GET', '/file-206'), true)!
	handler_206 := c.read_response(7)!
	assert handler_206.status == 206
	assert h2_header(handler_206, 'content-range') == 'bytes 6-10/11'
	assert handler_206.body.bytestr() == 'world', handler_206.body.bytestr()
	c.close()
	t.stop()!
}

fn test_h2c_file_range_head_416_if_range_and_invalid() ! {
	os.write_file(h2_test_file_path, 'hello world') or { return err }
	os.write_file(h2_test_empty_file_path, '') or { return err }
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, h2_headers_with('HEAD', '/file-range', 'range', 'bytes=1-3'), true)!
	head := c.read_response(1)!
	assert head.status == 206
	assert h2_header(head, 'content-range') == 'bytes 1-3/5'
	assert h2_header(head, 'content-length') == '3'
	assert head.body.len == 0

	c.write_headers(3, h2_headers_with('GET', '/file', 'range', 'bytes=99-'), true)!
	unsat := c.read_response(3)!
	assert unsat.status == 416
	assert h2_header(unsat, 'content-range') == 'bytes */11'
	assert h2_header(unsat, 'accept-ranges') == 'bytes'
	assert h2_header(unsat, 'content-length') == '0'
	assert unsat.body.len == 0

	mut stale_headers := h2_headers_with('GET', '/file-range', 'range', 'bytes=1-3')
	stale_headers << HeaderField{
		name:  'if-range'
		value: '"v1"'
	}
	c.write_headers(5, stale_headers, true)!
	stale := c.read_response(5)!
	assert stale.status == 200
	assert stale.body.bytestr() == 'world', stale.body.bytestr()

	c.write_headers(7, h2_headers_with('GET', '/file-empty', 'range', 'bytes=garbage'), true)!
	empty := c.read_response(7)!
	assert empty.status == 200
	assert h2_header(empty, 'content-length') == '0'
	assert empty.body.len == 0

	c.write_headers(9, request_headers('GET', '/file-invalid'), true)!
	invalid := c.read_response(9)!
	assert invalid.status == 500
	assert invalid.body.bytestr() == 'the file range is invalid', invalid.body.bytestr()

	c.write_headers(11, h2_headers_with('POST', '/file', 'range', 'bytes=1-3'), true)!
	post := c.read_response(11)!
	assert post.status == 200
	assert post.body.bytestr() == 'hello world', post.body.bytestr()

	c.write_headers(13, request_headers('GET', '/file-416'), true)!
	handler_416 := c.read_response(13)!
	assert handler_416.status == 416
	assert h2_header(handler_416, 'content-length') == '11'
	assert h2_header(handler_416, 'content-type') != ''
	assert handler_416.body.bytestr() == 'hello world', handler_416.body.bytestr()
	c.close()
	t.stop()!
}

fn test_h2c_request_trailers() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('POST', '/echo'), false)!
	c.write_data(1, 'he'.bytes(), false)!
	c.write_trailers(1, [
		HeaderField{
			name:  'x-trailer'
			value: 'ok'
		},
	])!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'he'
	c.close()
	t.stop()!
}

fn test_h2c_stream_takeover_keeps_connection() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/take'), true)!
	mut body := []u8{}
	mut end := false
	for !end {
		f := c.read_frame()!
		if f.header.ftype == frame_data && f.header.stream_id == 1 {
			data := parse_data_payload(f.payload, f.header.flags)!
			body << data
			if f.header.flags & flag_end_stream != 0 {
				end = true
			}
		}
	}
	assert body.bytestr() == 'abc'
	c.write_headers(3, request_headers('GET', '/hello'), true)!
	resp := c.read_response(3)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2c_stream_detach_keeps_connection() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/detach'), true)!
	mut body := []u8{}
	mut end := false
	for !end {
		f := c.read_frame()!
		if f.header.ftype == frame_data && f.header.stream_id == 1 {
			data := parse_data_payload(f.payload, f.header.flags)!
			body << data
			if f.header.flags & flag_end_stream != 0 {
				end = true
			}
		}
	}
	assert body.bytestr() == 'det'
	c.write_headers(3, request_headers('GET', '/hello'), true)!
	resp := c.read_response(3)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_scratch_pool_reuses_workers() {
	mut pool := new_scratch_pool(1024)
	w1 := pool.acquire()
	pool.release(w1)
	w2 := pool.acquire()
	assert w1 == w2
	pool.release(w2)
	pool.free_all()
}

@[heap]
struct CountingExecutor {
mut:
	count int
}

fn (mut e CountingExecutor) spawn(task vix.Task) {
	e.count++
	mut t := task
	t.run()
}

fn test_abort_task_resets_incomplete_stream() {
	mut s := &H2Conn{
		executor: vix.ThreadExecutor{}
		streams:  map[u32]&H2Stream{}
	}
	s.cond = sync.new_cond(&s.mu)
	mut st := &H2Stream{
		id:      3
		state:   s
		counted: true
	}
	st.conn = &H2StreamConn{
		stream: st
	}
	s.streams[3] = st
	s.active_streams = 1
	s.abort_task(mut st)
	assert st.task_done
	assert st.reset
	assert st.closed
	assert !st.counted
	assert s.active_streams == 0
	assert 3 !in s.streams
	assert s.out_pending.len == frame_header_size + 4
	hdr := decode_frame_header(s.out_pending, 16384)!
	assert hdr.ftype == frame_rst_stream
	assert hdr.stream_id == 3
	assert parse_rst_stream(s.out_pending[frame_header_size..])! == code_cancel
}

fn test_executor_seam_runs_tasks() {
	app := h2_app()!
	mut ex := &CountingExecutor{}
	mut t := h2_start(app, Options{
		executor: ex
	})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/hello'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	assert ex.count == 1
	c.close()
	t.stop()!
}

fn test_h2c_upgrade_buffered_preface() ! {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	mut data := 'GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\nHTTP2-Settings: \r\n\r\n'.bytes()
	data << client_preface.bytes()
	mut settings := []u8{}
	append_frame(mut settings, frame_settings, 0, 0, []u8{})!
	data << settings
	conn.write(data)!
	mut buf := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := conn.read(mut tmp)!
		if n <= 0 {
			return error('closed before 101')
		}
		buf << tmp[..n]
		if buf.bytestr().contains('\r\n\r\n') {
			break
		}
	}
	text := buf.bytestr()
	idx := text.index('\r\n\r\n') or { return error('no 101 head') }
	head := text[..idx + 4]
	assert head.starts_with('HTTP/1.1 101 '), head
	mut c := H2Client{
		conn:    conn
		buf:     buf[idx + 4..].clone()
		encoder: new_hpack_encoder()
		decoder: new_hpack_decoder()
	}
	resp := c.read_response(1)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_tls_alpn_http1_fallback() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		tls: socket_server.TlsConfig{
			cert: 'socket_server/testdata/tls_cert.pem'
			key:  'socket_server/testdata/tls_key.pem'
		}
	})!
	host := t.addr.all_before_last(':')
	port := int(strconv_parse(t.addr.all_after_last(':')))
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   5 * time.second
		write_timeout:  5 * time.second
		alpn_protocols: ['http/1.1']
	})!
	conn.dial(host, port)!
	assert conn.negotiated_alpn() == 'http/1.1'
	conn.write('GET /hello HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'.bytes())!
	mut out := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	text := out.bytestr()
	assert text.starts_with('HTTP/1.1 200 OK'), text
	assert text.ends_with('hello h2'), text
	conn.close() or {}
	t.stop()!
}

fn read_until_frame(mut c H2Client, ftype u8, sid u32) !TestFrame {
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == ftype && (sid == 0 || f.header.stream_id == sid) {
			return f
		}
	}
	return error('frame ${ftype} on stream ${sid} not received')
}

fn test_h2_malformed_preface_closes() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		tls: socket_server.TlsConfig{
			cert: 'socket_server/testdata/tls_cert.pem'
			key:  'socket_server/testdata/tls_key.pem'
		}
	})!
	host := t.addr.all_before_last(':')
	port := int(strconv_parse(t.addr.all_after_last(':')))
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   2 * time.second
		write_timeout:  2 * time.second
		alpn_protocols: ['h2']
	})!
	conn.dial(host, port)!
	assert conn.negotiated_alpn() == 'h2'
	conn.write('NOT AN HTTP/2 CLIENT PREFACE'.bytes())!
	mut buf := []u8{len: 4096}
	mut out := []u8{}
	for {
		n := conn.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	mut pos := 0
	mut saw_goaway := false
	for pos + 9 <= out.len {
		fh := decode_frame_header(out[pos..], max_frame_size_limit) or { break }
		if fh.ftype == frame_goaway {
			saw_goaway = true
			break
		}
		pos += 9 + fh.length
	}
	assert saw_goaway
	conn.close() or {}
	t.stop()!
}

fn test_h2_data_on_stream_zero_is_protocol_error() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut frame := []u8{}
	append_frame(mut frame, frame_data, 0, 0, 'x'.bytes())!
	c.write(frame)!
	mut f := c.read_frame()!
	if f.header.ftype != frame_goaway {
		f = read_until_frame(mut c, frame_goaway, 0)!
	}
	ga := parse_goaway(f.payload)!
	assert ga.error_code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_unexpected_continuation_is_protocol_error() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut frame := []u8{}
	append_frame(mut frame, frame_continuation, flag_end_headers, 1, []u8{})!
	c.write(frame)!
	f := read_until_frame(mut c, frame_goaway, 0)!
	ga := parse_goaway(f.payload)!
	assert ga.error_code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_invalid_header_resets_stream_and_keeps_connection() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	bad := [
		HeaderField{
			name:  ':method'
			value: 'GET'
		},
		HeaderField{
			name:  ':path'
			value: '/hello'
		},
		HeaderField{
			name:  ':scheme'
			value: 'http'
		},
		HeaderField{
			name:  'Bad-Name'
			value: 'x'
		},
	]
	c.write_headers(1, bad, true)!
	f := read_until_frame(mut c, frame_rst_stream, 1)!
	rst := parse_rst_stream(f.payload)!
	assert rst == code_protocol_error
	c.write_headers(3, request_headers('GET', '/hello'), true)!
	resp := c.read_response(3)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2_max_concurrent_streams_refuses_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		max_concurrent_streams: 1
	})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/slow'), true)!
	c.write_headers(3, request_headers('GET', '/fast'), true)!
	mut got_rst := false
	mut got_slow := false
	for !got_rst || !got_slow {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 3 {
			assert parse_rst_stream(f.payload)! == code_refused_stream
			got_rst = true
		}
		if f.header.ftype == frame_data && f.header.stream_id == 1
			&& f.header.flags & flag_end_stream != 0 {
			assert parse_data_payload(f.payload, f.header.flags)!.bytestr() == 'slow'
			got_slow = true
		}
	}
	c.close()
	t.stop()!
}

fn test_h2_invalid_settings_is_protocol_error() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_settings([
		Setting{
			id:    setting_max_frame_size
			value: 1
		},
	])!
	f := read_until_frame(mut c, frame_goaway, 0)!
	ga := parse_goaway(f.payload)!
	assert ga.error_code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_ping_ack() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut frame := []u8{}
	append_frame(mut frame, frame_ping, 0, 0, '12345678'.bytes())!
	c.write(frame)!
	f := read_until_frame(mut c, frame_ping, 0)!
	assert f.header.flags & flag_ack != 0
	assert f.payload.bytestr() == '12345678'
	c.close()
	t.stop()!
}

fn test_h2_shutdown_waits_for_slow_handler() {
	mut started := &H2TestFlag{}
	app := vix.new(&H2State{})
	app.routes(fn [started] (mut r vix.Router) ! {
		r.get('/slow', fn [started] (mut c vix.Ctx) ! {
			stdatomic.store_u64(&started.set, 1)
			time.sleep(120 * time.millisecond)
			c.resp.text('slow')
		})!
	})!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/slow'), true)!
	for _ in 0 .. 5000 {
		if stdatomic.load_u64(&started.set) != 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	assert stdatomic.load_u64(&started.set) != 0
	start := time.sys_mono_now()
	t.server.shutdown(2 * time.second)!
	elapsed := time.sys_mono_now() - start
	assert elapsed >= 60 * time.millisecond
	c.close()
	t.stop()!
}

fn test_h2_shutdown_aborts_streaming_request() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('POST', '/ignore'), false)!
	time.sleep(20 * time.millisecond)
	start := time.sys_mono_now()
	t.server.shutdown(2 * time.second)!
	elapsed := time.sys_mono_now() - start
	assert elapsed < 2 * time.second
	c.close()
	t.stop()!
}

fn test_h2_idle_timeout_closes_connection() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		idle_timeout: 50 * time.millisecond
	})!
	mut c := h2_open(t.addr)!
	mut closed := false
	for _ in 0 .. 10 {
		_ := c.read_frame() or {
			closed = true
			break
		}
	}
	assert closed
	c.close()
	t.stop()!
}

fn test_h2c_receive_window_backpressure() {
	app := h2_app()!
	mut t := h2_start(app, Options{
		initial_window_size: 4
	})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('POST', '/echo'), false)!
	c.write_data(1, 'abcd'.bytes(), false)!
	mut got_update := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_window_update && f.header.stream_id == 1 {
			inc := parse_window_update(f.payload)!
			if inc >= 4 {
				got_update = true
				break
			}
		}
	}
	assert got_update, 'the handler consumption must return stream flow-control credit'
	c.write_data(1, 'efgh'.bytes(), true)!
	resp := c.read_response(1)!
	assert resp.body.bytestr() == 'abcdefgh'
	c.close()
	t.stop()!
}

fn test_h2c_body_limit_resets_stream_and_keeps_connection() {
	app := h2_app()!
	mut t := h2_start_limits(app, Options{}, vix.Limits{
		max_body_size:    4
		max_header_count: 100
		max_header_size:  65534
	})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('POST', '/echo'), false)!
	c.write_data(1, 'abcde'.bytes(), false)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst, 'an oversized request body must reset the stream'
	assert code == code_enhance_your_calm
	c.write_headers(3, request_headers('GET', '/hello'), true)!
	resp := c.read_response(3)!
	assert resp.status == 200
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2_plaintext_invalid_preface_gets_goaway() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut conn := net.dial_tcp(t.addr)!
	conn.set_read_timeout(5 * time.second)
	mut c := H2Client{
		conn:    conn
		encoder: new_hpack_encoder()
		decoder: new_hpack_decoder()
	}
	c.write('INVALID CONNECTION PREFACE\r\n\r\n'.bytes())!
	f := c.read_frame()!
	assert f.header.ftype == frame_goaway
	goaway := parse_goaway(f.payload)!
	assert goaway.error_code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_content_length_mismatch_resets_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut hdrs := request_headers('POST', '/echo')
	hdrs << HeaderField{
		name:  'content-length'
		value: '5'
	}
	c.write_headers(1, hdrs, false)!
	c.write_data(1, 'abc'.bytes(), true)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_protocol_error
	c.write_headers(3, request_headers('GET', '/hello'), true)!
	resp := c.read_response(3)!
	assert resp.body.bytestr() == 'hello h2'
	c.close()
	t.stop()!
}

fn test_h2_data_on_closed_stream_resets_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/hello'), true)!
	resp := c.read_response(1)!
	assert resp.status == 200
	c.write_data(1, 'late'.bytes(), true)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_stream_closed
	c.close()
	t.stop()!
}

fn test_h2_self_dependency_resets_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/hello'), false)!
	mut payload := []u8{}
	append_u32_be(mut payload, 1)
	payload << u8(15)
	mut frame := []u8{}
	append_frame(mut frame, frame_priority, 0, 1, payload)!
	c.write(frame)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_stream_window_overflow_resets_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('POST', '/echo'), false)!
	c.write_window_update(1, 0x7fffffff)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_flow_control_error
	c.close()
	t.stop()!
}

fn test_h2_goaway_keeps_connection_until_peer_closes() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut goaway_payload := []u8{}
	append_goaway_payload(mut goaway_payload, 0, code_no_error, []u8{})
	mut goaway := []u8{}
	append_frame(mut goaway, frame_goaway, 0, 0, goaway_payload)!
	c.write(goaway)!
	ping_data := '12345678'.bytes()
	mut ping := []u8{}
	append_frame(mut ping, frame_ping, 0, 0, ping_data)!
	c.write(ping)!
	mut acked := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_ping && f.header.flags & flag_ack != 0 {
			assert f.payload == ping_data
			acked = true
			break
		}
	}
	assert acked
	c.close()
	t.stop()!
}

fn test_h2_headers_on_half_closed_remote_resets_stream() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/slow'), true)!
	c.write_headers(1, []HeaderField{}, true)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_stream_closed
	c.close()
	t.stop()!
}

fn test_h2_goaway_refuses_new_streams() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut goaway_payload := []u8{}
	append_goaway_payload(mut goaway_payload, 0, code_no_error, []u8{})
	mut goaway := []u8{}
	append_frame(mut goaway, frame_goaway, 0, 0, goaway_payload)!
	c.write(goaway)!
	c.write_headers(1, request_headers('GET', '/hello'), true)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_refused_stream
	c.close()
	t.stop()!
}

fn test_h2_rejects_duplicate_and_disagreeing_host() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	mut headers := request_headers('GET', '/hello')
	headers << HeaderField{
		name:  'host'
		value: 'localhost'
	}
	headers << HeaderField{
		name:  'host'
		value: 'localhost'
	}
	c.write_headers(1, headers, true)!
	mut code := u32(0)
	mut got_rst := false
	for _ in 0 .. 20 {
		f := c.read_frame()!
		if f.header.ftype == frame_rst_stream && f.header.stream_id == 1 {
			code = parse_rst_stream(f.payload)!
			got_rst = true
			break
		}
	}
	assert got_rst
	assert code == code_protocol_error
	c.close()
	t.stop()!
}

fn test_h2_invalid_response_header_is_a_500() {
	app := h2_app()!
	mut t := h2_start(app, Options{})!
	mut c := h2_open(t.addr)!
	c.write_headers(1, request_headers('GET', '/bad-header'), true)!
	resp := c.read_response(1)!
	assert resp.status == 500
	assert resp.body.bytestr() == 'the response headers are invalid'
	c.close()
	t.stop()!
}
