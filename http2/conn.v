module http2

import hub
import io
import os
import strconv
import strings
import sync
import time
import vix
import vix.adapter.kit
import vix.internal.bytes as vbytes
import vix.internal.http as ihttp
import vix.socket_server

const file_chunk_size = 64 * 1024
const max_header_block_slack = 4096

// H2BodyReader is the streaming request body of one HTTP/2 stream. Reads block
// on the connection condition until the connection loop appends DATA or ends the
// stream, so the handler task waits without blocking the connection loop.
struct H2BodyReader {
mut:
	stream  &H2Stream = unsafe { nil }
	timeout time.Duration
}

fn (mut r H2BodyReader) read(mut buf []u8) !int {
	if buf.len == 0 {
		return 0
	}
	mut st := r.stream
	mut s := st.state
	mut deadline := i64(0)
	if r.timeout > 0 {
		start := if st.raw.now != 0 { i64(st.raw.now) } else { i64(time.sys_mono_now()) }
		deadline = start + i64(r.timeout)
	}
	s.mu.lock()
	for {
		if s.closed || st.body_aborted || st.reset || st.local_closed {
			s.mu.unlock()
			return error('http2: stream is closed')
		}
		if st.body_offset < st.body_queue.len {
			avail := st.body_queue.len - st.body_offset
			n := if buf.len < avail { buf.len } else { avail }
			copy(mut buf, st.body_queue[st.body_offset..st.body_offset + n])
			st.body_offset += n
			st.pending_recv_credit -= i64(n)
			mut credit := i64(n)
			if st.body_offset == st.body_queue.len {
				st.body_queue.clear()
				st.body_offset = 0
				if st.pending_recv_credit > 0 {
					credit += st.pending_recv_credit
					st.pending_recv_credit = 0
				}
			}
			mut wake := false
			if !s.closed && !s.closing {
				s.replenish_locked(mut st, credit)
				wake = true
			}
			s.mu.unlock()
			if wake {
				s.wake.wake()
			}
			return n
		}
		if st.body_end {
			s.mu.unlock()
			return io.Eof{}
		}
		if deadline > 0 {
			remaining := deadline - i64(time.sys_mono_now())
			if remaining <= 0 {
				s.mu.unlock()
				return error('http2: request timeout')
			}
			_ := s.wait_locked(remaining)
		} else {
			_ := s.wait_locked(0)
		}
	}
	return 0
}

// H2StreamWriter is the io.Writer a Stream producer writes to. Every write
// becomes flow-controlled DATA frames on the stream.
struct H2StreamWriter {
mut:
	stream &H2Stream = unsafe { nil }
}

fn (mut w H2StreamWriter) write(data []u8) !int {
	if data.len == 0 {
		return 0
	}
	mut st := w.stream
	st.send_data(data, false)!
	return data.len
}

// H2Stream is one HTTP/2 stream: its request data, body queue, send window and
// response state. Streams share the connection lock; all mutable fields are
// protected by `state.mu`.
@[heap]
struct H2Stream {
mut:
	id                  u32
	state               &H2Conn = unsafe { nil }
	raw                 vix.RawRequest
	scratch_store       vix.ScratchStore
	body_reader         &H2BodyReader = unsafe { nil }
	body_queue          []u8
	body_offset         int
	body_received       i64
	pending_recv_credit i64
	data_received       i64
	expected_length     i64
	has_expected_length bool
	body_end            bool
	body_aborted        bool
	reset               bool
	closed              bool
	send_window         i64
	recv_window         i64
	write_timeout       time.Duration
	send_done           bool
	remote_closed       bool
	task_started        bool
	task_done           bool
	counted             bool
	detached            bool
	local_closed        bool
	headers_sent        bool
	data_sent           bool
	conn                &H2StreamConn = unsafe { nil }
}

// can_close reports whether a stream has finished both directions and may be
// removed from the connection. The caller holds `state.mu`.
fn (st &H2Stream) can_close() bool {
	return st.task_done && (st.send_done || st.reset) && (st.remote_closed || st.reset)
		&& (!st.detached || st.local_closed)
}

struct RequestHead {
	method             []u8
	path               []u8
	query              []u8
	headers            []u8
	header_count       int
	content_length     i64
	has_content_length bool
}

// H2Conn is the HTTP/2 connection state driven by the socket transport loop.
// The loop owns frame parsing and writes to the socket; request tasks own their
// stream request/response and hand frames to the connection through `out_pending`
// under `mu`, then wake the loop through `wake`.
@[heap]
struct H2Conn {
mut:
	worker                  &H2Worker = unsafe { nil }
	executor                vix.TaskExecutor
	scratch_pool            &ScratchPool = unsafe { nil }
	tracker                 &TaskTracker = unsafe { nil }
	opts                    Options
	app                     &vix.App = unsafe { nil }
	limits                  vix.Limits
	body_buffer_max         int
	remote_addr             string
	loop_ptr                voidptr
	wake                    socket_server.ConnectionWake
	mu                      sync.Mutex
	waiters                 []chan bool
	date                    kit.DateCache
	decoder                 HpackDecoder
	encoder                 HpackEncoder
	streams                 map[u32]&H2Stream
	pending_streams         []&H2Stream
	out_pending             []u8
	out_spare               []u8
	preface_done            bool
	initial_settings_queued bool
	// expect_continuation is the header block state while CONTINUATION frames
	// finish a HEADERS frame.
	expect_continuation bool
	cont_stream_id      u32
	cont_end_stream     bool
	cont_trailers       bool
	cont_block          []u8
	// Settings and flow-control windows.
	local_max_frame_size     int
	peer_max_frame_size      int
	local_initial_window     int
	peer_initial_window      int
	conn_send_window         i64
	conn_recv_window         i64
	max_concurrent_streams   int
	header_table_size        int
	max_header_list_size     int
	last_stream_id           u32
	last_processed_stream_id u32
	active_streams           int
	closing                  bool
	closed                   bool
	goaway_received          bool
	goaway_sent              bool
	goaway_last_stream_id    u32
}

fn new_h2_connection(worker &H2Worker, mut c socket_server.Connection) !socket_server.Protocol {
	return new_h2_state(worker, mut c)
}

fn new_h2_state(worker &H2Worker, mut c socket_server.Connection) !&H2Conn {
	opts := worker.h2_opts
	mut s := &H2Conn{
		worker:                 worker
		executor:               worker.executor
		scratch_pool:           worker.scratch_pool
		tracker:                worker.tracker
		opts:                   opts
		app:                    c.app()
		limits:                 c.limits()
		body_buffer_max:        worker.body_buffer_max
		remote_addr:            c.remote_addr().clone()
		loop_ptr:               c.loop_ptr()
		wake:                   c.wake_handle()
		local_max_frame_size:   opts.max_frame_size
		peer_max_frame_size:    default_max_frame_size
		local_initial_window:   opts.initial_window_size
		peer_initial_window:    default_initial_window_size
		conn_send_window:       default_initial_window_size
		conn_recv_window:       default_initial_window_size
		max_concurrent_streams: opts.max_concurrent_streams
		header_table_size:      opts.header_table_size
		max_header_list_size:   opts.max_header_list_size
		out_pending:            []u8{cap: 4096}
		out_spare:              []u8{cap: 4096}
	}
	s.decoder = new_hpack_decoder()
	s.decoder.set_max_table_size(s.header_table_size)
	s.encoder = new_hpack_encoder()
	return s
}

