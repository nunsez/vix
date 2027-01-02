module http2

// H2Error is an HTTP/2 protocol error: the wire error code, the stream it
// belongs to (0 for a connection error) and a human message.
pub struct H2Error implements IError {
pub:
	code      u32
	stream_id u32
	message   string
}

// msg returns the human message; it is the IError method.
pub fn (e H2Error) msg() string {
	return e.message
}

// code returns the HTTP/2 error code as the IError integer.
pub fn (e H2Error) code() int {
	return int(e.code)
}

// h2_error builds a protocol error carrying a wire error code.
pub fn h2_error(code u32, stream_id u32, message string) IError {
	return H2Error{
		code:      code
		stream_id: stream_id
		message:   message
	}
}
