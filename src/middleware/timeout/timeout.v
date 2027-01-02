module timeout

import time
import vix

// TimeoutOpts configures the timeout middleware. `duration` has no default: a
// middleware that does not say how long it allows would only repeat the
// application-wide deadline.
@[params]
pub struct TimeoutOpts {
pub:
	// duration is the budget a request covered by the middleware may take. It
	// must be positive.
	duration time.Duration
}

// new returns a middleware that narrows the request deadline to `opts.duration`
// for every request it covers, and never widens it: a request whose application
// deadline is earlier keeps the earlier one.
//
// A handler cannot be interrupted, so the deadline is not a kill: the handler
// runs to its end, and the dispatcher replaces a response built after the
// deadline with a 504 `request_timeout`. What the middleware adds to the
// application-wide deadline is a smaller budget for one scope — a group of slow
// routes, for example — and a `remaining()` a handler can hand to a dependency,
// so a handler that checks `timed_out()` can stop its own work early.
//
// Installed with `App.use`, it narrows every request, a 404 included; installed
// on a group, only the group's matched routes. A shorter budget must be set
// before the handler runs, which is why the middleware narrows the deadline
// before `next` and does nothing after it.
//
//	app := vix.new(&State{})
//	app.use(timeout.new(duration: 2 * time.second))
pub fn new(opts TimeoutOpts) vix.Middleware {
	if opts.duration <= 0 {
		panic('vix.middleware.timeout: TimeoutOpts.duration must be positive, got ${opts.duration}')
	}
	duration := opts.duration
	return vix.middleware(fn [duration] (next vix.Handler) vix.Handler {
		return fn [duration, next] (mut c vix.Ctx) ! {
			c.req.shorten_deadline(duration)
			next(mut c)!
		}
	})
}