// wait_locked waits for a connection state change with `s.mu` held. It releases
// the mutex while waiting and reacquires it before returning. A positive
// timeout_ns bounds the wait without polling; zero waits until broadcast.
fn (mut s H2Conn) wait_locked(timeout_ns i64) bool {
	ch := chan bool{cap: 1}
	s.waiters << ch
	s.mu.unlock()
	mut timed_out := false
	if timeout_ns > 0 {
		timeout := time.Duration(timeout_ns)
		select {
			_ := <-ch {
				timed_out = false
			}
			timeout {
				timed_out = true
			}
		}
	} else {
		_ := <-ch
	}
	s.mu.lock()
	for i in 0 .. s.waiters.len {
		if s.waiters[i] == ch {
			s.waiters.delete(i)
			break
		}
	}
	ch.close()
	return timed_out
}

// broadcast_locked wakes every waiter. The caller holds `s.mu`.
fn (mut s H2Conn) broadcast_locked() {
	for i in 0 .. s.waiters.len {
		mut waiter := s.waiters[i]
		if !waiter.closed {
			waiter <- true
		}
	}
	s.waiters.clear()
}

// queue_frame_locked appends one frame to the connection output queue. The
// caller holds `s.mu`; a serialization failure is reported and logged instead of
// silently dropped.
fn (mut s H2Conn) queue_frame_locked(ftype u8, flags u8, stream_id u32, payload []u8) bool {
	append_frame(mut s.out_pending, ftype, flags, stream_id, payload) or {
		eprintln('vix/http2: cannot serialize frame: ${err.msg()}')
		return false
	}
	return true
}

fn (mut s H2Conn) is_closing() bool {
	s.mu.lock()
	closing := s.closing
	s.mu.unlock()
	return closing
}

fn (s &H2Conn) state_ptr() voidptr {
	return voidptr(s)
}

fn (s &H2Conn) header_block_limit() int {
	if s.max_header_list_size > 1_000_000_000 {
		return 2_000_000_000
	}
	return s.max_header_list_size * 2 + max_header_block_slack
}

fn (s &H2Conn) is_read_idle() bool {
	return true
}

fn (mut s H2Conn) on_read_idle(mut c socket_server.Connection) {
	_ = c
}

fn (mut s H2Conn) on_close(mut c socket_server.Connection) {
	_ = c
	s.mu.lock()
	s.closed = true
	s.closing = true
	for id in s.streams.keys() {
		mut st := s.streams[id] or { continue }
		if isnil(st) {
			continue
		}
		st.body_aborted = true
		st.reset = true
		st.body_end = true
	}
	s.broadcast_locked()
	s.mu.unlock()
}

// pump_out moves frames produced by request tasks into the transport output
// buffer and flushes them. It returns false when the connection was finished.
fn (mut s H2Conn) pump_out(mut c socket_server.Connection, mut h hub.Hub) bool {
	s.mu.lock()
	mut pending := unsafe { s.out_pending }
	s.out_pending = s.out_spare
	s.out_spare = []u8{}
	closing := s.closing
	s.mu.unlock()
	if pending.len > 0 {
		c.acquire_out()
		c.out << pending
		pending.clear()
		s.mu.lock()
		s.out_spare = pending
		s.mu.unlock()
	}
	if c.out.len > c.sent {
		done := c.flush(mut h)
		if c.finished {
			return false
		}
		if done && c.closing {
			c.finish(mut h)
			return false
		}
		return true
	}
	if closing || c.closing {
		c.closing = true
		c.finish(mut h)
		return false
	}
	return true
}

fn (mut s H2Conn) on_write(mut c socket_server.Connection, mut h hub.Hub) ! {
	s.pump_out(mut c, mut h)
}

fn (mut s H2Conn) on_data(mut c socket_server.Connection, mut h hub.Hub) ! {
	mut consumed := 0
	if !s.preface_done {
		if c.filled < client_preface.len {
			return
		}
		if c.read[..client_preface.len].bytestr() != client_preface {
			s.fail_connection(mut c, mut h, code_protocol_error, 'http2: invalid client preface')
			return
		}
		consumed = client_preface.len
		s.preface_done = true
		if !s.initial_settings_queued {
			if !s.queue_initial_settings() {
				s.fail_connection(mut c, mut h, code_internal_error, 'http2: cannot queue initial settings')
				return
			}
		}
	}
	for {
		avail := c.filled - consumed
		if avail < frame_header_size {
			break
		}
		hdr := decode_frame_header(c.read[consumed..c.filled], s.local_max_frame_size) or {
			s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
			return
		}
		validate_frame_header(hdr) or {
			s.fail_connection(mut c, mut h, code_protocol_error, err.msg())
			return
		}
		if s.expect_continuation && hdr.ftype != frame_continuation {
			s.fail_connection(mut c, mut h, code_protocol_error, 'http2: expected CONTINUATION frame')
			return
		}
		total := frame_header_size + hdr.length
		if avail < total {
			break
		}
		payload := unsafe { c.read[consumed + frame_header_size..consumed + total] }
		consumed += total
		alive := s.handle_frame(mut c, mut h, hdr, payload)
		if !alive {
			if !c.finished && s.is_closing() {
				c.closing = true
				s.pump_out(mut c, mut h)
			}
			return
		}
		if s.is_closing() {
			break
		}
	}
	remaining := c.filled - consumed
	if remaining > 0 {
		unsafe {
			vmemmove(&c.read[0], &c.read[consumed], remaining)
		}
	}
	c.filled = remaining
	s.schedule_pending()
	s.pump_out(mut c, mut h)
}

fn (mut s H2Conn) on_full(mut c socket_server.Connection, mut h hub.Hub) bool {
	if !s.preface_done {
		if c.filled < client_preface.len {
			if c.read.len < client_preface.len {
				c.grow_read(client_preface.len)
			}
			return true
		}
	}
	if c.filled < frame_header_size {
		next := if c.read.len < 64 { 64 } else { c.read.len * 2 }
		c.grow_read(next)
		return true
	}
	hdr := decode_frame_header(c.read[..c.filled], s.local_max_frame_size) or {
		s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
		return false
	}
	validate_frame_header(hdr) or {
		s.fail_connection(mut c, mut h, code_protocol_error, err.msg())
		return false
	}
	need := frame_header_size + hdr.length
	if c.read.len < need {
		c.grow_read(need)
	}
	return true
}

fn (mut s H2Conn) queue_initial_settings() bool {
	mut payload := []u8{}
	settings := [
		Setting{
			id:    setting_max_concurrent_streams
			value: u32(s.max_concurrent_streams)
		},
		Setting{
			id:    setting_initial_window_size
			value: u32(s.local_initial_window)
		},
		Setting{
			id:    setting_max_frame_size
			value: u32(s.local_max_frame_size)
		},
		Setting{
			id:    setting_header_table_size
			value: u32(s.header_table_size)
		},
		Setting{
			id:    setting_max_header_list_size
			value: u32(s.max_header_list_size)
		},
	]
	append_settings_payload(mut payload, settings)
	s.mu.lock()
	mut queued := true
	if !s.initial_settings_queued {
		s.initial_settings_queued = true
		queued = s.queue_frame_locked(frame_settings, 0, 0, payload)
	}
	s.mu.unlock()
	return queued
}

