module openapi

import vix
import vix.plugin.validate

// Doc is an OpenAPI 3.1 document builder bound to one application. Routes stay
// registered through the ordinary router; every operation is attached to a
// registered route with `generate`, `generate_at`, `skip` or `skip_at`, and
// `build` turns the route table and the validation schemas into one JSON
// document.
pub struct Doc {
	app                &vix.App
	title              string
	version            string
	summary            string
	description        string
	terms_of_service   string
	contact            Contact
	license            License
	servers            []Server
	tags               []Tag
	external_docs      ExternalDocs
	security_schemes   []SecurityScheme
	security           []SecurityRequirement
	allow_undocumented bool
mut:
	operations       []OperationSpec
	generated        map[string]bool
	skipped          map[string]vix.RouteInfo
	schema_overrides map[string]&SchemaOverride
	generating       bool
}

// DocOpts configures the document metadata. Title and version default to
// `API` and `1.0.0` when omitted. When `servers` is omitted and the app has a
// configured base URL, that URL becomes the single server entry. An empty
// `servers` list also falls back to the app base URL.
@[params]
pub struct DocOpts {
pub:
	title              string = 'API'
	version            string = '1.0.0'
	summary            string
	description        string
	terms_of_service   string
	contact            Contact
	license            License
	servers            []Server
	tags               []Tag
	external_docs      ExternalDocs
	security_schemes   []SecurityScheme
	security           []SecurityRequirement
	allow_undocumented bool
}

// Generator fills one operation for the route it receives. It is called by
// `Doc.generate` or `Doc.generate_at` and must add exactly one operation for
// that route.
pub type Generator = fn (mut Doc, vix.RouteInfo) !

// new returns an empty document builder for `app`.
pub fn new(app &vix.App, opts DocOpts) Doc {
	mut servers := opts.servers.clone()
	if servers.len == 0 && app.base_url() != '' {
		servers = [
			Server{
				url: app.base_url()
			},
		]
	}
	return Doc{
		app:                app
		title:              opts.title
		version:            opts.version
		summary:            opts.summary
		description:        opts.description
		terms_of_service:   opts.terms_of_service
		contact:            opts.contact
		license:            opts.license
		servers:            servers
		tags:               opts.tags.clone()
		external_docs:      opts.external_docs
		security_schemes:   opts.security_schemes.clone()
		security:           opts.security.clone()
		allow_undocumented: opts.allow_undocumented
		generated:          map[string]bool{}
		skipped:            map[string]vix.RouteInfo{}
		schema_overrides:   map[string]&SchemaOverride{}
	}
}

// generate attaches `generator` to a registered route named by an enum member
// or a non-empty string route name. The route is resolved through the route
// table, so group prefixes are included automatically.
pub fn (mut d Doc) generate[T](target T, generator Generator) ! {
	$if T is string {
		if target == '' {
			return error('openapi: route name must not be empty; use generate_at for an anonymous path')
		}
	} $else $if T is $enum {
		_ = target
	} $else {
		$compile_error('openapi: generate takes a route enum member or a string route name')
	}
	row := d.app.route_for(target)!
	d.generate_row(row, generator)!
}

// generate_at attaches `generator` to an anonymous route by its exact full
// method and pattern from the route table, including any group prefix.
pub fn (mut d Doc) generate_at(method vix.Method, path string, generator Generator) ! {
	if method == .unknown {
		return error('openapi: the unknown method cannot be documented')
	}
	if !path.starts_with('/') {
		return error('openapi: route path `${path}` must start with /')
	}
	row := d.find_row_exact(method, path)!
	d.generate_row(row, generator)!
}

// skip excludes a registered named route from the document. It is for routes
// that intentionally stay outside the public contract.
pub fn (mut d Doc) skip[T](target T) ! {
	$if T is string {
		if target == '' {
			return error('openapi: route name must not be empty; use skip_at for an anonymous path')
		}
	} $else $if T is $enum {
		_ = target
	} $else {
		$compile_error('openapi: skip takes a route enum member or a string route name')
	}
	row := d.app.route_for(target)!
	d.skip_row(row)!
}

// skip_at excludes an anonymous route from the document by its exact full
// method and pattern.
pub fn (mut d Doc) skip_at(method vix.Method, path string) ! {
	if method == .unknown {
		return error('openapi: the unknown method cannot be skipped')
	}
	if !path.starts_with('/') {
		return error('openapi: route path `${path}` must start with /')
	}
	row := d.find_row_exact(method, path)!
	d.skip_row(row)!
}

