module validate

import sync
import vix
import vix.test

struct Address {
	city   string @[Required; MinLen(2)]
	street string
}

struct Signup {
	name     string @[Required; MinLen(2); MaxLen(20)]
	email    string @[Required; Email]
	age      int    @[Min(13); Max(120)]
	nickname ?string
	address  Address
}

struct FlatSignup {
	name  string @[Required; MinLen(2); MaxLen(20)]
	email string @[Required; Email]
	age   int    @[Min(13); Max(120)]
}

struct Tag {
	name string @[Required; MinLen(2)]
}

struct ArrayDto {
	tags  []string @[MaxLen(2)]
	items []Tag
}

struct ContextDto {
	username string @[Custom('context')]
}

struct SignupWithCustom {
	username string @[Required; Custom('username')]
	code     string @[Custom('no_space'); Custom('no_space')]
}

struct CrossDto {
	password string @[Required; MinLen(6)]
	confirm  string @[SameAs('password')]
	role     string
	code     string @[RequiredIf(field: 'role', value: 'admin')]
}

struct RequiredIntDto {
	age int @[Required; Min(0)]
}

struct RoleIntDto {
	role string
	age  int @[RequiredIf(field: 'role', value: 'admin')]
}

struct BadBounds {
	age int @[Min(10); Max(1)]
}

struct BadTarget {
	a string @[SameAs('missing')]
}

@[heap]
struct AppState {}

fn app_with(handler vix.Handler) !&vix.App {
	app := vix.new(&AppState{})
	app.routes(fn [handler] (mut r vix.Router) ! {
		r.post('/signup', handler)!
		r.get('/search', handler)!
	})!
	return app
}

fn custom_validators() map[string]CustomValidator {
	return {
		'username': fn (value string, _ FieldContext) ! {
			if value.len < 3 {
				return error('must be at least 3 characters')
			}
		}
		'no_space': fn (value string, _ FieldContext) ! {
			if value.contains(' ') {
				return error('must not contain spaces')
			}
		}
	}
}

fn test_schema_describes_fields_and_nested() {
	s := schema[Signup]()!
	assert s.name == 'validate.Signup'
	assert s.fields.len == 5
	name := s.fields[0]
	assert name.kind == .string
	assert name.required
	assert name.has_min_len && name.min_len == 2
	assert name.has_max_len && name.max_len == 20
	email := s.fields[1]
	assert email.email
	age := s.fields[2]
	assert age.kind == .int
	assert age.has_min && age.min == 13
	assert age.has_max && age.max == 120
	addr := s.fields[4]
	assert addr.kind == .object
	assert addr.fields.len == 2
}

fn test_schema_describes_array_items() {
	s := schema[ArrayDto]()!
	items := s.fields[1]
	assert items.kind == .array
	assert !isnil(items.items)
	assert items.items.kind == .object
	assert items.items.fields.len == 1
	assert items.items.fields[0].name == 'name'
}

fn test_schema_rejects_malformed_rules() {
	schema[BadBounds]() or {
		assert err.msg().contains('Min 10 greater than Max 1')
		return
	}
	assert false, 'expected malformed bounds to fail'
}

fn test_schema_rejects_unknown_cross_field_target() {
	schema[BadTarget]() or {
		assert err.msg().contains('unknown field `missing`')
		return
	}
	assert false, 'expected unknown target to fail'
}

fn test_unknown_custom_validator_is_a_500_config_error() {
	new_set({}).validate(SignupWithCustom{
		username: 'ada'
		code:     'ok'
	}) or {
		if err is vix.HttpError {
			assert err.status == 500
			assert err.code == 'invalid_schema'
			assert err.message.contains('unknown custom validator')
		} else {
			assert false
		}
		return
	}
	assert false, 'expected unknown custom validator to fail'
	new_set(custom_validators()).validate(SignupWithCustom{
		username: 'ada'
		code:     'ok'
	})!
}

fn test_validate_collects_every_field_error() {
	value := Signup{
		name:    ''
		email:   'not-an-email'
		age:     10
		address: Address{
			city: 'London'
		}
	}
	new_set(custom_validators()).validate(value) or {
		if err is vix.HttpError {
			assert err.status == 422
			assert err.code == 'validation_failed'
			assert err.fields.len == 3
			assert err.fields[0].field == 'name'
			assert err.fields[0].code == 'required'
			assert err.fields[1].field == 'email'
			assert err.fields[1].code == 'email'
			assert err.fields[2].field == 'age'
			assert err.fields[2].code == 'min'
		} else {
			assert false, 'expected HttpError, got ${typeof(err).name}'
		}
		return
	}
	assert false, 'expected validation to fail'
}