fn (mut s H2Conn) fail_connection(mut c socket_server.Connection, mut h hub.Hub, code u32, msg string) bool {
	s.mu.lock()
	if !s.closing {
		s.closing = true
		s.goaway_sent = true
		mut payload := []u8{}
		append_goaway_payload(mut payload, s.last_processed_stream_id, code, msg.bytes())
		_ = s.queue_frame_locked(frame_goaway, 0, 0, payload)
		for id in s.streams.keys() {
			mut st := s.streams[id] or { continue }
			if isnil(st) {
				continue
			}
			st.body_aborted = true
			st.reset = true
			st.body_end = true
			st.send_done = true
		}
		s.broadcast_locked()
	}
	s.mu.unlock()
	c.closing = true
	return s.pump_out(mut c, mut h)
}

fn (mut s H2Conn) send_rst_stream(stream_id u32, code u32) {
	mut payload := []u8{}
	append_rst_stream_payload(mut payload, code)
	s.mu.lock()
	if !s.queue_frame_locked(frame_rst_stream, 0, stream_id, payload) {
		s.closing = true
	}
	if stream_id in s.streams {
		mut st := s.streams[stream_id] or { unsafe { &H2Stream(nil) } }
		if !isnil(st) {
			st.reset = true
			st.body_aborted = true
			st.body_end = true
			st.send_done = true
			s.broadcast_locked()
			s.close_stream_locked(mut st)
		}
	}
	s.mu.unlock()
	s.wake.wake()
}

// replenish_locked returns flow-control credit for bytes the handler consumed.
// The caller holds `s.mu`.
fn (mut s H2Conn) replenish_locked(mut st H2Stream, amount i64) {
	if amount <= 0 {
		return
	}
	st.recv_window += amount
	s.conn_recv_window += amount
	append_window_update_frame(mut s.out_pending, 0, u32(amount)) or {}
	append_window_update_frame(mut s.out_pending, st.id, u32(amount)) or {}
}

// replenish_conn_locked returns connection-level credit for a frame whose data
// was discarded, for example on a closed or reset stream.
fn (mut s H2Conn) replenish_conn_locked(amount i64) {
	if amount <= 0 {
		return
	}
	s.conn_recv_window += amount
	append_window_update_frame(mut s.out_pending, 0, u32(amount)) or {}
}

fn (mut s H2Conn) close_stream_locked(mut st H2Stream) {
	if st.closed {
		return
	}
	st.closed = true
	if st.pending_recv_credit > 0 {
		credit := st.pending_recv_credit
		st.pending_recv_credit = 0
		if !s.closed && !s.closing {
			s.replenish_conn_locked(credit)
			s.wake.wake()
		}
	}
	if st.counted {
		st.counted = false
		if s.active_streams > 0 {
			s.active_streams--
		}
	}
	if st.id in s.streams {
		s.streams.delete(st.id)
	}
	s.broadcast_locked()
}

fn (mut s H2Conn) handle_frame(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	match hdr.ftype {
		frame_settings {
			return s.handle_settings(mut c, mut h, hdr, payload)
		}
		frame_ping {
			if hdr.flags & flag_ack != 0 {
				return true
			}
			data := parse_ping(payload) or {
				return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
			}
			mut out := []u8{}
			append_frame(mut out, frame_ping, flag_ack, 0, data[..]) or {
				return s.fail_connection(mut c, mut h, code_internal_error, err.msg())
			}
			s.mu.lock()
			s.out_pending << out
			s.mu.unlock()
			return true
		}
		frame_window_update {
			return s.handle_window_update(mut c, mut h, hdr, payload)
		}
		frame_rst_stream {
			_ := parse_rst_stream(payload) or {
				return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
			}
			s.mu.lock()
			if hdr.stream_id in s.streams {
				mut st := s.streams[hdr.stream_id] or { unsafe { &H2Stream(nil) } }
				if !isnil(st) {
					st.reset = true
					st.body_aborted = true
					st.body_end = true
					st.send_done = true
					s.broadcast_locked()
					s.close_stream_locked(mut st)
				}
			} else if hdr.stream_id > s.last_stream_id {
				s.mu.unlock()
				return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: RST_STREAM on an idle stream')
			}
			s.mu.unlock()
			return true
		}
		frame_goaway {
			goaway := parse_goaway(payload) or {
				return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
			}
			s.mu.lock()
			s.goaway_received = true
			s.goaway_last_stream_id = goaway.last_stream_id
			mut to_reset := []u32{}
			for id in s.streams.keys() {
				if id > goaway.last_stream_id {
					to_reset << id
				}
			}
			s.mu.unlock()
			for id in to_reset {
				s.send_rst_stream(id, code_refused_stream)
			}
			if goaway.error_code != code_no_error {
				return s.fail_connection(mut c, mut h, goaway.error_code, 'http2: peer sent GOAWAY')
			}
			return true
		}
		frame_priority {
			priority := parse_priority_payload(payload) or {
				return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
			}
			if priority.dependency == hdr.stream_id {
				s.send_rst_stream(hdr.stream_id, code_protocol_error)
			}
			return true
		}
		frame_push_promise {
			return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: client sent PUSH_PROMISE')
		}
		frame_headers {
			return s.handle_headers(mut c, mut h, hdr, payload)
		}
		frame_continuation {
			return s.handle_continuation(mut c, mut h, hdr, payload)
		}
		frame_data {
			return s.handle_data(mut c, mut h, hdr, payload)
		}
		else {
			return true
		}
	}
}

// apply_peer_settings_locked applies the peer's SETTINGS values to the send
// side of the connection. The caller holds `s.mu` and has already validated the
// values. It returns false when a stream send window overflows.
fn (mut s H2Conn) apply_peer_settings_locked(settings []Setting) bool {
	for setting in settings {
		match setting.id {
			setting_initial_window_size {
				delta := i64(setting.value) - i64(s.peer_initial_window)
				s.peer_initial_window = int(setting.value)
				for id in s.streams.keys() {
					mut st := s.streams[id] or { continue }
					st.send_window += delta
					if st.send_window > max_window_size {
						return false
					}
				}
				s.broadcast_locked()
			}
			setting_max_frame_size {
				s.peer_max_frame_size = int(setting.value)
			}
			setting_header_table_size {
				s.encoder.set_peer_max_table_size(int(setting.value))
			}
			else {}
		}
	}
	return true
}

fn (mut s H2Conn) handle_settings(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	if hdr.flags & flag_ack != 0 {
		return true
	}
	settings := parse_settings(payload) or {
		return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
	}
	s.mu.lock()
	for setting in settings {
		validate_setting(setting) or {
			s.mu.unlock()
			return s.fail_connection(mut c, mut h, code_protocol_error, err.msg())
		}
	}
	if !s.apply_peer_settings_locked(settings) {
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_flow_control_error, 'http2: stream window overflow')
	}
	mut ack := []u8{}
	append_frame(mut ack, frame_settings, flag_ack, 0, []u8{}) or {
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_internal_error, err.msg())
	}
	s.out_pending << ack
	s.mu.unlock()
	return true
}

