module vix

// HeaderKV is one request or response header. Headers are a slice, never a map,
// because a map field costs 33 ns per response.
pub struct HeaderKV {
pub:
	key   string
	value string
}

// ParamKV is one path or query parameter, decoded on access.
pub struct ParamKV {
pub:
	key   string
	value string
}

// StateKV is one request-scoped value. `typ` is the runtime type tag that makes
// a wrong `get[T]` a loud error instead of reinterpreted memory.
pub struct StateKV {
pub:
	key   string
	typ   string
	value voidptr
}
