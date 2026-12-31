module wire

import net
import strconv
import strings
import time
import vix.socket_server

// content_length_name is the header the client frames a response by.
const content_length_name = 'content-length:'

// Conn is one keep-alive HTTP/1.1 connection with reused buffers, so a benchmark
// measures the server instead of its own client. The request, the read scratch and
// the accumulated response keep their capacity across requests, and a response is
// consumed by its declared length instead of being copied into a string.
pub struct Conn {
mut:
	conn    net.TcpConn
	request strings.Builder
	scratch []u8
	reply   []u8
}

// Reply is the part of a response a benchmark checks: the status code and the
// number of body bytes the head declared and the read delivered.
pub struct Reply {
pub:
	status   int
	body_len int
}

// listen parses a host:port benchmark address into a socket_server listener list.
pub fn listen(addr string) []socket_server.Address {
	host := addr.all_before_last(':')
	port := int(strconv.parse_int(addr.all_after_last(':'), 10, 32) or { 0 })
	return [socket_server.tcp(host, port)]
}

// dial opens a keep-alive connection to `addr` and bounds every read and write by
// `timeout`, so a stalled server fails a benchmark instead of hanging it.
pub fn dial(addr string, timeout time.Duration) !&Conn {
	mut conn := net.dial_tcp(addr)!
	conn.set_read_timeout(timeout)
	conn.set_write_timeout(timeout)
	return &Conn{
		conn:    conn
		request: strings.new_builder(128)
		scratch: []u8{len: 4096}
		reply:   []u8{cap: 4096}
	}
}

// send writes one request with a `Host` header without reading its response, so
// a benchmark can keep several responses in flight at once.
pub fn (mut c Conn) send(method string, target string) ! {
	c.request.clear()
	c.request.write_string(method)
	c.request.write_u8(` `)
	c.request.write_string(target)
	c.request.write_string(' HTTP/1.1\r\nHost: localhost\r\n\r\n')
	c.conn.write(c.request)!
}

// read_reply reads one complete response previously requested with `send`. The
// response must carry a `Content-Length`; a body framed any other way is an
// error, because the connection could not be reused for the next request.
pub fn (mut c Conn) read_reply() !Reply {
	c.reply.clear()
	mut head_end := -1
	mut total := -1
	mut scan_from := 0
	for {
		if head_end < 0 {
			head_end = find_head_end(c.reply, scan_from)
			if head_end >= 0 {
				total = head_end + 4 + content_length(c.reply, 0, head_end)!
			}
		}
		if total >= 0 && c.reply.len >= total {
			break
		}
		scan_from = if c.reply.len > 3 { c.reply.len - 3 } else { 0 }
		n := c.conn.read(mut c.scratch)!
		if n <= 0 {
			return error('the connection closed before the response was complete')
		}
		c.reply << c.scratch[..n]
	}
	return Reply{
		status:   status_at(c.reply, 0)
		body_len: total - head_end - 4
	}
}

// do sends one request and reads its response, the keep-alive round trip a
// latency benchmark uses.
pub fn (mut c Conn) do(method string, target string) !Reply {
	c.send(method, target)!
	return c.read_reply()!
}

// do_raw writes one prebuilt request and reads its response. The caller keeps
// ownership of the request bytes, so a benchmark can reuse a large POST body
// without rebuilding the head on every iteration.
pub fn (mut c Conn) do_raw(request []u8) !Reply {
	c.conn.write(request)!
	return c.read_reply()!
}

