module assets

import compress.gzip
import compress.zstd
import os
import vix
import vix.test

// StaticState is the application struct the static tests hand to `vix.new`. The
// mount needs an application to run in and nothing else, so it is empty.
struct StaticState {}

// fixture_root is the directory every test serves from. It is rebuilt on each
// call, so a test never depends on another test's leftovers.
const fixture_root = 'vix_static_fixture'

// outside_root holds a file the served directory must not reach.
const outside_root = 'vix_static_outside'

// fixture creates the directory tree the tests serve and returns its path. The
// files cover a plain text file, a directory with an index, a compressible asset,
// an opaque binary and a file without an extension. The directory is wiped first, so a
// sidecar or a late file one test wrote cannot reach the next one.
fn fixture() string {
	dir := os.join_path(os.temp_dir(), fixture_root)
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'sub')) or { panic(err) }
	os.write_file(os.join_path(dir, 'hello.txt'), 'hello') or { panic(err) }
	os.write_file(os.join_path(dir, 'sub', 'index.html'), '<h1>index</h1>') or { panic(err) }
	os.write_file(os.join_path(dir, 'logo.png'), '\x89PNG\r\n\x1a\n') or { panic(err) }
	os.write_file(os.join_path(dir, 'noext'), 'opaque') or { panic(err) }
	os.write_file(os.join_path(dir, 'big.css'), 'body { margin: 0 }\n'.repeat(40)) or {
		panic(err)
	}
	outside := os.join_path(os.temp_dir(), outside_root)
	os.mkdir_all(outside) or { panic(err) }
	os.write_file(os.join_path(outside, 'secret.txt'), 'top secret') or { panic(err) }
	return dir
}

// body_path returns the path of a `File` body, or `''` for any other variant. A
// whole file stays a `File` body, so a test asserts on the path instead of on
// bytes the in-process client never reads.
fn body_path(r &test.TestResponse) string {
	body := r.raw().body
	return match body {
		vix.File { body.path }
		else { '' }
	}
}

// static_app builds an application with a static mount at `prefix`, so a test
// drives the routes the binary serves.
fn static_app(prefix string, opts StaticOpts) !&vix.App {
	app := vix.new(&StaticState{})
	app.routes(fn [prefix, opts] (mut r vix.Router) ! {
		mount(mut r, prefix, opts)!
	})!
	return app
}

fn test_a_file_is_served_with_its_validators() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.get('/hello.txt')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert body_path(r).ends_with('hello.txt'), 'expected the file body, got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/plain; charset=utf-8', 'expected text/plain, got "${r.header(.content_type)}"'
	assert r.header(.etag) != '', 'expected an ETag'
	assert r.header(.last_modified) != '', 'expected a Last-Modified'
}

fn test_if_none_match_answers_304() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	etag := client.get('/hello.txt').header(.etag)
	r := client.header(.if_none_match, etag).get('/hello.txt')
	assert r.status() == 304, 'expected 304, got ${r.status()}'
	assert r.text() == '', 'a 304 carries no body'
	assert r.header(.etag) == etag, 'a 304 repeats the validator'
	star := client.header(.if_none_match, '*').get('/hello.txt')
	assert star.status() == 304, 'a wildcard matches any representation, got ${star.status()}'
}

fn test_if_none_match_wins_over_if_modified_since() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	modified := client.get('/hello.txt').header(.last_modified)
	r := client.header(.if_none_match, '"stale"').header(.if_modified_since, modified).get('/hello.txt')
	assert r.status() == 200, 'a present tag overrides the date, got ${r.status()}'
}

fn test_a_weak_tag_matches_the_strong_form() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	etag := client.get('/hello.txt').header(.etag)
	strong := etag[2..]
	r := client.header(.if_none_match, strong).get('/hello.txt')
	assert r.status() == 304, 'expected 304, got ${r.status()}'
}

fn test_if_modified_since_answers_304() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	modified := client.get('/hello.txt').header(.last_modified)
	r := client.header(.if_modified_since, modified).get('/hello.txt')
	assert r.status() == 304, 'expected 304, got ${r.status()}'
}

fn test_a_head_request_is_answered_with_the_validators() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.head('/hello.txt')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.etag) != '', 'a HEAD carries the same validators as the GET'
	assert r.header(.last_modified) != '', 'a HEAD carries a Last-Modified'
}

