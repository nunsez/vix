module vix

import io

const form_boundary = 'vixFormBoundary'

// form_request builds a request whose body is a form with `content_type`.
fn form_request(content_type string, body []u8) &RawRequest {
	headers := if content_type == '' {
		[]u8{}
	} else {
		'Content-Type: ${content_type}\r\n'.bytes()
	}
	return &RawRequest{
		method:  'POST'.bytes()
		path:    '/'.bytes()
		headers: headers
		source:  BodySource(Buffered{
			data: body
		})
	}
}

// form_ctx wraps a request in a context the test can call `form()` on.
fn form_ctx(content_type string, body string) &Ctx {
	return &Ctx{
		req: Request{
			raw: form_request(content_type, body.bytes())
		}
	}
}

// form_multipart_body is a field and an upload, written as the wire format so the
// test reads what a client sends.
fn form_multipart_body() string {
	return '--${form_boundary}\r\n' +
		'Content-Disposition: form-data; name="title"\r\n' +
		'\r\n' +
		'hello\r\n' +
		'--${form_boundary}\r\n' +
		'Content-Disposition: form-data; name="image"; filename="a.png"\r\n' +
		'Content-Type: image/png\r\n' +
		'\r\n' +
		'png bytes\r\n' +
		'--${form_boundary}--\r\n'
}

fn test_form_reads_urlencoded_fields() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada+lovelace&empty=&flag')
	form := c.req.form()!
	assert form.value('name') or { panic('name is missing') } == 'ada lovelace'
	assert form.value('empty') or { panic('empty is missing') } == ''
	assert form.value('flag') or { panic('flag is missing') } == ''
	assert form.value('missing') == none
	assert form.has('name')
	assert !form.has('missing')
	assert form.files.len == 0
}

fn test_form_accepts_a_case_insensitive_media_type() {
	mut c := form_ctx('Application/X-WWW-Form-Urlencoded; charset=UTF-8', 'name=ada')
	form := c.req.form()!
	assert form.value('name') or { panic('name is missing') } == 'ada'
}

fn test_form_decodes_escapes_and_keeps_a_malformed_one_literal() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'a=%2F&b=%zz&c=%00')
	form := c.req.form()!
	assert form.value('a') or { panic('a is missing') } == '/'
	assert form.value('b') or { panic('b is missing') } == '%zz'
	assert form.value('c') or { panic('c is missing') } == '\x00'
}

fn test_form_reads_multipart_fields_and_files() {
	mut c := form_ctx('multipart/form-data; boundary=${form_boundary}', form_multipart_body())
	form := c.req.form()!
	assert form.value('title') or { panic('title is missing') } == 'hello'
	assert form.file('title') == none
	image := form.file('image') or { panic('image is missing') }
	assert image.file_name == 'a.png'
	assert image.content_type == 'image/png'
	assert image.data.bytestr() == 'png bytes'
	assert form.files.len == 1
}

fn test_form_is_parsed_once_and_cached() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada')
	first := c.req.form()!
	assert first.value('name') or { panic('name is missing') } == 'ada'
	// The body is already consumed; the cache is what makes the second call work.
	second := c.req.form()!
	assert second.value('name') or { panic('name is missing on the cached form') } == 'ada'
	assert !isnil(c.req.form_ptr)
}

fn test_form_accepts_a_streamed_urlencoded_body() {
	mut c := &Ctx{
		req: Request{
			raw: form_request('application/x-www-form-urlencoded', []u8{})
		}
	}
	body := 'name=ada+lovelace'.bytes()
	c.req.raw.source = BodySource(Streaming{
		reader: io.Reader(&SliceReader{
			data: body
		})
		length: body.len
	})
	form := c.req.form()!
	assert form.value('name') or { panic('name is missing') } == 'ada lovelace'
}

fn test_form_with_no_body_is_empty() {
	mut c := form_ctx('', '')
	form := c.req.form()!
	assert form.fields.len == 0
	assert form.files.len == 0
	assert form.value('name') == none
}

fn test_form_refuses_a_non_form_body() {
	mut c := form_ctx('application/json', '{"name":"ada"}')
	c.req.form() or {
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
		return
	}
	assert false, 'a JSON body must not parse as a form'
}

