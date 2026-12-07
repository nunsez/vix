module vix

// err_prefix starts every message vix produces, errors and panics alike, so the
// library name is written once.
const err_prefix = 'vix: '

// vix_error builds a library error: a plain `error` carrying the module prefix.
// It is for programming and configuration mistakes, not for a failure a handler
// renders; those use HttpError.
fn vix_error(msg string) IError {
	return error(err_prefix + msg)
}
