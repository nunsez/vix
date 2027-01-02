module assets

import os
import strconv
import time
import vix
import vix.internal.bytes as vbytes
import vix.internal.heap as vheap
import vix.url

// compress_min_size is the smallest file worth compressing. Below it the framing of a
// coding costs more than it saves, so the mount serves the file as it is.
const compress_min_size = 256

// compress_max_size is the largest file the mount compresses. Above it a request
// would read the whole file into memory and encode it on every hit, so the mount
// serves the file as it is; a directory of large assets ships pre-compressed files.
const compress_max_size = 8_388_608

// Encoder is one HTTP content coding the mount can answer with. `name` is the
// token the request asks for and the value of the `Content-Encoding` header the answer
// carries; `encode` turns the bytes of a file into the body. The mount imports no
// codec at all, so a program that compresses supplies the one it wants and is the only
// one that links it:
//
//	assets.mount(mut r, '/assets', root: 'public', encoders: [
//		assets.Encoder{'zstd', fn (b []u8) ![]u8 {
//			return zstd.compress(b)
//		}},
//		assets.Encoder{'gzip', gzip.compress},
//	])!
pub struct Encoder {
pub:
	name   string          @[required]
	encode fn ([]u8) ![]u8 @[required]
}

// Precompressed is one content coding a mount can serve from a file that already holds
// the encoded bytes. `name` is the token the request asks for and the value of the
// `Content-Encoding` header the answer carries; `suffix` is what the file next to the
// original is called, so a mount with `Precompressed{'zstd', '.zst'}` answers a request
// for `app.css` from `app.css.zst` when that file exists and the client accepts zstd.
//
// A pre-compressed file costs no CPU and keeps the body a `vix.File`, so the adapter
// still sends it with sendfile, which is why it is chosen before an `Encoder` for the
// same coding. The file is served as it is: keeping it in step with the original is the
// build's job, and a stale sidecar is served rather than regenerated.
pub struct Precompressed {
pub:
	name   string @[required]
	suffix string @[required]
}

// Variant is one pre-compressed file that holds the encoded bytes of another: the path
// to send and the coding it carries. It is the index entry `scan` builds for a sidecar.
struct Variant {
	path     string
	encoding string
}

// ScanMode decides whether a mount indexes its tree once, when the handler is
// built, or looks a file up on every request. `auto` leaves the choice to the
// entry point: `mount` indexes, because a mounted directory is normally a build
// output, while `handler` stays live, because it is also how an upload directory
// is served.
pub enum ScanMode {
	auto // the entry point decides: mount indexes, handler stays live
	on   // always build the index
	off  // always look the file up on every request
}

// StaticOpts configures a static mount. `root` is required; every other field has
// a default, and a caller names only the fields it changes.
@[params]
pub struct StaticOpts {
pub:
	// root is the directory the mount serves from. It is resolved once, when the
	// mount is built, and a root that is not an existing directory is an error.
	root string
	// index is the file served for a request that names a directory. An empty
	// value disables directory requests instead of listing them.
	index string = 'index.html'
	// max_age is the `Cache-Control: max-age` of the answer in seconds. Zero omits
	// the header, so a cache falls back to its own heuristics.
	max_age int
	// encoders are the content codings the mount can answer with, in order of preference,
	// and a request that accepts none of them gets the file as it is. The list is empty
	// by default, because compression runs per request: pre-compress large assets instead
	// of enabling it for a directory of them. A coding the request rates higher wins
	// regardless of the order, so a list is also how a mount offers zstd with a gzip
	// fallback. The mount imports no codec, so even gzip is supplied here:
	// `Encoder{'gzip', gzip.compress}`.
	encoders []Encoder
	// precompressed lists the content codings the mount looks for in a file next to the
	// original, in order of preference. A sidecar is chosen before an `Encoder` for the
	// same coding because it costs no CPU, and it is chosen for any media type: a file
	// that exists was put there on purpose, so the compressible-media-type guard that
	// protects an encoder does not apply. A `Range` request always gets the original.
	precompressed []Precompressed
	// scan builds the URL-to-file index once, when the mount is built, instead of
	// looking the file up on every request. A hit then costs one map lookup and a
	// miss costs none, with no `stat` and no `real_path`; the price is a snapshot:
	// a file added after the mount was built is not served, and a file replaced
	// on disk keeps the validators it had at startup until the process restarts.
	// `auto` resolves to `on` for `mount` and to `off` for `handler`.
	scan ScanMode = .auto
	// skip_hidden refuses every path segment that starts with a dot, so a `.env` or a
	// `.git` under the root is neither served nor indexed. It is off by default: a
	// mount is expected to serve what the tree contains, and `/.well-known/` is a
	// legitimate reason to keep a dot directory reachable.
	skip_hidden bool
}

