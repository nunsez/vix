module http2

// Frame type codes (RFC 9113 Section 6).
pub const frame_data = u8(0x0)
pub const frame_headers = u8(0x1)
pub const frame_priority = u8(0x2)
pub const frame_rst_stream = u8(0x3)
pub const frame_settings = u8(0x4)
pub const frame_push_promise = u8(0x5)
pub const frame_ping = u8(0x6)
pub const frame_goaway = u8(0x7)
pub const frame_window_update = u8(0x8)
pub const frame_continuation = u8(0x9)

// Frame flag masks.
pub const flag_end_stream = u8(0x1)
pub const flag_ack = u8(0x1)
pub const flag_end_headers = u8(0x4)
pub const flag_padded = u8(0x8)
pub const flag_priority = u8(0x20)

// Settings identifiers (RFC 9113 Section 6.5.2).
pub const setting_header_table_size = u16(0x1)
pub const setting_enable_push = u16(0x2)
pub const setting_max_concurrent_streams = u16(0x3)
pub const setting_initial_window_size = u16(0x4)
pub const setting_max_frame_size = u16(0x5)
pub const setting_max_header_list_size = u16(0x6)

// Error codes (RFC 9113 Section 7).
pub const code_no_error = u32(0x0)
pub const code_protocol_error = u32(0x1)
pub const code_internal_error = u32(0x2)
pub const code_flow_control_error = u32(0x3)
pub const code_settings_timeout = u32(0x4)
pub const code_stream_closed = u32(0x5)
pub const code_frame_size_error = u32(0x6)
pub const code_refused_stream = u32(0x7)
pub const code_cancel = u32(0x8)
pub const code_compression_error = u32(0x9)
pub const code_connect_error = u32(0xa)
pub const code_enhance_your_calm = u32(0xb)
pub const code_inadequate_security = u32(0xc)
pub const code_http_1_1_required = u32(0xd)

pub const frame_header_size = 9
pub const default_max_frame_size = 16384
pub const max_frame_size_limit = 16777215
pub const default_initial_window_size = 65535
pub const max_window_size = 2147483647
pub const max_stream_id = u32(0x7fffffff)

// client_preface is the fixed 24-byte preface every HTTP/2 client sends.
pub const client_preface = 'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'

// FrameHeader is the decoded 9-byte frame header.
pub struct FrameHeader {
pub:
	length    int
	ftype     u8
	flags     u8
	stream_id u32
}

// Setting is one SETTINGS identifier/value pair.
pub struct Setting {
pub:
	id    u16
	value u32
}

// GoAway is a decoded GOAWAY payload.
pub struct GoAway {
pub:
	last_stream_id u32
	error_code     u32
	debug_data     []u8
}

// Priority is a decoded stream dependency.
pub struct Priority {
pub:
	exclusive  bool
	dependency u32
	weight     int
}

// HeadersPayload is the parsed HEADERS frame payload: its optional priority
// fields and the header block fragment without padding.
pub struct HeadersPayload {
pub:
	has_priority bool
	exclusive    bool
	dependency   u32
	weight       int
	fragment     []u8
}

// PushPromisePayload is the parsed PUSH_PROMISE payload.
pub struct PushPromisePayload {
pub:
	promised_stream_id u32
	fragment           []u8
}

fn read_u16_be(buf []u8, at int) u16 {
	return (u16(buf[at]) << 8) | u16(buf[at + 1])
}

fn read_u32_be(buf []u8, at int) u32 {
	return (u32(buf[at]) << 24) | (u32(buf[at + 1]) << 16) | (u32(buf[at + 2]) << 8) | u32(buf[at + 3])
}

fn append_u16_be(mut out []u8, v u16) {
	out << u8((v >> 8) & 0xff)
	out << u8(v & 0xff)
}

fn append_u32_be(mut out []u8, v u32) {
	out << u8((v >> 24) & 0xff)
	out << u8((v >> 16) & 0xff)
	out << u8((v >> 8) & 0xff)
	out << u8(v & 0xff)
}

// decode_frame_header parses the 9-byte header and enforces the local maximum
// frame size. It does not validate type-specific stream-id or length rules;
// call validate_frame_header for those.
pub fn decode_frame_header(buf []u8, max_frame_size int) !FrameHeader {
	if buf.len < frame_header_size {
		return h2_error(code_frame_size_error, 0, 'http2: truncated frame header')
	}
	length := (int(buf[0]) << 16) | (int(buf[1]) << 8) | int(buf[2])
	if length > max_frame_size {
		return h2_error(code_frame_size_error, 0, 'http2: frame length ${length} exceeds ${max_frame_size}')
	}
	stream_id := read_u32_be(buf, 5) & max_stream_id
	return FrameHeader{
		length:    length
		ftype:     buf[3]
		flags:     buf[4]
		stream_id: stream_id
	}
}

