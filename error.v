module vix

import json2
import strings

// err_prefix starts every message vix produces, errors and panics alike, so the
// library name is written once.
const err_prefix = 'vix: '

// content_type_problem is the error media type; the body is a JSON object with
// `status`, `code`, `kind` and, outside prod, `message`.
const content_type_problem = 'application/problem+json; charset=utf-8'

// vix_error builds a library error: a plain `error` carrying the module prefix.
// It is for programming and configuration mistakes, not for a failure a handler
// renders; those use HttpError.
fn vix_error(msg string) IError {
	return error(err_prefix + msg)
}

// invalid_param builds the 400 a typed accessor returns when a client value is
// missing, empty or malformed. `kind` is the source: `query`, `path` or `form`.
// The code is derived from it, so a client can tell which input was wrong.
fn invalid_param(kind string, name string, want string) HttpError {
	return fail(
		status:  400
		code:    'invalid_${kind}'
		message: '${kind} parameter "${name}" must be ${want}'
	)
}

// missing_param_error is invalid_param for a missing or empty value.
fn missing_param_error(kind string, name string) HttpError {
	return fail(
		status:  400
		code:    'invalid_${kind}'
		message: missing_param(kind, name)
	)
}

// Env is the run mode that decides how much of an error reaches the client.
// `dev` shows the message, `prod` keeps only the status and the code.
pub enum Env {
	dev
	prod
}

// FieldError is one invalid input field carried by an `HttpError`. `field` is
// the dotted path of the field (`user.email`, `items[0].name`), `code` is a
// stable machine-readable rule name and `message` is a human explanation.
pub struct FieldError {
pub:
	field   string
	code    string
	message string
}

// HttpError is a failure a handler returns to be rendered: an HTTP status, a
// machine-readable code, the status class and a human message. It implements
// `IError` through `msg()` and `code()`, so it propagates with `!` like any
// other error and is recoverable with `err is HttpError`. `allow` is the `Allow`
// value a 405 carries; the renderer writes it after it trims the response, so the
// header survives without committing the block. `fields` carries structured
// validation errors and is rendered in the problem body.
pub struct HttpError implements IError {
pub:
	status  int
	code    string
	kind    string
	message string
	allow   string
	fields  []FieldError
}

// msg returns the human message; it is the `IError` method.
pub fn (e HttpError) msg() string {
	return e.message
}

// code returns the HTTP status as the `IError` code, because the interface
// requires it. The machine-readable code is the `code` field.
pub fn (e HttpError) code() int {
	return e.status
}

// FailOpts is the argument set of fail. Every field is named at the call site,
// so a status, a code and a message cannot be swapped by position.
@[params]
pub struct FailOpts {
pub:
	status  int = 500
	code    string
	message string
	allow   string
	fields  []FieldError
}

// fail builds an error for a handler to return. `kind` is derived from the
// status class: `client` below 500, `server` from 500. An omitted status is a
// 500, so a forgotten value never renders a response with status 0.
pub fn fail(opts FailOpts) HttpError {
	return HttpError{
		status:  opts.status
		code:    opts.code
		kind:    status_kind(opts.status)
		message: opts.message
		allow:   opts.allow
		fields:  opts.fields
	}
}

// status_kind names the status class an error belongs to.
fn status_kind(status int) string {
	return if status >= 500 { 'server' } else { 'client' }
}

// RenderOpts configures render: the request's `Accept` header, the run mode and,
// in dev, the request identity the page shows. `req` is zero outside dev, so a
// production render carries no facts and reads no route table.
@[params]
struct RenderOpts {
pub:
	accept string
	env    Env
	req    DevRequest
}

// Problem is the `application/problem+json` body. `message` is omitted in prod.
struct Problem {
	status  int
	code    string
	kind    string
	message string       @[omitempty]
	fields  []FieldError @[omitempty]
}

