module cpu

import runtime

fn test_available_cpus_is_positive_and_bounded_by_online_cpus() {
	n := available_cpus()
	assert n > 0, 'expected at least one CPU, got ${n}'
	assert n <= runtime.nr_cpus(), 'expected at most ${runtime.nr_cpus()} CPUs, got ${n}'
}
