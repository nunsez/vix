module socket_server

#flag -lssl -lcrypto
#include "tls_openssl.h"

import hub
import vix.internal.heap as vheap

// TlsContext is the TLS server configuration of one worker. A detached or
// hub-attached session can outlive the worker loop, so the wrapper and the SSL
// context are reference-counted.
@[heap]
struct TlsContext {
mut:
	ossl voidptr = unsafe { nil }
	refs u64
}

// TlsConn is the OpenSSL session of one connection.
@[heap]
struct TlsConn {
mut:
	config         &TlsContext = unsafe { nil }
	fd             int
	ossl           voidptr = unsafe { nil }
	handshaking    bool
	handshake_done bool
	alpn           string
	want_read      bool
	want_write     bool
	closed         bool
	wlen           int
}

fn C.vix_ossl_config_new(cert &char, key &char, alpn &char, err &int) voidptr
fn C.vix_ossl_config_free(ctx voidptr)
fn C.vix_ossl_ssl_new(ctx voidptr, fd int) voidptr
fn C.vix_ossl_ssl_free(ssl voidptr)
fn C.vix_ossl_handshake(ssl voidptr) int
fn C.vix_ossl_read(ssl voidptr, buf &u8, len u64) int
fn C.vix_ossl_write(ssl voidptr, buf &u8, len u64) int
fn C.vix_ossl_has_pending(ssl voidptr) int
fn C.vix_ossl_shutdown(ssl voidptr)
fn C.vix_ossl_alpn_selected(ssl voidptr, buf &char, cap int) int

fn new_tls_context(cert_path string, key_path string, alpn []string) !&TlsContext {
	mut err := 0
	alpn_list := if alpn.len > 0 { alpn.join('\n') } else { 'http/1.1' }
	raw := C.vix_ossl_config_new(&char(cert_path.str), &char(key_path.str), &char(alpn_list.str), &err)
	if isnil(raw) {
		return error('${err_prefix}${tls_config_error(err, cert_path, key_path)}')
	}
	return &TlsContext{
		ossl: raw
		refs: 1
	}
}

fn (mut c TlsContext) free() {
	if !isnil(c.ossl) {
		C.vix_ossl_config_free(c.ossl)
		c.ossl = unsafe { nil }
	}
}

fn new_tls_conn(config &TlsContext, fd int, read_buffer int) !&TlsConn {
	_ = read_buffer
	mut t := &TlsConn{
		config:      config
		fd:          fd
		handshaking: true
	}
	t.ossl = C.vix_ossl_ssl_new(config.ossl, fd)
	if isnil(t.ossl) {
		vheap.release_ptr(t)
		return error('${err_prefix}TLS setup failed')
	}
	config.retain()
	return t
}

fn (mut t TlsConn) after_handshake() bool {
	return true
}

fn (mut t TlsConn) readable() {
}

fn (mut t TlsConn) handshake_step() TlsHs {
	t.want_read = false
	t.want_write = false
	ret := C.vix_ossl_handshake(t.ossl)
	if ret == 0 {
		t.handshaking = false
		t.handshake_done = true
		t.alpn = t.selected_alpn()
		return .done
	}
	if ret == 1 {
		t.want_read = true
		return .want_read
	}
	if ret == 2 {
		t.want_write = true
		return .want_write
	}
	t.handshaking = false
	return .failed
}

fn (t &TlsConn) selected_alpn() string {
	mut buf := [256]u8{}
	n := C.vix_ossl_alpn_selected(t.ossl, &char(&buf[0]), 256)
	if n <= 0 {
		return ''
	}
	return unsafe { buf[..n].bytestr() }
}

fn (t &TlsConn) negotiated_alpn() string {
	if t.closed {
		return ''
	}
	return t.alpn
}

fn (t &TlsConn) has_pending() bool {
	return !isnil(t.ossl) && C.vix_ossl_has_pending(t.ossl) != 0
}

fn (mut t TlsConn) read_into(buf &u8, cap int) hub.CodecResult {
	if t.closed {
		return hub.CodecResult{ status: .failed }
	}
	t.want_read = false
	t.want_write = false
	ret := C.vix_ossl_read(t.ossl, buf, u64(cap))
	if ret > 0 {
		return hub.CodecResult{
			status: .ok
			n:      ret
		}
	}
	if ret == 0 {
		return hub.CodecResult{ status: .eof }
	}
	if ret == -1 {
		t.want_read = true
		return hub.CodecResult{ status: .want_read }
	}
	if ret == -2 {
		t.want_write = true
		return hub.CodecResult{ status: .want_write }
	}
	return hub.CodecResult{ status: .failed }
}

fn (mut t TlsConn) write_from(data &u8, len int) hub.CodecResult {
	if t.closed || len <= 0 {
		return hub.CodecResult{ status: if t.closed { .failed } else { .ok } }
	}
	t.want_read = false
	t.want_write = false
	want := if t.wlen > 0 {
		if len < t.wlen {
			return hub.CodecResult{ status: .failed }
		}
		t.wlen
	} else if len > tls_record_max {
		tls_record_max
	} else {
		len
	}
	ret := C.vix_ossl_write(t.ossl, data, u64(want))
	if ret > 0 {
		t.wlen = 0
		return hub.CodecResult{
			status: .ok
			n:      ret
		}
	}
	if ret == -1 || ret == -2 {
		t.wlen = want
		if ret == -1 {
			t.want_read = true
			return hub.CodecResult{ status: .want_read }
		}
		t.want_write = true
		return hub.CodecResult{ status: .want_write }
	}
	t.wlen = 0
	return hub.CodecResult{ status: .failed }
}

fn (mut t TlsConn) close_notify() {
	if t.handshake_done && !isnil(t.ossl) {
		C.vix_ossl_shutdown(t.ossl)
	}
}

fn (mut t TlsConn) free() {
	if t.closed {
		return
	}
	t.closed = true
	if !isnil(t.ossl) {
		C.vix_ossl_ssl_free(t.ossl)
		t.ossl = unsafe { nil }
	}
	config := t.config
	t.config = unsafe { nil }
	if !isnil(config) {
		config.release()
	}
}
