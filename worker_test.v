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

// WorkerProbe records what the handlers saw. The slot list is filled from two
// goroutines, so it is guarded; the counters are atomics for the same reason.
@[heap]
struct WorkerProbe {
mut:
	lock    sync.Mutex
	slots   []voidptr
	created u64
	arrived u64
}

fn (mut p WorkerProbe) record(slot voidptr) {
	p.lock.lock()
	p.slots << slot
	p.lock.unlock()
}

// worker_serve drives one request on its own goroutine, so two requests overlap.
fn worker_serve(app &App, raw &RawRequest, done chan Response) {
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
	app.worker_state(fn [probe] () voidptr {
		stdatomic.add_u64(&probe.created, 1)
		return voidptr(&WorkerBuf{})
	})
	app.routes(fn [probe] (mut r Router) ! {
		r.get('/slot', fn [probe] (mut c Ctx) !Response {
			probe.record(voidptr(c.worker_state[WorkerBuf]()))
			// Neither request may return before both hold a slot, so a shared slot
			// cannot hide behind a scheduling accident.
			stdatomic.add_u64(&probe.arrived, 1)
			if !worker_wait(&probe.arrived, 2) {
				return fail(status: 500, message: 'the second request never arrived')
			}
			return text('ok')
		})!
	})!
	done := chan Response{}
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

fn test_worker_state_is_returned_to_the_pool() {
	probe := &WorkerProbe{}
	app := new(probe)
	app.worker_state(fn [probe] () voidptr {
		stdatomic.add_u64(&probe.created, 1)
		return voidptr(&WorkerBuf{})
	})
	app.routes(fn (mut r Router) ! {
		r.get('/slot', fn (mut c Ctx) !Response {
			mut buf := c.worker_state[WorkerBuf]()
			buf.touched = 1
			return text('ok')
		})!
	})!
	for i in 0 .. 3 {
		resp := app.serve(worker_request())
		assert resp.status == 200, 'request ${i}: expected 200, got ${resp.status}'
		assert app.workers.idle.len == 1, 'request ${i}: the slot must be back in the pool'
	}
	assert probe.created == 1, 'a returned slot must be leased again, not recreated'
}

fn test_worker_state_without_a_factory_panics() {
	mut c := Ctx{}
	mut panicked := false
	worker_panics(&panicked, fn [mut c] () {
		_ := c.worker_state[WorkerBuf]()
	})
	assert panicked, 'a context without a leased slot must panic, not return nil'
}

fn test_worker_state_expires_with_the_request() {
	probe := &WorkerProbe{}
	app := new(probe)
	app.worker_state(fn [probe] () voidptr {
		return voidptr(&WorkerBuf{})
	})
	app.routes(fn (mut r Router) ! {
		r.get('/slot', fn (mut c Ctx) !Response {
			_ := c.worker_state[WorkerBuf]()
			return text('ok')
		})!
	})!
	mut c := Ctx{}
	resp := app.serve_into(mut c, worker_request())
	assert resp.status == 200, 'expected 200, got ${resp.status}'
	mut panicked := false
	worker_panics(&panicked, fn [mut c] () {
		_ := c.worker_state[WorkerBuf]()
	})
	assert panicked, 'a retained context must not hand out a slot another request owns'
}

fn test_worker_state_factory_panic_is_a_500() {
	app := new(&WorkerProbe{})
	app.worker_state(fn () voidptr {
		panic('factory exploded')
	})
	app.routes(fn (mut r Router) ! {
		r.get('/slot', fn (mut c Ctx) !Response {
			_ := c.worker_state[WorkerBuf]()
			return text('ok')
		})!
	})!
	resp := app.serve(worker_request())
	assert resp.status == 500, 'expected 500, got ${resp.status}'
	assert app.inflight == 0, 'a panicking factory must not cost the request its concurrency slot'
}
