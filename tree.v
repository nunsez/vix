module vix

// Method is an HTTP method. The seven registrable members index the handler slot
// of a node, so one path holds one handler per method, and it is what `Ctx.method()`
// returns: compare it with `.post` and print it with `str()`. `unknown` is the
// request-only member a wire name the router does not recognize maps to; it is never
// registered and never reaches the trie.
pub enum Method {
	get
	post
	put
	patch
	delete
	head
	options
	unknown
}

const method_count = 7

// methods lists the registrable slots in enum order, so a loop over
// `Node.handlers` needs no unsafe int-to-enum cast. It must stay as long as
// `method_count`; `unknown` is not a slot.
const methods = [Method.get, .post, .put, .patch, .delete, .head, .options]!

// method_from maps a wire method name to its slot. Only the seven methods the
// router can register are accepted. The bytes are compared in place with the case
// bit set, so a mixed-case name costs the same as an upper-case one and nothing is
// copied: the request path maps the adapter's bytes without building a string.
@[direct_array_access]
fn method_from(name []u8) !Method {
	match name.len {
		3 {
			if (name[0] | 32) == `g` && (name[1] | 32) == `e` && (name[2] | 32) == `t` {
				return .get
			}
			if (name[0] | 32) == `p` && (name[1] | 32) == `u` && (name[2] | 32) == `t` {
				return .put
			}
		}
		4 {
			if (name[0] | 32) == `p` && (name[1] | 32) == `o` && (name[2] | 32) == `s`
				&& (name[3] | 32) == `t` {
				return .post
			}
			if (name[0] | 32) == `h` && (name[1] | 32) == `e` && (name[2] | 32) == `a`
				&& (name[3] | 32) == `d` {
				return .head
			}
		}
		5 {
			if (name[0] | 32) == `p` && (name[1] | 32) == `a` && (name[2] | 32) == `t`
				&& (name[3] | 32) == `c` && (name[4] | 32) == `h` {
				return .patch
			}
		}
		6 {
			if (name[0] | 32) == `d` && (name[1] | 32) == `e` && (name[2] | 32) == `l`
				&& (name[3] | 32) == `e` && (name[4] | 32) == `t` && (name[5] | 32) == `e` {
				return .delete
			}
		}
		7 {
			if (name[0] | 32) == `o` && (name[1] | 32) == `p` && (name[2] | 32) == `t`
				&& (name[3] | 32) == `i` && (name[4] | 32) == `o` && (name[5] | 32) == `n`
				&& (name[6] | 32) == `s` {
				return .options
			}
		}
		else {}
	}
	return error('unsupported method `${name.bytestr()}`')
}

// request_method maps the wire method bytes to a slot for the dispatcher. A name the
// router cannot register becomes `.unknown`, so the request still enters the global
// chain and a middleware sees it; the dispatcher answers 405 before the match.
fn request_method(name []u8) Method {
	return method_from(name) or { Method.unknown }
}

// str returns the canonical spelling used in a request line and an `Allow`
// header.
pub fn (m Method) str() string {
	return match m {
		.get { 'GET' }
		.post { 'POST' }
		.put { 'PUT' }
		.patch { 'PATCH' }
		.delete { 'DELETE' }
		.head { 'HEAD' }
		.options { 'OPTIONS' }
		.unknown { 'UNKNOWN' }
	}
}

// SegmentKind tells how one segment of a route pattern is matched.
enum SegmentKind {
	static
	param
	wildcard
}

// Segment is one parsed segment of a route pattern: a literal, a `{name}`
// param, or a trailing `{*name}` wildcard.
struct Segment {
	kind SegmentKind
	text string // literal text, empty for a param and a wildcard
	name string // param or wildcard name, empty for a literal
}

// Node is one segment of the route tree. Static children live in a map; the
// param and wildcard children are single slots, so a node accepts exactly one
// param name and one wildcard name — `/users/{id}` and `/users/{name}` cannot
// coexist.
//
// The map costs memory at large route counts. It is hidden behind
// `Trie.child` so the storage can become a flat edge list without touching the
// matcher.
struct Node {
mut:
	static        map[string]int
	param         int = -1
	param_name    string
	wildcard      int = -1
	wildcard_name string
	handlers      [method_count]int = [method_count]int{init: -1}
	host          string // reserved for the host filter, unused in v0.1
}

// Trie is the route tree. Nodes are stored in one slice and referred to by
// index: the slice grows by append at registration only, and a node is never
// moved while a request is being matched.
struct Trie {
mut:
	nodes []Node
}

// new_trie returns a tree holding only the root node.
fn new_trie() Trie {
	return Trie{
		nodes: [Node{}]
	}
}

