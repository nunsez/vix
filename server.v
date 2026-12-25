module vix

import time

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
// The adapter owns the lifecycle of every request and connection task it starts.
// The core keeps no request counter: `App` only refuses new requests with a 503
// once a shutdown starts, and the adapter proves quiescence by joining its own
// tasks. This is what keeps the contract valid when requests run on green threads
// rather than one thread per connection.
//
// `shutdown(timeout)` stops accepting new connections and waits for every request
// handler and connection task the adapter owns to finish, bounded by `timeout`:
// the remaining part of the application's `shutdown_timeout`, or zero when the
// deadline has already passed. It returns success only when the adapter is
// quiescent: no request is running, no connection task is alive, and `run` either
// has returned or will return without accepting another connection. If the
// timeout expires first, it returns an error; it must then leave every object a
// live task can still touch allocated, because freeing it would be a use-after-free
// under `-gc none -prealloc`. A second or concurrent call is safe: each caller
// waits for the same quiescence with its own timeout, and a call after quiescence
// returns success. A call before `run` is remembered, so a later `run` returns
// without serving.
//
// It is called from another goroutine than `run` — by `App.stop`, which a
// termination signal reaches — so an adapter must keep its own state safe for
// that. `App` answers requests that still arrive with a 503 while the adapter
// drains.
//
// A request body is read once, by the handler, so an adapter that streams one must
// check `RawRequest.body_drained()` after the request: a false answer means the
// handler left bytes on the wire, and the adapter must either read them with
// `discard_body` or close the connection instead of reusing it. An adapter that
// buffers the whole body before the handler runs has nothing left to drain.
pub interface Server {
mut:
	run(app &App, opts Options) !
	shutdown(timeout time.Duration) !
}

// HubPreparer is an optional hook an adapter implements when it shares the
// application's hub loops. `App.run` calls it before it starts the hub thread, so
// the adapter can install its worker and transport on each loop while the loops
// are still idle; `run` then starts accepting. An adapter that owns its loops does
// not need the hook.
pub interface HubPreparer {
mut:
	prepare(app &App, opts Options) !
}
