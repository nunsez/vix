module hub

#include <errno.h>
#include <sys/epoll.h>
#include <unistd.h>
#include "wait_linux.h"

fn C.epoll_create(size i32) i32
fn C.epoll_ctl(epfd i32, op i32, fd i32, event &C.epoll_event) i32
fn C.vix_epoll_wait_ns(epfd i32, events &C.epoll_event, maxevents i32, timeout_ns i64, pwait2_ok &int) i32
fn C.close(fd i32) i32

@[typedef]
union C.epoll_data {
mut:
	ptr voidptr
	fd  int
	u32 u32
	u64 u64
}

@[packed]
struct C.epoll_event {
	events u32
	data   C.epoll_data
}

// Backend is the epoll descriptor and the event buffer the loop reads into.
struct Backend {
mut:
	fd        int = -1
	events    [hub_max_events]C.epoll_event
	pwait2_ok int = 1
}

// new_backend creates the epoll instance.
fn new_backend() !Backend {
	fd := C.epoll_create(1)
	if fd == -1 {
		return error('hub: epoll_create failed')
	}
	return Backend{
		fd: fd
	}
}

// add registers a descriptor and the directions the loop is interested in.
fn (mut b Backend) add(fd int, read bool, write bool) ! {
	mut ev := C.epoll_event{}
	mut events := u32(0)
	if read {
		events |= u32(C.EPOLLIN)
	}
	if write {
		events |= u32(C.EPOLLOUT)
	}
	ev.events = events
	ev.data.fd = fd
	if C.epoll_ctl(b.fd, C.EPOLL_CTL_ADD, fd, &ev) != 0 {
		return error('hub: epoll_ctl(ADD) failed: ${C.errno}')
	}
}

// del removes a descriptor from the loop.
fn (mut b Backend) del(fd int) ! {
	mut ev := C.epoll_event{}
	if C.epoll_ctl(b.fd, C.EPOLL_CTL_DEL, fd, &ev) != 0 {
		code := C.errno
		// A closed descriptor is already gone from the epoll set.
		if code == C.ENOENT || code == C.EBADF {
			return
		}
		return error('hub: epoll_ctl(DEL) failed: ${code}')
	}
}

// set changes the directions a registered descriptor is watched for. A descriptor
// that is not registered is added instead, so a caller can re-arm without
// tracking which registration state the loop is in.
fn (mut b Backend) set(fd int, read bool, write bool) ! {
	mut events := u32(0)
	if read {
		events |= u32(C.EPOLLIN)
	}
	if write {
		events |= u32(C.EPOLLOUT)
	}
	mut ev := C.epoll_event{}
	ev.events = events
	ev.data.fd = fd
	if C.epoll_ctl(b.fd, C.EPOLL_CTL_MOD, fd, &ev) != 0 {
		if C.errno == C.ENOENT {
			return b.add(fd, read, write)
		}
		return error('hub: epoll_ctl(MOD) failed: ${C.errno}')
	}
}

// wait fills `events` with the ready descriptors and returns how many it added.
// The slice keeps its capacity between turns, so a steady loop allocates
// nothing. A negative timeout blocks until one is ready; zero returns at once.
// timeout_ns is in nanoseconds; the Linux backend uses epoll_pwait2 when the
// kernel supports it and falls back to epoll_wait's whole-millisecond timeout.
fn (mut b Backend) wait(mut events []Event, timeout_ns i64) !int {
	events.clear()
	n := C.vix_epoll_wait_ns(b.fd, &b.events[0], hub_max_events, timeout_ns, &b.pwait2_ok)
	if n == -1 {
		if C.errno == C.EINTR {
			return 0
		}
		return error('hub: epoll_wait failed: ${C.errno}')
	}
	for i in 0 .. n {
		ev := b.events[i]
		events << Event{
			fd:       unsafe { ev.data.fd }
			readable: ev.events & u32(C.EPOLLIN) != 0
			writable: ev.events & u32(C.EPOLLOUT) != 0
		}
	}
	return n
}

// close releases the epoll descriptor.
fn (mut b Backend) close() {
	if b.fd >= 0 {
		C.close(b.fd)
		b.fd = -1
	}
}
