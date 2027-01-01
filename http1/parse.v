module http1

import vix
import vix.url

// The request parser of the http1 transport. It turns the bytes a connection has
// received into a `vix.RawRequest` whose every field is a subslice of that buffer:
// no header, path or body byte is copied, except the bytes a chunked body has to
// move down to lose its framing.
//
// The parser is incremental by construction. `HeadScan` walks the head and
// `Chunked` decodes the body, both resuming where the previous read stopped, so a
// connection loop never re-scans a byte and never holds a second buffer.
// `parse_request` drives the same two pieces over a buffer that already holds the
// whole request.

#include "scan.h"

// C.vix_http1_head mirrors `vix_http1_head` in `scan.h`, which is where the head is parsed:
// the scan reads sixteen bytes at a time and a line is a handful of branches, so the
// hot part of the transport is written where a byte costs no bounds check.
@[typedef]
struct C.vix_http1_head {
mut:
	scanned    int // offset of the first byte not yet scanned
	line       int // offset of the first byte of the line being read
	colon      int // offset of the colon of that line, -1 when none
	first      int // the request line has been read
	headers_at int // offset of the first header line
	count      int // header lines read
	method_at  int
	method_len int
	target_at  int
	target_len int
	query_at   int
	query_len  int // -1 when the target has no query
	length     i64 // Content-Length, -1 when the head declares none
	chunked    int
	keep_alive int // the version keeps the connection or a header asked to keep it
	flags      int // version, Host, absolute-form and Expect bits
	close      int // the connection must not serve another request
	body_at    int // offset of the first body byte
	done       int // the blank line has been read
	rc         int // the code of the last call, VIX_HTTP1_COMPLETE and up
}

fn C.vix_http1_head_feed(head C.vix_http1_head, buf &u8, len int, max_header_count int, max_header_size int, max_body i64) C.vix_http1_head

// max_length is the ceiling of a chunk size the decoder accepts before the
// application limit is asked: a chunk size is a hexadecimal number from a client,
// and a number that overflows would wrap into a small body.
const max_length = i64(1 << 62)

// The reasons `vix_http1_head_feed` refuses a request with, mirrored from `scan.h`.
const reason_bare_lf = -1
const reason_empty_request_line = -2
const reason_no_method = -3
const reason_no_target = -4
const reason_version = -5
const reason_folded_line = -6
const reason_no_name = -7
const reason_space_before_colon = -8
const reason_header_count = -9
const reason_header_size = -10
const reason_body_size = -11
const reason_length_empty = -12
const reason_length_not_number = -13
const reason_length_disagree = -14
const reason_length_and_chunked = -15
const reason_transfer_coding = -16
const reason_missing_host = -17
const reason_host_count = -18
const reason_host_value = -19
const reason_control = -20
const reason_target = -21
const head_need_more = 0
const head_complete = 1
const head_flag_expect_continue = 8

// ChunkStage is where the chunked decoder stands: reading a size line, moving a
// payload, checking the CRLF after one, or skipping the trailers.
enum ChunkStage {
	size
	data
	data_end
	trailer
	done
}

// HeadScan reads the request head. It fills the head fields of the `RawRequest` as
// it goes and keeps the four facts the connection loop needs before it reads a byte
// of the body: where the body starts, how long it is, whether it is chunked, and
// whether the connection survives the request.
//
// The scan itself lives in `scan.h`; `cursor` is where it stopped, so a head that
// arrives in pieces is read once.
struct HeadScan {
mut:
	cursor          C.vix_http1_head
	body_at         int  // offset of the first body byte
	count           int  // header lines read
	length          i64  // Content-Length, -1 when the head declares none
	chunked         bool // the body is chunked
	close           bool // the connection must not serve another request
	expect_continue bool // the head asked for an interim 100 Continue
}

// new_cursor returns a cursor at the front of a request. The zero value is not a
// cursor, because a cursor starts with a colon and a length it does not have.
fn new_cursor() C.vix_http1_head {
	mut cursor := C.vix_http1_head{}
	cursor.colon = -1
	cursor.length = -1
	return cursor
}

