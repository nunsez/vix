module hub

// TimerFn is what a due timer runs. It runs on the loop thread, so it must not
// block: a callback that waits holds every other connection on the loop.
pub type TimerFn = fn (mut h Hub, id u64)

// Timer is one deadline the loop waits for. The id is the registration the timer
// belongs to, so a connection can be found again without storing a pointer in
// the heap.
struct Timer {
	deadline i64
	id       u64
	// epoch is the hub's timer epoch when the timer was added. fire_timers only
	// runs timers from an older epoch, so a timer added by a callback waits for
	// the next turn even when its deadline has already passed.
	epoch u64
	cb    TimerFn = unsafe { nil }
}

// TimerHeap is a min-heap of timers ordered by deadline, then by id, so the
// nearest deadline is the root and the backend's wait is bounded by it. Its
// open-addressing index keeps removal O(log n), so a connection that ends
// cancels its timer instead of leaving an entry in the heap until the deadline.
struct TimerHeap {
mut:
	items []Timer
	// keys and vals form a power-of-two open-addressing table from timer id to
	// heap position. vals is -1 for an empty slot and -2 for a tombstone. The
	// table is kept below 3/4 occupancy and rehashed on growth, so lookups
	// always reach an empty slot.
	keys      []u64
	vals      []int
	index_len int
	tombs     int
}

const timer_index_empty = -1
const timer_index_tomb = -2

// timer_hash mixes an id so sequential and high-bit ids spread across the table.
fn timer_hash(id u64) u64 {
	mut x := id
	x ^= x >> 33
	x *= u64(0xff51afd7ed558ccd)
	x ^= x >> 33
	x *= u64(0xc4ceb9fe1a85ec53)
	return x ^ (x >> 33)
}

// index_place inserts or updates `id` in the current table without resizing.
fn (mut t TimerHeap) index_place(id u64, pos int) {
	mask := u64(t.vals.len - 1)
	mut slot := timer_hash(id) & mask
	for {
		cur := t.vals[int(slot)]
		if cur < 0 {
			t.keys[int(slot)] = id
			t.vals[int(slot)] = pos
			t.index_len++
			if cur == timer_index_tomb {
				t.tombs--
			}
			return
		}
		if t.keys[int(slot)] == id {
			t.vals[int(slot)] = pos
			return
		}
		slot = (slot + 1) & mask
	}
}

// index_rehash rebuilds the table at `capacity` and releases the old storage.
fn (mut t TimerHeap) index_rehash(capacity int) {
	old_keys := t.keys
	old_vals := t.vals
	old_cap := old_vals.len
	t.keys = []u64{len: capacity}
	t.vals = []int{len: capacity, init: timer_index_empty}
	t.index_len = 0
	t.tombs = 0
	for i in 0 .. old_cap {
		pos := old_vals[i]
		if pos >= 0 {
			t.index_place(old_keys[i], pos)
		}
	}
	free_heap(old_keys)
	free_heap(old_vals)
}

// index_set inserts or updates `id`, growing the table first when needed. A
// table whose occupancy is mostly tombstones is rehashed at the same size, so
// churn of unique ids cannot make the table grow without bound.
fn (mut t TimerHeap) index_set(id u64, pos int) {
	if t.vals.len == 0 {
		t.index_rehash(8)
	} else if (t.index_len + t.tombs + 1) * 4 > t.vals.len * 3 {
		capacity := if (t.index_len + 1) * 4 > t.vals.len * 3 {
			t.vals.len * 2
		} else {
			t.vals.len
		}
		t.index_rehash(capacity)
	} else if t.tombs > t.index_len && t.tombs > 8 {
		t.index_rehash(t.vals.len)
	}
	t.index_place(id, pos)
}