fn (mut s H2Conn) handle_window_update(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	inc := parse_window_update(payload) or {
		return s.fail_connection(mut c, mut h, code_frame_size_error, err.msg())
	}
	if inc == 0 {
		if hdr.stream_id == 0 {
			return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: zero connection WINDOW_UPDATE')
		}
		s.send_rst_stream(hdr.stream_id, code_protocol_error)
		return true
	}
	s.mu.lock()
	if hdr.stream_id == 0 {
		s.conn_send_window += i64(inc)
		if s.conn_send_window > max_window_size {
			s.mu.unlock()
			return s.fail_connection(mut c, mut h, code_flow_control_error, 'http2: connection window overflow')
		}
		s.broadcast_locked()
		s.mu.unlock()
		return true
	}
	if hdr.stream_id in s.streams {
		mut st := s.streams[hdr.stream_id] or { unsafe { &H2Stream(nil) } }
		if isnil(st) {
			s.mu.unlock()
			return true
		}
		st.send_window += i64(inc)
		if st.send_window > max_window_size {
			s.mu.unlock()
			s.send_rst_stream(hdr.stream_id, code_flow_control_error)
			return true
		}
		s.broadcast_locked()
		s.mu.unlock()
		return true
	}
	idle := hdr.stream_id > s.last_stream_id
	s.mu.unlock()
	if idle {
		return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: WINDOW_UPDATE on an idle stream')
	}
	return true
}

fn (mut s H2Conn) handle_headers(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	parsed := parse_headers_payload(payload, hdr.flags) or {
		return s.fail_connection(mut c, mut h, code_protocol_error, err.msg())
	}
	if parsed.has_priority && parsed.dependency == hdr.stream_id {
		s.send_rst_stream(hdr.stream_id, code_protocol_error)
		return true
	}
	if parsed.fragment.len > s.header_block_limit() {
		return s.fail_connection(mut c, mut h, code_enhance_your_calm, 'http2: header block is too large')
	}
	end_stream := hdr.flags & flag_end_stream != 0
	s.mu.lock()
	existing := hdr.stream_id in s.streams
	last := s.last_stream_id
	goaway := s.goaway_received
	goaway_last := s.goaway_last_stream_id
	s.mu.unlock()
	if existing {
		s.mu.lock()
		mut existing_st := s.streams[hdr.stream_id] or { unsafe { &H2Stream(nil) } }
		closed_remote := !isnil(existing_st) && (existing_st.remote_closed || existing_st.reset)
		s.mu.unlock()
		if closed_remote {
			s.send_rst_stream(hdr.stream_id, code_stream_closed)
			return true
		}
		// A HEADERS on an open stream carries trailers; it must not introduce a
		// pseudo-header and must end the stream.
		if !end_stream {
			s.send_rst_stream(hdr.stream_id, code_protocol_error)
			return true
		}
		if hdr.flags & flag_end_headers != 0 {
			return s.finish_headers(hdr.stream_id, true, true, parsed.fragment)
		}
		s.mu.lock()
		s.expect_continuation = true
		s.cont_stream_id = hdr.stream_id
		s.cont_end_stream = end_stream
		s.cont_trailers = true
		s.cont_block = parsed.fragment.clone()
		s.mu.unlock()
		return true
	}
	if hdr.stream_id == 0 || hdr.stream_id % 2 == 0 {
		return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: client stream id must be odd')
	}
	if hdr.stream_id <= last {
		return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: stream id did not increase')
	}
	if goaway && hdr.stream_id > goaway_last {
		s.mu.lock()
		s.last_stream_id = hdr.stream_id
		s.mu.unlock()
		s.send_rst_stream(hdr.stream_id, code_refused_stream)
		return true
	}
	s.mu.lock()
	s.last_stream_id = hdr.stream_id
	if s.active_streams >= s.max_concurrent_streams {
		s.mu.unlock()
		s.send_rst_stream(hdr.stream_id, code_refused_stream)
		return true
	}
	if hdr.flags & flag_end_headers != 0 {
		s.mu.unlock()
		return s.finish_headers(hdr.stream_id, false, end_stream, parsed.fragment)
	}
	s.expect_continuation = true
	s.cont_stream_id = hdr.stream_id
	s.cont_end_stream = end_stream
	s.cont_trailers = false
	s.cont_block = parsed.fragment.clone()
	s.mu.unlock()
	return true
}

fn (mut s H2Conn) handle_continuation(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	s.mu.lock()
	if !s.expect_continuation || hdr.stream_id != s.cont_stream_id {
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: unexpected CONTINUATION')
	}
	if s.cont_block.len + payload.len > s.header_block_limit() {
		s.expect_continuation = false
		s.cont_block = []u8{}
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_enhance_your_calm, 'http2: header block is too large')
	}
	s.cont_block << payload
	if hdr.flags & flag_end_headers == 0 {
		s.mu.unlock()
		return true
	}
	stream_id := s.cont_stream_id
	trailers := s.cont_trailers
	end_stream := s.cont_end_stream
	block := s.cont_block
	s.cont_block = []u8{}
	s.expect_continuation = false
	s.mu.unlock()
	return s.finish_headers(stream_id, trailers, end_stream, block)
}

fn (mut s H2Conn) finish_headers(stream_id u32, trailers bool, end_stream bool, block []u8) bool {
	mut fields := []HeaderField{}
	s.mu.lock()
	s.decoder.decode(block, mut fields, s.max_header_list_size) or {
		s.mu.unlock()
		// HPACK errors are connection errors; the caller's loop will close after
		// the GOAWAY is queued.
		return s.fail_connection_plain(code_compression_error, err.msg())
	}
	if trailers {
		if stream_id in s.streams {
			mut st := s.streams[stream_id] or { unsafe { &H2Stream(nil) } }
			if isnil(st) {
				s.mu.unlock()
				return true
			}
			if !validate_trailers(fields) {
				s.mu.unlock()
				s.send_rst_stream(stream_id, code_protocol_error)
				return true
			}
			if end_stream {
				st.body_end = true
				st.remote_closed = true
			}
			if st.can_close() {
				s.close_stream_locked(mut st)
			} else {
				s.broadcast_locked()
			}
		}
		s.mu.unlock()
		return true
	}
	s.mu.unlock()
	head := parse_request_headers(fields, stream_id) or {
		s.send_rst_stream(stream_id, code_protocol_error)
		return true
	}
	if end_stream && head.has_content_length && head.content_length != 0 {
		s.send_rst_stream(stream_id, code_protocol_error)
		return true
	}
	s.mu.lock()
	mut stream := s.start_stream_locked(stream_id, head, end_stream, []u8{}) or {
		s.mu.unlock()
		return true
	}
	s.pending_streams << stream
	s.mu.unlock()
	return true
}

