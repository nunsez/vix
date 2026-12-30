module hub

import time

// default_now is the clock a hub uses when HubOpts.now is not set: monotonic
// nanoseconds from the system's monotonic clock. Timer deadlines use the same
// unit, so a wall-clock step cannot fire a timer early or hold it late.
fn default_now() i64 {
	return i64(time.sys_mono_now())
}

// duration_ns converts a duration to the non-negative nanoseconds the loop's
// clock counts. A non-positive duration is zero, so an immediate deadline does
// not become a negative one.
pub fn duration_ns(d time.Duration) i64 {
	if d <= 0 {
		return 0
	}
	return i64(d)
}
