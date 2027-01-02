module openapi

import vix
import vix.jsondoc
import vix.plugin.validate
import vix.test

enum TestRoute {
	list_users   @[vix.Path: '/users']
	create_user  @[vix.Path: '/users']
	user         @[vix.Path: '/users/{id}']
	files        @[vix.Path: '/files/{*rest}']
	health       @[vix.Path: '/health']
	internal     @[vix.Path: '/internal']
	document     @[vix.Path: '/openapi.json']
}

struct TestUser {
	id       int
	username string   @[validate.Required; validate.MinLen(3); validate.MaxLen(32)]
	email    string   @[validate.Required; validate.Email]
	age      int      @[validate.Min(13); validate.Max(120)]
	role     string   @[validate.OneOf('user'); validate.OneOf('admin')]
	website  string   @[validate.URL]
	token    string   @[validate.UUID]
	code     string   @[validate.Pattern('^[A-Z]+$')]
	secret   string   @[validate.Custom('secret')]
	confirm  string   @[validate.SameAs('username')]
	admin    string   @[validate.RequiredIf(field: 'role', value: 'admin')]
	tags     []string @[validate.MinLen(1); validate.MaxLen(3)]
	avatar   string
}

struct TestCreate {
	username string @[validate.Required; validate.MinLen(3)]
	email    string @[validate.Required; validate.Email]
}

struct TestUpload {
	title  string @[validate.Required]
	avatar string
}

struct TestBadSchema {
	age int @[validate.Min(10); validate.Max(1)]
}

struct TestNested {
	owner TestUser
	note  string
}

struct TestOptional {
	name  ?string
	age   ?int @[validate.Required]
	owner ?TestNested
}

struct FilterQuery {
	tag string @[validate.Required; validate.MinLen(2)]
}

struct TestQuery {
	page   ?int @[validate.Min(1)]
	filter FilterQuery
	tags   []string
}

struct TestQueryArray {
	items []TestQuery
}

struct TestParams {
	id int @[validate.Min(1)]
}

struct TestHeaders {
	trace string @[validate.Required]
	lang  ?string
}

struct TestCookies {
	session string @[validate.Required]
}

struct Problem {
	status  int
	code    string
	message string
}

struct TestState {}

@[heap]
struct DocumentState {
mut:
	document Document
}

fn ok_handler(mut c vix.Ctx) ! {
	c.resp.text('ok')
}

fn new_test_app() !&vix.App {
	app := vix.new(&TestState{})
	app.routes(fn (mut r vix.Router) ! {
		r.group('/api/v1', fn (mut g vix.Group) ! {
			g.get(TestRoute.list_users, ok_handler)!
			g.post(TestRoute.create_user, ok_handler)!
			g.get(TestRoute.user, ok_handler)!
			g.get(TestRoute.files, ok_handler)!
		})!
		r.get(TestRoute.health, ok_handler)!
		r.get(TestRoute.internal, ok_handler)!
		r.get(TestRoute.document, ok_handler)!
		r.get('/anon', ok_handler)!
		r.get('/named', ok_handler, name: 'named_health')!
	})!
	return app
}

fn list_users_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'List users'
		tags:      ['users']
		query:     query[TestQuery]()
		headers:   header[TestHeaders]()
		cookies:   cookie[TestCookies]()
		responses: [
			response[[]TestUser](status: 200),
			response[TestUser](status: 200, content_type: 'application/xml'),
			response[Problem](status: 400),
		]
	)!
}

fn create_user_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Create user'
		tags:      ['users']
		requests:  [
			request[TestCreate](description: 'User payload'),
			form[TestCreate](description: 'User payload'),
			multipart[TestUpload](description: 'User payload'),
		]
		responses: [
			response[TestUser](status: 201, headers: [
				response_header[int]('X-Rate-Limit',
					description: 'Remaining requests'
					required:    true
				),
			]),
			response[TestUser](status: 201, content_type: 'application/xml'),
			response[Problem](status: 422),
		]
	)!
}

fn user_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Show user'
		path:      path[TestParams]()
		responses: [
			response[TestUser](status: 200),
			response[Problem](status: 404),
		]
	)!
}

fn files_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		responses: [response[Empty](status: 204)]
	)!
}

fn health_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		responses: [response[Empty](status: 200)]
	)!
}

fn document_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'OpenAPI document'
		responses: [response[Empty](status: 200)]
	)!
}

