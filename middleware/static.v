module middleware

import compress.gzip
import os
import strconv
import time
import vix

// gzip_min_size is the smallest file worth compressing. Below it the gzip header
// and the deflate framing make the body larger than the file, so the plug serves
// the file as it is.
const gzip_min_size = 256

// gzip_max_size is the largest file the plug compresses. Above it a request would
// read the whole file into memory and deflate it on every hit, so the plug serves
// the file as it is; a directory of large assets ships pre-compressed files.
const gzip_max_size = 8_388_608

// StaticOpts configures the static-file plug. `root` is required; every other
// field has a default, and a caller names only the fields it changes.
@[params]
pub struct StaticOpts {
pub:
	// root is the directory the plug serves from. It is resolved once, when the
	// plug is built, and a root that is not an existing directory is an error.
	root string
	// prefix is the URL prefix the plug answers under, such as `/assets`. It is
	// stripped from the request path before the file is looked up, so a request
	// for `/assets/app.css` reads `<root>/app.css`. An empty prefix serves the
	// root at the application root.
	prefix string
	// index is the file served for a request that names a directory. An empty
	// value disables directory requests instead of listing them.
	index string = 'index.html'
	// max_age is the `Cache-Control: max-age` of the answer in seconds. Zero omits
	// the header, so a cache falls back to its own heuristics.
	max_age int
	// gzip compresses a compressible file when the request accepts `gzip`. It is
	// opt-in because compression runs per request: pre-compress large assets
	// instead of enabling it for a directory of them.
	gzip bool
}

// StaticConfig is the resolved form of StaticOpts: the absolute root, the
// normalized prefix and the separator-terminated root the containment check
// compares against.
struct StaticConfig {
	root       string
	dir_prefix string
	prefix     string
	index      string
	max_age    int
	gzip       bool
}

// serve_static returns a plug that answers a `GET` or `HEAD` request with a file
// under `opts.root`. It serves a file only: a path that resolves outside the
// root, a missing file, a directory without an `index` and a request for any
// other method fall through to the next handler, so the plug never hides a route
// behind a 404 of its own.
//
// The plug answers a conditional request with a `304`, and leaves a byte range to
// the adapter: a `File` body is what the adapter ranges, so a `206` costs no read
// here and a `HEAD` costs no read at all. A multi-range or malformed `Range`
// header is ignored by the adapter, and a range request is never compressed. A
// request for a directory without a trailing slash is answered with a `301` to the
// slashed path, so a relative link inside the index resolves against the directory.
// A whole file is served as a `vix.File`, so the adapter sends it with sendfile; a
// compressed body is read into memory.
//
// A plug runs only for a matched route, so a static mount needs a catch-all route
// behind it, registered for both methods the plug answers — the router does not
// route a `HEAD` to the `GET` route of the same path:
//
//	r.use(middleware.serve_static(root: 'public')!)
//	r.get('/{*path}', not_found)!
//	r.head('/{*path}', not_found)!
pub fn serve_static(opts StaticOpts) !vix.Plug {
	if opts.root == '' {
		return error('vix.middleware: a static root is required')
	}
	if !os.is_dir(opts.root) {
		return error('vix.middleware: static root "${opts.root}" is not a directory')
	}
	root := os.real_path(opts.root)
	mut prefix := opts.prefix
	if prefix != '' {
		if !prefix.starts_with('/') {
			return error('vix.middleware: the static prefix "${prefix}" must start with "/"')
		}
		prefix = prefix.trim_right('/')
	}
	sep := os.path_separator
	cfg := StaticConfig{
		root:       root
		dir_prefix: if root.ends_with(sep) { root } else { root + sep }
		prefix:     prefix
		index:      opts.index
		max_age:    opts.max_age
		gzip:       opts.gzip
	}
	return fn [cfg] (next vix.Handler) vix.Handler {
		return fn [cfg, next] (mut c vix.Ctx) ! {
			if static_serve(mut c, cfg)! {
				return
			}
			next(mut c)!
		}
	}
}

