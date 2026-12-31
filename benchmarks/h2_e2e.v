module main

import net
import net.mbedtls
import strconv
import time
import vix
import vix.http2
import vix.socket_server
import wire

// HTTP/2 end-to-end benchmark over a real loopback socket: one single-stream
// keep-alive row, one multiplexed batch row and one TLS ALPN h2 row. The client
// reuses its buffers and HPACK context, so the rows measure the server and the
// protocol rather than the client setup.
//
//	v -prod run benchmarks/h2_e2e.v
const h2_iters = 2_000
const h2_batch = 64
const h2_batches = 32

@[heap]
struct State {}

fn h2_hello(mut c vix.Ctx) ! {
	c.resp.text('Hello, World!')
}

fn build_app() !&vix.App {
	app := vix.new(&State{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/hello', h2_hello)!
	})!
	return app
}

struct BenchFrame {
	header  http2.FrameHeader
	payload []u8
}

struct H2Client {
mut:
	conn     &net.TcpConn     = unsafe { nil }
	tls      &mbedtls.SSLConn = unsafe { nil }
	buf      []u8
	encoder  http2.HpackEncoder
	decoder  http2.HpackDecoder
	next_sid u32 = 1
}

struct Resp {
mut:
	status int
	body   int
	ended  bool
}

fn h2_client_open(addr string) !&H2Client {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(5 * time.second)
	conn.set_write_timeout(5 * time.second)
	mut c := &H2Client{
		conn:    conn
		encoder: http2.new_hpack_encoder()
		decoder: http2.new_hpack_decoder()
	}
	c.send_preface()!
	return c
}

fn h2_client_open_tls(addr string) !&H2Client {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { 0 })
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		read_timeout:   5 * time.second
		write_timeout:  5 * time.second
		alpn_protocols: ['h2']
	})!
	conn.dial(host, port)!
	if conn.negotiated_alpn() != 'h2' {
		return error('TLS ALPN did not negotiate h2: "${conn.negotiated_alpn()}"')
	}
	mut c := &H2Client{
		tls:     conn
		encoder: http2.new_hpack_encoder()
		decoder: http2.new_hpack_decoder()
	}
	c.send_preface()!
	return c
}

fn (mut c H2Client) send_preface() ! {
	mut pre := []u8{}
	pre << http2.client_preface.bytes()
	mut payload := []u8{}
	http2.append_settings_payload(mut payload, [
		http2.Setting{
			id:    http2.setting_initial_window_size
			value: 1 << 20
		},
	])
	http2.append_frame(mut pre, http2.frame_settings, 0, 0, payload)!
	mut update := []u8{}
	http2.append_window_update_payload(mut update, u32(1 << 30))
	http2.append_frame(mut pre, http2.frame_window_update, 0, 0, update)!
	c.write(pre)!
}

fn (mut c H2Client) close() {
	if !isnil(c.tls) {
		c.tls.close() or {}
		return
	}
	c.conn.close() or {}
}

fn (mut c H2Client) write(data []u8) ! {
	if !isnil(c.tls) {
		c.tls.write(data)!
		return
	}
	c.conn.write(data)!
}

fn (mut c H2Client) fill() ! {
	mut chunk := []u8{len: 8192}
	n := if !isnil(c.tls) {
		c.tls.read(mut chunk)!
	} else {
		c.conn.read(mut chunk)!
	}
	if n <= 0 {
		return error('connection closed')
	}
	c.buf << chunk[..n]
}

fn (mut c H2Client) read_frame() !BenchFrame {
	for {
		if c.buf.len >= http2.frame_header_size {
			hdr := http2.decode_frame_header(c.buf, http2.max_frame_size_limit)!
			total := http2.frame_header_size + hdr.length
			if c.buf.len >= total {
				payload := c.buf[http2.frame_header_size..total].clone()
				c.buf = c.buf[total..].clone()
				return BenchFrame{
					header:  hdr
					payload: payload
				}
			}
		}
		c.fill()!
	}
}

fn h2_request_headers() []http2.HeaderField {
	return [
		http2.HeaderField{
			name:  ':method'
			value: 'GET'
		},
		http2.HeaderField{
			name:  ':scheme'
			value: 'http'
		},
		http2.HeaderField{
			name:  ':path'
			value: '/hello'
		},
		http2.HeaderField{
			name:  ':authority'
			value: 'localhost'
		},
	]
}

fn (mut c H2Client) send_requests(first_sid u32, count int) ! {
	mut block := []u8{}
	c.encoder.encode(h2_request_headers(), mut block)!
	mut out := []u8{}
	for i in 0 .. count {
		sid := first_sid + u32(i * 2)
		http2.append_frame(mut out, http2.frame_headers, http2.flag_end_headers | http2.flag_end_stream,
			sid, block)!
	}
	c.write(out)!
}