// StaticConfig is the resolved form of StaticOpts: the absolute root, the
// normalized prefix, the separator-terminated root the containment check compares
// against, and the path index `scan` builds.
struct StaticConfig {
	root          string
	dir_prefix    string
	prefix        string
	index         string
	max_age       int
	encoders      []Encoder
	precompressed []Precompressed
	scan          bool
	skip_hidden   bool
mut:
	// paths is the index `scan` builds, filled once before the handler is returned
	// and read-only from then on.
	paths map[string]ServedFile
	// variants holds the pre-compressed sidecar of an indexed file, keyed by the same
	// URL. It stays empty for a mount without `precompressed`, so a mount that does not
	// use sidecars pays nothing for them.
	variants map[string][]Variant
}

// handler prepares the mount once — the resolved root, the index `scan` builds and
// the validated options — and returns the route handler that serves it. A request
// no file matches is answered by `fallback`, which is how a single-page application
// serves its index for every client-side route:
//
//	spa := assets.handler('', root: 'public', fallback: fn (mut c vix.Ctx) ! {
//		c.resp.set_header(.content_type, 'text/html; charset=utf-8')!
//		c.resp.text(index_html)
//	})!
//	r.get('/{*path}', spa)!
//	r.head('/{*path}', spa)!
//
// `prefix` is the URL prefix the handler answers under and is stripped before the
// lookup, so `/assets/app.css` reads `<root>/app.css`. An empty prefix serves the
// root at the application root. `scan` is `auto` by default, which means a live
// lookup here; pass `scan: .on` for a build tree that does not change.
//
// The handler answers a conditional request with a `304`, and leaves a byte range to
// the adapter: a `File` body is what the adapter ranges, so a `206` costs no read
// here and a `HEAD` costs no read at all. A multi-range or malformed `Range`
// header is ignored by the adapter, and a range request is never compressed. A
// request for a directory without a trailing slash is answered with a `301` to the
// slashed path, so a relative link inside the index resolves against the directory.
// A whole file is served as a `vix.File`, so the adapter sends it with sendfile; a
// compressed body is read into memory.
pub fn handler(prefix string, opts StaticOpts, fallback vix.Handler) !vix.Handler {
	return handler_with_scan(prefix, opts, fallback, false)
}

// handler_with_scan is handler with the `auto` scan default spelled out. `mount`
// passes `true`; a direct `handler` call stays live.
fn handler_with_scan(prefix string, opts StaticOpts, fallback vix.Handler, default_scan bool) !vix.Handler {
	cfg := static_config(prefix, opts, default_scan)!
	return fn [cfg, fallback] (mut c vix.Ctx) ! {
		if static_serve(mut c, cfg)! {
			return
		}
		fallback(mut c)!
	}
}

// mount registers `GET` and `HEAD` on `prefix/{*path}` for the files under
// `opts.root`; a request no file matches is a `404`. The router owns the matching,
// so a request outside the prefix never reaches the mount, and a `POST` to a
// mounted path is the router's `405`.
//
//	assets.mount(mut r, '/assets', root: 'static', max_age: 3600)!
//
// `scan` is `auto` by default, which means the tree is indexed once at startup;
// pass `scan: .off` for a directory that changes while the process runs.
//
// The router does not route a `HEAD` to the `GET` route of the same path, so the
// mount registers both methods.
pub fn mount(mut r vix.Router, prefix string, opts StaticOpts) ! {
	normalized := static_prefix(prefix)!
	h := handler_with_scan(normalized, opts, static_not_found, true)!
	pattern := if normalized == '' { '/{*path}' } else { '${normalized}/{*path}' }
	r.get(pattern, h)!
	r.head(pattern, h)!
}

