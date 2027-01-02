module addr

import strconv

// split_listen_addr splits a listen address into a host and a port. An empty host
// is the wildcard bind, `[::1]:8080` is an IPv6 literal, and a port that does not
// parse or is out of range is an error.
pub fn split_listen_addr(addr string) !(string, int) {
	mut host := ''
	mut port_text := ''
	if addr.starts_with('[') {
		end := addr.index(']') or { return error('cannot parse listen address "${addr}"') }
		host = addr[1..end]
		rest := addr[end + 1..]
		if !rest.starts_with(':') {
			return error('cannot parse listen address "${addr}"')
		}
		port_text = rest[1..]
	} else {
		at := addr.last_index(':') or { return error('cannot parse listen address "${addr}"') }
		host = addr[..at]
		port_text = addr[at + 1..]
	}
	port := strconv.parse_int(port_text, 10, 32) or {
		return error('cannot parse the port of "${addr}"')
	}
	if port <= 0 || port > 65535 {
		return error('the port of "${addr}" is out of range')
	}
	return host, port
}

// bare_peer_host strips the port, IPv6 brackets and link-local zone from a peer
// address rendered by `net`, returning a bare IP literal.
pub fn bare_peer_host(rendered string) string {
	if rendered.starts_with('[') {
		end := rendered.index_u8(`]`)
		if end < 0 {
			return ''
		}
		bracketed := rendered[1..end]
		zone := bracketed.index_u8(`%`)
		return if zone > 0 { bracketed[..zone] } else { bracketed }
	}
	colon := rendered.last_index_u8(`:`)
	if colon < 0 {
		return ''
	}
	return rendered[..colon]
}