fn (mut c H2Client) read_batch(first_sid u32, count int) !int {
	mut states := map[u32]&Resp{}
	mut blocks := map[u32][]u8{}
	mut got := 0
	mut body_total := 0
	for got < count {
		f := c.read_frame()!
		sid := f.header.stream_id
		if sid < first_sid || (sid - first_sid) % 2 != 0 || sid >= first_sid + u32(count * 2) {
			continue
		}
		match f.header.ftype {
			http2.frame_headers {
				mut block := blocks[sid] or { []u8{} }
				block << f.payload
				if f.header.flags & http2.flag_end_headers != 0 {
					mut fields := []http2.HeaderField{}
					c.decoder.decode(block, mut fields, 1 << 20)!
					mut status := 0
					for hf in fields {
						if hf.name == ':status' {
							status = strconv.parse_int(hf.value, 10, 32) or { 0 }
						}
					}
					mut st := states[sid] or { &Resp{} }
					st.status = status
					states[sid] = st
					blocks[sid] = []u8{}
				} else {
					blocks[sid] = block
				}
				if f.header.flags & http2.flag_end_stream != 0 {
					mut st := states[sid] or { &Resp{} }
					if st.status != 200 {
						return error('stream ${sid}: expected 200, got ${st.status}')
					}
					if !st.ended {
						st.ended = true
						got++
						body_total += st.body
					}
					states[sid] = st
				}
			}
			http2.frame_data {
				data := http2.parse_data_payload(f.payload, f.header.flags)!
				mut st := states[sid] or { &Resp{} }
				st.body += data.len
				if f.header.flags & http2.flag_end_stream != 0 && !st.ended {
					if st.status != 200 {
						return error('stream ${sid}: expected 200, got ${st.status}')
					}
					st.ended = true
					got++
					body_total += st.body
				}
				states[sid] = st
			}
			http2.frame_rst_stream {
				return error('stream ${sid} was reset')
			}
			else {}
		}
	}
	return body_total
}

fn main() {
	execute() or { panic(err) }
}

fn execute() ! {
	plain_addr := wire.free_addr()!
	mut plain_app := build_app()!
	plain_app.configure(vix.Options{
		workers: 1
		limits:  vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	})
	mut plain_done := chan string{}
	spawn run_server(mut plain_app, 'plain', plain_addr, plain_done)
	wire.wait_listening(plain_addr, 5 * time.second)!
	mut plain := h2_client_open(plain_addr)!
	for _ in 0 .. 200 {
		sid := plain.next_sid
		plain.next_sid += 2
		plain.send_requests(sid, 1)!
		plain.read_batch(sid, 1)!
	}
	mut single_rows := []i64{}
	for _ in 0 .. 2 {
		mut checksum := 0
		start := time.sys_mono_now()
		for _ in 0 .. h2_iters {
			sid := plain.next_sid
			plain.next_sid += 2
			plain.send_requests(sid, 1)!
			checksum += plain.read_batch(sid, 1)!
		}
		elapsed := time.sys_mono_now() - start
		single_rows << i64(elapsed / u64(h2_iters))
		if checksum != h2_iters * 'Hello, World!'.len {
			return error('single checksum mismatch: ${checksum}')
		}
	}
	mut mux_rows := []i64{}
	for _ in 0 .. 2 {
		mut checksum := 0
		start := time.sys_mono_now()
		for _ in 0 .. h2_batches {
			first := plain.next_sid
			plain.next_sid += u32(h2_batch * 2)
			plain.send_requests(first, h2_batch)!
			checksum += plain.read_batch(first, h2_batch)!
		}
		elapsed := time.sys_mono_now() - start
		mux_rows << i64(elapsed / u64(h2_batches * h2_batch))
		if checksum != h2_batches * h2_batch * 'Hello, World!'.len {
			return error('mux checksum mismatch: ${checksum}')
		}
	}
	plain.close()
	plain_app.stop()!
	mut plain_msg := <-plain_done
	if plain_msg != '' {
		return error('plain server: ${plain_msg}')
	}
	tls_addr := wire.free_addr()!
	mut tls_app := build_app()!
	tls_app.configure(vix.Options{
		workers: 1
		limits:  vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	})
	mut tls_done := chan string{}
	spawn run_server(mut tls_app, 'tls', tls_addr, tls_done)
	wire.wait_listening(tls_addr, 5 * time.second)!
	mut tls := h2_client_open_tls(tls_addr)!
	for _ in 0 .. 100 {
		sid := tls.next_sid
		tls.next_sid += 2
		tls.send_requests(sid, 1)!
		tls.read_batch(sid, 1)!
	}
	mut tls_rows := []i64{}
	for _ in 0 .. 2 {
		mut checksum := 0
		start := time.sys_mono_now()
		for _ in 0 .. 500 {
			sid := tls.next_sid
			tls.next_sid += 2
			tls.send_requests(sid, 1)!
			checksum += tls.read_batch(sid, 1)!
		}
		elapsed := time.sys_mono_now() - start
		tls_rows << i64(elapsed / 500)
		if checksum != 500 * 'Hello, World!'.len {
			return error('tls checksum mismatch: ${checksum}')
		}
	}
	tls.close()
	tls_app.stop()!
	mut tls_msg := <-tls_done
	if tls_msg != '' {
		return error('tls server: ${tls_msg}')
	}
	println('http2 end-to-end over loopback, second pass')
	println('h2c single       ${single_rows[1]:7d} ns/op  ${1_000_000_000 / single_rows[1]:7d} req/s')
	println('h2c multiplexed  ${mux_rows[1]:7d} ns/op  ${1_000_000_000 / mux_rows[1]:7d} req/s  (${h2_batch} streams)')
	println('tls h2 single    ${tls_rows[1]:7d} ns/op  ${1_000_000_000 / tls_rows[1]:7d} req/s')
}

fn run_server(mut app vix.App, kind string, addr string, done chan string) {
	mut message := ''
	if kind == 'tls' {
		app.run(http2.new(http2.Options{
			listen: wire.listen(addr)
			tls:    socket_server.TlsConfig{
				cert: 'socket_server/testdata/tls_cert.pem'
				key:  'socket_server/testdata/tls_key.pem'
			}
		})) or { message = err.msg() }
	} else {
		app.run(http2.new(http2.Options{
			listen: wire.listen(addr)
		})) or { message = err.msg() }
	}
	done <- message
}
