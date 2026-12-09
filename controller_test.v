module vix

// Database is the mutable state a controller reaches through a pointer field, so
// the handler method can keep the `&self` receiver `@[heap]` requires.
struct Database {
mut:
	hits int
}

fn (mut d Database) hit() {
	d.hits++
}

// Users is a controller: a `@[heap]` struct whose `&self` methods are handlers.
// The attribute is what lets the bound method value leave the function that
// created it.
@[heap]
struct Users {
	db &Database
}

fn (u &Users) show(mut c Ctx) ! {
	u.db.hit()
	c.resp.text('hits ${u.db.hits}')
}

// Posts is the same controller without `@[heap]`. A bound method value of a type
// that is not `@[heap]` cannot escape, so registration wraps the call in a
// closure instead of passing `posts.show`.
struct Posts {
	db &Database
}

fn (p &Posts) show(mut c Ctx) ! {
	p.db.hit()
	c.resp.text('hits ${p.db.hits}')
}

// controller_body_text returns the text of a text body, or `''` for any other
// variant. A `_test.v` file is compiled on its own, so the helper is local.
fn controller_run(h Handler) Reply {
	mut c := Ctx{}
	h(mut c) or { panic(err.msg()) }
	return c.resp.snapshot()
}

fn controller_body_text(r Reply) string {
	match r.body {
		Text { return r.body.value }
		else { return '' }
	}
}

fn test_a_heap_controller_method_is_a_handler() {
	db := &Database{}
	users := &Users{ db: db }
	mut r := new_router()
	r.get('/users', users.show)!
	h := r.routes[0].handler
	assert controller_body_text(controller_run(h)) == 'hits 1'
	assert controller_body_text(controller_run(h)) == 'hits 2'
	assert db.hits == 2, 'both requests must reach the same controller state, got ${db.hits}'
}

fn test_a_controller_without_heap_is_registered_through_a_closure() {
	db := &Database{}
	posts := &Posts{ db: db }
	mut r := new_router()
	r.get('/posts', fn [posts] (mut c Ctx) ! {
		posts.show(mut c)!
	})!
	h := r.routes[0].handler
	assert controller_body_text(controller_run(h)) == 'hits 1'
	assert controller_body_text(controller_run(h)) == 'hits 2'
	assert db.hits == 2, 'both requests must reach the same controller state, got ${db.hits}'
}

fn test_a_controller_registers_inside_a_group() {
	db := &Database{}
	users := &Users{ db: db }
	mut r := new_router()
	r.group('/api/v1', fn [users] (mut g Group) ! {
		g.get('/users', users.show)!
	})!
	assert r.routes[0].path == '/api/v1/users', r.routes[0].path
	assert controller_body_text(controller_run(r.routes[0].handler)) == 'hits 1'
}
