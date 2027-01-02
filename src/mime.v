module vix

// mime_for returns the media type guessed from the extension of `path`, or
// `application/octet-stream` when the extension is unknown or absent. It types a
// `File` body whose handler set no `Content-Type`: the adapter calls it for a body
// it sends, and the static middleware for the type it decides, so the table has one
// home. A `Content-Type` header set through `c.resp` always wins over the guess.
//
// The table is keyed by the lowercase extension, so a served file does not depend
// on the case of its name, and a name that has only a leading or a trailing dot has
// no extension at all.
pub fn mime_for(path string) string {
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
// when the path has none. A dot in a directory name is not an extension, and a name
// that has only a leading dot (`.env`) or only a trailing one (`a.`) has none
// either. It is not `os.file_ext`, which returns the dot and keeps the case, nor
// `path.ext`, which counts a leading dot as an extension.
fn extension_of(path string) string {
	slash := path.last_index('/') or { -1 }
	dot := path.last_index('.') or { return '' }
	if dot <= slash + 1 || dot == path.len - 1 {
		return ''
	}
	return path[dot + 1..].to_lower()
}
