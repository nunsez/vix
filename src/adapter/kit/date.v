module kit

import time

fn C.time(t voidptr) i64

// DateCache holds the `Date: ...\r\n` line for one worker or loop. The line is
// formatted only when the Unix second changes, so the per-response cost is a
// comparison and a copy of the cached bytes.
pub struct DateCache {
mut:
	sec  i64 = -1
	line [37]u8
}

// update refreshes the cache for a Unix time in seconds. A second that is
// already cached leaves the line untouched.
pub fn (mut d DateCache) update(sec i64) {
	if sec == d.sec {
		return
	}
	d.sec = sec
	d.format(sec)
}

// update_ms refreshes the cache from a Unix time in milliseconds.
pub fn (mut d DateCache) update_ms(now_ms i64) {
	d.update(now_ms / 1000)
}

// refresh reads the system clock, updates the cache and returns the cached line.
// It is the entry point for a caller that has no clock reading of its own.
pub fn (mut d DateCache) refresh() string {
	d.update(C.time(unsafe { nil }))
	return d.cached()
}

// cached returns the formatted `Date: ...\r\n` line. It is empty until `update`,
// `update_ms` or `refresh` has run at least once. The string borrows the cache
// buffer and is invalidated by the next update or refresh.
pub fn (d &DateCache) cached() string {
	if d.sec < 0 {
		return ''
	}
	return unsafe { tos(&u8(&d.line[0]), d.line.len) }
}

// format writes the IMF-fixdate line for `secs` into the cache buffer without
// allocating. The calendar math and the 29-byte value come from the standard
// library; this adds the `Date: ` prefix and the CRLF suffix around it.
fn (mut d DateCache) format(secs i64) {
	// `Date: ` and `\r\n` around the 29-byte IMF-fixdate, unrolled so the
	// fixed prefix and suffix cost no loop at all.
	d.line[0] = `D`
	d.line[1] = `a`
	d.line[2] = `t`
	d.line[3] = `e`
	d.line[4] = `:`
	d.line[5] = ` `
	d.line[35] = `\r`
	d.line[36] = `\n`
	// `write_http_header` writes through a raw pointer and is marked unsafe by
	// the standard library; the destination is the fixed 29-byte slice of the
	// line, so the length contract cannot be violated.
	unsafe {
		time.unix(secs).write_http_header(&d.line[6], time.http_date_len) or {}
	}
}