fn anon_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Anonymous route'
		responses: [response[Empty](status: 200)]
	)!
}

fn named_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		summary:   'Named route'
		responses: [response[Empty](status: 200)]
	)!
}

fn complete_doc(app &vix.App) !Doc {
	mut doc := new(app,
		title:       'Test API'
		version:     '2.0.0'
		description: 'A "quoted" API\nwith lines'
	)
	doc.generate(TestRoute.list_users, list_users_gen)!
	doc.generate(TestRoute.create_user, create_user_gen)!
	doc.generate(TestRoute.user, user_gen)!
	doc.generate(TestRoute.files, files_gen)!
	doc.generate(TestRoute.health, health_gen)!
	doc.generate(TestRoute.document, document_gen)!
	doc.generate('named_health', named_gen)!
	doc.generate_at(.get, '/anon', anon_gen)!
	doc.skip(TestRoute.internal)!
	return doc
}

fn generator_with(opts OperationOpts) Generator {
	return fn [opts] (mut doc Doc, route vix.RouteInfo) ! {
		doc.operation(route, opts)!
	}
}

fn failing_after_add(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		responses: [response[Empty](status: 200)]
	)!
	return error('boom')
}

fn no_operation_gen(mut doc Doc, route vix.RouteInfo) ! {
	_ = doc
	_ = route
}

fn nested_skip_gen(mut doc Doc, route vix.RouteInfo) ! {
	doc.operation(route,
		responses: [response[Empty]()]
	)!
	doc.skip(TestRoute.internal)!
}

fn test_build_emits_paths_schemas_and_constraints() ! {
	app := new_test_app()!
	document := complete_doc(app)!.build()!
	out := document.json
	assert out.contains('"openapi": "3.1.0"'), out
	assert out.contains('"title": "Test API"'), out
	assert out.contains('\\"quoted\\"'), out
	assert out.contains('"paths"'), out
	assert out.contains('"/api/v1/users"'), out
	assert out.contains('"/api/v1/users/{id}"'), out
	assert out.contains('"/api/v1/files/{rest}"'), out
	assert out.contains('"/health"'), out
	assert out.contains('"/named"'), out
	assert out.contains('"/anon"'), out
	assert out.contains('"/internal"') == false, out
	assert out.contains('"get": {'), out
	assert out.contains('"post": {'), out
	assert out.contains('"name": "id"'), out
	assert out.contains('"name": "rest"'), out
	assert out.contains('"name": "page"'), out
	assert out.contains('"name": "filter.tag"'), out
	assert out.contains('"name": "tags"'), out
	assert out.contains('"in": "header"'), out
	assert out.contains('"in": "cookie"'), out
	assert out.contains('"minimum": 1'), out
	assert out.contains('"required"'), out
	assert out.contains('"minLength": 3'), out
	assert out.contains('"maxLength": 32'), out
	assert out.contains('"minimum": 13'), out
	assert out.contains('"maximum": 120'), out
	assert out.contains('"format": "email"'), out
	assert out.contains('"format": "uuid"'), out
	assert out.contains('"format": "uri"'), out
	assert out.contains('"pattern": "^[A-Z]+$"'), out
	assert out.contains('"enum"'), out
	assert out.contains('"x-vix-custom"'), out
	assert out.contains('"x-vix-same-as"'), out
	assert out.contains('"x-vix-required-if"'), out
	assert out.contains('"minItems": 1'), out
	assert out.contains('"maxItems": 3'), out
	assert out.contains('"if": {'), out
	assert out.contains('"const": "admin"'), out
	assert out.contains('"then": {'), out
	assert out.contains('"components"'), out
	assert out.contains('"openapi.TestUser"'), out
	assert out.contains('"$ref": "#/components/schemas/openapi.TestUser"'), out
	assert out.contains('"application/json"'), out
	assert out.contains('"application/x-www-form-urlencoded"'), out
	assert out.contains('"multipart/form-data"'), out
	assert out.contains('"application/xml"'), out
	assert out.contains('"201"'), out
	assert out.contains('"422"'), out
	assert out.contains('"X-Rate-Limit"'), out
	assert out.contains('"204"'), out
	assert out.contains('"No Content"'), out
	assert out.contains('"operationId": "openapi.TestRoute.health"'), out
	assert out.contains('"operationId": "named_health"'), out
	assert out.contains('"operationId": "get_anon"'), out
	_ := jsondoc.parse(out.bytes())!
}

