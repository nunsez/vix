module vix

// pipeline registers a named group of middleware that a group attaches with
// `Group.pipe`. Each middleware factory is called once with the router's
// application, and the resolved layers run in registration order, after the global
// middleware and before the group middleware. A duplicate or an empty name is an
// error.
pub fn (mut r Router) pipeline(name string, middleware []Middleware) !void {
	if name == '' {
		return error('a pipeline needs a name')
	}
	if name in r.pipelines {
		return error('pipeline `${name}` is already registered')
	}
	mut layers := []Layer{cap: middleware.len}
	for mw in middleware {
		layers << mw(r.app)
	}
	r.pipelines[name] = layers
}

// compose_route builds the middleware chain of one route. It is the only place a
// route chain is assembled, and it runs at registration: the order is the pipelines the
// group named in the order it named them, the group middleware from the outermost group
// inward, then the route middleware. The global middleware is not here: `App` composes
// it once around the whole dispatch, so it also covers a request that matches no route.
//
// A misspelled pipeline name fails here, so a route never loses its middleware
// silently.
fn (r &Router) compose_route(chain RouteChain, route_middleware []Middleware, h Handler) !Handler {
	mut layers := []Layer{cap: chain.pipes.len + chain.middleware.len + route_middleware.len}
	for name in chain.pipes {
		pipe := r.pipelines[name] or {
			return error('route uses the unknown pipeline `${name}`')
		}
		layers << pipe
	}
	layers << chain.middleware
	for mw in route_middleware {
		layers << mw(r.app)
	}
	return compose_layers(layers, h)
}