fn test_a_directory_serves_its_index() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.get('/sub/')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert body_path(r).ends_with('sub/index.html'), 'got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/html; charset=utf-8', 'got "${r.header(.content_type)}"'
}

fn test_a_range_is_left_to_the_adapter() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.header(.range, 'bytes=1-3').get('/hello.txt')
	// The mount answers with the file itself and no status of its own; the adapter
	// owns the framing and turns this into a 206, so the wire half lives in
	// adapter/fast/fast_test.v where `write_file` is tested.
	assert r.status() == 200, 'the mount must not answer the range itself, got ${r.status()}'
	assert body_path(r).ends_with('hello.txt'), 'the body must stay a File, got "${body_path(r)}"'
}

fn test_a_range_request_is_never_compressed() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.header(.range, 'bytes=0-').header(.accept_encoding, 'gzip').get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == '', 'a range is resolved on the identity body'
	assert body_path(r).ends_with('big.css'), 'the body must stay a File, got "${body_path(r)}"'
}

fn test_a_directory_without_a_trailing_slash_redirects() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.get('/sub')
	assert r.status() == 301, 'expected 301, got ${r.status()}'
	assert r.header(.location) == '/sub/', 'got "${r.header(.location)}"'
	index := client.get('/sub/')
	assert index.status() == 200, 'the target must serve the index'
}

fn test_a_directory_without_an_index_is_not_found() {
	dir := fixture()
	app := static_app('', root: dir, index: '')!
	mut client := test.new(app)
	r := client.get('/sub/')
	assert r.status() == 404, 'expected 404, got ${r.status()}'
}

fn test_an_unknown_extension_is_octet_stream() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	noext := client.get('/noext')
	assert noext.header(.content_type) == 'application/octet-stream'
	logo := client.get('/logo.png')
	assert logo.header(.content_type) == 'image/png'
}

fn test_the_prefix_is_stripped_before_the_lookup() {
	dir := fixture()
	app := static_app('/assets', root: dir)!
	mut client := test.new(app)
	r := client.get('/assets/hello.txt')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert body_path(r).ends_with('hello.txt'), 'got "${body_path(r)}"'
	bare := client.get('/hello.txt')
	assert bare.status() == 404, 'the bare path is not served'
	bare_prefix := client.get('/assets')
	assert bare_prefix.status() == 404, 'the bare prefix is not served'
}

fn test_a_missing_file_falls_through() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	missing := client.get('/nope.txt')
	assert missing.status() == 404
	post := client.post('/hello.txt')
	assert post.status() == 405, 'the catch-all registers GET, so a POST is a 405'
}

fn test_a_traversal_attempt_is_refused() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	for target in ['/../${outside_root}/secret.txt', '/%2e%2e/${outside_root}/secret.txt',
		'/..%2f${outside_root}%2fsecret.txt', '/sub/..%2f..%2f${outside_root}%2fsecret.txt',
		'/hello.txt%00.png', '/hello%2', '/a\\..\\${outside_root}\\secret.txt'] {
		r := client.get(target)
		assert r.status() == 404, '${target}: expected 404, got ${r.status()}'
	}
}

fn test_a_symlink_out_of_the_root_is_refused() {
	$if windows {
		return
	}
	dir := fixture()
	outside := os.join_path(os.temp_dir(), outside_root)
	link := os.join_path(dir, 'link.txt')
	os.rm(link) or {}
	os.symlink(os.join_path(outside, 'secret.txt'), link) or { panic(err) }
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.get('/link.txt')
	assert r.status() == 404, 'a symlink out of the root must not be served, got ${r.status()}'
	assert r.text() != 'top secret', 'the target must not leak'
}

fn test_gzip_is_used_when_the_client_asks_for_it() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == 'gzip', 'expected a gzip body'
	assert r.header(.vary) == 'Accept-Encoding', 'a compressed answer varies on encoding'
	plain := os.read_file(os.join_path(dir, 'big.css'))!
	assert gzip.decompress(r.body())!.bytestr() == plain, 'the body must decompress to the file'
	assert r.body().len < plain.len, 'a compressed body is smaller'
}

fn test_a_client_without_gzip_gets_the_file() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == '', 'no encoding was asked for'
	assert r.raw().body is vix.File, 'an uncompressed whole file stays a File body'
}

fn test_gzip_quality_zero_refuses_the_encoding() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip;q=0').get('/big.css')
	assert r.header(.content_encoding) == '', 'q=0 must not be compressed'
}

