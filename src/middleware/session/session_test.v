module session

import time
import vix
import vix.test

// SessionState is the application struct the tests hand to `vix.new`. The
// middleware needs an application to run in and nothing else.
struct SessionState {}

// Clock is a clock a test advances itself, so an expiry is exercised without
// sleeping.
struct Clock {
mut:
	now i64 = 1_700_000_000
}

// clock_fn returns the function the stores read time from. The closure captures the
// pointer, so a test that moves the clock moves what the store sees.
fn clock_fn(clock &Clock) fn () i64 {
	return fn [clock] () i64 {
		return clock.now
	}
}

// session_app builds an application with the middleware installed globally and the
// routes the tests drive.
fn session_app(store Store, opts Opts) !&vix.App {
	app := vix.new(&SessionState{})
	app.use(new(store, opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/login', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.set('user_id', '42')
			s.rotate()
			c.resp.text('logged in')
		})!
		r.get('/set_user', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.set('user_id', '42')
			c.resp.text('set')
		})!
		r.get('/me', fn (mut c vix.Ctx) ! {
			s := current(c)!
			c.resp.text(s.get_or('user_id', 'anonymous'))
		})!
		r.get('/logout', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.clear()
			s.rotate()
			c.resp.text('bye')
		})!
		r.get('/nothing', fn (mut c vix.Ctx) ! {
			c.resp.text('nothing')
		})!
		r.get('/new', fn (mut c vix.Ctx) ! {
			s := current(c)!
			c.resp.text(if s.is_new() { 'new' } else { 'returning' })
		})!
	})!
	return app
}

// cookie_store builds a signed-cookie store with a fixed clock.
fn cookie_store(clock &Clock, ttl time.Duration) !CookieStore {
	return CookieStore.new(
		secret: 'a-test-secret'
		ttl:    ttl
		now:    clock_fn(clock)
	)
}

fn test_a_handler_that_does_not_touch_the_session_writes_no_cookie() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	r := client.get('/nothing')
	assert r.cookies().len == 0, 'expected no cookie, got ${r.cookies().len}'
}

fn test_login_writes_a_cookie_and_the_next_request_carries_it() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	login := client.get('/login')
	cookies := login.cookies()
	assert cookies.len == 1, 'expected one cookie, got ${cookies.len}'
	assert cookies[0].name == 'vix_session'
	assert cookies[0].value.starts_with('v1.')
	assert client.get('/me').text() == '42'
	assert client.get('/new').text() == 'returning'
}

fn test_the_cookie_carries_the_attributes_a_session_needs() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	cookie := client.get('/login').cookies()[0]
	assert cookie.secure, 'expected Secure'
	assert cookie.http_only, 'expected HttpOnly'
	assert cookie.raw.contains('SameSite=Lax'), cookie.raw
	assert cookie.path == '/', cookie.path
}

fn test_a_forged_cookie_starts_a_new_session() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.set_cookie('vix_session', 'v1.eyJpYXQiOjF9.not-a-signature')
	assert client.get('/me').text() == 'anonymous'
}

fn test_a_forged_memory_cookie_starts_a_new_session_with_a_fresh_id() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.set_cookie('vix_session', 'attacker-chosen-id')
	assert client.get('/new').text() == 'new'
	set := client.get('/set_user')
	cookies := set.cookies()
	assert cookies.len == 1, 'expected one cookie, got ${cookies.len}'
	assert cookies[0].value != 'attacker-chosen-id', 'the server must not reuse the forged id'
	assert client.get('/me').text() == '42'
}

fn test_an_expired_cookie_starts_a_new_session() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login')
	assert client.get('/me').text() == '42'
	clock.now += 2 * 3600
	assert client.get('/me').text() == 'anonymous'
}

fn test_logout_clears_the_session_and_rotates_the_identity() {
	mut clock := &Clock{}
	app := session_app(cookie_store(clock, time.hour)!, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	before := client.get('/login').cookies()[0].value
	assert client.get('/me').text() == '42'
	after := client.get('/logout').cookies()[0].value
	assert after != before, 'expected a new cookie value after a rotation'
	assert client.get('/me').text() == 'anonymous'
}

fn test_the_memory_store_sends_only_an_id() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	cookie := client.get('/login').cookies()[0].value
	assert !cookie.contains('42'), 'the value of a server-side session must not be in the cookie'
	assert client.get('/me').text() == '42'
}

fn test_a_rotated_cookie_value_no_longer_loads() {
	mut clock := &Clock{}
	store := cookie_store(clock, time.hour)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/login').cookies()[0].value
	second := client.get('/login').cookies()[0].value
	assert first != second, 'expected a new cookie value after a rotation'
	client.set_cookie('vix_session', first)
	assert client.get('/me').text() == 'anonymous', 'the retired cookie must not load the session'
}