fn (mut d Doc) generate_row(row vix.RouteInfo, generator Generator) ! {
	if d.generating {
		return error('openapi: a generator must not attach another route')
	}
	key := row_key(row)
	label := route_label(row)
	if key in d.generated {
		return error('openapi: route ${label} is already generated')
	}
	if key in d.skipped {
		return error('openapi: route ${label} is skipped')
	}
	if d.operation_index(row) >= 0 {
		return error('openapi: route ${label} is already documented')
	}
	before := d.operations.len
	d.generating = true
	generator(mut d, row) or {
		d.generating = false
		d.operations = d.operations[..before]
		return error('openapi: generator for ${label}: ${err.msg()}')
	}
	d.generating = false
	if d.operations.len != before + 1 {
		d.operations = d.operations[..before]
		return error('openapi: generator for ${label} must add exactly one operation')
	}
	op := d.operations[before]
	if op.route.method != row.method || op.route.path != row.path {
		d.operations = d.operations[..before]
		return error('openapi: generator for ${label} added an operation for ${route_label(op.route)}')
	}
	d.generated[key] = true
}

fn (mut d Doc) skip_row(row vix.RouteInfo) ! {
	if d.generating {
		return error('openapi: a generator must not skip another route')
	}
	key := row_key(row)
	label := route_label(row)
	if key in d.skipped {
		return error('openapi: route ${label} is already skipped')
	}
	if key in d.generated {
		return error('openapi: route ${label} is already generated')
	}
	if d.operation_index(row) >= 0 {
		return error('openapi: route ${label} is already documented')
	}
	d.skipped[key] = row
}