fn test_gzip_is_off_by_default() {
	dir := fixture()
	app := static_app('', root: dir)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/big.css')
	assert r.header(.content_encoding) == '', 'compression is opt-in'
	assert r.header(.vary) == '', 'an uncompressed mount does not vary'
}

fn test_a_missing_root_is_a_startup_error() {
	if _ := handler('', StaticOpts{ root: '' }, static_not_found) {
		assert false, 'an empty root must be an error'
	}
	if _ := handler('', StaticOpts{ root: os.join_path(os.temp_dir(), 'vix_no_such_dir') }, static_not_found) {
		assert false, 'a missing root must be an error'
	}
	if _ := handler('assets', StaticOpts{ root: os.temp_dir() }, static_not_found) {
		assert false, 'a prefix without a leading slash must be an error'
	}
}

fn test_a_handler_answers_a_missing_file_with_the_fallback() {
	dir := fixture()
	app := vix.new(&StaticState{})
	app.routes(fn [dir] (mut r vix.Router) ! {
		h := handler('', StaticOpts{ root: dir }, fn (mut c vix.Ctx) ! {
			c.resp.text('spa')
		})!
		r.get('/{*path}', h)!
		r.head('/{*path}', h)!
	})!
	mut client := test.new(app)
	served := client.get('/hello.txt')
	assert served.status() == 200, 'expected the file, got ${served.status()}'
	assert body_path(served).ends_with('hello.txt'), 'got "${body_path(served)}"'
	fallback := client.get('/client/route')
	assert fallback.status() == 200, 'expected the fallback, got ${fallback.status()}'
	assert fallback.text() == 'spa', 'got "${fallback.text()}"'
}

fn test_a_literal_route_wins_over_a_root_mount() {
	dir := fixture()
	app := vix.new(&StaticState{})
	app.routes(fn [dir] (mut r vix.Router) ! {
		mount(mut r, '', StaticOpts{ root: dir })!
		r.get('/hello.txt', fn (mut c vix.Ctx) ! {
			c.resp.text('route')
		})!
	})!
	mut client := test.new(app)
	r := client.get('/hello.txt')
	assert r.text() == 'route', 'a literal route wins over the wildcard, got "${r.text()}"'
}

fn test_mount_indexes_by_default() {
	dir := fixture()
	app := static_app('', root: dir)!
	os.write_file(os.join_path(dir, 'late.txt'), 'late') or { panic(err) }
	mut client := test.new(app)
	r := client.get('/late.txt')
	assert r.status() == 404, 'a mount indexes by default, got ${r.status()}'
}

fn test_a_handler_stays_live_by_default() {
	dir := fixture()
	app := vix.new(&StaticState{})
	app.routes(fn [dir] (mut r vix.Router) ! {
		h := handler('', StaticOpts{ root: dir }, static_not_found)!
		r.get('/{*path}', h)!
	})!
	os.write_file(os.join_path(dir, 'late.txt'), 'late') or { panic(err) }
	mut client := test.new(app)
	r := client.get('/late.txt')
	assert r.status() == 200, 'a handler stays live, got ${r.status()}'
}

// serve_file_app builds an application with one route that answers through
// serve_file, so the helper is exercised the way a handler calls it.
fn serve_file_app(path string, max_age int) !&vix.App {
	app := vix.new(&StaticState{})
	app.routes(fn [path, max_age] (mut r vix.Router) ! {
		r.get('/file', fn [path, max_age] (mut c vix.Ctx) ! {
			serve_file(mut c, path, max_age: max_age)!
		})!
	})!
	return app
}

fn test_serve_file_writes_the_validators() {
	dir := fixture()
	app := serve_file_app(os.join_path(dir, 'hello.txt'), 0)!
	mut client := test.new(app)
	r := client.get('/file')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert body_path(r).ends_with('hello.txt'), 'expected the file body, got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/plain; charset=utf-8', 'got "${r.header(.content_type)}"'
	assert r.header(.etag) != '', 'expected an ETag'
	assert r.header(.last_modified) != '', 'expected a Last-Modified'
	assert r.header(.cache_control) == '', 'a zero max_age writes no Cache-Control, got "${r.header(.cache_control)}"'
}

