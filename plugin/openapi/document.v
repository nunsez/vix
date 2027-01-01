module openapi

fn (d &Doc) render() !string {
	mut components := new_components(d.schema_overrides)
	mut root := []JField{}
	root << jf('openapi', js('3.1.0'))
	root << jf('info', render_info(d))
	if d.servers.len > 0 {
		root << jf('servers', render_servers(d))
	}
	if d.tags.len > 0 {
		root << jf('tags', render_tags(d))
	}
	paths := render_paths(d, mut components)!
	root << jf('paths', jo(paths))
	if components.entries.len > 0 || d.security_schemes.len > 0 {
		root << jf('components', render_components(d, components))
	}
	if d.security.len > 0 {
		root << jf('security', render_security(d.security))
	}
	if d.external_docs.url != '' {
		root << jf('externalDocs', render_external_docs(d.external_docs))
	}
	return render_json(jo(root))
}

fn render_info(d &Doc) JValue {
	mut info := []JField{}
	info << jf('title', js(d.title))
	if d.summary != '' {
		info << jf('summary', js(d.summary))
	}
	if d.description != '' {
		info << jf('description', js(d.description))
	}
	if d.terms_of_service != '' {
		info << jf('termsOfService', js(d.terms_of_service))
	}
	if !contact_empty(d.contact) {
		mut contact := []JField{}
		if d.contact.name != '' {
			contact << jf('name', js(d.contact.name))
		}
		if d.contact.url != '' {
			contact << jf('url', js(d.contact.url))
		}
		if d.contact.email != '' {
			contact << jf('email', js(d.contact.email))
		}
		info << jf('contact', jo(contact))
	}
	if !license_empty(d.license) {
		mut license := []JField{}
		license << jf('name', js(d.license.name))
		if d.license.identifier != '' {
			license << jf('identifier', js(d.license.identifier))
		}
		if d.license.url != '' {
			license << jf('url', js(d.license.url))
		}
		info << jf('license', jo(license))
	}
	info << jf('version', js(d.version))
	return jo(info)
}

fn contact_empty(c Contact) bool {
	return c.name == '' && c.url == '' && c.email == ''
}

fn license_empty(l License) bool {
	return l.name == '' && l.identifier == '' && l.url == ''
}

fn render_servers(d &Doc) JValue {
	mut servers := []JValue{cap: d.servers.len}
	for s in d.servers {
		mut fields := []JField{}
		fields << jf('url', js(s.url))
		if s.description != '' {
			fields << jf('description', js(s.description))
		}
		if s.variables.len > 0 {
			mut variables := []JField{cap: s.variables.len}
			for v in s.variables {
				mut vf := []JField{}
				vf << jf('default', js(v.default))
				if v.description != '' {
					vf << jf('description', js(v.description))
				}
				if v.values.len > 0 {
					mut values := []JValue{cap: v.values.len}
					for value in v.values {
						values << js(value)
					}
					vf << jf('enum', ja(values))
				}
				variables << jf(v.name, jo(vf))
			}
			fields << jf('variables', jo(variables))
		}
		servers << jo(fields)
	}
	return ja(servers)
}

fn render_tags(d &Doc) JValue {
	mut tags := []JValue{cap: d.tags.len}
	for tag in d.tags {
		mut fields := []JField{}
		fields << jf('name', js(tag.name))
		if tag.description != '' {
			fields << jf('description', js(tag.description))
		}
		if tag.external_docs.url != '' {
			fields << jf('externalDocs', render_external_docs(tag.external_docs))
		}
		tags << jo(fields)
	}
	return ja(tags)
}

fn render_external_docs(docs ExternalDocs) JValue {
	mut fields := []JField{}
	fields << jf('url', js(docs.url))
	if docs.description != '' {
		fields << jf('description', js(docs.description))
	}
	return jo(fields)
}

