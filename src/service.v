module vix

import time

// Service is a background task owned by the application: a job runner, a poller,
// a cache warmer. Register it with `App.services` before `run`.
//
// `name` identifies the service in shutdown errors and must be non-empty and
// unique among the registered services; `run` rejects a duplicate or empty name
// before starting anything.
//
// `run` starts every registered service in registration order before the adapters
// accept. If a `start` fails or panics, `run` returns that error and the services
// that already started are stopped in reverse order; the service whose `start`
// failed must release what it created before returning the error. A `start` has no
// deadline: it is startup code, not part of the shutdown budget.
//
// On shutdown the transport drains the requests, detached connections are closed
// and awaited, the hub stops, then every started service is stopped in reverse
// registration order with the remaining part of the shared `shutdown_timeout`,
// and the worker pool closes last. `stop` is called only for a service whose
// `start` succeeded. It should return when `timeout` expires; a service that does
// not is reported as timed out and no longer waited for, so it cannot hang the
// shutdown. Every failure is collected with the service's name and the first
// `stop` call returns all of them together.
pub interface Service {
	name() string
mut:
	start() !
	stop(timeout time.Duration) !
}

// service_call carries the outcome of a service method called under a recover
// frame, so a panic in application code becomes an error instead of unwinding the
// shutdown.
struct ServiceCall {
mut:
	failed bool
	msg    string
}

fn guarded_service_start(mut s Service, mut call ServiceCall) ! {
	defer {
		if msg := recover() {
			call.failed = true
			call.msg = 'panicked: ${msg}'
		}
	}
	s.start()!
}

fn guarded_service_stop(mut s Service, mut call ServiceCall, timeout time.Duration) ! {
	defer {
		if msg := recover() {
			call.failed = true
			call.msg = 'panicked: ${msg}'
		}
	}
	s.stop(timeout)!
}

// call_service_start starts one service and turns an error or a panic into an
// error the caller can report with the service's registration number.
fn call_service_start(mut s Service) ! {
	mut call := ServiceCall{}
	guarded_service_start(mut s, mut call) or {
		if call.failed {
			return error(call.msg)
		}
		return err
	}
	if call.failed {
		return error(call.msg)
	}
}

// ServiceStopResult is the outcome of one `stop` call sent back to
// `stop_services` through a channel, so the goroutine that runs the call never
// touches shared state.
struct ServiceStopResult {
mut:
	failed bool
	msg    string
}

fn run_service_stop(service Service, timeout time.Duration, done chan ServiceStopResult) {
	mut s := service
	mut call := ServiceCall{}
	guarded_service_stop(mut s, mut call, timeout) or {
		call.failed = true
		if call.msg == '' {
			call.msg = err.msg()
		}
	}
	done <- ServiceStopResult{
		failed: call.failed
		msg:    call.msg
	}
}

// await_service_stop waits for one stop goroutine until the shared deadline, with
// one short grace poll so a service that returns at the deadline is still seen as
// finished rather than timed out.
fn await_service_stop(done chan ServiceStopResult, deadline u64) (bool, ServiceStopResult) {
	for {
		mut result := ServiceStopResult{}
		if done.try_pop(mut result) == .success {
			return true, result
		}
		if time.sys_mono_now() >= deadline {
			time.sleep(drain_poll_interval)
			mut late := ServiceStopResult{}
			if done.try_pop(mut late) == .success {
				return true, late
			}
			return false, ServiceStopResult{}
		}
		time.sleep(drain_poll_interval)
	}
}
