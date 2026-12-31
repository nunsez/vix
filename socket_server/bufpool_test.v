module socket_server

// test_the_pool_reuses_a_buffer_after_release checks the basic lease contract:
// a released buffer comes back with its capacity and length reset, and the next
// acquire hands the same storage out without allocating.
fn test_the_pool_reuses_a_buffer_after_release() {
	mut p := new_byte_pool()
	mut b := p.acquire(0, 0)
	b << 'hello'.bytes()
	first := b.data
	p.release(mut b, 1024)
	assert b.len == 0 && b.cap == 0
	mut again := p.acquire(0, 0)
	assert again.data == first
	again << 'x'.bytes()
	assert again.len == 1
	p.release(mut again, 1024)
	p.clear()
}

// test_the_pool_drops_a_buffer_above_its_capacity_limit checks that a response
// which grew large does not pin that capacity on an idle lane.
fn test_the_pool_drops_a_buffer_above_its_capacity_limit() {
	mut p := new_byte_pool()
	mut b := p.acquire(0, 0)
	b << []u8{len: 2048}
	p.release(mut b, 1024)
	assert p.free.len == 0, 'an oversized buffer stayed in the pool'
	mut small := p.acquire(0, 0)
	small << `x`
	p.release(mut small, 1024)
	assert p.free.len == 1
	p.clear()
}

// test_the_pool_respects_its_byte_budget checks that the per-lane budget bounds
// what a burst leaves behind.
fn test_the_pool_respects_its_byte_budget() {
	mut p := BytePool{
		max: 128
	}
	mut a := p.acquire(0, 0)
	a << []u8{len: 100}
	p.release(mut a, 1024)
	mut b := p.acquire(0, 0)
	b << []u8{len: 100}
	p.release(mut b, 1024)
	assert p.free.len == 1, 'the pool exceeded its byte budget'
	assert p.retained <= 128
	p.clear()
}

// test_clear_releases_every_idle_buffer checks the shutdown path leaves neither
// buffers nor retained-byte accounting behind.
fn test_clear_releases_every_idle_buffer() {
	mut p := new_byte_pool()
	mut a := p.acquire(0, 0)
	mut b := p.acquire(0, 0)
	a << []u8{len: 32}
	b << []u8{len: 64}
	p.release(mut a, 1024)
	p.release(mut b, 1024)
	assert p.free.len == 2 && p.retained > 0
	p.clear()
	assert p.free.len == 0 && p.retained == 0
}
