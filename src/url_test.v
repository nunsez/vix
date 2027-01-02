module vix

import vix.url

// The root name is the one a handler calls, so the guard is tested through it and not only
// through `url.local_path`, which it re-exports.

fn test_safe_return_to_keeps_a_local_path() ! {
	for raw in ['/', '/dashboard', '/users?page=2', '/#top', '/a b', '/../x'] {
		assert safe_return_to(raw)? == raw, 'refused "${raw}"'
	}
}

fn test_safe_return_to_refuses_a_non_local_value() {
	for raw in ['', 'dashboard', '//evil.com', '///evil.com', '/\\evil.com', 'https://evil.com',
		'javascript:alert(1)', '?page=2', '/a\tb', '/a\r\nX-Injected: 1', '/a\x00b'] {
		assert safe_return_to(raw) == none, 'accepted "${raw}"'
	}
}

fn test_safe_return_to_agrees_with_the_url_guard() ! {
	for raw in ['/', '/dashboard', '//evil.com', '/\\evil.com', 'https://evil.com', '', '/a\x7fb'] {
		got := safe_return_to(raw) or { '<refused>' }
		want := url.local_path(raw) or { '<refused>' }
		assert got == want, 'the re-export disagreed on "${raw}"'
	}
}
