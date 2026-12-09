module vix

// pipeline registers a named group of middleware that a group attaches with
// `Group.pipe`. The middleware runs in registration order, after the global
// middleware and before the group middleware. A duplicate or an empty name is an
// error.
pub fn (mut r Router) pipeline(name string, middleware []Middleware) !void {
	if name == '' {
		return error('a pipeline needs a name')
	}
	if name in r.pipelines {
		return error('pipeline `${name}` is already registered')
	}
	r.pipelines[name] = middleware.clone()
}

// compose_route builds the middleware chain of one route. It is the only place a chain
// is assembled, and it runs at registration: the order is global middleware, the
// pipelines the group named in the order it named them, the group middleware from the
// outermost group inward, then the route middleware.
//
// A misspelled pipeline name fails here, so a route never loses its middleware
// silently.
fn (r &Router) compose_route(chain RouteChain, route_middleware []Middleware, h Handler) !Handler {
	mut middleware := []Middleware{cap: r.global.len + chain.pipes.len + chain.middleware.len + route_middleware.len}
	middleware << r.global
	for name in chain.pipes {
		pipe := r.pipelines[name] or {
			return error('route uses the unknown pipeline `${name}`')
		}
		middleware << pipe
	}
	middleware << chain.middleware
	middleware << route_middleware
	return compose(middleware, h)
}
