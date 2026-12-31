module http2

import time

// H2StreamConn is the stream-scoped `vix.Conn` a handler receives from
// `Ctx.takeover()` or `Ctx.detach()` on an HTTP/2 request. It reads the request
// body DATA of one stream, writes response DATA on that stream and never exposes
// the multiplexed socket. Closing it ends the stream with END_STREAM when data
// was sent, or resets it with NO_ERROR when nothing was written.
struct H2StreamConn {
mut:
	stream        &H2Stream = unsafe { nil }
	read_timeout  time.Duration
	write_timeout time.Duration
}

fn (mut c H2StreamConn) read(mut buf []u8) !int {
	mut r := H2BodyReader{
		stream:  c.stream
		timeout: c.read_timeout
	}
	return r.read(mut buf)
}

fn (mut c H2StreamConn) write(data []u8) !int {
	if data.len == 0 {
		return 0
	}
	mut st := c.stream
	mut s := st.state
	s.mu.lock()
	closed := st.local_closed || s.closed || s.closing || st.reset || st.closed
	s.mu.unlock()
	if closed {
		return error('http2: stream is closed')
	}
	st.send_data(data, false)!
	return data.len
}

fn (mut c H2StreamConn) close() ! {
	mut st := c.stream
	mut s := st.state
	s.mu.lock()
	if st.local_closed {
		s.mu.unlock()
		return
	}
	st.local_closed = true
	s.cond.broadcast()
	if s.closed || s.closing || st.reset || st.closed || st.send_done {
		s.mu.unlock()
		return
	}
	if st.data_sent {
		append_frame(mut s.out_pending, frame_data, flag_end_stream, st.id, []u8{}) or {
			s.mu.unlock()
			return
		}
		st.send_done = true
		if st.task_done && st.remote_closed && (!st.detached || st.local_closed) {
			s.close_stream_locked(mut st)
		}
		s.mu.unlock()
		s.wake.wake()
		return
	}
	mut payload := []u8{}
	append_rst_stream_payload(mut payload, code_no_error)
	append_frame(mut s.out_pending, frame_rst_stream, 0, st.id, payload) or {
		s.mu.unlock()
		return
	}
	st.reset = true
	st.body_aborted = true
	st.body_end = true
	st.send_done = true
	s.close_stream_locked(mut st)
	s.mu.unlock()
	s.wake.wake()
}

fn (mut c H2StreamConn) set_read_timeout(d time.Duration) {
	c.read_timeout = d
}

fn (mut c H2StreamConn) set_write_timeout(d time.Duration) {
	c.write_timeout = d
	mut st := c.stream
	mut s := st.state
	s.mu.lock()
	st.write_timeout = d
	s.mu.unlock()
}
