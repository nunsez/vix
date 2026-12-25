module vix

import sync
import sync.stdatomic
import time

// ScratchBuf is the scratch a handler asks for. It is a plain struct: the value is
// heap-allocated by the factory and owned by the store, so no `@[heap]` annotation
// is needed (E76).
struct ScratchBuf {
mut:
	touched int
}

// reset clears the request-scoped field and keeps the object for the next request.
fn (mut b ScratchBuf) reset() {
	b.touched = 0
}

// ScratchCounter is a second scratch type, to prove two keys do not collide.
struct ScratchCounter {
mut:
	n int
}

fn (mut c ScratchCounter) reset() {
	c.n = 0
}

// ScratchProbe records what the handlers saw. The slot list is filled from two
// goroutines, so it is guarded; the counters are atomics for the same reason.
@[heap]
struct ScratchProbe {
mut:
	lock    sync.Mutex
	slots   []voidptr
	seen    []int
	created u64
	arrived u64
}

fn (mut p ScratchProbe) record(slot voidptr) {
	p.lock.lock()
	p.slots << slot
	p.lock.unlock()
}

fn (mut p ScratchProbe) note(n int) {
	p.lock.lock()
	p.seen << n
	p.lock.unlock()
}

// worker_serve drives one request on its own goroutine, so two requests overlap.
fn worker_serve(app &App, raw &RawRequest, done chan Reply) {
	done <- app.serve(raw)
}

// worker_wait blocks until `counter` reaches `want`, and reports whether it did
// before the deadline. The test uses it instead of a sleep: two requests must
// hold their slots at the same time, not merely run close together.
fn worker_wait(counter &u64, want u64) bool {
	deadline := time.sys_mono_now() + u64(2 * time.second)
	for stdatomic.load_u64(counter) < want {
		if time.sys_mono_now() >= deadline {
			return false
		}
		time.sleep(time.millisecond)
	}
	return true
}

// worker_panics reports whether `f` panicked. `recover()` must be called directly
// in a defer block, and a function that recovers returns the zero value of its
// result type, so the answer travels through a pointer.
fn worker_panics(out &bool, f fn ()) {
	defer {
		if _ := recover() {
			unsafe {
				*out = true
			}
		}
	}
	f()
}

fn worker_request() &RawRequest {
	return &RawRequest{
		method: 'GET'.bytes()
		path:   '/slot'.bytes()
	}
}

fn test_scratch_separate_stores_do_not_share_values() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf](
		factory: fn [probe] () Resettable {
			stdatomic.add_u64(&probe.created, 1)
			return &ScratchBuf{}
		}
	)
	app.routes(fn [probe, key] (mut r Router) ! {
		r.get('/slot', fn [probe, key] (mut c Ctx) ! {
			probe.record(voidptr(c.scratch[ScratchBuf](key)))
			// Neither request may return before both hold a slot, so a shared slot
			// cannot hide behind a scheduling accident.
			stdatomic.add_u64(&probe.arrived, 1)
			if !worker_wait(&probe.arrived, 2) {
				return fail(status: 500, message: 'the second request never arrived')
			}
			c.resp.text('ok')
		})!
	})!
	first_store := &ScratchStore{}
	second_store := &ScratchStore{}
	mut first_raw := worker_request()
	first_raw.scratch = first_store
	mut second_raw := worker_request()
	second_raw.scratch = second_store
	done := chan Reply{}
	spawn worker_serve(app, first_raw, done)
	spawn worker_serve(app, second_raw, done)
	first := <-done
	second := <-done
	assert first.status == 200, 'expected 200, got ${first.status}'
	assert second.status == 200, 'expected 200, got ${second.status}'
	assert probe.slots.len == 2, 'expected 2 recorded slots, got ${probe.slots.len}'
	assert probe.slots[0] != probe.slots[1], 'two concurrent requests must not share a slot'
	assert probe.created == 2, 'expected 2 slots for 2 concurrent requests, got ${probe.created}'
	assert !first_store.active && !second_store.active, 'both stores must be left after the requests'
}

fn test_scratch_resets_scratch_on_each_request() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf](
		factory: fn [probe] () Resettable {
			stdatomic.add_u64(&probe.created, 1)
			return &ScratchBuf{}
		}
	)
	app.routes(fn [probe, key] (mut r Router) ! {
		r.get('/slot', fn [probe, key] (mut c Ctx) ! {
			mut buf := c.scratch[ScratchBuf](key)
			probe.note(buf.touched)
			buf.touched = 42
			c.resp.text('ok')
		})!
	})!
	store := &ScratchStore{}
	mut raw := worker_request()
	raw.scratch = store
	for i in 0 .. 3 {
		resp := app.serve(raw)
		assert resp.status == 200, 'request ${i}: expected 200, got ${resp.status}'
		assert !store.active, 'request ${i}: the store must be left after the request'
	}
	assert probe.created == 1, 'a reused store must not create the value again'
	assert store.values.len == 1, 'the store must keep one value for the key'
	assert probe.seen.len == 3, 'expected 3 observations, got ${probe.seen.len}'
	assert probe.seen[0] == 0 && probe.seen[1] == 0 && probe.seen[2] == 0, 'every request must see clean scratch, got ${probe.seen}'
}