// new_head_scan returns a scan at the front of a request.
fn new_head_scan() HeadScan {
	return HeadScan{
		cursor: new_cursor()
	}
}

// feed reads the lines the buffer holds. It returns `head_complete`, `head_need_more`
// — the caller reads more and calls it again — or a negative reason for a request it
// refuses, which `head_failure` turns into the response. The code is an `int` rather
// than a `!bool` so that a scan kept in a local of the caller stays on the stack: a
// method that returns a struct or a result is one the compiler must assume can alias
// its receiver.
fn (mut s HeadScan) feed(buf []u8, mut raw vix.RawRequest, limits vix.Limits) int {
	s.cursor = head_scan(s.cursor, buf, limits)
	if s.cursor.rc == head_complete {
		head_adopt(s.cursor, buf, mut raw)
		s.body_at = s.cursor.body_at
		s.count = s.cursor.count
		s.length = s.cursor.length
		s.chunked = s.cursor.chunked != 0
		s.close = s.cursor.close != 0
		s.expect_continue = (s.cursor.flags & head_flag_expect_continue) != 0
	}
	return s.cursor.rc
}

// head_scan reads the lines the buffer holds and returns the cursor it stopped at.
// It is a function of the cursor it is given, so a caller that keeps the cursor in a
// local of its own never hands out a pointer to it.
fn head_scan(cursor C.vix_http1_head, buf []u8, limits vix.Limits) C.vix_http1_head {
	return C.vix_http1_head_feed(cursor, &u8(buf.data), buf.len, limits.max_header_count,
		limits.max_header_size, limits.max_body_size)
}

// head_adopt points the request at the head the scan has just read.
fn head_adopt(c C.vix_http1_head, buf []u8, mut raw vix.RawRequest) {
	raw.method = buf[c.method_at..c.method_at + c.method_len]
	raw.path = buf[c.target_at..c.target_at + c.target_len]
	raw.query = if c.query_len < 0 {
		[]u8{}
	} else {
		buf[c.query_at..c.query_at + c.query_len]
	}
	raw.headers = buf[c.headers_at..c.body_at - 2]
	raw.header_count = c.count
}

// chunk_failure turns the error the decoder stopped at into the response the
// connection loop answers with. A limit rejection names its own status; every other
// shape the decoder refuses is a malformed body.
fn chunk_failure(err IError) vix.HttpError {
	if err is vix.HttpError {
		return err as vix.HttpError
	}
	return bad_request(err.msg())
}

// head_failure turns the reason the scan refused a request into the response the
// connection loop answers with.
fn head_failure(reason int, limits vix.Limits) vix.HttpError {
	return match reason {
		reason_bare_lf { bad_request('a line ends with a bare LF') }
		reason_empty_request_line { bad_request('the request line is empty') }
		reason_no_method { bad_request('the request line has no method') }
		reason_no_target { bad_request('the request line has no target') }
		reason_folded_line { bad_request('a header line starts with whitespace') }
		reason_no_name { bad_request('a header line has no name') }
		reason_space_before_colon {
			bad_request('a header name is followed by whitespace before the colon')
		}
		reason_length_empty { bad_request('a Content-Length header is empty') }
		reason_length_not_number { bad_request('a Content-Length header is not a number') }
		reason_length_disagree { bad_request('two Content-Length headers disagree') }
		reason_length_and_chunked {
			bad_request('the request declares both Content-Length and Transfer-Encoding')
		}
		reason_version {
			vix.fail(
				status:  505
				code:    'http_version_not_supported'
				message: 'the request is not HTTP/1.0 or HTTP/1.1'
			)
		}
		reason_header_count {
			vix.fail(
				status:  431
				code:    'headers_too_large'
				message: 'the request has more than ${limits.max_header_count} header lines'
			)
		}
		reason_header_size {
			vix.fail(
				status:  431
				code:    'headers_too_large'
				message: 'the request header block is larger than ${limits.max_header_size} bytes'
			)
		}
		reason_body_size {
			vix.fail(
				status:  413
				code:    'payload_too_large'
				message: 'the request body is larger than ${limits.max_body_size} bytes'
			)
		}
		reason_transfer_coding {
			vix.fail(
				status:  501
				code:    'unsupported_transfer_encoding'
				message: 'the request body is not chunked'
			)
		}
		reason_missing_host { bad_request('the request has no Host header') }
		reason_host_count { bad_request('the request has more than one Host header') }
		reason_host_value { bad_request('the Host header is malformed') }
		reason_control { bad_request('a header or the request line contains a control character') }
		reason_target { bad_request('the request target contains an invalid byte') }
		else { bad_request('the request is malformed') }
	}
}

