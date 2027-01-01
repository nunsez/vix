module validate

import json2
import regex
import strconv
import sync
import vix

// Required marks a field as mandatory. JSON checks key presence, query/form
// check the parameter, and `validate` rejects an empty string, an empty array
// or a `none` option.
@[attribute: 'field']
pub struct Required {}

// Min sets the inclusive lower bound of a numeric field.
@[attribute: 'field']
pub struct Min {
pub:
	value i64
}

// Max sets the inclusive upper bound of a numeric field.
@[attribute: 'field']
pub struct Max {
pub:
	value i64
}

// MinLen sets the inclusive minimum length of a string (in runes) or array.
@[attribute: 'field']
pub struct MinLen {
pub:
	value int
}

// MaxLen sets the inclusive maximum length of a string (in runes) or array.
@[attribute: 'field']
pub struct MaxLen {
pub:
	value int
}

// Email marks a string field as an email address.
@[attribute: 'field']
pub struct Email {}

// UUID marks a string field as a hyphenated UUID.
@[attribute: 'field']
pub struct UUID {}

// URL marks a string field as an http(s) URL.
@[attribute: 'field']
pub struct URL {}

// Pattern requires a string field to match the whole regular expression. An
// invalid expression is a 500 invalid_schema configuration error at validation
// time and a startup error from schema[T].
@[attribute: 'field']
pub struct Pattern {
pub:
	value string
}

// OneOf restricts a scalar field to the listed textual values. The attribute
// is repeatable: `@[validate.OneOf('draft'); validate.OneOf('published')]`.
@[attribute: 'field'; repeatable]
pub struct OneOf {
pub:
	value string
}

// Custom names an application validator. The attribute is repeatable, so a
// field can list several validators.
@[attribute: 'field'; repeatable]
pub struct Custom {
pub:
	name string
}

// SameAs requires a field to equal another field of the same DTO.
@[attribute: 'field']
pub struct SameAs {
pub:
	field string
}

// RequiredIf makes a field mandatory when another field has the given textual
// value, for example `@[validate.RequiredIf(field: 'role', value: 'admin')]`.
@[attribute: 'field'; repeatable]
pub struct RequiredIf {
pub:
	field string
	value string
}

// ParamValue is a typed value attached to a validation issue. Numeric values
// stay numeric so a message resolver can pass them to plural rules instead of
// parsing the rendered message.
pub type ParamValue = bool | f64 | i64 | string

// IssueParam is one named value of a validation issue, such as `min` or
// `allowed`.
pub struct IssueParam {
pub:
	name  string
	value ParamValue
}

// Issue is the language-neutral description of one field failure passed to a
// MessageResolver. `message` is the built-in English text and serves as the
// fallback when no translation exists. The top-level problem summary is also
// passed as an issue: empty `field`, code `validation_failed`, numeric `count`.
pub struct Issue {
pub:
	field   string
	code    string
	message string
	params  []IssueParam
}

// MessageResolver translates a validation issue into the text returned in
// `FieldError.message`. Returning an empty string keeps the built-in message.
// It is called for field issues and for the `validation_failed` summary issue.
pub type MessageResolver = fn (Issue) string

// FieldContext describes the field a custom validator is checking.
pub struct FieldContext {
pub:
	field string
	kind  FieldKind
	dto   string
}

// CustomValidator is a named rule supplied by the application. It receives the
// scalar value as text and the field context, and returns an error whose message
// becomes the field error message.
pub type CustomValidator = fn (string, FieldContext) !

// Set holds the application validators and binds the validation API to them.
// It stores no global state; an application keeps one Set in its App state or
// passes it explicitly. The zero Set has no custom validators.
pub struct Set {
pub:
	custom map[string]CustomValidator
mut:
	cache    &RequiredCache = unsafe { nil }
	patterns &PatternCache  = unsafe { nil }
	messages ?MessageResolver
}

struct RequiredCache {
mut:
	mu    sync.RwMutex
	trees map[string][]RequiredNode
}

fn new_required_cache() &RequiredCache {
	mut cache := &RequiredCache{
		trees: map[string][]RequiredNode{}
	}
	cache.mu.init()
	return cache
}

@[heap]
struct PatternEntry {
mut:
	mu  sync.Mutex
	re  regex.RE
	err string
}

@[heap]
struct PatternCache {
mut:
	mu      sync.RwMutex
	entries map[string]&PatternEntry
}

fn new_pattern_cache() &PatternCache {
	mut cache := &PatternCache{
		entries: map[string]&PatternEntry{}
	}
	cache.mu.init()
	return cache
}

fn compile_pattern(pattern string, cache &PatternCache) &PatternEntry {
	if !isnil(cache) {
		return cache.compile_cached(pattern)
	}
	return compile_pattern_uncached(pattern)
}

fn compile_pattern_uncached(pattern string) &PatternEntry {
	re := regex.regex_opt(pattern) or {
		return &PatternEntry{
			err: err.msg()
		}
	}
	return &PatternEntry{
		re: re
	}
}

fn (mut cache PatternCache) compile_cached(pattern string) &PatternEntry {
	cache.mu.rlock()
	if pattern in cache.entries {
		entry := cache.entries[pattern] or { &PatternEntry{} }
		cache.mu.runlock()
		return entry
	}
	cache.mu.runlock()
	entry := compile_pattern_uncached(pattern)
	cache.mu.lock()
	if pattern in cache.entries {
		existing := cache.entries[pattern] or { entry }
		cache.mu.unlock()
		return existing
	}
	cache.entries[pattern] = entry
	cache.mu.unlock()
	return entry
}

// new_set creates a Set with the given custom validators. Pass an empty map or
// omit the argument for a Set with built-in rules only.
pub fn new_set(custom map[string]CustomValidator) Set {
	return Set{
		custom:   custom
		cache:    new_required_cache()
		patterns: new_pattern_cache()
	}
}

// with_messages returns a copy of the Set that translates validation issues
// through resolver. The custom validators, the required-key cache and the
// compiled-pattern cache are shared with the original Set; the original Set
// keeps its own resolver.
pub fn (s Set) with_messages(resolver MessageResolver) Set {
	mut out := s
	out.messages = resolver
	return out
}

// FieldKind is the scalar or container shape of a schema field.
pub enum FieldKind {
	string
	int
	uint
	float
	bool
	array
	object
	other
}

// FieldSchema is the reusable description of one DTO field. It is what
// `schema` builds once for OpenAPI and startup checks; validation itself uses
// the compiled field loop and does not allocate a descriptor per request.
pub struct FieldSchema {
pub:
	name        string
	json        string
	type_name   string
	kind        FieldKind
	optional    bool
	required    bool
	min         i64
	max         i64
	has_min     bool
	has_max     bool
	min_len     int
	max_len     int
	has_min_len bool
	has_max_len bool
	email       bool
	uuid        bool
	url         bool
	pattern     string
	one_of      []string
	custom      []string
	same_as     string
	required_if []RequiredIf
	fields      []FieldSchema
	items       &FieldSchema = unsafe { nil }
}

// Schema is the descriptor of one DTO type, array or scalar. `fields` describes
// an object, `items` the element of an array, and `kind` the top-level shape.
pub struct Schema {
pub:
	name     string
	kind     FieldKind
	optional bool
	fields   []FieldSchema
	items    &FieldSchema = unsafe { nil }
}

// schema returns the descriptor of `T`. It checks rule shapes, bounds and
// cross-field targets, so a malformed schema is an error at startup rather
// than a silent ignore on the request path.
pub fn schema[T]() !Schema {
	kind := field_kind[T]($zero(T))
	mut optional := false
	mut name := typeof[T]().name
	mut fields := []FieldSchema{}
	mut items := &FieldSchema(unsafe { nil })
	$if T is $option {
		optional = true
		opt := optional_schema($zero(T))!
		fields = opt.fields
		items = opt.items
		if opt.type_name != '' {
			name = opt.type_name
		}
	} $else $if T is $struct {
		fields = schema_fields[T]($zero(T))!
	} $else $if T is $array {
		elem := schema_element($zero(T))!
		items = &elem
	}
	return Schema{
		name:     name
		kind:     kind
		optional: optional
		fields:   fields
		items:    items
	}
}

// validate checks an already decoded or constructed value and returns a 422
// validation_failed error with every invalid field.
pub fn (s Set) validate[T](value T) ! {
	validate_with[T](value, s.custom, s.patterns, s.messages)!
}

// validate checks an already decoded or constructed value with no custom
// validators.
pub fn validate[T](value T) ! {
	new_set({}).validate[T](value)!
}

