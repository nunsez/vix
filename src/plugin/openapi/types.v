module openapi

import vix.plugin.validate

// Contact is the contact block of the OpenAPI info object.
pub struct Contact {
pub:
	name  string
	url   string
	email string
}

// License is the license block of the OpenAPI info object. OpenAPI 3.1 allows
// either an SPDX identifier or a URL, never both.
pub struct License {
pub:
	name       string
	identifier string
	url        string
}

// ExternalDocs points at documentation outside the OpenAPI document.
pub struct ExternalDocs {
pub:
	url         string
	description string
}

// ServerVariable is one substitution variable of a server URL template.
pub struct ServerVariable {
pub:
	name        string
	default     string
	description string
	values      []string
}

// Server is one OpenAPI server entry. Variables substitute `{name}` placeholders
// in the URL template.
pub struct Server {
pub:
	url         string
	description string
	variables   []ServerVariable
}

// Tag describes a tag used by operations.
pub struct Tag {
pub:
	name          string
	description   string
	external_docs ExternalDocs
}

// SecuritySchemeKind is the OpenAPI security scheme type.
pub enum SecuritySchemeKind {
	api_key
	http
	oauth2
	open_id_connect
	mutual_tls
}

// SecurityLocation is where an API key is sent.
pub enum SecurityLocation {
	query
	header
	cookie
}

// OAuthScope is one OAuth2 scope with its description.
pub struct OAuthScope {
pub:
	name        string
	description string
}

// OAuthFlow is one OAuth2 flow. Fields that the flow does not use stay empty.
pub struct OAuthFlow {
pub:
	authorization_url string
	token_url         string
	refresh_url       string
	scopes            []OAuthScope
}

// OAuthFlows collects the OAuth2 flows of one scheme.
pub struct OAuthFlows {
pub:
	implicit           OAuthFlow
	password           OAuthFlow
	client_credentials OAuthFlow
	authorization_code OAuthFlow
}

// SecurityScheme is one entry of `components.securitySchemes`. `name` is the
// component key used by security requirements.
pub struct SecurityScheme {
pub:
	name                string
	kind                SecuritySchemeKind
	description         string
	param_name          string
	location            SecurityLocation
	scheme              string
	bearer_format       string
	flows               OAuthFlows
	open_id_connect_url string
}

// api_key returns an apiKey security scheme.
pub fn api_key(name string, param_name string, location SecurityLocation) SecurityScheme {
	return SecurityScheme{
		name:       name
		kind:       .api_key
		param_name: param_name
		location:   location
	}
}

// http_basic returns an HTTP Basic security scheme.
pub fn http_basic(name string) SecurityScheme {
	return SecurityScheme{
		name:   name
		kind:   .http
		scheme: 'basic'
	}
}

// http_bearer returns an HTTP Bearer security scheme with an optional bearer
// format hint such as `JWT`.
pub fn http_bearer(name string, bearer_format string) SecurityScheme {
	return SecurityScheme{
		name:          name
		kind:          .http
		scheme:        'bearer'
		bearer_format: bearer_format
	}
}

// http_scheme returns an HTTP security scheme with a custom scheme name.
pub fn http_scheme(name string, scheme string) SecurityScheme {
	return SecurityScheme{
		name:   name
		kind:   .http
		scheme: scheme
	}
}

// oauth2 returns an OAuth2 security scheme with the given flows.
pub fn oauth2(name string, flows OAuthFlows) SecurityScheme {
	return SecurityScheme{
		name:  name
		kind:  .oauth2
		flows: flows
	}
}

// open_id_connect returns an OpenID Connect security scheme.
pub fn open_id_connect(name string, url string) SecurityScheme {
	return SecurityScheme{
		name:                name
		kind:                .open_id_connect
		open_id_connect_url: url
	}
}

// mutual_tls returns a mutualTLS security scheme.
pub fn mutual_tls(name string) SecurityScheme {
	return SecurityScheme{
		name: name
		kind: .mutual_tls
	}
}

// SecuritySchemeRef names one security scheme and, for OAuth2/OpenID Connect,
// the required scopes.
pub struct SecuritySchemeRef {
pub:
	name   string
	scopes []string
}

// SecurityRequirement is one alternative of a security requirement: all schemes
// listed in `schemes` must be satisfied together.
pub struct SecurityRequirement {
pub:
	schemes []SecuritySchemeRef
}