fn test_serve_file_max_age_sets_the_cache_header() {
	dir := fixture()
	app := serve_file_app(os.join_path(dir, 'hello.txt'), 60)!
	mut client := test.new(app)
	r := client.get('/file')
	assert r.header(.cache_control) == 'public, max-age=60', 'got "${r.header(.cache_control)}"'
}

fn test_serve_file_answers_304_for_a_matching_validator() {
	dir := fixture()
	app := serve_file_app(os.join_path(dir, 'hello.txt'), 0)!
	mut client := test.new(app)
	first := client.get('/file')
	etag := first.header(.etag)
	tagged := client.header(.if_none_match, etag).get('/file')
	assert tagged.status() == 304, 'expected 304 for a matching tag, got ${tagged.status()}'
	assert tagged.text() == '', 'a 304 carries no body'
	assert tagged.header(.etag) == etag, 'a 304 repeats the validator'
	dated := client.header(.if_modified_since, first.header(.last_modified)).get('/file')
	assert dated.status() == 304, 'expected 304 for a matching date, got ${dated.status()}'
}

fn test_serve_file_rejects_a_missing_file() {
	dir := fixture()
	app := serve_file_app(os.join_path(dir, 'nope.txt'), 0)!
	mut client := test.new(app)
	r := client.get('/file')
	assert r.status() == 500, 'a missing file is a handler error, got ${r.status()}'
}

fn test_serve_file_rejects_a_directory() {
	dir := fixture()
	app := serve_file_app(dir, 0)!
	mut client := test.new(app)
	r := client.get('/file')
	assert r.status() == 500, 'a directory is not a file, got ${r.status()}'
}

fn test_scan_serves_the_same_answer_as_a_lookup() {
	dir := fixture()
	app := static_app('', root: dir, scan: .on)!
	mut client := test.new(app)
	r := client.get('/hello.txt')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert body_path(r).ends_with('hello.txt'), 'expected the file body, got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/plain; charset=utf-8', 'got "${r.header(.content_type)}"'
	assert r.header(.etag) != '', 'expected an ETag'
	assert r.header(.last_modified) != '', 'expected a Last-Modified'
}

fn test_scan_answers_304_and_the_directory_redirect() {
	dir := fixture()
	app := static_app('', root: dir, scan: .on)!
	mut client := test.new(app)
	etag := client.get('/hello.txt').header(.etag)
	not_modified := client.header(.if_none_match, etag).get('/hello.txt')
	assert not_modified.status() == 304, 'expected 304, got ${not_modified.status()}'
	bare := client.get('/sub')
	assert bare.status() == 301, 'a directory without its slash redirects, got ${bare.status()}'
	assert bare.header(.location) == '/sub/', 'got "${bare.header(.location)}"'
	index := client.get('/sub/')
	assert index.status() == 200, 'expected the index, got ${index.status()}'
	assert body_path(index).ends_with('sub/index.html'), 'got "${body_path(index)}"'
}

fn test_scan_does_not_serve_a_file_added_after_registration() {
	dir := fixture()
	late := os.join_path(dir, 'late.txt')
	// The fixture directory survives a previous run, and the index is built from
	// whatever is on disk at registration, so a leftover would be indexed.
	os.rm(late) or {}
	app := static_app('', root: dir, scan: .on)!
	os.write_file(late, 'late') or { panic(err) }
	mut client := test.new(app)
	r := client.get('/late.txt')
	assert r.status() == 404, 'the index is a snapshot, got ${r.status()}'
	mut plain := test.new(static_app('', root: dir)!)
	assert plain.get('/late.txt').status() == 200, 'without scan the file is found on the spot'
}

fn test_scan_refuses_a_traversal() {
	dir := fixture()
	app := static_app('', root: dir, scan: .on)!
	mut client := test.new(app)
	r := client.get('/%2e%2e/${outside_root}/secret.txt')
	assert r.status() == 404, 'a path outside the index is a miss, got ${r.status()}'
}

fn test_scan_honours_the_mount_prefix() {
	dir := fixture()
	app := static_app('/assets', root: dir, scan: .on)!
	mut client := test.new(app)
	inside := client.get('/assets/hello.txt')
	assert inside.status() == 200, 'expected 200 under the prefix, got ${inside.status()}'
	outside := client.get('/hello.txt')
	assert outside.status() == 404, 'expected 404 outside the prefix, got ${outside.status()}'
	bare := client.get('/assets')
	assert bare.status() == 404, 'the bare prefix is not a directory, got ${bare.status()}'
}

