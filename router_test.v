module vix

enum Route {
	user   @[Path: '/users/{id}']
	users  @[Path: '/users']
	no_path
}

// RouterLog records the order in which the layers of a route middleware chain ran.
struct RouterLog {
mut:
	entries []string
}

fn (mut l RouterLog) add(entry string) {
	l.entries << entry
}

fn router_ok_handler(mut c Ctx) ! {
	c.resp.text('ok')
}

// router_tracing_middleware records entry and exit around the inner handler. The log
// pointer is captured by value, so the middleware survives the function that made it.
fn router_tracing_middleware(log &RouterLog, name string) Middleware {
	return middleware(fn [log, name] (next Handler) Handler {
		return fn [log, name, next] (mut c Ctx) ! {
			log.add('${name}-in')
			next(mut c)!
			log.add('${name}-out')
		}
	})
}

// BadRoute is one registration that must fail. `message` is a substring the
// error has to contain.
struct BadRoute {
	name     string
	register fn (mut r Router) !void = unsafe { nil }
	message  string
}

fn test_string_target_registers_a_working_route() {
	mut r := new_router()
	r.get('/health', router_ok_handler)!
	assert r.routes.len == 1
	assert r.routes[0].path == '/health'
	assert r.routes[0].name == ''

	res := r.trie.match(.get, '/health'.bytes())
	assert res.kind == .hit, 'expected a hit, got ${res.kind}'
	mut c := Ctx{}
	r.routes[res.handler].handler(mut c)!
	assert c.resp.status == 200
}

fn test_enum_target_registers_the_same_path_as_the_string_form() {
	mut named := new_router()
	named.get(Route.user, router_ok_handler)!
	mut plain := new_router()
	plain.get('/users/{id}', router_ok_handler)!

	assert named.routes[0].path == plain.routes[0].path
	assert named.routes[0].name == 'vix.Route.user', named.routes[0].name
	assert named.trie.match(.get, '/users/42'.bytes()).kind == .hit
	assert named.trie.match(.get, '/users'.bytes()).kind == .not_found
}

fn test_every_verb_registers_its_own_method() {
	mut r := new_router()
	r.get('/x', router_ok_handler)!
	r.post('/x', router_ok_handler)!
	r.put('/x', router_ok_handler)!
	r.patch('/x', router_ok_handler)!
	r.delete('/x', router_ok_handler)!
	r.head('/x', router_ok_handler)!
	r.options('/x', router_ok_handler)!
	for m in methods {
		res := r.trie.match(m, '/x'.bytes())
		assert res.kind == .hit, '${m.str()}: expected a hit, got ${res.kind}'
	}
	assert r.trie.match(.get, '/missing'.bytes()).kind == .not_found
}

fn test_handle_takes_a_method_name() {
	mut r := new_router()
	r.handle('post', '/x', router_ok_handler)!
	assert r.trie.match(.post, '/x'.bytes()).kind == .hit
	r.handle('get', '/x', router_ok_handler)!
	assert r.trie.match(.get, '/x'.bytes()).kind == .hit
}

fn test_handle_rejects_an_unknown_method() {
	mut r := new_router()
	r.handle('trace', '/x', router_ok_handler) or {
		assert err.msg().contains('trace'), err.msg()
		return
	}
	assert false, 'an unsupported method must be an error'
}

fn test_string_target_keeps_the_given_name() {
	mut r := new_router()
	r.get('/users', router_ok_handler, name: 'users')!
	assert r.routes[0].name == 'users'
	assert r.names['users'] == 0
}

fn test_route_middleware_are_composed_once_in_order() {
	log := &RouterLog{}
	mut r := new_router()
	r.get('/x', router_ok_handler,
		middleware: [router_tracing_middleware(log, 'outer'), router_tracing_middleware(log, 'inner')]
	)!
	h := r.routes[0].handler
	assert log.entries.len == 0, 'a middleware factory must not run before the chain is composed'
	for _ in 0 .. 10 {
		h(mut Ctx{})!
	}
	assert log.entries.len == 40, 'each request must run both layers once, got ${log.entries.len}'
	first := log.entries[0..4].str()
	assert first == "['outer-in', 'inner-in', 'inner-out', 'outer-out']", first
}

fn test_invalid_registrations() {
	h := Handler(router_ok_handler)
	cases := [
		BadRoute{
			name:     'no leading slash'
			register: fn [h] (mut r Router) !void {
				r.get('health', h)!
			}
			message:  'must start with /'
		},
		BadRoute{
			name:     'empty segment'
			register: fn [h] (mut r Router) !void {
				r.get('/a//b', h)!
			}
			message:  'empty segment'
		},
		BadRoute{
			name:     'repeated param'
			register: fn [h] (mut r Router) !void {
				r.get('/x/{id}/{id}', h)!
			}
			message:  'repeats the parameter'
		},
		BadRoute{
			name:     'unnamed param'
			register: fn [h] (mut r Router) !void {
				r.get('/x/{}', h)!
			}
			message:  'without a name'
		},
		BadRoute{
			name:     'wildcard before the last segment'
			register: fn [h] (mut r Router) !void {
				r.get('/x/{*rest}/y', h)!
			}
			message:  'before the last segment'
		},
		BadRoute{
			name:     'malformed brace'
			register: fn [h] (mut r Router) !void {
				r.get('/x/{id', h)!
			}
			message:  'malformed segment'
		},
		BadRoute{
			name:     'duplicate method and path'
			register: fn [h] (mut r Router) !void {
				r.get('/x', h)!
				r.get('/x', h)!
			}
			message:  'already has a GET handler'
		},
		BadRoute{
			name:     'duplicate name'
			register: fn [h] (mut r Router) !void {
				r.get('/x', h, name: 'x')!
				r.get('/y', h, name: 'x')!
			}
			message:  'already registered'
		},
		BadRoute{
			name:     'enum member without a path'
			register: fn [h] (mut r Router) !void {
				r.get(Route.no_path, h)!
			}
			message:  'has no @[Path] attribute'
		},
		BadRoute{
			name:     'enum member that names itself'
			register: fn [h] (mut r Router) !void {
				r.get(Route.user, h, name: 'user')!
			}
			message:  'cannot also take the name'
		},
	]
	for case in cases {
		mut r := new_router()
		case.register(mut r) or {
			assert err.msg().contains(case.message), '${case.name}: expected "${case.message}", got "${err.msg()}"'
			continue
		}
		assert false, '${case.name}: expected an error containing "${case.message}"'
	}
}

fn test_a_failed_registration_leaves_the_router_unchanged() {
	mut r := new_router()
	r.get('/x', router_ok_handler, name: 'x')!
	r.get('/x', router_ok_handler) or {}
	r.get('/y', router_ok_handler, name: 'x') or {}
	assert r.routes.len == 1
	assert r.trie.match(.get, '/y'.bytes()).kind == .not_found
}
