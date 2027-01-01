module main

import vix
import vix.http1
import vix.plugin.openapi
import vix.plugin.validate as v
import vix.socket_server

// Route names the example routes. Paths are relative to the mount point, so
// `Doc.operation` resolves them to the full `/api/v1/...` pattern at startup.
enum Route {
	list_users   @[vix.Path: '/users']
	create_user  @[vix.Path: '/users']
	show_user    @[vix.Path: '/users/{id}']
	document     @[vix.Path: '/openapi.json']
}

struct ListUsersQuery {
	page  ?int    @[v.Min(1)]
	limit ?int    @[v.Min(1); v.Max(100)]
	q     ?string @[v.MaxLen(100)]
}

struct ShowUserParams {
	id int @[v.Min(1)]
}

struct CreateUser {
	username string @[v.Required; v.MinLen(3); v.MaxLen(32)]
	email    string @[v.Required; v.Email]
	age      int    @[v.Min(13); v.Max(120)]
}

struct User {
	id       int
	username string
	email    string
	age      int
}

struct Problem {
	status  int
	code    string
	message string
}

// Document is the response schema of the OpenAPI route itself: the document is
// an object with at least these top-level members.
struct Document {
	openapi string
	info    map[string]string
	paths   map[string]string
}

@[heap]
struct State {
mut:
	document openapi.Document
}

fn (s &State) users() []User {
	return [
		User{
			id:       1
			username: 'ada'
			email:    'ada@example.com'
			age:      36
		},
	]
}

fn list_users(mut c vix.Ctx) ! {
	c.resp.json(c.app[State]().users())
}

fn create_user(mut c vix.Ctx) ! {
	content_type := c.req.header(.content_type)
	body := if content_type.starts_with('application/x-www-form-urlencoded') {
		v.bind_form[CreateUser](mut c)!
	} else {
		v.bind_json[CreateUser](mut c)!
	}
	user := User{
		id:       1
		username: body.username
		email:    body.email
		age:      body.age
	}
	c.resp.status(201)
	c.resp.json(user)
}

fn show_user(mut c vix.Ctx) ! {
	id := c.req.param_i32('id') or {
		return vix.fail(status: 400, code: 'invalid_id', message: err.msg())
	}
	if id != 1 {
		return vix.fail(status: 404, code: 'user_not_found', message: 'no user with id ${id}')
	}
	c.resp.json(c.app[State]().users()[0])
}

fn serve_document(mut c vix.Ctx) ! {
	c.app[State]().document.write(mut c)!
}

fn list_users_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'List users'
		tags:      ['users']
		query:     openapi.query[ListUsersQuery]()
		responses: [
			openapi.response[[]User](status: 200),
			openapi.response[Problem](status: 400),
		]
	)!
}

fn create_user_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Create a user'
		tags:      ['users']
		requests:  [
			openapi.request[CreateUser](),
			openapi.form[CreateUser](),
		]
		responses: [
			openapi.response[User](status: 201),
			openapi.response[Problem](status: 400),
			openapi.response[Problem](status: 422),
		]
	)!
}

fn show_user_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Show a user'
		tags:      ['users']
		path:      openapi.path[ShowUserParams]()
		responses: [
			openapi.response[User](status: 200),
			openapi.response[Problem](status: 404),
		]
	)!
}

fn document_doc(mut doc openapi.Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'OpenAPI document'
		responses: [openapi.response[Document]()]
	)!
}

// build returns the application the binary serves, including the OpenAPI
// document built once from the route table and the validation schemas.
fn build() !&vix.App {
	mut state := &State{}
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get(Route.document, serve_document)!
		r.group('/api/v1', fn (mut g vix.Group) ! {
			g.get(Route.list_users, list_users)!
			g.post(Route.create_user, create_user)!
			g.get(Route.show_user, show_user)!
		})!
	})!
	mut doc := openapi.new(app,
		title:       'vix example API'
		version:     '1.0.0'
		description: 'Users served by vix, documented from the validation schemas.'
		tags:        [
			openapi.Tag{
				name:        'users'
				description: 'User accounts'
			},
		]
	)
	doc.schema[CreateUser](
		description: 'New user payload'
		fields:      [
			openapi.field('username', description: 'Display name', example: 'ada'),
			openapi.field('email', description: 'Primary email', example: 'ada@example.com'),
		]
	)!
	doc.generate(Route.list_users, list_users_doc)!
	doc.generate(Route.create_user, create_user_doc)!
	doc.generate(Route.show_user, show_user_doc)!
	doc.generate(Route.document, document_doc)!
	state.document = doc.build()!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
