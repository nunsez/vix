module vix

import sync.stdatomic

// inflight_shard_bits is log2 of the number of cache-line shards in the
// in-flight request counter. A few hundred shards keep the 64-128 transport
// workers mostly collision-free without making the shutdown sum expensive.
const inflight_shard_bits = 8
const inflight_shard_count = 1 << inflight_shard_bits

// InflightShard is one cache-line-sized slot of InflightShards.
@[aligned: 64]
struct InflightShard {
mut:
	value u64
}

// InflightShards is the sharded part of InflightCounter. It is allocated once
// by `App.run`, so an application that never starts a server keeps a small
// struct instead of a few kilobytes of shards.
struct InflightShards {
mut:
	shards [inflight_shard_count]InflightShard
}

// InflightCounter counts requests in flight for the shutdown drain. A running
// application updates the shard selected by the transport worker key, so
// workers do not share a cache line on the request path; an application that
// has not started a server yet uses the single fallback counter.
struct InflightCounter {
mut:
	shards   &InflightShards = unsafe { nil }
	fallback u64
}

// init allocates the shards for a server application. It is called once by
// `App.run` before any worker starts.
fn (mut c InflightCounter) init() {
	if isnil(c.shards) {
		c.shards = &InflightShards{}
	}
}

// inflight_shard hashes a pointer-like key whose low bits are aligned.
@[ignore_overflow; inline]
fn inflight_shard(key u64) int {
	return int((key * u64(0x9E3779B97F4A7C15)) >> (64 - inflight_shard_bits))
}

// add atomically increments the counter selected by key and returns that
// counter, so sub decrements the same counter even if `init` runs between the
// two calls.
@[inline]
fn (c &InflightCounter) add(key u64) &u64 {
	if isnil(c.shards) {
		stdatomic.add_u64(&c.fallback, 1)
		return &c.fallback
	}
	slot := &c.shards.shards[inflight_shard(key)].value
	stdatomic.add_u64(slot, 1)
	return slot
}

// sub atomically decrements the counter add returned.
@[inline]
fn (c &InflightCounter) sub(slot &u64) {
	stdatomic.sub_u64(slot, 1)
}

// value sums every shard and the fallback counter. The fallback is included
// after init too, because a request that started before init still decrements
// its fallback slot. It is exact once the requests have finished, which is the
// only time the shutdown drain asks for it.
@[ignore_overflow]
fn (c &InflightCounter) value() u64 {
	mut sum := stdatomic.load_u64(&c.fallback)
	if !isnil(c.shards) {
		for i in 0 .. inflight_shard_count {
			sum += stdatomic.load_u64(&c.shards.shards[i].value)
		}
	}
	return sum
}
