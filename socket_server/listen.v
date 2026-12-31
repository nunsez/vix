module socket_server

#flag linux -D_GNU_SOURCE
#include "listen.h"

fn C.vix_socket_server_listen(host &char, port int, backlog int, reuse_port int, addr &char, addr_cap int, err &char, err_cap int) int
fn C.vix_socket_server_accept(listen_fd int, ip &char, ip_cap int, ip_len &int) int
fn C.vix_socket_server_set_blocking(fd int) int
fn C.vix_socket_server_listen_unix(path &char, backlog int, unlink_existing int, err &char, err_cap int) int
fn C.vix_socket_server_unlink(path &char) int
fn C.vix_socket_server_poll(fds &int, count int, timeout_ms int, ready &int, ready_cap int) int
fn C.close(fd int) int

// listen_socket binds one TCP listening socket. The socket is non-blocking and
// close-on-exec, and `reuse_port` adds SO_REUSEPORT so every Linux worker can
// bind the same address before the loops start. The second result is the bound
// address the kernel chose, which is what `Server.bound_addr` reports.
fn listen_socket(addr Tcp, reuse_port bool) !(int, string) {
	mut bound_buf := [128]u8{}
	mut err_buf := [256]u8{}
	fd := C.vix_socket_server_listen(&char(addr.host.str), addr.port, listen_backlog, int(reuse_port),
		&char(&bound_buf[0]), 128, &char(&err_buf[0]), 256)
	if fd < 0 {
		message := unsafe { cstring_to_vstring(&char(&err_buf[0])) }
		return error('${err_prefix}${message}')
	}
	bound := unsafe { cstring_to_vstring(&char(&bound_buf[0])) }
	return fd, bound
}

// listen_unix binds one Unix domain stream listener. A stale socket path is
// removed only when `unlink_existing` is set; any other existing path is left
// alone and reported.
fn listen_unix(path string, unlink_existing bool) !int {
	mut err_buf := [256]u8{}
	fd := C.vix_socket_server_listen_unix(&char(path.str), listen_backlog, int(unlink_existing),
		&char(&err_buf[0]), 256)
	if fd < 0 {
		message := unsafe { cstring_to_vstring(&char(&err_buf[0])) }
		return error('${err_prefix}${message}')
	}
	return fd
}

// unlink_socket removes a Unix socket path the server created.
fn unlink_socket(path string) {
	if path != '' {
		C.vix_socket_server_unlink(&char(path.str))
	}
}

// poll_listeners waits up to `timeout_ms` for readiness on `fds` and fills
// `ready` with the ready indexes. It returns the ready count, zero on timeout or
// a negative value on error.
fn poll_listeners(fds []int, timeout_ms int, ready []int) int {
	if fds.len == 0 || ready.len == 0 {
		return 0
	}
	return C.vix_socket_server_poll(fds.data, fds.len, timeout_ms, ready.data, ready.len)
}

// accept_fd accepts one connection from a listener and formats its peer IP.
fn accept_fd(listen_fd int, ip &u8, ip_cap int, ip_len &int) int {
	return C.vix_socket_server_accept(listen_fd, &char(ip), ip_cap, ip_len)
}

// close_fd closes a raw descriptor.
pub fn close_fd(fd int) {
	C.close(fd)
}

// write_all_fd writes every byte of `data` to a blocking descriptor.
pub fn write_all_fd(fd int, data []u8) bool {
	return write_all(fd, data)
}