fn test_scan_still_compresses() {
	dir := fixture()
	app := static_app('', root: dir, scan: .on, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'gzip').get('/big.css')
	assert r.header(.content_encoding) == 'gzip', 'expected a gzip body, got "${r.header(.content_encoding)}"'
}

fn test_scan_without_an_index_does_not_serve_directories() {
	dir := fixture()
	app := static_app('', root: dir, scan: .on, index: '')!
	mut client := test.new(app)
	r := client.get('/sub/')
	assert r.status() == 404, 'a mount without an index serves no directory, got ${r.status()}'
	file := client.get('/hello.txt')
	assert file.status() == 200, 'files are still served, got ${file.status()}'
}

fn test_scan_follows_a_file_symlink_and_skips_a_directory_symlink() {
	$if windows {
		return
	}
	dir := fixture()
	// A link to a sibling file resolves under the root, so it is served; a link to a
	// directory could point at its own ancestor, so the walk refuses to descend into
	// it and the path stays unknown.
	link := os.join_path(dir, 'alias.txt')
	os.rm(link) or {}
	os.symlink(os.join_path(dir, 'hello.txt'), link) or { panic(err) }
	dir_link := os.join_path(dir, 'alias_dir')
	os.rm(dir_link) or {}
	os.symlink(os.join_path(dir, 'sub'), dir_link) or { panic(err) }
	app := static_app('', root: dir, scan: .on)!
	mut client := test.new(app)
	file := client.get('/alias.txt')
	assert file.status() == 200, 'a file symlink under the root is served, got ${file.status()}'
	// The index stores the resolved path, so the body names the target, not the link.
	assert body_path(file).ends_with('hello.txt'), 'got "${body_path(file)}"'
	sub := client.get('/alias_dir/')
	assert sub.status() == 404, 'a directory symlink is not descended, got ${sub.status()}'
}

// hidden_fixture is the shared tree plus a dot file and a dot directory, which the
// `skip_hidden` tests need and the other tests must not depend on.
fn hidden_fixture() string {
	dir := fixture()
	os.write_file(os.join_path(dir, '.env'), 'SECRET=1') or { panic(err) }
	os.mkdir_all(os.join_path(dir, '.git')) or { panic(err) }
	os.write_file(os.join_path(dir, '.git', 'config'), 'x') or { panic(err) }
	return dir
}

fn test_skip_hidden_skips_a_dot_name_and_keeps_the_rest() {
	dir := hidden_fixture()
	app := static_app('', root: dir, scan: .on, skip_hidden: true)!
	mut client := test.new(app)
	hidden := client.get('/.env')
	assert hidden.status() == 404, 'a dot name is not indexed, got ${hidden.status()}'
	plain := client.get('/hello.txt')
	assert plain.status() == 200, 'a plain file is still served, got ${plain.status()}'
	extensionless := client.get('/noext')
	assert extensionless.status() == 200, 'a name without an extension is served as usual, got ${extensionless.status()}'
}

fn test_skip_hidden_skips_a_dot_directory() {
	dir := hidden_fixture()
	app := static_app('', root: dir, scan: .on, skip_hidden: true)!
	mut client := test.new(app)
	r := client.get('/.git/config')
	assert r.status() == 404, 'a dot directory is not walked, got ${r.status()}'
}

fn test_skip_hidden_applies_without_scan() {
	dir := hidden_fixture()
	app := static_app('', root: dir, skip_hidden: true)!
	mut client := test.new(app)
	hidden := client.get('/.env')
	assert hidden.status() == 404, 'the request path is refused, got ${hidden.status()}'
	extensionless := client.get('/noext')
	assert extensionless.status() == 200, 'a name without an extension is served as usual, got ${extensionless.status()}'
}

fn test_dot_names_are_served_by_default() {
	dir := hidden_fixture()
	mut scanned := test.new(static_app('', root: dir, scan: .on)!)
	assert scanned.get('/.env').status() == 200, 'a mount serves what the tree contains'
	mut plain := test.new(static_app('', root: dir)!)
	assert plain.get('/.env').status() == 200, 'the default is the same without an index'
}

// zstd_encoder is the caller-side wrapper the doc comment of Encoder shows: the
// mount imports no zstd, so the test supplies it the way a program would.
fn zstd_encoder() Encoder {
	return Encoder{
		name:   'zstd'
		encode: fn (b []u8) ![]u8 {
			return zstd.compress(b)
		}
	}
}