// validate_frame_header checks the stream-id and fixed payload length rules
// that depend only on the frame type and flags.
pub fn validate_frame_header(h FrameHeader) ! {
	match h.ftype {
		frame_data, frame_headers, frame_push_promise, frame_continuation {
			if h.stream_id == 0 {
				return h2_error(code_protocol_error, 0, 'http2: frame type ${h.ftype} requires a stream id')
			}
		}
		frame_settings {
			if h.stream_id != 0 {
				return h2_error(code_protocol_error, 0, 'http2: SETTINGS must use stream 0')
			}
			if h.length % 6 != 0 {
				return h2_error(code_frame_size_error, 0, 'http2: SETTINGS length must be a multiple of 6')
			}
			if h.flags & flag_ack != 0 && h.length != 0 {
				return h2_error(code_frame_size_error, 0, 'http2: SETTINGS ACK must be empty')
			}
		}
		frame_ping {
			if h.stream_id != 0 {
				return h2_error(code_protocol_error, 0, 'http2: PING must use stream 0')
			}
			if h.length != 8 {
				return h2_error(code_frame_size_error, 0, 'http2: PING length must be 8')
			}
		}
		frame_goaway {
			if h.stream_id != 0 {
				return h2_error(code_protocol_error, 0, 'http2: GOAWAY must use stream 0')
			}
			if h.length < 8 {
				return h2_error(code_frame_size_error, 0, 'http2: GOAWAY length must be at least 8')
			}
		}
		frame_window_update {
			if h.length != 4 {
				return h2_error(code_frame_size_error, 0, 'http2: WINDOW_UPDATE length must be 4')
			}
		}
		frame_priority {
			if h.stream_id == 0 {
				return h2_error(code_protocol_error, 0, 'http2: PRIORITY requires a stream id')
			}
			if h.length != 5 {
				return h2_error(code_frame_size_error, 0, 'http2: PRIORITY length must be 5')
			}
		}
		frame_rst_stream {
			if h.stream_id == 0 {
				return h2_error(code_protocol_error, 0, 'http2: RST_STREAM requires a stream id')
			}
			if h.length != 4 {
				return h2_error(code_frame_size_error, 0, 'http2: RST_STREAM length must be 4')
			}
		}
		else {
			// Unknown frame types are ignored; DATA, HEADERS, CONTINUATION and
			// PUSH_PROMISE have variable payloads checked by their parsers.
		}
	}
}

// append_frame_header appends a 9-byte frame header.
pub fn append_frame_header(mut out []u8, length int, ftype u8, flags u8, stream_id u32) ! {
	if length < 0 || length > max_frame_size_limit {
		return error('http2: frame payload length ${length} is out of range')
	}
	if stream_id > max_stream_id {
		return error('http2: stream id ${stream_id} is out of range')
	}
	out << u8((length >> 16) & 0xff)
	out << u8((length >> 8) & 0xff)
	out << u8(length & 0xff)
	out << ftype
	out << flags
	append_u32_be(mut out, stream_id)
}

// append_frame appends one complete frame.
pub fn append_frame(mut out []u8, ftype u8, flags u8, stream_id u32, payload []u8) ! {
	append_frame_header(mut out, payload.len, ftype, flags, stream_id)!
	out << payload
}

// parse_settings decodes a SETTINGS payload without validating the values.
pub fn parse_settings(payload []u8) ![]Setting {
	if payload.len % 6 != 0 {
		return h2_error(code_frame_size_error, 0, 'http2: SETTINGS length must be a multiple of 6')
	}
	mut settings := []Setting{cap: payload.len / 6}
	mut at := 0
	for at < payload.len {
		settings << Setting{
			id:    read_u16_be(payload, at)
			value: read_u32_be(payload, at + 2)
		}
		at += 6
	}
	return settings
}

// validate_setting checks one peer setting value against the protocol bounds.
pub fn validate_setting(s Setting) ! {
	match s.id {
		setting_enable_push {
			if s.value > 1 {
				return h2_error(code_protocol_error, 0, 'http2: SETTINGS_ENABLE_PUSH must be 0 or 1')
			}
		}
		setting_initial_window_size {
			if s.value > max_window_size {
				return h2_error(code_flow_control_error, 0, 'http2: SETTINGS_INITIAL_WINDOW_SIZE is too large')
			}
		}
		setting_max_frame_size {
			if s.value < u32(default_max_frame_size) || s.value > u32(max_frame_size_limit) {
				return h2_error(code_protocol_error, 0, 'http2: SETTINGS_MAX_FRAME_SIZE is out of range')
			}
		}
		else {}
	}
}

// append_settings_payload appends the 6-byte setting pairs.
pub fn append_settings_payload(mut out []u8, settings []Setting) {
	for s in settings {
		append_u16_be(mut out, s.id)
		append_u32_be(mut out, s.value)
	}
}

// parse_ping decodes an 8-byte PING payload.
pub fn parse_ping(payload []u8) ![8]u8 {
	if payload.len != 8 {
		return h2_error(code_frame_size_error, 0, 'http2: PING length must be 8')
	}
	mut data := [8]u8{}
	for i in 0 .. 8 {
		data[i] = payload[i]
	}
	return data
}

// parse_goaway decodes a GOAWAY payload.
pub fn parse_goaway(payload []u8) !GoAway {
	if payload.len < 8 {
		return h2_error(code_frame_size_error, 0, 'http2: GOAWAY length must be at least 8')
	}
	return GoAway{
		last_stream_id: read_u32_be(payload, 0) & max_stream_id
		error_code:     read_u32_be(payload, 4)
		debug_data:     payload[8..]
	}
}

