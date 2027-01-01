module openapi

import strconv
import vix.jsondoc
import vix.plugin.validate

struct SchemaOverride {
	opts   SchemaOpts
	fields map[string]FieldOpts
}

// schema declares OpenAPI metadata for DTO `T`. The validation constraints of
// the DTO stay authoritative; this call only adds or overrides documentation
// metadata and validates that every named field exists.
pub fn (mut d Doc) schema[T](opts SchemaOpts) ! {
	schema := validate.schema[T]()!
	if schema.kind != .object {
		return error('openapi: schema[${schema.name}] must be a struct')
	}
	if schema.name in d.schema_overrides {
		return error('openapi: schema `${schema.name}` is already declared')
	}
	if opts.default != '' {
		validate_meta_value('schema `${schema.name}` default', opts.default, .object)!
	}
	if opts.example != '' {
		validate_meta_value('schema `${schema.name}` example', opts.example, .object)!
	}
	for i, raw in opts.examples {
		validate_meta_value('schema `${schema.name}` example ${i + 1}', raw, .object)!
	}
	mut fields := map[string]FieldOpts{}
	for f in opts.fields {
		if f.name == '' {
			return error('openapi: schema `${schema.name}` has a field override without a name')
		}
		if f.name in fields {
			return error('openapi: schema `${schema.name}` declares field `${f.name}` twice')
		}
		fs := find_field(schema.fields, f.name) or {
			return error('openapi: field `${f.name}` is not a field of `${schema.name}`')
		}
		validate_field_opts(schema.name, fs, f)!
		fields[f.name] = f
	}
	d.schema_overrides[schema.name] = &SchemaOverride{
		opts:   opts
		fields: fields
	}
}

fn validate_field_opts(schema_name string, field validate.FieldSchema, opts FieldOpts) ! {
	if opts.format == 'binary' && field.kind != .string {
		return error('openapi: field `${schema_name}.${opts.name}` is not a string and cannot be a file')
	}
	if opts.default != '' {
		validate_meta_value('field `${schema_name}.${opts.name}` default', opts.default, field.kind)!
	}
	if opts.example != '' {
		validate_meta_value('field `${schema_name}.${opts.name}` example', opts.example, field.kind)!
	}
	for i, raw in opts.examples {
		validate_meta_value('field `${schema_name}.${opts.name}` example ${i + 1}', raw,
			field.kind)!
	}
}

fn validate_meta_value(label string, raw string, kind validate.FieldKind) ! {
	_ = raw_value(raw, kind) or { return error('openapi: ${label} is invalid: ${err.msg()}') }
}

fn raw_value(raw string, kind validate.FieldKind) !JValue {
	if raw == '' {
		return js('')
	}
	return match kind {
		.string { js(raw) }
		.int {
			v := strconv.parse_int(raw, 10, 64) or {
				return error('expected an integer, got `${raw}`')
			}
			jnum(v.str())
		}
		.uint {
			v := strconv.parse_uint(raw, 10, 64) or {
				return error('expected a non-negative integer, got `${raw}`')
			}
			jnum(v.str())
		}
		.float {
			if is_non_finite(raw) {
				return error('expected a finite number, got `${raw}`')
			}
			v := strconv.atof64(raw) or { return error('expected a number, got `${raw}`') }
			jnum(v.str())
		}
		.bool {
			if raw == 'true' {
				jb(true)
			} else if raw == 'false' {
				jb(false)
			} else {
				return error('expected true or false, got `${raw}`')
			}
		}
		.array {
			doc := jsondoc.parse(raw.bytes()) or {
				return error('expected JSON array, got `${raw}`: ${err.msg()}')
			}
			if doc.root().kind() != .array {
				return error('expected JSON array, got `${raw}`')
			}
			jraw(raw)
		}
		.object {
			doc := jsondoc.parse(raw.bytes()) or {
				return error('expected JSON object, got `${raw}`: ${err.msg()}')
			}
			if doc.root().kind() != .object {
				return error('expected JSON object, got `${raw}`')
			}
			jraw(raw)
		}
		else { js(raw) }
	}
}

fn schema_only_opts(opts FieldOpts) FieldOpts {
	return FieldOpts{
		title:    opts.title
		format:   opts.format
		default:  opts.default
		examples: opts.examples
	}
}

struct Components {
	overrides map[string]&SchemaOverride
mut:
	entries []JField
	seen    map[string]string
}

fn new_components(overrides map[string]&SchemaOverride) Components {
	return Components{
		overrides: overrides
		seen:      map[string]string{}
	}
}

