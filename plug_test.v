module vix

// Counter is shared by a closure through a pointer, so a test can observe how
// often a plug factory or a handler actually ran. A factory takes it as `mut`
// so the closure can capture the pointer mutably.
struct Counter {
mut:
	n int
}

// Log records the order in which the layers of a chain ran.
struct Log {
mut:
	entries []string
}

fn (mut l Log) add(entry string) {
	l.entries << entry
}

fn ok_handler(mut _ Ctx) !Response {
	return text('ok')
}

fn counting_handler(mut counter &Counter) Handler {
	return fn [mut counter] (mut _ Ctx) !Response {
		counter.n++
		return text('ok')
	}
}

fn failing_handler(mut _ Ctx) !Response {
	return fail(status: 500, code: 'boom', message: 'handler failed')
}

// counting_plug counts how many times its factory ran, not how many requests
// went through the layer: a chain composed once increments it once.
fn counting_plug(mut counter &Counter) Plug {
	return fn [mut counter] (next Handler) Handler {
		counter.n++
		return next
	}
}

// tracing_plug records entry and exit around the inner handler.
fn tracing_plug(mut log &Log, name string) Plug {
	return fn [mut log, name] (next Handler) Handler {
		return fn [mut log, name, next] (mut c Ctx) !Response {
			log.add('${name}-in')
			resp := next(mut c) or {
				log.add('${name}-err')
				return err
			}
			log.add('${name}-out')
			return resp
		}
	}
}

// rejecting_plug stops the chain without calling next.
fn rejecting_plug(mut log &Log) Plug {
	return fn [mut log] (_ Handler) Handler {
		return fn [mut log] (mut _ Ctx) !Response {
			log.add('rejected')
			return Response{
				status: 401
			}
		}
	}
}

// rewriting_plug observes the inner error and replaces it.
fn rewriting_plug(mut log &Log) Plug {
	return fn [mut log] (next Handler) Handler {
		return fn [mut log, next] (mut c Ctx) !Response {
			resp := next(mut c) or {
				log.add('rewritten ${err.msg()}')
				return fail(status: 503, code: 'unavailable', message: 'try later')
			}
			return resp
		}
	}
}

// note_hook returns a `before` hook that records its run.
fn note_hook(mut log &Log) fn (mut c Ctx) ! {
	return fn [mut log] (mut _ Ctx) ! {
		log.add('hook')
	}
}

fn test_compose_builds_each_layer_once() {
	mut factories := &Counter{}
	chain := [counting_plug(mut factories), counting_plug(mut factories), counting_plug(mut factories)]
	h := compose(chain, ok_handler)
	assert factories.n == 3, 'compose must call every factory once, got ${factories.n}'
	for _ in 0 .. 1_000 {
		h(mut Ctx{})!
	}
	assert factories.n == 3, 'requests must not rebuild the chain, got ${factories.n}'
}

fn test_compose_empty_chain() {
	mut calls := &Counter{}
	h := compose([]Plug{}, counting_handler(mut calls))
	h(mut Ctx{})!
	assert calls.n == 1
}

fn test_compose_order() {
	mut log := &Log{}
	chain := [tracing_plug(mut log, 'outer'), tracing_plug(mut log, 'inner')]
	h := compose(chain, ok_handler)
	h(mut Ctx{})!
	assert log.entries == ['outer-in', 'inner-in', 'inner-out', 'outer-out'], log.entries.str()
}

fn test_plug_short_circuits() {
	mut log := &Log{}
	mut calls := &Counter{}
	chain := [rejecting_plug(mut log), tracing_plug(mut log, 'after')]
	h := compose(chain, counting_handler(mut calls))
	resp := h(mut Ctx{}) or {
		assert false, 'the rejecting plug returns a response, not an error'
		return
	}
	assert resp.status == 401
	assert calls.n == 0, 'the handler must not run after a short circuit'
	assert log.entries == ['rejected'], log.entries.str()
}

fn test_plug_sees_handler_error() {
	mut log := &Log{}
	h := compose([rewriting_plug(mut log)], failing_handler)
	h(mut Ctx{}) or {
		assert err is HttpError, 'the rewritten failure must stay an HttpError'
		assert (err as HttpError).status == 503
		assert log.entries == ['rewritten handler failed'], log.entries.str()
		return
	}
	assert false, 'the handler error must not become a response'
}

fn test_before_runs_once_and_passes_the_error_through() {
	mut log := &Log{}
	h := compose([before(note_hook(mut log))], failing_handler)
	h(mut Ctx{}) or {
		assert err.msg() == 'handler failed', err.msg()
		assert log.entries == ['hook'], log.entries.str()
		return
	}
	assert false, 'the handler error must propagate through before'
}

fn test_before_stops_the_chain_on_error() {
	mut calls := &Counter{}
	hook := fn (mut _ Ctx) ! {
		return error('hook failed')
	}
	h := compose([before(hook)], counting_handler(mut calls))
	h(mut Ctx{}) or {
		assert err.msg() == 'hook failed', err.msg()
		assert calls.n == 0, 'a failing before hook must not reach the handler'
		return
	}
	assert false, 'a failing before hook must fail the request'
}

fn test_before_is_one_layer_inside_a_plug() {
	mut log := &Log{}
	chain := [tracing_plug(mut log, 'outer'), before(note_hook(mut log))]
	h := compose(chain, ok_handler)
	h(mut Ctx{})!
	assert log.entries == ['outer-in', 'hook', 'outer-out'], log.entries.str()
}
