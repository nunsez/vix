module http2

import time
import vix
import vix.socket_server

const default_max_concurrent_streams = 100
const default_max_header_list_size = 64 * 1024

// Options is the HTTP/2 server configuration. socket_server.Options is embedded,
// so listener, buffer, timeout and TLS fields are written at the top level; the
// HTTP/2 fields set the limits the server advertises in its initial SETTINGS
// frame.
@[params]
pub struct Options {
	socket_server.Options
pub mut:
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
	if r.tls.cert != '' && r.tls.alpn.len == 0 {
		r.tls.alpn = ['h2', 'http/1.1']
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

// new returns the HTTP/2 server for `App.run`, configured with `opts`. The
// embedded socket_server.Options fields are written at the top level:
//
//	app.run(http2.new(
//		listen: [socket_server.tcp('', 8443)]
//		tls: socket_server.TlsConfig{
//			cert: '/certs/server.crt'
//			key:  '/certs/server.key'
//		}
//	))!
//
// A TLS listener defaults its ALPN list to ['h2', 'http/1.1']; plaintext
// listeners serve h2c prior knowledge, h2c Upgrade and HTTP/1.1 fallback.
pub fn new(opts Options) &Server {
	return new_server(opts)
}

// new_server returns the concrete HTTP/2 server, which delegates listener and
// lifecycle operations to the socket transport.
fn new_server(opts Options) &Server {
	resolved := opts.resolved()
	validate_options(resolved) or {
		// Validation is repeated by prepare so the error reaches App.run; keep the
		// constructor infallible like the other adapters.
	}
	mut tracker := new_task_tracker()
	mut pool := new_scratch_pool(0)
	return &Server{
		inner:        socket_server.new(resolved.Options, new_factory(resolved, tracker, pool))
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
