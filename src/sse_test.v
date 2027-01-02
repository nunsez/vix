module vix

import io
import strings

struct SseCase {
	input    SSEEvent
	expected string
}

const sse_cases = [
	SseCase{
		input:    SSEEvent{
			data: 'hello'
		}
		expected: 'data: hello\n\n'
	},
	SseCase{
		input:    SSEEvent{
			data: 'one\ntwo'
		}
		expected: 'data: one\ndata: two\n\n'
	},
	SseCase{
		input:    SSEEvent{
			data: 'one\r\ntwo'
		}
		expected: 'data: one\ndata: two\n\n'
	},
	SseCase{
		input:    SSEEvent{
			data: 'one\rtwo'
		}
		expected: 'data: one\ndata: two\n\n'
	},
	SseCase{
		// A trailing line break is part of the value: the browser removes one
		// trailing LF, so `one\n` reaches the listener as `one\n`.
		input:    SSEEvent{
			data: 'one\n'
		}
		expected: 'data: one\ndata: \n\n'
	},
	SseCase{
		input:    SSEEvent{
			id:    '7'
			event: 'tick'
			data:  'one'
			retry: 3000
		}
		expected: 'id: 7\nevent: tick\ndata: one\nretry: 3000\n\n'
	},
	SseCase{
		// `0` is a value — reconnect at once — and not the same as unset.
		input:    SSEEvent{
			data:  'one'
			retry: 0
		}
		expected: 'data: one\nretry: 0\n\n'
	},
	SseCase{
		input:    SSEEvent{
			id: '1'
		}
		expected: 'id: 1\n\n'
	},
	SseCase{
		// A line break in `id` would inject a second field, so it is removed.
		input:    SSEEvent{
			id:   'a\nid: b'
			data: 'x'
		}
		expected: 'id: aid: b\ndata: x\n\n'
	},
	SseCase{
		input:    SSEEvent{
			event: 'tick\r\nretry: 1'
			data:  'x'
		}
		expected: 'event: tickretry: 1\ndata: x\n\n'
	},
	SseCase{
		// NUL makes a browser ignore the field, so it is removed too.
		input:    SSEEvent{
			id:   'a\0b'
			data: 'x'
		}
		expected: 'id: ab\ndata: x\n\n'
	},
]

@[assert_continues]
fn test_sse_event_encode() {
	for c in sse_cases {
		got := c.input.encode() or {
			assert false, '${c.expected}: unexpected error ${err.msg()}'
			continue
		}
		assert got == c.expected, '${c.expected}: expected ${c.expected}, got ${got}'
	}
}

fn test_sse_encode_into_appends_to_an_existing_buffer() {
	// `encode_into` is documented as an append, which is what lets a caller write
	// several events into one buffer before a single write.
	mut sb := strings.new_builder(64)
	sb.write_string('data: first\n\n')
	SSEEvent{
		data: 'second'
	}.encode_into(mut sb)!
	assert sb.bytestr() == 'data: first\n\ndata: second\n\n', sb.bytestr()
}

fn test_sse_event_refuses_a_negative_retry() {
	// `retry` is a non-negative number of milliseconds, and a negative one is a
	// mistake the encoder must not send.
	if _ := SSEEvent{
		data:  'x'
		retry: -1
	}.encode() {
		assert false, 'negative retry: expected an error'
	}
	// The failed call must not leave a half event in the caller's buffer.
	mut sb := strings.new_builder(64)
	if _ := SSEEvent{
		data:  'x'
		retry: -1
	}.encode_into(mut sb) {
		assert false, 'negative retry: expected an error'
	}
	assert sb.len == 0, 'negative retry: expected an empty buffer, got ${sb.len} bytes'
}

// SseRecorder is the `io.Writer` of this file: it keeps every write whole, so a
// test can check that one event is one write. `fail` makes the next write report
// a lost client.
struct SseRecorder {
mut:
	chunks []string
	fail   bool
}

fn (mut r SseRecorder) write(chunk []u8) !int {
	if r.fail {
		return error('client is gone')
	}
	r.chunks << chunk.bytestr()
	return chunk.len
}

fn test_sse_sender_sends_one_write_per_event() {
	mut recorder := SseRecorder{}
	mut w := io.Writer(&recorder)
	mut events := sse_sender(mut w)
	events.send(SSEEvent{
		id:   '1'
		data: 'one'
	})!
	events.send(SSEEvent{
		data: 'two\nthree'
	})!
	assert recorder.chunks.len == 2, 'expected one write per event, got ${recorder.chunks.len}'
	assert recorder.chunks[0] == 'id: 1\ndata: one\n\n', recorder.chunks[0]
	assert recorder.chunks[1] == 'data: two\ndata: three\n\n', recorder.chunks[1]
}

