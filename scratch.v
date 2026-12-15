module vix

import sync

// scratch.v holds the per-middleware scratch: the pool that leases a slot per request,
// the key that names one middleware's storage, and the accessor a handler reads it
// through. A slot belongs to one request at a time and goes back to the pool when
// the request ends, so nothing keys on thread identity (D65): a future scheduler
// may move a request to another thread between two requests without the handler
// noticing.

// Resettable is the scratch contract: a type registered with `App.scratch`
// must implement `reset()`, which the framework calls on the first access in each
// request. The factory returns it, so the concrete type travels with the value and
// the accessor's checked cast can reject a key read as the wrong type.
pub interface Resettable {
mut:
	reset()
}

// ScratchKey names one middleware's storage in the pool. It is created by
// `App.scratch` and captured by the middleware that owns it. The field is private
// and the struct is `@[noinit]`, so a key cannot be constructed outside the
// module: it comes from the application and not from an arbitrary integer.
@[noinit]
pub struct ScratchKey {
	idx int
}

// ScratchSlot is one leased scratch: the value of every registered key and the
// request generation each value was last reset for. `reset_ids` doubles as the
// "not created yet" marker: a zero means the factory has never run for that key
// on this slot.
struct ScratchSlot {
mut:
	values    []Resettable
	reset_ids []u64
	req_id    u64
}

// ScratchPool leases the scratch an application configured with
// `App.scratch`. A slot is created when every idle one is taken, so the pool
// grows to the peak number of concurrent requests and no further.
struct ScratchPool {
mut:
	lock      sync.Mutex
	factories []fn () Resettable
	idle      []&ScratchSlot
}

// register stores a factory and returns the key that names it. It is written
// once, before the first request, and read without the lock afterwards, so it must
// not change while requests are running.
fn (mut p ScratchPool) register(factory fn () Resettable) ScratchKey {
	idx := p.factories.len
	p.factories << factory
	return ScratchKey{
		idx: idx
	}
}

// lease returns a slot for one request. An application without a registered key
// pays nothing: the check comes before the lock and returns a nil slot.
fn (mut p ScratchPool) lease() &ScratchSlot {
	if p.factories.len == 0 {
		return unsafe { nil }
	}
	p.lock.lock()
	mut slot := if p.idle.len > 0 { p.idle.pop() } else { p.new_slot() }
	p.lock.unlock()
	slot.req_id++
	return slot
}

// new_slot allocates one slot for every registered key. It runs under the pool
// lock, only when no idle slot is left.
fn (mut p ScratchPool) new_slot() &ScratchSlot {
	return &ScratchSlot{
		// A zero interface is invalid, so V requires `unsafe` for a
		// length-initialized slice of interfaces. Every element is written before it
		// is read: `reset_ids` stays 0 until the factory runs, and the accessor
		// overwrites the zero value at that point, so the zero interface is never
		// dereferenced.
		values:    unsafe { []Resettable{len: p.factories.len} }
		reset_ids: []u64{len: p.factories.len}
		req_id:    0
	}
}

// release returns a slot to the pool. A nil slot is the no-key case and is
// ignored, so the dispatcher needs no branch of its own.
fn (mut p ScratchPool) release(slot &ScratchSlot) {
	if isnil(slot) {
		return
	}
	p.lock.lock()
	p.idle << slot
	p.lock.unlock()
}

// scratch returns the scratch slot leased for this request, cast to `T`.
// The slot is created by the factory passed to `App.scratch` and belongs to
// this request alone until it returns, so a handler needs no lock around it. It
// is valid only inside the request: after the response is built the slot goes back
// to the pool and another request may own it, so a retained `&Ctx` panics instead
// of handing out someone else's state.
//
// The first access in a request calls the key's `reset()` before returning, so a
// handler always sees clean scratch without remembering to clear it. The factory
// runs once per slot, when that slot is first created, and `reset()` is where a
// middleware keeps what should survive (a buffer's capacity, for example).
//
//	key := app.scratch[Buf](factory: fn () Resettable { return &Buf{} })
//	// in a handler
//	buf := c.scratch[Buf](key)
pub fn (c &Ctx) scratch[T](key ScratchKey) &T {
	c.req.check_alive('scratch')
	if isnil(c.req.scratch_ptr) {
		panic('vix: scratch[${typeof[T]().name}]() called on a context with no leased slot; configure one with App.scratch')
	}
	mut slot := c.req.scratch_ptr
	mut value := slot.values[key.idx]
	if slot.reset_ids[key.idx] == 0 {
		value = c.req.app_ptr.scratch_pool.factories[key.idx]()
		value.reset()
		slot.values[key.idx] = value
		slot.reset_ids[key.idx] = slot.req_id
	} else if slot.reset_ids[key.idx] != slot.req_id {
		value.reset()
		slot.reset_ids[key.idx] = slot.req_id
	}
	return value as &T
}