// json decodes a JSON body into `T`, checks required keys and field rules and
// returns the value. Malformed JSON stays the framework's 400 invalid_json;
// a decoded body that breaks the schema is a 422 validation_failed with
// structured `fields`.
pub fn (s Set) json[T](mut req vix.Request) !T {
	body := req.body_str()!
	if body.len == 0 {
		return vix.fail(status: 400, code: 'invalid_json', message: 'the request body is empty')
	}
	value := json2.decode[T](body) or {
		return vix.fail(status: 400, code: 'invalid_json', message: err.msg())
	}
	mut errs := []Issue{}
	$if T is $struct {
		tree := s.required_tree[T]()
		if tree.len > 0 {
			mut scan := JsonTreeScanner{
				body: body
			}
			scan.scan_root(tree)
			for missing in scan.missing {
				if !missing.is_cond {
					errs << required_error(missing.field)
				} else if value_at_path_as_string[T](value, missing.cond_field) == missing.cond_value {
					errs << required_if_error(missing.field, missing.cond_field, missing.cond_value)
				}
			}
		}
	}
	validate_value[T](value, '', s.custom, s.patterns, mut errs)!
	if errs.len > 0 {
		return resolved_validation_error(errs, s.messages)
	}
	return value
}

// json decodes and validates a JSON body with no custom validators.
pub fn json[T](mut req vix.Request) !T {
	return new_set({}).json[T](mut req)!
}

// query binds a DTO from the request query string, then checks required fields
// and field rules. Conversion failures and rule failures share the 422
// validation_failed shape.
pub fn (s Set) query[T](req &vix.Request) !T {
	data := parse_query(req.query_string())
	mut errs := []Issue{}
	value := bind_fields[T]($zero(T), data, '', mut errs)
	validate_value[T](value, '', s.custom, s.patterns, mut errs)!
	if errs.len > 0 {
		return resolved_validation_error(errs, s.messages)
	}
	return value
}

// query binds and validates a query DTO with no custom validators.
pub fn query[T](req &vix.Request) !T {
	return new_set({}).query[T](req)!
}

// form binds a DTO from a form body (`application/x-www-form-urlencoded` or
// `multipart/form-data`), then checks required fields and field rules.
pub fn (s Set) form[T](mut req vix.Request) !T {
	f := req.form()!
	mut data := map[string][]string{}
	for field in f.fields {
		mut values := data[field.name] or { []string{} }
		values << field.value
		data[field.name] = values
	}
	mut errs := []Issue{}
	value := bind_fields[T]($zero(T), data, '', mut errs)
	validate_value[T](value, '', s.custom, s.patterns, mut errs)!
	if errs.len > 0 {
		return resolved_validation_error(errs, s.messages)
	}
	return value
}

// form binds and validates a form DTO with no custom validators.
pub fn form[T](mut req vix.Request) !T {
	return new_set({}).form[T](mut req)!
}

// bind_json decodes and validates a JSON DTO directly from a context.
pub fn (s Set) bind_json[T](mut c vix.Ctx) !T {
	return s.json[T](mut c.req)!
}

// bind_json decodes and validates a JSON DTO with no custom validators.
pub fn bind_json[T](mut c vix.Ctx) !T {
	return new_set({}).bind_json[T](mut c)!
}

// bind_query binds and validates a query DTO directly from a context.
pub fn (s Set) bind_query[T](c &vix.Ctx) !T {
	return s.query[T](c.req)!
}

// bind_query binds and validates a query DTO with no custom validators.
pub fn bind_query[T](c &vix.Ctx) !T {
	return new_set({}).bind_query[T](c)!
}

// bind_form binds and validates a form DTO directly from a context.
pub fn (s Set) bind_form[T](mut c vix.Ctx) !T {
	return s.form[T](mut c.req)!
}

// bind_form binds and validates a form DTO with no custom validators.
pub fn bind_form[T](mut c vix.Ctx) !T {
	return new_set({}).bind_form[T](mut c)!
}

// validation_error builds the stable 422 problem an invalid DTO is answered
// with. Duplicate field+code pairs are removed while order is preserved.
pub fn validation_error(errs []vix.FieldError) vix.HttpError {
	fields := dedupe_fields(errs)
	message := if fields.len == 1 {
		'${fields[0].field} ${fields[0].message}'
	} else {
		'${fields.len} fields are invalid'
	}
	for field in fields {
		if field.code == 'invalid_schema' {
			return vix.fail(
				status:  500
				code:    'invalid_schema'
				message: field.message
				fields:  fields
			)
		}
	}
	return vix.fail(
		status:  422
		code:    'validation_failed'
		message: message
		fields:  fields
	)
}

fn resolved_validation_error(errs []Issue, resolver ?MessageResolver) vix.HttpError {
	fields := resolve_issues(errs, resolver)
	if fields.len == 0 {
		return validation_error(fields)
	}
	for field in fields {
		if field.code == 'invalid_schema' {
			return validation_error(fields)
		}
	}
	default_message := if fields.len == 1 {
		'${fields[0].field} ${fields[0].message}'
	} else {
		'${fields.len} fields are invalid'
	}
	mut message := default_message
	if r := resolver {
		translated := r(Issue{
			code:    'validation_failed'
			message: default_message
			params:  [IssueParam{
				name:  'count'
				value: i64(fields.len)
			}]
		})
		if translated != '' {
			message = translated
		}
	}
	return vix.fail(
		status:  422
		code:    'validation_failed'
		message: message
		fields:  fields
	)
}

fn dedupe_fields(errs []vix.FieldError) []vix.FieldError {
	mut seen := map[string]bool{}
	mut out := []vix.FieldError{cap: errs.len}
	for err in errs {
		key := '${err.field}\x00${err.code}'
		if key in seen {
			continue
		}
		seen[key] = true
		out << err
	}
	return out
}

fn dedupe_issues(errs []Issue) []Issue {
	mut seen := map[string]bool{}
	mut out := []Issue{cap: errs.len}
	for err in errs {
		key := '${err.field}\x00${err.code}'
		if key in seen {
			continue
		}
		seen[key] = true
		out << err
	}
	return out
}

fn resolve_issues(errs []Issue, resolver ?MessageResolver) []vix.FieldError {
	issues := dedupe_issues(errs)
	mut out := []vix.FieldError{cap: issues.len}
	for issue in issues {
		mut message := issue.message
		if r := resolver {
			translated := r(issue)
			if translated != '' {
				message = translated
			}
		}
		out << vix.FieldError{
			field:   issue.field
			code:    issue.code
			message: message
		}
	}
	return out
}

struct FieldRules {
mut:
	required    bool
	min         i64
	max         i64
	has_min     bool
	has_max     bool
	min_len     int
	max_len     int
	has_min_len bool
	has_max_len bool
	email       bool
	uuid        bool
	url         bool
	pattern     string
	one_of      []string
	custom      []string
	same_as     string
	required_if []RequiredIf
}