// operation adds one documented operation for a route-table row. It is the
// low-level writer used by generator functions; `generate` and `generate_at`
// are the normal way to attach it to a route.
pub fn (mut d Doc) operation(route vix.RouteInfo, opts OperationOpts) ! {
	row := d.find_row_exact(route.method, route.path)!
	label := route_label(row)
	if row_key(row) in d.skipped {
		return error('openapi: route ${label} is skipped')
	}
	if d.operation_index(row) >= 0 {
		return error('openapi: route ${label} is already documented')
	}
	normalized_key := normalized_row_key(row)
	for op in d.operations {
		if normalized_row_key(op.route) == normalized_key {
			return error('openapi: route ${label} collides with ${route_label(op.route)} after path normalization')
		}
	}
	mut seen_content := map[string]bool{}
	mut request_required := false
	mut request_description := ''
	for i, req in opts.requests {
		if req.schema_error != '' {
			return error('openapi: request body for ${label}: ${req.schema_error}')
		}
		if !valid_content_type(req.content_type) {
			return error('openapi: request body for ${label} has invalid media type `${req.content_type}`')
		}
		if req.content_type in seen_content {
			return error('openapi: route ${label} declares request media type `${req.content_type}` twice')
		}
		seen_content[req.content_type] = true
		if i == 0 {
			request_required = req.required
			request_description = req.description
		} else {
			if req.required != request_required {
				return error('openapi: route ${label} declares conflicting required flags for request bodies')
			}
			if req.description != request_description {
				return error('openapi: route ${label} declares conflicting descriptions for request bodies')
			}
		}
	}
	if q := opts.query {
		if q.schema_error != '' {
			return error('openapi: query for ${label}: ${q.schema_error}')
		}
		if q.schema.kind != .object {
			return error('openapi: query DTO for ${label} must be a struct')
		}
		validate_query_fields(q.schema.fields, label)!
	}
	if ps := opts.path {
		if ps.schema_error != '' {
			return error('openapi: path DTO for ${label}: ${ps.schema_error}')
		}
		if ps.schema.kind != .object {
			return error('openapi: path DTO for ${label} must be a struct')
		}
		params := path_param_names(normalize_path(row.path))
		for f in ps.schema.fields {
			if !is_scalar_kind(f.kind) {
				return error('openapi: path parameter `${f.name}` must be a scalar')
			}
			if f.name !in params {
				return error('openapi: path parameter `${f.name}` is not a placeholder of route `${row.path}`')
			}
		}
	}
	if hs := opts.headers {
		if hs.schema_error != '' {
			return error('openapi: header DTO for ${label}: ${hs.schema_error}')
		}
		if hs.schema.kind != .object {
			return error('openapi: header DTO for ${label} must be a struct')
		}
		for f in hs.schema.fields {
			if !is_scalar_kind(f.kind) {
				return error('openapi: header parameter `${f.name}` must be a scalar')
			}
			if !valid_header_name(f.name) {
				return error('openapi: header parameter `${f.name}` is not a valid header name')
			}
		}
	}
	if cs := opts.cookies {
		if cs.schema_error != '' {
			return error('openapi: cookie DTO for ${label}: ${cs.schema_error}')
		}
		if cs.schema.kind != .object {
			return error('openapi: cookie DTO for ${label} must be a struct')
		}
		for f in cs.schema.fields {
			if !is_scalar_kind(f.kind) {
				return error('openapi: cookie parameter `${f.name}` must be a scalar')
			}
			if !valid_cookie_name(f.name) {
				return error('openapi: cookie parameter `${f.name}` is not a valid cookie name')
			}
		}
	}
	if opts.responses.len == 0 {
		return error('openapi: route ${label} needs at least one response')
	}
	mut seen_responses := map[string]bool{}
	mut status_body := map[string]string{}
	mut status_description := map[string]string{}
	mut seen_headers := map[string]bool{}
	for r in opts.responses {
		if r.schema_error != '' {
			return error('openapi: response for ${label}: ${r.schema_error}')
		}
		if r.description == '' {
			return error('openapi: response for ${label} needs a description')
		}
		status_key := response_status_key(r) or {
			return error('openapi: response for ${label}: ${err.msg()}')
		}
		if !valid_content_type(r.content_type) {
			return error('openapi: response ${status_key} for ${label} has invalid media type `${r.content_type}`')
		}
		has_body := r.schema != none
		if has_body && (status_key == '204' || status_key == '304') {
			return error('openapi: response ${status_key} for ${label} must not have a body')
		}
		if previous := status_description[status_key] {
			if previous != r.description {
				return error('openapi: route ${label} declares conflicting descriptions for response ${status_key}')
			}
		} else {
			status_description[status_key] = r.description
		}
		kind := if has_body { 'body' } else { 'empty' }
		if previous := status_body[status_key] {
			if previous != kind {
				return error('openapi: route ${label} declares response ${status_key} both with and without a body')
			}
		} else {
			status_body[status_key] = kind
		}
		key := '${status_key}\x00${if has_body { r.content_type } else { '' }}'
		if key in seen_responses {
			return error('openapi: route ${label} declares response ${status_key} ${if has_body {
				r.content_type
			} else {
				'without a body'
			}} twice')
		}
		seen_responses[key] = true
		for h in r.headers {
			if h.schema_error != '' {
				return error('openapi: response header for ${label}: ${h.schema_error}')
			}
			if !valid_header_name(h.name) {
				return error('openapi: response header `${h.name}` for ${label} is not a valid header name')
			}
			if !response_header_schema_is_scalar(h.schema) {
				return error('openapi: response header `${h.name}` for ${label} must be a scalar or an array of scalars')
			}
			hkey := '${status_key}\x00${h.name}'
			if hkey in seen_headers {
				return error('openapi: response ${status_key} for ${label} declares header `${h.name}` twice')
			}
			seen_headers[hkey] = true
		}
	}
	if opts.external_docs.url != '' || opts.external_docs.description != '' {
		validate_external_docs('external docs for ${label}', opts.external_docs)!
	}
	if opts.tags.len > 0 {
		mut seen_tags := map[string]bool{}
		for tag in opts.tags {
			if tag == '' {
				return error('openapi: route ${label} has an empty tag')
			}
			if tag in seen_tags {
				return error('openapi: route ${label} declares tag `${tag}` twice')
			}
			seen_tags[tag] = true
		}
	}
	if sec := opts.security {
		d.validate_security_requirements(sec, 'operation ${label}')!
	}
	d.operations << OperationSpec{
		route:         row
		summary:       opts.summary
		description:   opts.description
		operation_id:  opts.operation_id
		tags:          opts.tags.clone()
		deprecated:    opts.deprecated
		external_docs: opts.external_docs
		security:      opts.security
		query:         opts.query
		path_spec:     opts.path
		headers:       opts.headers
		cookies:       opts.cookies
		requests:      opts.requests.clone()
		responses:     opts.responses.clone()
	}
}

// Document is a built OpenAPI 3.1 JSON document. `write` answers an ordinary
// route with the stored JSON and the right content type.
pub struct Document {
pub:
	json string
}

