module vix

import vix.internal.heap as vheap

// scratch.v holds the per-middleware scratch: the key that names one
// middleware's storage, the per-lane store that keeps the values between
// requests, and the accessor a handler reads it through. A store belongs to one
// execution lane — a transport's worker loop — and serves one request at a
// time, so nothing keys on thread identity (D65): a future scheduler may move a
// request to another thread between two requests without the handler noticing.

// Resettable is the scratch contract: a type registered with `App.scratch`
// must implement `reset()`, which the framework calls on the first access in each
// request. The factory returns it, so the concrete type travels with the value and
// the accessor's checked cast can reject a key read as the wrong type.
pub interface Resettable {
mut:
	reset()
}

// ScratchKey names one middleware's storage. It is created by `App.scratch`
// and captured by the middleware that owns it. The field is private and the
// struct is `@[noinit]`, so a key cannot be constructed outside the module: it
// comes from the application and not from an arbitrary integer.
@[noinit]
pub struct ScratchKey {
	idx int
}

// ScratchStore is one execution lane's reusable scratch: the value of every
// registered key and the request generation each value was last reset for.
// An adapter keeps one in its worker and hands it to each request through
// `RawRequest.scratch`; a request without a store gets a temporary one. The
// fields are private: the core enters and leaves the store around a request,
// and a value is read through `Ctx.scratch[T](key)`.
pub struct ScratchStore {
mut:
	values     []Resettable
	reset_ids  []u64
	req_id     u64
	active     bool
	persistent bool
}

// enter prepares the store for one request. It returns false when the store is
// already serving a request, so a re-entrant request falls back to a temporary
// store instead of sharing values with its caller. `count` is the number of
// registered keys; the slices grow once per store when a key is added.
//
// A persistent store belongs to a worker and outlives every request, so under
// `-prealloc` its slices and values live on the ordinary heap; a temporary store
// is request-scoped and may live in the request arena.
fn (mut s ScratchStore) enter(count int, persistent bool) bool {
	if s.active {
		return false
	}
	if s.values.len < count {
		old_values := s.values
		old_reset_ids := s.reset_ids
		$if prealloc {
			if persistent {
				mut scope := vheap.begin()
				s.values = unsafe { []Resettable{len: count} }
				s.reset_ids = []u64{len: count}
				scope.end()
			} else {
				s.values = unsafe { []Resettable{len: count} }
				s.reset_ids = []u64{len: count}
			}
		} $else {
			s.values = unsafe { []Resettable{len: count} }
			s.reset_ids = []u64{len: count}
		}
		for i in 0 .. old_values.len {
			s.values[i] = old_values[i]
			s.reset_ids[i] = old_reset_ids[i]
		}
		$if prealloc {
			if persistent {
				vheap.release(old_values)
				vheap.release(old_reset_ids)
			}
		}
	}
	s.req_id++
	s.active = true
	s.persistent = persistent
	return true
}

// leave ends the request and makes the store available to the next one.
fn (mut s ScratchStore) leave() {
	s.active = false
}

// call_scratch_factory_heap runs a factory in a heap scope under `-prealloc`,
// closing the scope even when the factory panics.
fn call_scratch_factory_heap(factory fn () Resettable) Resettable {
	mut scope := vheap.begin()
	defer {
		scope.end()
	}
	return factory()
}

// call_scratch_factory creates one value. A persistent store outlives the
// request, so under `-prealloc` the value must be allocated on the ordinary heap
// instead of the request arena.
fn call_scratch_factory(factory fn () Resettable, persistent bool) Resettable {
	$if prealloc {
		if persistent {
			return call_scratch_factory_heap(factory)
		}
	}
	return factory()
}

// scratch returns the scratch value for this request, cast to `T`.
// The value is created by the factory passed to `App.scratch` and belongs to
// this request alone until it returns, so a handler needs no lock around it. It
// is valid only inside the request: after the response is built the store is
// left and another request may own it, so a retained `&Ctx` panics instead of
// handing out someone else's state.
//
// The first access in a request calls the key's `reset()` before returning, so a
// handler always sees clean scratch without remembering to clear it. The factory
// runs once per store, when that store first creates the key, and `reset()` is
// where a middleware keeps what should survive (a buffer's capacity, for example).
//
//	key := app.scratch[Buf](factory: fn () Resettable { return &Buf{} })
//	// in a handler
//	buf := c.scratch[Buf](key)
pub fn (c &Ctx) scratch[T](key ScratchKey) &T {
	c.req.check_alive('scratch')
	mut store := c.req.scratch_ptr
	if isnil(store) {
		panic('vix: scratch[${typeof[T]().name}]() called on a context with no scratch store; configure one with App.scratch')
	}
	if key.idx < 0 || key.idx >= store.values.len {
		panic('vix: scratch[${typeof[T]().name}]() called with a key that is not registered for this request')
	}
	mut value := store.values[key.idx]
	if store.reset_ids[key.idx] == 0 {
		value = call_scratch_factory(c.req.app_ptr.scratch_factories[key.idx], store.persistent)
		value.reset()
		store.values[key.idx] = value
		store.reset_ids[key.idx] = store.req_id
	} else if store.reset_ids[key.idx] != store.req_id {
		value.reset()
		store.reset_ids[key.idx] = store.req_id
	}
	return value as &T
}