fn test_sse_sender_reuses_its_buffer() {
	mut recorder := SseRecorder{}
	mut w := io.Writer(&recorder)
	mut events := sse_sender(mut w)
	events.send(SSEEvent{
		data: 'one'
	})!
	cap_after_first := events.buf.cap
	events.send(SSEEvent{
		data: 'two'
	})!
	assert events.buf.cap == cap_after_first, 'expected the buffer to be reused, got ${cap_after_first} then ${events.buf.cap}'
	// The second event replaced the first instead of being appended to it.
	assert events.buf.bytestr() == 'data: two\n\n', events.buf.bytestr()
}

fn test_sse_sender_comment_keeps_the_stream_alive() {
	mut recorder := SseRecorder{}
	mut w := io.Writer(&recorder)
	mut events := sse_sender(mut w)
	events.comment('ping')!
	events.comment('')!
	assert recorder.chunks.len == 2, 'expected one write per comment, got ${recorder.chunks.len}'
	assert recorder.chunks[0] == ': ping\n\n', recorder.chunks[0]
	assert recorder.chunks[1] == ':\n\n', recorder.chunks[1]
}

fn test_sse_sender_comment_strips_line_breaks() {
	// A comment is ignored by a client, but a line break inside it would end the
	// comment and start a field — the same injection as in `id`.
	mut recorder := SseRecorder{}
	mut w := io.Writer(&recorder)
	mut events := sse_sender(mut w)
	events.comment('ping\r\ndata: injected')!
	assert recorder.chunks[0] == ': pingdata: injected\n\n', recorder.chunks[0]
}

fn test_sse_sender_reports_a_failed_write() {
	mut recorder := SseRecorder{
		fail: true
	}
	mut w := io.Writer(&recorder)
	mut events := sse_sender(mut w)
	if _ := events.send(SSEEvent{
		data: 'one'
	}) {
		assert false, 'failed write: expected an error'
	}
}

// sse_run_producer runs the producer of a stream response and returns what it
// wrote, so the builder is checked without an adapter.
fn sse_run_producer(r Reply) string {
	produce := match r.body {
		Stream { r.body.produce }
		else {
			assert false, 'expected a Stream body'
			return ''
		}
	}
	if isnil(produce) {
		assert false, 'expected a producer'
		return ''
	}
	mut recorder := SseRecorder{}
	mut writer := io.Writer(&recorder)
	produce(mut writer) or { assert false, 'producer failed: ${err.msg()}' }
	return recorder.chunks.join('')
}

fn test_sse_sender_answers_an_event_stream_through_the_chain() {
	mut c := Ctx{}
	c.resp.sse(fn (mut w io.Writer) ! {
		mut events := sse_sender(mut w)
		events.send(SSEEvent{
			event: 'tick'
			data:  'one\ntwo'
		})!
		events.send(SSEEvent{
			data: 'three'
		})!
	})!
	assert header_value(c.resp.headers, 'Content-Type') == 'text/event-stream'
	assert sse_run_producer(c.resp.snapshot()) == 'event: tick\ndata: one\ndata: two\n\ndata: three\n\n'
}

fn test_sse_events_frames_without_a_writer_in_the_handler() {
	// The builder a handler should reach for: no `io.Writer` and no framing to
	// remember.
	mut c := Ctx{}
	c.resp.sse_events(fn (mut s SSESender) ! {
		s.send(SSEEvent{
			id:    '1'
			event: 'tick'
			data:  'one\ntwo'
		})!
		s.comment('ping')!
	})!
	assert header_value(c.resp.headers, 'Content-Type') == 'text/event-stream'
	assert header_value(c.resp.headers, 'Cache-Control') == 'no-cache'
	assert header_value(c.resp.headers, 'X-Accel-Buffering') == 'no'
	assert c.resp.content_type == '', 'the header block owns the type, got "${c.resp.content_type}"'
	assert sse_run_producer(c.resp.snapshot()) == 'id: 1\nevent: tick\ndata: one\ndata: two\n\n: ping\n\n'
}

fn test_sse_events_reports_a_producer_error() {
	mut c := Ctx{}
	c.resp.sse_events(fn (mut s SSESender) ! {
		s.send(SSEEvent{
			data:  'x'
			retry: -1
		})!
	})!
	// The error surfaces when the adapter runs the producer, and nothing was
	// written before it.
	mut recorder := SseRecorder{}
	mut writer := io.Writer(&recorder)
	produce := match c.resp.body {
		Stream { c.resp.body.produce }
		else {
			assert false, 'expected a Stream body'
			return
		}
	}
	if _ := produce(mut writer) {
		assert false, 'negative retry: expected an error'
	}
	assert recorder.chunks.len == 0, 'expected nothing written, got ${recorder.chunks.len} writes'
}
