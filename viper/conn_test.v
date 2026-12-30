module viper

import vix
import vix.adapter.kit

// The transport's per-connection memory: an accepted connection holds no read or
// response buffer until it has data to read or an answer to write. Buffers are
// lent by the worker lane and returned when the connection is idle again.
//
// The buffer a connection holds while it is idle is what a transport that keeps a
// million of them holds, so a fixed one is not an option: 16 KiB per connection is
// 16 GB at the million, while the baseline answer of the arena's profiles is 60
// bytes. `write_buffer` is the backpressure threshold and not this size.

// test_a_connection_starts_with_no_buffers holds the accept path: an idle
// connection pays for no read or response buffer before it has sent anything.
fn test_a_connection_starts_with_no_buffers() {
	mut s := &Server{
		opts: Options{}.resolved()
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
		out_pool:  new_byte_pool()
	}
	mut c := w.new_conn()
	assert !c.read_held && c.read.len == 0
	assert c.out.cap == 0, 'a connection was accepted with a ${c.out.cap}-byte response buffer'
	w.acquire_read(mut c)
	assert c.read_held && c.read.len == default_read_buffer
	w.release_read(mut c)
	assert !c.read_held && c.read.len == 0
}

// test_grow_does_not_over_allocate_the_read_buffer pins the capacity the read
// buffer reaches when it doubles: the slice length is the new size, so capacity
// must not be several times that.
fn test_grow_does_not_over_allocate_the_read_buffer() {
	mut s := &Server{
		opts:   Options{}.resolved()
		limits: vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
	}
	mut c := w.new_conn()
	w.acquire_read(mut c)
	for _ in 0 .. 4 {
		assert w.grow(mut c), 'the buffer should still be below the ceiling'
		assert c.read.cap <= c.read.len, 'the read buffer grew to len ${c.read.len} with cap ${c.read.cap}'
	}
}

// test_grow_reaches_a_declared_body_in_one_step checks that a Content-Length
// body grows the read buffer straight to its end instead of doubling through
// every power of two, so a 13 KiB body is one growth and one copy.
fn test_grow_reaches_a_declared_body_in_one_step() {
	mut s := &Server{
		opts:   Options{}.resolved()
		limits: vix.Limits{
			max_body_size:    1 << 20
			max_header_count: 100
			max_header_size:  65534
		}
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
	}
	mut c := w.new_conn()
	w.acquire_read(mut c)
	c.head_done = true
	c.scan.body_at = 128
	c.scan.length = 13000
	assert w.grow(mut c)
	assert c.read.len == 128 + 13000, 'grow stopped at ${c.read.len} instead of the body end'
	assert c.read.cap <= 16 * 1024, 'the body growth over-allocated to ${c.read.cap}'
}

// test_grow_caps_a_huge_declared_body_at_the_keep_cap checks that a client
// declaring a huge body and stalling cannot pin more than the keep cap on the
// first growth; the next growth doubles from there.
fn test_grow_caps_a_huge_declared_body_at_the_keep_cap() {
	mut s := &Server{
		opts:   Options{}.resolved()
		limits: vix.Limits{
			max_body_size:    1 << 24
			max_header_count: 100
			max_header_size:  65534
		}
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
	}
	mut c := w.new_conn()
	w.acquire_read(mut c)
	c.head_done = true
	c.scan.body_at = 128
	c.scan.length = 10 << 20
	assert w.grow(mut c)
	assert c.read.len == read_pool_keep_cap, 'first growth allocated ${c.read.len} instead of the keep cap'
	assert w.grow(mut c)
	assert c.read.len == read_pool_keep_cap * 2, 'second growth stopped at ${c.read.len}'
}

// test_a_grown_read_buffer_is_retained_up_to_the_keep_cap checks the lane keeps
// a grown body buffer for the next request, but still drops one above the cap.
fn test_a_grown_read_buffer_is_retained_up_to_the_keep_cap() {
	mut s := &Server{
		opts: Options{}.resolved()
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
	}
	mut c := w.new_conn()
	c.read = []u8{len: 16 * 1024}
	c.read_held = true
	w.release_read(mut c)
	assert w.read_pool.free.len == 1, 'a 16 KiB body buffer was dropped instead of pooled'
	assert w.read_pool.retained >= 16 * 1024

	mut big := w.new_conn()
	big.read = []u8{len: read_pool_keep_cap + 1}
	big.read_held = true
	w.release_read(mut big)
	assert w.read_pool.free.len == 1, 'a buffer over the keep cap stayed in the pool'
	w.read_pool.clear()
}

// test_the_response_buffer_grows_to_the_answer holds the other half: an empty
// buffer is not a broken one. The writer sizes it from the response, so a small
// answer costs a small buffer and a large one still goes out whole.
fn test_the_response_buffer_grows_to_the_answer() {
	mut small := &LoopConn{}
	mut small_ctx := vix.Ctx{}
	small_ctx.resp.text('55')
	kit.write_response(mut small.out, &small_ctx, 'GET'.bytes())
	assert small.out.len > 0
	assert small.out.cap <= 256, 'a 2-byte answer grew the buffer to ${small.out.cap}'

	mut large := &LoopConn{}
	mut large_ctx := vix.Ctx{}
	large_ctx.resp.text('x'.repeat(64 * 1024))
	kit.write_response(mut large.out, &large_ctx, 'GET'.bytes())
	assert large.out.len > 64 * 1024
}

// test_the_finished_connection_pool_is_bounded checks that a burst of finished
// connections does not pin every LoopConn object for the process lifetime: the
// lane keeps at most max_free_conns objects for reuse and releases the excess.
fn test_the_finished_connection_pool_is_bounded() {
	mut s := &Server{
		opts: Options{}.resolved()
	}
	mut w := &Worker{
		srv:       s
		read_pool: new_byte_pool()
		out_pool:  new_byte_pool()
	}
	for _ in 0 .. max_free_conns {
		mut c := w.new_conn()
		w.recycle(mut c)
	}
	assert w.free.len == max_free_conns
	mut extra := w.new_conn()
	w.recycle(mut extra)
	assert w.free.len == max_free_conns, 'the free connection pool grew past its cap'
}