fn test_form_reports_a_body_read_by_another_accessor() {
	mut c := form_ctx('multipart/form-data; boundary=${form_boundary}', form_multipart_body())
	c.req.multipart()!
	c.req.form() or {
		assert err is HttpError
		assert err.status == 500
		assert err.code == 'body_consumed'
		return
	}
	assert false, 'a form must not re-read a consumed multipart body'
}

fn test_form_value_distinguishes_absent_and_empty() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada&empty=&flag')
	assert c.req.form_value('name')!.value or { panic('name is missing') } == 'ada'
	assert c.req.form_value('empty')!.value or { panic('empty is missing') } == ''
	assert c.req.form_value('flag')!.value or { panic('flag is missing') } == ''
	assert c.req.form_value('missing')!.value == none
}

fn test_form_value_decodes_the_name_and_the_value() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'user%5Bemail%5D=ada%40example.com&a+b=c+d')
	assert c.req.form_value('user[email]')!.value or { panic('missing') } == 'ada@example.com'
	assert c.req.form_value('a b')!.value or { panic('missing') } == 'c d'
}

fn test_form_value_returns_the_first_duplicate() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'a=1&a=2')
	assert c.req.form_value('a')!.value or { panic('missing') } == '1'
}

fn test_form_value_keeps_a_malformed_escape_literal() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'b=%zz')
	assert c.req.form_value('b')!.value or { panic('missing') } == '%zz'
}

fn test_form_value_then_form_reads_the_cached_body() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada&role=admin')
	assert c.req.form_value('name')!.value or { panic('missing') } == 'ada'
	form := c.req.form()!
	assert form.value('role') or { panic('role is missing') } == 'admin'
}

fn test_form_value_uses_the_cached_form() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada')
	_ := c.req.form()!
	assert c.req.form_value('name')!.value or { panic('missing') } == 'ada'
}

fn test_form_value_reads_a_multipart_field() {
	mut c := form_ctx('multipart/form-data; boundary=${form_boundary}', form_multipart_body())
	assert c.req.form_value('title')!.value or { panic('title is missing') } == 'hello'
	assert c.req.form_value('image')!.value == none
}

fn test_form_str_is_the_permissive_string_read() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada+lovelace&empty=&plus=a%2Bb')
	assert c.req.form_str('name')! == 'ada lovelace'
	assert c.req.form_str('plus')! == 'a+b'
	assert c.req.form_str('empty')! == ''
	assert c.req.form_str('missing')! == ''
	mut bad := form_ctx('application/json', '{"name":"ada"}')
	bad.req.form_str('name') or {
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
		return
	}
	assert false, 'a JSON body must not parse as a form'
}

fn test_form_value_with_no_body_is_absent() {
	mut c := form_ctx('', '')
	assert c.req.form_value('name')!.value == none
}

fn test_form_value_refuses_a_non_form_body() {
	mut c := form_ctx('application/json', '{"name":"ada"}')
	c.req.form_value('name') or {
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
		return
	}
	assert false, 'a JSON body must not parse as a form'
}

fn test_form_i32_parses_strictly() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'n=42&neg=-7&bad=2abc&empty=&over=2147483648')
	assert c.req.form_i32('n')! == 42
	assert c.req.form_i32('neg')! == -7
	mut failed := false
	c.req.form_i32('bad') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
	}
	assert failed, 'a malformed int must be an error'
	failed = false
	c.req.form_i32('over') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
	}
	assert failed, 'an overflowing int must be an error'
	failed = false
	c.req.form_i32('empty') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
	}
	assert failed, 'an empty int must be an error'
	failed = false
	c.req.form_i32('missing') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
	}
	assert failed, 'a missing int must be an error'
}

fn test_form_i64_parses_strictly() {
	mut c := form_ctx('application/x-www-form-urlencoded',
		'big=9223372036854775807&over=9223372036854775808&min=-9223372036854775808&under=-9223372036854775809')
	assert c.req.form_i64('big')! == i64(9223372036854775807)
	assert c.req.form_i64('min')! == i64(-9223372036854775808)
	for key in ['over', 'under'] {
		mut failed := false
		c.req.form_i64(key) or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_form'
		}
		assert failed, '${key} must be rejected'
	}
}

