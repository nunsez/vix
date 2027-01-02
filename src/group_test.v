module vix

// GroupRoute is a route-name enum used by the group tests. The paths are
// relative to the mount point, so the same enum works under any prefix.
enum GroupRoute {
	users  @[Path: '/users']
	user   @[Path: '/users/{id}']
}

// GroupLog records the order in which the layers of a chain ran.
struct GroupLog {
mut:
	entries []string
}

fn (mut l GroupLog) add(entry string) {
	l.entries << entry
}

@[heap]
struct GroupApp {}

fn group_app() &App {
	return new(&GroupApp{})
}

fn group_ok_handler(mut c Ctx) ! {
	c.resp.text('ok')
}

// group_tracing_middleware records entry and exit around the inner handler. The log
// pointer is captured by value: a `[mut log]` capture would hold the address of a
// stack local that is gone by the time the handler runs.
fn group_tracing_middleware(log &GroupLog, name string) Middleware {
	return middleware(fn [log, name] (next Handler) Handler {
		return fn [log, name, next] (mut c Ctx) ! {
			log.add('${name}-in')
			next(mut c)!
			log.add('${name}-out')
		}
	})
}

// group_counting_middleware counts how many times its factory ran. A chain composed
// once increments it once, whatever the number of requests.
fn group_counting_middleware(log &GroupLog) Middleware {
	return middleware(fn [log] (next Handler) Handler {
		log.add('composed')
		return next
	})
}

fn test_three_level_nesting_produces_the_joined_path() {
	mut r := new_router()
	r.group('/a', fn (mut a Group) ! {
		a.group('/b', fn (mut b Group) ! {
			b.group('/c', fn (mut c Group) ! {
				c.get('/x', group_ok_handler)!
			})!
		})!
	})!
	assert r.routes.len == 1
	assert r.routes[0].path == '/a/b/c/x', r.routes[0].path
	assert r.trie.match(.get, '/a/b/c/x'.bytes()).kind == .hit
	assert r.trie.match(.get, '/x'.bytes()).kind == .not_found
}

fn test_a_trailing_slash_on_the_mount_point_does_not_double() {
	mut r := new_router()
	r.group('/api/', fn (mut g Group) ! {
		g.get('/users', group_ok_handler)!
	})!
	assert r.routes[0].path == '/api/users', r.routes[0].path
}

fn test_the_root_mount_point_adds_nothing() {
	mut r := new_router()
	r.group('/', fn (mut g Group) ! {
		g.get('/users', group_ok_handler)!
	})!
	assert r.routes[0].path == '/users', r.routes[0].path
}

fn test_a_group_registers_its_root_with_an_empty_target() {
	mut r := new_router()
	r.group('/users', fn (mut g Group) ! {
		g.get('', group_ok_handler)!
	})!
	assert r.routes.len == 1
	assert r.routes[0].path == '/users', r.routes[0].path
	assert r.trie.match(.get, '/users'.bytes()).kind == .hit
	assert r.trie.match(.get, '/users/'.bytes()).kind == .not_found
}

fn test_a_group_root_with_a_slash_keeps_the_trailing_slash() {
	mut r := new_router()
	r.group('/users', fn (mut g Group) ! {
		g.get('/', group_ok_handler)!
	})!
	assert r.routes[0].path == '/users/', r.routes[0].path
	assert r.trie.match(.get, '/users/'.bytes()).kind == .hit
	assert r.trie.match(.get, '/users'.bytes()).kind == .not_found
}

fn test_the_top_level_router_has_no_empty_target() {
	mut r := new_router()
	r.get('', group_ok_handler) or {
		assert err.msg().contains('must start with /'), err.msg()
		return
	}
	assert false, 'an empty path on the top-level router must be an error'
}

