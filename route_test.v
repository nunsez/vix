module vix

// LinkRoute is a route-name enum owned by this test, so `check_names` can be
// exercised without the members `router_test.v` registers.
enum LinkRoute {
	user    @[Path: '/users/{id}']
	files   @[Path: '/files/{*rest}']
	health  @[Path: '/health']
}

// OtherLinkRoute is a second route-name enum: one router holds the routes of any
// number of enums, and `check_names` validates one type per call.
enum OtherLinkRoute {
	report  @[Path: '/reports/{year}']
}

struct UrlForCase {
	route    LinkRoute
	params   map[string]string
	expected string
}

fn link_handler(mut c Ctx) ! {
	c.resp.text('ok')
}

fn new_link_router() Router {
	mut r := new_router()
	r.get(LinkRoute.user, link_handler) or { panic(err) }
	r.get(LinkRoute.files, link_handler) or { panic(err) }
	r.get(LinkRoute.health, link_handler) or { panic(err) }
	return r
}

fn test_path_for_fills_a_param_from_an_enum_member() {
	r := new_link_router()
	assert r.path_for(LinkRoute.user, {
		'id': '42'
	})! == '/users/42'
	assert r.path_for(LinkRoute.health, {})! == '/health'
}

fn test_path_for_takes_a_string_name() {
	mut r := new_router()
	r.get('/users/{id}', link_handler, name: 'user')!
	assert r.path_for('user', {
		'id': '42'
	})! == '/users/42'
}

fn test_path_for_encodes_values() {
	r := new_link_router()
	cases := [
		UrlForCase{
			route:    .user
			params:   {
				'id': 'a b/c'
			}
			expected: '/users/a%20b%2Fc'
		},
		UrlForCase{
			route:    .user
			params:   {
				'id': 'a?b#c%d'
			}
			expected: '/users/a%3Fb%23c%25d'
		},
		UrlForCase{
			route:    .user
			params:   {
				'id': 'a-b_c.d~e'
			}
			expected: '/users/a-b_c.d~e'
		},
		UrlForCase{
			route:    .files
			params:   {
				'rest': 'a/b c'
			}
			expected: '/files/a/b%20c'
		},
	]
	for case in cases {
		got := r.path_for(case.route, case.params)!
		assert got == case.expected, 'expected ${case.expected}, got ${got}'
	}
}

// path_for_error returns the error message of a failed `path_for`, or a note with
// the unexpected path, so an assertion can tell the two apart.
fn path_for_error[T](r &Router, name T, params map[string]string) string {
	path := r.path_for(name, params) or { return err.msg() }
	return 'no error, got `${path}`'
}

fn test_path_for_rejects_a_missing_param_and_an_unknown_name() {
	r := new_link_router()
	user_err := path_for_error[LinkRoute](r, .user, {})
	assert user_err.contains('`id`'), user_err
	files_err := path_for_error[LinkRoute](r, .files, {})
	assert files_err.contains('`rest`'), files_err
	missing_err := path_for_error[string](r, 'missing', {})
	assert missing_err.contains('not registered'), missing_err
}

fn test_path_for_builds_a_path_the_router_matches() {
	mut r := new_link_router()
	path := r.path_for(LinkRoute.user, {
		'id': 'a b'
	})!
	assert path == '/users/a%20b'
	res := r.trie.match(.get, path.bytes())
	assert res.kind == .hit, 'expected a hit, got ${res.kind}'
	assert r.trie.match(.get, '/files/a/b'.bytes()).kind == .hit
}

fn test_path_for_keeps_a_trailing_slash_and_the_root() {
	mut r := new_router()
	r.get('/', link_handler, name: 'root')!
	r.get('/users/', link_handler, name: 'slash')!
	assert r.path_for('root', {})! == '/'
	assert r.path_for('slash', {})! == '/users/'
}

// test_path_for_on_a_stale_router_copy_is_an_error pins the fix for a crash: a
// closure that captures `Router` keeps the copied route list but the shared name
// index, so a route registered after the capture points past the end of the list.
// A handler captures the `App` instead, which is a pointer and never goes stale.
fn test_path_for_on_a_stale_router_copy_is_an_error() {
	mut r := new_router()
	r.get('/a', link_handler, name: 'a')!
	link := fn [r] () string {
		return r.path_for('b', {}) or { 'error: ${err.msg()}' }
	}
	r.get('/b', link_handler, name: 'b')!
	got := link()
	assert got.starts_with('error:'), got
	assert got.contains('not registered'), got
}

fn test_path_for_spans_two_enums_in_one_router() {
	mut r := new_link_router()
	r.get(OtherLinkRoute.report, link_handler)!
	assert r.path_for(LinkRoute.user, {
		'id': '7'
	})! == '/users/7'
	assert r.path_for(OtherLinkRoute.report, {
		'year': '2024'
	})! == '/reports/2024'
	// one call per enum: check_names cannot see the members of another type
	r.check_names[LinkRoute]()!
	r.check_names[OtherLinkRoute]()!
	names := r.route_names()
	assert 'vix.LinkRoute.user' in names
	assert 'vix.OtherLinkRoute.report' in names
}

fn test_route_names_are_sorted_and_skip_anonymous_routes() {
	mut r := new_router()
	r.get('/a', link_handler)!
	r.get('/b', link_handler, name: 'b')!
	r.get(LinkRoute.user, link_handler)!
	r.get('/c', link_handler, name: 'a')!
	names := r.route_names()
	expected := ['a', 'b', 'vix.LinkRoute.user']
	assert names == expected, 'expected ${expected}, got ${names}'
}

fn test_check_names_accepts_a_fully_registered_enum() {
	r := new_link_router()
	r.check_names[LinkRoute]()!
}

fn test_check_names_reports_every_missing_member() {
	mut r := new_router()
	r.get(LinkRoute.user, link_handler)!
	r.check_names[LinkRoute]() or {
		message := err.msg()
		assert message.contains('vix.LinkRoute.files'), message
		assert message.contains('vix.LinkRoute.health'), message
		assert !message.contains('vix.LinkRoute.user'), message
		return
	}
	assert false, 'an unregistered enum member must fail check_names'
}

fn test_check_names_rejects_a_string() {
	r := new_link_router()
	r.check_names[string]() or {
		assert err.msg().contains('enum'), err.msg()
		return
	}
	assert false, 'check_names must reject a string type'
}