// security_requirement returns a requirement that needs one scheme.
pub fn security_requirement(name string, scopes []string) SecurityRequirement {
	return SecurityRequirement{
		schemes: [
			SecuritySchemeRef{
				name:   name
				scopes: scopes
			},
		]
	}
}

// security_all returns a requirement that needs every listed scheme at once.
pub fn security_all(schemes []SecuritySchemeRef) SecurityRequirement {
	return SecurityRequirement{
		schemes: schemes
	}
}

// RequestSpec is one accepted request body: a validation schema, its media
// type and whether the body is required. Several specs on one operation
// describe alternative request representations.
pub struct RequestSpec {
pub:
	schema       validate.Schema
	content_type string = 'application/json'
	required     bool   = true
	description  string
mut:
	schema_error string
}

// RequestOpts configures a request body. The default media type is JSON and
// the body is required.
@[params]
pub struct RequestOpts {
pub:
	content_type string = 'application/json'
	required     bool   = true
	description  string
}

// request describes a request body for DTO `B`. A malformed validation schema
// is reported when the spec is used, so call sites stay free of error handling.
pub fn request[B](opts RequestOpts) RequestSpec {
	mut spec := RequestSpec{
		content_type: opts.content_type
		required:     opts.required
		description:  opts.description
	}
	spec.schema = validate.schema[B]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	return spec
}

// FormOpts configures a form or multipart request body. The media type is
// fixed by the helper, so only `required` and `description` are configurable.
@[params]
pub struct FormOpts {
pub:
	required    bool = true
	description string
}

// form describes an `application/x-www-form-urlencoded` request body for DTO
// `B`.
pub fn form[B](opts FormOpts) RequestSpec {
	return request[B](RequestOpts{
		content_type: 'application/x-www-form-urlencoded'
		required:     opts.required
		description:  opts.description
	})
}

// multipart describes a `multipart/form-data` request body for DTO `B`.
pub fn multipart[B](opts FormOpts) RequestSpec {
	return request[B](RequestOpts{
		content_type: 'multipart/form-data'
		required:     opts.required
		description:  opts.description
	})
}

// Empty is the response type of an operation without a body, such as a 204.
pub struct Empty {}

// ResponseHeaderSpec is one response header. `T` is a scalar or an array of
// scalars; headers cannot carry object schemas.
pub struct ResponseHeaderSpec {
pub:
	name        string
	description string
	required    bool
	schema      validate.Schema
mut:
	schema_error string
}

// ResponseHeaderOpts configures a response header.
@[params]
pub struct ResponseHeaderOpts {
pub:
	description string
	required    bool
}

// response_header describes a response header named `name` with schema `T`.
pub fn response_header[T](name string, opts ResponseHeaderOpts) ResponseHeaderSpec {
	mut spec := ResponseHeaderSpec{
		name:        name
		description: opts.description
		required:    opts.required
	}
	spec.schema = validate.schema[T]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	if spec.schema_error == '' && !is_scalar_kind(spec.schema.kind) {
		if spec.schema.kind == .array {
			if isnil(spec.schema.items) || !is_scalar_kind(spec.schema.items.kind) {
				spec.schema_error = 'header schema must be a scalar or an array of scalars'
			}
		} else {
			spec.schema_error = 'header schema must be a scalar or an array of scalars'
		}
	}
	return spec
}

// ResponseSpec is one response variant: a status key, a description, one media
// type with an optional validation schema and optional headers. Several specs
// with the same status merge into one response with multiple media types.
pub struct ResponseSpec {
pub:
	status       int
	status_key   string
	description  string
	content_type string = 'application/json'
	schema       ?validate.Schema
	headers      []ResponseHeaderSpec
mut:
	schema_error string
}

// ResponseOpts configures a response. The default status is 200, the default
// media type is JSON and the default description is the status reason phrase.
// `status_key` selects `default` or a range such as `2XX` instead of an integer
// status; it cannot be combined with a non-default `status`.
@[params]
pub struct ResponseOpts {
pub:
	status       int = 200
	status_key   string
	description  string
	content_type string = 'application/json'
	headers      []ResponseHeaderSpec
}

