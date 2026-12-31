module socket_server

import hub

// Protocol is the per-connection protocol state machine driven by the transport
// loop. The transport owns the socket, TLS session, buffers, timers and
// lifecycle; the protocol owns framing, parsing and response serialization.
pub interface Protocol {
mut:
	// on_data handles plaintext bytes appended to `c.read` and may append to
	// `c.out`, set `c.closing`, call `c.flush` or finish the connection.
	on_data(mut c Connection, mut h hub.Hub) !
	// on_write is called after the transport flushed queued output.
	on_write(mut c Connection, mut h hub.Hub) !
	// on_full is called when the read buffer has no space. It returns true when
	// the protocol grew the buffer with `c.grow_read`, false when it answered
	// and/or finished the connection.
	on_full(mut c Connection, mut h hub.Hub) bool
	// is_read_idle reports whether the connection holds no partial request, so
	// the transport may return its read buffer to the lane pool.
	is_read_idle() bool
	// on_read_idle clears borrowed request views before the read buffer returns
	// to the pool.
	on_read_idle(mut c Connection)
	// on_close releases protocol-owned connection state before the transport
	// recycles the connection.
	on_close(mut c Connection)
	// state_ptr returns the protocol's per-connection state pointer for tests.
	state_ptr() voidptr
}

// ProtocolFactory creates the protocol's per-worker state and per-connection
// state. The transport calls `new_worker` once per event loop,
// `new_connection` for every accepted connection with the ALPN protocol the TLS
// handshake selected (empty for plaintext and for a client that offered none)
// and `refuse` for a connection rejected by the connection limit.
pub interface ProtocolFactory {
	new_worker(opts Options, body_buffer_max int) voidptr
	new_connection(worker voidptr, mut c Connection, alpn string) !Protocol
	free_worker(worker voidptr)
	refuse(fd int, opts Options)
}