fn test_validate_accepts_a_valid_dto() {
	new_set(custom_validators()).validate(Signup{
		name:    'Ada'
		email:   'ada@example.com'
		age:     36
		address: Address{
			city: 'London'
		}
	})!
}

fn test_validate_reports_nested_paths() {
	value := Signup{
		name:    'Ada'
		email:   'ada@example.com'
		age:     36
		address: Address{
			city: 'L'
		}
	}
	new_set(custom_validators()).validate(value) or {
		if err is vix.HttpError {
			assert err.fields.len == 1
			assert err.fields[0].field == 'address.city'
			assert err.fields[0].code == 'min_len'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected nested city to fail'
}

fn test_custom_validator_runs_and_reports_its_code() {
	new_set(custom_validators()).validate(SignupWithCustom{
		username: 'ab'
		code:     'a b'
	}) or {
		if err is vix.HttpError {
			assert err.fields.len == 2
			assert err.fields[0].field == 'username'
			assert err.fields[0].code == 'username'
			assert err.fields[1].field == 'code'
			assert err.fields[1].code == 'no_space'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected custom validators to fail'
}

fn test_custom_validator_receives_field_context() {
	set := new_set({
		'context': CustomValidator(fn (value string, ctx FieldContext) ! {
			assert ctx.field == 'username'
			assert ctx.kind == .string
			assert ctx.dto == 'validate.ContextDto'
			if value == 'bad' {
				return error('bad value')
			}
		})
	})
	set.validate(ContextDto{
		username: 'good'
	})!
	set.validate(ContextDto{
		username: 'bad'
	}) or {
		if err is vix.HttpError {
			assert err.fields[0].code == 'context'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected context validator failure'
}

struct OrderItem {
	name string @[Required]
	qty  int    @[Required; Min(1)]
}

struct OrderDto {
	items []OrderItem @[MinLen(1)]
}

struct EscapedKeyDto {
	name string @[Required; json: 'name']
}

struct SameAsTypedDto {
	a ?string
	b string @[SameAs('a')]
}

struct SameAsMixedDto {
	a int
	b string @[SameAs('a')]
}

struct OptionalProfile {
	city string @[Required; MinLen(2)]
	zip  ?string
}

struct OptionalNestedDto {
	profile ?OptionalProfile
	backup  ?OptionalProfile @[Required]
	tags    ?[]Tag           @[MinLen(1)]
	note    string
}

struct OptionalRuleInner {
	kind string
	code string @[RequiredIf(field: 'kind', value: 'strict')]
}

struct OptionalRuleDto {
	inner ?OptionalRuleInner
}

struct OptionalItemsDto {
	items []?Tag
}

struct OptionalScalarsDto {
	values []?int
}

struct SurrogateKeyDto {
	name string @[Required; json: '😀']
}

struct SmallQueryDto {
	small i8
	u     u8
	items []i8
}

struct LocalizedDto {
	name    string @[Required; MinLen(3)]
	role    string @[OneOf('admin'); OneOf('user')]
	age     int    @[Min(18)]
	confirm string @[SameAs('name')]
	note    string @[RequiredIf(field: 'role', value: 'admin')]
}

struct BadPatternDto {
	code string @[Pattern('[')]
}

struct BuiltinRulesDto {
	status string @[OneOf('draft'); OneOf('published')]
	id     string @[UUID]
	site   string @[URL]
	code   string @[Pattern('^[A-Z]{2}[0-9]{2}$')]
	count  int    @[OneOf('1'); OneOf('2')]
}

struct ArrayRequiredIfItem {
	role string
	age  int @[RequiredIf(field: 'role', value: 'admin')]
}

struct ArrayRequiredIfDto {
	items []ArrayRequiredIfItem
}

fn test_cross_field_rules() {
	new_set({}).validate(CrossDto{
		password: 'secret1'
		confirm:  'secret2'
		role:     'admin'
	}) or {
		if err is vix.HttpError {
			assert err.fields.len == 2
			assert err.fields[0].field == 'confirm'
			assert err.fields[0].code == 'same_as'
			assert err.fields[1].field == 'code'
			assert err.fields[1].code == 'required'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected cross-field errors'
	new_set({}).validate(CrossDto{
		password: 'secret1'
		confirm:  'secret1'
		role:     'user'
	})!
}

fn test_json_binds_and_validates() {
	set := new_set(custom_validators())
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		user := set.bind_json[Signup](mut c)!
		c.resp.json(user)
	})!
	mut client := test.new(app)
	r := client.json(Signup{
		name:    'Ada'
		email:   'ada@example.com'
		age:     36
		address: Address{
			city: 'London'
		}
	}).post('/signup')
	assert r.status() == 200, r.text()
	user := r.json[Signup]()!
	assert user.name == 'Ada'
}

fn test_json_missing_required_key_and_nested_paths() {
	set := new_set(custom_validators())
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		set.json[Signup](mut c.req)!
		c.resp.text('ok')
	})!
	mut client := test.new(app)
	r := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"age":36,"address":{"city":""}}'.bytes()).post('/signup')
	assert r.status() == 422, r.text()
	body := r.text()
	assert body.contains('"code":"validation_failed"'), body
	assert body.contains('"field":"name"'), body
	assert body.contains('"field":"email"'), body
	assert body.contains('"field":"address.city"'), body
	assert !body.contains('"field":"name","code":"required","message":"is required"},{"field":"name"'), body
}

fn test_json_required_int_uses_presence_not_value() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[RequiredIntDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{}'.bytes()).post('/signup')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"age"'), missing.text()
	present := client.header(.content_type, 'application/json').body('{"age":0}'.bytes()).post('/signup')
	assert present.status() == 200, present.text()
}

fn test_json_required_if_uses_presence_for_numbers() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[RoleIntDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"role":"admin"}'.bytes()).post('/signup')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"age"'), missing.text()
	present := client.header(.content_type, 'application/json').body('{"role":"admin","age":0}'.bytes()).post('/signup')
	assert present.status() == 200, present.text()
	not_required := client.header(.content_type, 'application/json').body('{"role":"user"}'.bytes()).post('/signup')
	assert not_required.status() == 200, not_required.text()
}

