module hub

import time

struct WaitSink {
mut:
	ids []u64
}

fn (mut s WaitSink) add_id(id u64) {
	s.ids << id
}

fn test_epoll_wait_fallback_rounds_a_sub_millisecond_timeout() ! {
	mut h := new(HubOpts{})!
	defer {
		h.close()
	}
	h.backend.pwait2_ok = 0
	mut sink := &WaitSink{}
	start := time.sys_mono_now()
	h.add_timer(1, h.now() + 200_000, fn [sink] (mut h Hub, id u64) {
		sink.add_id(id)
	})
	handled := h.poll_once(0)!
	elapsed := time.sys_mono_now() - start
	assert handled == 1, 'expected the timer to fire through epoll_wait, got ${handled}'
	assert sink.ids == [u64(1)], 'expected timer 1, got ${sink.ids}'
	assert elapsed >= 100_000, 'expected the fallback wait to last at least ~1 ms, got ${elapsed} ns'
	assert h.backend.pwait2_ok == 0, 'expected the fallback flag to stay cleared'
}