// child returns the static child of `idx` matching `seg`, or -1. It is the only
// access path to the static children. The key is a view of the path, not a copy:
// a lookup only reads the bytes, so the match allocates nothing.
@[direct_array_access]
fn (t &Trie) child(idx int, seg []u8) int {
	if seg.len == 0 {
		return t.nodes[idx].static[''] or { -1 }
	}
	key := unsafe { tos(seg.data, seg.len) }
	return t.nodes[idx].static[key] or { -1 }
}

// MatchKind classifies the outcome of `match`: a route was found, no route
// matches the path at all, or the path exists without a handler for the method.
enum MatchKind {
	hit
	not_found
	method_not_allowed
}

// MatchResult is the outcome of matching one request. `handler` is set for a
// hit and `allowed` for a method mismatch, where it lists the methods the path
// accepts in `Allow` order.
struct MatchResult {
	kind    MatchKind
	handler int = -1
	allowed []string
}

// match resolves `path`, matched on its raw percent-encoded bytes, against the
// trie. Priority is static > param > wildcard regardless of registration order:
// a lower-priority branch is tried only when the higher-priority one has no
// handler for `method`, so a static route that shadows a param route still lets
// the param route serve the methods the static one lacks. A path that exists
// without a handler for `method` yields `method_not_allowed` with every method
// the matching branches accept.
@[direct_array_access]
fn (t &Trie) match(method Method, path []u8) MatchResult {
	if path.len == 0 || path[0] != `/` {
		return MatchResult{ kind: .not_found }
	}
	mut allowed := []string{}
	handler := t.walk(0, method, path, 1, mut allowed)
	if handler >= 0 {
		return MatchResult{
			kind:    .hit
			handler: handler
		}
	}
	if allowed.len > 0 {
		return MatchResult{
			kind:    .method_not_allowed
			allowed: allowed
		}
	}
	return MatchResult{ kind: .not_found }
}

// walk descends from `idx` over the segment of `path` that starts at `pos`. It
// returns the handler index, or -1 when no branch has one; every terminal node
// it reaches on the way records its methods into `allowed`, so a path that
// exists without this method becomes a 405 instead of a 404.
@[direct_array_access]
fn (t &Trie) walk(idx int, method Method, path []u8, pos int, mut allowed []string) int {
	mut end := pos
	for end < path.len && path[end] != `/` {
		end++
	}
	seg := path[pos..end]
	last := end == path.len
	child := t.child(idx, seg)
	if child >= 0 {
		h := t.settle(child, method, path, end, last, mut allowed)
		if h >= 0 {
			return h
		}
	}
	// An empty segment is the trailing slash, which is a route of its own and
	// never a parameter value: `/x` and `/x/` are different paths.
	if t.nodes[idx].param >= 0 && seg.len > 0 {
		h := t.settle(t.nodes[idx].param, method, path, end, last, mut allowed)
		if h >= 0 {
			return h
		}
	}
	// A wildcard is always the last segment of its pattern, so the rest of the
	// path is its value and it has no children to descend into. It accepts an
	// empty value only at the end of the path: a wildcard never spans a double
	// slash, because an empty segment is a route of its own.
	if t.nodes[idx].wildcard >= 0 && (seg.len > 0 || last) && !contains_double_slash(path, pos) {
		wildcard := t.nodes[idx].wildcard
		h := t.nodes[wildcard].handlers[int(method)]
		if h >= 0 {
			return h
		}
		t.record_allowed(wildcard, mut allowed)
	}
	return -1
}

// contains_double_slash reports whether `path` has an empty segment in
// `[pos, path.len)`: a wildcard never spans one, because an empty segment is a
// route of its own.
@[direct_array_access]
fn contains_double_slash(path []u8, pos int) bool {
	mut at := pos
	for at + 1 < path.len {
		if path[at] == `/` && path[at + 1] == `/` {
			return true
		}
		at++
	}
	return false
}

// settle finishes a branch at `child`: when the segment ends the path it reads
// the handler of that node, otherwise it keeps descending. A terminal node with
// no handler for `method` still contributes its methods to `allowed`.
@[direct_array_access]
fn (t &Trie) settle(child int, method Method, path []u8, end int, last bool, mut allowed []string) int {
	if !last {
		return t.walk(child, method, path, end + 1, mut allowed)
	}
	h := t.nodes[child].handlers[int(method)]
	if h >= 0 {
		return h
	}
	t.record_allowed(child, mut allowed)
	return -1
}

// record_allowed appends every method node `idx` has a handler for to
// `allowed`, without duplicates: two matching branches may accept the same
// method, and `Allow` must list it once. Enum order is the canonical order.
fn (t &Trie) record_allowed(idx int, mut allowed []string) {
	for m in methods {
		if t.nodes[idx].handlers[int(m)] < 0 {
			continue
		}
		name := m.str()
		if !allowed.contains(name) {
			allowed << name
		}
	}
}