fn test_a_revoked_cookie_with_a_non_canonical_signature_does_not_load() {
	mut clock := &Clock{}
	store := cookie_store(clock, time.hour)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/login').cookies()[0].value
	second := client.get('/login').cookies()[0].value
	assert first != second, 'expected a new cookie value after a rotation'
	parts := first.split('.')
	assert parts.len == 3, 'expected a three-part cookie, got ${parts.len}'
	// Appending padding changes the raw signature string while decoding to the
	// same bytes, so the revocation check must compare the decoded signature.
	alias := '${parts[0]}.${parts[1]}.${parts[2]}='
	client.set_cookie('vix_session', alias)
	assert client.get('/me').text() == 'anonymous', 'a re-spelled retired cookie must not load the session'

	// A rotation that receives a non-canonical spelling must still retire the
	// canonical signature, so the original cookie cannot come back either.
	third := client.get('/login').cookies()[0].value
	third_parts := third.split('.')
	third_alias := '${third_parts[0]}.${third_parts[1]}.${third_parts[2]}='
	client.set_cookie('vix_session', third_alias)
	client.get('/login')
	client.set_cookie('vix_session', third)
	assert client.get('/me').text() == 'anonymous', 'a rotation of a re-spelled cookie must retire the canonical signature'
}

fn test_a_cookie_part_with_bytes_outside_base64url_is_rejected() {
	mut clock := &Clock{}
	store := cookie_store(clock, time.hour)!
	bad := ['v1.AAAA.!!!!', 'v1.AAAA.\xff', 'v1.AAAA.A===', 'v1.AAAA.A', 'v1.AAAA.']
	for raw in bad {
		store.load(raw) or {
			assert err.msg().contains('cookie part') || err.msg().contains('base64url'), 'cookie "${raw}": ${err.msg()}'
			continue
		}
		assert false, 'cookie "${raw}" must not load'
	}
	// Revoking a malformed cookie is ignored instead of indexing the decoder.
	store.save('v1.AAAA.\xff', []Entry{}, true)!
}

fn test_a_logged_out_cookie_no_longer_loads() {
	mut clock := &Clock{}
	store := cookie_store(clock, time.hour)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/login').cookies()[0].value
	client.get('/logout')
	client.set_cookie('vix_session', first)
	assert client.get('/me').text() == 'anonymous', 'the cookie from before logout must not load'
}

fn test_the_memory_store_rotates_to_a_new_id() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/login').cookies()[0].value
	second := client.get('/login').cookies()[0].value
	assert first != second, 'expected a new id after a rotation, got "${first}" twice'
	assert client.get('/me').text() == '42'
}

fn test_the_memory_store_expires_an_entry() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	client.get('/login')
	clock.now += 2 * 3600
	assert client.get('/me').text() == 'anonymous'
}

fn test_current_without_the_middleware_is_an_error() {
	app := vix.new(&SessionState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/me', fn (mut c vix.Ctx) ! {
			s := current(c)!
			c.resp.text(s.get_or('user_id', 'anonymous'))
		})!
	})!
	mut client := test.new(app)
	r := client.get('/me')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.text().contains('no state value under key'), r.text()
}

fn test_a_missing_key_and_an_empty_value_are_different_answers() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := vix.new(&SessionState{})
	app.use(new(store, Opts{}))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/empty', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.set('blank', '')
			c.resp.text('ok')
		})!
		r.get('/read', fn (mut c vix.Ctx) ! {
			s := current(c)!
			missing := s.get('blank') == none
			empty := s.get_or('blank', 'fallback') == ''
			c.resp.text('missing=${missing} empty=${empty}')
		})!
		r.get('/delete', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.delete('blank')
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	client.cookie_jar(true)
	assert client.get('/read').text() == 'missing=true empty=false'
	client.get('/empty')
	assert client.get('/read').text() == 'missing=false empty=true'
	client.get('/delete')
	assert client.get('/read').text() == 'missing=true empty=false'
}

fn test_delete_of_an_absent_key_writes_no_cookie() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := vix.new(&SessionState{})
	app.use(new(store, Opts{}))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/delete', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.delete('absent')
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	assert client.get('/delete').cookies().len == 0
}

fn test_the_cookie_store_rejects_an_empty_secret() {
	CookieStore.new(secret: '') or {
		assert err.msg().contains('secret'), err.msg()
		return
	}
	assert false, 'an empty secret must be an error'
}

fn test_the_cookie_store_rejects_a_non_positive_ttl() {
	CookieStore.new(secret: 'k', ttl: 0) or {
		assert err.msg().contains('ttl'), err.msg()
		return
	}
	assert false, 'a zero ttl must be an error'
}

fn test_set_of_the_same_value_writes_no_cookie() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := vix.new(&SessionState{})
	app.use(new(store, Opts{}))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/set', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.set('k', 'v')
			s.set('k', 'v')
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/set')
	assert first.cookies().len == 1
	second := client.get('/set')
	assert second.cookies().len == 0, 'a session that did not change must not rewrite the cookie'
}

