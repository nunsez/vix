module vix

// Task is one unit of work a TaskExecutor runs. An implementation carries its
// own state, so submitting a task does not allocate a closure.
pub interface Task {
mut:
	// run executes the task.
	run()
}

// TaskExecutor runs one task. The transport owns the task and its lifetime; a
// core M:N scheduler or a test replaces the executor without changing Ctx, the
// protocols or the connection loops.
pub interface TaskExecutor {
mut:
	spawn(task Task)
}

// ThreadExecutor runs each task on its own OS thread. It is the default until
// the core scheduler provides M:N tasks; callers use it through TaskExecutor.
pub struct ThreadExecutor {}

fn run_thread_task(task Task) {
	mut t := task
	t.run()
}

// spawn starts task on its own OS thread.
pub fn (t ThreadExecutor) spawn(task Task) {
	spawn run_thread_task(task)
}