// tagged_encoder is a coding that prefixes the body, so a test can tell which encoder
// answered without depending on a real codec.
fn tagged_encoder(name string) Encoder {
	return Encoder{
		name:   name
		encode: fn [name] (b []u8) ![]u8 {
			mut out := '[${name}]'.bytes()
			out << b
			return out
		}
	}
}

fn test_a_caller_supplied_encoder_answers_with_its_own_coding() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [zstd_encoder()])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	assert r.header(.vary) == 'Accept-Encoding', 'a compressed answer varies on encoding'
	plain := os.read_file(os.join_path(dir, 'big.css'))!
	assert zstd.decompress(r.body())!.bytestr() == plain, 'the body must decompress to the file'
}

fn test_a_list_falls_back_to_the_coding_the_client_accepts() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [zstd_encoder(), Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	modern := client.header(.accept_encoding, 'gzip, zstd').get('/big.css')
	assert modern.header(.content_encoding) == 'zstd', 'the list order breaks a tie'
	legacy := client.header(.accept_encoding, 'gzip').get('/big.css')
	assert legacy.header(.content_encoding) == 'gzip', 'a client without zstd falls back to gzip'
	plain := client.header(.accept_encoding, 'identity').get('/big.css')
	assert plain.header(.content_encoding) == '', 'a client that accepts neither gets the file'
}

fn test_a_higher_quality_wins_regardless_of_the_order() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [tagged_encoder('aa'), tagged_encoder('bb')])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'aa;q=0.5, bb;q=1').get('/big.css')
	assert r.header(.content_encoding) == 'bb', 'the higher quality wins, got "${r.header(.content_encoding)}"'
	tie := client.header(.accept_encoding, 'bb, aa').get('/big.css')
	assert tie.header(.content_encoding) == 'aa', 'a tie keeps the configured order'
	refused := client.header(.accept_encoding, 'aa;q=0, bb;q=0').get('/big.css')
	assert refused.header(.content_encoding) == '', 'q=0 refuses every coding'
}

fn test_quality_parameter_ignores_case_and_whitespace() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [tagged_encoder('aa'), tagged_encoder('bb')])!
	mut client := test.new(app)
	for header in ['aa;Q=0, bb;q=0.5', 'aa; q = 0, bb;q=0.5', 'aa ; Q = 0.0 , bb;q=0.5'] {
		r := client.header(.accept_encoding, header).get('/big.css')
		assert r.header(.content_encoding) == 'bb', '${header}: expected bb, got "${r.header(.content_encoding)}"'
	}
}

fn test_an_explicit_entry_beats_a_wildcard() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [tagged_encoder('aa'), tagged_encoder('bb')])!
	mut client := test.new(app)
	star := client.header(.accept_encoding, '*').get('/big.css')
	assert star.header(.content_encoding) == 'aa', 'a wildcard grants the first configured coding, got "${star.header(.content_encoding)}"'
	// `bb` is named and refused, which beats the wildcard; `aa` is named and granted.
	r := client.header(.accept_encoding, '*;q=0, bb;q=0, aa;q=0.5').get('/big.css')
	assert r.header(.content_encoding) == 'aa', 'an explicit entry beats the wildcard, got "${r.header(.content_encoding)}"'
}

fn test_a_coding_name_is_matched_without_regard_to_case() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [Encoder{'gzip', gzip.compress}])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'GZIP').get('/big.css')
	assert r.header(.content_encoding) == 'gzip', 'got "${r.header(.content_encoding)}"'
	alias := client.header(.accept_encoding, 'x-gzip').get('/big.css')
	assert alias.header(.content_encoding) == 'gzip', 'the alias of a coding is accepted, got "${alias.header(.content_encoding)}"'
}

fn test_a_malformed_quality_still_asks_for_the_coding() {
	dir := fixture()
	app := static_app('', root: dir, encoders: [tagged_encoder('aa'), tagged_encoder('bb')])!
	mut client := test.new(app)
	// An unparsable `q` counts as 1, so the entry beats a coding the client rated below it.
	r := client.header(.accept_encoding, 'aa;q=bogus, bb;q=0.5').get('/big.css')
	assert r.header(.content_encoding) == 'aa', 'got "${r.header(.content_encoding)}"'
	// Empty entries and padding around a token and its parameter are ignored.
	padded := client.header(.accept_encoding, ' , bb ; q=0.5 , ').get('/big.css')
	assert padded.header(.content_encoding) == 'bb', 'got "${padded.header(.content_encoding)}"'
}

