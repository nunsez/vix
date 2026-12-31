module socket_server

import vix.internal.heap as vheap

// pool_max_bytes caps how many bytes one pool keeps per worker lane. Read and
// output pools each have their own cap, so a lane retains at most 1 MiB of idle
// byte buffers plus its one scratch. Buffers returned above the cap are released
// instead of staying resident, so a burst of large requests cannot pin its peak
// memory on an otherwise idle loop.
const pool_max_bytes = 512 * 1024

// ByteBuf wraps a reusable byte slice stored in a pool.
struct ByteBuf {
mut:
	data []u8
}

// BytePool is a per-lane free list of byte buffers. One worker loop owns its
// pools and serves one request at a time, so acquire and release take no lock
// and key on no thread identity. A future M:N scheduler may move the loop task
// between OS threads; the pool remains valid as long as the loop task itself is
// not run concurrently on two threads. If connections can later migrate between
// loops, this type is replaced by a sharded/atomic pool behind the same two
// operations.
struct BytePool {
mut:
	free     []ByteBuf
	retained int
	max      int
}

fn new_byte_pool() BytePool {
	return BytePool{
		max: pool_max_bytes
	}
}

// acquire returns a buffer whose length is exactly `initial_len` and whose
// capacity is at least `max(min_cap, initial_len)`. Both arguments must be
// non-negative; a reused buffer that is too small for either is released and
// replaced. The `unsafe` length assignment below only runs in the branch where
// `initial_len <= data.cap`, so it never extends a slice past its capacity.
fn (mut p BytePool) acquire(min_cap int, initial_len int) []u8 {
	mut data := []u8{}
	if p.free.len > 0 {
		b := p.free.pop()
		data = b.data
		p.retained -= data.cap
	}
	if data.cap < min_cap {
		if data.cap > 0 {
			vheap.release(data)
		}
		data = []u8{cap: min_cap}
	}
	if initial_len > data.cap {
		if data.cap > 0 {
			vheap.release(data)
		}
		data = []u8{len: initial_len}
	} else {
		unsafe {
			data.len = initial_len
		}
	}
	return data
}

// release clears the buffer and returns it to the pool unless its capacity is
// above `keep_max_cap` or would exceed the lane byte budget. `keep_max_cap` must
// be non-negative. The caller's slice is emptied in every case.
fn (mut p BytePool) release(mut buf []u8, keep_max_cap int) {
	if isnil(buf.data) || buf.cap == 0 {
		buf = []u8{}
		return
	}
	mut data := buf
	unsafe {
		data.len = 0
	}
	buf = []u8{}
	if data.cap > keep_max_cap || p.retained + data.cap > p.max {
		vheap.release(data)
		return
	}
	p.retained += data.cap
	p.free << ByteBuf{
		data: data
	}
}

// clear releases every idle buffer, for worker shutdown and `-gc none` builds.
fn (mut p BytePool) clear() {
	for b in p.free {
		vheap.release(b.data)
	}
	p.free.clear()
	p.retained = 0
}