fn schema_fields[T](value T) ![]FieldSchema {
	mut fields := []FieldSchema{}
	$if T is $struct {
		$for field in T.fields {
			mut rules := FieldRules{}
			$for attr in field.attributes {
				$if attr is Required {
					rules.required = true
				} $else $if attr is Min {
					$if field.typ !is int && field.typ !is i8 && field.typ !is i16 && field.typ !is i32 && field.typ !is i64 && field.typ !is u8 && field.typ !is u16 && field.typ !is u32 && field.typ !is u64 && field.typ !is uint && field.typ !is f32 && field.typ !is f64 && field.typ !is ?int && field.typ !is ?i8 && field.typ !is ?i16 && field.typ !is ?i32 && field.typ !is ?i64 && field.typ !is ?u8 && field.typ !is ?u16 && field.typ !is ?u32 && field.typ !is ?u64 && field.typ !is ?uint && field.typ !is ?f32 && field.typ !is ?f64 {
						$compile_error('validate: Min can only be used on numeric fields')
					}
					rules.has_min = true
					rules.min = attr.value
				} $else $if attr is Max {
					$if field.typ !is int && field.typ !is i8 && field.typ !is i16 && field.typ !is i32 && field.typ !is i64 && field.typ !is u8 && field.typ !is u16 && field.typ !is u32 && field.typ !is u64 && field.typ !is uint && field.typ !is f32 && field.typ !is f64 && field.typ !is ?int && field.typ !is ?i8 && field.typ !is ?i16 && field.typ !is ?i32 && field.typ !is ?i64 && field.typ !is ?u8 && field.typ !is ?u16 && field.typ !is ?u32 && field.typ !is ?u64 && field.typ !is ?uint && field.typ !is ?f32 && field.typ !is ?f64 {
						$compile_error('validate: Max can only be used on numeric fields')
					}
					rules.has_max = true
					rules.max = attr.value
				} $else $if attr is MinLen {
					$if field.typ !is string && field.typ !is ?string && field.typ !is $array && field.typ !is $option {
						$compile_error('validate: MinLen can only be used on string or array fields')
					}
					rules.has_min_len = true
					rules.min_len = attr.value
				} $else $if attr is MaxLen {
					$if field.typ !is string && field.typ !is ?string && field.typ !is $array && field.typ !is $option {
						$compile_error('validate: MaxLen can only be used on string or array fields')
					}
					rules.has_max_len = true
					rules.max_len = attr.value
				} $else $if attr is Email {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: Email can only be used on string fields')
					}
					rules.email = true
				} $else $if attr is UUID {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: UUID can only be used on string fields')
					}
					rules.uuid = true
				} $else $if attr is URL {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: URL can only be used on string fields')
					}
					rules.url = true
				} $else $if attr is Pattern {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: Pattern can only be used on string fields')
					}
					if attr.value == '' {
						return error('validate: field `${field.name}` has an empty Pattern')
					}
					rules.pattern = attr.value
				} $else $if attr is OneOf {
					$if field.typ is $array || field.typ is $struct {
						$compile_error('validate: OneOf can only be used on scalar fields')
					}
					rules.one_of << attr.value
				} $else $if attr is Custom {
					$if field.typ is $array || field.typ is $struct {
						$compile_error('validate: Custom can only be used on scalar fields')
					}
					if attr.name == '' {
						return error('validate: field `${field.name}` has an empty custom validator name')
					}
					rules.custom << attr.name
				} $else $if attr is SameAs {
					if attr.field == '' {
						return error('validate: field `${field.name}` has an empty same_as target')
					}
					if !has_field[T](value, attr.field) {
						return error('validate: field `${field.name}` refers to unknown field `${attr.field}` in same_as')
					}
					rules.same_as = attr.field
				} $else $if attr is RequiredIf {
					if attr.field == '' {
						return error('validate: field `${field.name}` has an empty required_if target')
					}
					if !has_field[T](value, attr.field) {
						return error('validate: field `${field.name}` refers to unknown field `${attr.field}` in required_if')
					}
					rules.required_if << RequiredIf{
						field: attr.field
						value: attr.value
					}
				}
			}
			kind := field_kind[field.typ](value.$(field.name))
			check_rules_shape(field.name, kind, rules)!
			if rules.pattern != '' {
				regex.regex_opt(rules.pattern) or {
					return error('validate: field `${field.name}` has invalid Pattern `${rules.pattern}`: ${err.msg()}')
				}
			}
			mut nested_fields := []FieldSchema{}
			mut nested_items := &FieldSchema(unsafe { nil })
			mut type_name := ''
			mut optional := false
			$if field.typ is $option {
				optional = true
				opt := optional_schema(value.$(field.name))!
				nested_fields = opt.fields
				nested_items = opt.items
				type_name = opt.type_name
			} $else $if field.typ is $struct {
				nested_fields = schema_fields[field.typ](value.$(field.name))!
				type_name = type_name_of(value.$(field.name))
			} $else $if field.typ is $array {
				elem := schema_element(value.$(field.name))!
				nested_items = &elem
			}
			fs := FieldSchema{
				name:        field.name
				json:        field_json_name(field.attrs)
				type_name:   type_name
				kind:        kind
				optional:    optional
				required:    rules.required
				min:         rules.min
				max:         rules.max
				has_min:     rules.has_min
				has_max:     rules.has_max
				min_len:     rules.min_len
				max_len:     rules.max_len
				has_min_len: rules.has_min_len
				has_max_len: rules.has_max_len
				email:       rules.email
				uuid:        rules.uuid
				url:         rules.url
				pattern:     rules.pattern
				one_of:      rules.one_of
				custom:      rules.custom
				same_as:     rules.same_as
				required_if: rules.required_if
				fields:      nested_fields
				items:       nested_items
			}
			fields << fs
		}
	}
	return fields
}

fn type_name_of[T](_ T) string {
	return typeof[T]().name
}

fn optional_schema[T](_ ?T) !FieldSchema {
	mut fs := FieldSchema{}
	fs.type_name = type_name_of($zero(T))
	$if T is $struct {
		fs.fields = schema_fields[T]($zero(T))!
	} $else $if T is $array {
		elem := schema_element($zero(T))!
		fs.items = &elem
	}
	return fs
}

fn schema_element[E](items []E) !FieldSchema {
	_ = items
	kind := field_kind[E]($zero(E))
	mut nested_fields := []FieldSchema{}
	mut nested_items := &FieldSchema(unsafe { nil })
	mut type_name := ''
	mut optional := false
	$if E is $option {
		optional = true
		opt := optional_schema($zero(E))!
		nested_fields = opt.fields
		nested_items = opt.items
		type_name = opt.type_name
	} $else $if E is $struct {
		nested_fields = schema_fields[E]($zero(E))!
		type_name = type_name_of($zero(E))
	} $else {
		type_name = type_name_of($zero(E))
	}
	return FieldSchema{
		type_name: type_name
		kind:      kind
		optional:  optional
		fields:    nested_fields
		items:     nested_items
	}
}

fn check_rules_shape(name string, kind FieldKind, rules FieldRules) ! {
	if rules.has_min || rules.has_max {
		if kind != .int && kind != .uint && kind != .float {
			return error('validate: field `${name}` has Min/Max but is not numeric')
		}
		if rules.has_min && rules.has_max && rules.min > rules.max {
			return error('validate: field `${name}` has Min ${rules.min} greater than Max ${rules.max}')
		}
	}
	if rules.has_min_len || rules.has_max_len {
		if kind != .string && kind != .array {
			return error('validate: field `${name}` has MinLen/MaxLen but is not a string or array')
		}
		if rules.has_min_len && rules.min_len < 0 {
			return error('validate: field `${name}` has a negative MinLen')
		}
		if rules.has_max_len && rules.max_len < 0 {
			return error('validate: field `${name}` has a negative MaxLen')
		}
		if rules.has_min_len && rules.has_max_len && rules.min_len > rules.max_len {
			return error('validate: field `${name}` has MinLen ${rules.min_len} greater than MaxLen ${rules.max_len}')
		}
	}
	if rules.email && kind != .string {
		return error('validate: field `${name}` has Email but is not a string')
	}
	if rules.uuid && kind != .string {
		return error('validate: field `${name}` has UUID but is not a string')
	}
	if rules.url && kind != .string {
		return error('validate: field `${name}` has URL but is not a string')
	}
	if rules.pattern != '' && kind != .string {
		return error('validate: field `${name}` has Pattern but is not a string')
	}
	if rules.one_of.len > 0 && kind != .string && kind != .int && kind != .uint
		&& kind != .float && kind != .bool {
		return error('validate: field `${name}` has OneOf but is not a scalar')
	}
	if rules.custom.len > 0 && kind != .string && kind != .int && kind != .uint
		&& kind != .float && kind != .bool {
		return error('validate: field `${name}` has Custom but is not a scalar')
	}
	if rules.same_as != '' && kind != .string && kind != .int && kind != .uint
		&& kind != .float && kind != .bool {
		return error('validate: field `${name}` has SameAs but is not a scalar')
	}
}

fn has_field[T](value T, name string) bool {
	$if T is $struct {
		$for field in T.fields {
			if field.name == name {
				return true
			}
		}
	}
	return false
}

fn field_value_as_string[T](value T, name string) string {
	$if T is $struct {
		$for field in T.fields {
			if field.name == name {
				return value_as_string[field.typ](value.$(field.name))
			}
		}
	}
	return ''
}

struct PathToken {
	name  string
	index int
}

fn parse_path(path string) []PathToken {
	mut tokens := []PathToken{}
	for part in path.split('.') {
		mut name := part
		mut index := -1
		bracket := part.index_u8(`[`)
		if bracket >= 0 {
			name = part[..bracket]
			close := part.index_u8(`]`)
			if close > bracket + 1 {
				index = strconv.parse_int(part[bracket + 1..close], 10, 32) or { -1 }
			}
		}
		tokens << PathToken{
			name:  name
			index: index
		}
	}
	return tokens
}

fn value_at_path_as_string[T](value T, path string) string {
	return value_at_tokens[T](value, parse_path(path), 0)
}

fn value_at_tokens[T](value T, tokens []PathToken, idx int) string {
	$if T is $struct {
		if idx >= tokens.len {
			return ''
		}
		$for field in T.fields {
			if field.name == tokens[idx].name {
				if tokens[idx].index >= 0 {
					$if field.typ is $option {
						return value_at_tokens_option(value.$(field.name), tokens, idx)
					} $else $if field.typ is $array {
						return value_at_array_index(value.$(field.name), tokens, idx)
					}
					return ''
				}
				if idx == tokens.len - 1 {
					return value_as_string[field.typ](value.$(field.name))
				}
				$if field.typ is $option {
					return value_at_tokens_option(value.$(field.name), tokens, idx)
				} $else $if field.typ is $struct {
					return value_at_tokens[field.typ](value.$(field.name), tokens, idx + 1)
				}
				return ''
			}
		}
	}
	return ''
}

fn value_at_tokens_option[T](value ?T, tokens []PathToken, idx int) string {
	if v := value {
		$if T is $struct {
			return value_at_tokens[T](v, tokens, idx + 1)
		} $else $if T is $array {
			return value_at_array_index(v, tokens, idx)
		}
	}
	return ''
}