fn (mut c Components) object_ref(type_name string, fields []validate.FieldSchema) !string {
	name := component_name(type_name)
	if existing := c.seen[name] {
		if existing != type_name {
			return error('openapi: component name `${name}` collides between `${existing}` and `${type_name}`')
		}
		return name
	}
	c.seen[name] = type_name
	mut override := SchemaOpts{}
	mut field_overrides := map[string]FieldOpts{}
	if ov := c.overrides[type_name] {
		override = ov.opts
		field_overrides = ov.fields
	}
	mut out := []JField{}
	out << jf('type', js('object'))
	out << object_parts(fields, field_overrides, mut c)!
	if override.title != '' {
		out << jf('title', js(override.title))
	}
	if override.description != '' {
		out << jf('description', js(override.description))
	}
	if override.deprecated {
		out << jf('deprecated', jb(true))
	}
	if override.read_only {
		out << jf('readOnly', jb(true))
	}
	if override.write_only {
		out << jf('writeOnly', jb(true))
	}
	if override.default != '' {
		out << jf('default', raw_value(override.default, .object)!)
	}
	if override.example != '' {
		out << jf('example', raw_value(override.example, .object)!)
	}
	if override.examples.len > 0 {
		mut values := []JValue{cap: override.examples.len}
		for raw in override.examples {
			values << raw_value(raw, .object)!
		}
		out << jf('examples', ja(values))
	}
	c.entries << jf(name, jo(out))
	return name
}

fn object_parts(fields []validate.FieldSchema, field_overrides map[string]FieldOpts, mut c Components) ![]JField {
	mut out := []JField{}
	mut properties := []JField{}
	mut required := []JValue{}
	mut conditionals := []JValue{}
	for field in fields {
		key := field_key(field)
		override := field_overrides[field.name] or { FieldOpts{} }
		properties << jf(key, field_schema_value(field, true, override, mut c)!)
		if field.required {
			required << js(key)
		}
		for cond in field.required_if {
			cond_field := find_field(fields, cond.field) or { continue }
			cond_key := field_key(cond_field)
			cond_schema := jo([
				jf('properties', jo([jf(cond_key, jo([jf('const', enum_value(cond.value, cond_field.kind))]))])),
				jf('required', ja([js(cond_key)])),
			])
			conditionals << jo([
				jf('if', cond_schema),
				jf('then', jo([jf('required', ja([js(key)]))])),
			])
		}
	}
	out << jf('properties', jo(properties))
	if required.len > 0 {
		out << jf('required', ja(required))
	}
	if conditionals.len > 0 {
		out << jf('allOf', ja(conditionals))
	}
	return out
}

fn field_key(field validate.FieldSchema) string {
	return if field.json != '' { field.json } else { field.name }
}

fn find_field(fields []validate.FieldSchema, name string) ?validate.FieldSchema {
	for field in fields {
		if field.name == name {
			return field
		}
	}
	return none
}

fn schema_value(s validate.Schema, mut c Components) !JValue {
	if s.kind == .object {
		name := c.object_ref(s.name, s.fields)!
		ref := jo([jf('$ref', js(ref_pointer(name)))])
		if s.optional {
			return jo([jf('anyOf', ja([ref, jo([jf('type', js('null'))])]))])
		}
		return ref
	}
	if s.kind == .array {
		mut out := []JField{}
		out << jf('type', type_value('array', s.optional))
		if !isnil(s.items) {
			out << jf('items', field_schema_value(*s.items, true, FieldOpts{}, mut c)!)
		} else {
			out << jf('items', jo([]))
		}
		return jo(out)
	}
	base := scalar_type(s.kind)
	mut out := []JField{}
	if base != '' {
		out << jf('type', type_value(base, s.optional))
	}
	if s.kind == .uint {
		out << jf('minimum', jnum('0'))
	}
	return jo(out)
}

fn scalar_type(kind validate.FieldKind) string {
	return match kind {
		.string { 'string' }
		.int { 'integer' }
		.uint { 'integer' }
		.float { 'number' }
		.bool { 'boolean' }
		else { '' }
	}
}

fn type_value(base string, nullable bool) JValue {
	if nullable {
		return ja([js(base), js('null')])
	}
	return js(base)
}

