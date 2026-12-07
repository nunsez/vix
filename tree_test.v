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
	assert method_from('GET')! == .get
	assert method_from('post')! == .post
	assert method_from('Options')! == .options
	if _ := method_from('TRACE') {
		assert false, 'TRACE is not a registerable method'
	} else {
		assert err.msg().contains('TRACE')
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
