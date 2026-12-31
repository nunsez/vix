module http2

import sync
import vix.adapter.kit
import vix.internal.heap as vheap

// TaskExecutor runs request tasks off the connection loop. The default spawns
// one OS thread per task; a future M:N scheduler replaces the executor without
// changing the connection loop or Ctx.
pub interface TaskExecutor {
mut:
	spawn(task fn ())
}

// ThreadExecutor runs every task on its own OS thread.
struct ThreadExecutor {}

fn run_executor_task(task fn ()) {
	task()
}

fn (t ThreadExecutor) spawn(task fn ()) {
	spawn run_executor_task(task)
}

// ScratchPool is the thread-safe lease pool of request scratch workers. A task
// owns one worker for the duration of one request and returns it afterwards; a
// task may acquire and release on different threads.
struct ScratchPool {
mut:
	mu              sync.Mutex
	free            []&kit.Worker
	body_buffer_max int
	max_free        int = 64
}

fn new_scratch_pool(body_buffer_max int) &ScratchPool {
	return &ScratchPool{
		body_buffer_max: body_buffer_max
	}
}

fn (mut p ScratchPool) acquire() &kit.Worker {
	p.mu.lock()
	if p.free.len > 0 {
		w := p.free.pop()
		p.mu.unlock()
		return w
	}
	p.mu.unlock()
	return kit.new_worker(body_buffer_max: p.body_buffer_max)
}

fn (mut p ScratchPool) release(w &kit.Worker) {
	p.mu.lock()
	if p.free.len >= p.max_free {
		p.mu.unlock()
		w.free()
		vheap.release_ptr(w)
		return
	}
	p.free << w
	p.mu.unlock()
}

fn (mut p ScratchPool) free_all() {
	p.mu.lock()
	workers := p.free
	p.free = []&kit.Worker{}
	p.mu.unlock()
	for w in workers {
		w.free()
		vheap.release_ptr(w)
	}
}