fn render_security_schemes(d &Doc) JValue {
	mut schemes := []JField{cap: d.security_schemes.len}
	for s in d.security_schemes {
		mut fields := []JField{}
		fields << jf('type', js(security_kind_name(s.kind)))
		if s.description != '' {
			fields << jf('description', js(s.description))
		}
		match s.kind {
			.api_key {
				fields << jf('name', js(s.param_name))
				fields << jf('in', js(security_location_name(s.location)))
			}
			.http {
				fields << jf('scheme', js(s.scheme))
				if s.bearer_format != '' {
					fields << jf('bearerFormat', js(s.bearer_format))
				}
			}
			.oauth2 {
				fields << jf('flows', render_oauth_flows(s.flows))
			}
			.open_id_connect {
				fields << jf('openIdConnectUrl', js(s.open_id_connect_url))
			}
			.mutual_tls {}
		}
		schemes << jf(s.name, jo(fields))
	}
	return jo(schemes)
}

fn security_kind_name(kind SecuritySchemeKind) string {
	return match kind {
		.api_key { 'apiKey' }
		.http { 'http' }
		.oauth2 { 'oauth2' }
		.open_id_connect { 'openIdConnect' }
		.mutual_tls { 'mutualTLS' }
	}
}

fn security_location_name(location SecurityLocation) string {
	return match location {
		.query { 'query' }
		.header { 'header' }
		.cookie { 'cookie' }
	}
}

fn render_oauth_flows(flows OAuthFlows) JValue {
	mut out := []JField{}
	if oauth_flow_present(flows.implicit) {
		out << jf('implicit', render_oauth_flow(flows.implicit))
	}
	if oauth_flow_present(flows.password) {
		out << jf('password', render_oauth_flow(flows.password))
	}
	if oauth_flow_present(flows.client_credentials) {
		out << jf('clientCredentials', render_oauth_flow(flows.client_credentials))
	}
	if oauth_flow_present(flows.authorization_code) {
		out << jf('authorizationCode', render_oauth_flow(flows.authorization_code))
	}
	return jo(out)
}

fn render_oauth_flow(flow OAuthFlow) JValue {
	mut fields := []JField{}
	if flow.authorization_url != '' {
		fields << jf('authorizationUrl', js(flow.authorization_url))
	}
	if flow.token_url != '' {
		fields << jf('tokenUrl', js(flow.token_url))
	}
	if flow.refresh_url != '' {
		fields << jf('refreshUrl', js(flow.refresh_url))
	}
	mut scopes := []JField{cap: flow.scopes.len}
	for scope in flow.scopes {
		scopes << jf(scope.name, js(scope.description))
	}
	fields << jf('scopes', jo(scopes))
	return jo(fields)
}

fn render_security(requirements []SecurityRequirement) JValue {
	mut out := []JValue{cap: requirements.len}
	for req in requirements {
		mut fields := []JField{cap: req.schemes.len}
		for ref in req.schemes {
			mut scopes := []JValue{cap: ref.scopes.len}
			for scope in ref.scopes {
				scopes << js(scope)
			}
			fields << jf(ref.name, ja(scopes))
		}
		out << jo(fields)
	}
	return ja(out)
}

fn render_components(d &Doc, components Components) JValue {
	mut fields := []JField{}
	if components.entries.len > 0 {
		fields << jf('schemas', jo(components.entries))
	}
	if d.security_schemes.len > 0 {
		fields << jf('securitySchemes', render_security_schemes(d))
	}
	return jo(fields)
}

fn render_paths(d &Doc, mut components Components) ![]JField {
	mut methods_by_path := map[string][]JField{}
	mut path_order := []string{}
	for op in d.operations {
		route_path := normalize_path(op.route.path)
		if route_path !in methods_by_path {
			methods_by_path[route_path] = []JField{}
			path_order << route_path
		}
		mut methods := methods_by_path[route_path] or { []JField{} }
		methods << jf(method_key(op.route.method), operation_value(op, mut components)!)
		methods_by_path[route_path] = methods
	}
	mut out := []JField{cap: path_order.len}
	for route_path in path_order {
		out << jf(route_path, jo(methods_by_path[route_path]))
	}
	return out
}

