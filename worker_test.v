module vix

import sync
import sync.stdatomic
import time

// WorkerBuf is the scratch a handler asks for. It is a plain struct: the slot is
// heap-allocated by the factory and leased, so no `@[heap]` annotation is needed
// (E76).
struct WorkerBuf {
mut:
	touched int
}

// reset clears the request-scoped field and keeps the object for the next request.
fn (mut b WorkerBuf) reset() {
	b.touched = 0
}

// WorkerCounter is a second scratch type, to prove two keys do not collide.
struct WorkerCounter {
mut:
	n int
}

fn (mut c WorkerCounter) reset() {
	c.n = 0
}

// WorkerProbe records what the handlers saw. The slot list is filled from two
// goroutines, so it is guarded; the counters are atomics for the same reason.
@[heap]
struct WorkerProbe {
mut:
	lock    sync.Mutex
	slots   []voidptr
	seen    []int
	created u64
	arrived u64
}

fn (mut p WorkerProbe) record(slot voidptr) {
	p.lock.lock()
	p.slots << slot
	p.lock.unlock()
}

fn (mut p WorkerProbe) note(n int) {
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

fn test_worker_state_leases_a_slot_per_request() {
	probe := &WorkerProbe{}
	app := new(probe)
	key := app.worker_state[WorkerBuf](
		factory: fn [probe] () Resettable {
			stdatomic.add_u64(&probe.created, 1)
			return &WorkerBuf{}
		}
	)
	app.routes(fn [probe, key] (mut r Router) ! {
		r.get('/slot', fn [probe, key] (mut c Ctx) ! {
			probe.record(voidptr(c.worker_state[WorkerBuf](key)))
			// Neither request may return before both hold a slot, so a shared slot
			// cannot hide behind a scheduling accident.
			stdatomic.add_u64(&probe.arrived, 1)
			if !worker_wait(&probe.arrived, 2) {
				return fail(status: 500, message: 'the second request never arrived')
			}
			c.resp.text('ok')
		})!
	})!
	done := chan Reply{}
	spawn worker_serve(app, worker_request(), done)
	spawn worker_serve(app, worker_request(), done)
	first := <-done
	second := <-done
	assert first.status == 200, 'expected 200, got ${first.status}'
	assert second.status == 200, 'expected 200, got ${second.status}'
	assert probe.slots.len == 2, 'expected 2 recorded slots, got ${probe.slots.len}'
	assert probe.slots[0] != probe.slots[1], 'two concurrent requests must not share a slot'
	assert probe.created == 2, 'expected 2 slots for 2 concurrent requests, got ${probe.created}'
	assert app.workers.idle.len == 2, 'both slots must be back in the pool'
}

fn test_worker_state_resets_scratch_on_each_request() {
	probe := &WorkerProbe{}
	app := new(probe)
	key := app.worker_state[WorkerBuf](
		factory: fn [probe] () Resettable {
			stdatomic.add_u64(&probe.created, 1)
			return &WorkerBuf{}
		}
	)
	app.routes(fn [probe, key] (mut r Router) ! {
		r.get('/slot', fn [probe, key] (mut c Ctx) ! {
			mut buf := c.worker_state[WorkerBuf](key)
			probe.note(buf.touched)
			buf.touched = 42
			c.resp.text('ok')
		})!
	})!
	for i in 0 .. 3 {
		resp := app.serve(worker_request())
		assert resp.status == 200, 'request ${i}: expected 200, got ${resp.status}'
		assert app.workers.idle.len == 1, 'request ${i}: the slot must be back in the pool'
	}
	assert probe.created == 1, 'a returned slot must be leased again, not recreated'
	assert probe.seen.len == 3, 'expected 3 observations, got ${probe.seen.len}'
	assert probe.seen[0] == 0 && probe.seen[1] == 0 && probe.seen[2] == 0, 'every request must see clean scratch, got ${probe.seen}'
}

fn test_worker_state_keys_are_independent() {
	probe := &WorkerProbe{}
	app := new(probe)
	buf_key := app.worker_state[WorkerBuf](
		factory: fn () Resettable {
			return &WorkerBuf{}
		}
	)
	cnt_key := app.worker_state[WorkerCounter](
		factory: fn () Resettable {
			return &WorkerCounter{}
		}
	)
	app.routes(fn [buf_key, cnt_key] (mut r Router) ! {
		r.get('/slot', fn [buf_key, cnt_key] (mut c Ctx) ! {
			mut buf := c.worker_state[WorkerBuf](buf_key)
			mut cnt := c.worker_state[WorkerCounter](cnt_key)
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

fn test_worker_state_defaults_to_a_zero_value() {
	probe := &WorkerProbe{}
	app := new(probe)
	key := app.worker_state[WorkerBuf]()
	assert app.workers.factories.len == 1, 'the default path must still register one factory'
	created := app.workers.factories[0]()
	assert created is WorkerBuf, 'the default factory must build the registered type'
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			buf := c.worker_state[WorkerBuf](key)
			if buf.touched != 0 {
				return fail(status: 500, message: 'the default scratch must be zero')
			}
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	assert app.workers.idle.len == 1, 'the slot must be back in the pool'
}

fn test_worker_state_without_a_leased_slot_panics() {
	mut c := Ctx{}
	mut panicked := false
	worker_panics(&panicked, fn [mut c] () {
		_ := c.worker_state[WorkerBuf](WorkerKey{ idx: 0 })
	})
	assert panicked, 'a context without a leased slot must panic, not return nil'
}

fn test_worker_state_expires_with_the_request() {
	probe := &WorkerProbe{}
	app := new(probe)
	key := app.worker_state[WorkerBuf](
		factory: fn [probe] () Resettable {
			return &WorkerBuf{}
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			_ := c.worker_state[WorkerBuf](key)
			c.resp.text('ok')
		})!
	})!
	mut c := Ctx{}
	app.serve_into(mut c, worker_request())
	assert c.resp.status == 200, 'expected 200, got ${c.resp.status}'
	mut panicked := false
	worker_panics(&panicked, fn [mut c, key] () {
		_ := c.worker_state[WorkerBuf](key)
	})
	assert panicked, 'a retained context must not hand out a slot another request owns'
}

fn test_worker_state_factory_panic_is_a_500() {
	app := new(&WorkerProbe{})
	key := app.worker_state[WorkerBuf](
		factory: fn () Resettable {
			panic('factory exploded')
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			_ := c.worker_state[WorkerBuf](key)
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert app.inflight == 0, 'a panicking factory must not cost the request its concurrency slot'
}

fn test_worker_state_wrong_type_panics() {
	probe := &WorkerProbe{}
	app := new(probe)
	key := app.worker_state[WorkerBuf](
		factory: fn () Resettable {
			return &WorkerBuf{}
		}
	)
	app.routes(fn [key] (mut r Router) ! {
		r.get('/slot', fn [key] (mut c Ctx) ! {
			// The key was registered for WorkerBuf; reading it as WorkerCounter must
			// fail the checked cast, which the dispatcher renders as a 500.
			_ := c.worker_state[WorkerCounter](key)
			c.resp.text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 500, 'expected 500 for a key/type mismatch, got ${resp.status}'
}
