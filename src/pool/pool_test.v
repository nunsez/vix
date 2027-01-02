module pool

import time

// wait_for returns true when `ch` yields a value within a second, so a test fails
// instead of hanging when a job never runs.
fn wait_for(ch chan int) bool {
	mut received := false
	for _ in 0 .. 1000 {
		mut v := 0
		if ch.try_pop(mut v) == .success {
			received = true
			break
		}
		time.sleep(1 * time.millisecond)
	}
	return received
}

fn test_zero_workers_means_one_per_available_cpu() {
	mut p := new(workers: 0)!
	assert p.opts.workers > 0, 'zero workers must resolve to the available CPU count'
	p.close()
}

fn test_new_rejects_a_pool_it_cannot_run() {
	new(workers: -1) or {
		assert err.msg().contains('must not be negative'), err.msg()
		return
	}
	assert false, 'a negative worker count must be an error'
}

fn test_new_rejects_more_than_the_ceiling() {
	new(workers: max_workers + 1) or {
		assert err.msg().contains('4096'), err.msg()
		return
	}
	assert false, 'a pool over the ceiling must be an error'
}

fn test_new_rejects_an_unbuffered_queue() {
	new(queue: 0) or {
		assert err.msg().contains('at least 1'), err.msg()
		return
	}
	assert false, 'an unbuffered queue must be an error'
}

fn test_a_job_runs() {
	mut p := new(workers: 1)!
	done := chan int{cap: 1}
	p.submit(fn [done] () ! {
		done <- 1
	})!
	assert wait_for(done), 'the job never ran'
	p.close()
}

fn test_a_panicking_job_does_not_stop_the_pool() {
	mut p := new(workers: 1)!
	p.submit(fn () ! {
		panic('a job that panics')
	})!
	done := chan int{cap: 1}
	p.submit(fn [done] () ! {
		done <- 1
	})!
	assert wait_for(done), 'the worker did not survive a panic'
	p.close()
}

fn test_a_failing_job_does_not_stop_the_pool() {
	mut p := new(workers: 1)!
	p.submit(fn () ! {
		return error('a job that fails')
	})!
	done := chan int{cap: 1}
	p.submit(fn [done] () ! {
		done <- 1
	})!
	assert wait_for(done), 'the worker did not survive an error'
	p.close()
}

fn test_a_full_queue_is_an_error_and_not_a_wait() {
	mut p := new(workers: 1, queue: 1)!
	release := chan int{}
	started := chan int{cap: 1}
	p.submit(fn [release, started] () ! {
		started <- 1
		<-release
	})!
	assert wait_for(started), 'the blocking job never started'
	// One job is running, the buffer holds the next one, and the one after that has
	// nowhere to wait.
	p.submit(fn () ! {})!
	mut full := false
	p.submit(fn () ! {}) or {
		full = true
		assert err.msg().contains('queue is full'), err.msg()
	}
	assert full, 'a submit into a full queue must be an error'
	release <- 1
	p.close()
}

fn test_close_drains_the_queue() {
	mut p := new(workers: 2, queue: 16)!
	done := chan int{cap: 8}
	for _ in 0 .. 8 {
		p.submit(fn [done] () ! {
			done <- 1
		})!
	}
	p.close()
	assert done.len == 8, 'expected 8 jobs, got ${done.len}'
}

fn test_a_submit_after_close_is_an_error() {
	mut p := new(workers: 1)!
	p.close()
	p.submit(fn () ! {}) or {
		assert err.msg().contains('closed'), err.msg()
		return
	}
	assert false, 'a submit after close must be an error'
}

fn test_close_twice_is_safe() {
	mut p := new(workers: 1)!
	p.close()
	p.close()
}

fn test_close_until_reports_a_stuck_job() {
	mut p := new(workers: 1, queue: 1)!
	release := chan int{}
	started := chan int{cap: 1}
	p.submit(fn [release, started] () ! {
		started <- 1
		<-release
	})!
	assert wait_for(started), 'the blocking job never started'
	assert !p.close_until(u64(time.sys_mono_now()) + u64(20 * time.millisecond)), 'a stuck job must be reported'
	release <- 1
	p.close()
}

fn test_close_until_waits_for_a_job_that_finishes() {
	mut p := new(workers: 1)!
	done := chan int{cap: 1}
	p.submit(fn [done] () ! {
		time.sleep(5 * time.millisecond)
		done <- 1
	})!
	assert p.close_until(u64(time.sys_mono_now()) + u64(2 * time.second))
	assert wait_for(done), 'the job never finished'
}
