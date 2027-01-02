module http2

fn test_frame_header_round_trip() ! {
	mut out := []u8{}
	append_frame(mut out, frame_data, flag_end_stream, 7, 'abc'.bytes())!
	assert out.len == 12
	h := decode_frame_header(out, default_max_frame_size)!
	assert h.length == 3
	assert h.ftype == frame_data
	assert h.flags == flag_end_stream
	assert h.stream_id == 7
	validate_frame_header(h)!
}

fn test_frame_header_rejects_bad_length_and_truncation() {
	if _ := decode_frame_header([u8(0), 0, 1], default_max_frame_size) {
		assert false
	} else {
		assert err.code() == int(code_frame_size_error)
	}
	mut out := []u8{}
	append_frame_header(mut out, default_max_frame_size + 1, frame_data, 0, 1) or {}
	bad := [u8(0x00), 0x40, 0x01, frame_data, 0, 0, 0, 0, 1]!
	if _ := decode_frame_header(bad, default_max_frame_size) {
		assert false
	} else {
		assert err.code() == int(code_frame_size_error)
	}
}

fn test_settings_ping_goaway_rst_and_window_codec() ! {
	mut out := []u8{}
	settings := [
		Setting{ id: setting_header_table_size, value: 8192 },
		Setting{ id: setting_max_frame_size, value: 32768 },
	]!
	append_settings_payload(mut out, settings)
	assert out.len == 12
	parsed := parse_settings(out)!
	assert parsed.len == 2
	assert parsed[0].id == setting_header_table_size && parsed[0].value == 8192
	assert parsed[1].id == setting_max_frame_size && parsed[1].value == 32768
	validate_setting(parsed[0])!
	validate_setting(parsed[1])!
	if _ := validate_setting(Setting{ id: setting_initial_window_size, value: max_window_size + 1 }) {
		assert false
	} else {
		assert err.code() == int(code_flow_control_error)
	}
	if _ := validate_setting(Setting{ id: setting_max_frame_size, value: 100 }) {
		assert false
	} else {
		assert err.code() == int(code_protocol_error)
	}

	ping := parse_ping('12345678'.bytes())!
	assert ping[0] == `1` && ping[7] == `8`

	mut gobuf := []u8{}
	append_goaway_payload(mut gobuf, 123, code_protocol_error, 'oops'.bytes())
	ga := parse_goaway(gobuf)!
	assert ga.last_stream_id == 123
	assert ga.error_code == code_protocol_error
	assert ga.debug_data == 'oops'.bytes()

	mut rst := []u8{}
	append_rst_stream_payload(mut rst, code_cancel)
	assert parse_rst_stream(rst)! == code_cancel

	mut wu := []u8{}
	append_window_update_payload(mut wu, 4096)
	assert parse_window_update(wu)! == 4096
	// Reserved bit is masked off; a zero increment is returned to the caller.
	assert parse_window_update([u8(0x80), 0, 0, 0])! == 0

	mut pr := []u8{cap: 5}
	pr << u8(0x80)
	pr << u8(0)
	pr << u8(0)
	pr << u8(7)
	pr << u8(15)
	prio := parse_priority_payload(pr)!
	assert prio.exclusive && prio.dependency == 7 && prio.weight == 16
}

fn test_data_and_headers_padding_and_priority_codec() ! {
	data := parse_data_payload([u8(2), `a`, `b`, 0, 0], flag_padded)!
	assert data == 'ab'.bytes()
	if _ := parse_data_payload([u8(4), `a`, `b`, 0], flag_padded) {
		assert false
	} else {
		assert err.code() == int(code_protocol_error)
	}

	// Padded HEADERS with priority: pad length 1, dependency 3 with exclusive,
	// weight 9 (wire 8), fragment "xyz", then one padding byte.
	mut hp := []u8{cap: 12}
	hp << u8(1)
	hp << u8(0x80)
	hp << u8(0)
	hp << u8(0)
	hp << u8(3)
	hp << u8(8)
	hp << `x`
	hp << `y`
	hp << `z`
	hp << u8(0)
	h := parse_headers_payload(hp, flag_padded | flag_priority)!
	assert h.has_priority && h.exclusive && h.dependency == 3 && h.weight == 9
	assert h.fragment == 'xyz'.bytes()
	if _ := parse_headers_payload([u8(5), `a`], flag_padded) {
		assert false
	} else {
		assert err.code() == int(code_protocol_error)
	}

	mut pp := []u8{cap: 8}
	pp << u8(1)
	pp << u8(0)
	pp << u8(0)
	pp << u8(0)
	pp << u8(2)
	pp << `f`
	pp << u8(0)
	parsed_pp := parse_push_promise_payload(pp, flag_padded)!
	assert parsed_pp.promised_stream_id == 2
	assert parsed_pp.fragment == 'f'.bytes()
}

fn test_frame_header_validation_rejects_wrong_stream_and_length() {
	h := FrameHeader{
		length:    0
		ftype:     frame_settings
		flags:     0
		stream_id: 1
	}
	if _ := validate_frame_header(h) {
		assert false
	} else {
		assert err.code() == int(code_protocol_error)
	}
	bad_ping := FrameHeader{
		length:    4
		ftype:     frame_ping
		flags:     0
		stream_id: 0
	}
	if _ := validate_frame_header(bad_ping) {
		assert false
	} else {
		assert err.code() == int(code_frame_size_error)
	}
}
