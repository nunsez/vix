module main

import os
import vix.test

const boundary = 'vix-upload-test-boundary'

// multipart builds the form body the browser would send for the example's route.
fn multipart(include_file bool) string {
	mut body := '--${boundary}\r\n'
	body += 'Content-Disposition: form-data; name="title"\r\n\r\nhello\r\n'
	if include_file {
		body += '--${boundary}\r\n'
		body += 'Content-Disposition: form-data; name="file"; filename="greeting.txt"\r\n'
		body += 'Content-Type: text/plain\r\n\r\nhello world\r\n'
	}
	body += '--${boundary}--\r\n'
	return body
}

fn upload_dir() string {
	return os.join_path(os.temp_dir(), 'vix-upload-test-${os.getpid()}')
}

fn test_upload_saves_the_file_and_reports_its_size() {
	dir := upload_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := test.new(build(dir)!)
	r := c.header(.content_type, 'multipart/form-data; boundary=${boundary}')
		.body(multipart(true).bytes())
		.post('/upload')
	assert r.status() == 200, r.text()
	uploaded := r.json[Uploaded]()!
	assert uploaded.title == 'hello', uploaded.title
	assert uploaded.size == 11, '${uploaded.size}'
	assert os.read_file(uploaded.path)! == 'hello world', uploaded.path
}

fn test_a_form_without_a_file_is_a_400() {
	dir := upload_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	mut c := test.new(build(dir)!)
	r := c.header(.accept, 'application/problem+json')
		.header(.content_type, 'multipart/form-data; boundary=${boundary}')
		.body(multipart(false).bytes())
		.post('/upload')
	assert r.status() == 400, r.text()
	assert r.text().contains('missing_file'), r.text()
}
