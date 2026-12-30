module hub

#include <errno.h>
#include <sys/event.h>
#include <unistd.h>

fn C.kqueue() i32
fn C.kevent(kq i32, changelist voidptr, nchanges i32, eventlist voidptr, nevents i32, timeout &C.timespec) i32
fn C.close(fd i32) i32

// C.kevent is the kernel's `struct kevent`. The V declaration mirrors the C one
// field for field so the kernel can fill an array of them in place.
struct C.kevent {
pub mut:
	ident  uint
	filter i16
	flags  u16
	fflags u32
	data   int
	udata  voidptr = unsafe { nil }
}

// Backend is the kqueue descriptor and the event buffer the loop reads into.
struct Backend {
mut:
	fd     int = -1
	events [hub_max_events]C.kevent
}

// new_backend creates the kqueue instance.
fn new_backend() !Backend {
	fd := C.kqueue()
	if fd == -1 {
		return error('hub: kqueue failed: ${C.errno}')
	}
	return Backend{
		fd: fd
	}
}

// add registers a descriptor and the directions the loop is interested in.
fn (mut b Backend) add(fd int, read bool, write bool) ! {
	if read {
		b.change(fd, C.EVFILT_READ, C.EV_ADD | C.EV_ENABLE)!
	}
	if write {
		b.change(fd, C.EVFILT_WRITE, C.EV_ADD | C.EV_ENABLE)!
	}
}

// del removes a descriptor from the loop. A filter the descriptor was never
// registered with is not an error: a caller that watched only one direction
// still deletes cleanly.
fn (mut b Backend) del(fd int) ! {
	b.remove(fd, C.EVFILT_READ)!
	b.remove(fd, C.EVFILT_WRITE)!
}

// set changes the directions a registered descriptor is watched for. Adding a
// filter that is already registered updates it, so a re-arm is one kevent per
// direction.
fn (mut b Backend) set(fd int, read bool, write bool) ! {
	b.set_filter(fd, C.EVFILT_READ, read)!
	b.set_filter(fd, C.EVFILT_WRITE, write)!
}

// set_filter adds or removes one filter of a descriptor.
fn (mut b Backend) set_filter(fd int, filter int, on bool) ! {
	flags := if on { C.EV_ADD | C.EV_ENABLE } else { C.EV_DELETE }
	mut ev := C.kevent{
		ident:  uint(fd)
		filter: i16(filter)
		flags:  u16(flags)
	}
	if C.kevent(b.fd, &ev, 1, unsafe { nil }, 0, unsafe { nil }) != 0 {
		if C.errno == C.ENOENT {
			return
		}
		return error('hub: kevent change failed: ${C.errno}')
	}
}

// remove deletes one filter from the kqueue.
fn (mut b Backend) remove(fd int, filter int) ! {
	mut ev := C.kevent{
		ident:  uint(fd)
		filter: i16(filter)
		flags:  u16(C.EV_DELETE)
	}
	if C.kevent(b.fd, &ev, 1, unsafe { nil }, 0, unsafe { nil }) != 0 {
		// A filter that was never registered or whose descriptor is already closed
		// is gone from the queue either way.
		if C.errno == C.ENOENT || C.errno == C.EBADF {
			return
		}
		return error('hub: kevent delete failed: ${C.errno}')
	}
}

// change applies one filter change to the kqueue. A synchronous one-entry change
// is a syscall per direction, which is setup cost and not the hot path.
fn (mut b Backend) change(fd int, filter int, flags int) ! {
	mut ev := C.kevent{
		ident:  uint(fd)
		filter: i16(filter)
		flags:  u16(flags)
	}
	if C.kevent(b.fd, &ev, 1, unsafe { nil }, 0, unsafe { nil }) != 0 {
		return error('hub: kevent change failed: ${C.errno}')
	}
}

// wait fills `events` with the ready descriptors and returns how many it added.
// The slice keeps its capacity between turns, so a steady loop allocates
// nothing. A negative timeout blocks until one is ready; zero returns at once.
// timeout_ns is in nanoseconds; kqueue takes a timespec directly.
fn (mut b Backend) wait(mut events []Event, timeout_ns i64) !int {
	events.clear()
	mut ts := C.timespec{}
	mut timeout := &C.timespec(unsafe { nil })
	if timeout_ns >= 0 {
		ts = C.timespec{
			tv_sec:  timeout_ns / 1_000_000_000
			tv_nsec: timeout_ns % 1_000_000_000
		}
		timeout = &ts
	}
	n := C.kevent(b.fd, unsafe { nil }, 0, &b.events[0], hub_max_events, timeout)
	if n == -1 {
		if C.errno == C.EINTR {
			return 0
		}
		return error('hub: kevent wait failed: ${C.errno}')
	}
	for i in 0 .. n {
		ev := b.events[i]
		events << Event{
			fd:       int(ev.ident)
			readable: ev.filter == i16(C.EVFILT_READ)
			writable: ev.filter == i16(C.EVFILT_WRITE)
		}
	}
	return n
}

// close releases the kqueue descriptor.
fn (mut b Backend) close() {
	if b.fd >= 0 {
		C.close(b.fd)
		b.fd = -1
	}
}
