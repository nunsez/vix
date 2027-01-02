module rate_limit

import sync
import time
import vix

// second_ns is one second in nanoseconds, the unit the header rounds to.
const second_ns = i64(1_000_000_000)

// RateLimitOpts configures the rate limit middleware. `limit` and `window` are
// required: a limiter that does not say how many requests it allows over what
// period has no meaning.
@[params]
pub struct RateLimitOpts {
pub:
	// limit is the number of requests a key may make in one window. It must be
	// positive.
	limit int
	// window is the length of the fixed window. It must be positive.
	window time.Duration
	// max_keys bounds the number of keys the limiter remembers. When the map is
	// full, expired entries are removed first and the entry closest to its reset
	// is evicted next, so a stream of distinct addresses cannot grow memory
	// without bound.
	max_keys int = 10_000
	// key returns the bucket a request belongs to. An empty key function uses the
	// client address (`Request.client_ip`, which honours `trusted_proxy`) and
	// falls back to `unknown` when the request has no peer.
	key fn (&vix.Ctx) string = unsafe { nil }
	// now is the monotonic clock the windows are measured with, in nanoseconds.
	// Zero uses the system monotonic clock; a test injects a clock to advance a
	// window without sleeping.
	now fn () i64 = unsafe { nil }
}

// RateLimitEntry is one key's fixed-window counter.
struct RateLimitEntry {
mut:
	count    int
	reset_at i64
}

// RateLimitState is the shared limiter state: the mutex guards the map and every
// entry, so one middleware instance serves concurrent requests safely.
struct RateLimitState {
mut:
	mu       sync.Mutex
	entries  map[string]RateLimitEntry
	limit    int
	window   i64
	max_keys int
	key_fn   fn (&vix.Ctx) string = unsafe { nil }
	now_fn   fn () i64            = unsafe { nil }
}

// RateLimitDecision is the result of one request against a key's window.
struct RateLimitDecision {
	allowed     bool
	limit       int
	remaining   int
	reset_after int
	retry_after int
}

// new returns a middleware that allows `opts.limit` requests per key in each
// `opts.window` and answers a request over the limit with a 429 `rate_limited`.
//
// The window is fixed: the first request of a key starts a window of
// `opts.window`, and the key may make `opts.limit` requests in it. The next
// request after the window starts a new one. Every answer carries
// `RateLimit-Limit`, `RateLimit-Remaining` and `RateLimit-Reset` (seconds until
// the window resets); a refused answer also carries `Retry-After`. The headers
// are committed, so they survive a handler error and the 429 renderer.
//
// The default key is the client address, so an application behind a proxy should
// configure `Options.trusted_proxy` and a public endpoint usually keys by a
// user or an API token through `opts.key`. A handler that is allowed runs in the
// same chain as without the middleware; a refused one never reaches the handler.
//
//	app := vix.new(&State{})
//	app.use(rate_limit.new(limit: 60, window: time.minute))
pub fn new(opts RateLimitOpts) vix.Middleware {
	if opts.limit <= 0 {
		panic('vix.middleware.rate_limit: RateLimitOpts.limit must be positive, got ${opts.limit}')
	}
	if opts.window <= 0 {
		panic('vix.middleware.rate_limit: RateLimitOpts.window must be positive, got ${opts.window}')
	}
	if opts.max_keys <= 0 {
		panic('vix.middleware.rate_limit: RateLimitOpts.max_keys must be positive, got ${opts.max_keys}')
	}
	now_fn := if isnil(opts.now) {
		fn () i64 {
			return time.sys_mono_now()
		}
	} else {
		opts.now
	}
	state := &RateLimitState{
		entries:  map[string]RateLimitEntry{}
		limit:    opts.limit
		window:   i64(opts.window)
		max_keys: opts.max_keys
		key_fn:   opts.key
		now_fn:   now_fn
	}
	return vix.middleware(fn [state] (next vix.Handler) vix.Handler {
		return fn [state, next] (mut c vix.Ctx) ! {
			key := if isnil(state.key_fn) {
				c.req.client_ip() or { 'unknown' }
			} else {
				state.key_fn(c)
			}
			decision := state.take(if key == '' { 'unknown' } else { key })
			c.resp.append_header_custom('RateLimit-Limit', '${decision.limit}')!
			c.resp.append_header_custom('RateLimit-Remaining', '${decision.remaining}')!
			c.resp.append_header_custom('RateLimit-Reset', '${decision.reset_after}')!
			if !decision.allowed {
				c.resp.append_header(.retry_after, '${decision.retry_after}')!
				c.resp.commit()
				return vix.fail(
					status:  429
					code:    'rate_limited'
					message: 'rate limit exceeded; retry after ${decision.retry_after} seconds'
				)
			}
			c.resp.commit()
			next(mut c)!
		}
	})
}

// take records one request for `key` and returns the decision. The clock is read
// once and the map is touched under the mutex; a new key evicts expired entries,
// then the entry closest to its reset, when the map is at `max_keys`.
fn (mut s RateLimitState) take(key string) RateLimitDecision {
	now := s.now_fn()
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	mut entry := s.entries[key] or {
		if s.entries.len >= s.max_keys {
			s.make_room(now)
		}
		RateLimitEntry{
			count:    0
			reset_at: now + s.window
		}
	}
	if now >= entry.reset_at {
		entry.count = 0
		entry.reset_at = now + s.window
	}
	allowed := entry.count < s.limit
	if allowed {
		entry.count++
	}
	remaining := if entry.count < s.limit { s.limit - entry.count } else { 0 }
	reset_after := seconds_until(entry.reset_at - now)
	// A new string key is cloned by the map, so a borrowed `client_ip()` view is
	// not retained; an existing key keeps its owned copy.
	s.entries[key] = entry
	return RateLimitDecision{
		allowed:     allowed
		limit:       s.limit
		remaining:   remaining
		reset_after: reset_after
		retry_after: reset_after
	}
}

// make_room removes every expired entry and, if the map is still at the limit,
// the entry whose window ends first. It runs only when a new key arrives at a
// full map, so an ordinary request never pays for the scan.
fn (mut state RateLimitState) make_room(now i64) {
	mut expired := []string{}
	for key, entry in state.entries {
		if now >= entry.reset_at {
			expired << key
		}
	}
	for key in expired {
		state.entries.delete(key)
	}
	if state.entries.len < state.max_keys {
		return
	}
	mut oldest_key := ''
	mut oldest_at := i64(0)
	mut first := true
	for key, entry in state.entries {
		if first || entry.reset_at < oldest_at {
			first = false
			oldest_at = entry.reset_at
			oldest_key = key
		}
	}
	if oldest_key != '' {
		state.entries.delete(oldest_key)
	}
}

// seconds_until converts a positive nanosecond remainder to the whole seconds a
// rate-limit header carries, rounding up so a reset is never advertised early.
fn seconds_until(ns i64) int {
	if ns <= 0 {
		return 0
	}
	return int((ns + second_ns - 1) / second_ns)
}