// render turns any handler error into a response. An `HttpError` keeps its
// status; anything else becomes a 500 and is logged. The body follows the
// `Accept` header: an HTML page for browsers, `application/problem+json` for
// APIs, plain text otherwise. In prod the message is dropped.
fn render(err IError, opts RenderOpts) Reply {
	mut e := HttpError{}
	if err is HttpError {
		e = err
	} else {
		eprintln('${err_prefix}unhandled: ${err.msg()}')
		e = HttpError{
			status:  500
			code:    'internal'
			kind:    status_kind(500)
			message: err.msg()
			allow:   ''
		}
	}
	message := if opts.env == .dev { e.message } else { '' }
	return match error_format(opts.accept) {
		.html {
			if opts.env == .dev {
				render_dev_html(e, message, opts.req)
			} else {
				render_html(e)
			}
		}
		.problem { render_problem(e, message) }
		.text { render_text(e, message) }
	}
}

// render_error renders `err` into the context as an error response: it replaces
// whatever the chain wrote, negotiates the body on the request's `Accept` header,
// keeps an `HttpError` status, turns any other error into a 500 and hides the
// message outside dev. It is the built-in renderer and therefore what an
// `App.error_handler` hook calls to keep the standard body and add to it. It
// replaces the headers as well, so a hook that sets one does it after the call:
//
//	app.error_handler(fn (mut c vix.Ctx, err IError) {
//		c.render_error(err)
//		c.resp.append_header(.cache_control, 'no-store') or {}
//	})
//
// A header written through `Response.keep_header` or marked by
// `Response.commit` survives, because it belongs to the answer and not to the
// failed handler. The `Allow` of a 405 is written from `HttpError.allow` after the
// trim, so it survives without committing the block.
pub fn (mut c Ctx) render_error(err IError) {
	c.resp.headers.trim(c.resp.committed)
	if err is HttpError && err.allow != '' {
		c.resp.append_header(.allow, err.allow) or {}
	}
	c.resp.content_type_set = false
	env := if isnil(c.req.app_ptr) { Env.dev } else { c.req.app_ptr.env }
	accept := c.req.header(.accept)
	page := dev_request(mut c, env)
	out := render(err, accept: accept, env: env, req: page)
	c.resp.status = out.status
	c.resp.body = out.body
	c.resp.body_buf.clear()
	c.resp.content_type = out.content_type
}

// ErrorFormat is the body shape chosen from the `Accept` header.
enum ErrorFormat {
	html
	problem
	text
}

// error_format picks the body shape from `Accept`. The precedence is fixed —
// HTML, then JSON, then text — and the header is lowercased once and searched
// for each type instead of being split into media ranges, so a long browser
// header costs three substring scans and one copy. Parameters are ignored,
// including `q`: a `q=0` does not veto a type, and a type that appears only
// inside a parameter would be honoured.
fn error_format(accept string) ErrorFormat {
	if accept == '' {
		return .text
	}
	lower := accept.to_lower()
	if lower.contains('text/html') {
		return .html
	}
	if lower.contains('application/json') || lower.contains('application/problem+json') {
		return .problem
	}
	return .text
}

// render_problem writes the API body: a JSON object, with the message only in
// dev.
fn render_problem(e HttpError, message string) Reply {
	return Reply{
		status:       e.status
		body:         Text{
			value: json2.encode(Problem{
				status:  e.status
				code:    e.code
				kind:    e.kind
				message: message
				fields:  e.fields
			})
		}
		content_type: content_type_problem
	}
}

// render_text writes the body for a client that asked for neither HTML nor
// JSON. Nothing is escaped: a plain-text body needs no escaping.
fn render_text(e HttpError, message string) Reply {
	value := if message == '' {
		'${e.status} ${e.code}'
	} else {
		'${e.status} ${e.code}: ${message}'
	}
	return Reply{
		status:       e.status
		body:         Text{
			value: value
		}
		content_type: content_type_text
	}
}

// render_html writes the production error page: the status and the code, both
// escaped, and nothing a handler wrote. The message is not on it, because outside
// dev the client learns the code and the log carries the rest.
fn render_html(e HttpError) Reply {
	code := html_escape(e.code)
	mut sb := strings.new_builder(256)
	sb.write_string('<!doctype html>\n<html><head><meta charset="utf-8"><title>')
	sb.write_decimal(e.status)
	sb.write_string2(' ', code)
	sb.write_string('</title></head><body><h1>')
	sb.write_decimal(e.status)
	sb.write_string2(' ', code)
	sb.write_string('</h1></body></html>\n')
	return Reply{
		status:       e.status
		body:         Text{
			value: sb.str()
		}
		content_type: content_type_html
	}
}
