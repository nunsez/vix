module viper

import net
import vix
import vix.adapter.kit
import vix.internal.addr as vaddr

// ConnState is the request a connection fills. It lives on the heap because the
// context keeps a pointer to it for the duration of the handler call.
struct ConnState {
mut:
	raw vix.RawRequest
}

// write_error appends the answer a refused request gets: the status and message
// of `err` and a close, because the framing of the connection is no longer known.
// It appends rather than clears so an answer already queued on a pipelined
// connection is not lost when the next request is refused.
fn write_error(mut out []u8, err vix.HttpError, date string) {
	kit.write_head(mut out, kit.Head{
		status: err.status
		date:   date
		length: i64(err.message.len)
		close:  true
	})
	out << err.message.bytes()
}

// peer_addr returns the address the connection was accepted from, as a bare IP
// literal: the core compares it against `Options.trusted_proxy`. It runs once per
// connection, so `Request.client_ip` costs no syscall per request.
//
// `net` renders the address with its port, so the port is cut off here and not in
// the core, which never imports `net`. The zone of a link-local address goes with
// it: a proxy is named by a routable address.
fn peer_addr(conn &net.TcpConn) string {
	addr := conn.peer_addr() or { return '' }
	return vaddr.bare_peer_host(addr.str())
}
