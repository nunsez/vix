module main

import vix.test

fn test_create_accepts_a_valid_body() {
	mut c := test.new(build()!)
	r := c.json(CreateUser{
		username: 'ada_1'
		email:    'ada@example.com'
		age:      36
	}).post('/users')
	assert r.status() == 201, r.text()
	user := r.json[CreateUser]()!
	assert user.username == 'ada_1'
}

fn test_create_returns_structured_field_errors() {
	mut c := test.new(build()!)
	r := c.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"username":"Bad Name","email":"nope","age":12}'.bytes()).post('/users')
	assert r.status() == 422, r.text()
	body := r.text()
	assert body.contains('"code":"validation_failed"'), body
	assert body.contains('"field":"username"'), body
	assert body.contains('"field":"email"'), body
	assert body.contains('"field":"age"'), body
}
