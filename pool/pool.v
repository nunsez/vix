module pool

import sync.stdatomic
import time
import vix.internal.cpu

// err_prefix is the prefix of every message the package writes, so a log line names
// where it came from.
const err_prefix = 'vix.pool: '

// max_workers is the ceiling on the workers one pool starts. A pool exists to keep a
// blocking job off the request path, not to run a thousand of them: past a few hundred
// threads the scheduler costs more than the work, and a deployment that needs more has
// a queue in front of it.
const max_workers = 4096

// Job is one unit of work: a function the pool runs on a worker. The error it returns
// is logged, because the caller that submitted it has already moved on.
pub type Job = fn () !

// PoolOpts configures a pool.
@[params]
pub struct PoolOpts {
pub:
	// workers is how many jobs run at once. Zero means one per available CPU,
	// because only the application knows whether its blocking call is CPU- or
	// I/O-bound; a value over `max_workers` is an error and not a clamp.
	workers int
	// queue is how many jobs wait before `submit` refuses one. It must be at least
	// one: `submit` never waits, and an unbuffered handoff would make it fail
	// whenever a worker happens not to be receiving at that instant. A bounded queue
	// is the point — an unbounded one turns a slow job into a growing heap.
	queue int = 256
}

// Pool is a fixed set of workers and the queue in front of them. A handler submits a
// blocking job and answers, so the request path never waits on it.
//
// The zero value is not usable; `new` starts the workers. A pool is safe to submit to
// from several goroutines, and `close` is safe to call twice.
pub struct Pool {
	opts PoolOpts
mut:
	jobs     chan Job
	finished u64 // workers that returned, changed with atomics
	closed   u64 // 1 once close started, changed with atomics
}

// new starts `workers` workers and a queue of `queue` jobs.
//
//	pool := pool.new(workers: 8)!
//	pool.submit(fn [mailer, user] () ! {
//		mailer.send_welcome(user)!
//	})!
pub fn new(opts PoolOpts) !&Pool {
	workers := if opts.workers == 0 { cpu.available_cpus() } else { opts.workers }
	if workers < 0 {
		return error('${err_prefix}PoolOpts.workers must not be negative, got ${opts.workers}')
	}
	if workers > max_workers {
		return error('${err_prefix}PoolOpts.workers must not exceed ${max_workers}, got ${opts.workers}')
	}
	if opts.queue < 1 {
		return error('${err_prefix}PoolOpts.queue must be at least 1, got ${opts.queue}')
	}
	resolved := PoolOpts{
		workers: workers
		queue:   opts.queue
	}
	mut p := &Pool{
		opts: resolved
		jobs: chan Job{
			cap: resolved.queue
		}
	}
	for _ in 0 .. resolved.workers {
		spawn p.work()
	}
	return p
}

// submit queues `job`. It returns an error when the pool is closed or the queue is
// full, and never waits: a full queue is a signal to the caller — shed the work,
// answer a 503, or retry — and a submit that blocked would move the wait back onto
// the request path the pool exists to clear.
pub fn (mut p Pool) submit(job Job) ! {
	if stdatomic.load_u64(&p.closed) != 0 {
		return error('${err_prefix}the pool is closed')
	}
	match p.jobs.try_push(job) {
		.success {
			return
		}
		.closed {
			return error('${err_prefix}the pool is closed')
		}
		.not_ready {
			return error('${err_prefix}the queue is full: ${p.opts.queue} jobs are waiting for ${p.opts.workers} workers')
		}
	}
}

// close refuses new jobs, lets the queued ones run and waits for every worker. A job
// that never returns keeps this call waiting; a caller that must not wait uses
// `close_until`.
pub fn (mut p Pool) close() {
	p.shutdown()
	p.wait(0)
}

// close_until is `close` with a deadline: it returns true when every worker finished
// before `deadline`, a `time.sys_mono_now()` value, and false when a job outlived it.
// The jobs still running are reported and not waited for, because the process is about
// to exit either way and an unbounded wait would hang it.
pub fn (mut p Pool) close_until(deadline u64) bool {
	p.shutdown()
	return p.wait(deadline)
}

// wait blocks until every worker has returned. A `deadline` of zero means no deadline.
fn (mut p Pool) wait(deadline u64) bool {
	for stdatomic.load_u64(&p.finished) < u64(p.opts.workers) {
		if deadline != 0 && u64(time.sys_mono_now()) >= deadline {
			left := u64(p.opts.workers) - stdatomic.load_u64(&p.finished)
			eprintln('${err_prefix}${left} of ${p.opts.workers} workers outlived the shutdown deadline')
			return false
		}
		time.sleep(1 * time.millisecond)
	}
	return true
}

// shutdown closes the queue once. A closed channel still hands out what it holds, so a
// queued job is not dropped; a second call finds the flag set and returns.
fn (mut p Pool) shutdown() {
	if stdatomic.compare_and_swap_u64(&p.closed, 0, 1) {
		p.jobs.close()
	}
}

// work is the loop of one worker: it takes a job, runs it under a recover frame and
// returns when the queue is closed and drained.
fn (mut p Pool) work() {
	for {
		job := <-p.jobs or { break }
		p.run(job)
	}
	stdatomic.add_u64(&p.finished, 1)
}

// run executes one job. A panic and an error are both logged and both leave the worker
// alive: a job is application code and must not be able to stop the pool.
fn (p &Pool) run(job Job) {
	defer {
		if msg := recover() {
			eprintln('${err_prefix}a job panicked: ${msg}')
		}
	}
	job() or { eprintln('${err_prefix}a job failed: ${err.msg()}') }
}
