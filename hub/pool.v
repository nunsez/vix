module hub

import sync.stdatomic
import time
import vix.internal.cpu

// Pool is a set of independent hub loops in one process. A connection is
// assigned to one loop and stays there; the loops share no backend, wake pipe,
// timer heap or connection map. `post` spreads work over the loops round-robin,
// `publish` fans a message out to every loop, and `run`, `stop` and `close` apply
// to the whole set.
pub struct Pool {
mut:
	opts    HubOpts
	loops   []&Hub
	next    u64
	next_id u64
	started u64
}

// new_pool creates a pool with `opts.workers` independent loops. A worker count
// of zero resolves to one loop per available CPU and a negative count is an error. Each
// loop is created with the same options, including the clock and connection
// limits.
pub fn new_pool(opts HubOpts) !&Pool {
	mut scope := heap_scope()
	mut p := &Pool{
		opts: opts
	}
	scope.end()
	p.resize(opts.workers)!
	return p
}

// resize replaces the pool's loops with `workers` loops. It is only valid before
// `run` starts the pool; a zero count resolves to one loop per available CPU. A running
// pool refuses the change, because connections already own their loop and their
// registration ids.
pub fn (mut p Pool) resize(workers int) ! {
	count := if workers == 0 {
		cpu.available_cpus()
	} else {
		workers
	}
	if count < 1 {
		return error('hub: HubOpts.workers must be positive, got ${workers}')
	}
	if stdatomic.load_u64(&p.started) != 0 {
		return error('hub: cannot resize a running pool')
	}
	if p.loops.len == count {
		p.opts.workers = count
		return
	}
	for existing in p.loops {
		mut loop := unsafe { &Hub(existing) }
		loop.close()
	}
	p.loops.clear()
	p.next = 0
	for _ in 0 .. count {
		mut loop := new(p.opts) or {
			for created in p.loops {
				mut l := unsafe { &Hub(created) }
				l.close()
			}
			p.loops.clear()
			return err
		}
		loop.pool = p
		mut loop_scope := heap_scope()
		grow_heap(mut p.loops, p.loops.len + 1)
		p.loops << loop
		loop_scope.end()
	}
	p.opts.workers = count
}

// workers returns how many loops the pool owns.
pub fn (p &Pool) workers() int {
	return p.loops.len
}

// loop_at returns the loop at `index`, or none when the index is outside the
// pool. A transport that shares the pool uses it to give each worker one loop.
pub fn (p &Pool) loop_at(index int) ?&Hub {
	if index < 0 || index >= p.loops.len {
		return none
	}
	return p.loops[index]
}

// next_loop returns the next loop in round-robin order. A caller that assigns a
// long-lived connection itself uses it to spread connections over the loops and
// then posts the attach to the returned loop.
pub fn (mut p Pool) next_loop() &Hub {
	idx := stdatomic.add_u64(&p.next, 1) - 1
	return p.loops[int(idx % u64(p.loops.len))]
}

// post schedules `cb` on the next loop in round-robin order and wakes that loop.
// The callback receives the loop it runs on, so it can attach a connection or
// register a timer on that loop's state.
pub fn (mut p Pool) post(cb fn (mut h Hub)) {
	if isnil(cb) {
		return
	}
	mut loop := p.next_loop()
	loop.post(cb)
}

// publish fans `data` out to every loop in the pool. The topic and payload are
// copied once and shared by all loops; the last loop to deliver releases them.
pub fn (mut p Pool) publish(topic string, data []u8) {
	if p.loops.len == 0 {
		return
	}
	mut scope := heap_scope()
	publish := Publish{
		topic: topic.clone()
		data:  data.clone()
		ref:   &PublishRef{
			refs: u64(p.loops.len)
		}
	}
	scope.end()
	for i in 0 .. p.loops.len {
		mut loop := p.loops[i]
		loop.enqueue_publish(publish)
	}
}

// attach hands a connection to the pool's only loop. It is the direct seam a
// single-loop pool uses in tests and before `run`; a pool with several loops
// refuses it, because the connection must be attached on the loop thread that
// owns it.
pub fn (mut p Pool) attach(conn Conn, handler Handler) !&Client {
	if p.loops.len != 1 {
		return error('hub: attach requires a pool with one loop, got ${p.loops.len}')
	}
	mut loop := unsafe { &Hub(p.loops[0]) }
	return loop.attach(conn, handler)
}

// user_data returns the caller's value the pool was created with.
pub fn (p &Pool) user_data() voidptr {
	return p.opts.user_data
}

// run drives every loop until `stop` is called and returns after every loop has
// drained its connections and closed its descriptors. The first loop runs on the
// caller's thread; the rest run on threads of their own. A failure in any loop
// stops the whole pool and is returned after all loops have exited.
pub fn (mut p Pool) run() ! {
	stdatomic.store_u64(&p.started, 1)
	if p.loops.len == 1 {
		return p.loops[0].run()
	}
	mut threads := []thread string{cap: p.loops.len - 1}
	for i in 1 .. p.loops.len {
		loop := p.loops[i]
		pool := unsafe { &Pool(p) }
		threads << spawn run_pool_loop(pool, loop)
	}
	mut first_err := ''
	p.loops[0].run() or {
		first_err = err.msg()
		p.stop()
	}
	messages := threads.wait()
	for message in messages {
		if message != '' && first_err == '' {
			first_err = message
		}
	}
	if first_err != '' {
		return error('hub: ${first_err}')
	}
}

// run_pool_loop runs one loop of a pool on its own thread and stops the other
// loops if it fails, so the pool's run does not wait forever on siblings.
fn run_pool_loop(pool &Pool, loop &Hub) string {
	mut l := unsafe { &Hub(loop) }
	l.run() or {
		mut p := unsafe { &Pool(pool) }
		p.stop()
		return err.msg()
	}
	return ''
}

// stop asks every loop in the pool to return from run. It is safe to call from
// another thread and idempotent.
pub fn (mut p Pool) stop() {
	for i in 0 .. p.loops.len {
		mut loop := p.loops[i]
		loop.stop()
	}
}

// close releases every loop in the pool, including its backend and self-pipe.
// It must not run while the pool is being driven by run.
pub fn (mut p Pool) close() {
	for i in 0 .. p.loops.len {
		mut loop := p.loops[i]
		loop.close()
	}
}

// poll_once drives one turn of a one-loop pool. It is the deterministic seam a
// test uses to advance the loop by hand; a pool with more than one loop refuses
// it because there is no single backend to wait on.
pub fn (mut p Pool) poll_once(timeout time.Duration) !int {
	if p.loops.len != 1 {
		return error('hub: poll_once requires a pool with one loop, got ${p.loops.len}')
	}
	return p.loops[0].poll_once(timeout)
}