fn test_optional_fields_are_nullable_and_required_optional_is_not() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[TestOptional]()]
	}))!
	out := doc.build()!.json
	assert out.contains('"type": [\n'), out
	assert out.contains('"string",\n'), out
	assert out.contains('"null"'), out
	assert out.contains('"age"'), out
	assert out.contains('"anyOf"'), out
	assert out.contains('"$ref": "#/components/schemas/openapi.TestNested"'), out
}

fn test_generate_at_needs_the_full_group_path() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate_at(.get, '/users', generator_with(OperationOpts{
		responses: [response[Empty]()]
	})) {
		assert false, 'a relative path must not match a grouped route'
	} else {
		assert err.msg().contains('/users'), err.msg()
	}
	doc.generate_at(.get, '/api/v1/users', generator_with(OperationOpts{
		responses: [response[Empty]()]
	}))!
	out := doc.build()!.json
	assert out.contains('"/api/v1/users"'), out
}

fn test_generate_and_skip_reject_bad_targets() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate('', health_gen) {
		assert false, 'an empty route name must fail'
	} else {
		assert err.msg().contains('must not be empty'), err.msg()
	}
	if _ := doc.generate('missing', health_gen) {
		assert false, 'an unknown route name must fail'
	} else {
		assert err.msg().contains('is not registered'), err.msg()
	}
	if _ := doc.generate_at(.unknown, '/health', health_gen) {
		assert false, 'the unknown method must fail'
	} else {
		assert err.msg().contains('unknown method'), err.msg()
	}
	if _ := doc.generate_at(.get, 'health', health_gen) {
		assert false, 'a path without a leading slash must fail'
	} else {
		assert err.msg().contains('must start with /'), err.msg()
	}
	doc.generate(TestRoute.health, health_gen)!
	if _ := doc.generate(TestRoute.health, health_gen) {
		assert false, 'a duplicate generator must fail'
	} else {
		assert err.msg().contains('already generated'), err.msg()
	}
	if _ := doc.skip(TestRoute.health) {
		assert false, 'skipping a generated route must fail'
	} else {
		assert err.msg().contains('already generated'), err.msg()
	}
	doc.skip(TestRoute.internal)!
	if _ := doc.skip(TestRoute.internal) {
		assert false, 'a duplicate skip must fail'
	} else {
		assert err.msg().contains('already skipped'), err.msg()
	}
	if _ := doc.generate(TestRoute.internal, health_gen) {
		assert false, 'generating a skipped route must fail'
	} else {
		assert err.msg().contains('is skipped'), err.msg()
	}
	if _ := doc.skip_at(.get, '/missing') {
		assert false, 'skipping an unknown route must fail'
	} else {
		assert err.msg().contains('is not registered'), err.msg()
	}
}

fn test_failed_generator_rolls_back_operations() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate(TestRoute.health, failing_after_add) {
		assert false, 'a failing generator must fail'
	} else {
		assert err.msg().contains('boom'), err.msg()
		assert err.msg().contains('GET /health'), err.msg()
	}
	// The failed operation was rolled back, so the route can be generated again.
	doc.generate(TestRoute.health, health_gen)!
	mut doc2 := new(app, allow_undocumented: true)
	if _ := doc2.generate(TestRoute.health, no_operation_gen) {
		assert false, 'a generator that adds no operation must fail'
	} else {
		assert err.msg().contains('must add exactly one operation'), err.msg()
	}
	doc2.generate(TestRoute.health, health_gen)!
}

fn test_generator_cannot_attach_or_skip_another_route() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate(TestRoute.health, nested_skip_gen) {
		assert false, 'a generator must not skip another route'
	} else {
		assert err.msg().contains('must not skip another route'), err.msg()
	}
	// The failed operation was rolled back and internal is still not skipped.
	doc.generate(TestRoute.health, health_gen)!
	doc.generate(TestRoute.internal, health_gen)!
}

fn test_generator_must_add_the_operation_for_its_own_route() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	other := app.route_for(TestRoute.health)!
	wrong := fn [other] (mut d Doc, route vix.RouteInfo) ! {
		_ = route
		d.operation(other,
			responses: [response[Empty]()]
		)!
	}
	if _ := doc.generate(TestRoute.user, wrong) {
		assert false, 'a generator adding an operation for another route must fail'
	} else {
		assert err.msg().contains('added an operation for GET /health'), err.msg()
	}
	// The wrong operation was rolled back too.
	doc.generate(TestRoute.health, health_gen)!
	doc.generate(TestRoute.user, user_gen)!
}