// static_not_found is the fallback of mount: a path the mount owns but no file
// matches is a 404 of the mount, not the router's.
fn static_not_found(mut _ vix.Ctx) ! {
	return vix.fail(status: 404, code: 'not_found', message: 'not found')
}

// static_prefix validates and normalizes a mount prefix: it must start with `/`,
// and a trailing slash is stripped so `prefix/{*path}` never doubles it. An empty
// prefix is the application root.
fn static_prefix(prefix string) !string {
	if prefix == '' {
		return ''
	}
	if !prefix.starts_with('/') {
		return error('vix.plugin.assets: the static prefix "${prefix}" must start with "/"')
	}
	return prefix.trim_right('/')
}

// static_config validates the options and resolves them into the read-only
// configuration a handler captures: the absolute root, the separator-terminated
// containment prefix and, with `scan`, the URL-to-file index.
fn static_config(prefix string, opts StaticOpts, default_scan bool) !StaticConfig {
	if opts.root == '' {
		return error('vix.plugin.assets: a static root is required')
	}
	if !os.is_dir(opts.root) {
		return error('vix.plugin.assets: static root "${opts.root}" is not a directory')
	}
	root := os.real_path(opts.root)
	sep := os.path_separator
	for encoder in opts.encoders {
		if encoder.name == '' {
			return error('vix.plugin.assets: an encoder needs a name')
		}
	}
	for coding in opts.precompressed {
		if coding.name == '' {
			return error('vix.plugin.assets: a pre-compressed coding needs a name')
		}
		if coding.suffix.len < 2 || !coding.suffix.starts_with('.') {
			return error('vix.plugin.assets: the suffix "${coding.suffix}" must start with "." and name an extension')
		}
		if coding.suffix.contains('/') || coding.suffix.contains('\\')
			|| coding.suffix.contains('\x00') {
			return error('vix.plugin.assets: the suffix "${coding.suffix}" must not contain a separator')
		}
	}
	scan := match opts.scan {
		.on { true }
		.off { false }
		.auto { default_scan }
	}
	mut cfg := StaticConfig{
		root:          root
		dir_prefix:    if root.ends_with(sep) { root } else { root + sep }
		prefix:        static_prefix(prefix)!
		index:         opts.index
		max_age:       opts.max_age
		encoders:      opts.encoders
		precompressed: opts.precompressed
		scan:          scan
		skip_hidden:   opts.skip_hidden
	}
	if scan {
		static_scan(mut cfg)!
	}
	return cfg
}

// FileOpts configures serve_file.
@[params]
pub struct FileOpts {
	// max_age is the `Cache-Control: max-age` of the answer in seconds. Zero omits
	// the header, so a cache falls back to its own heuristics.
	max_age int
}

// serve_file answers the request with one file the caller named, and writes the
// validators a static mount writes: `ETag`, `Last-Modified` and, for a positive
// `max_age`, `Cache-Control`, so a matching `If-None-Match` or `If-Modified-Since`
// is answered with a `304`. The path comes from the program, not from the request,
// so nothing is decoded and no root is checked; a path that is not a regular file
// is an error, which the caller renders like any other.
//
// The body is a `vix.File`, so the adapter sends it with sendfile and owns `Range`,
// `If-Range` and the `HEAD` head. Compression is not applied: a file a handler
// names is normally small, and a caller that wants a compressed body reads the file
// itself.
//
//	r.get('/favicon.ico', fn (mut c vix.Ctx) ! {
//		assets.serve_file(mut c, 'public/favicon.ico', max_age: 3600)!
//	})!
pub fn serve_file(mut c vix.Ctx, path string, opts FileOpts) ! {
	info := os.stat(path) or {
		return error('vix.plugin.assets: cannot read "${path}": ${err.msg()}')
	}
	if info.get_filetype() != .regular {
		return error('vix.plugin.assets: "${path}" is not a regular file')
	}
	etag := static_etag(info.size, info.mtime)
	c.resp.set_header(.etag, etag)!
	c.resp.set_header(.last_modified, time.unix(info.mtime).http_header_string())!
	if opts.max_age > 0 {
		c.resp.set_header(.cache_control, 'public, max-age=${opts.max_age}')!
	}
	if static_not_modified(mut c, etag, info.mtime) {
		c.resp.not_modified()
		return
	}
	c.resp.set_header(.content_type, vix.mime_for(path))!
	c.resp.file(path)
}

