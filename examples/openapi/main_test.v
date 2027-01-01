module main

import vix.jsondoc
import vix.test

fn test_openapi_document_is_served_as_json() {
	mut c := test.new(build()!)
	r := c.get('/openapi.json')
	assert r.status() == 200, r.text()
	assert r.header(.content_type).starts_with('application/json'), r.header(.content_type)
	body := r.text()
	doc := jsondoc.parse(body.bytes())!
	root := doc.root()
	assert root.kind() == .object
	mut has_paths := false
	for i in 0 .. root.len() {
		if root.key(i) == 'paths' {
			has_paths = true
		}
	}
	assert body.contains('"openapi": "3.1.0"'), body
	assert has_paths
	assert body.contains('/api/v1/users'), body
	assert body.contains('/api/v1/users/{id}'), body
	assert body.contains('"username"'), body
	assert body.contains('"required"'), body
	// Both accepted request media types and all response variants are present.
	assert body.contains('"application/json"'), body
	assert body.contains('"application/x-www-form-urlencoded"'), body
	assert body.contains('"201"'), body
	assert body.contains('"400"'), body
	assert body.contains('"404"'), body
	assert body.contains('"422"'), body
	// Query DTO fields and the typed path parameter are documented.
	assert body.contains('"name": "page"'), body
	assert body.contains('"name": "limit"'), body
	assert body.contains('"name": "q"'), body
	assert body.contains('"name": "id"'), body
	assert body.contains('"minimum": 1'), body
	assert body.contains('"description": "New user payload"'), body
	assert body.contains('"description": "Display name"'), body
	assert body.contains('"name": "users"'), body
}

fn test_openapi_document_route_matches_the_application() {
	app := build()!
	r := test.new(app).get('/api/v1/users')
	assert r.status() == 200, r.text()
}

fn test_create_accepts_json_and_form_bodies() {
	mut c := test.new(build()!)
	created := c.json(CreateUser{
		username: 'ada'
		email:    'ada@example.com'
		age:      36
	}).post('/api/v1/users')
	assert created.status() == 201, created.text()
	form := c.header(.content_type, 'application/x-www-form-urlencoded').body('username=ada&email=ada%40example.com&age=36'.bytes()).post('/api/v1/users')
	assert form.status() == 201, form.text()
}
