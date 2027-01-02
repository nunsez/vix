module sse

import sync
import time
import vix
import vix.hub
import vix.rt

// sse_heartbeat is the comment a heartbeat writes. A comment line is the cheapest
// thing that keeps a proxy from dropping an idle stream, and an empty one is
// valid: the client ignores it.
const sse_heartbeat = ':\n\n'

// Opts configures a hub event stream. Every field is optional.
@[params]
pub struct Opts {
pub:
	// status is the status of the stream head. It must be 200..599.
	status int = 200
	// headers are appended to the head after the four a stream always carries,
	// for what a stream may add (a CORS grant). A header the head owns is an
	// error.
	headers []vix.HeaderKV
	// topics are the hub topics the stream joins before the loop watches the
	// connection, so a publish that races the attach is not lost.
	topics []string
	// heartbeat is how often an idle stream writes a comment. Zero disables it.
	// Idle means nothing was sent since the previous heartbeat, so a stream that
	// carries traffic sends none.
	heartbeat time.Duration
	// retry is the reconnection delay the stream asks a browser for, in
	// milliseconds. `none` leaves the client's delay alone.
	retry ?int
}

// StreamSink is the output of one stream: the hub client once the loop has taken
// the connection, and the bytes written before that. The hub attaches a
// connection on its own thread, so a handler that sends right after `attach`
// would otherwise race the registration; the sink holds those bytes instead of
// dropping them.
struct StreamSink {
mut:
	lock    sync.Mutex
	client  &hub.Client = unsafe { nil }
	pending []u8
	dirty   bool
}

// write appends the bytes to the stream: to the queue the loop flushes once the
// connection is attached, or straight to the hub client afterwards. It is safe
// from another thread.
fn (mut s StreamSink) write(data []u8) ! {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	if isnil(s.client) {
		// The caller's buffer is the sender's scratch and is reused by the next
		// event, so the queued copy must be the sink's own.
		s.pending << data.clone()
		return
	}
	s.client.write(data)!
}

// attach hands the sink the client the loop registered. The bytes written before
// the loop ran go out first, so the stream's order is the caller's order. The
// lock is held across the flush so a concurrent write cannot overtake the queue.
fn (mut s StreamSink) attach(client &hub.Client) ! {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	s.client = client
	pending := s.pending
	s.pending = []u8{}
	if pending.len > 0 {
		client.write(pending)!
	}
}

// mark records that the stream sent something other than a heartbeat.
fn (mut s StreamSink) mark() {
	s.lock.lock()
	s.dirty = true
	s.lock.unlock()
}

// take_dirty reports whether anything was sent since the last call and clears the
// mark, which is what a heartbeat asks: a stream that carried traffic needs no
// comment.
fn (mut s StreamSink) take_dirty() bool {
	s.lock.lock()
	dirty := s.dirty
	s.dirty = false
	s.lock.unlock()
	return dirty
}

// ConnWriter is the `io.Writer` the event sender writes into, so the encoder, its
// reused buffer and the comment sanitizer are the core's and not a second copy.
struct ConnWriter {
mut:
	sink &StreamSink
}

fn (mut w ConnWriter) write(data []u8) !int {
	w.sink.write(data)!
	return data.len
}

// Stream is one event stream attached to the hub. It is a handle: `send` and
// `comment` may be called from another thread, and a stream's own lock keeps two
// threads from interleaving their events. A stream is valid until its connection
// ends; a send after that returns the hub's error and writes nothing.
pub struct Stream {
mut:
	opts   Opts
	lock   sync.Mutex
	sink   &StreamSink
	sender vix.SSESender
	retry  string
}

