module viper

import vix
import vix.adapter.kit

// The transport's per-connection memory: a connection is accepted with its read
// buffer and nothing else, and the response buffer grows with the answers the
// connection actually receives.
//
// The buffer a connection holds while it is idle is what a transport that keeps a
// million of them holds, so a fixed one is not an option: 16 KiB per connection is
// 16 GB at the million, while the baseline answer of the arena's profiles is 60
// bytes. `write_buffer` is the backpressure threshold and not this size, which is
// what these two tests pin.

// test_a_connection_starts_with_no_response_buffer holds the accept path: the read
// buffer is the only one a connection pays for before it has sent anything.
fn test_a_connection_starts_with_no_response_buffer() {
	mut s := &Server{
		opts: Options{}.resolved()
	}
	mut w := &Worker{
		srv: s
	}
	c := w.new_conn()
	assert c.read.len == default_read_buffer
	assert c.out.cap == 0, 'a connection was accepted with a ${c.out.cap}-byte response buffer'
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
		srv: s
	}
	mut c := w.new_conn()
	for _ in 0 .. 4 {
		assert w.grow(mut c), 'the buffer should still be below the ceiling'
		assert c.read.cap <= c.read.len, 'the read buffer grew to len ${c.read.len} with cap ${c.read.cap}'
	}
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
