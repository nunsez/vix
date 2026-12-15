module vix

// walk follows a static-only path from the root and returns the last node, or
// -1 when any segment is missing. It goes through `child` so the test exercises
// the same access path the matcher will.
fn walk(t &Trie, path string) int {
	mut idx := 0
	for segment in path[1..].split('/') {
		idx = t.child(idx, segment.bytes())
		if idx < 0 {
			return -1
		}
	}
	return idx
}

fn test_static_insert_and_lookup() {
	mut t := new_trie()
	t.insert(.get, '/health', 0)!
	t.insert(.get, '/users', 1)!
	t.insert(.get, '/users/me', 2)!

	health := walk(t, '/health')
	assert health > 0
	assert t.nodes[health].handlers[int(Method.get)] == 0
	users := walk(t, '/users')
	assert users > 0
	assert t.nodes[users].handlers[int(Method.get)] == 1
	me := walk(t, '/users/me')
	assert me > 0
	assert me != users
	assert t.nodes[me].handlers[int(Method.get)] == 2
	assert t.child(0, 'missing'.bytes()) == -1
	assert t.child(me, 'deeper'.bytes()) == -1
}

fn test_param_child() {
	mut t := new_trie()
	t.insert(.get, '/users/{id}', 0)!

	users := walk(t, '/users')
	assert users > 0
	param := t.nodes[users].param
	assert param > 0
	assert t.nodes[users].param_name == 'id'
	assert t.nodes[param].handlers[int(Method.get)] == 0
}

fn test_wildcard_child() {
	mut t := new_trie()
	t.insert(.get, '/files/{*path}', 0)!

	files := walk(t, '/files')
	assert files > 0
	wildcard := t.nodes[files].wildcard
	assert wildcard > 0
	assert t.nodes[files].wildcard_name == 'path'
	assert t.nodes[wildcard].handlers[int(Method.get)] == 0
}

fn test_param_and_wildcard_are_separate_children() {
	mut t := new_trie()
	t.insert(.get, '/files/{name}', 0)!
	t.insert(.get, '/files/{*path}', 1)!

	files := walk(t, '/files')
	assert t.nodes[files].param > 0
	assert t.nodes[files].wildcard > 0
	assert t.nodes[files].param != t.nodes[files].wildcard
}

fn test_trailing_slash_is_a_distinct_route() {
	mut t := new_trie()
	t.insert(.get, '/x', 0)!
	t.insert(.get, '/x/', 1)!

	x := walk(t, '/x')
	assert t.nodes[x].handlers[int(Method.get)] == 0
	empty := t.child(x, []u8{})
	assert empty > 0
	assert t.nodes[empty].handlers[int(Method.get)] == 1
}

fn test_root_route() {
	mut t := new_trie()
	t.insert(.get, '/', 0)!

	root := t.child(0, []u8{})
	assert root > 0
	assert t.nodes[root].handlers[int(Method.get)] == 0
}

fn test_one_handler_per_method() {
	mut t := new_trie()
	t.insert(.get, '/users', 0)!
	t.insert(.post, '/users', 1)!
	t.insert(.head, '/users', 2)!

	users := walk(t, '/users')
	assert t.nodes[users].handlers[int(Method.get)] == 0
	assert t.nodes[users].handlers[int(Method.post)] == 1
	assert t.nodes[users].handlers[int(Method.head)] == 2
	assert t.nodes[users].handlers[int(Method.delete)] == -1

	if _ := t.insert(.get, '/users', 3) {
		assert false, 'a duplicate method on one path must be rejected'
	} else {
		assert err.msg().contains('already has a GET handler')
	}
}

fn test_method_from() {
	assert method_from('GET'.bytes())! == .get
	assert method_from('post'.bytes())! == .post
	assert method_from('PUT'.bytes())! == .put
	assert method_from('Put'.bytes())! == .put
	assert method_from('delete'.bytes())! == .delete
	assert method_from('Options'.bytes())! == .options
	if _ := method_from('TRACE'.bytes()) {
		assert false, 'TRACE is not a registerable method'
	} else {
		assert err.msg().contains('TRACE')
	}
	if _ := method_from([]u8{}) {
		assert false, 'an empty method is not registerable'
	}
	if _ := method_from('OPTIONSX'.bytes()) {
		assert false, 'a name longer than OPTIONS is not registerable'
	}
}

fn test_invalid_patterns() {
	mut t := new_trie()
	cases := [
		'health',
		'/a//b',
		'/a/{id}/{id}',
		'/a/{*p}/b',
		'/a/{}',
		'/a/{*}',
		'/a/{id}x',
		'/a/{id',
		'/a/id}',
	]
	for path in cases {
		if _ := t.insert(.get, path, 0) {
			assert false, '`${path}` must be rejected'
		} else {
			assert err.msg().len > 0
		}
	}
}

