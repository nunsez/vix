module rate_limit

import time
import vix
import vix.test

// RateAppState is the application struct the middleware tests hand to `vix.new`.
@[heap]
struct RateAppState {
mut:
	hits int
}

fn (mut s RateAppState) hit() {
	s.hits++
}

// RateLimitClock is a monotonic clock a test advances itself, so a window is
// exercised without sleeping.
struct RateLimitClock {
mut:
	now i64 = 1_000_000_000
}

// rate_limit_clock_fn returns the function the limiter reads the clock from. The
// closure captures the pointer, so a test that moves the clock moves the limiter.
fn rate_limit_clock_fn(clock &RateLimitClock) fn () i64 {
	return fn [clock] () i64 {
		return clock.now
	}
}

// rate_limit_app builds an application with the middleware installed globally and
// two routes: one that answers and one that fails.
fn rate_limit_app(opts RateLimitOpts) !&vix.App {
	app := vix.new(&RateAppState{})
	app.use(new(opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/ok', fn (mut c vix.Ctx) ! {
			c.app[RateAppState]().hit()
			c.resp.text('ok')
		})!
		r.get('/boom', fn (mut _ vix.Ctx) ! {
			return vix.fail(status: 500, code: 'boom', message: 'boom')
		})!
	})!
	return app
}

fn test_the_limit_allows_then_refuses_and_recovers_after_the_window() {
	mut clock := &RateLimitClock{}
	app := rate_limit_app(RateLimitOpts{
		limit:  2
		window: time.second
		now:    rate_limit_clock_fn(clock)
	})!
	mut client := test.new(app)
	first := client.peer('198.51.100.1').get('/ok')
	assert first.status() == 200, 'expected 200, got ${first.status()}'
	assert first.header_custom('RateLimit-Limit') == '2', 'got "${first.header_custom('RateLimit-Limit')}"'
	assert first.header_custom('RateLimit-Remaining') == '1', 'got "${first.header_custom('RateLimit-Remaining')}"'
	assert first.header_custom('RateLimit-Reset') == '1', 'got "${first.header_custom('RateLimit-Reset')}"'
	second := client.peer('198.51.100.1').get('/ok')
	assert second.status() == 200, 'expected 200, got ${second.status()}'
	assert second.header_custom('RateLimit-Remaining') == '0', 'got "${second.header_custom('RateLimit-Remaining')}"'
	third := client.peer('198.51.100.1').get('/ok')
	assert third.status() == 429, 'expected 429, got ${third.status()}'
	assert third.header_custom('RateLimit-Remaining') == '0', 'got "${third.header_custom('RateLimit-Remaining')}"'
	assert third.header_custom('Retry-After') == '1', 'got "${third.header_custom('Retry-After')}"'
	assert third.header_custom('RateLimit-Reset') == '1', 'got "${third.header_custom('RateLimit-Reset')}"'
	assert third.text().contains('rate_limited'), 'expected the rate_limited code, got "${third.text()}"'
	fourth := client.peer('198.51.100.1').get('/ok')
	assert fourth.status() == 429, 'a repeated refused request must stay refused, got ${fourth.status()}'
	assert fourth.header_custom('RateLimit-Remaining') == '0', 'got "${fourth.header_custom('RateLimit-Remaining')}"'
	clock.now += 1_000_000_000
	after := client.peer('198.51.100.1').get('/ok')
	assert after.status() == 200, 'expected 200 after the window, got ${after.status()}'
	assert after.header_custom('RateLimit-Remaining') == '1', 'got "${after.header_custom('RateLimit-Remaining')}"'
}

fn test_keys_are_isolated() {
	mut clock := &RateLimitClock{}
	app := rate_limit_app(RateLimitOpts{
		limit:  1
		window: time.second
		now:    rate_limit_clock_fn(clock)
	})!
	mut client := test.new(app)
	assert client.peer('198.51.100.1').get('/ok').status() == 200
	assert client.peer('198.51.100.2').get('/ok').status() == 200, 'another key must have its own window'
	assert client.peer('198.51.100.1').get('/ok').status() == 429, 'the first key must be limited'
}

fn test_a_custom_key_function_selects_the_bucket() {
	mut clock := &RateLimitClock{}
	app := rate_limit_app(RateLimitOpts{
		limit:  1
		window: time.second
		now:    rate_limit_clock_fn(clock)
		key:    fn (c &vix.Ctx) string {
			return c.req.header_custom('X-Token')
		}
	})!
	mut client := test.new(app)
	assert client.header_custom('X-Token', 'a').get('/ok').status() == 200
	assert client.header_custom('X-Token', 'b').get('/ok').status() == 200
	assert client.header_custom('X-Token', 'a').get('/ok').status() == 429
}

fn test_the_headers_survive_a_handler_error() {
	mut clock := &RateLimitClock{}
	app := rate_limit_app(RateLimitOpts{
		limit:  5
		window: time.second
		now:    rate_limit_clock_fn(clock)
	})!
	mut client := test.new(app)
	r := client.peer('198.51.100.1').get('/boom')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.header_custom('RateLimit-Limit') == '5', 'expected the committed limit header, got "${r.header_custom('RateLimit-Limit')}"'
	assert r.header_custom('RateLimit-Remaining') == '4', 'expected the committed remaining header, got "${r.header_custom('RateLimit-Remaining')}"'
}

fn test_the_key_map_is_bounded_by_eviction() {
	mut clock := &RateLimitClock{}
	app := rate_limit_app(RateLimitOpts{
		limit:    1
		window:   time.second
		max_keys: 2
		now:      rate_limit_clock_fn(clock)
	})!
	mut client := test.new(app)
	assert client.peer('a').get('/ok').status() == 200
	clock.now += 100_000_000
	assert client.peer('b').get('/ok').status() == 200
	clock.now += 100_000_000
	assert client.peer('c').get('/ok').status() == 200
	// The oldest entry (`a`) was evicted to keep the map at two keys, so its
	// next request opens a fresh window instead of being refused; `b` and `c`
	// still hold their windows until the new key evicts another one.
	assert client.peer('c').get('/ok').status() == 429, 'the newest key must keep its window'
	assert client.peer('b').get('/ok').status() == 429, 'the second key must keep its window'
	assert client.peer('a').get('/ok').status() == 200, 'expected the evicted key to start fresh'
}

fn test_a_bad_configuration_is_rejected() {
	assert rejects(RateLimitOpts{}), 'expected a panic for an unset limit and window'
	assert rejects(RateLimitOpts{
		limit:  0
		window: time.second
	}), 'expected a panic for a zero limit'
	assert rejects(RateLimitOpts{
		limit:  1
		window: 0
	}), 'expected a panic for a zero window'
	assert rejects(RateLimitOpts{
		limit:    1
		window:   time.second
		max_keys: -1
	}), 'expected a panic for a negative max_keys'
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and the answer travels through a pointer.
fn rejects(opts RateLimitOpts) bool {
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
