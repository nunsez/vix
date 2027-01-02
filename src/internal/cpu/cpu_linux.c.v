module cpu

#include <errno.h>
#include <sched.h>

fn C.sched_getaffinity(pid i32, cpusetsize uint, mask voidptr) i32

// affinity_initial_words is 1024 CPUs, enough for current hosts without
// allocating a larger buffer on every call. A host with more possible CPUs gets
// EINVAL and the buffer doubles until the kernel accepts it.
const affinity_initial_words = 16
const affinity_max_words = 1 << 14 // 1 048 576 CPUs

// platform_available_cpus counts the set bits of the calling thread's affinity
// mask, or returns zero when the kernel cannot report it.
fn platform_available_cpus() int {
	mut words := affinity_initial_words
	for {
		mut mask := []u64{len: words}
		rc := C.sched_getaffinity(0, uint(mask.len * 8), voidptr(mask.data))
		if rc == 0 {
			mut count := 0
			for word in mask {
				mut bits := word
				for bits != 0 {
					bits &= bits - 1
					count++
				}
			}
			return count
		}
		if C.errno != C.EINVAL || words >= affinity_max_words {
			return 0
		}
		words *= 2
	}
}