fn test_conflicting_param_names() {
	mut t := new_trie()
	t.insert(.get, '/users/{id}', 0)!

	if _ := t.insert(.get, '/users/{name}', 1) {
		assert false, 'two param names in one position must be rejected'
	} else {
		assert err.msg().contains('`name`')
		assert err.msg().contains('`id`')
	}
}

fn test_conflicting_wildcard_names() {
	mut t := new_trie()
	t.insert(.get, '/files/{*path}', 0)!

	if _ := t.insert(.get, '/files/{*rest}', 1) {
		assert false, 'two wildcard names in one position must be rejected'
	} else {
		assert err.msg().contains('`rest`')
	}
}

fn test_negative_handler_index() {
	mut t := new_trie()
	if _ := t.insert(.get, '/x', -1) {
		assert false, 'a negative handler index must be rejected'
	} else {
		assert err.msg().contains('negative')
	}
}

fn test_failed_insert_does_not_claim_the_route() {
	mut t := new_trie()
	if _ := t.insert(.get, '/a/{id}/{id}', 0) {
		assert false, 'a repeated parameter must be rejected'
	}
	t.insert(.get, '/a/{id}', 0)!
	t.insert(.get, '/a/{id}/b', 1)!
	assert t.nodes[walk(t, '/a')].param_name == 'id'
}

// match_trie is the shared route table of the matching tests. Handler indices
// are the ones the table below expects.
fn match_trie() !Trie {
	mut t := new_trie()
	t.insert(.get, '/', 0)!
	t.insert(.get, '/health', 1)!
	t.insert(.get, '/users', 2)!
	t.insert(.get, '/users/me', 3)!
	t.insert(.get, '/users/{id}', 4)!
	t.insert(.post, '/users/{id}', 5)!
	t.insert(.get, '/users/{id}/posts', 6)!
	t.insert(.get, '/files/{*path}', 7)!
	t.insert(.get, '/x', 8)!
	t.insert(.get, '/x/', 9)!
	t.insert(.get, '/a/b/c/d', 10)!
	t.insert(.get, '/urn:isbn:123', 11)!
	t.insert(.get, '/multi', 12)!
	t.insert(.post, '/multi', 13)!
	return t
}

struct MatchCase {
	method  Method
	path    string
	kind    MatchKind
	handler int = -1
	allowed []string
}

fn hit(method Method, path string, handler int) MatchCase {
	return MatchCase{
		method:  method
		path:    path
		kind:    .hit
		handler: handler
	}
}

fn miss(method Method, path string) MatchCase {
	return MatchCase{
		method: method
		path:   path
		kind:   .not_found
	}
}

fn not_allowed(method Method, path string, allowed []string) MatchCase {
	return MatchCase{
		method:  method
		path:    path
		kind:    .method_not_allowed
		allowed: allowed
	}
}

fn test_matching() {
	t := match_trie()!
	cases := [
		// Static routes, the root and a literal colon.
		hit(.get, '/', 0),
		hit(.get, '/health', 1),
		hit(.get, '/users', 2),
		hit(.get, '/urn:isbn:123', 11),
		// Static > param: `/users/me` wins, `/users/42` falls back to the param.
		hit(.get, '/users/me', 3),
		hit(.get, '/users/42', 4),
		hit(.post, '/users/42', 5),
		hit(.get, '/users/42/posts', 6),
		// Backtracking goes by method, not by path: the static branch has no
		// POST handler, so the param branch serves it.
		hit(.post, '/users/me', 5),
		// A wildcard matches the rest including slashes and may be empty.
		hit(.get, '/files/', 7),
		hit(.get, '/files/a/b/c', 7),
		// Trailing slash is strict in both directions.
		miss(.get, '/files'),
		miss(.get, '/users/'),
		miss(.get, '/users/42/'),
		hit(.get, '/x', 8),
		hit(.get, '/x/', 9),
		// An empty segment never becomes a param or a wildcard value.
		miss(.get, '/users//posts'),
		miss(.get, '/files//a'),
		miss(.get, '/a//b/c/d'),
		// Segment count matters: a prefix of a route is not a route.
		hit(.get, '/a/b/c/d', 10),
		miss(.get, '/a/b/c'),
		miss(.get, '/a/b'),
		// Case-sensitive, and the path must start with `/`.
		miss(.get, '/USERS'),
		miss(.get, 'health'),
		miss(.get, ''),
		// 405 carries every method the path accepts, in enum order.
		not_allowed(.delete, '/multi', ['GET', 'POST']),
		not_allowed(.post, '/', ['GET']),
		not_allowed(.head, '/users', ['GET']),
		not_allowed(.post, '/files/a', ['GET']),
		// Both matching branches contribute, and a shared method is listed once.
		not_allowed(.delete, '/users/me', ['GET', 'POST']),
	]
	for c in cases {
		got := t.match(c.method, c.path.bytes())
		label := '${c.method.str()} ${c.path}'
		assert got.kind == c.kind, '${label}: kind ${got.kind}, want ${c.kind}'
		assert got.handler == c.handler, '${label}: handler ${got.handler}, want ${c.handler}'
		assert got.allowed == c.allowed, '${label}: allowed ${got.allowed}, want ${c.allowed}'
	}
}