fn test_build_strict_coverage_skip_and_allow_undocumented() ! {
	app := new_test_app()!
	mut doc := new(app)
	doc.generate(TestRoute.health, health_gen)!
	if _ := doc.build() {
		assert false, 'missing routes must fail the strict build'
	} else {
		assert err.msg().contains('missing from the document'), err.msg()
		assert err.msg().contains('GET /api/v1/users'), err.msg()
	}
	// skip makes an intentionally undocumented route explicit.
	mut doc2 := new(app)
	doc2.generate(TestRoute.health, health_gen)!
	doc2.skip(TestRoute.list_users)!
	doc2.skip(TestRoute.create_user)!
	doc2.skip(TestRoute.user)!
	doc2.skip(TestRoute.files)!
	doc2.skip(TestRoute.internal)!
	doc2.skip(TestRoute.document)!
	doc2.skip('named_health')!
	doc2.skip_at(.get, '/anon')!
	_ = doc2.build()!
	// allow_undocumented accepts the rest without skip.
	mut doc3 := new(app, allow_undocumented: true)
	doc3.generate(TestRoute.health, health_gen)!
	_ = doc3.build()!
}

fn test_build_rejects_duplicate_operation_ids() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	doc.generate(TestRoute.health, generator_with(OperationOpts{
		operation_id: 'duplicate'
		responses:    [response[Empty]()]
	}))!
	doc.generate(TestRoute.internal, generator_with(OperationOpts{
		operation_id: 'duplicate'
		responses:    [response[Empty]()]
	}))!
	if _ := doc.build() {
		assert false, 'duplicate operationId must fail build'
	} else {
		assert err.msg().contains('operationId'), err.msg()
	}
}

fn test_operation_rejects_bad_declarations() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	bad := fn (mut d Doc, route vix.RouteInfo) ! {
		d.operation(route, OperationOpts{})!
	}
	if _ := doc.generate(TestRoute.health, bad) {
		assert false, 'an operation without a response must fail'
	} else {
		assert err.msg().contains('at least one response'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[Empty](status: 99)]
	})) {
		assert false, 'an invalid status must fail'
	} else {
		assert err.msg().contains('invalid status'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[Empty](status: 200), response[Empty](status: 200)]
	})) {
		assert false, 'a duplicate empty response must fail'
	} else {
		assert err.msg().contains('without a body twice'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[Empty](status: 204, content_type: 'bad')]
	})) {
		assert false, 'an invalid media type must fail'
	} else {
		assert err.msg().contains('invalid media type'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [
			response[TestUser](status: 200, description: 'One'),
			response[TestUser](status: 200, description: 'Two', content_type: 'application/xml'),
		]
	})) {
		assert false, 'conflicting descriptions for one status must fail'
	} else {
		assert err.msg().contains('conflicting descriptions'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[TestUser](status: 204)]
	})) {
		assert false, 'a body on 204 must fail'
	} else {
		assert err.msg().contains('must not have a body'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[TestUser](status: 200), response[Empty](status: 200)]
	})) {
		assert false, 'the same status with and without a body must fail'
	} else {
		assert err.msg().contains('both with and without a body'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		requests:  [request[TestCreate](), request[TestCreate]()]
		responses: [response[Empty]()]
	})) {
		assert false, 'duplicate request media type must fail'
	} else {
		assert err.msg().contains('request media type'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		requests:  [request[TestCreate](), form[TestCreate](required: false)]
		responses: [response[Empty]()]
	})) {
		assert false, 'conflicting request required flags must fail'
	} else {
		assert err.msg().contains('conflicting required flags'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		requests:  [
			request[TestCreate](description: 'One'),
			form[TestCreate](description: 'Two'),
		]
		responses: [response[Empty]()]
	})) {
		assert false, 'conflicting request descriptions must fail'
	} else {
		assert err.msg().contains('conflicting descriptions'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		query:     query[int]()
		responses: [response[Empty]()]
	})) {
		assert false, 'a scalar query DTO must fail'
	} else {
		assert err.msg().contains('must be a struct'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		query:     query[TestQueryArray]()
		responses: [response[Empty]()]
	})) {
		assert false, 'a query array of objects must fail'
	} else {
		assert err.msg().contains('array of scalars'), err.msg()
	}
	if _ := doc.generate(TestRoute.user, generator_with(OperationOpts{
		path:      path[TestQuery]()
		responses: [response[Empty]()]
	})) {
		assert false, 'a path DTO field that is not a placeholder must fail'
	} else {
		assert err.msg().contains('not a placeholder'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[Empty](status_key: '2xx')]
	})) {
		assert false, 'a malformed status key must fail'
	} else {
		assert err.msg().contains('invalid status key'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[Empty](status: 201, status_key: 'default')]
	})) {
		assert false, 'status and status_key together must fail'
	} else {
		assert err.msg().contains('cannot set both'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [
			response[Empty](
				status:  200
				headers: [response_header[Problem]('X-Bad', ResponseHeaderOpts{})]
			),
		]
	})) {
		assert false, 'an object response header schema must fail'
	} else {
		assert err.msg().contains('scalar'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [
			response[Empty](
				status:  200
				headers: [response_header[int]('bad header', ResponseHeaderOpts{})]
			),
		]
	})) {
		assert false, 'an invalid response header name must fail'
	} else {
		assert err.msg().contains('valid header name'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [
			response[Empty](status: 200, headers: [
				response_header[int]('X-A', ResponseHeaderOpts{}),
				response_header[int]('X-A', ResponseHeaderOpts{}),
			]),
		]
	})) {
		assert false, 'duplicate response headers must fail'
	} else {
		assert err.msg().contains('declares header'), err.msg()
	}
	doc.generate(TestRoute.health, health_gen)!
	if _ := doc.generate(TestRoute.health, health_gen) {
		assert false, 'a duplicate generator must fail'
	} else {
		assert err.msg().contains('already generated'), err.msg()
	}
}

