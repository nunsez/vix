module http1

import time
import vix
import vix.socket_server

// Server adapts the socket transport to the HTTP/1 protocol.
pub struct Server {
	inner &socket_server.Server
}

// new returns the HTTP/1 server for `App.run`, configured with `opts`:
//
//	app.run(http1.new(listen: [socket_server.tcp('', 8080)], max_conns: 2048))!
//
// The application keeps the settings it owns — `App.configure`, the environment,
// the signals, the graceful stop and the hub loop — and passes them to `App.run`;
// `opts` carries the listener addresses (`socket_server.tcp` and
// `socket_server.unix`), buffers, connection limit, timeouts and `tls`
// (`socket_server.TlsConfig`) with the certificate pair and ALPN preference list.
pub fn new(opts socket_server.Options) &Server {
	return new_server(opts)
}

// new_server returns the concrete HTTP/1 server. Tests in this package use it to
// inspect the bound address and live connection count.
fn new_server(opts socket_server.Options) &Server {
	return &Server{
		inner: socket_server.new(opts, Factory{})
	}
}

// prepare binds the listeners and creates the worker loops.
pub fn (mut s Server) prepare(app &vix.App, opts vix.Options) ! {
	s.inner.prepare(app, opts)!
}

// run starts the transport and serves until shutdown.
pub fn (mut s Server) run(app &vix.App, opts vix.Options) ! {
	s.inner.run(app, opts)!
}

// shutdown stops accepting, closes the connections and waits for the transport
// to become quiescent, bounded by timeout.
pub fn (mut s Server) shutdown(timeout time.Duration) ! {
	s.inner.shutdown(timeout)!
}

// bound_addr returns the address the first listener bound to.
pub fn (mut s Server) bound_addr() string {
	return s.inner.bound_addr()
}

// live returns how many connections the server is serving when max_conns is set.
pub fn (s &Server) live() int {
	return s.inner.live()
}