fn test_a_session_over_the_cookie_limit_is_an_error() {
	clock := &Clock{}
	app := vix.new(&SessionState{})
	app.use(new(cookie_store(clock, time.hour)!, Opts{}))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/big', fn (mut c vix.Ctx) ! {
			mut s := current(c)!
			s.set('blob', 'x'.repeat(5000))
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	r := client.get('/big')
	assert r.status() == 500, 'expected 500, got ${r.status()}'
	assert r.text().contains('over the 4096'), r.text()
}

fn test_a_rotated_memory_id_no_longer_loads() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	first := client.get('/login').cookies()[0].value
	second := client.get('/login').cookies()[0].value
	assert first != second, 'expected a new id'
	// The client puts the retired id back, as an attacker who planted it before the
	// login would.
	client.set_cookie('vix_session', first)
	assert client.get('/me').text() == 'anonymous', 'the retired id must not load the session'
}

fn test_a_memory_id_is_random() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	id := client.get('/login').cookies()[0].value
	assert id.len == 22, 'expected 128 bits in base64url, got "${id}"'
	assert !id.contains('.'), 'an id must not carry the clock: "${id}"'
	assert !id.contains('${clock.now}'), 'an id must not carry the clock: "${id}"'
}

fn test_a_session_response_carries_vary_cookie() {
	mut clock := &Clock{}
	store := MemoryStore.new(
		ttl: time.hour
		now: clock_fn(clock)
	)!
	app := session_app(store, Opts{})!
	mut client := test.new(app)
	client.cookie_jar(true)
	assert client.get('/me').header(.vary) == '', 'an anonymous request depends on nothing'
	client.get('/login')
	assert client.get('/me').header(.vary) == 'Cookie', client.get('/me').header(.vary)
}

fn test_a_previous_secret_still_verifies() {
	mut clock := &Clock{}
	old := CookieStore.new(
		secret: 'the-old-key'
		now:    clock_fn(clock)
	)!
	raw := old.save('', [Entry{
		key:   'user_id'
		value: '42'
	}], false)!
	rotated := CookieStore.new(
		secret:           'the-new-key'
		previous_secrets: ['the-old-key']
		now:              clock_fn(clock)
	)!
	entries := rotated.load(raw)!
	assert entries.len == 1, 'expected one entry, got ${entries.len}'
	assert entries[0].value == '42', entries[0].value
	// What the rotated store writes verifies with the new key alone.
	fresh := rotated.save('', entries, false)!
	strict := CookieStore.new(
		secret: 'the-new-key'
		now:    clock_fn(clock)
	)!
	assert strict.load(fresh)!.len == 1
}

fn test_a_retired_secret_is_refused_when_it_is_not_configured() {
	mut clock := &Clock{}
	old := CookieStore.new(
		secret: 'the-old-key'
		now:    clock_fn(clock)
	)!
	raw := old.save('', []Entry{}, false)!
	strict := CookieStore.new(
		secret: 'the-new-key'
		now:    clock_fn(clock)
	)!
	strict.load(raw) or {
		assert err.msg().contains('does not verify'), err.msg()
		return
	}
	assert false, 'a retired key must not verify unless it is configured'
}

fn test_the_previous_secrets_are_validated() {
	CookieStore.new(secret: 'k', previous_secrets: ['']) or {
		assert err.msg().contains('empty key'), err.msg()
		return
	}
	assert false, 'an empty previous secret must be an error'
}

fn test_the_sweep_drops_only_the_expired_entries() {
	mut state := MemoryState{
		items: {
			'old':   MemoryEntry{ issued: 100 }
			'fresh': MemoryEntry{ issued: 900 }
		}
	}
	state.drop_expired(500)
	assert !('old' in state.items), 'the expired entry must be dropped'
	assert 'fresh' in state.items, 'the live entry must stay'
}

fn test_the_cookie_store_rejects_a_sub_second_ttl() {
	CookieStore.new(
		secret: 'k'
		ttl:    999 * time.millisecond
	) or {
		assert err.msg().contains('at least one second'), err.msg()
		return
	}
	assert false, 'a sub-second cookie ttl must be an error'
}

fn test_the_memory_store_rejects_a_sub_second_ttl() {
	MemoryStore.new(
		ttl: 999 * time.millisecond
	) or {
		assert err.msg().contains('at least one second'), err.msg()
		return
	}
	assert false, 'a sub-second memory ttl must be an error'
}

fn test_the_revoked_signature_map_is_bounded() ! {
	mut clock := &Clock{}
	store := cookie_store(clock, time.hour)!
	mut previous := ''
	for i in 0 .. 300 {
		previous = store.save(previous, [Entry{
			key:   'user_id'
			value: '${i}'
		}], true)!
	}
	assert store.state.revoked.len <= max_revoked, 'revoked map grew to ${store.state.revoked.len}'
}
