module fast

// mime_for guesses the media type of a file from its extension. The table belongs
// to the adapter because a `File` body names only a path: the static middleware
// keeps its own table, because it also decides compression and caching, which the
// adapter knows nothing about. An unknown extension is `application/octet-stream`,
// which every client accepts as opaque bytes.
fn mime_for(path string) string {
	return match extension_of(path) {
		'html', 'htm' { 'text/html; charset=utf-8' }
		'css' { 'text/css; charset=utf-8' }
		'js', 'mjs' { 'text/javascript; charset=utf-8' }
		'json' { 'application/json; charset=utf-8' }
		'txt', 'md' { 'text/plain; charset=utf-8' }
		'csv' { 'text/csv; charset=utf-8' }
		'xml' { 'application/xml; charset=utf-8' }
		'svg' { 'image/svg+xml' }
		'png' { 'image/png' }
		'jpg', 'jpeg' { 'image/jpeg' }
		'gif' { 'image/gif' }
		'webp' { 'image/webp' }
		'avif' { 'image/avif' }
		'ico' { 'image/x-icon' }
		'pdf' { 'application/pdf' }
		'wasm' { 'application/wasm' }
		'woff' { 'font/woff' }
		'woff2' { 'font/woff2' }
		'mp3' { 'audio/mpeg' }
		'mp4' { 'video/mp4' }
		'webm' { 'video/webm' }
		'zip' { 'application/zip' }
		'gz' { 'application/gzip' }
		else { 'application/octet-stream' }
	}
}

// extension_of returns the lowercase extension of a path without its dot, or `''`
// when the path has none. A dot in a directory name is not an extension, and a
// name that starts with a dot (`.env`) has no extension either.
fn extension_of(path string) string {
	slash := path.last_index('/') or { -1 }
	dot := path.last_index('.') or { return '' }
	if dot <= slash + 1 || dot == path.len - 1 {
		return ''
	}
	return path[dot + 1..].to_lower()
}