// write sends the document as `application/json; charset=utf-8` through the
// current response.
pub fn (d &Document) write(mut c vix.Ctx) ! {
	c.resp.set_header(.content_type, 'application/json; charset=utf-8')!
	c.resp.text(d.json)
}

// build validates the document against the application and returns it as one
// OpenAPI 3.1 JSON document. It fails on a missing route, a stale operation,
// a skipped route that also has an operation, duplicate operation ids,
// conflicting request or response variants or invalid document metadata.
pub fn (d &Doc) build() !Document {
	d.validate_document()!
	rows := d.app.route_table()
	mut row_keys := map[string]bool{}
	for row in rows {
		row_keys[row_key(row)] = true
	}
	for key, row in d.skipped {
		if key !in row_keys {
			return error('openapi: skipped route ${route_label(row)} has no registered route')
		}
	}
	mut missing := []string{}
	for row in rows {
		key := row_key(row)
		idx := d.operation_index(row)
		if key in d.skipped {
			if idx >= 0 {
				return error('openapi: route ${route_label(row)} is both skipped and documented')
			}
			continue
		}
		if idx < 0 && !d.allow_undocumented {
			missing << route_label(row)
		}
	}
	if missing.len > 0 {
		return error('openapi: routes are missing from the document: ${missing.join(', ')}')
	}
	for op in d.operations {
		if row_key(op.route) !in row_keys {
			return error('openapi: documented operation ${route_label(op.route)} has no registered route')
		}
	}
	mut ids := map[string]string{}
	for op in d.operations {
		id := operation_id_for(op)
		if id == '' {
			return error('openapi: operation ${route_label(op.route)} has an empty operationId')
		}
		label := route_label(op.route)
		if previous := ids[id] {
			return error('openapi: operationId `${id}` is used by both ${previous} and ${label}')
		}
		ids[id] = label
	}
	json := d.render()!
	return Document{
		json: json
	}
}

fn (d &Doc) find_row_exact(method vix.Method, path string) !vix.RouteInfo {
	for row in d.app.route_table() {
		if row.method == method && row.path == path {
			return row
		}
	}
	return error('openapi: route ${method.str()} ${path} is not registered')
}

fn (d &Doc) operation_index(row vix.RouteInfo) int {
	for i, op in d.operations {
		if op.route.method == row.method && op.route.path == row.path {
			return i
		}
	}
	return -1
}

fn row_key(row vix.RouteInfo) string {
	return '${method_key(row.method)}\x00${row.path}'
}

fn normalized_row_key(row vix.RouteInfo) string {
	return '${method_key(row.method)}\x00${normalize_path(row.path)}'
}

fn route_label(row vix.RouteInfo) string {
	return '${row.method.str()} ${row.path}'
}

fn operation_id_for(op OperationSpec) string {
	if op.operation_id != '' {
		return op.operation_id
	}
	if op.route.name != '' {
		return op.route.name
	}
	return default_operation_id(op.route.method, op.route.path)
}

fn is_scalar_kind(kind validate.FieldKind) bool {
	return kind == .string || kind == .int || kind == .uint || kind == .float || kind == .bool
}

fn response_header_schema_is_scalar(schema validate.Schema) bool {
	if is_scalar_kind(schema.kind) {
		return true
	}
	if schema.kind == .array && !isnil(schema.items) {
		return is_scalar_kind(schema.items.kind)
	}
	return false
}

fn validate_query_fields(fields []validate.FieldSchema, label string) ! {
	for f in fields {
		if f.kind == .object {
			if f.fields.len == 0 {
				return error('openapi: query field `${f.name}` for ${label} must be a scalar or a nested struct')
			}
			validate_query_fields(f.fields, label)!
		} else if f.kind == .array {
			if isnil(f.items) || !is_scalar_kind(f.items.kind) {
				return error('openapi: query field `${f.name}` for ${label} must be an array of scalars')
			}
		} else if !is_scalar_kind(f.kind) {
			return error('openapi: query field `${f.name}` for ${label} must be a scalar or a nested struct')
		}
	}
}

