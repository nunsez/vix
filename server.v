module vix

// Server is a transport adapter: it accepts connections, maps every request into
// a `RawRequest`, runs the application's chain and writes the `Response` back.
// The adapter is a value the application passes to `App.run`, so its own
// constructor configures the transport and the deployment settings arrive as
// `Options`; there is no registry and no global state.
//
// The methods take a mutable receiver, so an adapter keeps its buffers and
// connection state in the value itself, and it is passed to `run` as a pointer:
// a value adapter would lose every mutation `shutdown` makes.
//
// `shutdown` stops accepting new connections and lets the in-flight requests
// finish, and it makes `run` return. It is called from another goroutine than
// `run` — by `App.stop`, which a termination signal reaches — so an adapter must
// keep its own state safe for that. `App` answers the requests that still arrive
// with a 503 and waits up to `shutdown_timeout` for the running ones before `run`
// returns.
pub interface Server {
mut:
	run(app &App, opts Options) !
	shutdown() !
}
