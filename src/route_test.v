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

// RouteTableApp is the application struct of the route-table tests, so this file
// compiles on its own as well as inside the package.
@[heap]
struct RouteTableApp {}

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

fn test_route_table_reports_method_path_and_name() {
	mut r := new_router()
	r.get('/users', link_handler, name: 'users')!
	r.post(LinkRoute.user, link_handler)!
	r.delete('/users/{id}', link_handler)!
	rows := r.route_table()
	assert rows.len == 3
	assert rows[0].method == .get
	assert rows[0].path == '/users'
	assert rows[0].name == 'users'
	assert rows[0].has_params == false
	assert rows[1].method == .post
	assert rows[1].name == 'vix.LinkRoute.user'
	assert rows[2].method == .delete
	assert rows[2].path == '/users/{id}'
	assert rows[2].name == ''
}

fn test_route_table_keeps_the_group_prefix() {
	mut r := new_router()
	r.group('/api/v1', fn (mut g Group) ! {
		g.get('/users', link_handler, name: 'v1_users')!
		g.get(LinkRoute.files, link_handler)!
	})!
	rows := r.route_table()
	assert rows.len == 2
	assert rows[0].path == '/api/v1/users'
	assert rows[0].name == 'v1_users'
	assert rows[1].path == '/api/v1/files/{*rest}'
	assert rows[1].has_params
}

fn test_route_table_marks_a_wildcard_as_a_param() {
	mut r := new_router()
	r.get('/files/{*rest}', link_handler)!
	r.get('/health', link_handler)!
	assert r.route_table()[0].has_params
	assert !r.route_table()[1].has_params
}

fn test_route_info_str_pads_the_method_and_appends_the_name() {
	assert RouteInfo{
		method: .options
		path:   '/users'
	}.str() == 'OPTIONS /users'
	assert RouteInfo{
		method: .get
		path:   '/users/{id}'
		name:   'vix.LinkRoute.user'
	}.str() == 'GET     /users/{id}  vix.LinkRoute.user'
}

fn test_route_table_is_a_snapshot_of_the_router_value() {
	mut r := new_router()
	r.get('/a', link_handler)!
	snapshot := r
	r.get('/b', link_handler)!
	assert snapshot.route_table().len == 1
	assert r.route_table().len == 2
}

fn test_app_route_table_delegates_to_the_router() {
	app := new(&RouteTableApp{})
	app.routes(fn (mut r Router) ! {
		r.get('/health', link_handler, name: 'health')!
	})!
	rows := app.route_table()
	assert rows.len == 1
	assert rows[0].method == .get
	assert rows[0].path == '/health'
	assert rows[0].name == 'health'
}

fn test_route_for_returns_the_mounted_row() {
	mut r := new_router()
	r.group('/api/v1', fn (mut g Group) ! {
		g.get(LinkRoute.user, link_handler)!
		g.get(LinkRoute.files, link_handler)!
	})!
	user := r.route_for(LinkRoute.user)!
	assert user.method == .get
	assert user.path == '/api/v1/users/{id}'
	assert user.name == 'vix.LinkRoute.user'
	assert user.has_params
	files := r.route_for(LinkRoute.files)!
	assert files.path == '/api/v1/files/{*rest}'
	assert files.has_params
}

fn test_route_for_rejects_an_unknown_name() {
	r := new_router()
	if _ := r.route_for(LinkRoute.health) {
		assert false, 'an unregistered route name must fail'
	} else {
		assert err.msg().contains('is not registered'), err.msg()
	}
}

fn test_app_route_for_delegates_to_the_router() {
	app := new(&RouteTableApp{})
	app.routes(fn (mut r Router) ! {
		r.group('/api', fn (mut g Group) ! {
			g.get(LinkRoute.user, link_handler)!
		})!
	})!
	row := app.route_for(LinkRoute.user)!
	assert row.method == .get
	assert row.path == '/api/users/{id}'
	assert row.name == 'vix.LinkRoute.user'
}

fn test_app_base_url_is_readable() {
	app := new(&RouteTableApp{})
	assert app.base_url() == ''
	app.configure(base_url: 'https://api.example.com/')
	assert app.base_url() == 'https://api.example.com'
}
