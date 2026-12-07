module vix

// Counter is shared by a closure through a pointer, so a test can observe how
// often a plug factory or a handler actually ran. The pointer is captured by
// value: a `mut` capture would hold the address of the variable, which dies with
// the function that created the plug.
struct Counter {
mut:
	n int
}

fn (mut c Counter) inc() {
	c.n++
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

fn counting_handler(counter &Counter) Handler {
	return fn [counter] (mut _ Ctx) !Response {
		counter.inc()
		return text('ok')
	}
}

fn failing_handler(mut _ Ctx) !Response {
	return fail(status: 500, code: 'boom', message: 'handler failed')
}

// counting_plug counts how many times its factory ran, not how many requests
// went through the layer: a chain composed once increments it once.
fn counting_plug(counter &Counter) Plug {
	return fn [counter] (next Handler) Handler {
		counter.inc()
		return next
	}
}

// tracing_plug records entry and exit around the inner handler.
fn tracing_plug(log &Log, name string) Plug {
	return fn [log, name] (next Handler) Handler {
		return fn [log, name, next] (mut c Ctx) !Response {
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
fn rejecting_plug(log &Log) Plug {
	return fn [log] (_ Handler) Handler {
		return fn [log] (mut _ Ctx) !Response {
			log.add('rejected')
			return Response{
				status: 401
			}
		}
	}
}

// rewriting_plug observes the inner error and replaces it.
fn rewriting_plug(log &Log) Plug {
	return fn [log] (next Handler) Handler {
		return fn [log, next] (mut c Ctx) !Response {
			resp := next(mut c) or {
				log.add('rewritten ${err.msg()}')
				return fail(status: 503, code: 'unavailable', message: 'try later')
			}
			return resp
		}
	}
}

// note_hook returns a `before` hook that records its run.
fn note_hook(log &Log) fn (mut c Ctx) ! {
	return fn [log] (mut _ Ctx) ! {
		log.add('hook')
	}
}

// auth_hook returns a `before` hook that rejects the request, the way a plug
// reading a token does.
fn auth_hook(log &Log) fn (mut c Ctx) ! {
	return fn [log] (mut _ Ctx) ! {
		log.add('auth')
		return fail(status: 401, code: 'unauthorized', message: 'no token')
	}
}

// observing_plug records the status of an inner error and passes the error
// through unchanged: an around plug is the only layer that sees a handler
// failure.
fn observing_plug(log &Log) Plug {
	return fn [log] (next Handler) Handler {
		return fn [log, next] (mut c Ctx) !Response {
			resp := next(mut c) or {
				if err is HttpError {
					log.add('observed ${err.status}')
				}
				return err
			}
			return resp
		}
	}
}

// stream_status_plug rewrites the status of a stream response. The rewrite has
// to happen before the adapter writes the headers, which is while the plug still
// holds the response value.
fn stream_status_plug(log &Log, code int) Plug {
	return fn [log, code] (next Handler) Handler {
		return fn [log, code, next] (mut c Ctx) !Response {
			resp := next(mut c)!
			if resp.body is Stream {
				log.add('before-start')
				return resp.status(code)
			}
			return resp
		}
	}
}

// stream_handler returns a response whose body the adapter produces after the
// headers are written.
fn stream_handler(mut _ Ctx) !Response {
	return Response{
		body: Stream{}
	}
}

fn test_compose_builds_each_layer_once() {
	mut factories := &Counter{}
	chain := [counting_plug(factories), counting_plug(factories), counting_plug(factories)]
	h := compose(chain, ok_handler)
	assert factories.n == 3, 'compose must call every factory once, got ${factories.n}'
	for _ in 0 .. 1_000 {
		h(mut Ctx{})!
	}
	assert factories.n == 3, 'requests must not rebuild the chain, got ${factories.n}'
}

fn test_compose_empty_chain() {
	mut calls := &Counter{}
	h := compose([]Plug{}, counting_handler(calls))
	h(mut Ctx{})!
	assert calls.n == 1
}

fn test_compose_order() {
	mut log := &Log{}
	chain := [tracing_plug(log, 'outer'), tracing_plug(log, 'inner')]
	h := compose(chain, ok_handler)
	h(mut Ctx{})!
	assert log.entries == ['outer-in', 'inner-in', 'inner-out', 'outer-out'], log.entries.str()
}

fn test_plug_short_circuits() {
	mut log := &Log{}
	mut calls := &Counter{}
	chain := [rejecting_plug(log), tracing_plug(log, 'after')]
	h := compose(chain, counting_handler(calls))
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
	h := compose([rewriting_plug(log)], failing_handler)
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
	h := compose([before(note_hook(log))], failing_handler)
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
	h := compose([before(hook)], counting_handler(calls))
	h(mut Ctx{}) or {
		assert err.msg() == 'hook failed', err.msg()
		assert calls.n == 0, 'a failing before hook must not reach the handler'
		return
	}
	assert false, 'a failing before hook must fail the request'
}

fn test_before_is_one_layer_inside_a_plug() {
	mut log := &Log{}
	chain := [tracing_plug(log, 'outer'), before(note_hook(log))]
	h := compose(chain, ok_handler)
	h(mut Ctx{})!
	assert log.entries == ['outer-in', 'hook', 'outer-out'], log.entries.str()
}

// build_chain composes a chain around a log that the caller owns, so the plug
// outlives this function. It is the shape a routes file has: the plug is created
// at startup and the request arrives much later.
fn build_chain(log &Log) Handler {
	return compose([tracing_plug(log, 'late')], ok_handler)
}

fn test_a_plug_outlives_the_function_that_created_it() {
	log := &Log{}
	h := build_chain(log)
	h(mut Ctx{})!
	assert log.entries == ['late-in', 'late-out'], 'the plug read a stale capture, got ${log.entries}'
}

fn test_before_returning_401_stops_the_handler() {
	mut log := &Log{}
	mut calls := &Counter{}
	h := compose([tracing_plug(log, 'outer'), before(auth_hook(log))], counting_handler(calls))
	h(mut Ctx{}) or {
		assert err is HttpError, 'a rejected before hook must stay an HttpError'
		e := err as HttpError
		assert e.status == 401, 'expected 401, got ${e.status}'
		assert calls.n == 0, 'the handler must not run after a before hook rejects'
		assert log.entries == ['outer-in', 'auth', 'outer-err'], log.entries.str()
		return
	}
	assert false, 'a before hook returning 401 must fail the request'
}

fn test_an_around_plug_observes_the_500_from_the_handler() {
	mut log := &Log{}
	h := compose([observing_plug(log)], failing_handler)
	h(mut Ctx{}) or {
		assert err is HttpError, 'the handler failure must stay an HttpError'
		assert (err as HttpError).status == 500, 'expected 500, got ${(err as HttpError).status}'
		assert log.entries == ['observed 500'], log.entries.str()
		return
	}
	assert false, 'the handler error must not become a response'
}

fn test_a_plug_rewrites_the_status_of_a_stream_before_it_starts() {
	mut log := &Log{}
	h := compose([stream_status_plug(log, 206)], stream_handler)
	resp := h(mut Ctx{})!
	assert resp.status == 206, 'expected 206, got ${resp.status}'
	assert resp.body is Stream, 'the rewrite must keep the stream body'
	assert log.entries == ['before-start'], log.entries.str()
}
