module cpu

import runtime

// platform_available_cpus has no affinity mask to read on the BSDs and Darwin,
// so it uses the online CPU count; available_cpus falls back if it is not positive.
fn platform_available_cpus() int {
	return runtime.nr_cpus()
}
