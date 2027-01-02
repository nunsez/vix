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
//	r.get('/users', h, name: 'users', middleware: [auth])
@[params]
pub struct RouteOpts {
pub:
	name string
	// middleware is resolved once for this route with the owning application.
	middleware []Middleware
}

// RouteEntry is one registered route: the method, the pattern, the composed handler
// and the name it can be looked up by (empty for an anonymous route). The handler
// already includes the route middleware, which are composed at registration. The
// pattern is kept parsed as well, so the dispatcher extracts the path values of a
// hit without the matcher carrying a parameter slice through its recursion;
// `has_params` lets a static route skip that step entirely. `method` is stored here
// as well as in the trie key, because `route_table` reports a registration and the
// key is not readable back.
struct RouteEntry {
	method     Method
	path       string
	name       string
	handler    Handler = unsafe { nil }
	segments   []Segment
	has_params bool
}

// Router holds the route trie, the registered routes and the name index. It must
// be created with `new_router`; registration is a startup step and returns an
// error for every malformed or duplicate route instead of panicking. Global
// middleware is registered with `App.use`, because a `Router` alone has no
// dispatcher to wrap.
//
// A standalone `new_router()` has no `App`. Stateless middleware wrapped with
// `vix.middleware(...)` can be installed on it, but an app-aware middleware
// factory needs the owning application: register those routes through
// `App.routes`, which attaches the application to the router.
pub struct Router {
mut:
	app       &App = unsafe { nil }
	trie      Trie
	routes    []RouteEntry
	names     map[string]int
	pipelines map[string][]Layer
}

// new_router returns an empty router.
pub fn new_router() Router {
	return Router{
		trie:      new_trie()
		names:     map[string]int{}
		pipelines: map[string][]Layer{}
	}
}

// handle registers `h` for `method` and a target, which is either a path or a
// member of a route-name enum, exactly like the verb methods. It exists for
// registration driven by a table or a config file, where the method is a string.
// The name is case-insensitive and must be one of the seven the router supports;
// anything else is an error.
pub fn (mut r Router) handle[T](method string, target T, h Handler, opts RouteOpts) !void {
	return r.register(method_from(method.bytes())!, target, h, opts, RouteChain{})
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
// whole chain already composed around it: global middleware, the pipelines the group
// named, the group middleware from the outermost inward, then the route middleware.
fn (mut r Router) register[T](method Method, target T, h Handler, opts RouteOpts, chain RouteChain) !void {
	if method == .unknown {
		return error('the unknown method cannot be registered')
	}
	resolved := resolve_target[T](target)!
	// An empty target is the mount point itself, which is what a group needs to
	// register its own root. Only a group with a prefix can answer it; the
	// top-level router has no path to fall back to.
	if resolved.path.len == 0 && chain.prefix == '' {
		return error('route path `` must start with /')
	}
	if resolved.path.len > 0 && resolved.path[0] != `/` {
		return error('route path `${resolved.path}` must start with /')
	}
	path := if resolved.path.len == 0 {
		chain.prefix
	} else {
		join_prefix(chain.prefix, resolved.path)
	}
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
	composed := r.compose_route(chain, opts.middleware, h)!
	r.trie.insert(method, path, r.routes.len)!
	r.routes << RouteEntry{
		method:     method
		path:       path
		name:       name
		handler:    composed
		segments:   segments
		has_params: has_params(segments)
	}
	if name != '' {
		r.names[name] = r.routes.len - 1
	}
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
//
// It is reachable only through the generic `register`, so a build that never
// registers a route — a benchmark over the public API, for instance — reports it
// as unused. `@[markused]` keeps that notice out; the attribute has no runtime
// effect.
@[markused]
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