fn test_an_enum_route_is_relative_to_the_mount_point() {
	mut r := new_router()
	r.group('/api/v1', fn (mut g Group) ! {
		g.get(GroupRoute.users, group_ok_handler)!
		g.get(GroupRoute.user, group_ok_handler)!
	})!
	assert r.routes[0].path == '/api/v1/users', r.routes[0].path
	assert r.routes[1].path == '/api/v1/users/{id}', r.routes[1].path
	assert r.routes[0].name == 'vix.GroupRoute.users', r.routes[0].name
	assert r.trie.match(.get, '/api/v1/users'.bytes()).kind == .hit
	assert r.trie.match(.get, '/api/v1/users/7'.bytes()).kind == .hit
}

fn test_path_for_returns_the_mounted_path() {
	mut r := new_router()
	r.group('/api/v1', fn (mut g Group) ! {
		g.get(GroupRoute.user, group_ok_handler)!
	})!
	url := r.path_for(GroupRoute.user, {
		'id': '42'
	})!
	assert url == '/api/v1/users/42', url
}

fn test_middleware_order_is_global_pipeline_group_route_handler() {
	log := &GroupLog{}
	mut r := new_router()
	// The global layer is composed here directly; `App.use` is the public path.
	global_layer := [group_tracing_middleware(log, 'global')]
	r.pipeline('api', [group_tracing_middleware(log, 'pipe')])!
	r.group('/v1', fn [log] (mut outer Group) ! {
		outer.use(group_tracing_middleware(log, 'outer'))
		outer.pipe('api')!
		outer.group('/users', fn [log] (mut inner Group) ! {
			inner.use(group_tracing_middleware(log, 'inner'))
			inner.get('/x', group_ok_handler, middleware: [group_tracing_middleware(log, 'route')])!
		})!
	})!

	h := compose(global_layer, group_app(), r.routes[0].handler)
	h(mut Ctx{})!
	expected := [
		'global-in',
		'pipe-in',
		'outer-in',
		'inner-in',
		'route-in',
		'route-out',
		'inner-out',
		'outer-out',
		'pipe-out',
		'global-out',
	]
	assert log.entries.len == expected.len, 'expected ${expected.len} entries, got ${log.entries.len}'
	for i, entry in expected {
		assert log.entries[i] == entry, 'layer ${i}: expected ${entry}, got ${log.entries[i]}'
	}
}

fn test_the_chain_is_composed_once_for_many_requests() {
	log := &GroupLog{}
	mut r := new_router()
	global_layer := [group_counting_middleware(log)]
	r.pipeline('api', [group_counting_middleware(log)])!
	r.group('/v1', fn [log] (mut g Group) ! {
		g.use(group_counting_middleware(log))
		g.pipe('api')!
		g.get('/x', group_ok_handler, middleware: [group_counting_middleware(log)])!
	})!
	assert log.entries.len == 3, 'expected 3 route-chain factories, got ${log.entries.len}'
	h := compose(global_layer, group_app(), r.routes[0].handler)
	assert log.entries.len == 4, 'expected the global factory, got ${log.entries.len}'
	for _ in 0 .. 1000 {
		h(mut Ctx{})!
	}
	assert log.entries.len == 4, 'the chain must be composed once, got ${log.entries.len} factories'
}

fn test_an_unknown_pipeline_fails_at_the_pipe_call() {
	mut r := new_router()
	r.group('/v1', fn (mut g Group) ! {
		g.pipe('nope') or {
			assert err.msg().contains('unknown pipeline `nope`'), err.msg()
			return
		}
		assert false, 'an unknown pipeline must be an error'
	})!
	assert r.routes.len == 0, 'a failed registration must not add a route'
}

