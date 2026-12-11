module main

import vix.test

// form_token returns the value of the hidden `_csrf_token` field of a rendered page.
// A test extracts it the way a browser would submit it, so the form path is exercised
// and not bypassed.
fn form_token(body string) string {
	marker := 'name="_csrf_token" value="'
	start := body.index(marker) or { return '' }
	rest := body[start + marker.len..]
	end := rest.index('"') or { return '' }
	return rest[..end]
}

fn test_the_whole_flow() {
	mut client := test.new(build()!)
	client.cookie_jar(true)
	form := client.get('/login')
	assert form.status() == 200, form.text()
	token := form_token(form.text())
	assert token.len == 22, 'expected a token, got "${token}"'

	// A POST without the token is refused before the password is even looked at.
	assert client.form({
		'email':    'ada@example.com'
		'password': 'analytical-engine'
	}).post('/login').status() == 403

	login := client.form({
		'_csrf_token': token
		'email':       'ada@example.com'
		'password':    'analytical-engine'
	}).post('/login')
	assert login.status() == 302, 'expected a redirect, got ${login.status()}: ${login.text()}'
	assert login.header(.location) == '/dashboard', login.header(.location)

	dashboard := client.get('/dashboard')
	assert dashboard.status() == 200, dashboard.text()
	assert dashboard.text().contains('Ada Lovelace'), dashboard.text()
	assert client.get('/').header(.location) == '/dashboard', client.get('/').header(.location)

	logout := client.form({
		'_csrf_token': form_token(dashboard.text())
	}).post('/logout')
	assert logout.status() == 302, 'expected a redirect, got ${logout.status()}'
	assert client.get('/dashboard').status() == 401
}

fn test_a_wrong_password_is_a_401() {
	mut client := test.new(build()!)
	client.cookie_jar(true)
	token := form_token(client.get('/login').text())
	r := client.form({
		'_csrf_token': token
		'email':       'ada@example.com'
		'password':    'wrong'
	}).post('/login')
	assert r.status() == 401, 'expected 401, got ${r.status()}'
	assert r.text().contains('bad_credentials'), r.text()
}

fn test_an_anonymous_visitor_is_sent_to_the_login_form() {
	mut client := test.new(build()!)
	r := client.get('/')
	assert r.status() == 302, 'expected a redirect, got ${r.status()}'
	assert r.header(.location) == '/login', r.header(.location)
}