fn value_at_array_index[E](items []E, tokens []PathToken, idx int) string {
	i := tokens[idx].index
	if i < 0 || i >= items.len {
		return ''
	}
	if idx == tokens.len - 1 {
		return value_as_string[E](items[i])
	}
	return value_at_tokens[E](items[i], tokens, idx + 1)
}

fn field_value_equality[T](value T, name string) string {
	$if T is $struct {
		$for field in T.fields {
			if field.name == name {
				return value_equality_repr[field.typ](value.$(field.name))
			}
		}
	}
	return ''
}

fn value_equality_repr[F](value F) string {
	$if F is ?string {
		if v := value {
			return 's:' + v
		}
		return 'none'
	} $else $if F is string {
		return 's:' + value
	} $else $if F is ?bool {
		if v := value {
			return 'b:' + v.str()
		}
		return 'none'
	} $else $if F is bool {
		return 'b:' + value.str()
	} $else $if F is ?int || F is ?i8 || F is ?i16 || F is ?i32 || F is ?i64 {
		if v := value {
			return 'i:' + i64(v).str()
		}
		return 'none'
	} $else $if F is int || F is i8 || F is i16 || F is i32 || F is i64 {
		return 'i:' + i64(value).str()
	} $else $if F is ?u8 || F is ?u16 || F is ?u32 || F is ?u64 || F is ?uint {
		if v := value {
			return 'u:' + u64(v).str()
		}
		return 'none'
	} $else $if F is u8 || F is u16 || F is u32 || F is u64 || F is uint {
		return 'u:' + u64(value).str()
	} $else $if F is ?f32 || F is ?f64 {
		if v := value {
			return 'f:' + f64(v).str()
		}
		return 'none'
	} $else $if F is f32 || F is f64 {
		return 'f:' + f64(value).str()
	}
	return ''
}

fn value_as_string[F](value F) string {
	$if F is ?string {
		if v := value {
			return v
		}
		return ''
	} $else $if F is string {
		return value
	} $else $if F is ?bool {
		if v := value {
			return v.str()
		}
		return ''
	} $else $if F is bool {
		return value.str()
	} $else $if F is ?int || F is ?i8 || F is ?i16 || F is ?i32 || F is ?i64 {
		if v := value {
			return i64(v).str()
		}
		return ''
	} $else $if F is int || F is i8 || F is i16 || F is i32 || F is i64 {
		return i64(value).str()
	} $else $if F is ?u8 || F is ?u16 || F is ?u32 || F is ?u64 || F is ?uint {
		if v := value {
			return u64(v).str()
		}
		return ''
	} $else $if F is u8 || F is u16 || F is u32 || F is u64 || F is uint {
		return u64(value).str()
	} $else $if F is ?f32 || F is ?f64 {
		if v := value {
			return f64(v).str()
		}
		return ''
	} $else $if F is f32 || F is f64 {
		return f64(value).str()
	}
	return ''
}

fn is_empty_value[F](value F) bool {
	$if F is $option {
		return is_empty_optional(value)
	} $else $if F is string {
		return value == ''
	} $else $if F is $array {
		return value.len == 0
	}
	return false
}

fn is_empty_optional[T](value ?T) bool {
	if v := value {
		$if T is $array {
			return v.len == 0
		}
		$if T is string {
			return v == ''
		}
		return false
	}
	return true
}

fn field_kind[F](value F) FieldKind {
	$if F is $option {
		return field_kind_optional(value)
	} $else $if F is string {
		return .string
	} $else $if F is bool {
		return .bool
	} $else $if F is i8 || F is i16 || F is int || F is i32 || F is i64 {
		return .int
	} $else $if F is u8 || F is u16 || F is u32 || F is u64 || F is uint {
		return .uint
	} $else $if F is f32 || F is f64 {
		return .float
	} $else $if F is $array {
		return .array
	} $else $if F is $struct {
		return .object
	} $else {
		return .other
	}
}

fn field_kind_optional[T](_ ?T) FieldKind {
	$if T is string {
		return .string
	} $else $if T is bool {
		return .bool
	} $else $if T is i8 || T is i16 || T is int || T is i32 || T is i64 {
		return .int
	} $else $if T is u8 || T is u16 || T is u32 || T is u64 || T is uint {
		return .uint
	} $else $if T is f32 || T is f64 {
		return .float
	} $else $if T is $array {
		return .array
	} $else $if T is $struct {
		return .object
	}
	return .other
}

fn field_json_name(attrs []string) string {
	for attr in attrs {
		if attr.starts_with('json:') {
			mut value := attr[5..].trim_space()
			if value.len > 1
				&& ((value[0] == `'` && value[value.len - 1] == `'`)
					|| (value[0] == `"` && value[value.len - 1] == `"`)) {
				value = value[1..value.len - 1]
			}
			if value != '' && value != '-' {
				return value
			}
		}
	}
	return ''
}

fn validate_with[T](value T, custom map[string]CustomValidator, patterns &PatternCache, messages ?MessageResolver) ! {
	mut errs := []Issue{}
	validate_value[T](value, '', custom, patterns, mut errs)!
	if errs.len > 0 {
		return resolved_validation_error(errs, messages)
	}
}

fn validate_value[T](value T, path string, custom map[string]CustomValidator, patterns &PatternCache, mut errs []Issue) ! {
	$if T is $option {
		validate_optional_value(value, path, custom, patterns, mut errs)!
	} $else $if T is $struct {
		$for field in T.fields {
			field_path := if path == '' { field.name } else { '${path}.${field.name}' }
			mut rules := FieldRules{}
			$for attr in field.attributes {
				$if attr is Required {
					rules.required = true
				} $else $if attr is Min {
					$if field.typ !is int && field.typ !is i8 && field.typ !is i16 && field.typ !is i32 && field.typ !is i64 && field.typ !is u8 && field.typ !is u16 && field.typ !is u32 && field.typ !is u64 && field.typ !is uint && field.typ !is f32 && field.typ !is f64 && field.typ !is ?int && field.typ !is ?i8 && field.typ !is ?i16 && field.typ !is ?i32 && field.typ !is ?i64 && field.typ !is ?u8 && field.typ !is ?u16 && field.typ !is ?u32 && field.typ !is ?u64 && field.typ !is ?uint && field.typ !is ?f32 && field.typ !is ?f64 {
						$compile_error('validate: Min can only be used on numeric fields')
					}
					rules.has_min = true
					rules.min = attr.value
				} $else $if attr is Max {
					$if field.typ !is int && field.typ !is i8 && field.typ !is i16 && field.typ !is i32 && field.typ !is i64 && field.typ !is u8 && field.typ !is u16 && field.typ !is u32 && field.typ !is u64 && field.typ !is uint && field.typ !is f32 && field.typ !is f64 && field.typ !is ?int && field.typ !is ?i8 && field.typ !is ?i16 && field.typ !is ?i32 && field.typ !is ?i64 && field.typ !is ?u8 && field.typ !is ?u16 && field.typ !is ?u32 && field.typ !is ?u64 && field.typ !is ?uint && field.typ !is ?f32 && field.typ !is ?f64 {
						$compile_error('validate: Max can only be used on numeric fields')
					}
					rules.has_max = true
					rules.max = attr.value
				} $else $if attr is MinLen {
					$if field.typ !is string && field.typ !is ?string && field.typ !is $array && field.typ !is $option {
						$compile_error('validate: MinLen can only be used on string or array fields')
					}
					rules.has_min_len = true
					rules.min_len = attr.value
				} $else $if attr is MaxLen {
					$if field.typ !is string && field.typ !is ?string && field.typ !is $array && field.typ !is $option {
						$compile_error('validate: MaxLen can only be used on string or array fields')
					}
					rules.has_max_len = true
					rules.max_len = attr.value
				} $else $if attr is Email {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: Email can only be used on string fields')
					}
					rules.email = true
				} $else $if attr is UUID {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: UUID can only be used on string fields')
					}
					rules.uuid = true
				} $else $if attr is URL {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: URL can only be used on string fields')
					}
					rules.url = true
				} $else $if attr is Pattern {
					$if field.typ !is string && field.typ !is ?string {
						$compile_error('validate: Pattern can only be used on string fields')
					}
					if attr.value == '' {
						return error('validate: field `${field_path}` has an empty Pattern')
					}
					rules.pattern = attr.value
				} $else $if attr is OneOf {
					$if field.typ is $array || field.typ is $struct {
						$compile_error('validate: OneOf can only be used on scalar fields')
					}
					rules.one_of << attr.value
				} $else $if attr is Custom {
					$if field.typ is $array || field.typ is $struct {
						$compile_error('validate: Custom can only be used on scalar fields')
					}
					if attr.name == '' {
						return error('validate: field `${field_path}` has an empty custom validator name')
					}
					rules.custom << attr.name
				} $else $if attr is SameAs {
					if attr.field == '' || !has_field[T](value, attr.field) {
						return error('validate: field `${field_path}` has an unknown same_as target `${attr.field}`')
					}
					rules.same_as = attr.field
				} $else $if attr is RequiredIf {
					if attr.field == '' || !has_field[T](value, attr.field) {
						return error('validate: field `${field_path}` has an unknown required_if target `${attr.field}`')
					}
					rules.required_if << RequiredIf{
						field: attr.field
						value: attr.value
					}
				}
			}
			check_rules_shape(field_path, field_kind[field.typ](value.$(field.name)), rules)!
			if rules.same_as != '' {
				current := value_equality_repr[field.typ](value.$(field.name))
				other := field_value_equality[T](value, rules.same_as)
				if current != other {
					errs << Issue{
						field:   field_path
						code:    'same_as'
						message: 'must match ${rules.same_as}'
						params:  [IssueParam{
							name:  'other'
							value: rules.same_as
						}]
					}
				}
			}
			for i in 0 .. rules.required_if.len {
				rif_field := rules.required_if[i].field
				rif_value := rules.required_if[i].value
				if field_value_as_string[T](value, rif_field) == rif_value
					&& is_empty_value[field.typ](value.$(field.name)) {
					errs << required_if_error(field_path, rif_field, rif_value)
				}
			}
			check_field[field.typ](value.$(field.name), rules, field_path, typeof[T]().name,
				custom, patterns, mut errs)!
			$if field.typ is $option {
				validate_optional_value(value.$(field.name), field_path, custom, patterns, mut errs)!
			} $else $if field.typ is $struct {
				validate_value[field.typ](value.$(field.name), field_path, custom, patterns, mut errs)!
			} $else $if field.typ is $array {
				validate_array(value.$(field.name), field_path, custom, patterns, mut errs)!
			}
		}
	}
}