fn field_schema_value(f validate.FieldSchema, allow_null bool, override FieldOpts, mut c Components) !JValue {
	nullable := allow_null && f.optional && !f.required
	mut out := []JField{}
	if f.kind == .object {
		if f.type_name != '' {
			name := c.object_ref(f.type_name, f.fields)!
			ref := jo([jf('$ref', js(ref_pointer(name)))])
			if nullable {
				out << jf('anyOf', ja([ref, jo([jf('type', js('null'))])]))
			} else {
				out << jf('$ref', js(ref_pointer(name)))
			}
		} else {
			out << jf('type', type_value('object', nullable))
			out << object_parts(f.fields, map[string]FieldOpts{}, mut c)!
		}
	} else if f.kind == .array {
		out << jf('type', type_value('array', nullable))
		if !isnil(f.items) {
			out << jf('items', field_schema_value(*f.items, allow_null, FieldOpts{}, mut c)!)
		} else {
			out << jf('items', jo([]))
		}
	} else {
		base := scalar_type(f.kind)
		if base != '' {
			out << jf('type', type_value(base, nullable))
		}
		if f.kind == .uint && !f.has_min {
			out << jf('minimum', jnum('0'))
		}
	}
	if f.has_min {
		out << jf('minimum', jnum(f.min.str()))
	}
	if f.has_max {
		out << jf('maximum', jnum(f.max.str()))
	}
	if f.has_min_len {
		if f.kind == .array {
			out << jf('minItems', jnum(f.min_len.str()))
		} else {
			out << jf('minLength', jnum(f.min_len.str()))
		}
	}
	if f.has_max_len {
		if f.kind == .array {
			out << jf('maxItems', jnum(f.max_len.str()))
		} else {
			out << jf('maxLength', jnum(f.max_len.str()))
		}
	}
	mut format := ''
	if f.email {
		format = 'email'
	} else if f.uuid {
		format = 'uuid'
	} else if f.url {
		format = 'uri'
	}
	if override.format != '' {
		format = override.format
	}
	if format != '' {
		out << jf('format', js(format))
	}
	if f.pattern != '' {
		out << jf('pattern', js(f.pattern))
	}
	if f.one_of.len > 0 {
		mut values := []JValue{cap: f.one_of.len}
		for raw in f.one_of {
			values << enum_value(raw, f.kind)
		}
		out << jf('enum', ja(values))
	}
	if f.custom.len > 0 {
		mut names := []JValue{cap: f.custom.len}
		for name in f.custom {
			names << js(name)
		}
		out << jf('x-vix-custom', ja(names))
	}
	if f.same_as != '' {
		out << jf('x-vix-same-as', js(f.same_as))
	}
	if f.required_if.len > 0 {
		mut conditions := []JValue{cap: f.required_if.len}
		for cond in f.required_if {
			conditions << jo([jf('field', js(cond.field)), jf('value', js(cond.value))])
		}
		out << jf('x-vix-required-if', ja(conditions))
	}
	if override.title != '' {
		out << jf('title', js(override.title))
	}
	if override.description != '' {
		out << jf('description', js(override.description))
	}
	if override.deprecated {
		out << jf('deprecated', jb(true))
	}
	if override.read_only {
		out << jf('readOnly', jb(true))
	}
	if override.write_only {
		out << jf('writeOnly', jb(true))
	}
	if override.default != '' {
		out << jf('default', raw_value(override.default, f.kind)!)
	}
	if override.example != '' {
		out << jf('example', raw_value(override.example, f.kind)!)
	}
	if override.examples.len > 0 {
		mut values := []JValue{cap: override.examples.len}
		for raw in override.examples {
			values << raw_value(raw, f.kind)!
		}
		out << jf('examples', ja(values))
	}
	return jo(out)
}

fn is_non_finite(raw string) bool {
	lower := raw.trim_space().to_lower()
	return lower == 'nan' || lower == '+nan' || lower == '-nan' || lower == 'inf'
		|| lower == '+inf' || lower == '-inf' || lower == 'infinity'
		|| lower == '+infinity' || lower == '-infinity'
}

fn enum_value(raw string, kind validate.FieldKind) JValue {
	match kind {
		.int {
			v := strconv.parse_int(raw, 10, 64) or { return js(raw) }
			return jnum(v.str())
		}
		.uint {
			v := strconv.parse_uint(raw, 10, 64) or { return js(raw) }
			return jnum(v.str())
		}
		.float {
			if is_non_finite(raw) {
				return js(raw)
			}
			v := strconv.atof64(raw) or { return js(raw) }
			return jnum(v.str())
		}
		.bool {
			if raw == 'true' {
				return jb(true)
			}
			if raw == 'false' {
				return jb(false)
			}
			return js(raw)
		}
		else {
			return js(raw)
		}
	}
}