fn response_status_key(r ResponseSpec) !string {
	if r.status_key != '' {
		if r.status != 200 {
			return error('response cannot set both status ${r.status} and status_key `${r.status_key}`')
		}
		if r.status_key == 'default' {
			return r.status_key
		}
		if r.status_key.len == 3 && r.status_key[0] >= `1` && r.status_key[0] <= `5`
			&& r.status_key[1] == `X` && r.status_key[2] == `X` {
			return r.status_key
		}
		return error('invalid status key `${r.status_key}`; use default or a range such as 2XX')
	}
	if r.status < 100 || r.status > 599 {
		return error('invalid status ${r.status}')
	}
	return r.status.str()
}

fn (d &Doc) validate_document() ! {
	if d.title == '' {
		return error('openapi: document title must not be empty')
	}
	if d.version == '' {
		return error('openapi: document version must not be empty')
	}
	if d.terms_of_service != '' && !valid_url(d.terms_of_service) {
		return error('openapi: terms of service `${d.terms_of_service}` must start with http:// or https://')
	}
	validate_contact(d.contact)!
	validate_license(d.license)!
	if d.external_docs.url != '' || d.external_docs.description != '' {
		validate_external_docs('document external docs', d.external_docs)!
	}
	d.validate_servers()!
	d.validate_tags()!
	d.validate_security_schemes()!
	d.validate_security_requirements(d.security, 'document security')!
	for op in d.operations {
		if op.external_docs.url != '' || op.external_docs.description != '' {
			validate_external_docs('external docs for ${route_label(op.route)}', op.external_docs)!
		}
		if sec := op.security {
			d.validate_security_requirements(sec, 'operation ${route_label(op.route)}')!
		}
	}
}

fn validate_contact(c Contact) ! {
	if c.name == '' && c.url == '' && c.email == '' {
		return
	}
	if c.url != '' && !valid_url(c.url) {
		return error('openapi: contact url `${c.url}` must start with http:// or https://')
	}
	if c.email != '' {
		parts := c.email.split('@')
		if parts.len != 2 || parts[0] == '' || parts[1] == '' || c.email.contains(' ')
			|| c.email.contains('\t') {
			return error('openapi: contact email `${c.email}` is not valid')
		}
	}
}

fn validate_license(l License) ! {
	if l.name == '' && l.identifier == '' && l.url == '' {
		return
	}
	if l.name == '' {
		return error('openapi: license name must not be empty')
	}
	if l.identifier != '' && l.url != '' {
		return error('openapi: license cannot set both identifier and url')
	}
	if l.url != '' && !valid_url(l.url) {
		return error('openapi: license url `${l.url}` must start with http:// or https://')
	}
}

fn validate_external_docs(label string, docs ExternalDocs) ! {
	if docs.url == '' {
		return error('openapi: ${label} needs a url')
	}
	if !valid_url(docs.url) {
		return error('openapi: ${label} url `${docs.url}` must start with http:// or https://')
	}
}

fn (d &Doc) validate_servers() ! {
	mut seen_urls := map[string]bool{}
	for server in d.servers {
		if server.url == '' {
			return error('openapi: server url must not be empty')
		}
		if !valid_server_url(server.url) {
			return error('openapi: server url `${server.url}` must be absolute or start with /')
		}
		if server.url in seen_urls {
			return error('openapi: server `${server.url}` is declared twice')
		}
		seen_urls[server.url] = true
		mut seen_vars := map[string]bool{}
		for variable in server.variables {
			if variable.name == '' {
				return error('openapi: server `${server.url}` has a variable without a name')
			}
			if variable.name in seen_vars {
				return error('openapi: server `${server.url}` declares variable `${variable.name}` twice')
			}
			seen_vars[variable.name] = true
			if variable.default == '' {
				return error('openapi: server variable `${variable.name}` needs a default')
			}
			if variable.values.len > 0 {
				if variable.default !in variable.values {
					return error('openapi: server variable `${variable.name}` default is not one of its values')
				}
				mut seen_values := map[string]bool{}
				for value in variable.values {
					if value in seen_values {
						return error('openapi: server variable `${variable.name}` declares value `${value}` twice')
					}
					seen_values[value] = true
				}
			}
		}
	}
}

fn (d &Doc) validate_tags() ! {
	mut seen := map[string]bool{}
	for tag in d.tags {
		if tag.name == '' {
			return error('openapi: tag name must not be empty')
		}
		if tag.name in seen {
			return error('openapi: tag `${tag.name}` is declared twice')
		}
		seen[tag.name] = true
		if tag.external_docs.url != '' || tag.external_docs.description != '' {
			validate_external_docs('tag `${tag.name}` external docs', tag.external_docs)!
		}
	}
}