fn validate_array[E](items []E, path string, custom map[string]CustomValidator, patterns &PatternCache, mut errs []Issue) ! {
	for i, item in items {
		validate_value[E](item, '${path}[${i}]', custom, patterns, mut errs)!
	}
}

fn validate_optional_value[T](value ?T, path string, custom map[string]CustomValidator, patterns &PatternCache, mut errs []Issue) ! {
	if v := value {
		$if T is $struct {
			validate_value[T](v, path, custom, patterns, mut errs)!
		} $else $if T is $array {
			validate_array(v, path, custom, patterns, mut errs)!
		}
	}
}

fn check_field[F](value F, rules FieldRules, path string, dto string, custom map[string]CustomValidator, patterns &PatternCache, mut errs []Issue) ! {
	$if F is ?string {
		if v := value {
			check_string(v, rules, path, dto, custom, patterns, mut errs)
		} else if rules.required {
			errs << required_error(path)
		}
	} $else $if F is string {
		check_string(value, rules, path, dto, custom, patterns, mut errs)
	} $else $if F is ?int || F is ?i8 || F is ?i16 || F is ?i32 || F is ?i64 {
		if v := value {
			check_signed(i64(v), rules, path, dto, custom, mut errs)
		} else if rules.required {
			errs << required_error(path)
		}
	} $else $if F is int || F is i8 || F is i16 || F is i32 || F is i64 {
		check_signed(i64(value), rules, path, dto, custom, mut errs)
	} $else $if F is ?u8 || F is ?u16 || F is ?u32 || F is ?u64 || F is ?uint {
		if v := value {
			check_unsigned(u64(v), rules, path, dto, custom, mut errs)
		} else if rules.required {
			errs << required_error(path)
		}
	} $else $if F is u8 || F is u16 || F is u32 || F is u64 || F is uint {
		check_unsigned(u64(value), rules, path, dto, custom, mut errs)
	} $else $if F is ?f32 || F is ?f64 {
		if v := value {
			check_float(f64(v), rules, path, dto, custom, mut errs)
		} else if rules.required {
			errs << required_error(path)
		}
	} $else $if F is f32 || F is f64 {
		check_float(f64(value), rules, path, dto, custom, mut errs)
	} $else $if F is ?bool {
		if v := value {
			check_bool(v, rules, path, dto, custom, mut errs)
		} else if rules.required {
			errs << required_error(path)
		}
	} $else $if F is bool {
		check_bool(value, rules, path, dto, custom, mut errs)
	} $else $if F is $array {
		if rules.required && value.len == 0 {
			errs << required_error(path)
		}
		if rules.has_min_len && value.len < rules.min_len {
			errs << min_len_error(path, rules.min_len, value.len, 'items')
		}
		if rules.has_max_len && value.len > rules.max_len {
			errs << max_len_error(path, rules.max_len, value.len, 'items')
		}
	} $else $if F is $option {
		check_optional_field(value, rules, path, mut errs)
	}
}

fn check_optional_field[T](value ?T, rules FieldRules, path string, mut errs []Issue) {
	$if T is $struct {
		if value == none && rules.required {
			errs << required_error(path)
		}
	} $else $if T is $array {
		if v := value {
			if rules.required && v.len == 0 {
				errs << required_error(path)
			}
			if rules.has_min_len && v.len < rules.min_len {
				errs << min_len_error(path, rules.min_len, v.len, 'items')
			}
			if rules.has_max_len && v.len > rules.max_len {
				errs << max_len_error(path, rules.max_len, v.len, 'items')
			}
		} else if rules.required {
			errs << required_error(path)
		}
	}
}

fn check_string(value string, rules FieldRules, path string, dto string, custom map[string]CustomValidator, patterns &PatternCache, mut errs []Issue) {
	if rules.required && value == '' {
		errs << required_error(path)
		return
	}
	if rules.has_min_len || rules.has_max_len {
		length := rune_count(value)
		if rules.has_min_len && length < rules.min_len {
			errs << min_len_error(path, rules.min_len, length, 'characters')
		}
		if rules.has_max_len && length > rules.max_len {
			errs << max_len_error(path, rules.max_len, length, 'characters')
		}
	}
	if rules.email && value != '' && !is_email_like(value) {
		errs << Issue{
			field:   path
			code:    'email'
			message: 'must be a valid email address'
		}
	}
	if rules.uuid && value != '' && !is_uuid_like(value) {
		errs << Issue{
			field:   path
			code:    'uuid'
			message: 'must be a valid UUID'
		}
	}
	if rules.url && value != '' && !is_url_like(value) {
		errs << Issue{
			field:   path
			code:    'url'
			message: 'must be a valid URL'
		}
	}
	if rules.pattern != '' && value != '' {
		entry := compile_pattern(rules.pattern, patterns)
		if entry.err != '' {
			errs << Issue{
				field:   path
				code:    'invalid_schema'
				message: 'invalid Pattern `${rules.pattern}`: ${entry.err}'
				params:  [IssueParam{
					name:  'pattern'
					value: rules.pattern
				}]
			}
			return
		}
		entry.mu.lock()
		start, end := entry.re.match_string(value)
		entry.mu.unlock()
		if start != 0 || end != value.len {
			errs << Issue{
				field:   path
				code:    'pattern'
				message: 'must match pattern `${rules.pattern}`'
				params:  [IssueParam{
					name:  'pattern'
					value: rules.pattern
				}]
			}
		}
	}
	if rules.one_of.len > 0 && value != '' {
		check_one_of(value, rules, path, mut errs)
	}
	run_custom(value, .string, rules.custom, path, dto, custom, mut errs)
}

fn check_signed(value i64, rules FieldRules, path string, dto string, custom map[string]CustomValidator, mut errs []Issue) {
	if rules.has_min && value < rules.min {
		errs << min_error(path, rules.min)
	}
	if rules.has_max && value > rules.max {
		errs << max_error(path, rules.max)
	}
	if rules.one_of.len > 0 {
		check_one_of(value.str(), rules, path, mut errs)
	}
	run_custom(value.str(), .int, rules.custom, path, dto, custom, mut errs)
}

fn check_unsigned(value u64, rules FieldRules, path string, dto string, custom map[string]CustomValidator, mut errs []Issue) {
	if rules.has_min && rules.min >= 0 && value < u64(rules.min) {
		errs << min_error(path, rules.min)
	}
	if rules.has_max && (rules.max < 0 || value > u64(rules.max)) {
		errs << max_error(path, rules.max)
	}
	if rules.one_of.len > 0 {
		check_one_of(value.str(), rules, path, mut errs)
	}
	run_custom(value.str(), .uint, rules.custom, path, dto, custom, mut errs)
}

fn check_float(value f64, rules FieldRules, path string, dto string, custom map[string]CustomValidator, mut errs []Issue) {
	if rules.has_min && value < f64(rules.min) {
		errs << min_error(path, rules.min)
	}
	if rules.has_max && value > f64(rules.max) {
		errs << max_error(path, rules.max)
	}
	if rules.one_of.len > 0 {
		check_one_of(value.str(), rules, path, mut errs)
	}
	run_custom(value.str(), .float, rules.custom, path, dto, custom, mut errs)
}

