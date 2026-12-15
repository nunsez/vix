module vix

import strings

// html_escape returns `s` with the five characters that end a text node or an
// attribute replaced by HTML entities: `&`, `<`, `>`, `"` and `'`. Quotes use the
// numeric entities `&#34;` and `&#39;`, and a string with none of the five is
// returned as it is, without a copy.
pub fn html_escape(s string) string {
	mut needed := false
	for i in 0 .. s.len {
		b := s[i]
		if b == `&` || b == `<` || b == `>` || b == `"` || b == `'` {
			needed = true
			break
		}
	}
	if !needed {
		return s
	}
	mut sb := strings.new_builder(s.len + 16)
	for i in 0 .. s.len {
		b := s[i]
		match b {
			`&` { sb.write_string('&amp;') }
			`<` { sb.write_string('&lt;') }
			`>` { sb.write_string('&gt;') }
			`"` { sb.write_string('&#34;') }
			`'` { sb.write_string('&#39;') }
			else { sb.write_u8(b) }
		}
	}
	return sb.str()
}