// start_stream_locked creates a stream and registers it on the connection. The
// caller holds `s.mu`. `complete` means the request body is already fully known:
// `body` is then copied into a Buffered source; otherwise the stream body is
// fed by DATA frames through its H2BodyReader. For a normal request `body` is
// empty and `complete` is the END_STREAM flag; an h2c upgrade passes the
// complete HTTP/1 body here.
fn (mut s H2Conn) start_stream_locked(stream_id u32, head RequestHead, complete bool, body []u8) ?&H2Stream {
	if s.closing {
		return none
	}
	mut stream := &H2Stream{
		id:          stream_id
		state:       s
		send_window: i64(s.peer_initial_window)
		recv_window: i64(s.local_initial_window)
		counted:     true
	}
	stream.conn = &H2StreamConn{
		stream: stream
		reader: H2BodyReader{
			stream:  stream
			timeout: s.limits.request_timeout
		}
	}
	stream.raw.method = head.method
	stream.raw.path = head.path
	stream.raw.query = head.query
	stream.raw.headers = head.headers
	stream.raw.header_count = head.header_count
	stream.raw.remote_addr = s.remote_addr
	stream.raw.scratch = &stream.scratch_store
	stream.raw.loop = s.loop_ptr
	stream.raw.conn = vix.Conn(stream.conn)
	stream.raw.now = if s.limits.request_timeout > 0 { time.sys_mono_now() } else { 0 }
	stream.write_timeout = s.limits.request_timeout
	if head.has_content_length {
		stream.has_expected_length = true
		stream.expected_length = head.content_length
	}
	if complete {
		stream.raw.source = vix.Buffered{
			data: body
		}
		stream.body_end = true
		stream.remote_closed = true
	} else {
		stream.body_reader = &H2BodyReader{
			stream:  stream
			timeout: s.limits.request_timeout
		}
		length := if head.has_content_length { head.content_length } else { i64(-1) }
		stream.raw.source = vix.Streaming{
			reader: io.Reader(stream.body_reader)
			length: length
		}
	}
	s.streams[stream_id] = stream
	s.active_streams++
	s.last_processed_stream_id = if stream_id > s.last_processed_stream_id {
		stream_id
	} else {
		s.last_processed_stream_id
	}
	stream.task_started = true
	return stream
}

fn (mut s H2Conn) schedule_pending() {
	s.mu.lock()
	mut pending := s.pending_streams.clone()
	s.pending_streams = []&H2Stream{}
	s.mu.unlock()
	for stream in pending {
		if stream.reset || stream.closed {
			continue
		}
		s.schedule_stream(stream)
	}
}

fn (mut s H2Conn) schedule_stream(stream &H2Stream) {
	if isnil(s.tracker) || isnil(s.scratch_pool) {
		return
	}
	if !s.tracker.enter() {
		mut st := unsafe { &H2Stream(stream) }
		s.mu.lock()
		if st.id in s.streams {
			s.close_stream_locked(mut st)
		}
		s.mu.unlock()
		return
	}
	mut ex := s.executor
	ex.spawn(stream)
}

// fail_connection_plain queues a GOAWAY without a transport connection. It is
// used from finish_headers, which has no hub handle; the next loop callback
// flushes the queued frame and closes the connection.
fn (mut s H2Conn) fail_connection_plain(code u32, msg string) bool {
	s.mu.lock()
	if !s.closing {
		s.closing = true
		s.goaway_sent = true
		mut payload := []u8{}
		append_goaway_payload(mut payload, s.last_processed_stream_id, code, msg.bytes())
		_ = s.queue_frame_locked(frame_goaway, 0, 0, payload)
		for id in s.streams.keys() {
			mut st := s.streams[id] or { continue }
			if isnil(st) {
				continue
			}
			st.body_aborted = true
			st.reset = true
			st.body_end = true
			st.send_done = true
		}
		s.broadcast_locked()
	}
	s.mu.unlock()
	s.wake.wake()
	return false
}

fn (mut s H2Conn) handle_data(mut c socket_server.Connection, mut h hub.Hub, hdr FrameHeader, payload []u8) bool {
	data := parse_data_payload(payload, hdr.flags) or {
		return s.fail_connection(mut c, mut h, code_protocol_error, err.msg())
	}
	flow_len := i64(hdr.length)
	end_stream := hdr.flags & flag_end_stream != 0
	s.mu.lock()
	s.conn_recv_window -= flow_len
	if s.conn_recv_window < 0 {
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_flow_control_error, 'http2: connection receive window exceeded')
	}
	has_stream := hdr.stream_id in s.streams
	if !has_stream {
		idle := hdr.stream_id > s.last_stream_id
		s.mu.unlock()
		if idle {
			return s.fail_connection(mut c, mut h, code_protocol_error, 'http2: DATA on an idle stream')
		}
		// DATA on a closed stream is a stream error. Send RST_STREAM before the
		// connection WINDOW_UPDATE so the error is the first frame the peer sees.
		s.send_rst_stream(hdr.stream_id, code_stream_closed)
		s.mu.lock()
		s.replenish_conn_locked(flow_len)
		s.mu.unlock()
		return true
	}
	mut st := s.streams[hdr.stream_id] or { unsafe { &H2Stream(nil) } }
	if isnil(st) {
		s.mu.unlock()
		return true
	}
	if st.remote_closed || st.reset {
		s.mu.unlock()
		s.send_rst_stream(hdr.stream_id, code_stream_closed)
		s.mu.lock()
		s.replenish_conn_locked(flow_len)
		s.mu.unlock()
		return true
	}
	st.recv_window -= flow_len
	if st.recv_window < 0 {
		s.mu.unlock()
		return s.fail_connection(mut c, mut h, code_flow_control_error, 'http2: stream receive window exceeded')
	}
	st.data_received += i64(data.len)
	if st.has_expected_length && st.data_received > st.expected_length {
		s.replenish_conn_locked(flow_len)
		s.mu.unlock()
		s.send_rst_stream(hdr.stream_id, code_protocol_error)
		return true
	}
	if end_stream && st.has_expected_length && st.data_received != st.expected_length {
		s.replenish_conn_locked(flow_len)
		s.mu.unlock()
		s.send_rst_stream(hdr.stream_id, code_protocol_error)
		return true
	}
	if data.len > 0 && (!st.task_done || st.detached) && !st.local_closed {
		if st.body_received + i64(data.len) > s.limits.max_body_size {
			s.replenish_conn_locked(flow_len)
			s.mu.unlock()
			s.send_rst_stream(hdr.stream_id, code_enhance_your_calm)
			return true
		}
		st.body_queue << data
		st.body_received += i64(data.len)
		st.pending_recv_credit += flow_len
	} else {
		// The handler no longer consumes this body (or the frame has only
		// padding); return the credit now so the connection window cannot stall.
		s.replenish_locked(mut st, flow_len)
	}
	if end_stream {
		st.body_end = true
		st.remote_closed = true
	}
	s.broadcast_locked()
	if end_stream && st.can_close() {
		s.close_stream_locked(mut st)
	}
	s.mu.unlock()
	return true
}

fn validate_header_name(name string) bool {
	if name == '' {
		return false
	}
	for i in 0 .. name.len {
		b := name[i]
		if b >= `A` && b <= `Z` {
			return false
		}
		if b <= 0x20 || b >= 0x7f || b == `:` {
			return false
		}
	}
	return true
}

