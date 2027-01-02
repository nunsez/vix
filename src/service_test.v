module vix

import sync
import sync.stdatomic
import time
import vix.pool

@[heap]
struct ServiceState {}

struct ServiceLog {
mut:
	mu     sync.Mutex
	events []string
}

fn (mut l ServiceLog) add(event string) {
	l.mu.lock()
	l.events << event
	l.mu.unlock()
}

fn (l &ServiceLog) list() []string {
	return l.events.clone()
}

struct TestService {
	name string
	log  &ServiceLog
mut:
	start_err    string
	stop_err     string
	stop_timeout time.Duration
	started      bool
	stopped      bool
}

fn (s &TestService) name() string {
	return s.name
}

fn (mut s TestService) start() ! {
	if s.start_err != '' {
		return error(s.start_err)
	}
	s.started = true
	s.log.add('start ${s.name}')
}

fn (mut s TestService) stop(timeout time.Duration) ! {
	s.stopped = true
	s.stop_timeout = timeout
	s.log.add('stop ${s.name}')
	if s.stop_err != '' {
		return error(s.stop_err)
	}
}

struct ServiceServer {
mut:
	started chan bool
	closed  chan bool
	stopped u64 // atomic
}

fn (mut s ServiceServer) run(_ &App, _ Options) ! {
	s.started <- true
	_ := <-s.closed
}

fn (mut s ServiceServer) shutdown(_ time.Duration) ! {
	stdatomic.store_u64(&s.stopped, 1)
	s.closed <- true
}

fn service_run_async(app &App, server Server, done chan bool) {
	app.run(server) or { eprintln('run failed: ${err.msg()}') }
	done <- true
}

fn service_stop_async(app &App, done chan bool) {
	app.stop() or { eprintln('stop failed: ${err.msg()}') }
	done <- true
}

fn test_services_start_in_order_and_stop_in_reverse() ! {
	log := &ServiceLog{}
	mut first := TestService{
		name: 'first'
		log:  log
	}
	mut second := TestService{
		name: 'second'
		log:  log
	}
	mut app := new(&ServiceState{})
	app.configure(shutdown_timeout: 500 * time.millisecond)
	app.services(&first, &second)
	server := &ServiceServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-server.started
	assert first.started, 'the first service must start before the adapter accepts'
	assert second.started, 'the second service must start before the adapter accepts'
	assert log.list() == ['start first', 'start second'], log.list().str()
	app.stop()!
	_ := <-finished
	assert log.list() == ['start first', 'start second', 'stop second', 'stop first'], log.list().str()
	assert first.stop_timeout > 0, 'the service must receive a positive remaining timeout'
	assert first.stop_timeout <= 500 * time.millisecond, 'the service received ${first.stop_timeout}, above the configured limit'
	assert second.stop_timeout > 0, 'the service must receive a positive remaining timeout'
}

fn test_a_failing_service_start_stops_the_services_already_started() ! {
	log := &ServiceLog{}
	mut first := TestService{
		name: 'first'
		log:  log
	}
	mut failing := TestService{
		name:      'failing'
		log:       log
		start_err: 'start failed'
	}
	mut third := TestService{
		name: 'third'
		log:  log
	}
	mut app := new(&ServiceState{})
	app.services(&first, &failing, &third)
	server := &ServiceServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut failure := ''
	app.run(server) or { failure = err.msg() }
	assert failure.contains("service 'failing' start: start failed"), failure
	assert first.started && first.stopped, 'the started service must be stopped on a later start failure'
	assert !failing.stopped, 'the service whose start failed must not have stop called'
	assert !third.started && !third.stopped, 'a service after the failure must not be started'
	assert log.list() == ['start first', 'stop first'], log.list().str()
	mut server_started := false
	server.started.try_pop(mut server_started)
	assert !server_started, 'the adapter must not start when a service failed to start'
}

