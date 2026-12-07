module vix

// Server is a transport adapter: it accepts connections, maps every request into
// a `RawRequest`, runs the application's chain and writes the `Response` back.
// The adapter is a value the application passes to `App.run`, so its own
// constructor configures the transport and the deployment settings arrive as
// `Options`; there is no registry and no global state.
//
// The methods take a mutable receiver, so an adapter keeps its buffers and
// connection state in the value itself. `shutdown` stops accepting new
// connections and lets the in-flight requests finish.
pub interface Server {
mut:
	run(app &App, opts Options) !
	shutdown() !
}