fn test_json_malformed_body_stays_400() {
	set := new_set(custom_validators())
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		set.json[Signup](mut c.req)!
		c.resp.text('ok')
	})!
	mut client := test.new(app)
	r := client.header(.content_type, 'application/json').body('{"name":'.bytes()).post('/signup')
	assert r.status() == 400, r.text()
	assert r.text().contains('invalid_json'), r.text()
}

fn test_query_binds_and_validates() {
	set := new_set(custom_validators())
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		user := set.query[FlatSignup](c.req)!
		c.resp.json(user)
	})!
	mut client := test.new(app)
	r := client.header(.accept, 'application/problem+json').get('/search?name=Ada&email=ada%40example.com&age=36')
	assert r.status() == 200, r.text()
	user := r.json[FlatSignup]()!
	assert user.name == 'Ada'
	assert user.age == 36
}

fn test_query_reports_required_and_type_errors() {
	set := new_set(custom_validators())
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		set.query[FlatSignup](c.req)!
		c.resp.text('ok')
	})!
	mut client := test.new(app)
	r := client.header(.accept, 'application/problem+json').get('/search?age=nope')
	assert r.status() == 422, r.text()
	body := r.text()
	assert body.contains('"field":"name"'), body
	assert body.contains('"field":"email"'), body
	assert body.contains('"field":"age"'), body
}

fn test_form_binds_and_validates() {
	set := new_set(custom_validators())
	app := vix.new(&AppState{})
	app.routes(fn [set] (mut r vix.Router) ! {
		r.post('/signup', fn [set] (mut c vix.Ctx) ! {
			user := set.form[FlatSignup](mut c.req)!
			c.resp.json(user)
		})!
	})!
	mut client := test.new(app)
	r := client.form({
		'name':  'Ada'
		'email': 'ada@example.com'
		'age':   '36'
	}).post('/signup')
	assert r.status() == 200, r.text()
	user := r.json[FlatSignup]()!
	assert user.name == 'Ada'
}

fn test_form_reports_missing_required() {
	set := new_set(custom_validators())
	app := vix.new(&AppState{})
	app.routes(fn [set] (mut r vix.Router) ! {
		r.post('/signup', fn [set] (mut c vix.Ctx) ! {
			set.form[FlatSignup](mut c.req)!
			c.resp.text('ok')
		})!
	})!
	mut client := test.new(app)
	r := client.header(.accept, 'application/problem+json').form({
		'age': '36'
	}).post('/signup')
	assert r.status() == 422, r.text()
	assert r.text().contains('"field":"name"'), r.text()
}

