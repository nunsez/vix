module vix

// Group registers routes under a shared prefix with shared plugs and pipelines.
// It is created by `Router.group` or by another group and is only valid inside the
// closure it was passed to; a nested group is a copy, so a plug added there never
// reaches its parent or a sibling.
//
// The closure must list what it captures, or the compiler rejects it:
//
//	r.group('/api/v1', fn [users] (mut g Group) ! {
//		g.use(auth)
//		g.get(Route.users, users.index)!
//	})!
//
// A captured pointer is listed without `mut` (`fn [log]`, not `fn [mut log]`).
// A `mut` capture of a pointer variable holds the address of the variable, which
// dies with the closure that created it, while the plug it produced outlives that
// frame. `mut` is for value state only (`fn [mut limiter]`), which the closure
// owns.
pub struct Group {
mut:
	router        &Router = unsafe { nil }
	prefix        string
	plugs         []Plug
	pipes         []string
	max_body_size i64
}

// RouteChain is what a group adds to one registration: the mount prefix, the
// plugs of every enclosing group from the outermost inward, the names of the
// pipelines the group asked for and the body limit it raised. The zero value is a
// top-level route with the application limit.
struct RouteChain {
	prefix        string
	plugs         []Plug
	pipes         []string
	max_body_size i64
}

// group mounts routes under `prefix` and passes a group to `f`. Every route
// registered on the group carries its prefix, plugs and pipelines.
//
// The closure returns an error, so a bad registration inside it — a duplicate
// route, a path without a leading slash, an unknown pipeline — is reported by the
// caller instead of panicking:
//
//	r.group('/api/v1', fn (mut g Group) ! {
//		g.get('/users', index)!
//	})!
pub fn (mut r Router) group(prefix string, f fn (mut g Group) !) !void {
	f(mut Group{
		router: r
		prefix: join_prefix('', prefix)
	})!
}

// group registers routes under `prefix` with the plugs and pipelines of `g`.
// Groups nest to any depth and the prefixes concatenate: a group mounted at
// `/a` that mounts `/b` produces `/a/b/...`. Like `Router.group`, the closure
// returns an error so a bad registration is reported by the caller.
pub fn (mut g Group) group(prefix string, f fn (mut g Group) !) !void {
	f(mut g.child(prefix))!
}

// use adds `plug` to every route registered in this group and in the groups
// nested inside it. The chain is composed at registration, so a plug added after
// a route was registered does not reach that route: add plugs before routes.
pub fn (mut g Group) use(plug Plug) {
	g.plugs << plug
}

// max_body_size raises the request body limit for every route registered in this
// group and in the groups nested inside it, so an upload mount point declares the
// budget once instead of on every route:
//
//	g.max_body_size(16 << 20)
//	g.post('/avatars', upload)!
//
// A route that sets its own `max_body_size` wins over the group, and a non-positive
// `limit` keeps the application limit. Like `use` and `pipe`, the call applies to
// the routes registered after it, because the chain is composed at registration.
pub fn (mut g Group) max_body_size(limit i64) {
	g.max_body_size = limit
}

// pipe attaches the named pipeline to every route registered in this group and in
// the groups nested inside it. The name is checked against `Router.pipeline`
// here, so a misspelled name fails at the call instead of at the first route of
// the group, or never for a group that registers none.
pub fn (mut g Group) pipe(name string) !void {
	if name !in g.router.pipelines {
		return error('unknown pipeline `${name}`; register it with r.pipeline() first')
	}
	g.pipes << name
}

// handle registers `h` for a method name and a target in the group, exactly like
// the verb methods. It exists for registration driven by a table or a config
// file, where the method is a string.
pub fn (mut g Group) handle[T](method string, target T, h Handler, opts RouteOpts) !void {
	return g.router.register(method_from(method)!, target, h, opts, g.chain())
}

// get registers a GET route in the group. The target is either a path relative to
// the mount point or a member of a route-name enum.
pub fn (mut g Group) get[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.get, target, h, opts, g.chain())
}

// post registers a POST route in the group. The target is either a path relative
// to the mount point or a member of a route-name enum.
pub fn (mut g Group) post[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.post, target, h, opts, g.chain())
}

// put registers a PUT route in the group. The target is either a path relative to
// the mount point or a member of a route-name enum.
pub fn (mut g Group) put[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.put, target, h, opts, g.chain())
}

// patch registers a PATCH route in the group. The target is either a path
// relative to the mount point or a member of a route-name enum.
pub fn (mut g Group) patch[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.patch, target, h, opts, g.chain())
}

// delete registers a DELETE route in the group. The target is either a path
// relative to the mount point or a member of a route-name enum.
pub fn (mut g Group) delete[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.delete, target, h, opts, g.chain())
}

// head registers a HEAD route in the group. The target is either a path relative
// to the mount point or a member of a route-name enum.
pub fn (mut g Group) head[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.head, target, h, opts, g.chain())
}

// options registers an OPTIONS route in the group. The target is either a path
// relative to the mount point or a member of a route-name enum.
pub fn (mut g Group) options[T](target T, h Handler, opts RouteOpts) !void {
	return g.router.register(.options, target, h, opts, g.chain())
}

// child returns the group for a nested mount. The plugs and pipelines are copied,
// so a plug added to a nested group never reaches its parent or a sibling.
fn (g &Group) child(prefix string) Group {
	return Group{
		router:        g.router
		prefix:        join_prefix(g.prefix, prefix)
		plugs:         g.plugs.clone()
		pipes:         g.pipes.clone()
		max_body_size: g.max_body_size
	}
}

// chain is the registration context of this group.
fn (g &Group) chain() RouteChain {
	return RouteChain{
		prefix:        g.prefix
		plugs:         g.plugs
		pipes:         g.pipes
		max_body_size: g.max_body_size
	}
}

// join_prefix concatenates a mount point and a path. A trailing slash is dropped
// from `outer`, so `/a/` and `/b` produce `/a/b`; the root prefix `/` contributes
// nothing. `inner` must start with `/`, which registration checks.
fn join_prefix(outer string, inner string) string {
	mut base := outer
	if base == '/' {
		base = ''
	}
	for base.len > 0 && base[base.len - 1] == `/` {
		base = base[..base.len - 1]
	}
	return base + inner
}
