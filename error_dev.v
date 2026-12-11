module vix

import encoding.html
import strings

// max_suggestions is how many near patterns a dev 404 page lists: three is enough
// to recognise the route that was meant and short enough to read.
const max_suggestions = 3

// max_suggestion_distance is the edit distance at which a pattern is suggested.
// Two is a typo or a transposition in one segment; three starts matching paths
// that have nothing to do with the request.
const max_suggestion_distance = 2

// request_id_header is the response header a dev page reads the request id from. It
// is the name `vix.middleware.request_id` writes by default; a middleware
// configured with another name is not found here, and the page shows no id.
const request_id_header = 'X-Request-Id'

// DevRequest is the request identity a dev error page shows: what was asked
// (`method`, `target`), what matched (`route`), the id the logs carry and the route
// table a 404 is matched against. The zero value is what a render outside a request
// has, and the page omits every row it cannot fill.
struct DevRequest {
	method     string
	target     string
	path       string
	route      string
	request_id string
	routes     []RouteInfo
}

// dev_request collects the page facts. Outside dev it returns the zero value
// without reading the request or the route table, so a production error path pays
// one comparison.
fn dev_request(mut c Ctx, env Env) DevRequest {
	if env != .dev {
		return DevRequest{}
	}
	mut routes := []RouteInfo{}
	if !isnil(c.req.app_ptr) {
		routes = c.req.app_ptr.route_table()
	}
	return DevRequest{
		method:     c.req.method().str()
		target:     c.req.target()
		path:       c.req.path()
		route:      c.req.route()
		request_id: c.resp.header_custom(request_id_header)
		routes:     routes
	}
}

// render_dev_html writes the dev error page: the status and the code, the message,
// the request identity and, for a 404, the registered patterns the request was
// closest to. Every value is escaped, because a path, a query and a message all
// come from outside. There is no stack trace to show: `recover()` returns the
// message only and the frames are unwound before the framework sees the panic, so a
// 5xx page says that instead of pretending.
fn render_dev_html(e HttpError, message string, req DevRequest) Reply {
	code := html.escape(e.code)
	mut sb := strings.new_builder(768)
	sb.write_string('<!doctype html>\n<html><head><meta charset="utf-8"><title>')
	sb.write_decimal(e.status)
	sb.write_string2(' ', code)
	sb.write_string('</title></head><body><h1>')
	sb.write_decimal(e.status)
	sb.write_string2(' ', code)
	sb.write_string('</h1>')
	if message != '' {
		sb.write_string2('<p>', html.escape(message))
		sb.write_string('</p>')
	}
	write_dev_facts(mut sb, req)
	if e.status == 404 {
		write_dev_suggestions(mut sb, req)
	}
	if e.status >= 500 {
		sb.write_string("<p>No stack trace: V's recover() returns the message only, and the ")
		sb.write_string('frames are unwound before the framework sees the panic. The log line ')
		sb.write_string('names the method and the route pattern.</p>')
	}
	sb.write_string('</body></html>\n')
	return Reply{
		status:       e.status
		body:         Text{
			value: sb.str()
		}
		content_type: content_type_html
	}
}

// write_dev_facts appends the request identity as a definition list, skipping a row
// whose value is empty.
fn write_dev_facts(mut sb strings.Builder, req DevRequest) {
	rows := [
		['Method', req.method]!,
		['Target', req.target]!,
		['Route', req.route]!,
		['Request id', req.request_id]!,
	]
	mut opened := false
	for row in rows {
		if row[1] == '' {
			continue
		}
		if !opened {
			sb.write_string('<dl>')
			opened = true
		}
		sb.write_string2('<dt>', row[0])
		sb.write_string2('</dt><dd>', html.escape(row[1]))
		sb.write_string('</dd>')
	}
	if opened {
		sb.write_string('</dl>')
	}
}

// write_dev_suggestions appends the patterns the request was closest to, so a typo
// or a stale link names the route it meant.
fn write_dev_suggestions(mut sb strings.Builder, req DevRequest) {
	suggestions := suggest_routes(req.routes, req.path)
	if suggestions.len == 0 {
		return
	}
	sb.write_string('<h2>Did you mean</h2><ul>')
	for r in suggestions {
		sb.write_string2('<li><code>', html.escape(r.str()))
		sb.write_string('</code></li>')
	}
	sb.write_string('</ul>')
}

