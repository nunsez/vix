module openapi

import strings

type JValue = JBool | JNumber | JString | JArray | JObject | JNull | JRaw

struct JBool {
	v bool
}

struct JNumber {
	s string
}

struct JString {
	v string
}

struct JArray {
	items []JValue
}

struct JObject {
	fields []JField
}

struct JNull {}

struct JRaw {
	s string
}

struct JField {
	key   string
	value JValue
}

fn jraw(s string) JValue {
	return JRaw{
		s: s
	}
}

fn js(s string) JValue {
	return JString{
		v: s
	}
}

fn jnum(s string) JValue {
	return JNumber{
		s: s
	}
}

fn jb(v bool) JValue {
	return JBool{
		v: v
	}
}

fn ja(items []JValue) JValue {
	return JArray{
		items: items
	}
}

fn jo(fields []JField) JValue {
	return JObject{
		fields: fields
	}
}

fn jf(key string, value JValue) JField {
	return JField{
		key:   key
		value: value
	}
}

fn render_json(value JValue) string {
	mut sb := strings.new_builder(1024)
	write_value(mut sb, value, 0)
	return sb.str()
}

fn write_value(mut sb strings.Builder, value JValue, depth int) {
	match value {
		JBool {
			sb.write_string(if value.v { 'true' } else { 'false' })
		}
		JNumber {
			sb.write_string(value.s)
		}
		JString {
			write_json_string(mut sb, value.v)
		}
		JNull {
			sb.write_string('null')
		}
		JRaw {
			sb.write_string(value.s)
		}
		JArray {
			if value.items.len == 0 {
				sb.write_string('[]')
				return
			}
			sb.write_string('[\n')
			for i, item in value.items {
				write_indent(mut sb, depth + 1)
				write_value(mut sb, item, depth + 1)
				if i < value.items.len - 1 {
					sb.write_u8(`,`)
				}
				sb.write_u8(`\n`)
			}
			write_indent(mut sb, depth)
			sb.write_u8(`]`)
		}
		JObject {
			if value.fields.len == 0 {
				sb.write_string('{}')
				return
			}
			sb.write_string('{\n')
			for i, field in value.fields {
				write_indent(mut sb, depth + 1)
				write_json_string(mut sb, field.key)
				sb.write_string(': ')
				write_value(mut sb, field.value, depth + 1)
				if i < value.fields.len - 1 {
					sb.write_u8(`,`)
				}
				sb.write_u8(`\n`)
			}
			write_indent(mut sb, depth)
			sb.write_u8(`}`)
		}
	}
}

fn write_indent(mut sb strings.Builder, depth int) {
	for _ in 0 .. depth {
		sb.write_string('  ')
	}
}

fn write_json_string(mut sb strings.Builder, s string) {
	sb.write_u8(`"`)
	for ch in s {
		match ch {
			`"` {
				sb.write_string('\\"')
			}
			`\\` {
				sb.write_string('\\\\')
			}
			`\n` {
				sb.write_string('\\n')
			}
			`\r` {
				sb.write_string('\\r')
			}
			`\t` {
				sb.write_string('\\t')
			}
			8 {
				sb.write_string('\\b')
			}
			12 {
				sb.write_string('\\f')
			}
			else {
				if ch < 0x20 {
					hex := '0123456789abcdef'
					sb.write_string('\\u00')
					sb.write_u8(hex[ch >> 4])
					sb.write_u8(hex[ch & 0x0f])
				} else {
					sb.write_u8(ch)
				}
			}
		}
	}
	sb.write_u8(`"`)
}