fn operation_value(op OperationSpec, mut c Components) !JValue {
	mut fields := []JField{}
	if op.summary != '' {
		fields << jf('summary', js(op.summary))
	}
	if op.description != '' {
		fields << jf('description', js(op.description))
	}
	fields << jf('operationId', js(operation_id_for(op)))
	if op.tags.len > 0 {
		mut tags := []JValue{cap: op.tags.len}
		for tag in op.tags {
			tags << js(tag)
		}
		fields << jf('tags', ja(tags))
	}
	if op.deprecated {
		fields << jf('deprecated', jb(true))
	}
	if op.external_docs.url != '' {
		fields << jf('externalDocs', render_external_docs(op.external_docs))
	}
	if sec := op.security {
		fields << jf('security', render_security(sec))
	}
	mut params := []JValue{}
	params << path_parameters(op.route.path, op.path_spec, mut c)!
	if q := op.query {
		params << query_parameters(q, mut c)!
	}
	if hs := op.headers {
		params << scalar_parameters(hs.schema, 'header', mut c)!
	}
	if cs := op.cookies {
		params << scalar_parameters(cs.schema, 'cookie', mut c)!
	}
	if params.len > 0 {
		fields << jf('parameters', ja(params))
	}
	if op.requests.len > 0 {
		mut content := []JField{}
		mut required := false
		mut description := ''
		for req in op.requests {
			if req.required {
				required = true
			}
			if description == '' && req.description != '' {
				description = req.description
			}
			content << jf(req.content_type, jo([jf('schema', schema_value(req.schema, mut c)!)]))
		}
		mut body := []JField{}
		if description != '' {
			body << jf('description', js(description))
		}
		if required {
			body << jf('required', jb(true))
		}
		body << jf('content', jo(content))
		fields << jf('requestBody', jo(body))
	}
	responses := response_values(op.responses, mut c)!
	if responses.len > 0 {
		fields << jf('responses', jo(responses))
	}
	return jo(fields)
}

struct ResponseGroup {
	key         string
	description string
mut:
	contents     []JField
	seen_content map[string]bool
	headers      []ResponseHeaderSpec
	seen_headers map[string]bool
}

fn response_values(specs []ResponseSpec, mut c Components) ![]JField {
	mut groups := []ResponseGroup{}
	mut index := map[string]int{}
	for spec in specs {
		key := response_status_key(spec)!
		mut group_idx := index[key] or { -1 }
		if group_idx < 0 {
			index[key] = groups.len
			groups << ResponseGroup{
				key:          key
				description:  spec.description
				seen_content: map[string]bool{}
				seen_headers: map[string]bool{}
			}
			group_idx = groups.len - 1
		}
		if s := spec.schema {
			if spec.content_type !in groups[group_idx].seen_content {
				groups[group_idx].seen_content[spec.content_type] = true
				schema := schema_value(s, mut c)!
				groups[group_idx].contents << jf(spec.content_type, jo([jf('schema', schema)]))
			}
		}
		for h in spec.headers {
			if h.name !in groups[group_idx].seen_headers {
				groups[group_idx].seen_headers[h.name] = true
				groups[group_idx].headers << h
			}
		}
	}
	mut out := []JField{}
	for group in groups {
		mut entry := []JField{}
		entry << jf('description', js(group.description))
		if group.headers.len > 0 {
			mut headers := []JField{cap: group.headers.len}
			for h in group.headers {
				mut hf := []JField{}
				if h.description != '' {
					hf << jf('description', js(h.description))
				}
				if h.required {
					hf << jf('required', jb(true))
				}
				hf << jf('schema', schema_value(h.schema, mut c)!)
				headers << jf(h.name, jo(hf))
			}
			entry << jf('headers', jo(headers))
		}
		if group.contents.len > 0 {
			entry << jf('content', jo(group.contents))
		}
		out << jf(group.key, jo(entry))
	}
	return out
}
