module rt

import strings
import vix
import vix.test

// HeadCase is one pinned head: the status and the extra headers the caller
// supplies, against the bytes that go on the wire.
struct HeadCase {
	name     string
	status   int
	headers  []vix.HeaderKV
	expected string
}

const head_cases = [
	HeadCase{
		name:     'default'
		status:   200
		headers:  []vix.HeaderKV{}
		expected: 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Accel-Buffering: no\r\n\r\n'
	},
	HeadCase{
		name:     'extra headers in order'
		status:   503
		headers:  [
			vix.HeaderKV{
				key:   'X-CORS'
				value: '*'
			},
			vix.HeaderKV{
				key:   'Retry-After'
				value: '30'
			},
		]
		expected: 'HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Accel-Buffering: no\r\nX-CORS: *\r\nRetry-After: 30\r\n\r\n'
	},
	HeadCase{
		name:     'another status'
		status:   404
		headers:  []vix.HeaderKV{}
		expected: 'HTTP/1.1 404 Not Found\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Accel-Buffering: no\r\n\r\n'
	},
	HeadCase{
		name:     'extended cache control'
		status:   200
		headers:  [
			vix.HeaderKV{
				key:   'Cache-Control'
				value: 'no-cache, no-transform'
			},
		]
		expected: 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Accel-Buffering: no\r\nCache-Control: no-cache, no-transform\r\n\r\n'
	},
]

@[assert_continues]
fn test_the_head_is_pinned() {
	for case in head_cases {
		head := sse_head(case.status, case.headers)!
		assert head.bytestr() == case.expected, '${case.name}: expected "${case.expected}", got "${head.bytestr()}"'
	}
}

// PhraseCase is one status line: the code against the phrase the head writes for
// it.
struct PhraseCase {
	status   int
	expected string
}

const phrase_cases = [
	PhraseCase{
		status:   200
		expected: 'HTTP/1.1 200 OK\r\n'
	},
	PhraseCase{
		status:   404
		expected: 'HTTP/1.1 404 Not Found\r\n'
	},
	PhraseCase{
		status:   503
		expected: 'HTTP/1.1 503 Service Unavailable\r\n'
	},
	PhraseCase{
		status:   599
		expected: 'HTTP/1.1 599 Unknown\r\n'
	},
]

@[assert_continues]
fn test_the_status_line_carries_a_phrase() {
	for case in phrase_cases {
		text := sse_head(case.status, [])!.bytestr()
		end := text.index('\r\n') or { -1 }
		line := text[..end] + '\r\n'
		assert line == case.expected, 'status ${case.status}: expected "${case.expected}", got "${line}"'
	}
}

// BadHeaderCase is one header the head must refuse.
struct BadHeaderCase {
	name  string
	key   string
	value string
}

const bad_header_cases = [
	BadHeaderCase{
		name:  'line break in the value'
		key:   'X-Note'
		value: 'one\r\ntwo'
	},
	BadHeaderCase{
		name:  'bare newline in the value'
		key:   'X-Note'
		value: 'one\ntwo'
	},
	BadHeaderCase{
		name:  'line break in the name'
		key:   'X-Note\r\nX-Injected'
		value: 'one'
	},
	BadHeaderCase{
		name:  'empty name'
		key:   ''
		value: 'one'
	},
	BadHeaderCase{
		name:  'content type'
		key:   'Content-Type'
		value: 'text/plain'
	},
	BadHeaderCase{
		name:  'connection'
		key:   'connection'
		value: 'keep-alive'
	},
	BadHeaderCase{
		name:  'content length'
		key:   'Content-Length'
		value: '3'
	},
	BadHeaderCase{
		name:  'transfer encoding'
		key:   'Transfer-Encoding'
		value: 'chunked'
	},
	BadHeaderCase{
		name:  'accel buffering'
		key:   'X-Accel-Buffering'
		value: 'yes'
	},
]

@[assert_continues]
fn test_a_header_the_head_cannot_write_is_refused() {
	for case in bad_header_cases {
		head := sse_head(200, [
			vix.HeaderKV{
				key:   case.key
				value: case.value
			},
		]) or { continue }
		assert false, '${case.name}: expected an error, got "${head.bytestr()}"'
	}
}

fn test_a_status_outside_the_range_is_refused() {
	mut refused := false
	sse_head(199, []) or { refused = true }
	assert refused, 'a status below 200 must be an error'
	refused = false
	sse_head(600, []) or { refused = true }
	assert refused, 'a status above 599 must be an error'
}

// test_three_events_and_a_close_through_a_memory_conn proves the shape a handler
// writes: the head, three encoded events and the close.
fn test_three_events_and_a_close_through_a_memory_conn() ! {
	mut conn := &test.MemoryConn{}
	head := sse_head(200, [])!
	conn.write(head)!
	mut buf := strings.new_builder(128)
	for i in 1 .. 4 {
		buf.clear()
		vix.SSEEvent{
			data: 'tick ${i}'
		}.encode_into(mut buf)!
		conn.write(buf)!
	}
	conn.close()!
	expected := head.bytestr() + 'data: tick 1\n\ndata: tick 2\n\ndata: tick 3\n\n'
	assert conn.writes.bytestr() == expected, 'expected the head and three events, got "${conn.writes.bytestr()}"'
	assert conn.closed, 'the handler must close the stream'
}