fn check_bool(value bool, rules FieldRules, path string, dto string, custom map[string]CustomValidator, mut errs []Issue) {
	text := value.str()
	if rules.one_of.len > 0 {
		check_one_of(text, rules, path, mut errs)
	}
	run_custom(text, .bool, rules.custom, path, dto, custom, mut errs)
}

fn check_one_of(value string, rules FieldRules, path string, mut errs []Issue) {
	if value !in rules.one_of {
		mut allowed := []string{cap: rules.one_of.len}
		for option in rules.one_of {
			allowed << '`${option}`'
		}
		errs << Issue{
			field:   path
			code:    'one_of'
			message: 'must be one of ${allowed.join(', ')}'
			params:  [
				IssueParam{
					name:  'allowed'
					value: allowed.join(', ')
				},
				IssueParam{
					name:  'count'
					value: i64(rules.one_of.len)
				},
			]
		}
	}
}

fn is_uuid_like(value string) bool {
	if value.len != 36 {
		return false
	}
	for i in 0 .. value.len {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if value[i] != `-` {
				return false
			}
		} else if hex_val(value[i]) == 255 {
			return false
		}
	}
	return true
}

fn is_url_like(value string) bool {
	rest := if value.starts_with('https://') {
		value[8..]
	} else if value.starts_with('http://') {
		value[7..]
	} else {
		return false
	}
	if rest == '' {
		return false
	}
	for b in rest {
		if b == ` ` || b == `\t` || b == `\n` || b == `\r` {
			return false
		}
	}
	host := rest.split('/')[0]
	return host != ''
}

fn run_custom(value string, kind FieldKind, names []string, path string, dto string, custom map[string]CustomValidator, mut errs []Issue) {
	for name in names {
		validator := custom[name] or {
			errs << Issue{
				field:   path
				code:    'invalid_schema'
				message: 'unknown custom validator `${name}`'
				params:  [IssueParam{
					name:  'name'
					value: name
				}]
			}
			continue
		}
		validator(value, FieldContext{
			field: path
			kind:  kind
			dto:   dto
		}) or {
			errs << Issue{
				field:   path
				code:    name
				message: err.msg()
			}
		}
	}
}

fn required_error(path string) Issue {
	return Issue{
		field:   path
		code:    'required'
		message: 'is required'
	}
}

fn required_if_error(path string, other string, value string) Issue {
	return Issue{
		field:   path
		code:    'required'
		message: 'is required'
		params:  [
			IssueParam{
				name:  'other'
				value: other
			},
			IssueParam{
				name:  'value'
				value: value
			},
		]
	}
}

fn min_error(path string, min i64) Issue {
	return Issue{
		field:   path
		code:    'min'
		message: 'must be at least ${min}'
		params:  [IssueParam{
			name:  'min'
			value: min
		}]
	}
}

fn max_error(path string, max i64) Issue {
	return Issue{
		field:   path
		code:    'max'
		message: 'must be at most ${max}'
		params:  [IssueParam{
			name:  'max'
			value: max
		}]
	}
}

fn min_len_error(path string, limit int, actual int, unit string) Issue {
	return Issue{
		field:   path
		code:    'min_len'
		message: if unit == 'items' {
			'must contain at least ${limit} items'
		} else {
			'must be at least ${limit} characters'
		}
		params:  [
			IssueParam{
				name:  'min_len'
				value: i64(limit)
			},
			IssueParam{
				name:  'len'
				value: i64(actual)
			},
		]
	}
}

fn max_len_error(path string, limit int, actual int, unit string) Issue {
	return Issue{
		field:   path
		code:    'max_len'
		message: if unit == 'items' {
			'must contain at most ${limit} items'
		} else {
			'must be at most ${limit} characters'
		}
		params:  [
			IssueParam{
				name:  'max_len'
				value: i64(limit)
			},
			IssueParam{
				name:  'len'
				value: i64(actual)
			},
		]
	}
}

fn rune_count(value string) int {
	for i in 0 .. value.len {
		if value[i] >= 0x80 {
			return value.runes().len
		}
	}
	return value.len
}

fn is_email_like(value string) bool {
	parts := value.split('@')
	if parts.len != 2 || parts[0] == '' || parts[1] == '' {
		return false
	}
	if value.contains(' ') || value.contains('\t') {
		return false
	}
	dot := parts[1].last_index('.') or { return false }
	return dot > 0 && dot < parts[1].len - 1
}

struct RequiredNode {
	json        string
	field       string
	required    bool
	required_if []RequiredIf
	is_array    bool
	children    []RequiredNode
}

fn collect_required_tree[T](value T) []RequiredNode {
	mut nodes := []RequiredNode{}
	$if T is $struct {
		$for field in T.fields {
			json_name := field_json_name(field.attrs)
			mut node := RequiredNode{
				json:  if json_name == '' { field.name } else { json_name }
				field: field.name
			}
			$for attr in field.attributes {
				$if attr is Required {
					node.required = true
				} $else $if attr is RequiredIf {
					node.required_if << RequiredIf{
						field: attr.field
						value: attr.value
					}
				}
			}
			$if field.typ is $option {
				is_array, children := optional_required_tree(value.$(field.name))
				if is_array {
					node.is_array = true
				}
				node.children = children
			} $else $if field.typ is $struct {
				node.children = collect_required_tree[field.typ](value.$(field.name))
			} $else $if field.typ is $array {
				is_struct, children := array_required_tree(value.$(field.name))
				if is_struct {
					node.is_array = true
					node.children = children
				}
			}
			if node.required || node.required_if.len > 0 || node.children.len > 0 {
				nodes << node
			}
		}
	}
	return nodes
}

fn array_required_tree[E](items []E) (bool, []RequiredNode) {
	_ = items
	$if E is $option {
		is_array, children := optional_required_tree($zero(E))
		if !is_array && children.len > 0 {
			return true, children
		}
	} $else $if E is $struct {
		return true, collect_required_tree[E]($zero(E))
	}
	return false, []RequiredNode{}
}

fn optional_required_tree[T](_ ?T) (bool, []RequiredNode) {
	$if T is $struct {
		return false, collect_required_tree[T]($zero(T))
	} $else $if T is $array {
		return array_required_tree($zero(T))
	}
	return false, []RequiredNode{}
}

fn (s Set) required_tree[T]() []RequiredNode {
	name := typeof[T]().name
	cache := s.cache
	if !isnil(cache) {
		found, tree := cache.lookup(name)
		if found {
			return tree
		}
	}
	tree := collect_required_tree[T]($zero(T))
	if !isnil(cache) {
		return cache.store(name, tree)
	}
	return tree
}

fn (mut cache RequiredCache) lookup(name string) (bool, []RequiredNode) {
	cache.mu.rlock()
	if name in cache.trees {
		tree := cache.trees[name]
		cache.mu.runlock()
		return true, tree
	}
	cache.mu.runlock()
	return false, []RequiredNode{}
}

fn (mut cache RequiredCache) store(name string, tree []RequiredNode) []RequiredNode {
	cache.mu.lock()
	if name in cache.trees {
		existing := cache.trees[name]
		cache.mu.unlock()
		return existing
	}
	cache.trees[name] = tree
	cache.mu.unlock()
	return tree
}

struct MissingRequired {
	field      string
	cond_field string
	cond_value string
	is_cond    bool
}

struct JsonTreeScanner {
	body string
mut:
	pos     int
	missing []MissingRequired
}

fn (mut s JsonTreeScanner) scan_root(nodes []RequiredNode) {
	s.skip_ws()
	if s.pos < s.body.len && s.body[s.pos] == `{` {
		s.scan_object(nodes, '')
	}
}

fn (mut s JsonTreeScanner) skip_ws() {
	for s.pos < s.body.len {
		b := s.body[s.pos]
		if b == ` ` || b == `\n` || b == `\r` || b == `\t` {
			s.pos++
		} else {
			return
		}
	}
}