fn test_a_failing_service_stop_does_not_skip_the_remaining_services() ! {
	log := &ServiceLog{}
	mut first := TestService{
		name:     'first'
		log:      log
		stop_err: 'first stop failed'
	}
	mut second := TestService{
		name: 'second'
		log:  log
	}
	mut app := new(&ServiceState{})
	app.services(&first, &second)
	server := &ServiceServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-server.started
	mut failure := ''
	app.stop() or { failure = err.msg() }
	_ := <-finished
	assert failure.contains("service 'first' stop: first stop failed"), failure
	assert first.stopped && second.stopped, 'every started service must be stopped'
	assert log.list() == ['start first', 'start second', 'stop second', 'stop first'], log.list().str()
	mut repeated := ''
	app.stop() or { repeated = err.msg() }
	assert repeated == failure, 'repeated stop: expected "${failure}", got "${repeated}"'
}

fn test_stop_before_run_does_not_stop_an_unstarted_service() ! {
	log := &ServiceLog{}
	mut service := TestService{
		name: 'idle'
		log:  log
	}
	mut app := new(&ServiceState{})
	app.services(&service)
	app.stop()!
	assert !service.started && !service.stopped, 'a service whose start never ran must not be stopped'
	assert log.list().len == 0, log.list().str()
}

struct OrderService {
	server &ServiceServer
mut:
	pool         &pool.Pool
	server_gone  bool
	pool_accepts bool
}

fn (s &OrderService) name() string {
	return 'order'
}

fn (mut s OrderService) start() ! {}

fn (mut s OrderService) stop(_ time.Duration) ! {
	s.server_gone = stdatomic.load_u64(&s.server.stopped) != 0
	mut workers := s.pool
	workers.submit(fn () ! {}) or {
		s.pool_accepts = false
		return
	}
	s.pool_accepts = true
}

fn test_services_stop_after_the_adapter_and_before_the_pool_closes() ! {
	mut app := new(&ServiceState{})
	workers := app.pool(workers: 1)!
	server := &ServiceServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	mut service := OrderService{
		server: server
		pool:   workers
	}
	app.services(&service)
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-server.started
	app.stop()!
	_ := <-finished
	assert service.server_gone, 'the service must stop after the adapter has shut down'
	assert service.pool_accepts, 'the service must stop before the worker pool closes'
}

struct BlockingStartService {
	log &ServiceLog
mut:
	started chan bool
	release chan bool
}

fn (s &BlockingStartService) name() string {
	return 'blocking'
}

fn (mut s BlockingStartService) start() ! {
	s.started <- true
	_ := <-s.release
	s.log.add('started')
}

fn (mut s BlockingStartService) stop(_ time.Duration) ! {
	s.log.add('stopped')
}

fn test_stop_during_start_waits_and_stops_the_service() ! {
	log := &ServiceLog{}
	mut service := BlockingStartService{
		log:     log
		started: chan bool{}
		release: chan bool{}
	}
	mut app := new(&ServiceState{})
	app.configure(shutdown_timeout: 500 * time.millisecond)
	app.services(&service)
	server := &ServiceServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-service.started
	stopped := chan bool{}
	spawn service_stop_async(app, stopped)
	mut stop_early := false
	select {
		_ := <-stopped {
			stop_early = true
		}
		20 * time.millisecond {
		}
	}
	assert !stop_early, 'stop must wait for the service start to return'
	service.release <- true
	_ := <-stopped
	_ := <-finished
	assert log.list() == ['started', 'stopped'], log.list().str()
}

struct PanicStartService {
	name string
	log  &ServiceLog
}

fn (s &PanicStartService) name() string {
	return s.name
}

fn (mut s PanicStartService) start() ! {
	s.log.add('start ${s.name}')
	panic('boom start')
}

fn (mut s PanicStartService) stop(_ time.Duration) ! {
	s.log.add('stop ${s.name}')
}

struct PanicStopService {
	name string
	log  &ServiceLog
mut:
	stopped bool
}

fn (s &PanicStopService) name() string {
	return s.name
}

fn (mut s PanicStopService) start() ! {
	s.log.add('start ${s.name}')
}

fn (mut s PanicStopService) stop(_ time.Duration) ! {
	s.stopped = true
	s.log.add('stop ${s.name}')
	panic('boom stop')
}

