module vix

import time

// The defaults a zero field of Limits resolves to. They are constants, not struct
// defaults, because a zero has to stay distinguishable from a setting: a field
// set in code wins over the default, and a field left alone keeps it.
const default_max_body_size = i64(4 << 20)
const default_max_header_count = 100
const default_max_header_size = 64 * 1024
const default_max_concurrent = 1024

// Limits is the per-request budget of an application: the largest body, the
// number of header lines and the size of the raw header block, the deadline of a
// request and how many requests it serves at once. A violation is an `HttpError`
// the chain never runs for.
//
// The defaults are 4 MiB of body, 100 headers in a 64 KiB block and 1024 requests
// at once. The request deadline is off by default: it is the only limit that costs
// a clock read on every request, and it cannot interrupt a handler, so an
// application that wants one sets it explicitly. `middleware.timeout` narrows it
// per scope and works whether or not the application set one.
//
// A zero field means "the default" for every limit but the deadline, where a zero
// means "no deadline". To change one limit, set only that field:
//
//	app.configure(limits: Limits{max_body_size: 8 << 20})
@[params]
pub struct Limits {
pub mut:
	max_body_size    i64 // bytes
	max_header_count int // header lines
	max_header_size  int // bytes of the raw header block
	request_timeout  time.Duration
	max_concurrent   int
}

// merged returns `l` with every field `other` set, and `l`'s field otherwise. A
// zero field of `other` means "leave it alone", so several `configure` calls
// accumulate instead of resetting each other.
fn (l Limits) merged(other Limits) Limits {
	mut out := l
	if other.max_body_size != 0 {
		out.max_body_size = other.max_body_size
	}
	if other.max_header_count != 0 {
		out.max_header_count = other.max_header_count
	}
	if other.max_header_size != 0 {
		out.max_header_size = other.max_header_size
	}
	if other.request_timeout != 0 {
		out.request_timeout = other.request_timeout
	}
	if other.max_concurrent != 0 {
		out.max_concurrent = other.max_concurrent
	}
	return out
}

// resolved replaces every unset field with its default. A non-positive value is
// not a setting either — there is no "unlimited" — so it resolves like a zero.
fn (l Limits) resolved() Limits {
	mut out := l
	if out.max_body_size <= 0 {
		out.max_body_size = default_max_body_size
	}
	if out.max_header_count <= 0 {
		out.max_header_count = default_max_header_count
	}
	if out.max_header_size <= 0 {
		out.max_header_size = default_max_header_size
	}
	if out.max_concurrent <= 0 {
		out.max_concurrent = default_max_concurrent
	}
	return out
}

// check_body_size returns the error a body of `length` bytes violates against the
// application limit, or none. It is the check an adapter runs before it reads a
// declared `Content-Length`, and the dispatcher runs the same one on the body it
// received.
pub fn (l Limits) check_body_size(length i64) ?HttpError {
	return l.resolved().body_error(length)
}

// body_error is the body check of a resolved Limits: the dispatcher and the
// adapter resolve once and then ask the field they need.
fn (l Limits) body_error(length i64) ?HttpError {
	if length <= l.max_body_size {
		return none
	}
	return error_body_too_large(length, l.max_body_size)
}

// error_body_too_large is the error itself, built only when a body is over the
// limit: a reader that checks the limit on every read compares two integers and
// nothing else.
fn error_body_too_large(length i64, limit i64) HttpError {
	return HttpError{
		status:  413
		code:    'payload_too_large'
		message: 'request body is ${length} bytes, the limit is ${limit}'
	}
}

// check_headers returns the error a header block of `count` lines and `size`
// bytes violates, or none. An adapter calls it while it parses the block, so a
// request with too many or too large headers is rejected before it reaches the
// chain.
pub fn (l Limits) check_headers(count int, size int) ?HttpError {
	return l.resolved().headers_error(count, size)
}

// headers_error is check_headers on a resolved Limits.
fn (l Limits) headers_error(count int, size int) ?HttpError {
	if size > l.max_header_size {
		return fail(
			status:  431
			code:    'headers_too_large'
			message: 'request headers are ${size} bytes, the limit is ${l.max_header_size}'
		)
	}
	if count > l.max_header_count {
		return fail(
			status:  431
			code:    'headers_too_large'
			message: 'request has more than ${l.max_header_count} headers'
		)
	}
	return none
}

// timeout_error is the failure of a request that outlived its deadline. The
// message names no duration: the deadline is the application's, or a smaller one
// a middleware narrowed it to, so the error cannot know which budget was spent.
fn (_ Limits) timeout_error() HttpError {
	return fail(
		status:  504
		code:    'request_timeout'
		message: 'request deadline exceeded'
	)
}

// busy_error is the failure of a request that arrived while every concurrency
// slot was taken.
fn (l Limits) busy_error() HttpError {
	return fail(
		status:  503
		code:    'too_many_requests'
		message: 'server is serving ${l.max_concurrent} requests, retry later'
	)
}

// header_count_upto counts the lines of a raw header block, stopping as soon as
// the count exceeds `limit`. The dispatcher only needs to know whether the limit
// is broken, so a large block is never scanned to its end. A block that does not
// end with a newline still counts its last line.
//
// The block is read eight bytes at a time, because a byte loop costs a load and
// a branch per byte and this scan is on every request whose headers are longer
// than a few hundred bytes. XORing a word against a repeated `\n` turns every
// match into a zero byte, and the mask below marks those bytes without a branch:
// `(d & 0x7f) + 0x7f` cannot carry out of a byte, so the high bit of each byte
// says exactly whether that byte was a newline, and the multiply sums the eight
// markers into the top byte of the product. The mask the classic zero-byte trick
// uses is not exact: its borrow crosses a byte boundary, so a `\n` followed by
// `0x0b` counts twice. This one has no borrow at all.
fn header_count_upto(raw []u8, limit int) int {
	repeated := u64(`\n`) * u64(0x0101010101010101)
	low := u64(0x7f7f7f7f7f7f7f7f)
	high := u64(0x8080808080808080)
	ones := u64(0x0101010101010101)
	mut count := 0
	mut offset := 0
	size := raw.len
	// The word path reads through the pointer, because a bounds check per byte
	// costs more than the whole trick saves; the loop condition is the bound.
	data := &u8(raw.data)
	for offset + 8 <= size {
		mut word := u64(0)
		for i in 0 .. 8 {
			word |= u64(unsafe { data[offset + i] }) << (u64(i) * 8)
		}
		diff := word ^ repeated
		// The high bit of `(diff & low) + low` is clear only when the low seven
		// bits of the byte are zero; `~diff` rejects the byte `0x80`, which is
		// not a newline either.
		markers := ~((diff & low) + low) & ~diff & high
		count += int((markers >> 7) * ones >> 56)
		if count > limit {
			return limit + 1
		}
		offset += 8
	}
	// The tail is the byte loop: fewer than eight bytes are left, and the last
	// line may have no newline at all.
	for offset < size {
		if unsafe { data[offset] } == `\n` {
			count++
			if count > limit {
				return limit + 1
			}
		}
		offset++
	}
	if size > 0 && unsafe { data[size - 1] } != `\n` {
		count++
	}
	return count
}

// headers_cannot_exceed reports whether a block of `size` bytes holds at most
// `limit` header lines. Every byte can be a newline, so the count is bounded by
// `size` and only a block no longer than the limit can skip the scan.
fn headers_cannot_exceed(size int, limit int) bool {
	return size <= limit
}
