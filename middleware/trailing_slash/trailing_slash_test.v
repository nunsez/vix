module trailing_slash

import vix
import vix.test

// TrailingSlashState is the application struct the middleware tests hand to
// `vix.new`.
@[heap]
struct TrailingSlashState {
mut:
	hits int
}

fn (mut s TrailingSlashState) hit() {
	s.hits++
}

// trailing_slash_app builds an application with the middleware installed
// globally and routes with and without a trailing slash.
fn trailing_slash_app(opts TrailingSlashOpts) !&vix.App {
	app := vix.new(&TrailingSlashState{})
	app.use(new(opts))
	app.routes(fn (mut r vix.Router) ! {
		r.get('/', fn (mut c vix.Ctx) ! {
			c.resp.text('root')
		})!
		r.get('/users', fn (mut c vix.Ctx) ! {
			c.app[TrailingSlashState]().hit()
			c.resp.text('users')
		})!
		r.get('/docs/', fn (mut c vix.Ctx) ! {
			c.resp.text('docs')
		})!
	})!
	return app
}

fn test_a_trailing_slash_is_removed_with_a_308_and_the_query_kept() {
	app := trailing_slash_app(TrailingSlashOpts{})!
	mut client := test.new(app)
	r := client.get('/users/')
	assert r.status() == 308, 'expected 308, got ${r.status()}'
	assert r.header(.location) == '/users', 'expected "/users", got "${r.header(.location)}"'
	assert r.text() == '', 'expected no body, got "${r.text()}"'
	query := client.get('/users/?a=1&b=2')
	assert query.status() == 308, 'expected 308, got ${query.status()}'
	assert query.header(.location) == '/users?a=1&b=2', 'expected the query kept, got "${query.header(.location)}"'
	multi := client.get('/users//')
	assert multi.header(.location) == '/users', 'expected every trailing slash removed, got "${multi.header(.location)}"'
}

fn test_the_canonical_path_and_the_root_are_served() {
	app := trailing_slash_app(TrailingSlashOpts{})!
	mut client := test.new(app)
	assert client.get('/').status() == 200
	assert client.get('/users').status() == 200
	assert client.post('/users/').status() == 308, 'expected the redirect to preserve the method'
}

fn test_add_mode_appends_a_trailing_slash() {
	app := trailing_slash_app(TrailingSlashOpts{
		mode: .add
	})!
	mut client := test.new(app)
	added := client.get('/docs')
	assert added.status() == 308, 'expected 308, got ${added.status()}'
	assert added.header(.location) == '/docs/', 'expected "/docs/", got "${added.header(.location)}"'
	assert client.get('/docs/').status() == 200, 'expected the canonical route to answer'
	assert client.get('/').status() == 200, 'the root is never redirected'
	query := client.get('/users?x=1')
	assert query.header(.location) == '/users/?x=1', 'expected the query kept, got "${query.header(.location)}"'
}

fn test_a_path_that_is_not_origin_form_is_not_redirected() {
	app := trailing_slash_app(TrailingSlashOpts{})!
	mut client := test.new(app)
	for path in ['//evil.com/', '/\\evil.com/', '/%5cevil.com/', '/%2fevil.com/'] {
		r := client.get(path)
		assert r.status() == 404, '${path}: expected the router to answer 404, got ${r.status()}'
		assert r.header(.location) == '', '${path}: expected no Location, got "${r.header(.location)}"'
	}
	add_app := trailing_slash_app(TrailingSlashOpts{
		mode: .add
	})!
	mut add_client := test.new(add_app)
	added := add_client.get('//evil.com')
	assert added.status() == 404, 'expected the router to answer 404, got ${added.status()}'
	assert added.header(.location) == '', 'expected no Location, got "${added.header(.location)}"'
}

fn test_the_redirect_status_is_configurable() {
	app := trailing_slash_app(TrailingSlashOpts{
		status: 301
	})!
	mut client := test.new(app)
	r := client.get('/users/')
	assert r.status() == 301, 'expected 301, got ${r.status()}'
	assert r.header(.location) == '/users', 'got "${r.header(.location)}"'
}

fn test_a_bad_status_is_rejected() {
	for bad in [200, 303, 304, 399] {
		assert rejects(TrailingSlashOpts{
			status: bad
		}), 'expected a panic for status ${bad}'
	}
}

// rejects reports whether `new` panics for these options. `recover()` must be
// called directly in a defer block, and the answer travels through a pointer.
fn rejects(opts TrailingSlashOpts) bool {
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