// response describes a response for DTO `S`. Use `response[Empty]` for a
// response without a body; schema errors are reported when the spec is used.
pub fn response[S](opts ResponseOpts) ResponseSpec {
	mut spec := ResponseSpec{
		status:       opts.status
		status_key:   opts.status_key
		description:  if opts.description != '' {
			opts.description
		} else if opts.status_key != '' {
			default_status_key_text(opts.status_key)
		} else {
			default_status_text(opts.status)
		}
		content_type: opts.content_type
		headers:      opts.headers.clone()
	}
	if opts.status_key != '' && opts.status != 200 {
		spec.schema_error = 'response cannot set both status ${opts.status} and status_key `${opts.status_key}`'
	}
	$if S is Empty {
		spec.schema = none
	} $else {
		schema := validate.schema[S]() or {
			spec.schema_error = err.msg()
			validate.Schema{}
		}
		if spec.schema_error == '' {
			spec.schema = schema
		}
	}
	return spec
}

// QuerySpec is a query-string DTO documented as query parameters. Nested
// fields become dotted names, matching the validator's query binding.
pub struct QuerySpec {
pub:
	schema validate.Schema
mut:
	schema_error string
}

// query describes the query-string DTO `B` as query parameters.
pub fn query[B]() QuerySpec {
	mut spec := QuerySpec{}
	spec.schema = validate.schema[B]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	return spec
}

// PathSpec is a path-parameter DTO that overrides the default string schema of
// route placeholders with the field types and constraints of `B`.
pub struct PathSpec {
pub:
	schema validate.Schema
mut:
	schema_error string
}

// path describes typed path parameters from DTO `B`. Every field must match a
// `{name}` placeholder of the route pattern.
pub fn path[B]() PathSpec {
	mut spec := PathSpec{}
	spec.schema = validate.schema[B]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	return spec
}

// HeaderSpec is a DTO documented as request header parameters.
pub struct HeaderSpec {
pub:
	schema validate.Schema
mut:
	schema_error string
}

// header describes the request header DTO `B`.
pub fn header[B]() HeaderSpec {
	mut spec := HeaderSpec{}
	spec.schema = validate.schema[B]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	return spec
}

// CookieSpec is a DTO documented as request cookie parameters.
pub struct CookieSpec {
pub:
	schema validate.Schema
mut:
	schema_error string
}

// cookie describes the request cookie DTO `B`.
pub fn cookie[B]() CookieSpec {
	mut spec := CookieSpec{}
	spec.schema = validate.schema[B]() or {
		spec.schema_error = err.msg()
		validate.Schema{}
	}
	return spec
}

// FieldOpts describes OpenAPI metadata for one DTO field. `name` is the Go
// field name. The validation constraints of the field stay in the validation
// schema; these options add or override documentation metadata such as
// description, examples and format.
// `default`, `example` and `examples` hold scalar values as text and array or
// object values as JSON text.
@[params]
pub struct FieldOpts {
pub:
	name        string
	title       string
	description string
	deprecated  bool
	read_only   bool
	write_only  bool
	format      string
	default     string
	example     string
	examples    []string
}

// field returns field metadata for `name`. The returned value can be reused in
// several `doc.schema` declarations.
pub fn field(name string, opts FieldOpts) FieldOpts {
	return FieldOpts{
		name:        name
		title:       opts.title
		description: opts.description
		deprecated:  opts.deprecated
		read_only:   opts.read_only
		write_only:  opts.write_only
		format:      opts.format
		default:     opts.default
		example:     opts.example
		examples:    opts.examples
	}
}

// file returns field metadata for a binary string field named `name`.
pub fn file(name string, opts FieldOpts) FieldOpts {
	return FieldOpts{
		name:        name
		title:       opts.title
		description: opts.description
		deprecated:  opts.deprecated
		read_only:   opts.read_only
		write_only:  opts.write_only
		format:      'binary'
		default:     opts.default
		example:     opts.example
		examples:    opts.examples
	}
}

// SchemaOpts configures OpenAPI metadata for a DTO component and its fields.
// `default`, `example` and `examples` hold JSON object text.
@[params]
pub struct SchemaOpts {
pub:
	title       string
	description string
	deprecated  bool
	read_only   bool
	write_only  bool
	default     string
	example     string
	examples    []string
	fields      []FieldOpts
}

// OperationOpts describes one documented route: metadata, optional parameter
// DTOs, alternative request bodies and response variants. `security` inherits
// the document requirement when omitted and `security: []` disables it.
@[params]
pub struct OperationOpts {
pub:
	summary       string
	description   string
	operation_id  string
	tags          []string
	deprecated    bool
	external_docs ExternalDocs
	security      ?[]SecurityRequirement
	query         ?QuerySpec
	path          ?PathSpec
	headers       ?HeaderSpec
	cookies       ?CookieSpec
	requests      []RequestSpec
	responses     []ResponseSpec
}
