module vix

// TaskExecutor runs one request task. The transport owns the task and its
// lifetime; a core M:N scheduler or a test replaces the executor without
// changing Ctx, the protocols or the connection loops.
pub interface TaskExecutor {
mut:
	spawn(task fn ())
}

// ThreadExecutor runs each task on its own OS thread. It is the default until
// the core scheduler provides M:N tasks; callers use it through TaskExecutor.
pub struct ThreadExecutor {}

fn run_thread_task(task fn ()) {
	task()
}

// spawn starts task on its own OS thread.
pub fn (t ThreadExecutor) spawn(task fn ()) {
	spawn run_thread_task(task)
}