fn has_line_break_bytes(s string) bool {
	for i in 0 .. s.len {
		if s[i] == 0 || s[i] == `\r` || s[i] == `\n` {
			return true
		}
	}
	return false
}

fn is_forbidden_request_header(name string) bool {
	return name == 'connection' || name == 'keep-alive' || name == 'proxy-connection'
		|| name == 'transfer-encoding' || name == 'upgrade'
}

fn validate_trailers(fields []HeaderField) bool {
	for hf in fields {
		if hf.name.starts_with(':') || !validate_header_name(hf.name) || has_line_break_bytes(hf.value) {
			return false
		}
		if is_forbidden_request_header(hf.name) {
			return false
		}
		if hf.name == 'te' && !strings.equal_fold(hf.value, 'trailers') {
			return false
		}
	}
	return true
}

fn parse_request_headers(fields []HeaderField, stream_id u32) !RequestHead {
	mut method := ''
	mut path := ''
	mut scheme := ''
	mut authority := ''
	mut authority_seen := false
	mut host := ''
	mut seen_regular := false
	mut regular := []HeaderField{}
	mut cookies := []string{}
	mut has_length := false
	mut content_length := i64(0)
	for hf in fields {
		if hf.name.len == 0 || has_line_break_bytes(hf.value) {
			return h2_error(code_protocol_error, stream_id, 'http2: invalid header')
		}
		if hf.name.starts_with(':') {
			if seen_regular {
				return h2_error(code_protocol_error, stream_id, 'http2: pseudo-header after regular header')
			}
			match hf.name {
				':method' {
					if method != '' || hf.value == '' {
						return h2_error(code_protocol_error, stream_id, 'http2: invalid :method')
					}
					method = hf.value
				}
				':path' {
					if path != '' || hf.value == '' {
						return h2_error(code_protocol_error, stream_id, 'http2: invalid :path')
					}
					path = hf.value
				}
				':scheme' {
					if scheme != '' || hf.value == '' {
						return h2_error(code_protocol_error, stream_id, 'http2: invalid :scheme')
					}
					scheme = hf.value
				}
				':authority' {
					if authority_seen || hf.value == '' {
						return h2_error(code_protocol_error, stream_id, 'http2: duplicate :authority')
					}
					authority_seen = true
					authority = hf.value
				}
				else {
					return h2_error(code_protocol_error, stream_id, 'http2: unknown pseudo-header ${hf.name}')
				}
			}
			continue
		}
		seen_regular = true
		if !validate_header_name(hf.name) {
			return h2_error(code_protocol_error, stream_id, 'http2: invalid header name')
		}
		if is_forbidden_request_header(hf.name) {
			return h2_error(code_protocol_error, stream_id, 'http2: forbidden header ${hf.name}')
		}
		if hf.name == 'te' && !strings.equal_fold(hf.value, 'trailers') {
			return h2_error(code_protocol_error, stream_id, 'http2: TE must be trailers')
		}
		if hf.name == 'cookie' {
			cookies << hf.value
			continue
		}
		if hf.name == 'host' {
			if host != '' || hf.value == '' {
				return h2_error(code_protocol_error, stream_id, 'http2: duplicate or empty host')
			}
			host = hf.value
			continue
		}
		if hf.name == 'content-length' {
			n := strconv.parse_int(hf.value.trim_space(), 10, 64) or {
				return h2_error(code_protocol_error, stream_id, 'http2: invalid content-length')
			}
			if n < 0 {
				return h2_error(code_protocol_error, stream_id, 'http2: invalid content-length')
			}
			if has_length && n != content_length {
				return h2_error(code_protocol_error, stream_id, 'http2: conflicting content-length')
			}
			has_length = true
			content_length = n
		}
		regular << hf
	}
	if method == '' || path == '' || scheme == '' {
		return h2_error(code_protocol_error, stream_id, 'http2: missing request pseudo-header')
	}
	if !ihttp.is_token(method) || !ihttp.is_token(scheme) {
		return h2_error(code_protocol_error, stream_id, 'http2: invalid request pseudo-header')
	}
	if authority != '' && host != '' && !strings.equal_fold(authority, host) {
		return h2_error(code_protocol_error, stream_id, 'http2: host and :authority disagree')
	}
	if authority == '' {
		authority = host
	}
	if authority == '' {
		return h2_error(code_protocol_error, stream_id, 'http2: missing :authority or host')
	}
	if method == 'CONNECT' {
		return h2_error(code_protocol_error, stream_id, 'http2: CONNECT is not supported')
	}
	if !path.starts_with('/') {
		return h2_error(code_protocol_error, stream_id, 'http2: path must start with /')
	}
	mut path_part := path
	mut query_part := ''
	if q := path.index('?') {
		path_part = path[..q]
		query_part = path[q + 1..]
	}
	mut headers := []u8{}
	mut header_count := 0
	if authority != '' {
		headers << 'Host: '.bytes()
		headers << authority.bytes()
		headers << '\r\n'.bytes()
		header_count++
	}
	for hf in regular {
		headers << hf.name.bytes()
		headers << ': '.bytes()
		headers << hf.value.bytes()
		headers << '\r\n'.bytes()
		header_count++
	}
	if cookies.len > 0 {
		headers << 'Cookie: '.bytes()
		for i, c in cookies {
			if i > 0 {
				headers << '; '.bytes()
			}
			headers << c.bytes()
		}
		headers << '\r\n'.bytes()
		header_count++
	}
	return RequestHead{
		method:             method.bytes()
		path:               path_part.bytes()
		query:              query_part.bytes()
		headers:            headers
		header_count:       header_count
		content_length:     content_length
		has_content_length: has_length
	}
}

// run_stream_task serves one HTTP/2 stream on a task. The context and scratch
// belong to the task; the connection loop never blocks on the handler. The
// cleanup path is unconditional so a panic or cancellation still releases the
// lease, leaves the task tracker and closes the stream.
fn run_stream_task(state &H2Conn, stream &H2Stream) {
	mut s := unsafe { &H2Conn(state) }
	mut st := unsafe { &H2Stream(stream) }
	mut ctx := vix.Ctx{}
	mut scratch := s.scratch_pool.acquire()
	scratch.seed(mut ctx)
	mut completed := false
	defer {
		ctx.clear_after_response()
		if !completed {
			s.abort_task(mut st)
		}
		s.scratch_pool.release(scratch)
		s.tracker.leave()
	}
	s.app.serve_into(mut ctx, &st.raw)
	scratch.store(&ctx)
	mode := ctx.resp.takeover_mode()
	if mode == .detach {
		s.mu.lock()
		st.detached = true
		s.mu.unlock()
	} else if mode == .takeover {
		mut conn := st.conn
		conn.close() or {}
	} else {
		st.respond(&ctx, mut scratch)
	}
	s.finish_task(mut st)
	completed = true
}

// run lets the stream itself be the task submitted to the executor.
fn (mut st H2Stream) run() {
	mut s := st.state
	run_stream_task(s, st)
}

