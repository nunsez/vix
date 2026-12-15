module vix

struct EscapeCase {
	input    string
	expected string
}

const escape_cases = [
	EscapeCase{'', ''},
	EscapeCase{'plain text', 'plain text'},
	EscapeCase{'&<>', '&amp;&lt;&gt;'},
	EscapeCase{'"quoted"', '&#34;quoted&#34;'},
	EscapeCase{"it's", 'it&#39;s'},
	EscapeCase{'<script>alert("x")</script>', '&lt;script&gt;alert(&#34;x&#34;)&lt;/script&gt;'},
	EscapeCase{'café & tea', 'café &amp; tea'},
]

@[assert_continues]
fn test_html_escape_escapes_the_five_characters() {
	for c in escape_cases {
		got := html_escape(c.input)
		assert got == c.expected, '${c.input}: expected "${c.expected}", got "${got}"'
	}
}

fn test_html_escape_keeps_other_bytes() {
	input := 'nul\x00 tab\t newline\n em-dash —'
	assert html_escape(input) == input
}
