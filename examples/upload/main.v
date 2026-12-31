module main

import os
import vix
import vix.http1
import vix.socket_server

// Uploaded is the answer of the route: the form field, the path the file was
// written to and its size in bytes.
struct Uploaded {
	title string
	path  string
	size  int
}

// State is the application state. The example keeps none, so the struct is empty.
@[heap]
struct State {}

// upload receives a `multipart/form-data` form with a `title` field and a `file`
// part, saves the file under `dir` and answers with where it landed. A form
// without a file part is a `400`, and a file name that could leave `dir` is
// refused by `Part.save`, so the client never chooses the directory.
fn upload(dir string) vix.Handler {
	return fn [dir] (mut c vix.Ctx) ! {
		form := c.req.multipart()!
		part := form.file('file') or {
			return vix.fail(
				status:  400
				code:    'missing_file'
				message: 'the form has no `file` part'
			)
		}
		path := part.save(dir)!
		c.resp.json(Uploaded{
			title: form.field('title') or { '' }
			path:  path
			size:  part.size
		})
	}
}

// build returns the application with its routes, so a test can drive the same
// routes the binary serves.
fn build(dir string) !&vix.App {
	os.mkdir_all(dir)!
	app := vix.new(&State{})
	app.routes(fn [dir] (mut r vix.Router) ! {
		r.post('/upload', upload(dir))!
	})!
	return app
}

fn main() {
	dir := os.join_path(os.temp_dir(), 'vix-upload')
	app := build(dir)!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
