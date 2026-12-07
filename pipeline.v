module vix

// pipeline registers a named group of plugs that a group attaches with
// `Group.pipe`. The plugs run in registration order, after the global plugs and
// before the group plugs. A duplicate or an empty name is an error.
pub fn (mut r Router) pipeline(name string, plugs []Plug) !void {
	if name == '' {
		return error('a pipeline needs a name')
	}
	if name in r.pipelines {
		return error('pipeline `${name}` is already registered')
	}
	r.pipelines[name] = plugs.clone()
}

// compose_route builds the plug chain of one route. It is the only place a chain
// is assembled, and it runs at registration: the order is global plugs, the
// pipelines the group named in the order it named them, the group plugs from the
// outermost group inward, then the route plugs.
//
// A misspelled pipeline name fails here, so a route never loses its plugs
// silently.
fn (r &Router) compose_route(chain RouteChain, route_plugs []Plug, h Handler) !Handler {
	mut plugs := []Plug{cap: r.global.len + chain.pipes.len + chain.plugs.len + route_plugs.len}
	plugs << r.global
	for name in chain.pipes {
		pipe := r.pipelines[name] or {
			return error('route uses the unknown pipeline `${name}`')
		}
		plugs << pipe
	}
	plugs << chain.plugs
	plugs << route_plugs
	return compose(plugs, h)
}