fn test_scratch_resets_a_newly_created_slot() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf](
		factory: fn () Resettable {
			return &ScratchBuf{
				touched: 99
			}
		}
	)
	app.routes(fn [probe, key] (mut r Router) ! {
		r.get('/slot', fn [probe, key] (mut c Ctx) ! {
			buf := c.scratch[ScratchBuf](key)
			probe.note(buf.touched)
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert probe.seen == [0], 'the first access must reset a new slot, got ${probe.seen}'
}

fn test_scratch_keys_are_independent() {
	probe := &ScratchProbe{}
	app := new(probe)
	buf_key := app.scratch[ScratchBuf](
		factory: fn () Resettable {
			return &ScratchBuf{}
		}
	)
	cnt_key := app.scratch[ScratchCounter](
		factory: fn () Resettable {
			return &ScratchCounter{}
		}
	)
	app.routes(fn [buf_key, cnt_key] (mut r Router) ! {
		r.get('/slot', fn [buf_key, cnt_key] (mut c Ctx) ! {
			mut buf := c.scratch[ScratchBuf](buf_key)
			mut cnt := c.scratch[ScratchCounter](cnt_key)
			if voidptr(buf) == voidptr(cnt) {
				return fail(status: 500, message: 'two keys shared one object')
			}
			buf.touched = 7
			cnt.n = 9
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 200, 'expected 200, got ${resp.status}'
}

fn test_scratch_defaults_to_a_zero_value() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf]()
	assert app.scratch_factories.len == 1, 'the default path must still register one factory'
	created := app.scratch_factories[0]()
	assert created is ScratchBuf, 'the default factory must build the registered type'
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			buf := c.scratch[ScratchBuf](key)
			if buf.touched != 0 {
				return fail(status: 500, message: 'the default scratch must be zero')
			}
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 200, 'expected 200, got ${resp.status}'
}

fn test_scratch_without_a_store_panics() {
	mut c := Ctx{}
	mut panicked := false
	worker_panics(&panicked, fn [mut c] () {
		_ := c.scratch[ScratchBuf](ScratchKey{ idx: 0 })
	})
	assert panicked, 'a context without a scratch store must panic, not return nil'
}

fn test_scratch_expires_with_the_request() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf](
		factory: fn [probe] () Resettable {
			return &ScratchBuf{}
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			_ := c.scratch[ScratchBuf](key)
			c.resp.text('ok')
		})!
	})!
	mut c := Ctx{}
	app.serve_into(mut c, worker_request())
	assert c.resp.status == 200, 'expected 200, got ${c.resp.status}'
	mut panicked := false
	worker_panics(&panicked, fn [mut c, key] () {
		_ := c.scratch[ScratchBuf](key)
	})
	assert panicked, 'a retained context must not hand out a slot another request owns'
}

fn test_scratch_reentrant_request_gets_its_own_store() {
	probe := &ScratchProbe{}
	app := new(probe)
	store := &ScratchStore{}
	key := app.scratch[ScratchBuf](
		factory: fn () Resettable {
			return &ScratchBuf{}
		}
	)
	app.routes(fn [app, store, key] (mut r Router) ! {
		r.get('/slot', fn [app, store, key] (mut c Ctx) ! {
			mut outer := c.scratch[ScratchBuf](key)
			outer.touched = 7
			nested := &RawRequest{
				method:  'GET'.bytes()
				path:    '/inner'.bytes()
				scratch: store
			}
			inner_resp := app.serve(nested)
			if inner_resp.status != 200 {
				return fail(status: 500, message: 'nested request failed')
			}
			if outer.touched != 7 {
				return fail(status: 500, message: 'nested request reused the outer store')
			}
			c.resp.text('ok')
		})!
		r.get('/inner', fn [key] (mut c Ctx) ! {
			mut inner := c.scratch[ScratchBuf](key)
			if inner.touched != 0 {
				return fail(status: 500, message: 'inner scratch was not clean')
			}
			inner.touched = 9
			c.resp.text('inner')
		})!
	})!
	mut raw := worker_request()
	raw.scratch = store
	resp := app.serve(raw)
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert !store.active, 'the outer store must be left after the request'
}

fn test_scratch_factory_panic_is_a_500() {
	app := new(&ScratchProbe{})
	key := app.scratch[ScratchBuf](
		factory: fn () Resettable {
			panic('factory exploded')
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			_ := c.scratch[ScratchBuf](key)
			c.resp.text('ok')
		})!
	})!
	store := &ScratchStore{}
	mut raw := worker_request()
	raw.scratch = store
	resp := app.serve(raw)
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert app.inflight.value() == 0, 'a panicking factory must not cost the request its in-flight count'
	assert !store.active, 'a panicking factory must leave the store'
}

fn test_scratch_wrong_type_panics() {
	probe := &ScratchProbe{}
	app := new(probe)
	key := app.scratch[ScratchBuf](
		factory: fn () Resettable {
			return &ScratchBuf{}
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			// The key was registered for ScratchBuf; reading it as ScratchCounter must
			// fail the checked cast, which the dispatcher renders as a 500.
			_ := c.scratch[ScratchCounter](key)
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 500, 'expected 500 for a key/type mismatch, got ${resp.status}'
}