fn test_request_and_response_propagate_schema_errors() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		requests:  [request[TestBadSchema](RequestOpts{})]
		responses: [response[Empty]()]
	})) {
		assert false, 'a malformed request schema must fail operation'
	} else {
		assert err.msg().contains('Min 10 greater than Max 1'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		responses: [response[TestBadSchema](ResponseOpts{})]
	})) {
		assert false, 'a malformed response schema must fail operation'
	} else {
		assert err.msg().contains('Min 10 greater than Max 1'), err.msg()
	}
}

fn test_schema_overrides_and_reusable_field_metadata() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	email_meta := field('email',
		description: 'Primary email'
		example:     'ada@example.com'
		examples:    ['grace@example.com']
		format:      'email'
	)
	doc.schema[TestUser](
		title:       'User'
		description: 'A user record'
		deprecated:  true
		read_only:   true
		write_only:  false
		default:     '{"id":1,"username":"ada","email":"ada@example.com","age":36,"role":"user","website":"https://example.com","token":"00000000-0000-0000-0000-000000000000","code":"ABC","secret":"x","confirm":"ada","admin":"x","tags":["a"],"avatar":""}'
		example:     '{"id":1,"username":"ada","email":"ada@example.com","age":36,"role":"user","website":"https://example.com","token":"00000000-0000-0000-0000-000000000000","code":"ABC","secret":"x","confirm":"ada","admin":"x","tags":["a"],"avatar":""}'
		fields:      [
			email_meta,
			field('age', description: 'Age in years', default: '18', example: '36'),
			field('avatar', description: 'Profile picture', format: 'binary'),
		]
	)!
	doc.schema[TestCreate](
		description: 'New user'
		fields:      [email_meta]
	)!
	doc.schema[TestUpload](
		description: 'Upload'
		fields:      [
			field('title', description: 'Upload title'),
			file('avatar', description: 'File bytes'),
		]
	)!
	doc.generate(TestRoute.create_user, create_user_gen)!
	out := doc.build()!.json
	assert out.contains('"title": "User"'), out
	assert out.contains('"description": "A user record"'), out
	assert out.contains('"deprecated": true'), out
	assert out.contains('"readOnly": true'), out
	assert out.contains('"description": "Primary email"'), out
	assert out.contains('"example": "ada@example.com"'), out
	assert out.contains('"grace@example.com"'), out
	assert out.contains('"default": 18'), out
	assert out.contains('"example": 36'), out
	assert out.contains('"format": "binary"'), out
	assert out.contains('"description": "File bytes"'), out
	assert out.contains('"description": "New user"'), out
	_ := jsondoc.parse(out.bytes())!

	// Reusing one FieldOpts in two schemas is independent.
	if _ := doc.schema[TestUser](fields: [field('missing')]) {
		assert false, 'a duplicate schema declaration must fail'
	} else {
		assert err.msg().contains('already declared'), err.msg()
	}
	mut doc2 := new(app, allow_undocumented: true)
	if _ := doc2.schema[TestUser](fields: [field('missing')]) {
		assert false, 'an unknown field must fail'
	} else {
		assert err.msg().contains('not a field'), err.msg()
	}
	if _ := doc2.schema[TestUser](fields: [field('age', default: 'old')]) {
		assert false, 'an invalid numeric default must fail'
	} else {
		assert err.msg().contains('expected an integer'), err.msg()
	}
	if _ := doc2.schema[TestUser](fields: [file('age')]) {
		assert false, 'a file on a non-string field must fail'
	} else {
		assert err.msg().contains('not a string'), err.msg()
	}
	if _ := doc2.schema[int](fields: []) {
		assert false, 'a scalar schema override must fail'
	} else {
		assert err.msg().contains('must be a struct'), err.msg()
	}
}