fn test_query_and_form_bind_nested_dotted_fields() {
	set := new_set(custom_validators())
	app := vix.new(&AppState{})
	app.routes(fn [set] (mut r vix.Router) ! {
		r.get('/q', fn [set] (mut c vix.Ctx) ! {
			user := set.query[Signup](c.req)!
			c.resp.json(user)
		})!
		r.post('/f', fn [set] (mut c vix.Ctx) ! {
			user := set.form[Signup](mut c.req)!
			c.resp.json(user)
		})!
	})!
	mut client := test.new(app)
	q := client.get('/q?name=Ada&email=ada%40example.com&age=36&address.city=London')
	assert q.status() == 200, q.text()
	assert q.json[Signup]()!.address.city == 'London'
	f := client.form({
		'name':         'Ada'
		'email':        'ada@example.com'
		'age':          '36'
		'address.city': 'London'
	}).post('/f')
	assert f.status() == 200, f.text()
	assert f.json[Signup]()!.address.city == 'London'
}

fn test_query_and_form_bind_arrays_and_required_if() {
	set := new_set({})
	app := vix.new(&AppState{})
	app.routes(fn [set] (mut r vix.Router) ! {
		r.get('/q', fn [set] (mut c vix.Ctx) ! {
			value := set.bind_query[ArrayDto](c)!
			c.resp.json(value)
		})!
		r.post('/f', fn [set] (mut c vix.Ctx) ! {
			value := set.bind_form[ArrayDto](mut c)!
			c.resp.json(value)
		})!
	})!
	mut client := test.new(app)
	q := client.get('/q?tags=a&tags=b&items[0].name=alpha&items[1].name=beta')
	assert q.status() == 200, q.text()
	qv := q.json[ArrayDto]()!
	assert qv.tags == ['a', 'b']
	assert qv.items.len == 2
	assert qv.items[1].name == 'beta'
	f := client.header(.content_type, 'application/x-www-form-urlencoded').body('tags[]=x&tags[]=y&items[0].name=alpha'.bytes()).post('/f')
	assert f.status() == 200, f.text()
	fv := f.json[ArrayDto]()!
	assert fv.tags == ['x', 'y']
	assert fv.items.len == 1
	assert fv.items[0].name == 'alpha'

	role_app := vix.new(&AppState{})
	role_app.routes(fn [set] (mut r vix.Router) ! {
		r.post('/role', fn [set] (mut c vix.Ctx) ! {
			value := set.bind_form[RoleIntDto](mut c)!
			c.resp.json(value)
		})!
	})!
	mut role_client := test.new(role_app)
	missing := role_client.header(.accept, 'application/problem+json').form({
		'role': 'admin'
	}).post('/role')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"age"'), missing.text()
}

fn test_json_required_inside_array_elements_and_escaped_keys() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		order := set.json[OrderDto](mut c.req)!
		c.resp.json(order)
	})!
	mut client := test.new(app)
	missing_name := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"items":[{"qty":2}]}'.bytes()).post('/signup')
	assert missing_name.status() == 422, missing_name.text()
	assert missing_name.text().contains('"field":"items[0].name"'), missing_name.text()
	missing_qty := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"items":[{"name":"x"}]}'.bytes()).post('/signup')
	assert missing_qty.status() == 422, missing_qty.text()
	assert missing_qty.text().contains('"field":"items[0].qty"'), missing_qty.text()
	valid := client.header(.content_type, 'application/json').body('{"items":[{"name":"x","qty":2}]}'.bytes()).post('/signup')
	assert valid.status() == 200, valid.text()

	escaped_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[EscapedKeyDto](mut c.req)!
		c.resp.json(value)
	})!
	mut escaped_client := test.new(escaped_app)
	escaped := escaped_client.header(.content_type, 'application/json').body('{"\\u006eame":"Ada"}'.bytes()).post('/signup')
	assert escaped.status() == 200, escaped.text()
	assert escaped.json[EscapedKeyDto]()!.name == 'Ada'
}

fn test_json_required_if_inside_array_elements() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[ArrayRequiredIfDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"items":[{"role":"admin"}]}'.bytes()).post('/signup')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"items[0].age"'), missing.text()
	ok := client.header(.content_type, 'application/json').body('{"items":[{"role":"admin","age":0}]}'.bytes()).post('/signup')
	assert ok.status() == 200, ok.text()
}

