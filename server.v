module vix

// Server is a transport adapter: it accepts connections, maps every request into
// a `RawRequest`, runs the application's chain and writes the `Reply` back.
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
//
// A request body is read once, by the handler, so an adapter that streams one must
// check `RawRequest.body_drained()` after the request: a false answer means the
// handler left bytes on the wire, and the adapter must either read them with
// `discard_body` or close the connection instead of reusing it. An adapter that
// buffers the whole body before the handler runs has nothing left to drain.
pub interface Server {
mut:
	run(app &App, opts Options) !
	shutdown() !
}

// HubPreparer is an optional hook an adapter implements when it shares the
// application's hub loops. `App.run` calls it before it starts the hub thread, so
// the adapter can install its worker and transport on each loop while the loops
// are still idle; `run` then starts accepting. An adapter that owns its loops
// does not need the hook.
pub interface HubPreparer {
mut:
	prepare(app &App, opts Options) !
}
