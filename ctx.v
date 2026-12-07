module vix

// RawRequest is the adapter-owned request data borrowed for one request. The
// adapter reuses it across requests, so a handler must not retain its slices.
pub struct RawRequest {
pub mut:
	method []u8
	path   []u8
	query  []u8
	body   []u8
}

// Ctx carries one request through the plug chain. It borrows the request data
// through a private pointer and copies values on access.
pub struct Ctx {
pub mut:
	params  []ParamKV
	headers []HeaderKV
	state   []StateKV
	app_raw voidptr
mut:
	raw           &RawRequest = unsafe { nil }
	cached_path   string
	cached_body   string
	path_ready    bool
	body_ready    bool
	headers_ready bool
	expired       bool
}
