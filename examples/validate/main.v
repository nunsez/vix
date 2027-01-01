module main

import vix
import vix.http1
import vix.plugin.validate as v
import vix.socket_server

// CreateUser is the JSON body of the create route. Each attribute is one rule;
// the compiler checks the attribute names and argument types.
struct CreateUser {
	username string @[v.Required; v.MinLen(3); v.MaxLen(32); v.Custom('username')]
	email    string @[v.Required; v.Email]
	age      int    @[v.Min(13); v.Max(120)]
}

@[heap]
struct State {
	validator v.Set
}

fn validators() map[string]v.CustomValidator {
	return {
		'username': v.CustomValidator(fn (value string, _ v.FieldContext) ! {
			for b in value {
				if !((b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b == `_`) {
					return error('must contain only lowercase letters, digits and underscores')
				}
			}
		})
	}
}

fn create(mut c vix.Ctx) ! {
	validator := c.app[State]().validator
	user := validator.bind_json[CreateUser](mut c)!
	c.resp.status(201)
	c.resp.json(user)
}

// build returns the application the binary serves, so tests exercise the same
// routes, validation schema and custom rules.
fn build() !&vix.App {
	validator := v.new_set(validators())
	app := vix.new(&State{
		validator: validator
	})
	app.routes(fn (mut r vix.Router) ! {
		r.post('/users', create)!
	})!
	return app
}

fn main() {
	app := build()!
	app.run(http1.new(listen: [socket_server.tcp('127.0.0.1', 8080)]))!
}