// static_serve answers the request from a file under the configured root and
// reports whether it did. A `false` leaves the context untouched, so the next
// handler answers the request as if the mount were not there.
fn static_serve(mut c vix.Ctx, cfg StaticConfig) !bool {
	method := c.req.method()
	if method != .get && method != .head {
		return false
	}
	mut file := ServedFile{}
	// `key` is the URL the index is keyed by, and it is empty without `scan`.
	mut key := ''
	if cfg.scan {
		// The index is the whole lookup: a path it does not hold is a miss, so the
		// request path is never decoded into a filesystem path and nothing is
		// resolved, which is what makes a miss free.
		key = url.percent_decode_path(c.req.path()) or { return false }
		file = cfg.paths[key] or { return false }
	} else {
		rel := static_relative(c.req.path(), cfg.prefix) or { return false }
		file = static_lookup(cfg, rel) or { return false }
	}
	if file.dir && !c.req.path().ends_with('/') {
		// The index of a directory must be served under a path that ends with a
		// slash, otherwise every relative link inside the page resolves one level
		// too high.
		c.resp.status(301)
		c.resp.append_header(.location, c.req.path() + '/')!
		return true
	}
	has_range := c.req.header(.range) != ''
	mut served_path := file.path
	mut encoding := ''
	if !has_range && cfg.precompressed.len > 0 {
		if variant := static_pick_variant(cfg, key, file.path, c.req.header(.accept_encoding)) {
			info := os.stat(variant.path) or { os.Stat{} }
			if info.get_filetype() == .regular {
				served_path = variant.path
				encoding = variant.encoding
			}
		}
	}
	etag := static_etag(file.size, file.mtime)
	c.resp.set_header(.etag, etag)!
	c.resp.set_header(.last_modified, time.unix(file.mtime).http_header_string())!
	if cfg.max_age > 0 {
		c.resp.set_header(.cache_control, 'public, max-age=${cfg.max_age}')!
	}
	if cfg.encoders.len > 0 || cfg.precompressed.len > 0 {
		// The answer depends on the request's encoding even when this one is not
		// compressed, so a shared cache must key on it.
		c.resp.append_header(.vary, 'Accept-Encoding')!
	}
	if static_not_modified(mut c, etag, file.mtime) {
		c.resp.not_modified()
		return true
	}
	mime := vix.mime_for(file.path)
	c.resp.set_header(.content_type, mime)!
	// A range belongs to the adapter: it owns the framing of a `File` body, answers
	// a satisfiable range with a `206` and an unsatisfiable one with a `416`, and
	// writes a `HEAD` head without reading the slice. The mount only decides that the
	// answer is the file itself, so a range request is never compressed.
	if has_range {
		c.resp.file(file.path)
		return true
	}
	// A pre-compressed file is the cheapest coded answer: the bytes are already encoded,
	// so nothing is read and nothing is deflated, and the body stays a `File`.
	if encoding != '' {
		c.resp.append_header(.content_encoding, encoding)!
		c.resp.file(served_path)
		return true
	}
	if method == .get && cfg.encoders.len > 0 && file.size >= compress_min_size
		&& file.size <= compress_max_size && static_compressible(mime) {
		if encoder := static_select_encoder(cfg.encoders, c.req.header(.accept_encoding)) {
			raw := os.read_bytes(file.path)!
			packed := encoder.encode(raw) or {
				vheap.release(raw)
				return err
			}
			vheap.release(raw)
			c.resp.append_header(.content_encoding, encoder.name)!
			c.resp.bytes(fn [packed] (mut out []u8) ! {
				out << packed
			}) or {
				vheap.release(packed)
				return err
			}
			vheap.release(packed)
			return true
		}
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
// outside the prefix is not this mount's, and neither is the bare prefix without a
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
	decoded := url.percent_decode_path(rel) or { return none }
	if !static_safe_path(decoded, cfg.skip_hidden) {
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

// static_scan builds the URL-to-file index the `scan` option serves from. It walks
// the root once and registers every regular file and every directory that has an
// index, keyed by the decoded URL path the request would carry.
//
// The containment check happens here instead of per request, and only a symlink needs
// it: `serve` resolved the root through `os.real_path`, and the walk never descends
// into a symlinked directory, so every directory on a walked path is a real one and a
// plain file's path is canonical by construction. A symlink is followed and resolved,
// and the file is left out of the index when it leads outside the root.
//
// A symlinked directory is not descended into at all: the walk cannot tell a link back
// to an ancestor from a link to a sibling, and one such link would make it run forever.
fn static_scan(mut cfg StaticConfig) ! {
	cfg.paths = map[string]ServedFile{}
	if cfg.precompressed.len > 0 {
		cfg.variants = map[string][]Variant{}
	}
	if cfg.index != '' {
		if entry := static_scan_index(cfg.root, cfg.dir_prefix, cfg.index) {
			key := cfg.prefix + '/'
			cfg.paths[key] = entry
			static_scan_variants(mut cfg, key, entry.path)
		}
	}
	static_scan_dir(mut cfg, '')!
}

// static_scan_dir registers the entries of one directory and recurses into its
// subdirectories. `rel` is the directory's URL path from the root and starts with a
// slash, or is empty for the root itself.
fn static_scan_dir(mut cfg StaticConfig, rel string) ! {
	dir := cfg.root + rel
	names := os.ls(dir) or {
		return error('vix.plugin.assets: cannot list "${dir}" while building the index: ${err.msg()}')
	}
	for name in names {
		if cfg.skip_hidden && name.starts_with('.') {
			continue
		}
		path := dir + '/' + name
		entry_rel := rel + '/' + name
		link := os.lstat(path) or { continue }
		if link.get_filetype() == .directory {
			if cfg.index == '' {
				continue
			}
			if entry := static_scan_index(path, cfg.dir_prefix, cfg.index) {
				// The slashed form serves the index; the bare form is what the request
				// for a directory without its trailing slash resolves to, so it is the
				// entry that answers with the `301`.
				slashed := cfg.prefix + entry_rel + '/'
				cfg.paths[slashed] = entry
				cfg.paths[cfg.prefix + entry_rel] = entry
				static_scan_variants(mut cfg, slashed, entry.path)
				static_scan_variants(mut cfg, cfg.prefix + entry_rel, entry.path)
			}
			static_scan_dir(mut cfg, entry_rel)!
			continue
		}
		info := os.stat(path) or { continue }
		if info.get_filetype() != .regular {
			continue
		}
		mut real := path
		if link.get_filetype() == .symbolic_link {
			real = os.real_path(path)
			if !real.starts_with(cfg.dir_prefix) {
				continue
			}
		}
		key := cfg.prefix + entry_rel
		cfg.paths[key] = ServedFile{
			path:  real
			size:  info.size
			mtime: info.mtime
		}
		static_scan_variants(mut cfg, key, real)
	}
}

// static_scan_variants records the pre-compressed files that sit next to an indexed
// file, so a request for the original is answered from the index alone.
fn static_scan_variants(mut cfg StaticConfig, key string, base string) {
	if cfg.precompressed.len == 0 {
		return
	}
	mut variants := []Variant{}
	for coding in cfg.precompressed {
		if path := static_sidecar_path(base, cfg.dir_prefix, coding.suffix) {
			variants << Variant{
				path:     path
				encoding: coding.name
			}
		}
	}
	if variants.len > 0 {
		cfg.variants[key] = variants
	}
}

// static_scan_index resolves the index file of one directory, or returns none when
// the directory has no index or the index is not a regular file under the root.
fn static_scan_index(dir string, dir_prefix string, index string) ?ServedFile {
	path := os.join_path(dir, index)
	info := os.stat(path) or { return none }
	if info.get_filetype() != .regular {
		return none
	}
	link := os.lstat(path) or { return none }
	mut real := path
	if link.get_filetype() == .symbolic_link {
		real = os.real_path(path)
		if !real.starts_with(dir_prefix) {
			return none
		}
	}
	return ServedFile{
		path:  real
		size:  info.size
		mtime: info.mtime
		dir:   true
	}
}

// static_safe_path reports whether a decoded request path may be resolved under
// the root: no segment is `..`, no segment contains a backslash (a separator on
// Windows) and there is no NUL byte. With `skip_hidden`, a segment that starts with
// a dot is refused too, which is the same rule the index build applies to a name.
// The scan runs over the path once and allocates nothing; a duplicate or `.` segment
// is left for the filesystem, which treats both as the current directory.
fn static_safe_path(decoded string, skip_hidden bool) bool {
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
		if skip_hidden && segment.starts_with('.') {
			return false
		}
		start = i + 1
	}
	return true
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

// static_pick_variant returns the pre-compressed file to answer with: the coding the
// request rates highest among those that have a file, with a tie going to the configured
// order. `key` is the index key and is empty without `scan`; `base` is the file a sidecar
// would sit next to. A coding that cannot improve on the current best is not looked for,
// so the common case — one accepted coding whose file exists — costs one `lstat`.
fn static_pick_variant(cfg StaticConfig, key string, base string, header string) ?Variant {
	mut best := Variant{}
	mut best_quality := f32(0)
	mut found := false
	for coding in cfg.precompressed {
		quality := static_quality(header, coding.name)
		if quality <= best_quality {
			continue
		}
		variant := if cfg.scan {
			static_indexed_variant(cfg.variants[key], coding.name) or { continue }
		} else {
			static_scan_variant(base, cfg.dir_prefix, coding) or { continue }
		}
		best = variant
		best_quality = quality
		found = true
	}
	if !found {
		return none
	}
	return best
}

// static_indexed_variant finds one coding among the sidecars the index recorded.
fn static_indexed_variant(variants []Variant, encoding string) ?Variant {
	for variant in variants {
		if variant.encoding == encoding {
			return variant
		}
	}
	return none
}

// static_scan_variant is one indexed sidecar, named after the coding it carries.
fn static_scan_variant(base string, dir_prefix string, coding Precompressed) ?Variant {
	path := static_sidecar_path(base, dir_prefix, coding.suffix) or { return none }
	return Variant{
		path:     path
		encoding: coding.name
	}
}

// static_sidecar_path resolves the pre-compressed file that holds the encoded bytes of
// `base`, or returns none when there is no such file. `lstat` decides, so a plain file
// costs one call, and a symlink is followed only to check that it stays under the root:
// a sidecar is a file the operator made, but it is still a file the root must contain.
fn static_sidecar_path(base string, dir_prefix string, suffix string) ?string {
	path := base + suffix
	link := os.lstat(path) or { return none }
	if link.get_filetype() == .symbolic_link {
		info := os.stat(path) or { return none }
		if info.get_filetype() != .regular {
			return none
		}
		if !os.real_path(path).starts_with(dir_prefix) {
			return none
		}
		return path
	}
	if link.get_filetype() != .regular {
		return none
	}
	return path
}

// static_select_encoder picks the coding to answer with: the one the request rates
// highest, and the first in the configured order when two rate the same. The order is
// the mount's preference, so a client that names several codings without a quality
// gets the one the caller put first, and a client that accepts none of them gets none.
fn static_select_encoder(encoders []Encoder, header string) ?Encoder {
	mut best := -1
	mut best_quality := f32(0)
	for i, encoder in encoders {
		quality := static_quality(header, encoder.name)
		if quality > best_quality {
			best = i
			best_quality = quality
		}
	}
	if best < 0 {
		return none
	}
	return encoders[best]
}

// static_quality returns the quality the request gives one content coding, or zero when
// it does not ask for it. An explicit entry wins over `*`, and a quality of zero refuses
// the coding, which is how a client says "anything but this".
//
// The header is scanned in place: an entry, its token and its parameters are byte ranges,
// and `q` is parsed from a view of the range, so a coded request allocates nothing before
// it knows which coding to answer with (E149).
@[direct_array_access]
fn static_quality(header string, name string) f32 {
	mut explicit := f32(-1)
	mut star := f32(-1)
	mut pos := 0
	for pos < header.len {
		start := pos
		for pos < header.len && header[pos] != `,` {
			pos++
		}
		entry_start, entry_end := accept_trim(header, start, pos)
		pos++ // the comma, or one past the end
		if entry_start >= entry_end {
			continue
		}
		// The token ends at the first parameter; the parameters carry the quality.
		mut token_end := entry_start
		for token_end < entry_end && header[token_end] != `;` {
			token_end++
		}
		token_start, token_stop := accept_trim(header, entry_start, token_end)
		// The quality is parsed only for an entry that can win, so a header full of codings
		// this mount does not serve costs no number parsing.
		if accept_token_is(header, token_start, token_stop, name)
			|| (name == 'gzip' && accept_token_is(header, token_start, token_stop, 'x-gzip')) {
			explicit = encoding_quality(header, entry_start, entry_end)
		} else if token_stop - token_start == 1 && header[token_start] == `*` {
			star = encoding_quality(header, entry_start, entry_end)
		}
	}
	if explicit >= 0 {
		return explicit
	}
	if star >= 0 {
		return star
	}
	return 0
}

// encoding_quality returns the `q` parameter of the `Accept-Encoding` entry that spans
// `start..end`, or 1 when the entry has none. A malformed value counts as 1: a client that
// wrote something unparsable still asked for the encoding.
@[direct_array_access]
fn encoding_quality(header string, start int, end int) f32 {
	mut pos := start
	for pos < end {
		param_start := pos
		for pos < end && header[pos] != `;` {
			pos++
		}
		param_end := pos
		pos++ // the semicolon, or one past the end
		p_start, p_end := accept_trim(header, param_start, param_end)
		if p_end - p_start >= 1 && (header[p_start] == `q` || header[p_start] == `Q`) {
			mut j := p_start + 1
			for j < p_end && (header[j] == ` ` || header[j] == `\t`) {
				j++
			}
			if j < p_end && header[j] == `=` {
				j++
				for j < p_end && (header[j] == ` ` || header[j] == `\t`) {
					j++
				}
				return f32(strconv.atof64(header.substr_unsafe(j, p_end)) or { 1.0 })
			}
		}
	}
	return 1
}

// accept_trim narrows a byte range to what `trim_space` would strip, so the in-place scan
// reads the entries the split form did.
@[direct_array_access]
fn accept_trim(s string, start int, end int) (int, int) {
	mut first := start
	mut last := end
	for first < last && vbytes.is_trim_space(s[first]) {
		first++
	}
	for last > first && vbytes.is_trim_space(s[last - 1]) {
		last--
	}
	return first, last
}

// accept_token_is compares a token to a coding name without allocating a lowercased copy:
// an exact byte match is the common case, and only a mismatch folds ASCII case.
@[direct_array_access]
fn accept_token_is(s string, start int, end int, name string) bool {
	if end - start != name.len {
		return false
	}
	for i in 0 .. name.len {
		a := s[start + i]
		b := name[i]
		if a != b && vbytes.lower(a) != vbytes.lower(b) {
			return false
		}
	}
	return true
}

// static_compressible reports whether a media type is worth compressing. A media
// type that is already compressed (an image, an archive, a font) is skipped.
fn static_compressible(mime string) bool {
	return mime.starts_with('text/') || mime.starts_with('application/json')
		|| mime.starts_with('application/xml') || mime.starts_with('application/javascript')
		|| mime.starts_with('application/wasm') || mime.starts_with('image/svg')
}
