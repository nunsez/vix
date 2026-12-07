module vix

// Path is the route pattern attached to a member of a route-name enum:
//
//	enum Route {
//		@[vix.Path('/users/{id}')]
//		user
//	}
//
// The name must be qualified with the module, even when `vix` is imported
// selectively: an attribute declared in another module is resolved only as
// `vix.Path`, and the bare `@[Path(...)]` form is left untyped. The pattern is
// relative to the mount point, so the same enum can be mounted under different
// prefixes.
@[attribute]
pub struct Path {
	value string
}

// RouteOpts configures one registration. Every field is optional, and the named
// arguments of a `@[params]` struct are checked by the compiler:
//
//	r.get('/health', h)
//	r.get('/users', h, name: 'users', plugs: [auth])
//	r.post('/avatars', upload, max_body_size: 16 << 20)
@[params]
pub struct RouteOpts {
pub:
	name  string
	plugs []Plug
	// max_body_size is the largest request body this route accepts, in bytes. Zero or
	// a negative value keeps the application limit, and a positive value is capped
	// by nothing else: an upload route raises it, and an adapter rejects a larger
	// body before reading it.
	max_body_size i64
}

// RouteEntry is one registered route: the pattern, the composed handler, the name
// it can be looked up by (empty for an anonymous route) and the body limit it
// declared (zero for the application limit). The handler already includes the
// route plugs, which are composed at registration. The
// pattern is kept parsed as well, so the dispatcher extracts the path values of
// a hit without the matcher carrying a parameter slice through its recursion;
// `has_params` lets a static route skip that step entirely.
struct RouteEntry {
	path          string
	name          string
	handler       Handler = unsafe { nil }
	segments      []Segment
	has_params    bool
	max_body_size i64
}

// Router holds the route trie, the registered routes and the name index. It must
// be created with `new_router`; registration is a startup step and returns an
// error for every malformed or duplicate route instead of panicking.
pub struct Router {
mut:
	trie      Trie
	routes    []RouteEntry
	names     map[string]int
	global    []Plug
	pipelines map[string][]Plug
}

// new_router returns an empty router.
pub fn new_router() Router {
	return Router{
		trie:      new_trie()
		names:     map[string]int{}
		pipelines: map[string][]Plug{}
	}
}

// use adds `plug` to every route registered after the call, outermost in the
// chain. The chain is composed at registration, so a plug added after a route was
// registered does not reach that route: add global plugs before routes.
pub fn (mut r Router) use(plug Plug) {
	r.global << plug
}

// handle registers `h` for `method` and a target, which is either a path or a
// member of a route-name enum, exactly like the verb methods. It exists for
// registration driven by a table or a config file, where the method is a string.
// The name is case-insensitive and must be one of the seven the router supports;
// anything else is an error.
pub fn (mut r Router) handle[T](method string, target T, h Handler, opts RouteOpts) !void {
	return r.register(method_from(method)!, target, h, opts, RouteChain{})
}

// get registers a GET route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) get[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.get, target, h, opts, RouteChain{})
}

// post registers a POST route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) post[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.post, target, h, opts, RouteChain{})
}

// put registers a PUT route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) put[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.put, target, h, opts, RouteChain{})
}

// patch registers a PATCH route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) patch[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.patch, target, h, opts, RouteChain{})
}

// delete registers a DELETE route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) delete[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.delete, target, h, opts, RouteChain{})
}

// head registers a HEAD route. The target is either a path or a member of a
// route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) head[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.head, target, h, opts, RouteChain{})
}

// options registers an OPTIONS route. The target is either a path or a member
// of a route-name enum carrying a `@[Path]` attribute.
pub fn (mut r Router) options[T](target T, h Handler, opts RouteOpts) !void {
	return r.register(.options, target, h, opts, RouteChain{})
}

// register is the single registration path behind every verb. It resolves the
// target, rejects a duplicate name before touching the trie — so a failed
// registration leaves the router unchanged — and stores the handler with the
// whole chain already composed around it: global plugs, the pipelines the group
// named, the group plugs from the outermost inward, then the route plugs.
fn (mut r Router) register[T](method Method, target T, h Handler, opts RouteOpts, chain RouteChain) !void {
	resolved := resolve_target[T](target)!
	if resolved.path.len == 0 || resolved.path[0] != `/` {
		return error('route path `${resolved.path}` must start with /')
	}
	path := join_prefix(chain.prefix, resolved.path)
	mut name := opts.name
	if resolved.name != '' {
		if name != '' {
			return error('route `${path}` is named by its enum member `${resolved.name}` and cannot also take the name `${name}`')
		}
		name = resolved.name
	}
	if name != '' {
		existing := r.names[name] or { -1 }
		if existing >= 0 {
			return error('route name `${name}` is already registered by `${r.routes[existing].path}`')
		}
	}
	segments := parse_pattern(path)!
	composed := r.compose_route(chain, opts.plugs, h)!
	r.trie.insert(method, path, r.routes.len)!
	r.routes << RouteEntry{
		path:          path
		name:          name
		handler:       composed
		segments:      segments
		has_params:    has_params(segments)
		max_body_size: route_body_limit(opts.max_body_size, chain.max_body_size)
	}
	if name != '' {
		r.names[name] = r.routes.len - 1
	}
}

// route_body_limit resolves the body limit a route stores: its own when it set one,
// the group's otherwise, and zero when neither did — so a stored value is either
// zero or positive.
fn route_body_limit(route i64, group i64) i64 {
	if route > 0 {
		return route
	}
	if group > 0 {
		return group
	}
	return 0
}

// has_untyped_path reports whether an enum member carries a `@[Path]` attribute
// that V left unresolved. An attribute declared in another module only resolves
// when it is written `@[vix.Path(...)]`; the bare form lands in the untyped list
// and V only warns about it, so registration would otherwise fail with
// "has no @[Path] attribute" and no hint.
fn has_untyped_path(attrs []string) bool {
	for a in attrs {
		if a == 'Path' || a.starts_with('Path:') {
			return true
		}
	}
	return false
}

// ResolvedTarget is a registration target reduced to the two strings the router
// needs: the pattern and the name, empty for an anonymous route.
struct ResolvedTarget {
	path string
	name string
}

// resolve_target accepts a path string or an enum member. A string carries no
// name; an enum member carries its `@[Path]` pattern and the name
// `Type.member`, which keeps two modules that both declare `user` apart.
fn resolve_target[T](target T) !ResolvedTarget {
	$if T is string {
		return ResolvedTarget{
			path: target
		}
	} $else {
		mut path := ''
		mut member := ''
		mut found := false
		mut unqualified := false
		$for e in T.values {
			if e.value == int(target) {
				found = true
				member = e.name
				$for a in e.attributes {
					$if a is Path {
						path = a.value
					}
				}
				if has_untyped_path(e.attrs) {
					unqualified = true
				}
			}
		}
		if !found {
			return error('unknown route name `${target}`')
		}
		if path == '' && unqualified {
			return error("enum member `${typeof[T]().name}.${member}` has an unresolved @[Path] attribute; an attribute from another module must be qualified: `@[vix.Path('/users')]`")
		}
		if path == '' {
			return error('enum member `${typeof[T]().name}.${member}` has no @[Path] attribute')
		}
		return ResolvedTarget{
			path: path
			name: '${typeof[T]().name}.${member}'
		}
	}
}