fn test_same_as_compares_typed_values() {
	set := new_set({})
	set.validate(SameAsTypedDto{
		a: none
		b: ''
	}) or {
		if err is vix.HttpError {
			assert err.fields[0].code == 'same_as'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected none and empty string to differ'
}

fn test_same_as_rejects_mixed_types() {
	set := new_set({})
	set.validate(SameAsMixedDto{
		a: 1
		b: '1'
	}) or {
		if err is vix.HttpError {
			assert err.fields[0].code == 'same_as'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected int and string to differ'
}

fn test_builtin_one_of_uuid_url_pattern() {
	set := new_set({})
	desc := schema[BuiltinRulesDto]()!
	assert desc.fields[0].one_of == ['draft', 'published']
	assert desc.fields[1].uuid
	assert desc.fields[2].url
	assert desc.fields[3].pattern == '^[A-Z]{2}[0-9]{2}$'
	assert desc.fields[4].one_of == ['1', '2']
	set.validate(BuiltinRulesDto{
		status: 'draft'
		id:     '550e8400-e29b-41d4-a716-446655440000'
		site:   'https://example.com/path'
		code:   'AB12'
		count:  2
	})!
	set.validate(BuiltinRulesDto{
		status: 'archived'
		id:     'not-a-uuid'
		site:   'ftp://example.com'
		code:   'ab12'
		count:  3
	}) or {
		if err is vix.HttpError {
			codes := err.fields.map(it.code)
			assert 'one_of' in codes
			assert 'uuid' in codes
			assert 'url' in codes
			assert 'pattern' in codes
			assert err.fields.len == 5
		} else {
			assert false
		}
		return
	}
	assert false, 'expected builtin rule failures'
}

fn issue_param_i64(issue Issue, name string) ?i64 {
	for p in issue.params {
		if p.name == name {
			if p.value is i64 {
				return p.value
			}
		}
	}
	return none
}

fn issue_param_string(issue Issue, name string) ?string {
	for p in issue.params {
		if p.name == name {
			if p.value is string {
				return p.value
			}
		}
	}
	return none
}

fn test_message_resolver_receives_typed_params_and_keeps_default_fallback() {
	set := new_set({})
	localized := set.with_messages(fn (issue Issue) string {
		if issue.code == 'validation_failed' {
			if count := issue_param_i64(issue, 'count') {
				return 'ошибок: ${count}'
			}
		}
		if issue.code == 'min' {
			if limit := issue_param_i64(issue, 'min') {
				return if limit == 1 {
					'минимум 1'
				} else if limit >= 2 && limit <= 4 {
					'минимум ${limit}'
				} else {
					'минимум ${limit}'
				}
			}
		}
		if issue.code == 'min_len' {
			if limit := issue_param_i64(issue, 'min_len') {
				if actual := issue_param_i64(issue, 'len') {
					return 'длина ${actual} меньше ${limit}'
				}
			}
		}
		if issue.code == 'one_of' {
			if count := issue_param_i64(issue, 'count') {
				if allowed := issue_param_string(issue, 'allowed') {
					return 'нужно одно из ${count}: ${allowed}'
				}
			}
		}
		if issue.code == 'same_as' {
			if other := issue_param_string(issue, 'other') {
				return 'должно совпадать с ${other}'
			}
		}
		if issue.code == 'required' {
			if other := issue_param_string(issue, 'other') {
				if value := issue_param_string(issue, 'value') {
					return 'обязательно при ${other}=${value}'
				}
			}
		}
		return ''
	})
	value := LocalizedDto{
		name:    'ab'
		role:    'bad'
		age:     12
		confirm: 'x'
		note:    ''
	}
	localized.validate(value) or {
		if err is vix.HttpError {
			mut messages := []string{}
			for field in err.fields {
				messages << field.message
			}
			assert messages.contains('длина 2 меньше 3')
			assert messages.contains('нужно одно из 2: `admin`, `user`')
			assert messages.contains('минимум 18')
			assert messages.contains('должно совпадать с name')
			assert messages.len == 4
			assert err.message == 'ошибок: 4'
		} else {
			assert false
		}
		// The original Set keeps the built-in English messages.
		set.validate(value) or {
			if err is vix.HttpError {
				mut english := []string{}
				for f in err.fields {
					english << f.message
				}
				assert english.contains('must be at least 3 characters')
			} else {
				assert false
			}
		}
		return
	}
	assert false, 'expected localized validation errors'

	// A resolver that returns '' falls back to the built-in message.
	fallback := set.with_messages(fn (issue Issue) string {
		if issue.code == 'min' {
			return 'минимум'
		}
		return ''
	})
	fallback.validate(LocalizedDto{
		name:    'ada'
		role:    'admin'
		age:     1
		confirm: 'ada'
		note:    'x'
	}) or {
		if err is vix.HttpError {
			assert err.fields[0].message == 'минимум'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected min error'

	// RequiredIf carries the condition field and value as params.
	localized.validate(LocalizedDto{
		name:    'ada'
		role:    'admin'
		age:     20
		confirm: 'ada'
		note:    ''
	}) or {
		if err is vix.HttpError {
			assert err.fields[0].code == 'required'
			assert err.fields[0].message == 'обязательно при role=admin'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected required_if error'
}

fn test_invalid_pattern_is_a_500_schema_error() {
	mut schema_rejected := false
	schema[BadPatternDto]() or {
		schema_rejected = true
		assert err.msg().contains('invalid Pattern')
	}
	assert schema_rejected, 'expected schema to reject an invalid Pattern'
	set := new_set({})
	set.validate(BadPatternDto{
		code: 'x'
	}) or {
		if err is vix.HttpError {
			assert err.status == 500
			assert err.code == 'invalid_schema'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected invalid pattern schema error'
}

fn test_query_rejects_out_of_range_narrow_integers() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_query[SmallQueryDto](c)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	bad_i8 := client.header(.accept, 'application/problem+json').get('/search?small=200')
	assert bad_i8.status() == 422, bad_i8.text()
	assert bad_i8.text().contains('"field":"small","code":"invalid"'), bad_i8.text()
	bad_u8 := client.header(.accept, 'application/problem+json').get('/search?u=300')
	assert bad_u8.status() == 422, bad_u8.text()
	assert bad_u8.text().contains('"field":"u","code":"invalid"'), bad_u8.text()
	bad_array := client.header(.accept, 'application/problem+json').get('/search?items=1&items=200')
	assert bad_array.status() == 422, bad_array.text()
	assert bad_array.text().contains('"field":"items","code":"invalid"'), bad_array.text()
	ok := client.get('/search?small=-128&u=255&items=-128&items=127')
	assert ok.status() == 200, ok.text()
}

fn test_array_lengths_and_nested_array_items_are_validated() {
	new_set({}).validate(ArrayDto{
		tags:  ['a', 'b', 'c']
		items: [Tag{
			name: 'x'
		}]
	}) or {
		if err is vix.HttpError {
			assert err.fields.len == 2
			assert err.fields[0].field == 'tags'
			assert err.fields[0].code == 'max_len'
			assert err.fields[1].field == 'items[0].name'
			assert err.fields[1].code == 'min_len'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected array and nested item errors'
}

fn test_optional_field_may_be_absent() {
	new_set(custom_validators()).validate(Signup{
		name:    'Ada'
		email:   'ada@example.com'
		age:     36
		address: Address{
			city: 'London'
		}
	})!
}

fn test_error_renderer_writes_fields_in_problem_body() {
	err := validation_error([
		vix.FieldError{
			field:   'name'
			code:    'required'
			message: 'is required'
		},
	])
	assert err.status == 422
	assert err.code == 'validation_failed'
	assert err.fields.len == 1
	text := err_problem(err)!
	assert text.contains('"fields":[{"field":"name","code":"required","message":"is required"}]'), text
}

fn err_problem(err vix.HttpError) !string {
	app := vix.new(&AppState{})
	app.routes(fn [err] (mut r vix.Router) ! {
		r.get('/fail', fn [err] (mut c vix.Ctx) ! {
			return err
		})!
	})!
	mut client := test.new(app)
	r := client.header(.accept, 'application/problem+json').get('/fail')
	return r.text()
}

fn test_optional_nested_struct_and_array_validation() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[OptionalNestedDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing_backup := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"note":"ok"}'.bytes()).post('/signup')
	assert missing_backup.status() == 422, missing_backup.text()
	assert missing_backup.text().contains('"field":"backup","code":"required"'), missing_backup.text()
	missing_city := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"backup":{"city":"Paris"},"profile":{}}'.bytes()).post('/signup')
	assert missing_city.status() == 422, missing_city.text()
	assert missing_city.text().contains('"field":"profile.city","code":"required"'), missing_city.text()
	bad_tag := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"backup":{"city":"Paris"},"tags":[{"name":"x"}]}'.bytes()).post('/signup')
	assert bad_tag.status() == 422, bad_tag.text()
	assert bad_tag.text().contains('"field":"tags[0].name"'), bad_tag.text()
	missing_tag_name := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"backup":{"city":"Paris"},"tags":[{}]}'.bytes()).post('/signup')
	assert missing_tag_name.status() == 422, missing_tag_name.text()
	assert missing_tag_name.text().contains('"field":"tags[0].name","code":"required"'), missing_tag_name.text()
	empty_tags := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"backup":{"city":"Paris"},"tags":[]}'.bytes()).post('/signup')
	assert empty_tags.status() == 422, empty_tags.text()
	assert empty_tags.text().contains('"field":"tags","code":"min_len"'), empty_tags.text()
	valid := client.header(.content_type, 'application/json').body('{"profile":{"city":"London"},"backup":{"city":"Paris"},"tags":[{"name":"ok"}]}'.bytes()).post('/signup')
	assert valid.status() == 200, valid.text()
	nulls := client.header(.content_type, 'application/json').body('{"backup":{"city":"Paris"},"profile":null,"tags":null}'.bytes()).post('/signup')
	assert nulls.status() == 200, nulls.text()
	value := valid.json[OptionalNestedDto]()!
	assert value.profile?.city == 'London'
	assert value.tags?.len == 1
}

fn test_optional_nested_struct_and_array_schema_and_direct_validation() {
	descriptor := schema[OptionalNestedDto]()!
	mut profile := FieldSchema{}
	mut backup := FieldSchema{}
	mut tags := FieldSchema{}
	for field in descriptor.fields {
		if field.name == 'profile' {
			profile = field
		} else if field.name == 'backup' {
			backup = field
		} else if field.name == 'tags' {
			tags = field
		}
	}
	assert profile.kind == .object
	assert profile.fields.len == 2
	assert backup.kind == .object
	assert backup.fields.len == 2
	assert tags.kind == .array
	assert !isnil(tags.items)
	assert tags.items.fields.len == 1
	new_set({}).validate(OptionalNestedDto{}) or {
		if err is vix.HttpError {
			assert err.fields.len == 1
			assert err.fields[0].field == 'backup'
			assert err.fields[0].code == 'required'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected missing required optional struct to fail'
	new_set({}).validate(OptionalNestedDto{
		backup:  OptionalProfile{
			city: 'Paris'
		}
		profile: OptionalProfile{
			city: 'X'
		}
	}) or {
		if err is vix.HttpError {
			assert err.fields.len == 1
			assert err.fields[0].field == 'profile.city'
			assert err.fields[0].code == 'min_len'
		} else {
			assert false
		}
		return
	}
	assert false, 'expected nested optional struct error'
	new_set({}).validate(OptionalNestedDto{
		backup: OptionalProfile{
			city: 'Paris'
		}
	})!
}

fn test_query_binds_optional_nested_struct_and_array() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_query[OptionalNestedDto](c)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing := client.header(.accept, 'application/problem+json').get('/search?note=ok')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"backup","code":"required"'), missing.text()
	missing_city := client.header(.accept, 'application/problem+json').get('/search?backup.city=Paris&profile.city=X')
	assert missing_city.status() == 422, missing_city.text()
	assert missing_city.text().contains('"field":"profile.city"'), missing_city.text()
	ok := client.get('/search?backup.city=Paris&profile.city=London&tags[0].name=ok')
	assert ok.status() == 200, ok.text()
	value := ok.json[OptionalNestedDto]()!
	assert value.profile?.city == 'London'
	assert value.tags?.len == 1
}

fn test_form_binds_optional_nested_struct() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_form[OptionalNestedDto](mut c)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	ok := client.form({
		'backup.city':  'Paris'
		'profile.city': 'London'
	}).post('/signup')
	assert ok.status() == 200, ok.text()
	value := ok.json[OptionalNestedDto]()!
	assert value.profile?.city == 'London'
	assert value.backup?.city == 'Paris'
}

fn test_json_escaped_surrogate_pair_key_is_required() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[SurrogateKeyDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	r := client.header(.content_type, 'application/json').body('{"\\ud83d\\ude00":"Ada"}'.bytes()).post('/signup')
	assert r.status() == 200, r.text()
	assert r.json[SurrogateKeyDto]()!.name == 'Ada'
}

fn test_pattern_cache_reuses_compiled_expression() {
	cache := new_pattern_cache()
	first := compile_pattern('^[A-Z]+$', cache)
	second := compile_pattern('^[A-Z]+$', cache)
	assert first.err == ''
	assert second.err == ''
	assert first == second
	bad_first := compile_pattern('[', cache)
	bad_second := compile_pattern('[', cache)
	assert bad_first.err != ''
	assert bad_second.err == bad_first.err
	set := new_set({})
	valid := BuiltinRulesDto{
		status: 'draft'
		id:     '550e8400-e29b-41d4-a716-446655440000'
		site:   'https://example.com/path'
		code:   'AB12'
		count:  1
	}
	set.validate(valid)!
	set.validate(valid)!
}

fn test_optional_nested_required_if() {
	set := new_set({})
	app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[OptionalRuleDto](mut c.req)!
		c.resp.json(value)
	})!
	mut client := test.new(app)
	missing := client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"inner":{"kind":"strict"}}'.bytes()).post('/signup')
	assert missing.status() == 422, missing.text()
	assert missing.text().contains('"field":"inner.code","code":"required"'), missing.text()
	ok := client.header(.content_type, 'application/json').body('{"inner":{"kind":"strict","code":"x"}}'.bytes()).post('/signup')
	assert ok.status() == 200, ok.text()
	lax := client.header(.content_type, 'application/json').body('{"inner":{"kind":"lax"}}'.bytes()).post('/signup')
	assert lax.status() == 200, lax.text()
	absent := client.header(.content_type, 'application/json').body('{}'.bytes()).post('/signup')
	assert absent.status() == 200, absent.text()
	query_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_query[OptionalRuleDto](c)!
		c.resp.json(value)
	})!
	mut query_client := test.new(query_app)
	query_missing := query_client.header(.accept, 'application/problem+json').get('/search?inner.kind=strict')
	assert query_missing.status() == 422, query_missing.text()
	assert query_missing.text().contains('"field":"inner.code","code":"required"'), query_missing.text()
}

fn test_query_and_form_bind_array_of_optional_structs() {
	set := new_set({})
	query_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_query[OptionalItemsDto](c)!
		c.resp.json(value)
	})!
	mut query_client := test.new(query_app)
	query := query_client.get('/search?items[0].name=ok&items[1].name=yes')
	assert query.status() == 200, query.text()
	query_value := query.json[OptionalItemsDto]()!
	assert query_value.items.len == 2
	if first := query_value.items[0] {
		assert first.name == 'ok'
	} else {
		assert false, 'expected first item'
	}
	if second := query_value.items[1] {
		assert second.name == 'yes'
	} else {
		assert false, 'expected second item'
	}
	form_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_form[OptionalItemsDto](mut c)!
		c.resp.json(value)
	})!
	mut form_client := test.new(form_app)
	form := form_client.form({
		'items[0].name': 'ok'
	}).post('/signup')
	assert form.status() == 200, form.text()
	form_value := form.json[OptionalItemsDto]()!
	assert form_value.items.len == 1
	if first := form_value.items[0] {
		assert first.name == 'ok'
	} else {
		assert false, 'expected form item'
	}
	json_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.json[OptionalItemsDto](mut c.req)!
		c.resp.json(value)
	})!
	mut json_client := test.new(json_app)
	json := json_client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"items":[null,{"name":"ok"}]}'.bytes()).post('/signup')
	assert json.status() == 200, json.text()
	json_value := json.json[OptionalItemsDto]()!
	assert json_value.items.len == 2
	assert json_value.items[0] == none
	if second := json_value.items[1] {
		assert second.name == 'ok'
	} else {
		assert false, 'expected second JSON item'
	}
	json_bad := json_client.header(.accept, 'application/problem+json').header(.content_type, 'application/json').body('{"items":[{}]}'.bytes()).post('/signup')
	assert json_bad.status() == 422, json_bad.text()
	assert json_bad.text().contains('"field":"items[0].name","code":"required"'), json_bad.text()
}

