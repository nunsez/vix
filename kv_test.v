module vix

fn test_header_kv_size() {
	assert sizeof(HeaderKV) == 2 * sizeof(string)
}

fn test_param_kv_size() {
	assert sizeof(ParamKV) == 2 * sizeof(string)
}

fn test_state_kv_size() {
	assert sizeof(StateKV) == 2 * sizeof(string) + sizeof(voidptr)
}