// Chunked decodes a chunked body in place. The decoded bytes are never longer than
// the encoded ones, so the write position never overtakes the read position and
// the body is compacted where it lies: no buffer, no allocation. A size line or a
// payload may end at any byte of the buffer, so `feed` keeps its cursors and
// resumes; the caller reads more and calls it again.
struct Chunked {
mut:
	start   int // offset the decoded body begins at
	read    int // offset of the next encoded byte
	write   int // offset the next decoded byte goes to
	line    int // offset of the line being read
	scanned int // offset up to which `line` was searched for a newline
	left    int // payload bytes of the current chunk still to move
	stage   ChunkStage
	count   int // header lines counted against the limit: head plus trailers
	size    int // header bytes counted against the limit: head plus trailers
}

// new_chunked returns a decoder for a body that starts at `at` in the buffer.
fn new_chunked(at int) Chunked {
	return Chunked{
		start:   at
		read:    at
		write:   at
		line:    at
		scanned: at
	}
}

// new_chunked_after_head returns a decoder whose trailer budget continues from the
// header block the request already sent, so a trailer cannot add lines or bytes
// beyond the same limit.
fn new_chunked_after_head(at int, count int, size int) Chunked {
	mut c := new_chunked(at)
	c.count = count
	c.size = size
	return c
}

// find_byte returns the offset of `b` in `buf[from..to]`, or -1. It is the search of
// the body decoder, where a call is paid once and a whole line is not worth a pass
// of its own.
fn find_byte(buf []u8, from int, to int, b u8) int {
	if from >= to {
		return -1
	}
	at := unsafe { tos(&u8(buf.data) + from, to - from) }.index_u8(b)
	if at < 0 {
		return -1
	}
	return from + at
}

// parse_request parses one complete request from the front of `buf` and returns how
// many bytes it occupied: the head, the body and, for a chunked body, the trailers.
// A request the buffer does not hold whole is a 400, so this is the entry point of a
// caller that already has the whole request; a connection loop drives `HeadScan` and
// `Chunked` itself and reads as it goes.
//
// Only the parser tests and their benchmark call it, so a build that serves requests
// reports it as unused. `@[markused]` keeps that notice out of a user's build; the
// attribute has no runtime effect.
@[markused]
fn parse_request(buf []u8, mut raw vix.RawRequest, limits vix.Limits) !int {
	cursor := head_scan(new_cursor(), buf, limits)
	if cursor.rc < 0 {
		return head_failure(cursor.rc, limits)
	}
	if cursor.rc == head_need_more {
		return bad_request('the request head is incomplete')
	}
	head_adopt(cursor, buf, mut raw)
	mut body_end := cursor.body_at
	mut consumed := cursor.body_at
	if cursor.chunked != 0 {
		chunked := chunk_feed(new_chunked_after_head(cursor.body_at, cursor.count,
			cursor.body_at - 2 - cursor.headers_at), buf, limits)!
		if chunked.stage != .done {
			return bad_request('the chunked body is truncated')
		}
		body_end = chunked.write
		// The trailers belong to no handler, but they are bytes of this request: the
		// next one starts after them.
		consumed = chunked.read
	} else if cursor.length > 0 {
		if cursor.length > i64(buf.len - cursor.body_at) {
			return bad_request('the request body is truncated')
		}
		body_end = cursor.body_at + int(cursor.length)
		consumed = body_end
	}
	// The body is a view of the read buffer, so the slice is not cloned into the
	// source: the request owns no bytes of its own.
	raw.source = vix.Buffered{
		data: unsafe { buf[cursor.body_at..body_end] }
	}
	return consumed
}

