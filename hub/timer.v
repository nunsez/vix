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
// nearest deadline is the root and the backend's wait is bounded by it.
struct TimerHeap {
mut:
	items []Timer
}

// push adds a timer and restores the heap invariant.
fn (mut t TimerHeap) push(entry Timer) {
	t.items << entry
	mut i := t.items.len - 1
	for i > 0 {
		parent := (i - 1) / 2
		if !t.less(t.items[i], t.items[parent]) {
			break
		}
		t.items[i], t.items[parent] = t.items[parent], t.items[i]
		i = parent
	}
}

// pop removes and returns the nearest timer.
fn (mut t TimerHeap) pop() Timer {
	top := t.items[0]
	last := t.items.pop()
	if t.items.len > 0 {
		t.items[0] = last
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
			t.items[i], t.items[smallest] = t.items[smallest], t.items[i]
			i = smallest
		}
	}
	return top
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