fn test_document_metadata_servers_tags_and_security() ! {
	app := new_test_app()!
	app.configure(base_url: 'https://api.example.com/')
	mut doc := new(app,
		title:              'Meta API'
		version:            '1.2.3'
		summary:            'Summary'
		description:        'Description'
		terms_of_service:   'https://example.com/terms'
		contact:            Contact{
			name:  'Team'
			url:   'https://example.com'
			email: 'team@example.com'
		}
		license:            License{
			name:       'MIT'
			identifier: 'MIT'
		}
		tags:               [
			Tag{
				name:          'users'
				description:   'Users'
				external_docs: ExternalDocs{
					url:         'https://example.com/docs'
					description: 'Docs'
				}
			},
		]
		external_docs:      ExternalDocs{
			url:         'https://example.com/docs'
			description: 'Docs'
		}
		security_schemes:   [
			api_key('apiKey', 'X-API-Key', .header),
			http_bearer('bearer', 'JWT'),
			http_basic('basic'),
			oauth2('oauth', OAuthFlows{
				authorization_code: OAuthFlow{
					authorization_url: 'https://example.com/auth'
					token_url:         'https://example.com/token'
					scopes:            [
						OAuthScope{
							name:        'read'
							description: 'Read users'
						},
					]
				}
			}),
			open_id_connect('oidc', 'https://example.com/.well-known/openid-configuration'),
			mutual_tls('mtls'),
		]
		security:           [security_requirement('bearer', []), security_all([])]
		allow_undocumented: true
	)
	doc.generate(TestRoute.health, generator_with(OperationOpts{
		security:  []
		responses: [response[Empty](status: 200)]
	}))!
	out := doc.build()!.json
	assert out.contains('"servers"'), out
	assert out.contains('"url": "https://api.example.com"'), out
	assert out.contains('"summary": "Summary"'), out
	assert out.contains('"termsOfService": "https://example.com/terms"'), out
	assert out.contains('"contact"'), out
	assert out.contains('"license"'), out
	assert out.contains('"identifier": "MIT"'), out
	assert out.contains('"tags"'), out
	assert out.contains('"externalDocs"'), out
	assert out.contains('"securitySchemes"'), out
	assert out.contains('"type": "apiKey"'), out
	assert out.contains('"in": "header"'), out
	assert out.contains('"type": "http"'), out
	assert out.contains('"bearerFormat": "JWT"'), out
	assert out.contains('"type": "oauth2"'), out
	assert out.contains('"authorizationCode"'), out
	assert out.contains('"authorizationUrl": "https://example.com/auth"'), out
	assert out.contains('"tokenUrl": "https://example.com/token"'), out
	assert out.contains('"read": "Read users"'), out
	assert out.contains('"type": "openIdConnect"'), out
	assert out.contains('"type": "mutualTLS"'), out
	assert out.contains('"security": []'), out
	assert out.contains('"security": [\n'), out
	assert out.contains('"bearer": []'), out
	assert out.contains('{}'), out
	_ := jsondoc.parse(out.bytes())!
}

fn test_servers_default_to_base_url_and_explicit_servers_override() ! {
	app := new_test_app()!
	app.configure(base_url: 'https://api.example.com/')
	mut doc := new(app, allow_undocumented: true)
	out := doc.build()!.json
	assert out.contains('"url": "https://api.example.com"'), out
	mut doc2 := new(app,
		allow_undocumented: true
		servers:            [Server{ url: 'https://other.example.com' }]
	)
	out2 := doc2.build()!.json
	assert out2.contains('"url": "https://other.example.com"'), out2
	assert !out2.contains('https://api.example.com'), out2
}