// extract_params copies the values of `path` into `params`, using the segments
// of a pattern that already matched it. Matching is not repeated: the caller has
// a hit, so every static segment equals the path's segment at the same position,
// a param takes one segment and a wildcard takes the rest. The values are the
// raw, still encoded segments, under the name the pattern gave them; a slice the
// caller owns is reused across requests instead of allocating one per match.
@[direct_array_access]
fn extract_params(segments []Segment, path []u8, mut params []ParamKV) {
	mut pos := 1
	for segment in segments {
		if pos > path.len {
			return
		}
		mut end := pos
		for end < path.len && path[end] != `/` {
			end++
		}
		match segment.kind {
			.static {}
			.param {
				params << ParamKV{
					key:   segment.name
					value: path[pos..end].bytestr()
				}
			}
			.wildcard {
				params << ParamKV{
					key:   segment.name
					value: path[pos..].bytestr()
				}
				return
			}
		}
		pos = end + 1
	}
}

// has_params reports whether a pattern has a param or a wildcard, so a static
// route pays nothing for the values it cannot have.
fn has_params(segments []Segment) bool {
	for segment in segments {
		if segment.kind != .static {
			return true
		}
	}
	return false
}

// insert registers `handler` for `method` and `path`. It returns an error, not
// a panic, for every malformed pattern and every duplicate: registration is a
// startup step, and a bad route must stop the program with a message that names
// the path.
fn (mut t Trie) insert(method Method, path string, handler int) !void {
	if handler < 0 {
		return error('route `${path}` has a negative handler index')
	}
	segments := parse_pattern(path)!
	mut idx := 0
	for segment in segments {
		idx = t.descend(idx, segment, path)!
	}
	if t.nodes[idx].handlers[int(method)] != -1 {
		return error('route `${path}` already has a ${method.str()} handler')
	}
	t.nodes[idx].handlers[int(method)] = handler
}

// descend returns the child of `idx` for `segment`, creating it when absent. A
// second param or wildcard name in one position is an error: silently reusing
// the existing slot would make `/users/{id}` fill a `name` param.
fn (mut t Trie) descend(idx int, segment Segment, path string) !int {
	mut current := t.nodes[idx]
	match segment.kind {
		.static {
			existing := current.static[segment.text] or { -1 }
			if existing >= 0 {
				return existing
			}
		}
		.param {
			if current.param >= 0 {
				if current.param_name != segment.name {
					return error('route `${path}` uses the parameter `${segment.name}` where `${current.param_name}` is already registered')
				}
				return current.param
			}
		}
		.wildcard {
			if current.wildcard >= 0 {
				if current.wildcard_name != segment.name {
					return error('route `${path}` uses the wildcard `${segment.name}` where `${current.wildcard_name}` is already registered')
				}
				return current.wildcard
			}
		}
	}
	t.nodes << Node{}
	next := t.nodes.len - 1
	match segment.kind {
		.static {
			current.static[segment.text] = next
		}
		.param {
			current.param = next
			current.param_name = segment.name
		}
		.wildcard {
			current.wildcard = next
			current.wildcard_name = segment.name
		}
	}
	t.nodes[idx] = current
	return next
}

// parse_pattern splits a route pattern into segments and validates it. An empty
// segment is allowed only at the end, where it encodes the trailing slash: `/x`
// and `/x/` are different routes.
fn parse_pattern(path string) ![]Segment {
	if !path.starts_with('/') {
		return error('route path `${path}` must start with /')
	}
	raw := path[1..].split('/')
	mut segments := []Segment{cap: raw.len}
	mut seen := map[string]bool{}
	for i, text in raw {
		last := i == raw.len - 1
		if text == '' {
			if !last {
				return error('route path `${path}` has an empty segment')
			}
			segments << Segment{ kind: .static }
			continue
		}
		if text.len >= 2 && text[0] == `{` && text[text.len - 1] == `}` {
			inner := text[1..text.len - 1]
			mut kind := SegmentKind.param
			mut name := inner
			if inner.starts_with('*') {
				kind = .wildcard
				name = inner[1..]
				if !last {
					return error('route path `${path}` has a wildcard before the last segment')
				}
			}
			if name == '' {
				return error('route path `${path}` has a ${kind_name(kind)} without a name')
			}
			if seen[name] {
				return error('route path `${path}` repeats the parameter `${name}`')
			}
			seen[name] = true
			segments << Segment{
				kind: kind
				name: name
			}
			continue
		}
		if text.contains('{') || text.contains('}') {
			return error('route path `${path}` has a malformed segment `${text}`')
		}
		segments << Segment{
			kind: .static
			text: text
		}
	}
	return segments
}

// kind_name names a segment kind in an error message.
fn kind_name(kind SegmentKind) string {
	return match kind {
		.static { 'literal' }
		.param { 'parameter' }
		.wildcard { 'wildcard' }
	}
}
