module vix

fn test_inflight_counter_fallback_and_shards() {
	assert inflight_shard(1) != inflight_shard(2), 'the test keys must select different shards'
	mut c := InflightCounter{}
	first := c.add(1)
	second := c.add(2)
	assert c.value() == 2
	c.sub(first)
	assert c.value() == 1
	c.sub(second)
	assert c.value() == 0

	c.init()
	first_shard := c.add(1)
	second_shard := c.add(2)
	assert c.value() == 2, 'value must sum two different shards'
	c.sub(first_shard)
	assert c.value() == 1
	c.sub(second_shard)
	assert c.value() == 0
}

fn test_inflight_slot_survives_init_between_add_and_sub() {
	mut c := InflightCounter{}
	slot := c.add(1)
	assert c.value() == 1, 'the fallback request must be visible before init'
	c.init()
	assert c.value() == 1, 'init must not hide a fallback request still in flight'
	c.sub(slot)
	assert c.value() == 0, 'the fallback slot must be decremented after init'
}
