module users

import vix

// Route names the user routes. A path inside an enum is relative to the mount
// point, so the same enum can be mounted under another prefix, and the name is
// namespaced by the module: two modules can both declare `Route.index`.
pub enum Route {
	index  @[vix.Path: '/users']
	show   @[vix.Path: '/users/{id}']
}

// User is the resource this module serves.
pub struct User {
pub:
	id    int
	name  string
	email string
}

// Users is the controller: the routes are bound to its methods, so the handler
// state is a field of the controller. `@[heap]` is what makes a bound method
// usable as a handler value.
@[heap]
pub struct Users {
	items []User
}

// new returns a controller with a fixed set of users.
pub fn new() &Users {
	return &Users{
		items: [
			User{
				id:    1
				name:  'Ada Lovelace'
				email: 'ada@example.com'
			},
			User{
				id:    2
				name:  'Grace Hopper'
				email: 'grace@example.com'
			},
		]
	}
}

// index answers with every user as JSON.
pub fn (u &Users) index(mut c vix.Ctx) ! {
	c.resp.json(u.items)
}

// show answers with one user. A non-numeric id is a `400` of the module's own and
// an unknown one a `404`, both rendered by the framework's error renderer in the
// shape the client asked for.
pub fn (u &Users) show(mut c vix.Ctx) ! {
	id := c.req.param_i32('id') or {
		return vix.fail(status: 400, code: 'invalid_id', message: err.msg())
	}
	for user in u.items {
		if user.id == int(id) {
			c.resp.json(user)
			return
		}
	}
	return vix.fail(status: 404, code: 'user_not_found', message: 'no user with id ${id}')
}
