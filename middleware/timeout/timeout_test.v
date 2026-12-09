module timeout

import time
import vix
import vix.test

// TimeoutState is the application struct the middleware tests hand to `vix.new`.
// The middleware needs an application to run in and nothing else.
struct TimeoutState {}

// timeout_app builds an application with the middleware installed globally and
// three routes: a cheap one, a slow one and one that reports the budget it sees.
fn timeout_app(opts TimeoutOpts) !&vix.App {
	app := vix.new(&TimeoutState{})
	app.use(new(opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/health', fn (mut c vix.Ctx) ! {
			c.resp.text('ok')
		})!
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(50 * time.millisecond)
			c.resp.text('slow')
		})!
		r.get('/budget', fn (mut c vix.Ctx) ! {
			left := c.req.remaining()
			c.resp.text('${left > 0 && left <= 2 * time.second}')
		})!
	})!
	return app
}

fn test_a_request_over_its_budget_is_a_504() {
	app := timeout_app(duration: 5 * time.millisecond)!
	mut client := test.new(app)
	r := client.get('/slow')
	assert r.status() == 504, 'expected 504, got ${r.status()}'
	assert r.text().contains('request_timeout'), 'expected the code request_timeout, got "${r.text()}"'
}

fn test_a_request_inside_its_budget_keeps_its_response() {
	app := timeout_app(duration: 30 * time.second)!
	mut client := test.new(app)
	r := client.get('/health')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text() == 'ok', 'expected "ok", got "${r.text()}"'
}

fn test_the_handler_sees_the_narrowed_budget() {
	app := timeout_app(duration: 2 * time.second)!
	mut client := test.new(app)
	r := client.get('/budget')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.text() == 'true', 'expected the narrowed budget, got "${r.text()}"'
}

fn test_a_shorter_application_deadline_is_not_extended() {
	app := vix.new(&TimeoutState{})
	app.configure(
		limits: vix.Limits{
			request_timeout: 5 * time.millisecond
		}
	)
	app.use(new(duration: 30 * time.second))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(50 * time.millisecond)
			c.resp.text('slow')
		})!
	}) or { panic(err.msg()) }
	mut client := test.new(app)
	r := client.get('/slow')
	assert r.status() == 504, 'expected the application deadline to win, got ${r.status()}'
}

fn test_a_group_budget_does_not_apply_outside_the_group() {
	app := vix.new(&TimeoutState{})
	mw := new(duration: 5 * time.millisecond)
	app.routes(fn [mw] (mut r vix.Router) ! {
		r.group('/api', fn [mw] (mut g vix.Group) ! {
			g.use(mw)
			g.get('/slow', fn (mut c vix.Ctx) ! {
				time.sleep(50 * time.millisecond)
				c.resp.text('slow')
			})!
		})!
		r.get('/slow', fn (mut c vix.Ctx) ! {
			time.sleep(50 * time.millisecond)
			c.resp.text('slow')
		})!
	})!
	mut client := test.new(app)
	inside := client.get('/api/slow')
	outside := client.get('/slow')
	assert inside.status() == 504, 'expected the group budget to apply, got ${inside.status()}'
	assert outside.status() == 200, 'expected the route outside the group to answer, got ${outside.status()}'
}

fn test_a_request_that_matches_no_route_is_answered() {
	app := timeout_app(duration: 2 * time.second)!
	mut client := test.new(app)
	r := client.get('/missing')
	assert r.status() == 404, 'expected 404, got ${r.status()}'
}

fn test_a_non_positive_duration_is_rejected() {
	assert rejects(TimeoutOpts{}), 'expected a panic for an unset duration'
	assert rejects(TimeoutOpts{
		duration: -time.second
	}), 'expected a panic for a negative duration'
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and a function that recovers returns the zero
// value of its result type, so the answer travels through a pointer.
fn rejects(opts TimeoutOpts) bool {
	mut panicked := false
	panics(&panicked, fn [opts] () {
		new(opts)
	})
	return panicked
}

fn panics(out &bool, f fn ()) {
	defer {
		if _ := recover() {
			unsafe {
				*out = true
			}
		}
	}
	f()
}
