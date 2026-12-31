module http2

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
	if value.len == 0 {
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

fn new_h2_upgrade_connection(worker &H2Worker, mut c socket_server.Connection, req socket_server.UpgradeRequest) !socket_server.Protocol {
	mut h := new_h2_state(worker, mut c)!
	h.queue_initial_settings()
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
	head := RequestHead{
		method:             req.method.bytes()
		path:               req.path.bytes()
		query:              req.query.bytes()
		headers:            req.headers
		header_count:       req.header_count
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
