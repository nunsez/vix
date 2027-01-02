module vix

// state.v holds the request-scoped values. A value is a `&T` tagged with
// the runtime type name, so a wrong `get[T]` is an error instead of
// reinterpreted memory: the type parameter is not linked to the string key at
// compile time.

// set stores `v` under `key` for the rest of the request. A key that already
// holds a value is overwritten in place, so `get` never returns a stale entry.
// Keys are namespaced by convention (`'users.user'`) and declared as
// module-level consts to avoid collisions between middleware.
//
// The value must outlive the request. `&T{}` is heap-allocated, so the common
// form is safe; a pointer to a stack local is not rejected by the compiler and
// becomes dangling when its frame returns.
pub fn (mut c Request) set[T](key string, v &T) {
	typ := typeof[T]().name
	for i, kv in c.state {
		if kv.key == key {
			c.state[i] = StateKV{
				key:   key
				typ:   typ
				value: v
			}
			return
		}
	}
	c.state << StateKV{
		key:   key
		typ:   typ
		value: v
	}
}

// get returns the value stored under `key`. A missing key and a value stored
// under a different type are both errors; the second one names both types
// instead of returning garbage.
pub fn (c &Request) get[T](key string) !&T {
	kv := c.find_state(key) or { return vix_error('no state value under key "${key}"') }
	typ := typeof[T]().name
	if kv.typ != typ {
		return vix_error('state key "${key}" holds ${kv.typ}, requested ${typ}')
	}
	return unsafe { &T(kv.value) }
}

// get_opt is the optional form of get: it returns none for a missing key and
// for a value stored under a different type. The name follows the stdlib
// convention for a lookup that may be absent (`maps.DefaultMap.get_opt`), not
// the `try_*` prefix, which marks an attempt that can fail.
pub fn (c &Request) get_opt[T](key string) ?&T {
	kv := c.find_state(key) or { return none }
	if kv.typ != typeof[T]().name {
		return none
	}
	return unsafe { &T(kv.value) }
}

// app returns the application struct passed to `vix.new`. It is a plain cast of
// the stored pointer, not a lookup: `T` must be the type the app was created
// with, and no type tag guards it. A context that was not created by an app has
// no application, so it panics instead of returning a nil pointer that fails
// later at the first field access.
pub fn (c &Ctx) app[T]() &T {
	if isnil(c.req.app_ptr) || isnil(c.req.app_ptr.user_state_ptr) {
		panic('vix: app[${typeof[T]().name}]() called on a context with no app; the context must come from vix.new(app)')
	}
	return unsafe { &T(c.req.app_ptr.user_state_ptr) }
}

// find_state returns the entry for `key`, or none when it is absent.
fn (c &Request) find_state(key string) ?StateKV {
	for kv in c.state {
		if kv.key == key {
			return kv
		}
	}
	return none
}
