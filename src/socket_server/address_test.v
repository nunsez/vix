module socket_server

import net.unix
import os
import time
import vix

@[heap]
struct AddrState {}

fn unix_test_path(name string) string {
	return '/tmp/vix_ss_${os.getpid()}_${name}.sock'
}

fn addr_app() &vix.App {
	return vix.new(&AddrState{})
}

fn addr_app_opts() vix.Options {
	return vix.Options{
		workers:          1
		shutdown_timeout: time.second
		limits:           vix.Limits{}.resolved()
	}
}

fn test_unix_listener_binds_reports_and_unlinks_on_shutdown() ! {
	path := unix_test_path('bind')
	os.rm(path) or {}
	mut s := new_server(Options{
		listen: [unix(path)]
	}.resolved(), TestFactory{})
	s.prepare(addr_app(), addr_app_opts())!
	assert s.bound_addr() == path, 'expected ${path}, got ${s.bound_addr()}'
	mut c := unix.connect_stream(path)!
	c.close() or {}
	s.shutdown(time.second)!
	assert !os.exists(path), 'shutdown did not remove the Unix socket path'
}

fn test_unix_listener_rejects_a_stale_path_until_unlink_existing() ! {
	path := unix_test_path('stale')
	os.rm(path) or {}
	mut stale := unix.listen_stream(path)!
	defer {
		stale.close() or {}
	}
	mut rejected := new_server(Options{
		listen: [unix(path)]
	}.resolved(), TestFactory{})
	if _ := rejected.prepare(addr_app(), addr_app_opts()) {
		return error('a stale Unix socket path was accepted without unlink_existing')
	} else {
		assert err.msg().contains('already exists'), err.msg()
	}
	mut s := new_server(Options{
		listen:          [unix(path)]
		unlink_existing: true
	}.resolved(), TestFactory{})
	s.prepare(addr_app(), addr_app_opts())!
	assert s.bound_addr() == path
	s.shutdown(time.second)!
	assert !os.exists(path), 'shutdown did not remove the replaced Unix socket path'
}

fn test_unix_listener_does_not_remove_a_non_socket_path() ! {
	path := unix_test_path('regular')
	os.rm(path) or {}
	mut file := os.create(path)!
	file.close()
	defer {
		os.rm(path) or {}
	}
	mut s := new_server(Options{
		listen:          [unix(path)]
		unlink_existing: true
	}.resolved(), TestFactory{})
	if _ := s.prepare(addr_app(), addr_app_opts()) {
		return error('a regular file was accepted as a Unix socket path')
	} else {
		assert err.msg().contains('not a socket'), err.msg()
	}
	assert os.exists(path), 'the regular file at the socket path was removed'
}

fn test_unix_listener_reports_a_missing_parent_directory() ! {
	path := '/tmp/vix_ss_missing_${os.getpid()}/sock'
	os.rmdir_all('/tmp/vix_ss_missing_${os.getpid()}') or {}
	mut s := new_server(Options{
		listen: [unix(path)]
	}.resolved(), TestFactory{})
	if _ := s.prepare(addr_app(), addr_app_opts()) {
		return error('a Unix socket path in a missing directory was accepted')
	} else {
		assert err.msg().contains('cannot bind'), err.msg()
	}
}