// chunk_feed decodes as much of the body as the buffer holds and returns the decoder
// it stopped at: the body ended when the stage is `done`. A decoder that is not
// `done` is not a failure, the caller reads more and calls it again. Every malformed
// shape is an `HttpError`, so the connection loop can answer it with the status it
// names.
//
// The decoder is passed and returned by value, so a caller that keeps it in a local
// of its own never hands out a pointer to it.
fn chunk_feed(decoder Chunked, buf []u8, limits vix.Limits) !Chunked {
	mut c := decoder
	for {
		match c.stage {
			.size {
				nl := find_byte(buf, c.scanned, buf.len, `\n`)
				if nl < 0 {
					c.scanned = buf.len
					return c
				}
				if nl == c.line || buf[nl - 1] != `\r` {
					return bad_request('a chunk size line does not end with a CRLF')
				}
				size := parse_chunk_size(buf[c.line..nl - 1])!
				c.read = nl + 1
				c.line = c.read
				c.scanned = c.read
				if size == 0 {
					c.stage = .trailer
					continue
				}
				if err := limits.check_body_size(i64(c.write - c.start) + size) {
					return err
				}
				c.left = int(size)
				c.stage = .data
			}
			.data {
				avail := buf.len - c.read
				if avail <= 0 {
					return c
				}
				n := if c.left < avail { c.left } else { avail }
				if c.write != c.read {
					unsafe { vmemmove(&u8(buf.data) + c.write, &u8(buf.data) + c.read, n) }
				}
				c.write += n
				c.read += n
				c.left -= n
				if c.left > 0 {
					return c
				}
				c.stage = .data_end
			}
			.data_end {
				if c.read + 1 >= buf.len {
					return c
				}
				if buf[c.read] != `\r` || buf[c.read + 1] != `\n` {
					return bad_request('a chunk payload does not end with a CRLF')
				}
				c.read += 2
				c.line = c.read
				c.scanned = c.read
				c.stage = .size
			}
			.trailer {
				nl := find_byte(buf, c.scanned, buf.len, `\n`)
				if nl < 0 {
					c.scanned = buf.len
					return c
				}
				if nl == c.line || buf[nl - 1] != `\r` {
					return bad_request('a chunk trailer does not end with a CRLF')
				}
				empty := nl - 1 == c.line
				if !empty {
					c.count++
					c.size += nl + 1 - c.line
					if err := limits.check_headers(c.count, c.size) {
						return err
					}
				}
				c.read = nl + 1
				c.line = c.read
				c.scanned = c.read
				if empty {
					c.stage = .done
					return c
				}
			}
			.done {
				return c
			}
		}
	}
}

// parse_chunk_size reads the size field of a chunk size line: hexadecimal digits,
// then optionally a chunk extension after a semicolon, which no handler sees and
// which is skipped. A size above `max_length` is refused rather than wrapped.
@[direct_array_access]
fn parse_chunk_size(line []u8) !i64 {
	mut size := i64(0)
	mut digits := 0
	mut at := 0
	for at < line.len {
		digit := url.hex_val(line[at])
		if digit == 255 {
			break
		}
		if size > max_length / 16 || (size == max_length / 16 && i64(digit) > max_length % 16) {
			return bad_request('a chunk size overflows')
		}
		size = size * 16 + i64(digit)
		digits++
		at++
	}
	if digits == 0 {
		return bad_request('a chunk size line has no digits')
	}
	if at < line.len && line[at] != `;` {
		return bad_request('a chunk size line has junk after the size')
	}
	return size
}

// bad_request is the 400 every malformed shape of the request produces.
@[inline]
fn bad_request(message string) vix.HttpError {
	return vix.fail(
		status:  400
		code:    'bad_request'
		message: message
	)
}
