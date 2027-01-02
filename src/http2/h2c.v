module http2

import strings
import vix.socket_server

fn base64url_value(c u8) int {
	if c >= `A` && c <= `Z` {
		return int(c - `A`)
	}
	if c >= `a` && c <= `z` {
		return int(c - `a`) + 26
	}
	if c >= `0` && c <= `9` {
		return int(c - `0`) + 52
	}
	if c == `-` {
		return 62
	}
	if c == `_` {
		return 63
	}
	return -1
}

// decode_base64url decodes the unpadded base64url payload of HTTP2-Settings.
fn decode_base64url(value string) ![]u8 {
	if value == '' {
		return []u8{}
	}
	if value.len % 4 == 1 {
		return error('http2: invalid base64url length')
	}
	mut out := []u8{cap: value.len * 3 / 4 + 2}
	mut acc := u32(0)
	mut bits := 0
	for i in 0 .. value.len {
		v := base64url_value(value[i])
		if v < 0 {
			return error('http2: invalid base64url character')
		}
		acc = (acc << 6) | u32(v)
		bits += 6
		if bits >= 8 {
			bits -= 8
			out << u8((acc >> bits) & 0xff)
		}
	}
	if bits > 0 && (acc & ((u32(1) << bits) - 1)) != 0 {
		return error('http2: non-zero base64url padding bits')
	}
	return out
}

fn decode_h2c_settings(value string) ![]u8 {
	payload := decode_base64url(value)!
	if payload.len % 6 != 0 {
		return error('http2: HTTP2-Settings payload is not a multiple of 6 bytes')
	}
	settings := parse_settings(payload)!
	for setting in settings {
		validate_setting(setting)!
	}
	return payload
}

fn (f Factory) upgrade_settings(value string) ![]u8 {
	return decode_h2c_settings(value)
}

fn (f Factory) upgrade_connection(worker voidptr, mut c socket_server.Connection, req socket_server.UpgradeRequest) !socket_server.Protocol {
	mut w := unsafe { &H2Worker(worker) }
	return new_h2_upgrade_connection(w, mut c, req)
}

// filter_upgrade_headers removes HTTP/1 connection-specific fields and replaces
// the framing headers with a canonical Content-Length for the buffered upgrade
// request body. The result is the raw header block of HTTP/2 stream 1.
fn filter_upgrade_headers(raw []u8, body_len int, has_body bool) ([]u8, int) {
	mut out := []u8{}
	mut count := 0
	mut at := 0
	for at < raw.len {
		mut end := at
		for end < raw.len && raw[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > at && raw[line_end - 1] == `\r` {
			line_end--
		}
		if line_end > at {
			mut colon := at
			for colon < line_end && raw[colon] != `:` {
				colon++
			}
			if colon > at && colon < line_end {
				name := raw[at..colon].bytestr()
				skip := strings.equal_fold(name, 'connection')
					|| strings.equal_fold(name, 'upgrade')
					|| strings.equal_fold(name, 'http2-settings')
					|| strings.equal_fold(name, 'keep-alive')
					|| strings.equal_fold(name, 'proxy-connection')
					|| strings.equal_fold(name, 'transfer-encoding')
					|| strings.equal_fold(name, 'content-length')
				if !skip {
					out << raw[at..line_end]
					out << `\r`
					out << `\n`
					count++
				}
			}
		}
		at = if end < raw.len { end + 1 } else { raw.len }
	}
	if has_body {
		out << 'Content-Length: '.bytes()
		out << body_len.str().bytes()
		out << `\r`
		out << `\n`
		count++
	}
	return out, count
}

fn new_h2_upgrade_connection(worker &H2Worker, mut c socket_server.Connection, req socket_server.UpgradeRequest) !socket_server.Protocol {
	mut h := new_h2_state(worker, mut c)!
	if !h.queue_initial_settings() {
		return error('http2: cannot queue initial settings')
	}
	settings := parse_settings(req.settings)!
	for setting in settings {
		validate_setting(setting)!
	}
	h.mu.lock()
	if !h.apply_peer_settings_locked(settings) {
		h.mu.unlock()
		return error('http2: upgrade settings overflow a stream window')
	}
	h.last_stream_id = 1
	headers, header_count := filter_upgrade_headers(req.headers, req.body.len, req.has_body)
	head := RequestHead{
		method:             req.method.bytes()
		path:               req.path.bytes()
		query:              req.query.bytes()
		headers:            headers
		header_count:       header_count
		content_length:     i64(req.body.len)
		has_content_length: req.has_body
	}
	mut stream := h.start_stream_locked(1, head, true, req.body) or {
		h.mu.unlock()
		return error('http2: cannot create the upgrade stream')
	}
	h.mu.unlock()
	h.schedule_stream(stream)
	return h
}
