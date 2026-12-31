module rt

import vix

// rt_prefix marks the lines the runtime writes to the log.
const rt_prefix = 'vix.rt: '

// serve runs a handler that owns its connection on a task until it returns, and
// returns as soon as the task is registered, so the request that detached the
// connection ends while the connection stays open. It is the runtime a handler
// that took its connection with `Ctx.detach` hands it to; the route closure
// captures the application, because a `Ctx` does not outlive the request:
//
//	app.routes(fn [app, users] (mut r vix.Router) ! {
//		r.get('/events', fn [app, users] (mut c vix.Ctx) ! {
//			mut conn := c.detach()!
//			rt.serve(app, conn, fn [users] (mut conn vix.Conn) ! {
//				users.stream(mut conn)!
//			}) or {
//				// The shutdown refused it, so this handler still owns the connection.
//				conn.close() or {}
//			}
//		})!
//	})!
//
// The runtime closes the connection when the handler returns, so the handler does
// not close it, and it copies anything it keeps, because the request arena is
// freed when the request ends. A panic inside the handler is recovered and
// logged: one connection must not take the process down. An error the handler
// returns while the application is shutting down is not logged, because the
// shutdown's own close is the expected end of the stream.
//
// `serve` fails once a shutdown has started, because that shutdown has already
// counted the handlers it waits for. Nothing is taken and nothing is closed on
// that error, so the caller answers on the connection itself — a hijack means the
// handler writes the head:
//
//	conn.write('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\n\r\n'.bytes()) or {}
//	conn.close() or {}
//
// The handler runs on a task, so it must not block the connection loop and it
// must not read the request after `serve` returns. A process with thousands of
// long-lived connections wants a reactor, not one task per connection.
pub fn serve(app &vix.App, conn vix.Conn, handler fn (mut conn vix.Conn) !) ! {
	id := app.track_detached(conn)!
	mut executor := vix.TaskExecutor(vix.ThreadExecutor{})
	executor.spawn(fn [app, id, conn, handler] () {
		run(app, id, conn, handler)
	})
}

// run is the body of the detached thread: the recover frame is the outermost, so
// a panic in the handler is logged and the release below still runs, and the
// release is the last thing the thread does, so the application knows the handler
// has returned and closes the connection if a shutdown did not.
fn run(app &vix.App, id u64, conn vix.Conn, handler fn (mut conn vix.Conn) !) {
	mut c := conn
	defer {
		if msg := recover() {
			eprintln('${rt_prefix}detached handler panicked: ${msg}')
		}
		app.release_detached(id)
	}
	handler(mut c) or {
		if !app.shutting_down() {
			eprintln('${rt_prefix}detached handler failed: ${err.msg()}')
		}
	}
}
