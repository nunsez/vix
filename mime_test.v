module vix

// MimeCase is one row of the extension table: a path and the media type it must
// resolve to.
struct MimeCase {
	input    string
	expected string
}

fn test_mime_for_covers_the_table_and_the_non_extensions() {
	cases := [
		MimeCase{'a.html', 'text/html; charset=utf-8'},
		MimeCase{'a.htm', 'text/html; charset=utf-8'},
		MimeCase{'dir.d/a.css', 'text/css; charset=utf-8'},
		MimeCase{'a.mjs', 'text/javascript; charset=utf-8'},
		MimeCase{'a.json', 'application/json; charset=utf-8'},
		MimeCase{'a.md', 'text/plain; charset=utf-8'},
		MimeCase{'a.csv', 'text/csv; charset=utf-8'},
		MimeCase{'a.xml', 'application/xml; charset=utf-8'},
		MimeCase{'a.svg', 'image/svg+xml'},
		MimeCase{'A.PNG', 'image/png'},
		MimeCase{'a.jpeg', 'image/jpeg'},
		MimeCase{'a.gif', 'image/gif'},
		MimeCase{'a.webp', 'image/webp'},
		MimeCase{'a.avif', 'image/avif'},
		MimeCase{'a.ico', 'image/x-icon'},
		MimeCase{'a.pdf', 'application/pdf'},
		MimeCase{'a.wasm', 'application/wasm'},
		MimeCase{'a.woff', 'font/woff'},
		MimeCase{'a.woff2', 'font/woff2'},
		MimeCase{'a.mp3', 'audio/mpeg'},
		MimeCase{'a.mp4', 'video/mp4'},
		MimeCase{'a.webm', 'video/webm'},
		MimeCase{'a.zip', 'application/zip'},
		MimeCase{'a.tar.gz', 'application/gzip'},
		MimeCase{'/srv/.env', 'application/octet-stream'},
		MimeCase{'/srv/noext', 'application/octet-stream'},
		MimeCase{'/srv/dir.d/file', 'application/octet-stream'},
		MimeCase{'/srv/trailing.', 'application/octet-stream'},
	]
	for c in cases {
		got := mime_for(c.input)
		assert got == c.expected, '${c.input}: expected "${c.expected}", got "${got}"'
	}
}

fn test_extension_of_is_lowercase_and_never_a_directory_dot() {
	assert extension_of('/a/b.txt') == 'txt'
	assert extension_of('/a/b.TXT') == 'txt', 'a served file must not depend on the case'
	assert extension_of('/a.tar.gz') == 'gz'
	assert extension_of('/dir.d/file') == '', 'a dot in a directory is not an extension'
	assert extension_of('/.env') == '', 'a leading dot is not an extension'
	assert extension_of('/a.') == '', 'a trailing dot is not an extension'
	assert extension_of('noext') == ''
	assert extension_of('') == ''
}