// static_serve answers the request from a file under the configured root and
// reports whether it did. A `false` leaves the context untouched, so the next
// handler answers the request as if the plug were not there.
fn static_serve(mut c vix.Ctx, cfg StaticConfig) !bool {
	method := c.req.method()
	if method != .get && method != .head {
		return false
	}
	rel := static_relative(c.req.path(), cfg.prefix) or { return false }
	file := static_lookup(cfg, rel) or { return false }
	if file.dir && !c.req.path().ends_with('/') {
		// The index of a directory must be served under a path that ends with a
		// slash, otherwise every relative link inside the page resolves one level
		// too high.
		c.resp.status(301)
		c.resp.append_header(.location, c.req.path() + '/')!
		return true
	}
	etag := static_etag(file.size, file.mtime)
	c.resp.set_header(.etag, etag)!
	c.resp.set_header(.last_modified, time.unix(file.mtime).http_header_string())!
	if cfg.max_age > 0 {
		c.resp.set_header(.cache_control, 'public, max-age=${cfg.max_age}')!
	}
	if cfg.gzip {
		// The answer depends on the request's encoding even when this one is not
		// compressed, so a shared cache must key on it.
		c.resp.append_header(.vary, 'Accept-Encoding')!
	}
	if static_not_modified(mut c, etag, file.mtime) {
		c.resp.status(304)
		c.resp.body = vix.Text{}
		c.resp.content_type = ''
		return true
	}
	mime := static_mime(file.path)
	c.resp.set_header(.content_type, mime)!
	// A range belongs to the adapter: it owns the framing of a `File` body, answers
	// a satisfiable range with a `206` and an unsatisfiable one with a `416`, and
	// writes a `HEAD` head without reading the slice. The plug only decides that the
	// answer is the file itself, so a range request is never compressed.
	if c.req.header(.range) != '' {
		c.resp.file(file.path)
		return true
	}
	if cfg.gzip && file.size >= gzip_min_size && file.size <= gzip_max_size
		&& static_compressible(mime) && static_accepts_gzip(c.req.header(.accept_encoding)) {
		packed := gzip.compress(os.read_bytes(file.path)!)!
		c.resp.append_header(.content_encoding, 'gzip')!
		c.resp.body = vix.Text{
			value: packed.bytestr()
		}
		return true
	}
	c.resp.file(file.path)
	return true
}

// ServedFile is the file a request resolved to: the real path, its size and its
// modification time, all taken from one `stat` so the headers and the body agree,
// and whether the request named a directory, which changes the path it is served
// under.
struct ServedFile {
	path  string
	size  u64
	mtime i64
	dir   bool
}

// static_relative strips the mount prefix from the raw request path. A request
// outside the prefix is not this plug's, and neither is the bare prefix without a
// trailing slash.
fn static_relative(raw string, prefix string) ?string {
	if prefix == '' {
		return raw
	}
	if raw.len <= prefix.len || !raw.starts_with(prefix) || raw[prefix.len] != `/` {
		return none
	}
	return raw[prefix.len..]
}

// static_lookup resolves a request path to a file under the root. Every segment
// is percent-decoded and checked, the real path is resolved through the
// filesystem, and the result must stay under the root: a decoded `..`, a
// backslash (a separator on Windows) and a symlink that leaves the root are all
// refused. A path that does not name a regular file is refused too.
fn static_lookup(cfg StaticConfig, rel string) ?ServedFile {
	decoded := decode_path(rel) or { return none }
	if !static_safe_path(decoded) {
		return none
	}
	// `decoded` starts with `/`, so the root and the request path concatenate into
	// one allocation instead of one join per segment. A duplicate or `.` segment is
	// harmless to the filesystem, and the containment check below still applies.
	mut path := cfg.root + decoded
	mut info := os.stat(path) or { return none }
	mut is_dir := false
	if info.get_filetype() == .directory {
		if cfg.index == '' {
			return none
		}
		is_dir = true
		path = os.join_path(path, cfg.index)
		info = os.stat(path) or { return none }
	}
	if info.get_filetype() != .regular {
		return none
	}
	real := os.real_path(path)
	if !real.starts_with(cfg.dir_prefix) {
		return none
	}
	return ServedFile{
		path:  real
		size:  info.size
		mtime: info.mtime
		dir:   is_dir
	}
}

// static_safe_path reports whether a decoded request path may be resolved under
// the root: no segment is `..`, no segment contains a backslash (a separator on
// Windows) and there is no NUL byte. The scan runs over the path once and allocates
// nothing; a duplicate or `.` segment is left for the filesystem, which treats both
// as the current directory.
fn static_safe_path(decoded string) bool {
	if decoded.contains('\x00') {
		return false
	}
	mut start := 0
	for i := 0; i <= decoded.len; i++ {
		if i < decoded.len && decoded[i] != `/` {
			continue
		}
		segment := decoded[start..i]
		if segment == '..' || segment.contains('\\') {
			return false
		}
		start = i + 1
	}
	return true
}