fn test_form_u32_u64_parse_strictly() {
	mut c := form_ctx('application/x-www-form-urlencoded',
		'n=42&max32=4294967295&over32=4294967296&max64=18446744073709551615&over64=18446744073709551616&neg=-1&encoded=%2531')
	assert c.req.form_u32('n')! == 42
	assert c.req.form_u32('max32')! == u32(4294967295)
	assert c.req.form_u64('max64')! == u64(18446744073709551615)
	for key in ['over32', 'neg', 'encoded'] {
		mut failed := false
		c.req.form_u32(key) or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_form'
		}
		assert failed, '${key} must be rejected as u32'
	}
	for key in ['over64', 'neg', 'encoded'] {
		mut failed := false
		c.req.form_u64(key) or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_form'
		}
		assert failed, '${key} must be rejected as u64'
	}
}

fn test_form_f32_f64_parse_strictly() {
	mut c := form_ctx('application/x-www-form-urlencoded',
		'x=1.5&neg=-2.5e3&bad=1.2x&underscore=1_0.5&over=1e39&empty=&nan=nan&inf=inf')
	assert c.req.form_f64('x')! == 1.5
	assert c.req.form_f64('neg')! == -2500.0
	assert c.req.form_f32('x')! == f32(1.5)
	for key in ['bad', 'underscore', 'empty', 'missing', 'nan', 'inf'] {
		mut failed := false
		c.req.form_f64(key) or {
			failed = true
			assert err is HttpError
			assert err.status == 400
			assert err.code == 'invalid_form'
		}
		assert failed, '${key} must be rejected as f64'
	}
	mut failed := false
	c.req.form_f32('over') or {
		failed = true
		assert err is HttpError
		assert err.status == 400
		assert err.code == 'invalid_form'
	}
	assert failed, '1e39 must be rejected as f32'
}

fn test_form_value_matches_the_whole_name() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name2=other&name=ada')
	assert c.req.form_value('name')!.value or { panic('missing') } == 'ada'
	assert c.req.form_value('name2')!.value or { panic('missing') } == 'other'
	assert c.req.form_value('nam')!.value == none
}

fn test_form_value_keeps_an_equals_sign_in_the_value() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'q=a=b')
	assert c.req.form_value('q')!.value or { panic('missing') } == 'a=b'
}

fn test_form_value_leaves_the_body_readable() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada')
	assert c.req.form_value('name')!.value or { panic('missing') } == 'ada'
	assert c.req.body_str()! == 'name=ada'
}

fn test_form_value_scans_a_cached_body() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada')
	_ := c.req.body_str()!
	assert c.req.form_value('name')!.value or { panic('missing') } == 'ada'
}

fn test_form_value_reports_a_consumed_body() {
	mut c := form_ctx('application/x-www-form-urlencoded', 'name=ada')
	c.req.body_reader()!
	c.req.form_value('name') or {
		assert err is HttpError
		assert err.code == 'body_consumed'
		return
	}
	assert false, 'a consumed body must not be scanned'
}

fn test_form_value_accepts_a_streamed_urlencoded_body() {
	mut c := &Ctx{
		req: Request{
			raw: form_request('application/x-www-form-urlencoded', []u8{})
		}
	}
	body := 'name=ada+lovelace'.bytes()
	c.req.raw.source = BodySource(Streaming{
		reader: io.Reader(&SliceReader{
			data: body
		})
		length: body.len
	})
	assert c.req.form_value('name')!.value or { panic('name is missing') } == 'ada lovelace'
}

fn test_form_value_reads_an_empty_multipart_field() {
	body := '--${form_boundary}\r\n' + 'Content-Disposition: form-data; name="empty"\r\n' +
		'\r\n' + '\r\n' + '--${form_boundary}--\r\n'
	mut c := form_ctx('multipart/form-data; boundary=${form_boundary}', body)
	assert c.req.form_value('empty')!.value or { panic('empty is missing') } == ''
}