fn test_document_metadata_validation() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	doc = new(app,
		allow_undocumented: true
		contact:            Contact{ url: 'api.example.com' }
	)
	if _ := doc.build() {
		assert false, 'a relative contact URL must fail'
	} else {
		assert err.msg().contains('contact url'), err.msg()
	}
	mut doc2 := new(app,
		allow_undocumented: true
		license:            License{ url: 'https://example.com/license' }
	)
	if _ := doc2.build() {
		assert false, 'a license without a name must fail'
	} else {
		assert err.msg().contains('license name'), err.msg()
	}
	mut doc3 := new(app,
		allow_undocumented: true
		license:            License{
			name:       'MIT'
			identifier: 'MIT'
			url:        'https://example.com/license'
		}
	)
	if _ := doc3.build() {
		assert false, 'a license with identifier and url must fail'
	} else {
		assert err.msg().contains('both identifier and url'), err.msg()
	}
	mut doc_terms := new(app,
		allow_undocumented: true
		terms_of_service:   'example.com/terms'
	)
	if _ := doc_terms.build() {
		assert false, 'a relative terms of service URL must fail'
	} else {
		assert err.msg().contains('terms of service'), err.msg()
	}
	mut doc4 := new(app,
		allow_undocumented: true
		servers:            [
			Server{
				url:       'https://{env}.example.com'
				variables: [
					ServerVariable{
						name:    'env'
						default: 'prod'
						values:  ['api', 'staging']
					},
				]
			},
		]
	)
	if _ := doc4.build() {
		assert false, 'a server default outside enum values must fail'
	} else {
		assert err.msg().contains('not one of its values'), err.msg()
	}
	mut doc5 := new(app,
		allow_undocumented: true
		security_schemes:   [api_key('key', '', .header)]
	)
	if _ := doc5.build() {
		assert false, 'an apiKey scheme without a parameter name must fail'
	} else {
		assert err.msg().contains('parameter name'), err.msg()
	}
	mut doc_bad_scheme_name := new(app,
		allow_undocumented: true
		security_schemes:   [http_basic('bad name')]
	)
	if _ := doc_bad_scheme_name.build() {
		assert false, 'an invalid security scheme name must fail'
	} else {
		assert err.msg().contains('security scheme name'), err.msg()
	}
	mut doc6 := new(app,
		allow_undocumented: true
		security_schemes:   [http_scheme('http', '')]
	)
	if _ := doc6.build() {
		assert false, 'an HTTP scheme without a scheme name must fail'
	} else {
		assert err.msg().contains('needs a scheme'), err.msg()
	}
	mut doc7 := new(app,
		allow_undocumented: true
		security_schemes:   [oauth2('oauth', OAuthFlows{})]
	)
	if _ := doc7.build() {
		assert false, 'an OAuth2 scheme without flows must fail'
	} else {
		assert err.msg().contains('at least one flow'), err.msg()
	}
	mut doc8 := new(app,
		allow_undocumented: true
		security_schemes:   [
			oauth2('oauth', OAuthFlows{
				password: OAuthFlow{
					authorization_url: 'https://example.com/auth'
				}
			}),
		]
	)
	if _ := doc8.build() {
		assert false, 'an OAuth2 password flow without token URL must fail'
	} else {
		assert err.msg().contains('token URL'), err.msg()
	}
	mut doc9 := new(app,
		allow_undocumented: true
		security:           [security_requirement('missing', [])]
	)
	if _ := doc9.build() {
		assert false, 'an unknown security scheme must fail'
	} else {
		assert err.msg().contains('unknown security scheme'), err.msg()
	}
	mut doc10 := new(app,
		allow_undocumented: true
		security_schemes:   [http_bearer('bearer', 'JWT')]
		security:           [security_requirement('bearer', ['read'])]
	)
	if _ := doc10.build() {
		assert false, 'scopes on a bearer scheme must fail'
	} else {
		assert err.msg().contains('does not use them'), err.msg()
	}
	mut doc11 := new(app,
		allow_undocumented: true
		security_schemes:   [
			oauth2('oauth', OAuthFlows{
				authorization_code: OAuthFlow{
					authorization_url: 'https://example.com/auth'
					token_url:         'https://example.com/token'
					scopes:            [
						OAuthScope{
							name:        'read'
							description: 'Read'
						},
					]
				}
			}),
		]
		security:           [security_requirement('oauth', ['read', 'read'])]
	)
	if _ := doc11.build() {
		assert false, 'duplicate scopes in one requirement must fail'
	} else {
		assert err.msg().contains('lists scope'), err.msg()
	}
}