// decode_path percent-decodes a URL path. A `+` stays a `+`, because it means a
// space only in a query. A malformed escape is an error rather than a literal
// `%`: the result names a file, and guessing what the client meant is how a
// traversal guard gets bypassed.
fn decode_path(raw string) ?string {
	if !raw.contains('%') {
		return raw
	}
	mut out := []u8{cap: raw.len}
	mut i := 0
	for i < raw.len {
		b := raw[i]
		if b != `%` {
			out << b
			i++
			continue
		}
		if i + 2 >= raw.len {
			return none
		}
		high := hex_digit(raw[i + 1]) or { return none }
		low := hex_digit(raw[i + 2]) or { return none }
		out << u8(high << 4 | low)
		i += 3
	}
	return out.bytestr()
}

// hex_digit returns the value of one hexadecimal digit.
fn hex_digit(c u8) ?u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { none }
	}
}

// static_etag builds the entity tag of a file from its size and modification
// time. It is weak, because the two numbers identify a version of the file for
// caching, not a byte-for-byte hash of the body.
fn static_etag(size u64, mtime i64) string {
	return 'W/"${size}-${mtime}"'
}

// static_not_modified answers whether the request's validators match the file.
// `If-None-Match` takes precedence: when it is present, `If-Modified-Since` is
// ignored, which is what RFC 9110 requires and what keeps a stale date from
// overriding a tag a cache already holds.
fn static_not_modified(mut c vix.Ctx, etag string, mtime i64) bool {
	tags := c.req.header(.if_none_match)
	if tags != '' {
		return etag_matches(tags, etag)
	}
	since := c.req.header(.if_modified_since)
	if since != '' {
		stamp := time.parse_http_header_string(since) or { return false }
		return mtime <= stamp.unix()
	}
	return false
}

// etag_matches compares a comma-separated `If-None-Match` value with a tag using
// the weak comparison RFC 9110 defines: the `W/` prefix is ignored on both sides,
// and `*` matches any existing representation.
fn etag_matches(header string, etag string) bool {
	want := strip_weak(etag)
	for part in header.split(',') {
		got := part.trim_space()
		if got == '*' {
			return true
		}
		if strip_weak(got) == want {
			return true
		}
	}
	return false
}

// strip_weak drops the `W/` prefix of a weak entity tag.
fn strip_weak(tag string) string {
	if tag.starts_with('W/') {
		return tag[2..]
	}
	return tag
}

// static_accepts_gzip reports whether an `Accept-Encoding` header asks for gzip.
// An explicit `gzip` entry wins over `*`, and a quality of zero refuses it.
fn static_accepts_gzip(header string) bool {
	mut explicit := f32(-1)
	mut star := f32(-1)
	for part in header.split(',') {
		entry := part.trim_space()
		if entry == '' {
			continue
		}
		name := entry.all_before(';').trim_space().to_lower()
		quality := encoding_quality(entry)
		match name {
			'gzip', 'x-gzip' { explicit = quality }
			'*' { star = quality }
			else {}
		}
	}
	if explicit >= 0 {
		return explicit > 0
	}
	if star >= 0 {
		return star > 0
	}
	return false
}

// encoding_quality returns the `q` parameter of one `Accept-Encoding` entry, or 1
// when the entry has none. A malformed value counts as 1: a client that wrote
// something unparsable still asked for the encoding.
fn encoding_quality(entry string) f32 {
	for param in entry.split(';') {
		p := param.trim_space()
		if !p.starts_with('q=') {
			continue
		}
		return f32(strconv.atof64(p[2..]) or { 1.0 })
	}
	return 1
}

// static_compressible reports whether a media type is worth compressing. A media
// type that is already compressed (an image, an archive, a font) is skipped.
fn static_compressible(mime string) bool {
	return mime.starts_with('text/') || mime.starts_with('application/json')
		|| mime.starts_with('application/xml') || mime.starts_with('application/javascript')
		|| mime.starts_with('application/wasm') || mime.starts_with('image/svg')
}

// static_mime guesses the media type of a file from its extension. An unknown
// extension is `application/octet-stream`, which every client accepts as opaque
// bytes. The adapter keeps its own table for a `File` body a handler builds; this
// one exists because the plug also decides compression, which the adapter does
// not know about.
fn static_mime(path string) string {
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
