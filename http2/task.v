module http2

import sync
import time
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
@[heap]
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

// TaskTracker counts request tasks that are still running. Shutdown stops new
// tasks, closes the connections and waits until every task has left before the
// shared scratch pool is freed.
@[heap]
struct TaskTracker {
mut:
	mu       sync.Mutex
	active   int
	stopping bool
}

fn new_task_tracker() &TaskTracker {
	return &TaskTracker{}
}

fn (mut t TaskTracker) enter() bool {
	t.mu.lock()
	if t.stopping {
		t.mu.unlock()
		return false
	}
	t.active++
	t.mu.unlock()
	return true
}

fn (mut t TaskTracker) leave() {
	t.mu.lock()
	if t.active > 0 {
		t.active--
	}
	t.mu.unlock()
}

fn (mut t TaskTracker) begin_shutdown() {
	t.mu.lock()
	t.stopping = true
	t.mu.unlock()
}

fn (mut t TaskTracker) wait_until(deadline u64) bool {
	for {
		t.mu.lock()
		active := t.active
		t.mu.unlock()
		if active == 0 {
			return true
		}
		if deadline != 0 && time.sys_mono_now() >= deadline {
			return false
		}
		time.sleep(time.millisecond)
	}
}