// attach turns a detached connection into an event stream and hands it to the
// hub. It writes the head `rt.sse_head` builds, so the type and the framing of
// the stream are the runtime's and not a handler's, then registers the connection
// on the loop and returns the handle events are sent through.
//
// The connection must also be a `hub.Conn`: an adapter's takeover connection is
// one, and `test.MemoryConn` is not, because the loop watches a descriptor.
//
// A detached connection has no other owner, so every error closes it: a handler
// that propagates the error leaks nothing. A caller that wants to answer a
// refusal itself validates first — `rt.sse_head` is public — and calls attach
// only after.
//
//	mut conn := c.detach()!
//	mut events := sse.attach(loop, conn, topics: ['news'], heartbeat: 15 * time.second)!
//	events.send(vix.SSEEvent{data: 'hello'})!
pub fn attach(loop &hub.Pool, conn vix.Conn, opts Opts) !&Stream {
	// The head is built before a byte is written, so a bad status or a header the
	// head owns is refused with nothing sent. `writer` keeps the byte-stream
	// contract: the `!is` check below narrows `conn` to the reactor's smaller one,
	// which has no `write` and no `close`.
	mut writer := conn
	head := rt.sse_head(opts.status, opts.headers) or {
		close_quietly(writer)
		return err
	}
	// The reconnection delay is encoded here, before anything is written, so a
	// negative value is refused without writing a byte. It is written by the loop
	// rather than by the sender, because the sender's buffer is the one a `send`
	// on another thread is using.
	retry := if delay := opts.retry {
		vix.SSEEvent{
			retry: delay
		}.encode() or {
			close_quietly(writer)
			return err
		}
	} else {
		''
	}
	if conn !is hub.Conn {
		close_quietly(writer)
		return error('sse: the connection cannot be attached to the hub')
	}
	mut hub_conn := conn as hub.Conn
	writer.write(head) or {
		close_quietly(writer)
		return err
	}
	sink := &StreamSink{}
	// The caller detaches the connection, so the stream itself is already the
	// ordinary heap's; its topic list may still be the caller's, built before that
	// detach, and `opened` reads it on the loop thread. The headers were rendered
	// into the head above and are not kept.
	stream_opts := Opts{
		...opts
		topics:  opts.topics.map(|t| t.clone())
		headers: []vix.HeaderKV{}
	}
	mut stream := &Stream{
		opts:  stream_opts
		sink:  sink
		retry: retry
	}
	stream.sender = vix.sse_sender(mut ConnWriter{
		sink: sink
	})
	// The attach runs on the loop thread: the caller is a request worker and the
	// hub's state belongs to the loop.
	loop.post(fn [mut stream, hub_conn] (mut h hub.Hub) {
		h.attach(hub_conn, hub.Handler{
			on_open: fn [mut stream] (mut cl hub.Client) {
				stream.opened(mut cl)
			}
			on_tick: fn [mut stream] (mut cl hub.Client) {
				stream.tick()
			}
			tick:    stream.opts.heartbeat
		}) or {
			eprintln('sse: attach failed: ${err.msg()}')
			mut failed := hub_conn
			failed.close() or { eprintln('sse: close failed: ${err.msg()}') }
		}
	})
	return stream
}

// send writes one event to the stream. A negative retry is an error and writes
// nothing.
pub fn (mut s Stream) send(e vix.SSEEvent) ! {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	s.sink.mark()
	s.sender.send(e)!
}

// comment writes a comment line, which a client ignores: the keep-alive an
// application sends when it has nothing to say. The heartbeat does the same on its
// own schedule.
pub fn (mut s Stream) comment(text string) ! {
	s.lock.lock()
	defer {
		s.lock.unlock()
	}
	s.sink.mark()
	s.sender.comment(text)!
}

// opened runs on the loop once the connection is registered: it releases the
// bytes a handler wrote before the loop ran, sets the reconnection delay and joins
// the topics.
fn (mut s Stream) opened(mut cl hub.Client) {
	s.sink.attach(&cl) or { eprintln('sse: the queued events could not be flushed: ${err.msg()}') }
	if s.retry != '' {
		s.sink.write(s.retry.bytes()) or {}
	}
	for topic in s.opts.topics {
		cl.subscribe(topic) or {}
	}
}

// close_quietly closes a connection the stream could not take. The close's own
// error is dropped: the caller is about to be told what went wrong, and a failed
// close has nothing left to release.
fn close_quietly(conn vix.Conn) {
	mut c := conn
	c.close() or { return }
}

// tick runs on the loop at the heartbeat interval: it writes a comment only when
// nothing else went out since the previous tick.
fn (mut s Stream) tick() {
	if s.sink.take_dirty() {
		return
	}
	s.sink.write(sse_heartbeat.bytes()) or {}
}