// abort_task finishes a stream whose task left before finish_task, for example
// on panic or scheduler cancellation. It resets a stream whose response was not
// complete and leaves an already reset or completed stream alone.
fn (mut s H2Conn) abort_task(mut st H2Stream) {
	mut wake := false
	s.mu.lock()
	if !st.task_done {
		st.task_done = true
		st.body_aborted = true
		st.body_end = true
		if !s.closed && !s.closing && !st.reset && !st.send_done {
			mut payload := []u8{}
			append_rst_stream_payload(mut payload, code_cancel)
			if !s.queue_frame_locked(frame_rst_stream, 0, st.id, payload) {
				s.closing = true
			}
			wake = true
		}
		st.reset = true
		st.send_done = true
		s.broadcast_locked()
		if st.id in s.streams {
			s.close_stream_locked(mut st)
		}
	}
	s.mu.unlock()
	if wake {
		s.wake.wake()
	}
}

fn (mut s H2Conn) finish_task(mut st H2Stream) {
	s.mu.lock()
	st.task_done = true
	if st.can_close() {
		s.close_stream_locked(mut st)
	}
	s.mu.unlock()
}

fn parse_response_headers(block []u8) ![]HeaderField {
	mut out := []HeaderField{}
	mut at := 0
	for at < block.len {
		mut end := at
		for end < block.len && block[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > at && block[line_end - 1] == `\r` {
			line_end--
		}
		if line_end > at {
			mut colon := -1
			for i in at .. line_end {
				if block[i] == `:` {
					colon = i
					break
				}
			}
			if colon <= at {
				return error('http2: malformed response header')
			}
			raw_name := block[at..colon].bytestr()
			if raw_name.starts_with(':') || !ihttp.is_token(raw_name) {
				return error('http2: invalid response header name')
			}
			value := vbytes.trim_ows(block[colon + 1..line_end]).bytestr()
			if has_line_break_bytes(value) {
				return error('http2: invalid response header value')
			}
			name := raw_name.to_lower()
			if name != 'connection' && name != 'keep-alive' && name != 'proxy-connection'
				&& name != 'transfer-encoding' && name != 'upgrade' && name != 'date'
				&& name != 'content-length' {
				out << HeaderField{
					name:  name
					value: value
				}
			}
		}
		at = if end < block.len { end + 1 } else { block.len }
	}
	return out
}

fn (mut s H2Conn) date_line() string {
	s.mu.lock()
	line := s.date.refresh().clone()
	s.mu.unlock()
	return line
}

fn (mut st H2Stream) send_headers(headers []HeaderField, end_stream bool) ! {
	mut s := st.state
	s.mu.lock()
	if s.closed || s.closing || st.reset || st.send_done {
		s.mu.unlock()
		return error('http2: stream is closed')
	}
	mut block := []u8{}
	s.encoder.encode(headers, mut block) or {
		s.mu.unlock()
		return err
	}
	append_headers_frames(mut s.out_pending, st.id, block, end_stream, s.peer_max_frame_size) or {
		s.mu.unlock()
		return err
	}
	st.headers_sent = true
	if end_stream {
		st.send_done = true
	}
	s.mu.unlock()
	s.wake.wake()
}

fn append_headers_frames(mut out []u8, stream_id u32, block []u8, end_stream bool, max_frame int) ! {
	if block.len <= max_frame {
		mut flags := flag_end_headers
		if end_stream {
			flags |= flag_end_stream
		}
		append_frame(mut out, frame_headers, flags, stream_id, block)!
		return
	}
	mut offset := 0
	mut first := true
	for offset < block.len {
		n := if block.len - offset < max_frame { block.len - offset } else { max_frame }
		chunk := block[offset..offset + n]
		last := offset + n >= block.len
		if first {
			mut flags := u8(0)
			if last {
				flags |= flag_end_headers
			}
			if end_stream && last {
				flags |= flag_end_stream
			}
			append_frame(mut out, frame_headers, flags, stream_id, chunk)!
			first = false
		} else {
			flags := if last { flag_end_headers } else { u8(0) }
			append_frame(mut out, frame_continuation, flags, stream_id, chunk)!
		}
		offset += n
	}
}

fn (mut st H2Stream) send_data(payload []u8, end_stream bool) ! {
	mut s := st.state
	if payload.len == 0 {
		if !end_stream {
			return
		}
		s.mu.lock()
		if s.closed || s.closing || st.reset || st.send_done {
			s.mu.unlock()
			return error('http2: stream is closed')
		}
		append_frame(mut s.out_pending, frame_data, flag_end_stream, st.id, []u8{}) or {
			s.mu.unlock()
			return err
		}
		st.send_done = true
		s.mu.unlock()
		s.wake.wake()
		return
	}
	mut offset := 0
	mut deadline := i64(0)
	if st.write_timeout > 0 {
		deadline = i64(time.sys_mono_now()) + i64(st.write_timeout)
	}
	for offset < payload.len {
		s.mu.lock()
		for st.send_window <= 0 || s.conn_send_window <= 0 {
			if s.closed || s.closing || st.reset || st.send_done {
				s.mu.unlock()
				return error('http2: stream is closed')
			}
			if deadline > 0 {
				remaining := deadline - i64(time.sys_mono_now())
				if remaining <= 0 {
					s.mu.unlock()
					return error('http2: write timeout')
				}
				_ := s.wait_locked(remaining)
			} else {
				_ := s.wait_locked(0)
			}
		}
		if s.closed || s.closing || st.reset || st.send_done {
			s.mu.unlock()
			return error('http2: stream is closed')
		}
		mut avail := payload.len - offset
		if avail > s.peer_max_frame_size {
			avail = s.peer_max_frame_size
		}
		if i64(avail) > st.send_window {
			avail = int(st.send_window)
		}
		if i64(avail) > s.conn_send_window {
			avail = int(s.conn_send_window)
		}
		if avail <= 0 {
			s.mu.unlock()
			continue
		}
		last := offset + avail >= payload.len
		flags := if last && end_stream { flag_end_stream } else { u8(0) }
		append_frame(mut s.out_pending, frame_data, flags, st.id, payload[offset..offset + avail]) or {
			s.mu.unlock()
			return err
		}
		st.data_sent = true
		st.send_window -= i64(avail)
		s.conn_send_window -= i64(avail)
		offset += avail
		if last && end_stream {
			st.send_done = true
		}
		s.mu.unlock()
		s.wake.wake()
	}
}

fn build_response_fields(status int, block []u8, content_type string, date string, content_length i64, has_length bool) ![]HeaderField {
	mut fields := []HeaderField{}
	fields << HeaderField{
		name:  ':status'
		value: status.str()
	}
	if date != '' {
		fields << HeaderField{
			name:  'date'
			value: date
		}
	}
	if content_type != '' {
		fields << HeaderField{
			name:  'content-type'
			value: content_type
		}
	}
	for hf in parse_response_headers(block)! {
		fields << hf
	}
	if has_length {
		fields << HeaderField{
			name:  'content-length'
			value: content_length.str()
		}
	}
	return fields
}

fn (mut st H2Stream) respond(ctx &vix.Ctx, mut scratch &kit.Worker) {
	mut s := st.state
	method := st.raw.method
	head_request := kit.is_head(method)
	mut payload := []u8{}
	mut produce := vix.StreamProducer(unsafe { nil })
	mut file_body := vix.File{}
	mut is_file := false
	mut is_stream := false
	mut is_bytes := false
	match ctx.resp.body {
		vix.Text {
			payload = ctx.resp.body.value.bytes()
		}
		vix.Bytes {
			payload = ctx.resp.body_buf
			is_bytes = true
		}
		vix.BytesView {
			payload = ctx.resp.body.bytes()
			is_bytes = true
		}
		vix.File {
			file_body = ctx.resp.body
			is_file = true
		}
		vix.Stream {
			produce = ctx.resp.body.produce
			is_stream = true
		}
	}
	mut final_status := ctx.resp.status
	if is_stream && isnil(produce) {
		// Match HTTP/1: a Stream without a producer is a 500 before any header is
		// sent, not a 200 followed by a nil call or a reset stream.
		is_stream = false
		final_status = 500
		payload = 'a stream response carries no producer'.bytes()
	}
	mut content_type := ''
	if is_file {
		content_type = kit.resolve_content_type(ctx.resp.headers,
			ctx.resp.content_type_or(ctx.resp.content_type), vix.mime_for(file_body.path))
	} else if is_stream {
		content_type = kit.resolve_content_type(ctx.resp.headers,
			ctx.resp.content_type_or(ctx.resp.content_type), 'application/octet-stream')
	} else {
		fallback := if is_bytes && !ctx.resp.content_type_is_set() && ctx.resp.content_type == '' {
			'application/octet-stream'
		} else {
			ctx.resp.content_type_or(ctx.resp.content_type)
		}
		content_type = kit.resolve_content_type(ctx.resp.headers, fallback, '')
	}
	mut has_length := !is_file && !is_stream
	mut length := i64(payload.len)
	mut plan := kit.FilePlan{}
	mut os_file := os.File{}
	mut file_open := false
	if is_file {
		info := os.stat(file_body.path) or {
			eprintln('vix/http2: cannot stat "${file_body.path}": ${err.msg()}')
			final_status = 500
			payload = 'the file cannot be read'.bytes()
			length = i64(payload.len)
			has_length = true
			content_type = ''
			is_file = false
			os.Stat{}
		}
		if is_file {
			plan = kit.plan_file(ctx, st.raw, &file_body, info.size) or {
				eprintln('vix/http2: invalid file range for "${file_body.path}": ${err.msg()}')
				final_status = 500
				payload = 'the file range is invalid'.bytes()
				length = i64(payload.len)
				has_length = true
				content_type = ''
				is_file = false
				kit.FilePlan{}
			}
			if is_file {
				final_status = plan.status
				length = plan.length
				has_length = true
				if plan.unsatisfiable {
					content_type = ''
				}
				if !kit.bodyless(final_status) && !head_request && plan.length > 0 {
					os_file = os.open(file_body.path) or {
						eprintln('vix/http2: cannot serve "${file_body.path}": ${err.msg()}')
						final_status = 500
						payload = 'the file cannot be read'.bytes()
						length = i64(payload.len)
						has_length = true
						content_type = ''
						is_file = false
						os.File{}
					}
					if is_file {
						os_file.seek(plan.start, .start) or {
							eprintln('vix/http2: cannot seek "${file_body.path}" to ${plan.start}: ${err.msg()}')
							os_file.close()
							final_status = 500
							payload = 'the file cannot be read'.bytes()
							length = i64(payload.len)
							has_length = true
							content_type = ''
							is_file = false
						}
					}
					if is_file {
						file_open = true
					}
				}
			}
		}
	}
	date := s.date_line()
	mut fields := build_response_fields(final_status, ctx.resp.headers, content_type, date, length,
		has_length && !kit.bodyless(final_status)) or {
		eprintln('vix/http2: invalid response header: ${err.msg()}')
		if file_open {
			os_file.close()
			file_open = false
		}
		final_status = 500
		payload = 'the response headers are invalid'.bytes()
		is_file = false
		is_stream = false
		has_length = true
		length = i64(payload.len)
		content_type = ''
		build_response_fields(final_status, []u8{}, '', date, length, true) or { []HeaderField{} }
	}
	with_body := !kit.bodyless(final_status) && !head_request
	if is_file {
		if plan.accept_ranges {
			fields << HeaderField{
				name:  'accept-ranges'
				value: kit.accept_ranges_value
			}
		}
		if plan.content_range != '' {
			fields << HeaderField{
				name:  'content-range'
				value: plan.content_range
			}
		}
	}
	if !with_body {
		if file_open {
			os_file.close()
		}
		st.send_headers(fields, true) or {
			eprintln('vix/http2: response headers failed: ${err.msg()}')
			return
		}
		return
	}
	if is_stream {
		st.send_headers(fields, false) or {
			eprintln('vix/http2: response headers failed: ${err.msg()}')
			return
		}
		mut writer := H2StreamWriter{
			stream: st
		}
		mut completed := false
		produce_guarded(mut writer, produce, &completed)
		if completed {
			st.send_data([]u8{}, true) or {
				eprintln('vix/http2: response end failed: ${err.msg()}')
			}
		} else {
			s.send_rst_stream(st.id, code_internal_error)
		}
		return
	}
	if is_file {
		if plan.length == 0 {
			if file_open {
				os_file.close()
			}
			st.send_headers(fields, true) or {
				eprintln('vix/http2: response headers failed: ${err.msg()}')
			}
			return
		}
		st.send_headers(fields, false) or {
			eprintln('vix/http2: response headers failed: ${err.msg()}')
			if file_open {
				os_file.close()
			}
			return
		}
		file_buf := scratch.file_buffer(file_chunk_size)
		mut sent := i64(0)
		mut failed := false
		for sent < plan.length {
			left := plan.length - sent
			want := if left < i64(file_buf.len) { int(left) } else { file_buf.len }
			mut chunk := unsafe { file_buf[..want] }
			n := os_file.read(mut chunk) or {
				failed = true
				break
			}
			if n <= 0 {
				failed = true
				break
			}
			st.send_data(chunk[..n], false) or {
				failed = true
				break
			}
			sent += i64(n)
		}
		os_file.close()
		if failed || sent != plan.length {
			s.send_rst_stream(st.id, code_internal_error)
			return
		}
		st.send_data([]u8{}, true) or {
			eprintln('vix/http2: response end failed: ${err.msg()}')
		}
		return
	}
	if payload.len == 0 {
		st.send_headers(fields, true) or {
			eprintln('vix/http2: response headers failed: ${err.msg()}')
			return
		}
		return
	}
	st.send_headers(fields, false) or {
		eprintln('vix/http2: response headers failed: ${err.msg()}')
		return
	}
	st.send_data(payload, true) or {
		eprintln('vix/http2: response body failed: ${err.msg()}')
	}
}

fn produce_guarded(mut writer H2StreamWriter, produce vix.StreamProducer, completed &bool) {
	defer {
		if msg := recover() {
			eprintln('vix/http2: panic in a stream producer: ${msg}')
		}
	}
	mut out := io.Writer(&writer)
	produce(mut out) or {
		eprintln('vix/http2: stream producer failed: ${err.msg()}')
		return
	}
	unsafe {
		*completed = true
	}
}
