module vix

import vix.internal.bytes as vbytes

// Header parsing primitives: they work on raw bytes and know nothing about
// `Ctx`, so they can be tested without building a request. The file also owns
// `HeaderName`, the naming table of the header API.

// HeaderName is a header name the API spells out. It exists so a hand-written
// name is checked by the compiler and written in its canonical spelling;
// `header_custom` and `raw_header` take arbitrary names as strings.
pub enum HeaderName {
	accept
	accept_encoding
	accept_ranges
	access_control_allow_credentials
	access_control_allow_headers
	access_control_allow_methods
	access_control_allow_origin
	access_control_expose_headers
	access_control_max_age
	access_control_request_headers
	access_control_request_method
	age
	allow
	authorization
	cache_control
	connection
	content_disposition
	content_encoding
	content_length
	content_range
	content_security_policy
	content_type
	cookie
	date
	etag
	expect
	host
	if_match
	if_modified_since
	if_none_match
	if_range
	last_modified
	location
	origin
	permissions_policy
	pragma
	range
	referer
	referrer_policy
	retry_after
	sec_websocket_accept
	sec_websocket_key
	sec_websocket_protocol
	sec_websocket_version
	set_cookie
	strict_transport_security
	te
	trailer
	transfer_encoding
	upgrade
	user_agent
	vary
	www_authenticate
	x_content_type_options
	x_frame_options
}

// str returns the canonical spelling of the header name, which is what goes on
// the wire: `etag` → `ETag`, `www_authenticate` → `WWW-Authenticate`.
pub fn (h HeaderName) str() string {
	return match h {
		.accept { 'Accept' }
		.accept_encoding { 'Accept-Encoding' }
		.accept_ranges { 'Accept-Ranges' }
		.access_control_allow_credentials { 'Access-Control-Allow-Credentials' }
		.access_control_allow_headers { 'Access-Control-Allow-Headers' }
		.access_control_allow_methods { 'Access-Control-Allow-Methods' }
		.access_control_allow_origin { 'Access-Control-Allow-Origin' }
		.access_control_expose_headers { 'Access-Control-Expose-Headers' }
		.access_control_max_age { 'Access-Control-Max-Age' }
		.access_control_request_headers { 'Access-Control-Request-Headers' }
		.access_control_request_method { 'Access-Control-Request-Method' }
		.age { 'Age' }
		.allow { 'Allow' }
		.authorization { 'Authorization' }
		.cache_control { 'Cache-Control' }
		.connection { 'Connection' }
		.content_disposition { 'Content-Disposition' }
		.content_encoding { 'Content-Encoding' }
		.content_length { 'Content-Length' }
		.content_range { 'Content-Range' }
		.content_security_policy { 'Content-Security-Policy' }
		.content_type { 'Content-Type' }
		.cookie { 'Cookie' }
		.date { 'Date' }
		.etag { 'ETag' }
		.expect { 'Expect' }
		.host { 'Host' }
		.if_match { 'If-Match' }
		.if_modified_since { 'If-Modified-Since' }
		.if_none_match { 'If-None-Match' }
		.if_range { 'If-Range' }
		.last_modified { 'Last-Modified' }
		.location { 'Location' }
		.origin { 'Origin' }
		.permissions_policy { 'Permissions-Policy' }
		.pragma { 'Pragma' }
		.range { 'Range' }
		.referer { 'Referer' }
		.referrer_policy { 'Referrer-Policy' }
		.retry_after { 'Retry-After' }
		.sec_websocket_accept { 'Sec-WebSocket-Accept' }
		.sec_websocket_key { 'Sec-WebSocket-Key' }
		.sec_websocket_protocol { 'Sec-WebSocket-Protocol' }
		.sec_websocket_version { 'Sec-WebSocket-Version' }
		.set_cookie { 'Set-Cookie' }
		.strict_transport_security { 'Strict-Transport-Security' }
		.te { 'TE' }
		.trailer { 'Trailer' }
		.transfer_encoding { 'Transfer-Encoding' }
		.upgrade { 'Upgrade' }
		.user_agent { 'User-Agent' }
		.vary { 'Vary' }
		.www_authenticate { 'WWW-Authenticate' }
		.x_content_type_options { 'X-Content-Type-Options' }
		.x_frame_options { 'X-Frame-Options' }
	}
}

// HeaderLine is one `Name: value` line of a raw header block: the bounds of
// the key and of the value, and the offset of the next line.
struct HeaderLine {
	key_start   int
	key_end     int
	value_start int
	value_end   int
	next        int
}