fn parameter_value(field validate.FieldSchema, location string, required bool, override FieldOpts, mut c Components) !JValue {
	return parameter_value_named(field, field.name, location, required, override, mut c)
}

fn parameter_value_named(field validate.FieldSchema, name string, location string, required bool, override FieldOpts, mut c Components) !JValue {
	mut param := []JField{}
	param << jf('name', js(name))
	param << jf('in', js(location))
	if required {
		param << jf('required', jb(true))
	}
	if override.description != '' {
		param << jf('description', js(override.description))
	}
	if override.deprecated {
		param << jf('deprecated', jb(true))
	}
	if override.example != '' {
		param << jf('example', raw_value(override.example, field.kind)!)
	}
	param << jf('schema', field_schema_value(field, false, schema_only_opts(override), mut c)!)
	return jo(param)
}

fn path_parameters(path string, spec ?PathSpec, mut c Components) ![]JValue {
	names := path_param_names(normalize_path(path))
	mut overrides := map[string]FieldOpts{}
	if ps := spec {
		if ov := c.overrides[ps.schema.name] {
			overrides = ov.fields
		}
	}
	mut out := []JValue{cap: names.len}
	for name in names {
		mut fields := []JField{}
		fields << jf('name', js(name))
		fields << jf('in', js('path'))
		fields << jf('required', jb(true))
		if ps := spec {
			if field := find_field(ps.schema.fields, name) {
				override := overrides[name] or { FieldOpts{} }
				if override.description != '' {
					fields << jf('description', js(override.description))
				}
				if override.deprecated {
					fields << jf('deprecated', jb(true))
				}
				if override.example != '' {
					fields << jf('example', raw_value(override.example, field.kind)!)
				}
				fields << jf('schema', field_schema_value(field, false, schema_only_opts(override), mut c)!)
				out << jo(fields)
				continue
			}
		}
		fields << jf('schema', jo([jf('type', js('string'))]))
		out << jo(fields)
	}
	return out
}

fn query_parameters(spec QuerySpec, mut c Components) ![]JValue {
	mut out := []JValue{}
	mut overrides := map[string]FieldOpts{}
	if ov := c.overrides[spec.schema.name] {
		overrides = ov.fields
	}
	query_fields(spec.schema.fields, '', false, overrides, mut out, mut c)!
	return out
}

fn query_fields(fields []validate.FieldSchema, prefix string, parent_optional bool, overrides map[string]FieldOpts, mut out []JValue, mut c Components) ! {
	for field in fields {
		name := if prefix == '' { field.name } else { '${prefix}.${field.name}' }
		if field.kind == .object && field.fields.len > 0 {
			mut child_overrides := map[string]FieldOpts{}
			if field.type_name != '' {
				if ov := c.overrides[field.type_name] {
					child_overrides = ov.fields
				}
			}
			query_fields(field.fields, name, parent_optional || field.optional, child_overrides, mut out,
				mut c)!
			continue
		}
		override := overrides[field.name] or { FieldOpts{} }
		required := field.required && !parent_optional
		out << parameter_value_named(field, name, 'query', required, override, mut c)!
	}
	return
}

fn scalar_parameters(schema validate.Schema, location string, mut c Components) ![]JValue {
	mut overrides := map[string]FieldOpts{}
	if ov := c.overrides[schema.name] {
		overrides = ov.fields
	}
	mut out := []JValue{cap: schema.fields.len}
	for field in schema.fields {
		override := overrides[field.name] or { FieldOpts{} }
		out << parameter_value(field, location, field.required, override, mut c)!
	}
	return out
}

fn path_param_names(path string) []string {
	mut out := []string{}
	mut i := 0
	for i < path.len {
		if path[i] == `{` {
			mut j := i + 1
			for j < path.len && path[j] != `}` {
				j++
			}
			if j < path.len {
				mut name := path[i + 1..j]
				if name.starts_with('*') {
					name = name[1..]
				}
				if name != '' {
					out << name
				}
				i = j + 1
				continue
			}
		}
		i++
	}
	return out
}

fn ref_pointer(name string) string {
	return '#/components/schemas/${name}'
}

fn component_name(name string) string {
	mut out := []u8{cap: name.len}
	for ch in name {
		if (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `.` || ch == `-` || ch == `_` {
			out << ch
		} else {
			out << `_`
		}
	}
	if out.len == 0 {
		return 'Schema'
	}
	return out.bytestr()
}
