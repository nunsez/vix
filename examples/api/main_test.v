module main

import posts
import users
import vix.test

// The tests drive the application `build` returns, so they exercise the routes,
// the group prefix, the pipeline and the error renderer the binary serves.

fn test_index_links_the_routes() {
	mut c := test.new(build()!)
	r := c.get('/')
	assert r.status() == 200, r.text()
	index := r.json[Index]()!
	assert index.users == '/api/v1/users', index.users
	assert index.user == 'http://127.0.0.1:8080/api/v1/users/1', index.user
	assert index.posts == '/api/v1/posts', index.posts
}

fn test_group_serves_the_controllers() {
	mut c := test.new(build()!)
	listed := c.get('/api/v1/users')
	assert listed.header_custom('X-Api-Version') == '1', listed.header_custom('X-Api-Version')
	all := listed.json[[]users.User]()!
	assert all.len == 2, 'users: ${all.len}'
	one := c.get('/api/v1/users/2').json[users.User]()!
	assert one.name == 'Grace Hopper', one.name
}

fn test_an_unknown_user_is_a_problem_document() {
	mut c := test.new(build()!)
	r := c.header(.accept, 'application/problem+json').get('/api/v1/users/99')
	assert r.status() == 404, r.text()
	assert r.header(.content_type).starts_with('application/problem+json'), r.header(.content_type)
	assert r.text().contains('user_not_found'), r.text()
}

fn test_a_bad_parameter_is_the_modules_own_error() {
	mut c := test.new(build()!)
	r := c.header(.accept, 'application/problem+json').get('/api/v1/users/abc')
	assert r.status() == 400, r.text()
	assert r.text().contains('invalid_id'), r.text()
}

fn test_a_post_round_trips() {
	mut c := test.new(build()!)
	created := c.json(posts.NewPost{
		title: '  hello vix  '
	}).post('/api/v1/posts')
	assert created.status() == 201, created.text()
	post := created.json[posts.Post]()!
	assert post.id == 1, 'id: ${post.id}'
	assert post.title == 'hello vix', post.title
	all := c.get('/api/v1/posts').json[[]posts.Post]()!
	assert all.len == 1, 'posts: ${all.len}'
}

fn test_an_empty_title_is_rejected() {
	mut c := test.new(build()!)
	r := c.json(posts.NewPost{}).post('/api/v1/posts')
	assert r.status() == 422, r.text()
	assert r.text().contains('empty_title'), r.text()
}

fn test_a_malformed_json_body_is_a_framework_400() {
	mut c := test.new(build()!)
	r := c.header(.content_type, 'application/json').body('{"title":'.bytes()).post('/api/v1/posts')
	assert r.status() == 400, r.text()
	assert r.text().contains('invalid_json'), r.text()
}

fn test_a_miss_is_rendered_by_the_error_renderer() {
	mut c := test.new(build()!)
	r := c.header(.accept, 'text/html').get('/api/v1/nothing')
	assert r.status() == 404, r.text()
	assert r.text().contains('not_found'), r.text()
	assert r.header(.content_type).starts_with('text/html'), r.header(.content_type)
}
