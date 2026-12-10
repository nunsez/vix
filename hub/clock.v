module hub

import time

// default_now is the clock a hub uses when HubOpts.now is not set: milliseconds
// since the Unix epoch, the unit every timer deadline is in.
fn default_now() i64 {
	return time.now().unix_milli()
}

// duration_ms rounds a duration up to whole milliseconds, so a sub-millisecond
// timeout still waits instead of turning into a zero timeout that spins.
fn duration_ms(d time.Duration) int {
	if d <= 0 {
		return 0
	}
	return int((d + time.millisecond - 1) / time.millisecond)
}