// do_batch writes `count` identical requests in one go and reads the same number
// of responses, so a benchmark measures a pipelined server instead of the round
// trip. Every response must be a 200 with a Content-Length, and the returned value
// is the sum of the body lengths.
pub fn (mut c Conn) do_batch(method string, target string, count int) !int {
	c.request.clear()
	for _ in 0 .. count {
		c.request.write_string(method)
		c.request.write_u8(` `)
		c.request.write_string(target)
		c.request.write_string(' HTTP/1.1\r\nHost: localhost\r\n\r\n')
	}
	c.conn.write(c.request)!
	c.reply.clear()
	mut pos := 0
	mut body_total := 0
	for _ in 0 .. count {
		mut head_end := -1
		mut total := -1
		mut scan_from := pos
		for {
			if head_end < 0 {
				head_end = find_head_end(c.reply, scan_from)
				if head_end >= 0 {
					status := status_at(c.reply, pos)
					if status != 200 {
						return error('expected 200, got ${status}')
					}
					total = head_end + 4 + content_length(c.reply, pos, head_end)!
				}
			}
			if total >= 0 && c.reply.len >= total {
				break
			}
			scan_from = if c.reply.len > pos + 3 { c.reply.len - 3 } else { pos }
			n := c.conn.read(mut c.scratch)!
			if n <= 0 {
				return error('the connection closed before the batch was complete')
			}
			c.reply << c.scratch[..n]
		}
		body_total += total - head_end - 4
		pos = total
	}
	return body_total
}

// close closes the connection.
pub fn (mut c Conn) close() ! {
	c.conn.close()!
}

// free_addr returns a `host:port` that was free a moment ago. The server has to be
// started with a concrete port because the transport cannot report the one it
// bound when asked for zero, so a taken port is retried by the caller.
pub fn free_addr() !string {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := listener.addr()!
	listener.close()!
	return addr.str()
}

// wait_listening polls `addr` until it accepts a connection, or returns an error
// after `timeout`.
pub fn wait_listening(addr string, timeout time.Duration) ! {
	start := time.sys_mono_now()
	for time.sys_mono_now() - start < u64(timeout) {
		mut conn := net.dial_tcp(addr) or {
			time.sleep(5 * time.millisecond)
			continue
		}
		conn.close()!
		return
	}
	return error('${addr} did not accept a connection within ${timeout}')
}

// find_head_end returns the index of the CRLFCRLF that ends a response head, or -1.
// The scan starts at `from`, so a response split over several reads is not
// rescanned from the beginning on every read.
fn find_head_end(b []u8, from int) int {
	for i := from; i + 3 < b.len; i++ {
		if b[i] == `\r` && b[i + 1] == `\n` && b[i + 2] == `\r` && b[i + 3] == `\n` {
			return i
		}
	}
	return -1
}

// status_at reads the three-digit status code of the response head starting at
// `start`. It reads the buffer by index instead of slicing it: a slice marks the
// array buffer as shared, and `array.clear()` would then drop the capacity.
fn status_at(b []u8, start int) int {
	if b.len < start + 12 {
		return 0
	}
	return int(b[start + 9] - `0`) * 100 + int(b[start + 10] - `0`) * 10 + int(b[start + 11] - `0`)
}

// content_length returns the value of the `Content-Length` line of the response
// head that occupies `head[start..end]`. The header is mandatory here: the client
// never reads to EOF, because the server keeps the connection alive.
fn content_length(head []u8, start int, end int) !int {
	mut line_start := start
	for line_start < end {
		mut line_end := line_start
		for line_end < end && head[line_end] != `\r` {
			line_end++
		}
		if starts_with_ci(head, line_start, content_length_name) {
			mut i := line_start + content_length_name.len
			for i < line_end && head[i] == ` ` {
				i++
			}
			mut value := 0
			mut digits := 0
			for i < line_end && head[i] >= `0` && head[i] <= `9` {
				value = value * 10 + int(head[i] - `0`)
				digits++
				i++
			}
			if digits == 0 {
				return error('the Content-Length value is empty')
			}
			return value
		}
		line_start = line_end + 2
	}
	return error('the response has no Content-Length')
}

// starts_with_ci reports whether `b` carries `s` at `at`, ignoring ASCII case.
fn starts_with_ci(b []u8, at int, s string) bool {
	if at + s.len > b.len {
		return false
	}
	for i in 0 .. s.len {
		mut left := b[at + i]
		if left >= `A` && left <= `Z` {
			left += 32
		}
		mut right := s[i]
		if right >= `A` && right <= `Z` {
			right += 32
		}
		if left != right {
			return false
		}
	}
	return true
}