fn (mut s JsonTreeScanner) scan_object(nodes []RequiredNode, field_prefix string) {
	s.pos++ // {
	s.skip_ws()
	mut seen := [64]bool{}
	mut overflow := []bool{}
	if nodes.len > 64 {
		overflow = []bool{len: nodes.len - 64}
	}
	if s.pos < s.body.len && s.body[s.pos] == `}` {
		s.pos++
	} else {
		for {
			s.skip_ws()
			if s.pos >= s.body.len || s.body[s.pos] != `"` {
				break
			}
			key := s.read_key()
			s.skip_ws()
			if s.pos < s.body.len && s.body[s.pos] == `:` {
				s.pos++
			}
			mut matched := -1
			for i, node in nodes {
				if node.json == key {
					matched = i
					break
				}
			}
			if matched >= 0 {
				if matched < 64 {
					seen[matched] = true
				} else {
					overflow[matched - 64] = true
				}
				node := nodes[matched]
				if node.children.len > 0 {
					actual := if field_prefix == '' {
						node.field
					} else {
						'${field_prefix}.${node.field}'
					}
					if node.is_array {
						s.scan_array(node.children, actual)
					} else {
						s.scan_nested_object(node.children, actual)
					}
				} else {
					s.skip_value()
				}
			} else {
				s.skip_value()
			}
			s.skip_ws()
			if s.pos < s.body.len && s.body[s.pos] == `,` {
				s.pos++
				continue
			}
			if s.pos < s.body.len && s.body[s.pos] == `}` {
				s.pos++
			}
			break
		}
	}
	for i, node in nodes {
		was_seen := if i < 64 { seen[i] } else { overflow[i - 64] }
		if was_seen {
			continue
		}
		actual := if field_prefix == '' {
			node.field
		} else {
			'${field_prefix}.${node.field}'
		}
		if node.required {
			s.missing << MissingRequired{
				field: actual
			}
		}
		for cond in node.required_if {
			cond_path := if field_prefix == '' {
				cond.field
			} else {
				'${field_prefix}.${cond.field}'
			}
			s.missing << MissingRequired{
				field:      actual
				cond_field: cond_path
				cond_value: cond.value
				is_cond:    true
			}
		}
	}
}

fn (mut s JsonTreeScanner) scan_nested_object(nodes []RequiredNode, field_path string) {
	s.skip_ws()
	if s.pos < s.body.len && s.body[s.pos] == `{` {
		s.scan_object(nodes, field_path)
	} else {
		s.skip_value()
	}
}

fn (mut s JsonTreeScanner) scan_array(nodes []RequiredNode, field_path string) {
	s.skip_ws()
	if s.pos >= s.body.len || s.body[s.pos] != `[` {
		s.skip_value()
		return
	}
	s.pos++
	s.skip_ws()
	if s.pos < s.body.len && s.body[s.pos] == `]` {
		s.pos++
		return
	}
	mut i := 0
	for {
		s.skip_ws()
		if s.pos < s.body.len && s.body[s.pos] == `{` {
			s.scan_object(nodes, '${field_path}[${i}]')
		} else {
			s.skip_value()
		}
		s.skip_ws()
		if s.pos < s.body.len && s.body[s.pos] == `,` {
			s.pos++
			i++
			continue
		}
		if s.pos < s.body.len && s.body[s.pos] == `]` {
			s.pos++
		}
		return
	}
}

fn (mut s JsonTreeScanner) read_key() string {
	s.pos++ // opening quote
	start := s.pos
	mut has_escape := false
	mut end := start
	for s.pos < s.body.len {
		b := s.body[s.pos]
		if b == `\\` {
			has_escape = true
			s.pos += 2
			continue
		}
		if b == `"` {
			end = s.pos
			s.pos++
			break
		}
		s.pos++
	}
	if !has_escape {
		return s.body[start..end]
	}
	mut out := []u8{cap: end - start}
	mut i := start
	for i < end {
		b := s.body[i]
		if b != `\\` {
			out << b
			i++
			continue
		}
		i++
		if i >= end {
			break
		}
		esc := s.body[i]
		match esc {
			`"` {
				out << `"`
				i++
			}
			`\\` {
				out << `\\`
				i++
			}
			`/` {
				out << `/`
				i++
			}
			`b` {
				out << 8
				i++
			}
			`f` {
				out << 12
				i++
			}
			`n` {
				out << `\n`
				i++
			}
			`r` {
				out << `\r`
				i++
			}
			`t` {
				out << `\t`
				i++
			}
			`u` {
				if i + 4 < end {
					code := parse_hex4(s.body, i + 1)
					if code >= 0xD800 && code <= 0xDBFF && i + 10 < end
						&& s.body[i + 5] == `\\` && s.body[i + 6] == `u` {
						low := parse_hex4(s.body, i + 7)
						if low >= 0xDC00 && low <= 0xDFFF {
							combined := u32(0x10000) + ((code - 0xD800) << 10) + (low - 0xDC00)
							append_utf8(mut out, combined)
							i += 11
						} else {
							append_utf8(mut out, code)
							i += 5
						}
					} else {
						append_utf8(mut out, code)
						i += 5
					}
				} else {
					i++
				}
			}
			else {
				out << esc
				i++
			}
		}
	}
	return out.bytestr()
}

fn parse_hex4(raw string, start int) u32 {
	mut code := u32(0)
	for j in 0 .. 4 {
		code = code << 4 | u32(hex_val(raw[start + j]))
	}
	return code
}

fn append_utf8(mut out []u8, code u32) {
	if code <= 0x7F {
		out << u8(code)
	} else if code <= 0x7FF {
		out << u8(0xC0 | (code >> 6))
		out << u8(0x80 | (code & 0x3F))
	} else if code <= 0xFFFF {
		out << u8(0xE0 | (code >> 12))
		out << u8(0x80 | ((code >> 6) & 0x3F))
		out << u8(0x80 | (code & 0x3F))
	} else {
		out << u8(0xF0 | (code >> 18))
		out << u8(0x80 | ((code >> 12) & 0x3F))
		out << u8(0x80 | ((code >> 6) & 0x3F))
		out << u8(0x80 | (code & 0x3F))
	}
}

fn (mut s JsonTreeScanner) skip_value() {
	s.skip_ws()
	if s.pos >= s.body.len {
		return
	}
	b := s.body[s.pos]
	if b == `"` {
		s.read_string()
		return
	}
	if b != `{` && b != `[` {
		for s.pos < s.body.len {
			c := s.body[s.pos]
			if c == `,` || c == `}` || c == `]` || c == ` ` || c == `\n` || c == `\r`
				|| c == `\t` {
				return
			}
			s.pos++
		}
		return
	}
	open := b
	close := if b == `{` { u8(`}`) } else { u8(`]`) }
	mut depth := 0
	for s.pos < s.body.len {
		c := s.body[s.pos]
		if c == `"` {
			s.read_string()
			continue
		}
		if c == open {
			depth++
		} else if c == close {
			depth--
			if depth == 0 {
				s.pos++
				return
			}
		}
		s.pos++
	}
}

fn (mut s JsonTreeScanner) read_string() string {
	s.pos++ // opening quote
	start := s.pos
	for s.pos < s.body.len {
		b := s.body[s.pos]
		if b == `\\` {
			s.pos += 2
			continue
		}
		if b == `"` {
			out := s.body[start..s.pos]
			s.pos++
			return out
		}
		s.pos++
	}
	return ''
}

fn parse_query(raw string) map[string][]string {
	mut out := map[string][]string{}
	mut start := 0
	for i := 0; i <= raw.len; i++ {
		if i < raw.len && raw[i] != `&` {
			continue
		}
		if i > start {
			pair := raw[start..i]
			eq := pair.index_u8(`=`)
			name := if eq < 0 {
				percent_decode(pair, true)
			} else {
				percent_decode(pair[..eq], true)
			}
			value := if eq < 0 { '' } else { percent_decode(pair[eq + 1..], true) }
			if name != '' {
				mut values := out[name] or { []string{} }
				values << value
				out[name] = values
			}
		}
		start = i + 1
	}
	return out
}

fn percent_decode(raw string, plus_as_space bool) string {
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b == `%` && i + 2 < raw.len {
			hi := hex_val(raw[i + 1])
			lo := hex_val(raw[i + 2])
			if hi != 255 && lo != 255 {
				out << (hi << 4 | lo)
				i += 3
				continue
			}
		}
		if b == `+` && plus_as_space {
			out << ` `
		} else {
			out << b
		}
		i++
	}
	return out.bytestr()
}

fn hex_val(c u8) u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { u8(255) }
	}
}

