module vix

import vix.hub

// The hub is a submodule the core does not import: this glue owns the concrete
// `hub.Pool` and hands the core three calls through `App.hub_run`, `hub_stop` and
// `hub_close`. A V interface cannot carry the mutable `run`/`stop` the loop
// needs, and a direct import would make the core depend on a POSIX reactor, so
// the handle stays opaque and the cast stays in this file. `app_hub_bsd.v` is
// the same file for the BSDs, because a file suffix is the only build tag that
// excludes the import on a platform without a loop backend.

fn hub_run(handle voidptr) ! {
	mut pool := unsafe { &hub.Pool(handle) }
	pool.run()!
}

fn hub_stop(handle voidptr) {
	mut pool := unsafe { &hub.Pool(handle) }
	pool.stop()
}

fn hub_close(handle voidptr) {
	mut pool := unsafe { &hub.Pool(handle) }
	pool.close()
}

// hub creates the application's event-loop pool and returns it, so a handler can
// attach a connection to it. The pool is created once: a second call returns the
// one the first call made and ignores its options, because the first options are
// the ones the pool was built with. The pool starts with `run`, not here, so an
// application that never runs can still create it. A zero worker count starts
// one loop per CPU; pass `workers: 1` for a single loop.
pub fn (mut a App) hub(opts hub.HubOpts) !&hub.Pool {
	if a.hub_loop != nil {
		return unsafe { &hub.Pool(a.hub_loop) }
	}
	pool := hub.new_pool(opts)!
	a.hub_loop = voidptr(pool)
	a.hub_run = hub_run
	a.hub_stop = hub_stop
	a.hub_close = hub_close
	a.hub_keepalive = fn [pool] () {
		unsafe {
			_ := pool
		}
	}
	return pool
}
