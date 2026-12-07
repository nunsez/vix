module vix

fn test_ctx_size() {
	assert sizeof(Ctx) <= 256
}

fn test_raw_request_size() {
	assert sizeof(RawRequest) == 4 * sizeof([]u8)
}