// suggest_routes returns up to `max_suggestions` registered patterns within
// `max_suggestion_distance` edits of `path`, closest first. The distance is compared
// segment by segment against the pattern's shape, so a placeholder costs nothing: a
// concrete value in the request cannot spend the budget that a typo in the static
// part needs.
fn suggest_routes(routes []RouteInfo, path string) []RouteInfo {
	if path == '' || routes.len == 0 {
		return []
	}
	mut found := []RouteSuggestion{cap: routes.len}
	for r in routes {
		distance := route_distance(route_shape(r.path), path, max_suggestion_distance)
		if distance > max_suggestion_distance {
			continue
		}
		found << RouteSuggestion{
			info:     r
			distance: distance
		}
	}
	found.sort(a.distance < b.distance)
	mut out := []RouteInfo{cap: max_suggestions}
	for s in found {
		if out.len == max_suggestions {
			break
		}
		out << s.info
	}
	return out
}

// RouteSuggestion is one candidate a 404 page may list: the row and how far its
// shape is from the request path.
struct RouteSuggestion {
	info     RouteInfo
	distance int
}

// route_distance compares a pattern shape with a concrete path segment by segment: a
// segment that is a placeholder costs nothing, every other segment costs its edit
// distance, and a segment count mismatch is already too far. It returns `limit + 1`
// once the sum passes `limit`.
fn route_distance(shape string, path string, limit int) int {
	pattern_segments := shape.split('/')
	path_segments := path.split('/')
	if pattern_segments.len != path_segments.len {
		return limit + 1
	}
	mut total := 0
	for i in 0 .. pattern_segments.len {
		if pattern_segments[i] == '*' {
			continue
		}
		budget := limit - total
		distance := edit_distance(pattern_segments[i], path_segments[i], budget)
		if distance > budget {
			return limit + 1
		}
		total += distance
	}
	return total
}

// route_shape replaces every `{...}` placeholder with `*`, so a pattern and a
// concrete path can be compared segment by segment.
fn route_shape(path string) string {
	if path.len == 0 || !path.contains('{') {
		return path
	}
	mut out := strings.new_builder(path.len)
	mut i := 0
	for i < path.len {
		if path[i] != `{` {
			out.write_u8(path[i])
			i++
			continue
		}
		for i < path.len && path[i] != `}` {
			i++
		}
		i++
		out.write_u8(`*`)
	}
	return out.str()
}

// edit_distance returns the Levenshtein distance between `a` and `b`, or
// `limit + 1` as soon as the distance is known to exceed `limit`. The bound is what
// keeps a route table scan on an error path cheap: a length difference alone
// rejects most rows, and a row that runs past the limit stops at that row.
fn edit_distance(a string, b string, limit int) int {
	if a == b {
		return 0
	}
	diff := if a.len > b.len { a.len - b.len } else { b.len - a.len }
	if diff > limit {
		return limit + 1
	}
	// Two rows of one buffer, selected by the parity of the index: no second array
	// to allocate and no swap of slice headers per row.
	width := b.len + 1
	mut rows := []int{len: 2 * width}
	for j := 0; j <= b.len; j++ {
		rows[j] = j
	}
	for i := 1; i <= a.len; i++ {
		cur := (i & 1) * width
		prev := ((i - 1) & 1) * width
		rows[cur] = i
		mut best := i
		for j := 1; j <= b.len; j++ {
			cost := if a[i - 1] == b[j - 1] { 0 } else { 1 }
			mut value := rows[cur + j - 1] + 1
			if rows[prev + j] + 1 < value {
				value = rows[prev + j] + 1
			}
			if rows[prev + j - 1] + cost < value {
				value = rows[prev + j - 1] + cost
			}
			rows[cur + j] = value
			if value < best {
				best = value
			}
		}
		if best > limit {
			return limit + 1
		}
	}
	return rows[(a.len & 1) * width + b.len]
}