fn test_a_wildcard_does_not_span_a_double_slash() {
	mut t := new_trie()
	t.insert(.get, '/{*rest}', 0)!
	t.insert(.get, '/files/{*path}', 1)!
	assert t.match(.get, '/a/b'.bytes()).kind == .hit
	assert t.match(.get, '/files/a/b'.bytes()).kind == .hit
	assert t.match(.get, '/files/'.bytes()).kind == .hit
	assert t.match(.get, '/a//b'.bytes()).kind == .not_found, 'a root wildcard must not span a double slash'
	assert t.match(.get, '/files/a//b'.bytes()).kind == .not_found, 'a nested wildcard must not span a double slash'
}

fn test_matching_on_the_raw_path() {
	t := match_trie()!
	// A percent-encoded slash is not a separator: matching runs before decoding.
	got := t.match(.get, '/users/a%2Fb'.bytes())
	assert got.kind == .hit
	assert got.handler == 4
	// A literal percent-encoded segment is not the static route either.
	assert t.match(.get, '/health%20'.bytes()).kind == .not_found
}

fn test_matching_does_not_touch_the_trie() {
	t := match_trie()!
	nodes := t.nodes.len
	t.match(.get, '/users/42/posts'.bytes())
	t.match(.post, '/users/me'.bytes())
	assert t.nodes.len == nodes
	assert t.nodes[walk(t, '/users')].param_name == 'id'
}

fn test_method_slots_cover_the_enum() {
	// `record_allowed` loops over `methods` while `Node.handlers` is sized by
	// `method_count`: a new method must be added to both.
	assert methods.len == method_count
	for i, m in methods {
		assert int(m) == i
	}
}

fn test_extract_params_copies_the_values() {
	segments := parse_pattern('/users/{id}/posts/{post}')!
	mut params := []ParamKV{}
	extract_params(segments, '/users/42/posts/7'.bytes(), mut params)
	assert params.len == 2, 'expected 2 params, got ${params.len}'
	assert params[0].key == 'id' && params[0].value == '42', params.str()
	assert params[1].key == 'post' && params[1].value == '7', params.str()
}

fn test_extract_params_skips_a_static_tail() {
	segments := parse_pattern('/users/{id}/edit')!
	mut params := []ParamKV{}
	extract_params(segments, '/users/42/edit'.bytes(), mut params)
	assert params.len == 1, 'expected 1 param, got ${params.str()}'
	assert params[0].key == 'id' && params[0].value == '42', params.str()
}

fn test_extract_params_copies_a_wildcard() {
	segments := parse_pattern('/files/{*path}')!
	mut params := []ParamKV{}
	extract_params(segments, '/files/a/b/c'.bytes(), mut params)
	assert params.len == 1, 'expected 1 param, got ${params.len}'
	assert params[0].key == 'path' && params[0].value == 'a/b/c', params.str()
	// A wildcard may match an empty value at the end of the path.
	params.clear()
	extract_params(segments, '/files/'.bytes(), mut params)
	assert params.len == 1 && params[0].value == '', params.str()
}

fn test_extract_params_keeps_the_value_encoded() {
	segments := parse_pattern('/users/{id}')!
	mut params := []ParamKV{}
	extract_params(segments, '/users/a%2Fb'.bytes(), mut params)
	assert params[0].value == 'a%2Fb', 'the value must stay encoded until it is read'
}

fn test_extract_params_reuses_the_caller_slice() {
	segments := parse_pattern('/users/{id}/posts/{post}')!
	mut params := []ParamKV{cap: 8}
	extract_params(segments, '/users/42/posts/7'.bytes(), mut params)
	backing := params.data
	for _ in 0 .. 1_000 {
		params.clear()
		extract_params(segments, '/users/42/posts/7'.bytes(), mut params)
	}
	assert params.len == 2
	assert params.data == backing, 'extraction must not grow the caller slice'
}

fn test_has_params_sees_a_param_and_a_wildcard() {
	assert !has_params(parse_pattern('/users/me')!)
	assert has_params(parse_pattern('/users/{id}')!)
	assert has_params(parse_pattern('/files/{*path}')!)
}

fn test_matching_an_empty_trie() {
	t := new_trie()
	got := t.match(.get, '/'.bytes())
	assert got.kind == .not_found
	assert got.handler == -1
	assert got.allowed.len == 0
}

fn test_request_method_maps_an_unknown_name_to_unknown() {
	assert request_method('get'.bytes()) == .get
	assert request_method('Options'.bytes()) == .options
	assert request_method('TRACE'.bytes()) == .unknown
	assert request_method([]u8{}) == .unknown
}