// append_goaway_payload appends the GOAWAY fixed fields and debug data.
pub fn append_goaway_payload(mut out []u8, last_stream_id u32, error_code u32, debug_data []u8) {
	append_u32_be(mut out, last_stream_id & max_stream_id)
	append_u32_be(mut out, error_code)
	out << debug_data
}

// parse_rst_stream decodes the RST_STREAM error code.
pub fn parse_rst_stream(payload []u8) !u32 {
	if payload.len != 4 {
		return h2_error(code_frame_size_error, 0, 'http2: RST_STREAM length must be 4')
	}
	return read_u32_be(payload, 0)
}

// append_rst_stream_payload appends the RST_STREAM error code.
pub fn append_rst_stream_payload(mut out []u8, error_code u32) {
	append_u32_be(mut out, error_code)
}

// parse_window_update decodes the 31-bit window increment. An increment of zero
// is returned to the caller, which decides whether it is a stream or connection
// error based on the frame's stream id.
pub fn parse_window_update(payload []u8) !u32 {
	if payload.len != 4 {
		return h2_error(code_frame_size_error, 0, 'http2: WINDOW_UPDATE length must be 4')
	}
	return read_u32_be(payload, 0) & max_stream_id
}

// append_window_update_payload appends a 31-bit window increment.
pub fn append_window_update_payload(mut out []u8, increment u32) {
	append_u32_be(mut out, increment & max_stream_id)
}

fn append_window_update_frame(mut out []u8, stream_id u32, increment u32) ! {
	append_frame_header(mut out, 4, frame_window_update, 0, stream_id)!
	append_u32_be(mut out, increment & max_stream_id)
}

fn parse_priority_bytes(payload []u8, at int) Priority {
	raw := read_u32_be(payload, at)
	return Priority{
		exclusive:  (payload[at] & 0x80) != 0
		dependency: raw & max_stream_id
		weight:     int(payload[at + 4]) + 1
	}
}

// parse_priority_payload decodes a PRIORITY frame payload.
pub fn parse_priority_payload(payload []u8) !Priority {
	if payload.len != 5 {
		return h2_error(code_frame_size_error, 0, 'http2: PRIORITY length must be 5')
	}
	return parse_priority_bytes(payload, 0)
}

// parse_data_payload returns the DATA fragment without padding.
pub fn parse_data_payload(payload []u8, flags u8) ![]u8 {
	if flags & flag_padded == 0 {
		return payload
	}
	if payload.len == 0 {
		return h2_error(code_protocol_error, 0, 'http2: padded DATA frame is empty')
	}
	pad := int(payload[0])
	if pad >= payload.len {
		return h2_error(code_protocol_error, 0, 'http2: DATA padding exceeds payload')
	}
	return payload[1..payload.len - pad]
}

// parse_headers_payload decodes padding and priority fields and returns the
// header block fragment.
pub fn parse_headers_payload(payload []u8, flags u8) !HeadersPayload {
	mut at := 0
	mut pad := 0
	if flags & flag_padded != 0 {
		if payload.len == 0 {
			return h2_error(code_protocol_error, 0, 'http2: padded HEADERS frame is empty')
		}
		pad = int(payload[0])
		at = 1
	}
	mut has_priority := false
	mut exclusive := false
	mut dependency := u32(0)
	mut weight := 0
	if flags & flag_priority != 0 {
		if payload.len - at < 5 {
			return h2_error(code_frame_size_error, 0, 'http2: HEADERS priority fields are truncated')
		}
		p := parse_priority_bytes(payload, at)
		has_priority = true
		exclusive = p.exclusive
		dependency = p.dependency
		weight = p.weight
		at += 5
	}
	if pad > payload.len - at {
		return h2_error(code_protocol_error, 0, 'http2: HEADERS padding exceeds payload')
	}
	return HeadersPayload{
		has_priority: has_priority
		exclusive:    exclusive
		dependency:   dependency
		weight:       weight
		fragment:     payload[at..payload.len - pad]
	}
}

// parse_push_promise_payload decodes padding and the promised stream id.
pub fn parse_push_promise_payload(payload []u8, flags u8) !PushPromisePayload {
	mut at := 0
	mut pad := 0
	if flags & flag_padded != 0 {
		if payload.len == 0 {
			return h2_error(code_protocol_error, 0, 'http2: padded PUSH_PROMISE frame is empty')
		}
		pad = int(payload[0])
		at = 1
	}
	if payload.len - at < 4 {
		return h2_error(code_frame_size_error, 0, 'http2: PUSH_PROMISE promised stream id is truncated')
	}
	promised := read_u32_be(payload, at) & max_stream_id
	at += 4
	if pad > payload.len - at {
		return h2_error(code_protocol_error, 0, 'http2: PUSH_PROMISE padding exceeds payload')
	}
	return PushPromisePayload{
		promised_stream_id: promised
		fragment:           payload[at..payload.len - pad]
	}
}