fn cache_worker(set Set, value BuiltinRulesDto, wg &sync.WaitGroup) {
	for _ in 0 .. 50 {
		_ := set.required_tree[BuiltinRulesDto]()
		set.validate(value) or { panic(err.msg()) }
	}
	wg.done()
}

fn test_caches_are_concurrency_safe() {
	set := new_set({})
	value := BuiltinRulesDto{
		status: 'draft'
		id:     '550e8400-e29b-41d4-a716-446655440000'
		site:   'https://example.com/path'
		code:   'AB12'
		count:  1
	}
	wg := sync.new_waitgroup()
	for _ in 0 .. 8 {
		wg.add(1)
		spawn cache_worker(set, value, wg)
	}
	wg.wait()
}

fn test_query_binds_array_of_optional_scalars() {
	set := new_set({})
	query_app := app_with(fn [set] (mut c vix.Ctx) ! {
		value := set.bind_query[OptionalScalarsDto](c)!
		c.resp.json(value)
	})!
	mut client := test.new(query_app)
	valid := client.get('/search?values[]=1&values[]=2')
	assert valid.status() == 200, valid.text()
	value := valid.json[OptionalScalarsDto]()!
	assert value.values.len == 2
	if first := value.values[0] {
		assert first == 1
	} else {
		assert false, 'expected first scalar'
	}
	if second := value.values[1] {
		assert second == 2
	} else {
		assert false, 'expected second scalar'
	}
	invalid := client.header(.accept, 'application/problem+json').get('/search?values[]=1&values[]=bad')
	assert invalid.status() == 422, invalid.text()
	assert invalid.text().contains('"field":"values","code":"invalid"'), invalid.text()
}
