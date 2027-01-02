module vix

import os

// app[T]() panics on a context that never had an app, so it is proven in a
// subprocess: the test binary re-runs itself with a probe argument.
const app_probe = '--vtest-app-without-an-app'

struct StateUser {
	name string
}

struct StatePost {
mut:
	title string
}

const key_user = 'users.user'
const key_post = 'posts.post'

// type_tag mirrors the tag the generic state functions store: inside a generic
// function `typeof[T].name` is module-qualified (`vix.StateUser`), while outside
// one it is not (`StateUser`).
fn type_tag[T]() string {
	return typeof[T]().name
}

fn state_fixture() Ctx {
	return Ctx{}
}

fn testsuite_begin() {
	if os.args.len == 2 && os.args[1] == app_probe {
		c := Ctx{}
		println(c.app[StateUser]().name)
		exit(0)
	}
}

fn test_set_and_get() {
	mut c := state_fixture()
	user := &StateUser{ name: 'ann' }
	c.req.set(key_user, user)
	got := c.req.get[StateUser](key_user)!
	assert got.name == 'ann'
	assert got == user, 'get must return the stored pointer, not a copy'
	assert c.req.state.len == 1
	assert c.req.state[0].typ == type_tag[StateUser]()
}

fn test_set_overwrites_in_place() {
	mut c := state_fixture()
	c.req.set(key_user, &StateUser{ name: 'ann' })
	c.req.set(key_user, &StateUser{ name: 'bob' })
	assert c.req.state.len == 1, 'a repeated set must not append a second entry'
	assert c.req.get[StateUser](key_user)!.name == 'bob'
}

fn test_get_missing_key() {
	c := state_fixture()
	c.req.get[StateUser](key_user) or {
		assert err.msg().contains('no state value under key "users.user"'), err.msg()
		return
	}
	assert false, 'get on a missing key must be an error'
}

fn test_get_wrong_type() {
	mut c := state_fixture()
	c.req.set(key_user, &StateUser{ name: 'ann' })
	c.req.get[StatePost](key_user) or {
		assert err.msg().contains('state key "users.user" holds ${type_tag[StateUser]()}, requested ${type_tag[StatePost]()}'), err.msg()
		return
	}
	assert false, 'get with a wrong type must be an error, not reinterpreted memory'
}

fn test_get_opt() {
	mut c := state_fixture()
	assert c.req.get_opt[StateUser](key_user) == none
	c.req.set(key_user, &StateUser{ name: 'ann' })
	got := c.req.get_opt[StateUser](key_user) or { panic('get_opt lost a stored value') }
	assert got.name == 'ann'
	assert c.req.get_opt[StatePost](key_user) == none, 'a type mismatch is none, not garbage'
}

fn test_get_after_reset() {
	mut c := state_fixture()
	c.req.set(key_user, &StateUser{ name: 'ann' })
	c.reset()
	assert c.req.state.len == 0
	assert c.req.get_opt[StateUser](key_user) == none
}

fn test_app() {
	state := &StateUser{ name: 'app' }
	app := new(state)
	mut c := state_fixture()
	c.req.app_ptr = app
	assert c.app[StateUser]() == state
}

fn test_app_panics_without_an_app() {
	result := os.exec([os.executable(), app_probe])
	assert result.exit_code != 0
	assert result.output.contains('vix: app[vix.StateUser]() called on a context with no app'), result.output
}