fn test_parameters_response_status_keys_and_response_headers() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	doc.schema[TestQuery](
		fields: [field('page', description: 'Page number', example: '2')]
	)!
	doc.schema[TestParams](
		fields: [field('id', description: 'User id', example: '42')]
	)!
	doc.generate(TestRoute.user, generator_with(OperationOpts{
		query:     query[TestQuery]()
		path:      path[TestParams]()
		headers:   header[TestHeaders]()
		cookies:   cookie[TestCookies]()
		responses: [
			response[TestUser](status_key: '2XX', headers: [
				response_header[[]string]('X-Tags', description: 'Tags'),
			]),
			response[Problem](status_key: 'default', headers: [
				response_header[int]('X-Rate-Limit', description: 'Remaining'),
			]),
		]
	}))!
	out := doc.build()!.json
	assert out.contains('"description": "Page number"'), out
	assert out.contains('"example": 2'), out
	assert out.contains('"description": "User id"'), out
	assert out.contains('"example": 42'), out
	assert out.contains('"in": "query"'), out
	assert out.contains('"in": "path"'), out
	assert out.contains('"in": "header"'), out
	assert out.contains('"in": "cookie"'), out
	assert out.contains('"2XX"'), out
	assert out.contains('"default"'), out
	assert out.contains('"headers"'), out
	assert out.contains('"X-Tags"'), out
	assert out.contains('"X-Rate-Limit"'), out
	_ := jsondoc.parse(out.bytes())!
}

fn test_header_and_cookie_parameters_must_be_scalar() ! {
	app := new_test_app()!
	mut doc := new(app, allow_undocumented: true)
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		headers:   header[TestUser]()
		responses: [response[Empty]()]
	})) {
		assert false, 'object header fields must fail'
	} else {
		assert err.msg().contains('must be a scalar'), err.msg()
	}
	if _ := doc.generate(TestRoute.health, generator_with(OperationOpts{
		cookies:   cookie[TestUser]()
		responses: [response[Empty]()]
	})) {
		assert false, 'object cookie fields must fail'
	} else {
		assert err.msg().contains('must be a scalar'), err.msg()
	}
}

fn test_operation_rejects_normalized_path_collisions() ! {
	app := vix.new(&TestState{})
	app.routes(fn (mut r vix.Router) ! {
		r.get('/files/{*rest}', ok_handler)!
		r.get('/files/{rest}', ok_handler)!
	})!
	mut doc := new(app, allow_undocumented: true)
	doc.generate_at(.get, '/files/{*rest}', generator_with(OperationOpts{
		responses: [response[Empty]()]
	}))!
	if _ := doc.generate_at(.get, '/files/{rest}', generator_with(OperationOpts{
		responses: [response[Empty]()]
	})) {
		assert false, 'two routes normalizing to one OpenAPI path must fail'
	} else {
		assert err.msg().contains('after path normalization'), err.msg()
	}
}

fn test_non_finite_float_metadata_is_rejected() ! {
	if _ := raw_value('nan', .float) {
		assert false, 'a non-finite float must not be accepted'
	} else {
		assert err.msg().contains('finite'), err.msg()
	}
}

fn test_document_write_serves_json() ! {
	mut state := &DocumentState{}
	app := vix.new(state)
	app.routes(fn (mut r vix.Router) ! {
		r.get(TestRoute.document, fn (mut c vix.Ctx) ! {
			c.app[DocumentState]().document.write(mut c)!
		})!
	})!
	mut doc := new(app)
	doc.generate(TestRoute.document, document_gen)!
	state.document = doc.build()!
	mut c := test.new(app)
	r := c.get('/openapi.json')
	assert r.status() == 200, r.text()
	assert r.header(.content_type).starts_with('application/json'), r.header(.content_type)
	assert r.text().contains('"openapi": "3.1.0"'), r.text()
}

fn test_header_and_cookie_names_follow_the_http_token_rule() {
	assert valid_header_name('X-Request-Id')
	assert !valid_header_name('X Bad')
	assert valid_cookie_name('session_id')
	assert !valid_cookie_name('session:id')
	assert !valid_cookie_name('session id')
}
