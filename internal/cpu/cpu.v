module cpu

import runtime

// available_cpus returns the number of logical CPUs this process may run on.
// On Linux that is the affinity mask, so taskset and a cgroup cpuset are
// respected; elsewhere, or when the mask cannot be read, it falls back to the
// online CPU count. The result is at least one.
pub fn available_cpus() int {
	count := platform_available_cpus()
	if count > 0 {
		return count
	}
	fallback := runtime.nr_cpus()
	return if fallback > 0 { fallback } else { 1 }
}
