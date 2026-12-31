module http1

import strings
import hub
import vix
import vix.socket_server

// header_values returns every value of the header `name` in a raw HTTP/1 header
// block, in wire order. The parser has already validated the block shape.
fn header_values(headers []u8, name string) []string {
	mut out := []string{}
	mut at := 0
	for at < headers.len {
		mut end := at
		for end < headers.len && headers[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > at && headers[line_end - 1] == `\r` {
			line_end--
		}
		if line_end > at {
			line := headers[at..line_end].bytestr()
			if colon := line.index(':') {
				if colon > 0 && strings.equal_fold(line[..colon].trim_space(), name) {
					out << line[colon + 1..].trim_space()
				}
			}
		}
		at = if end < headers.len { end + 1 } else { headers.len }
	}
	return out
}

// header_tokens reports whether any value of `name` contains `token` as a
// comma-separated, case-insensitive token.
fn header_tokens(headers []u8, name string, token string) bool {
	for value in header_values(headers, name) {
		for part in value.split(',') {
			if strings.equal_fold(part.trim_space(), token) {
				return true
			}
		}
	}
	return false
}

// try_h2c upgrades a completed HTTP/1.1 request to HTTP/2 when it asks for h2c,
// the connection has an installed protocol upgrader and the upgrade headers are
// valid. It answers 101 and hands the connection to the new protocol; on a
// malformed upgrade it answers 400 and closes. A request that does not ask for
// h2c returns false and continues as ordinary HTTP/1.
fn (mut s Conn) try_h2c(mut c socket_server.Connection, mut h hub.Hub, consumed int) bool {
	headers := s.st.raw.headers
	if !header_tokens(headers, 'upgrade', 'h2c') {
		return false
	}
	if !c.has_upgrader() {
		// A server that has no HTTP/2 upgrader ignores Upgrade and serves the
		// request as HTTP/1.1, as RFC 7230 permits.
		return false
	}
	if !header_tokens(headers, 'connection', 'upgrade')
		|| !header_tokens(headers, 'connection', 'http2-settings') {
		s.error(mut c, mut h, vix.fail(
			status:  400
			code:    'bad_request'
			message: 'the h2c upgrade requires Connection: Upgrade, HTTP2-Settings'
		))
		return true
	}
	settings_values := header_values(headers, 'http2-settings')
	if settings_values.len != 1 {
		s.error(mut c, mut h, vix.fail(
			status:  400
			code:    'bad_request'
			message: 'the h2c upgrade requires exactly one HTTP2-Settings header'
		))
		return true
	}
	settings_payload := c.upgrader_settings(settings_values[0]) or {
		s.error(mut c, mut h, vix.fail(
			status:  400
			code:    'bad_request'
			message: 'the HTTP2-Settings header is malformed'
		))
		return true
	}
	mut body := []u8{}
	match s.st.raw.source {
		vix.Buffered {
			body = s.st.raw.source.data.clone()
		}
		else {}
	}
	req := socket_server.UpgradeRequest{
		method:       s.st.raw.method.bytestr()
		path:         s.st.raw.path.bytestr()
		query:        s.st.raw.query.bytestr()
		headers:      s.st.raw.headers.clone()
		header_count: s.st.raw.header_count
		body:         body
		has_body:     body.len > 0
		settings:     settings_payload
	}
	// The HTTP/1 request bytes are consumed; any bytes after it belong to the
	// HTTP/2 connection preface the client sends after the 101.
	remaining := c.filled - consumed
	if remaining > 0 {
		unsafe { vmemmove(&c.read[0], &c.read[consumed], remaining) }
	}
	c.filled = remaining
	s.ctx.clear_after_response()
	clear_raw_views(mut s.st.raw)
	s.scan = new_head_scan()
	s.chunk = Chunked{}
	s.chunk_ready = false
	s.head_done = false
	s.continue_sent = false
	c.acquire_out()
	c.out << 'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n'.bytes()
	c.upgrade_protocol(mut h, req) or {
		c.closing = true
		c.finish(mut h)
		return true
	}
	return true
}