fn test_a_nested_group_does_not_leak_into_its_parent_or_a_sibling() {
	log := &GroupLog{}
	mut r := new_router()
	r.group('/root', fn [log] (mut g Group) ! {
		g.get('/plain', group_ok_handler)!
		g.group('/left', fn [log] (mut left Group) ! {
			left.use(group_tracing_middleware(log, 'left'))
			left.get('/x', group_ok_handler)!
		})!
		g.group('/right', fn (mut right Group) ! {
			right.get('/x', group_ok_handler)!
		})!
	})!
	assert r.routes.len == 3
	assert r.routes[0].path == '/root/plain'
	assert r.routes[1].path == '/root/left/x'
	assert r.routes[2].path == '/root/right/x'

	r.routes[1].handler(mut Ctx{})!
	assert log.entries == ['left-in', 'left-out'], 'only the left group has a middleware, got ${log.entries}'
	log.entries.clear()
	r.routes[2].handler(mut Ctx{})!
	assert log.entries.len == 0, 'the right group must not inherit the left middleware, got ${log.entries}'
}

fn test_a_duplicate_pipeline_name_is_an_error() {
	mut r := new_router()
	r.pipeline('api', [])!
	r.pipeline('api', []) or {
		assert err.msg().contains('already registered'), err.msg()
		return
	}
	assert false, 'a duplicate pipeline name must be an error'
}

fn test_an_empty_pipeline_name_is_an_error() {
	mut r := new_router()
	r.pipeline('', []) or {
		assert err.msg().contains('needs a name'), err.msg()
		return
	}
	assert false, 'an empty pipeline name must be an error'
}

fn test_a_global_middleware_wraps_a_route() {
	log := &GroupLog{}
	mut r := new_router()
	global_layer := [group_tracing_middleware(log, 'global')]
	r.get('/x', group_ok_handler)!
	h := compose(global_layer, group_app(), r.routes[0].handler)
	h(mut Ctx{})!
	assert log.entries.len == 2, 'a global middleware must wrap the route, got ${log.entries}'
}

fn test_a_group_route_path_must_start_with_a_slash() {
	mut r := new_router()
	r.group('/api', fn (mut g Group) ! {
		g.get('users', group_ok_handler) or {
			assert err.msg().contains('must start with /'), err.msg()
			return
		}
		assert false, 'a relative path without a leading slash must be an error'
	})!
}

fn test_a_bad_registration_inside_a_group_returns_an_error() {
	mut r := new_router()
	r.group('/v1', fn (mut g Group) ! {
		g.get('/x', group_ok_handler)!
		g.get('/x', group_ok_handler)!
	}) or {
		assert err.msg().contains('already has a GET handler'), err.msg()
		assert r.routes.len == 1, 'the first route stays registered'
		return
	}
	assert false, 'a duplicate route inside a group must be an error, not a panic'
}

fn test_a_nested_group_reports_its_error_to_the_outer_group() {
	mut r := new_router()
	r.group('/v1', fn (mut outer Group) ! {
		outer.group('/inner', fn (mut inner Group) ! {
			inner.get('/x', group_ok_handler)!
			inner.get('/x', group_ok_handler)!
		})!
	}) or {
		assert err.msg().contains('already has a GET handler'), err.msg()
		return
	}
	assert false, 'a nested group error must reach the caller'
}

fn test_group_handle_takes_a_method_name_and_an_enum_target() {
	mut r := new_router()
	r.group('/api', fn (mut g Group) ! {
		g.handle('post', GroupRoute.users, group_ok_handler)!
	})!
	assert r.routes[0].path == '/api/users', r.routes[0].path
	assert r.trie.match(.post, '/api/users'.bytes()).kind == .hit
	assert r.trie.match(.get, '/api/users'.bytes()).kind == .method_not_allowed
}

fn test_router_handle_takes_an_enum_target() {
	mut r := new_router()
	r.handle('get', GroupRoute.users, group_ok_handler)!
	assert r.routes[0].name == 'vix.GroupRoute.users', r.routes[0].name
	assert r.trie.match(.get, '/users'.bytes()).kind == .hit
}

fn test_an_unqualified_path_attribute_is_reported() {
	// V leaves an attribute from another module untyped; the router recognises
	// the shape and names the fix instead of saying the attribute is missing.
	assert has_untyped_path(["Path: '/users'"])
	assert has_untyped_path(['Path'])
	assert !has_untyped_path([])
	assert !has_untyped_path(["Other: '/users'"])
}
