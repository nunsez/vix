module cpu

#include <sched.h>

fn C.sched_getaffinity(pid i32, cpusetsize uint, mask voidptr) i32
fn C.sched_setaffinity(pid i32, cpusetsize uint, mask voidptr) i32

// test_available_cpus_respects_the_affinity_mask restricts the calling thread
// to one CPU and checks that available_cpus reports that mask instead of the
// online CPU count.
fn test_available_cpus_respects_the_affinity_mask() {
	size := 1024 // 8192 CPUs
	mut old := []u8{len: size}
	assert C.sched_getaffinity(0, uint(size), voidptr(old.data)) == 0, 'sched_getaffinity failed'
	mut chosen := -1
	for byte_index in 0 .. size {
		if old[byte_index] == 0 {
			continue
		}
		for bit in 0 .. 8 {
			if (old[byte_index] & (u8(1) << bit)) != 0 {
				chosen = byte_index * 8 + bit
				break
			}
		}
		if chosen >= 0 {
			break
		}
	}
	assert chosen >= 0, 'the affinity mask must contain at least one CPU'
	mut only := []u8{len: size}
	only[chosen / 8] = u8(1) << (chosen % 8)
	assert C.sched_setaffinity(0, uint(size), voidptr(only.data)) == 0, 'sched_setaffinity failed'
	defer {
		C.sched_setaffinity(0, uint(size), voidptr(old.data))
	}
	assert available_cpus() == 1, 'expected one available CPU under a single-CPU mask, got ${available_cpus()}'
}
