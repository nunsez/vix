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
	cb       TimerFn = unsafe { nil }
}

// TimerHeap is a min-heap of timers ordered by deadline, then by id, so the
// nearest deadline is the root and the backend's wait is bounded by it. The
// index map keeps removal O(log n), so a connection that ends cancels its timer
// instead of leaving an entry in the heap until the deadline.
struct TimerHeap {
mut:
	items []Timer
	index map[u64]int
}

// swap exchanges two entries and updates their positions in the index.
fn (mut t TimerHeap) swap(i int, j int) {
	t.items[i], t.items[j] = t.items[j], t.items[i]
	t.index[t.items[i].id] = i
	t.index[t.items[j].id] = j
}

// push adds a timer and restores the heap invariant. A timer is identified by
// its id, so adding one with an id already pending replaces the old one.
fn (mut t TimerHeap) push(entry Timer) {
	if t.index.len == 0 {
		t.index = map[u64]int{}
	}
	if entry.id in t.index {
		t.remove(entry.id)
	}
	t.items << entry
	mut i := t.items.len - 1
	t.index[entry.id] = i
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
	t.index.delete(top.id)
	if t.items.len > 0 {
		t.items[0] = last
		t.index[last.id] = 0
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
	if t.index.len == 0 {
		return false
	}
	mut idx := t.index[id] or { return false }
	t.index.delete(id)
	last := t.items.pop()
	if idx < t.items.len {
		t.items[idx] = last
		t.index[last.id] = idx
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
