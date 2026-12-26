module viper

import vix
import vix.adapter.kit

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