fn test_an_encoder_needs_a_name() {
	if _ := handler('', StaticOpts{
		root:     fixture()
		encoders: [Encoder{'', fn (b []u8) ![]u8 {
			return b
		}}]
	}, static_not_found) {
		assert false, 'an unnamed encoder must be an error'
	}
}

// sidecar_codings is the list the sidecar tests configure: zstd first, gzip second, so
// a tie and a preference can be told apart.
const sidecar_codings = [Precompressed{'zstd', '.zst'}, Precompressed{'gzip', '.gz'}]

// sidecars writes the pre-compressed files next to `big.css` and `logo.png`. The
// fixture is rebuilt by every call, so a test never depends on another one's leftovers.
fn sidecars(dir string) {
	os.write_file(os.join_path(dir, 'big.css.zst'), 'zstd-bytes') or { panic(err) }
	os.write_file(os.join_path(dir, 'big.css.gz'), 'gzip-bytes') or { panic(err) }
	os.write_file(os.join_path(dir, 'logo.png.zst'), 'zstd-png') or { panic(err) }
}

fn test_a_sidecar_is_served_with_its_coding() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	assert body_path(r).ends_with('big.css.zst'), 'the body must be the sidecar, got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/css; charset=utf-8', 'the type describes the resource, got "${r.header(.content_type)}"'
	assert r.header(.vary) == 'Accept-Encoding', 'a coded answer varies on encoding'
}

fn test_a_client_without_the_coding_gets_the_original() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.get('/big.css')
	assert r.header(.content_encoding) == '', 'nothing was asked for'
	assert body_path(r).ends_with('big.css'), 'got "${body_path(r)}"'
}

fn test_a_missing_sidecar_falls_back_to_the_original() {
	dir := fixture()
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd, gzip').get('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == '', 'no sidecar exists, so the original is served'
	assert body_path(r).ends_with('big.css'), 'got "${body_path(r)}"'
}

fn test_the_higher_quality_picks_the_sidecar() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd;q=0.5, gzip;q=1').get('/big.css')
	assert r.header(.content_encoding) == 'gzip', 'the higher quality wins, got "${r.header(.content_encoding)}"'
	tie := client.header(.accept_encoding, 'gzip, zstd').get('/big.css')
	assert tie.header(.content_encoding) == 'zstd', 'a tie keeps the configured order'
}

fn test_a_missing_sidecar_falls_through_to_the_next_coding() {
	dir := fixture()
	os.write_file(os.join_path(dir, 'big.css.gz'), 'gzip-bytes') or { panic(err) }
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd, gzip').get('/big.css')
	assert r.header(.content_encoding) == 'gzip', 'the next coding that has a file answers, got "${r.header(.content_encoding)}"'
	assert body_path(r).ends_with('big.css.gz'), 'got "${body_path(r)}"'
}

fn test_a_sidecar_is_used_for_any_media_type() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/logo.png')
	assert r.header(.content_encoding) == 'zstd', 'a sidecar the operator made is used, got "${r.header(.content_encoding)}"'
	assert r.header(.content_type) == 'image/png', 'got "${r.header(.content_type)}"'
	assert body_path(r).ends_with('logo.png.zst'), 'got "${body_path(r)}"'
}

fn test_a_sidecar_wins_over_an_encoder() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings, encoders: [zstd_encoder()])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	assert r.raw().body is vix.File, 'a sidecar is a File body, not an encoded Text'
	assert body_path(r).ends_with('big.css.zst'), 'got "${body_path(r)}"'
}

fn test_an_encoder_answers_when_the_sidecar_is_missing() {
	dir := fixture()
	app := static_app('', root: dir, precompressed: sidecar_codings, encoders: [zstd_encoder()])!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	plain := os.read_file(os.join_path(dir, 'big.css'))!
	assert zstd.decompress(r.body())!.bytestr() == plain, 'the encoder produces the body in memory'
}

fn test_a_sidecar_keeps_the_validators_of_the_resource() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	plain := client.get('/big.css')
	coded := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert coded.header(.etag) == plain.header(.etag), 'the tag names the resource, not the file'
	assert coded.header(.last_modified) == plain.header(.last_modified), 'got "${coded.header(.last_modified)}"'
	not_modified := client.header(.if_none_match, coded.header(.etag)).get('/big.css')
	assert not_modified.status() == 304, 'a coded request is answered with a 304, got ${not_modified.status()}'
	assert not_modified.text() == '', 'a 304 carries no body'
}