fn test_a_panicking_service_start_is_reported_and_stops_started_services() ! {
	log := &ServiceLog{}
	mut first := TestService{
		name: 'first'
		log:  log
	}
	mut panicking := PanicStartService{
		name: 'panic'
		log:  log
	}
	mut third := TestService{
		name: 'third'
		log:  log
	}
	mut app := new(&ServiceState{})
	app.services(&first, &panicking, &third)
	server := &ServiceServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut failure := ''
	app.run(server) or { failure = err.msg() }
	assert failure.contains("service 'panic' start: panicked: boom start"), failure
	assert first.stopped, 'the service before the panic must be stopped'
	assert !third.started && !third.stopped, 'a service after the panic must not be started'
	assert log.list() == ['start first', 'start panic', 'stop first'], log.list().str()
}

fn test_stop_collects_every_failure_and_panic_in_reverse_order() ! {
	log := &ServiceLog{}
	mut first := TestService{
		name:     'first'
		log:      log
		stop_err: 'first failed'
	}
	mut second := PanicStopService{
		name: 'second'
		log:  log
	}
	mut third := TestService{
		name:     'third'
		log:      log
		stop_err: 'third failed'
	}
	mut app := new(&ServiceState{})
	app.services(&first, &second, &third)
	server := &ServiceServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-server.started
	mut failure := ''
	app.stop() or { failure = err.msg() }
	_ := <-finished
	assert failure.contains("service 'third' stop: third failed"), failure
	assert failure.contains("service 'second' stop: panicked: boom stop"), failure
	assert failure.contains("service 'first' stop: first failed"), failure
	assert first.stopped && second.stopped && third.stopped, 'every service must be stopped'
	assert log.list() == ['start first', 'start second', 'start third', 'stop third', 'stop second',
		'stop first'], log.list().str()
}

struct HangStopService {
	release chan bool
}

fn (s &HangStopService) name() string {
	return 'hung'
}

fn (mut s HangStopService) start() ! {}

fn (mut s HangStopService) stop(_ time.Duration) ! {
	_ := <-s.release
}

fn test_a_service_that_ignores_its_stop_timeout_does_not_hang_the_shutdown() ! {
	mut service := HangStopService{
		release: chan bool{cap: 1}
	}
	mut app := new(&ServiceState{})
	app.configure(shutdown_timeout: 20 * time.millisecond)
	app.services(&service)
	server := &ServiceServer{
		started: chan bool{}
		closed:  chan bool{}
	}
	finished := chan bool{}
	spawn service_run_async(app, server, finished)
	_ := <-server.started
	begin := time.sys_mono_now()
	mut failure := ''
	app.stop() or { failure = err.msg() }
	elapsed := time.sys_mono_now() - begin
	assert failure.contains("service 'hung' stop: timed out"), failure
	assert elapsed < u64(500 * time.millisecond), 'stop waited ${elapsed} ns for a hung service'
	service.release <- true
	_ := <-finished
}

fn test_service_names_must_be_unique_and_non_empty() ! {
	log := &ServiceLog{}
	mut empty := TestService{
		name: '   '
		log:  log
	}
	mut app1 := new(&ServiceState{})
	app1.services(&empty)
	server1 := &ServiceServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut empty_err := ''
	app1.run(server1) or { empty_err = err.msg() }
	assert empty_err.contains('service #1 has an empty name'), empty_err
	mut started := false
	server1.started.try_pop(mut started)
	assert !started, 'the adapter must not start when a service name is invalid'

	mut first := TestService{
		name: 'jobs'
		log:  log
	}
	mut second := TestService{
		name: 'jobs'
		log:  log
	}
	mut app2 := new(&ServiceState{})
	app2.services(&first, &second)
	server2 := &ServiceServer{
		started: chan bool{cap: 1}
		closed:  chan bool{cap: 1}
	}
	mut duplicate_err := ''
	app2.run(server2) or { duplicate_err = err.msg() }
	assert duplicate_err.contains("service #2 duplicates the name 'jobs' of service #1"), duplicate_err
	assert !first.started && !second.started, 'no service may start when a name is duplicated'
}