// next_header_line parses the first well-formed `Name: value` line at or after
// `start`. A trailing `\r` is dropped, leading and trailing spaces and tabs of
// the value are skipped, and a line without a colon or with an empty name is
// skipped.
@[direct_array_access]
fn next_header_line(raw []u8, start int) ?HeaderLine {
	mut i := start
	for i < raw.len {
		mut end := i
		for end < raw.len && raw[end] != `\n` {
			end++
		}
		mut line_end := end
		if line_end > i && raw[line_end - 1] == `\r` {
			line_end--
		}
		if line_end > i {
			mut colon := i
			for colon < line_end && raw[colon] != `:` {
				colon++
			}
			if colon > i && colon < line_end {
				mut vstart := colon + 1
				for vstart < line_end && (raw[vstart] == ` ` || raw[vstart] == `\t`) {
					vstart++
				}
				mut vend := line_end
				for vend > vstart && (raw[vend - 1] == ` ` || raw[vend - 1] == `\t`) {
					vend--
				}
				return HeaderLine{
					key_start:   i
					key_end:     colon
					value_start: vstart
					value_end:   vend
					next:        end + 1
				}
			}
		}
		i = end + 1
	}
	return none
}

// fold_eq compares raw ASCII header-name bytes with a name case-insensitively,
// allocating nothing. Only `A`–`Z` are folded; header names are ASCII tokens.
fn fold_eq(raw []u8, name string) bool {
	return vbytes.equal_fold(raw, name)
}

// split_headers appends one `HeaderKV` per `Name: value` line of a raw header
// block. Keys and values are copied.
fn split_headers(raw []u8, mut out []HeaderKV) {
	mut i := 0
	for i < raw.len {
		line := next_header_line(raw, i) or { break }
		out << HeaderKV{
			key:   raw[line.key_start..line.key_end].bytestr()
			value: raw[line.value_start..line.value_end].bytestr()
		}
		i = line.next
	}
}

// find_raw_header returns the value of the first header matching `name`, as a
// slice into `raw`: no copy, no materialization. Matching is ASCII
// case-insensitive; the returned slice is valid only as long as `raw` is.
@[direct_array_access]
fn find_raw_header(raw []u8, name string) ?[]u8 {
	mut i := 0
	for i < raw.len {
		line := next_header_line(raw, i) or { break }
		if fold_eq(raw[line.key_start..line.key_end], name) {
			return raw[line.value_start..line.value_end]
		}
		i = line.next
	}
	return none
}

// request_header returns the first value of a header in a raw header block,
// matched case-insensitively, or `''` when the header is absent. It copies the
// value, so the result outlives the request buffer and can cross a module
// boundary safely; a repeated header yields the first value.
pub fn request_header(raw []u8, name string) string {
	value := find_raw_header(raw, name) or { return '' }
	return value.bytestr()
}

// find_cookie returns the value of a cookie in a raw `Cookie` header value
// (`a=1; b=2`). Spaces and tabs around the name and the value are trimmed, the
// value is not percent-decoded, and the first match wins.
// find_cookie returns the value of a cookie in a borrowed `Cookie` header
// value. The result is a view into `raw`; the caller copies it when it must
// outlive the header block.
@[direct_array_access]
fn find_cookie_bytes(raw []u8, name string) ?[]u8 {
	mut i := 0
	for i < raw.len {
		start := i
		mut eq := -1
		for i < raw.len && raw[i] != `;` {
			if raw[i] == `=` && eq < 0 {
				eq = i
			}
			i++
		}
		key_end := if eq < 0 { i } else { eq }
		mut kstart := start
		for kstart < key_end && (raw[kstart] == ` ` || raw[kstart] == `\t`) {
			kstart++
		}
		mut kend := key_end
		for kend > kstart && (raw[kend - 1] == ` ` || raw[kend - 1] == `\t`) {
			kend--
		}
		if vbytes.equal(raw[kstart..kend], name) {
			if eq < 0 {
				return none
			}
			mut vstart := eq + 1
			for vstart < i && (raw[vstart] == ` ` || raw[vstart] == `\t`) {
				vstart++
			}
			mut vend := i
			for vend > vstart && (raw[vend - 1] == ` ` || raw[vend - 1] == `\t`) {
				vend--
			}
			return raw[vstart..vend]
		}
		if i < raw.len {
			i++
		}
	}
	return none
}