fn bind_fields[T](_ T, data map[string][]string, prefix string, mut errs []Issue) T {
	mut out := $zero(T)
	$if T is $struct {
		$for field in T.fields {
			key := if prefix == '' { field.name } else { '${prefix}.${field.name}' }
			values := data[key] or { []string{} }
			raw := values[0] or { '' }
			mut present := key in data || '${key}[]' in data
			if !present {
				present = has_nested_data(data, key)
			}
			$if field.is_option {
				$if field.typ is ?string {
					if present {
						out.$(field.name) = raw
					}
				} $else $if field.typ is ?bool {
					if present {
						out.$(field.name) = parse_bool(raw) or {
							errs << type_error(key, 'must be true or false')
							false
						}
					}
				} $else $if field.typ is ?int || field.typ is ?i8 || field.typ is ?i16 || field.typ is ?i32 || field.typ is ?i64 {
					if present {
						out.$(field.name) = parse_signed[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be an integer')
							$zero(field.typ)
						}
					}
				} $else $if field.typ is ?u8 || field.typ is ?u16 || field.typ is ?u32 || field.typ is ?u64 || field.typ is ?uint {
					if present {
						out.$(field.name) = parse_unsigned[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be an unsigned integer')
							$zero(field.typ)
						}
					}
				} $else $if field.typ is ?f32 || field.typ is ?f64 {
					if present {
						out.$(field.name) = parse_float[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be a number')
							$zero(field.typ)
						}
					}
				} $else {
					if present {
						out.$(field.name) = bind_optional_field(out.$(field.name), data, key, mut errs)
					}
				}
			} $else {
				$if field.typ is $struct {
					out.$(field.name) = bind_fields[field.typ]($zero(field.typ), data, key, mut errs)
				} $else $if field.typ is $array {
					if present {
						out.$(field.name) = bind_array_field(out.$(field.name), data, key, mut errs)
					}
				} $else $if field.typ is string {
					if present {
						out.$(field.name) = raw
					}
				} $else $if field.typ is bool {
					if present {
						out.$(field.name) = parse_bool(raw) or {
							errs << type_error(key, 'must be true or false')
							false
						}
					}
				} $else $if field.typ is int || field.typ is i8 || field.typ is i16 || field.typ is i32 || field.typ is i64 {
					if present {
						out.$(field.name) = parse_signed[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be an integer')
							$zero(field.typ)
						}
					}
				} $else $if field.typ is u8 || field.typ is u16 || field.typ is u32 || field.typ is u64 || field.typ is uint {
					if present {
						out.$(field.name) = parse_unsigned[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be an unsigned integer')
							$zero(field.typ)
						}
					}
				} $else $if field.typ is f32 || field.typ is f64 {
					if present {
						out.$(field.name) = parse_float[field.typ]($zero(field.typ), raw) or {
							errs << type_error(key, 'must be a number')
							$zero(field.typ)
						}
					}
				}
			}
			$for attr in field.attributes {
				$if attr is Required {
					if !present {
						errs << required_error(key)
					}
				} $else $if attr is RequiredIf {
					cond_key := if prefix == '' {
						attr.field
					} else {
						'${prefix}.${attr.field}'
					}
					cond_values := data[cond_key] or { []string{} }
					cond_present := cond_key in data || '${cond_key}[]' in data
					cond_value := cond_values[0] or { '' }
					if cond_present && cond_value == attr.value && !present {
						errs << required_error(key)
					}
				}
			}
		}
	}
	return out
}

fn has_nested_data(data map[string][]string, key string) bool {
	for data_key, _ in data {
		if data_key.starts_with('${key}.') || data_key.starts_with('${key}[') {
			return true
		}
	}
	return false
}

fn bind_optional_field[T](_ ?T, data map[string][]string, key string, mut errs []Issue) ?T {
	$if T is $struct {
		if has_nested_data(data, key) {
			return ?T(bind_fields[T]($zero(T), data, key, mut errs))
		}
		return none
	} $else $if T is $array {
		if has_nested_data(data, key) || key in data || '${key}[]' in data {
			return ?T(bind_array_field($zero(T), data, key, mut errs))
		}
		return none
	}
	return none
}

fn bind_optional_items[T](_ ?T, data map[string][]string, key string, mut errs []Issue) []?T {
	mut items := []?T{}
	$if T is $struct {
		mut i := 0
		for {
			idx_prefix := '${key}[${i}]'
			if !has_nested_data(data, idx_prefix) {
				break
			}
			item := bind_fields[T]($zero(T), data, idx_prefix, mut errs)
			items << ?T(item)
			i++
		}
	} $else {
		raws := data['${key}[]'] or { data[key] or { []string{} } }
		for raw in raws {
			item := parse_scalar[T](raw) or {
				errs << type_error(key, 'contains an invalid value')
				continue
			}
			items << ?T(item)
		}
	}
	return items
}

fn bind_array_field[E](_ []E, data map[string][]string, key string, mut errs []Issue) []E {
	mut items := []E{}
	$if E is $option {
		return bind_optional_items($zero(E), data, key, mut errs)
	} $else $if E is $struct {
		mut i := 0
		for {
			idx_prefix := '${key}[${i}]'
			if !has_nested_data(data, idx_prefix) {
				break
			}
			item := bind_fields[E]($zero(E), data, idx_prefix, mut errs)
			items << item
			i++
		}
	} $else {
		raws := data['${key}[]'] or { data[key] or { []string{} } }
		for raw in raws {
			item := parse_scalar[E](raw) or {
				errs << type_error(key, 'contains an invalid value')
				continue
			}
			items << item
		}
	}
	return items
}

fn parse_scalar[E](raw string) !E {
	$if E is string {
		return raw
	} $else $if E is bool {
		return parse_bool(raw)!
	} $else $if E is int || E is i8 || E is i16 || E is i32 || E is i64 {
		return parse_signed[E]($zero(E), raw)!
	} $else $if E is u8 || E is u16 || E is u32 || E is u64 || E is uint {
		return parse_unsigned[E]($zero(E), raw)!
	} $else $if E is f32 || E is f64 {
		return parse_float[E]($zero(E), raw)!
	}
	return error('unsupported array element type')
}

fn type_error(path string, message string) Issue {
	return Issue{
		field:   path
		code:    'invalid'
		message: message
	}
}

fn parse_bool(raw string) !bool {
	if raw == 'true' {
		return true
	}
	if raw == 'false' {
		return false
	}
	return error('not a boolean')
}

fn parse_int_bits(raw string, bits int) !i64 {
	if raw == '' {
		return error('not an integer')
	}
	mut negative := false
	mut digits := raw
	if raw[0] == `-` {
		negative = true
		digits = raw[1..]
	} else if raw[0] == `+` {
		digits = raw[1..]
	}
	if digits == '' {
		return error('not an integer')
	}
	magnitude := strconv.parse_uint(digits, 10, 64) or { return error('not an integer') }
	max_positive := if bits == 64 {
		u64(0x7fffffffffffffff)
	} else {
		(u64(1) << (bits - 1)) - 1
	}
	if negative {
		if magnitude > max_positive + 1 {
			return error('not an integer')
		}
		if magnitude == u64(1) << 63 {
			return i64(-9223372036854775807) - 1
		}
		return -i64(magnitude)
	}
	if magnitude > max_positive {
		return error('not an integer')
	}
	return i64(magnitude)
}

fn parse_uint_bits(raw string, bits int) !u64 {
	return strconv.parse_uint(raw, 10, bits) or { return error('not an unsigned integer') }
}

fn parse_signed[F](_ F, raw string) !F {
	$if F is ?int {
		return ?int(int(parse_int_bits(raw, 64)!))
	} $else $if F is ?i8 {
		return ?i8(i8(parse_int_bits(raw, 8)!))
	} $else $if F is ?i16 {
		return ?i16(i16(parse_int_bits(raw, 16)!))
	} $else $if F is ?i32 {
		return ?i32(i32(parse_int_bits(raw, 32)!))
	} $else $if F is ?i64 {
		return ?i64(parse_int_bits(raw, 64)!)
	} $else $if F is int {
		return int(parse_int_bits(raw, 64)!)
	} $else $if F is i8 {
		return i8(parse_int_bits(raw, 8)!)
	} $else $if F is i16 {
		return i16(parse_int_bits(raw, 16)!)
	} $else $if F is i32 {
		return i32(parse_int_bits(raw, 32)!)
	} $else $if F is i64 {
		return parse_int_bits(raw, 64)!
	}
	return error('not an integer')
}

fn parse_unsigned[F](_ F, raw string) !F {
	$if F is ?u8 {
		return ?u8(u8(parse_uint_bits(raw, 8)!))
	} $else $if F is ?u16 {
		return ?u16(u16(parse_uint_bits(raw, 16)!))
	} $else $if F is ?u32 {
		return ?u32(u32(parse_uint_bits(raw, 32)!))
	} $else $if F is ?u64 {
		return ?u64(parse_uint_bits(raw, 64)!)
	} $else $if F is ?uint {
		return ?uint(uint(parse_uint_bits(raw, 64)!))
	} $else $if F is u8 {
		return u8(parse_uint_bits(raw, 8)!)
	} $else $if F is u16 {
		return u16(parse_uint_bits(raw, 16)!)
	} $else $if F is u32 {
		return u32(parse_uint_bits(raw, 32)!)
	} $else $if F is u64 {
		return parse_uint_bits(raw, 64)!
	} $else $if F is uint {
		return uint(parse_uint_bits(raw, 64)!)
	}
	return error('not an unsigned integer')
}

fn parse_float[F](_ F, raw string) !F {
	value := strconv.atof64(raw) or { return error('not a number') }
	$if F is ?f32 {
		return ?f32(f32(value))
	} $else $if F is ?f64 {
		return ?f64(value)
	} $else $if F is f32 {
		return f32(value)
	} $else $if F is f64 {
		return value
	}
	return error('not a number')
}