// index_update moves an already indexed id to `pos` without changing the table.
fn (mut t TimerHeap) index_update(id u64, pos int) {
	if t.vals.len == 0 {
		return
	}
	mask := u64(t.vals.len - 1)
	mut slot := timer_hash(id) & mask
	for {
		cur := t.vals[int(slot)]
		if cur == timer_index_empty {
			return
		}
		if cur >= 0 && t.keys[int(slot)] == id {
			t.vals[int(slot)] = pos
			return
		}
		slot = (slot + 1) & mask
	}
}

// index_take removes `id` from the table, marks its slot as a tombstone and
// returns the old heap position.
fn (mut t TimerHeap) index_take(id u64) ?int {
	if t.vals.len == 0 {
		return none
	}
	mask := u64(t.vals.len - 1)
	mut slot := timer_hash(id) & mask
	for {
		pos := t.vals[int(slot)]
		if pos == timer_index_empty {
			return none
		}
		if pos >= 0 && t.keys[int(slot)] == id {
			t.vals[int(slot)] = timer_index_tomb
			t.index_len--
			t.tombs++
			return pos
		}
		slot = (slot + 1) & mask
	}
}

// swap exchanges two entries and updates their positions in the index.
fn (mut t TimerHeap) swap(i int, j int) {
	t.items[i], t.items[j] = t.items[j], t.items[i]
	t.index_update(t.items[i].id, i)
	t.index_update(t.items[j].id, j)
}

// push adds a timer and restores the heap invariant. A timer is identified by
// its id, so adding one with an id already pending replaces the old one.
fn (mut t TimerHeap) push(entry Timer) {
	t.remove(entry.id)
	t.items << entry
	mut i := t.items.len - 1
	t.index_set(entry.id, i)
	for i > 0 {
		parent := (i - 1) / 2
		if !t.less(t.items[i], t.items[parent]) {
			break
		}
		t.swap(i, parent)
		i = parent
	}
}

// pop removes and returns the nearest timer.
fn (mut t TimerHeap) pop() Timer {
	top := t.items[0]
	last := t.items.pop()
	t.index_take(top.id)
	if t.items.len > 0 {
		t.items[0] = last
		t.index_update(last.id, 0)
		mut i := 0
		for {
			left := 2 * i + 1
			right := 2 * i + 2
			mut smallest := i
			if left < t.items.len && t.less(t.items[left], t.items[smallest]) {
				smallest = left
			}
			if right < t.items.len && t.less(t.items[right], t.items[smallest]) {
				smallest = right
			}
			if smallest == i {
				break
			}
			t.swap(i, smallest)
			i = smallest
		}
	}
	return top
}

// remove cancels the timer with `id` and restores the heap invariant. It
// reports whether a timer was removed.
fn (mut t TimerHeap) remove(id u64) bool {
	if t.index_len == 0 {
		return false
	}
	idx := t.index_take(id) or { return false }
	last := t.items.pop()
	if idx < t.items.len {
		t.items[idx] = last
		t.index_update(last.id, idx)
		mut i := idx
		if i > 0 && t.less(t.items[i], t.items[(i - 1) / 2]) {
			for i > 0 {
				parent := (i - 1) / 2
				if !t.less(t.items[i], t.items[parent]) {
					break
				}
				t.swap(i, parent)
				i = parent
			}
		} else {
			for {
				left := 2 * i + 1
				right := 2 * i + 2
				mut smallest := i
				if left < t.items.len && t.less(t.items[left], t.items[smallest]) {
					smallest = left
				}
				if right < t.items.len && t.less(t.items[right], t.items[smallest]) {
					smallest = right
				}
				if smallest == i {
					break
				}
				t.swap(i, smallest)
				i = smallest
			}
		}
	}
	return true
}

// peek returns the nearest timer without removing it, or `none` when the heap is
// empty.
fn (t &TimerHeap) peek() ?Timer {
	if t.items.len == 0 {
		return none
	}
	return t.items[0]
}

// less orders two timers by deadline; the id breaks a tie so the order is stable
// for equal deadlines.
fn (t &TimerHeap) less(a Timer, b Timer) bool {
	if a.deadline != b.deadline {
		return a.deadline < b.deadline
	}
	return a.id < b.id
}
