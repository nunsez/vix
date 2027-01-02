module vix

import io
import strings

// SSEEvent is one server-sent event: the four fields of the event-stream format,
// in the order the encoder writes them. A field left at its zero value is not
// written, and an event with no `data` is not dispatched by a browser, so a
// message that must reach a listener needs `data`.
//
// `retry` is optional because `0` is a value: it asks the browser to reconnect
// at once, while an unset `retry` leaves the reconnection delay alone. A
// negative value is refused, because the format allows only a non-negative
// number of milliseconds.
//
//	c.resp.sse_events(fn (mut s vix.SSESender) ! {
//		s.send(vix.SSEEvent{id: '7', event: 'tick', data: 'one\ntwo'})!
//	})!
pub struct SSEEvent {
pub mut:
	id    string
	event string
	data  string
	retry ?int
}

// encode returns the wire form of the event, ready to be written to an
// event-stream response. It is the convenience form: `encode_into` writes into a
// buffer the caller reuses, and that is what `SSESender.send` uses.
//
// An event is one `data:` line per line of `data` and a blank line that ends it.
// `\r\n` and a lone `\r` are line endings too, so a value that carries them is
// still one event. `id` and `event` must be single-line, so `\r`, `\n` and NUL
// are removed from them: a line break there would inject a field the caller did
// not send, which is how a user-supplied value turns into a second event.
pub fn (e SSEEvent) encode() !string {
	mut sb := strings.new_builder(128)
	e.encode_into(mut sb)!
	return sb.str()
}

// encode_into appends the wire form of the event to `sb`, reusing its buffer, so
// a stream of events costs no allocation per event once the buffer has grown.
// A negative `retry` is the only error, and it is reported before anything is
// written, so a failed call leaves `sb` untouched.
pub fn (e SSEEvent) encode_into(mut sb strings.Builder) ! {
	if retry := e.retry {
		if retry < 0 {
			return error('sse: retry must not be negative, got ${retry}')
		}
	}
	if e.id != '' {
		sb.write_string('id: ')
		sse_write_single_line(mut sb, e.id)
		sb.write_u8(`\n`)
	}
	if e.event != '' {
		sb.write_string('event: ')
		sse_write_single_line(mut sb, e.event)
		sb.write_u8(`\n`)
	}
	if e.data != '' {
		sse_write_data(mut sb, e.data)
	}
	if retry := e.retry {
		sb.write_string('retry: ')
		sb.write_string(retry.str())
		sb.write_u8(`\n`)
	}
	sb.write_u8(`\n`)
}

// sse_write_single_line appends `value` without the bytes that would end the
// field early: `\r` and `\n` would start a new field, and NUL makes a browser
// ignore the value.
fn sse_write_single_line(mut sb strings.Builder, value string) {
	mut start := 0
	for i, c in value {
		if c == `\r` || c == `\n` || c == 0 {
			if i > start {
				sb.write_string(unsafe { value.substr_unsafe(start, i) })
			}
			start = i + 1
		}
	}
	if start < value.len {
		sb.write_string(unsafe { value.substr_unsafe(start, value.len) })
	}
}

// sse_write_data appends one `data:` line per line of `data`. A bare newline
// inside the value would end the event early, so the split is what keeps a
// multi-line payload in one event; the scan is over the bytes, so a value with no
// line break costs one comparison per byte and no allocation.
fn sse_write_data(mut sb strings.Builder, data string) {
	mut start := 0
	mut i := 0
	for i < data.len {
		c := data[i]
		if c == `\r` || c == `\n` {
			sb.write_string('data: ')
			if i > start {
				sb.write_string(unsafe { data.substr_unsafe(start, i) })
			}
			sb.write_u8(`\n`)
			if c == `\r` && i + 1 < data.len && data[i + 1] == `\n` {
				i++
			}
			start = i + 1
		}
		i++
	}
	sb.write_string('data: ')
	if start < data.len {
		sb.write_string(unsafe { data.substr_unsafe(start, data.len) })
	}
	sb.write_u8(`\n`)
}

// SSESender writes events to an event-stream body. It holds the buffer one
// event is encoded into, so a stream of events reuses it instead of allocating
// per event. It is not an `io.Writer`: an event is framed as a whole, which a
// byte-level write would let a caller break. The writer it wraps is the one the
// adapter handed to the producer, so the same contract applies: a `write` either
// writes everything or returns an error, and an error means the client is gone.
pub struct SSESender {
mut:
	w   io.Writer
	buf strings.Builder
}

// sse_sender wraps the writer of an event-stream producer. Use it inside a
// `Stream` producer, where the adapter's writer is available; `Response.sse_events`
// does this for the common case:
//
//	c.resp.sse(fn (mut w io.Writer) ! {
//		mut events := vix.sse_sender(mut w)
//		for i in 1 .. 4 {
//			events.send(vix.SSEEvent{data: 'tick ${i}'})!
//		}
//	})!
pub fn sse_sender(mut w io.Writer) SSESender {
	return SSESender{
		w:   w
		buf: strings.new_builder(128)
	}
}

// send encodes one event and writes it in a single call, so an adapter frames it
// as one chunk. A negative `retry` is an error and writes nothing.
pub fn (mut s SSESender) send(e SSEEvent) ! {
	s.buf.clear()
	e.encode_into(mut s.buf)!
	s.w.write(s.buf)!
}

// comment writes a comment line, which a client ignores. It is the keep-alive of
// an event stream: a proxy or a load balancer drops a connection that carries
// nothing for long enough, and a comment is the cheapest thing that keeps it
// alive. `text` loses `\r`, `\n` and NUL like `id` and `event`, so a value
// cannot end the comment and start a field:
//
//	events.comment('ping')!
//
// writes `: ping` and a blank line.
pub fn (mut s SSESender) comment(text string) ! {
	s.buf.clear()
	s.buf.write_u8(`:`)
	if text != '' {
		s.buf.write_u8(` `)
		sse_write_single_line(mut s.buf, text)
	}
	s.buf.write_string('\n\n')
	s.w.write(s.buf)!
}
