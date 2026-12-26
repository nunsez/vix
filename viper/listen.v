module viper

#flag linux -D_GNU_SOURCE
#include "listen.h"

fn C.viper_listen(host &char, port int, backlog int, reuse_port int, addr &char, addr_cap int, err &char, err_cap int) int
fn C.viper_accept(listen_fd int, ip &char, ip_cap int, ip_len &int) int
fn C.viper_set_blocking(fd int) int
fn C.close(fd int) int

// listen_socket binds one listening socket. The socket is non-blocking and
// close-on-exec, and `reuse_port` adds SO_REUSEPORT so every Linux worker can
// bind the same address before the loops start. The second result is the bound
// address the kernel chose, which is what `Server.bound_addr` reports.
fn listen_socket(addr string, reuse_port bool) !(int, string) {
	host, port := split_addr(addr)!
	mut bound_buf := [128]u8{}
	mut err_buf := [256]u8{}
	fd := C.viper_listen(&char(host.str), port, listen_backlog, int(reuse_port), &char(&bound_buf[0]),
		128, &char(&err_buf[0]), 256)
	if fd < 0 {
		message := unsafe { cstring_to_vstring(&char(&err_buf[0])) }
		return error('${err_prefix}${message}')
	}
	bound := unsafe { cstring_to_vstring(&char(&bound_buf[0])) }
	return fd, bound
}

// set_listener_blocking puts a fallback accept-loop listener into blocking mode.
// The Linux listeners stay non-blocking because their loops accept from them.
fn set_listener_blocking(fd int) ! {
	if C.viper_set_blocking(fd) != 0 {
		return error('${err_prefix}could not make the listener blocking')
	}
}

// accept_fd accepts one connection from a listener and formats its peer IP.
fn accept_fd(listen_fd int, ip &u8, ip_cap int, ip_len &int) int {
	return C.viper_accept(listen_fd, &char(ip), ip_cap, ip_len)
}

// close_fd closes a raw descriptor.
fn close_fd(fd int) {
	C.close(fd)
}