fn (d &Doc) validate_security_schemes() ! {
	mut seen := map[string]bool{}
	for scheme in d.security_schemes {
		if scheme.name == '' {
			return error('openapi: security scheme name must not be empty')
		}
		if !valid_component_key(scheme.name) {
			return error('openapi: security scheme name `${scheme.name}` may contain only letters, digits, dot, dash and underscore')
		}
		if scheme.name in seen {
			return error('openapi: security scheme `${scheme.name}` is declared twice')
		}
		seen[scheme.name] = true
		validate_security_scheme(scheme)!
	}
}

fn validate_security_scheme(s SecurityScheme) ! {
	match s.kind {
		.api_key {
			if s.param_name == '' {
				return error('openapi: apiKey security scheme `${s.name}` needs a parameter name')
			}
		}
		.http {
			if s.scheme == '' {
				return error('openapi: HTTP security scheme `${s.name}` needs a scheme')
			}
		}
		.oauth2 {
			if !oauth_flows_present(s.flows) {
				return error('openapi: OAuth2 security scheme `${s.name}` needs at least one flow')
			}
			validate_oauth_flow('implicit', s.flows.implicit, true, false)!
			validate_oauth_flow('password', s.flows.password, false, true)!
			validate_oauth_flow('clientCredentials', s.flows.client_credentials, false, true)!
			validate_oauth_flow('authorizationCode', s.flows.authorization_code, true, true)!
		}
		.open_id_connect {
			if s.open_id_connect_url == '' {
				return error('openapi: OpenID Connect security scheme `${s.name}` needs a URL')
			}
			if !valid_url(s.open_id_connect_url) {
				return error('openapi: OpenID Connect URL `${s.open_id_connect_url}` must start with http:// or https://')
			}
		}
		.mutual_tls {}
	}
}

fn oauth_flow_present(f OAuthFlow) bool {
	return f.authorization_url != '' || f.token_url != '' || f.refresh_url != '' || f.scopes.len > 0
}

fn oauth_flows_present(flows OAuthFlows) bool {
	return oauth_flow_present(flows.implicit) || oauth_flow_present(flows.password)
		|| oauth_flow_present(flows.client_credentials) || oauth_flow_present(flows.authorization_code)
}

fn validate_oauth_flow(name string, flow OAuthFlow, needs_auth bool, needs_token bool) ! {
	if !oauth_flow_present(flow) {
		return
	}
	if needs_auth && flow.authorization_url == '' {
		return error('openapi: OAuth2 ${name} flow needs an authorization URL')
	}
	if needs_token && flow.token_url == '' {
		return error('openapi: OAuth2 ${name} flow needs a token URL')
	}
	if flow.authorization_url != '' && !valid_url(flow.authorization_url) {
		return error('openapi: OAuth2 ${name} authorization URL must start with http:// or https://')
	}
	if flow.token_url != '' && !valid_url(flow.token_url) {
		return error('openapi: OAuth2 ${name} token URL must start with http:// or https://')
	}
	if flow.refresh_url != '' && !valid_url(flow.refresh_url) {
		return error('openapi: OAuth2 ${name} refresh URL must start with http:// or https://')
	}
	mut seen := map[string]bool{}
	for scope in flow.scopes {
		if scope.name == '' {
			return error('openapi: OAuth2 ${name} flow has a scope without a name')
		}
		if scope.name in seen {
			return error('openapi: OAuth2 ${name} flow declares scope `${scope.name}` twice')
		}
		seen[scope.name] = true
	}
}

fn (d &Doc) validate_security_requirements(reqs []SecurityRequirement, context string) ! {
	for req in reqs {
		mut seen := map[string]bool{}
		for ref in req.schemes {
			if ref.name == '' {
				return error('openapi: ${context} has a security scheme reference without a name')
			}
			if ref.name in seen {
				return error('openapi: ${context} lists security scheme `${ref.name}` twice')
			}
			seen[ref.name] = true
			scheme := d.find_security_scheme(ref.name) or {
				return error('openapi: ${context} refers to unknown security scheme `${ref.name}`')
			}
			if scheme.kind != .oauth2 && scheme.kind != .open_id_connect && ref.scopes.len > 0 {
				return error('openapi: ${context} gives scopes to security scheme `${ref.name}` which does not use them')
			}
			mut seen_scopes := map[string]bool{}
			for scope in ref.scopes {
				if scope in seen_scopes {
					return error('openapi: ${context} lists scope `${scope}` twice for scheme `${ref.name}`')
				}
				seen_scopes[scope] = true
				if scheme.kind == .oauth2 && !oauth_scheme_has_scope(scheme, scope) {
					return error('openapi: ${context} uses unknown OAuth2 scope `${scope}` of scheme `${ref.name}`')
				}
			}
		}
	}
}