fn test_a_range_request_gets_the_original() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').header(.range, 'bytes=1-3').get('/big.css')
	assert r.header(.content_encoding) == '', 'a range is never answered from a sidecar'
	assert body_path(r).ends_with('big.css'), 'got "${body_path(r)}"'
}

fn test_a_head_request_gets_the_sidecar_head() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').head('/big.css')
	assert r.status() == 200, 'expected 200, got ${r.status()}'
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	assert r.raw().body is vix.File, 'a HEAD still names the sidecar, the adapter writes the head'
	assert body_path(r).ends_with('big.css.zst'), 'got "${body_path(r)}"'
}

fn test_a_directory_index_gets_its_sidecar() {
	dir := fixture()
	os.write_file(os.join_path(dir, 'sub', 'index.html.zst'), 'zstd-index') or { panic(err) }
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/sub/')
	assert r.header(.content_encoding) == 'zstd', 'got "${r.header(.content_encoding)}"'
	assert body_path(r).ends_with('index.html.zst'), 'got "${body_path(r)}"'
	assert r.header(.content_type) == 'text/html; charset=utf-8', 'got "${r.header(.content_type)}"'
}

fn test_a_sidecar_that_is_a_directory_is_not_served() {
	dir := fixture()
	os.mkdir_all(os.join_path(dir, 'big.css.zst')) or { panic(err) }
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.header(.content_encoding) == '', 'a directory is not a sidecar'
	assert body_path(r).ends_with('big.css'), 'got "${body_path(r)}"'
}

fn test_a_sidecar_symlink_out_of_the_root_is_refused() {
	$if windows {
		return
	}
	dir := fixture()
	outside := os.join_path(os.temp_dir(), outside_root)
	os.symlink(os.join_path(outside, 'secret.txt'), os.join_path(dir, 'big.css.zst')) or {
		panic(err)
	}
	app := static_app('', root: dir, precompressed: sidecar_codings)!
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.header(.content_encoding) == '', 'a sidecar must stay under the root'
	assert body_path(r).ends_with('big.css'), 'got "${body_path(r)}"'
}

fn test_scan_indexes_the_sidecars() {
	dir := fixture()
	sidecars(dir)
	app := static_app('', root: dir, precompressed: sidecar_codings, scan: .on)!
	mut client := test.new(app)
	coded := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert coded.header(.content_encoding) == 'zstd', 'got "${coded.header(.content_encoding)}"'
	assert body_path(coded).ends_with('big.css.zst'), 'got "${body_path(coded)}"'
	plain := client.get('/big.css')
	assert plain.header(.content_encoding) == '', 'the original is still served'
	fallback := client.header(.accept_encoding, 'zstd;q=0.5, gzip;q=1').get('/big.css')
	assert fallback.header(.content_encoding) == 'gzip', 'the index keeps the quality rule, got "${fallback.header(.content_encoding)}"'
}

fn test_scan_does_not_serve_a_sidecar_added_after_registration() {
	dir := fixture()
	os.rm(os.join_path(dir, 'big.css.zst')) or {}
	app := static_app('', root: dir, precompressed: sidecar_codings, scan: .on)!
	os.write_file(os.join_path(dir, 'big.css.zst'), 'late') or { panic(err) }
	mut client := test.new(app)
	r := client.header(.accept_encoding, 'zstd').get('/big.css')
	assert r.header(.content_encoding) == '', 'the index is a snapshot'
}

fn test_a_bad_sidecar_suffix_is_a_startup_error() {
	dir := fixture()
	if _ := handler('', StaticOpts{ root: dir, precompressed: [Precompressed{'zstd', 'zst'}] }, static_not_found) {
		assert false, 'a suffix without a dot must be an error'
	}
	if _ := handler('', StaticOpts{ root: dir, precompressed: [Precompressed{'zstd', '.z/st'}] }, static_not_found) {
		assert false, 'a suffix with a separator must be an error'
	}
	if _ := handler('', StaticOpts{ root: dir, precompressed: [Precompressed{'', '.zst'}] }, static_not_found) {
		assert false, 'an unnamed coding must be an error'
	}
}
