module http2

import time
import vix
import vix.socket_server

const default_max_concurrent_streams = 100
const default_max_header_list_size = 64 * 1024

// Options is the HTTP/2 server configuration. The transport fields configure the
// listener, buffers, timeouts and TLS like `socket_server.Options`; the HTTP/2
// fields set the limits the server advertises in its initial SETTINGS frame.
@[params]
pub struct Options {
pub mut:
	// listen is the list of listener addresses; at least one is required.
	listen []socket_server.Address
	// read_buffer is the read buffer each connection is accepted with.
	read_buffer int
	// write_buffer is the output buffer size used for backpressure accounting.
	write_buffer int
	// max_conns is the maximum number of simultaneous connections; zero means
	// unlimited.
	max_conns      int
	idle_timeout   time.Duration
	header_timeout time.Duration
	// tls_cert is the PEM certificate chain path. Empty disables TLS.
	tls_cert string
	// tls_key is the PEM private key path. Required when tls_cert is set.
	tls_key string
	// alpn is the ALPN preference list. Empty defaults to ['h2', 'http/1.1'] so a
	// TLS listener offers HTTP/2 and falls back to HTTP/1.1.
	alpn []string
	// unlink_existing removes a stale Unix socket at the path before binding.
	unlink_existing bool
	// max_concurrent_streams is the SETTINGS_MAX_CONCURRENT_STREAMS value the
	// server advertises. Zero defaults to 100.
	max_concurrent_streams int
	// initial_window_size is the SETTINGS_INITIAL_WINDOW_SIZE value the server
	// advertises. Zero defaults to 65535.
	initial_window_size int
	// max_frame_size is the largest frame the server accepts. Zero defaults to
	// 16384.
	max_frame_size int
	// header_table_size is the SETTINGS_HEADER_TABLE_SIZE value the server
	// advertises. Zero defaults to 4096.
	header_table_size int
	// max_header_list_size is the SETTINGS_MAX_HEADER_LIST_SIZE value the server
	// advertises and enforces on decoded request headers. Zero defaults to 64 KiB.
	max_header_list_size int
	// executor runs request tasks. Nil uses the default ThreadExecutor; an M:N
	// scheduler or a test replaces it without changing Ctx or the loop.
	executor vix.TaskExecutor = vix.ThreadExecutor{}
}

// resolved returns `o` with every unset field replaced by its default and checks
// the HTTP/2 settings bounds.
fn (o Options) resolved() Options {
	mut r := o
	if r.max_concurrent_streams <= 0 {
		r.max_concurrent_streams = default_max_concurrent_streams
	}
	if r.initial_window_size <= 0 {
		r.initial_window_size = default_initial_window_size
	}
	if r.max_frame_size <= 0 {
		r.max_frame_size = default_max_frame_size
	}
	if r.header_table_size <= 0 {
		r.header_table_size = 4096
	}
	if r.max_header_list_size <= 0 {
		r.max_header_list_size = default_max_header_list_size
	}
	if r.alpn.len == 0 {
		r.alpn = ['h2', 'http/1.1']
	}
	if r.executor == vix.TaskExecutor(unsafe { nil }) {
		r.executor = vix.ThreadExecutor{}
	}
	return r
}

fn validate_options(opts Options) ! {
	if opts.max_concurrent_streams <= 0 || opts.max_concurrent_streams > int(max_stream_id) {
		return error('vix/http2: Options.max_concurrent_streams is out of range')
	}
	if opts.initial_window_size <= 0 || opts.initial_window_size > int(max_window_size) {
		return error('vix/http2: Options.initial_window_size is out of range')
	}
	if opts.max_frame_size < default_max_frame_size || opts.max_frame_size > max_frame_size_limit {
		return error('vix/http2: Options.max_frame_size is out of range')
	}
	if opts.header_table_size <= 0 || opts.header_table_size > int(max_window_size) {
		return error('vix/http2: Options.header_table_size is out of range')
	}
	if opts.max_header_list_size <= 0 {
		return error('vix/http2: Options.max_header_list_size must be positive')
	}
	for proto in opts.alpn {
		if proto.len == 0 || proto.len > 255 {
			return error('vix/http2: Options.alpn contains an invalid protocol name')
		}
	}
}

fn (o Options) transport() socket_server.Options {
	return socket_server.Options{
		read_buffer:     o.read_buffer
		write_buffer:    o.write_buffer
		max_conns:       o.max_conns
		idle_timeout:    o.idle_timeout
		header_timeout:  o.header_timeout
		listen:          o.listen
		tls_cert:        o.tls_cert
		tls_key:         o.tls_key
		alpn:            o.alpn
		unlink_existing: o.unlink_existing
	}
}

// Server is the HTTP/2 transport adapter driven by `App.run`. It owns the
// socket transport, accepts h2 over TLS ALPN or plaintext prior knowledge, and
// falls back to HTTP/1.1 on the same listener when the connection is not h2.
@[heap]
pub struct Server {
mut:
	inner        &socket_server.Server
	opts         Options
	tracker      &TaskTracker
	scratch_pool &ScratchPool
	quiesced     bool
}

// new returns the HTTP/2 server for `App.run`, configured with `opts`.
pub fn new(opts Options) vix.Server {
	return new_server(opts)
}

// new_server returns the concrete HTTP/2 server, which delegates listener and
// lifecycle operations to the socket transport.
pub fn new_server(opts Options) &Server {
	resolved := opts.resolved()
	validate_options(resolved) or {
		// Validation is repeated by prepare so the error reaches App.run; keep the
		// constructor infallible like the other adapters.
	}
	mut tracker := new_task_tracker()
	mut pool := new_scratch_pool(0)
	return &Server{
		inner:        socket_server.new_server(resolved.transport(), new_factory(resolved, tracker, pool))
		opts:         resolved
		tracker:      tracker
		scratch_pool: pool
	}
}

// prepare binds the listeners and creates the worker loops.
pub fn (mut s Server) prepare(app &vix.App, opts vix.Options) ! {
	validate_options(s.opts)!
	s.inner.prepare(app, opts)!
}

// run starts the transport and serves until shutdown.
pub fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	validate_options(s.opts)!
	s.inner.run(app, opts)!
}

// shutdown stops accepting, closes the connections, waits for every request task
// to finish and then frees the shared scratch pool. A timeout leaves the pool
// alive because a live task may still use it.
pub fn (mut s Server) shutdown(timeout time.Duration) ! {
	deadline := time.sys_mono_now() + u64(if timeout > 0 { timeout } else { 0 })
	s.tracker.begin_shutdown()
	s.inner.shutdown(timeout)!
	if !s.tracker.wait_until(deadline) {
		return error('vix/http2: shutdown timed out waiting for request tasks')
	}
	if !s.quiesced {
		s.quiesced = true
		s.scratch_pool.free_all()
	}
}

// bound_addr returns the address the first listener bound to.
pub fn (mut s Server) bound_addr() string {
	return s.inner.bound_addr()
}

// live returns how many connections the transport is serving when max_conns is
// set.
pub fn (s &Server) live() int {
	return s.inner.live()
}