fn (d &Doc) find_security_scheme(name string) ?SecurityScheme {
	for scheme in d.security_schemes {
		if scheme.name == name {
			return scheme
		}
	}
	return none
}

fn oauth_scheme_has_scope(scheme SecurityScheme, name string) bool {
	for flow in [scheme.flows.implicit, scheme.flows.password, scheme.flows.client_credentials,
		scheme.flows.authorization_code] {
		for scope in flow.scopes {
			if scope.name == name {
				return true
			}
		}
	}
	return false
}

fn valid_url(value string) bool {
	return value.starts_with('http://') || value.starts_with('https://')
}

fn valid_component_key(value string) bool {
	if value == '' {
		return false
	}
	for ch in value {
		if !((ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `.` || ch == `-` || ch == `_`) {
			return false
		}
	}
	return true
}

fn valid_server_url(value string) bool {
	return value.starts_with('/') || valid_url(value)
}

fn valid_content_type(value string) bool {
	if value == '' || !value.contains('/') || value.contains(' ') || value.contains('\t')
		|| value.contains('\r') || value.contains('\n') {
		return false
	}
	parts := value.split('/')
	if parts.len != 2 || parts[0] == '' || parts[1] == '' {
		return false
	}
	return true
}

fn valid_header_name(value string) bool {
	if value == '' {
		return false
	}
	for ch in value {
		if !is_token_char(ch) {
			return false
		}
	}
	return true
}

fn valid_cookie_name(value string) bool {
	if value == '' {
		return false
	}
	for ch in value {
		if ch <= 0x20 || ch >= 0x7f || ch == `;` || ch == `,` || ch == `=` {
			return false
		}
	}
	return true
}

fn is_token_char(ch u8) bool {
	if (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`) {
		return true
	}
	return ch in [`!`, `#`, `$`, `%`, `&`, `'`, `*`, `+`, `-`, `.`, `^`, `_`, `|`, `~`] || ch == 96
}

fn normalize_path(path string) string {
	mut out := []u8{cap: path.len}
	mut i := 0
	for i < path.len {
		if path[i] == `{` && i + 1 < path.len && path[i + 1] == `*` {
			out << `{`
			i += 2
		} else {
			out << path[i]
			i++
		}
	}
	return out.bytestr()
}

fn method_key(method vix.Method) string {
	return match method {
		.get { 'get' }
		.post { 'post' }
		.put { 'put' }
		.patch { 'patch' }
		.delete { 'delete' }
		.head { 'head' }
		.options { 'options' }
		.unknown { 'unknown' }
	}
}

fn default_operation_id(method vix.Method, path string) string {
	mut out := []u8{cap: path.len + 8}
	for ch in method_key(method) {
		out << ch
	}
	mut last_underscore := false
	for ch in path {
		if (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`) {
			out << ch
			last_underscore = false
		} else if !last_underscore {
			out << `_`
			last_underscore = true
		}
	}
	for out.len > 0 && out[out.len - 1] == `_` {
		out.pop()
	}
	return out.bytestr()
}

fn default_status_text(status int) string {
	return match status {
		200 { 'OK' }
		201 { 'Created' }
		202 { 'Accepted' }
		204 { 'No Content' }
		400 { 'Bad Request' }
		401 { 'Unauthorized' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		409 { 'Conflict' }
		422 { 'Unprocessable Entity' }
		500 { 'Internal Server Error' }
		else { 'Response' }
	}
}

fn default_status_key_text(key string) string {
	if key == 'default' {
		return 'Default response'
	}
	return '${key} response'
}

struct OperationSpec {
	route         vix.RouteInfo
	summary       string
	description   string
	operation_id  string
	tags          []string
	deprecated    bool
	external_docs ExternalDocs
	security      ?[]SecurityRequirement
	query         ?QuerySpec
	path_spec     ?PathSpec
	headers       ?HeaderSpec
	cookies       ?CookieSpec
	requests      []RequestSpec
	responses     []ResponseSpec
}
