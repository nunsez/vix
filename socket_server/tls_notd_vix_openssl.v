module socket_server

#include "tls.h"

import hub
import net.mbedtls
import vix.internal.heap as vheap

// tls_read_ahead is the minimum per-connection BIO read-ahead on the mbedTLS
// fallback; the upper bound keeps a large HTTP read_buffer from multiplying the
// memory of every TLS connection. It is allocated lazily after the handshake,
// never for kTLS.
const tls_read_ahead = 4 * 1024
const tls_read_ahead_max = 16 * 1024

@[typedef]
struct C.vix_tls_config {}

@[typedef]
struct C.vix_bio {}

@[typedef]
struct C.vix_tls_secrets {}

// TlsContext is the TLS server configuration of one worker. A detached or
// hub-attached session can outlive the worker loop, so the wrapper and the C
// config are reference-counted.
@[heap]
struct TlsContext {
mut:
	raw  &C.vix_tls_config = unsafe { nil }
	refs u64
}

// TlsConn is the TLS session of one connection. Its address is stable because
// mbedTLS callbacks keep pointers into it; it is never copied after setup.
@[heap]
struct TlsConn {
mut:
	config         &TlsContext = unsafe { nil }
	fd             int
	ssl            C.mbedtls_ssl_context
	ssl_ready      bool
	bio            C.vix_bio
	inbuf          []u8
	read_ahead     int
	handshaking    bool
	handshake_done bool
	alpn           string
	ktls           bool
	secrets        C.vix_tls_secrets
	want_read      bool
	want_write     bool
	closed         bool
	wlen           int
	// Linux kTLS state: records sealed under the current key, a pending
	// KeyUpdate, and the number of KeyUpdates the peer sent.
	tx_records u64
	tx_update  bool
	updates    int
}

fn C.vix_tls_config_new(cert &char, key &char, alpn &char, err &int) &C.vix_tls_config
fn C.vix_tls_config_free(c &C.vix_tls_config)
fn C.vix_tls_config_no_ktls(c &C.vix_tls_config) int
fn C.vix_tls_config_set_no_ktls(c &C.vix_tls_config)
fn C.vix_tls_ssl_ctx_init(ssl &C.mbedtls_ssl_context)
fn C.vix_tls_ssl_setup(ssl &C.mbedtls_ssl_context, c &C.vix_tls_config) int
fn C.vix_tls_ssl_free(ssl &C.mbedtls_ssl_context)
fn C.vix_tls_ssl_handshake(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_ssl_read(ssl &C.mbedtls_ssl_context, buf &u8, len u64) int
fn C.vix_tls_ssl_write(ssl &C.mbedtls_ssl_context, buf &u8, len u64) int
fn C.vix_tls_ssl_close_notify(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_ssl_alpn_selected(ssl &C.mbedtls_ssl_context, buf &char, cap int) int
fn C.vix_tls_bio_init(b &C.vix_bio, fd int, buf &u8, cap u64)
fn C.vix_tls_bind_bio(ssl &C.mbedtls_ssl_context, b &C.vix_bio)
fn C.vix_tls_bio_readable(b &C.vix_bio)
fn C.vix_tls_bio_has_buffered(b &C.vix_bio) int
fn C.vix_tls_bio_set_buf(b &C.vix_bio, buf &u8, cap u64)
fn C.vix_tls_set_export(ssl &C.mbedtls_ssl_context, s &C.vix_tls_secrets)
fn C.vix_tls_wipe_secrets(s &C.vix_tls_secrets)
fn C.vix_tls_check_pending(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_version_is13(ssl &C.mbedtls_ssl_context) int

fn new_tls_context(cert_path string, key_path string, alpn []string) !&TlsContext {
	// Keep net.mbedtls linked: it supplies the bundled mbedTLS objects and the
	// C types declared there.
	_ = mbedtls.SSLConnectConfig{}
	mut err := 0
	alpn_list := if alpn.len > 0 { alpn.join('\n') } else { 'http/1.1' }
	raw := C.vix_tls_config_new(&char(cert_path.str), &char(key_path.str), &char(alpn_list.str), &err)
	if isnil(raw) {
		return error('${err_prefix}${tls_config_error(err, cert_path, key_path)}')
	}
	cfg := &TlsContext{
		raw:  raw
		refs: 1
	}
	return cfg
}

fn (mut c TlsContext) free() {
	if !isnil(c.raw) {
		C.vix_tls_config_free(c.raw)
		c.raw = unsafe { nil }
	}
}

fn new_tls_conn(config &TlsContext, fd int, read_buffer int) !&TlsConn {
	read_ahead := if read_buffer < tls_read_ahead {
		tls_read_ahead
	} else if read_buffer > tls_read_ahead_max {
		tls_read_ahead_max
	} else {
		read_buffer
	}
	mut t := &TlsConn{
		config:      config
		fd:          fd
		read_ahead:  read_ahead
		handshaking: true
	}
	C.vix_tls_ssl_ctx_init(&t.ssl)
	t.ssl_ready = true
	if C.vix_tls_ssl_setup(&t.ssl, config.raw) != 0 {
		C.vix_tls_ssl_free(&t.ssl)
		t.ssl_ready = false
		vheap.release_ptr(t)
		return error('${err_prefix}TLS setup failed')
	}
	config.retain()
	C.vix_tls_bio_init(&t.bio, fd, t.inbuf.data, 0)
	C.vix_tls_bind_bio(&t.ssl, &t.bio)
	C.vix_tls_set_export(&t.ssl, &t.secrets)
	return t
}

fn (mut t TlsConn) handshake_step() TlsHs {
	t.want_read = false
	t.want_write = false
	ret := C.vix_tls_ssl_handshake(&t.ssl)
	if ret == 0 {
		t.handshaking = false
		t.handshake_done = true
		t.alpn = t.selected_alpn()
		if !t.after_handshake() {
			t.handshaking = false
			return .failed
		}
		return .done
	}
	if ret == C.MBEDTLS_ERR_SSL_WANT_READ {
		t.want_read = true
		return .want_read
	}
	if ret == C.MBEDTLS_ERR_SSL_WANT_WRITE {
		t.want_write = true
		return .want_write
	}
	t.handshaking = false
	return .failed
}

// after_handshake either installs the Linux kTLS fast path or prepares the
// mbedTLS fallback. It returns false only when the kernel took one direction
// and refused the other, which leaves the connection unusable.
fn (mut t TlsConn) after_handshake() bool {
	$if linux {
		return t.after_handshake_linux()
	} $else {
		t.fallback_after_handshake()
		return true
	}
}

fn (mut t TlsConn) fallback_after_handshake() {
	C.vix_tls_wipe_secrets(&t.secrets)
	if t.inbuf.len == 0 {
		t.inbuf = []u8{len: t.read_ahead}
	}
	C.vix_tls_bio_set_buf(&t.bio, t.inbuf.data, u64(t.inbuf.len))
}

// selected_alpn reads the ALPN protocol from the live TLS context. It is
// captured at handshake completion because the Linux kTLS path frees the
// mbedTLS context before the transport selects the protocol.
fn (t &TlsConn) selected_alpn() string {
	mut buf := [256]u8{}
	n := C.vix_tls_ssl_alpn_selected(&t.ssl, &char(&buf[0]), 256)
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
	if t.closed {
		return false
	}
	if t.ktls {
		// A kTLS socket may have more plaintext already queued; draining it in the
		// same event avoids one loop turn per read buffer.
		return true
	}
	if C.vix_tls_bio_has_buffered(&t.bio) != 0 {
		return true
	}
	if t.ssl_ready && C.vix_tls_check_pending(&t.ssl) != 0 {
		return true
	}
	return false
}

fn (mut t TlsConn) read_into(buf &u8, cap int) hub.CodecResult {
	if t.closed {
		return hub.CodecResult{ status: .failed }
	}
	t.want_read = false
	t.want_write = false
	if !t.ktls {
		C.vix_tls_bio_readable(&t.bio)
	}
	if t.ktls {
		$if linux {
			return t.read_ktls(buf, cap)
		} $else {
			return hub.CodecResult{ status: .failed }
		}
	}
	mut tickets := 0
	for {
		ret := int(C.vix_tls_ssl_read(&t.ssl, buf, u64(cap)))
		if ret > 0 {
			return hub.CodecResult{
				status: .ok
				n:      ret
			}
		}
		if ret == 0 || ret == C.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY {
			return hub.CodecResult{ status: .eof }
		}
		if ret == C.MBEDTLS_ERR_SSL_WANT_READ {
			t.want_read = true
			return hub.CodecResult{ status: .want_read }
		}
		if ret == C.MBEDTLS_ERR_SSL_WANT_WRITE {
			t.want_write = true
			return hub.CodecResult{ status: .want_write }
		}
		if ret == C.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET && tickets < 8 {
			tickets++
			continue
		}
		return hub.CodecResult{ status: .failed }
	}
}

fn (mut t TlsConn) write_from(data &u8, len int) hub.CodecResult {
	if t.closed || len <= 0 {
		return hub.CodecResult{ status: if t.closed { .failed } else { .ok } }
	}
	t.want_read = false
	t.want_write = false
	if !t.ktls {
		C.vix_tls_bio_readable(&t.bio)
	}
	if t.ktls {
		$if linux {
			return t.write_ktls(data, len)
		} $else {
			return hub.CodecResult{ status: .failed }
		}
	}
	want := if t.wlen > 0 {
		if len < t.wlen {
			// A previous write was abandoned before its pending record was flushed;
			// mbedtls expects the same length on retry, and reading past this
			// buffer would be worse than a clean failure.
			return hub.CodecResult{ status: .failed }
		}
		t.wlen
	} else if len > tls_record_max {
		tls_record_max
	} else {
		len
	}
	ret := int(C.vix_tls_ssl_write(&t.ssl, data, u64(want)))
	if ret > 0 {
		t.wlen = 0
		return hub.CodecResult{
			status: .ok
			n:      ret
		}
	}
	if ret == C.MBEDTLS_ERR_SSL_WANT_WRITE || ret == C.MBEDTLS_ERR_SSL_WANT_READ {
		t.wlen = want
		if ret == C.MBEDTLS_ERR_SSL_WANT_READ {
			t.want_read = true
			return hub.CodecResult{ status: .want_read }
		}
		t.want_write = true
		return hub.CodecResult{ status: .want_write }
	}
	t.wlen = 0
	return hub.CodecResult{ status: .failed }
}

// notify_readable tells the BIO that the socket was reported readable, so the
// read-ahead may call recv again.
fn (mut t TlsConn) readable() {
	if !t.ktls {
		C.vix_tls_bio_readable(&t.bio)
	}
}

// close_notify sends one best-effort close_notify. It is called before the
// mbedTLS context is freed.
fn (mut t TlsConn) close_notify() {
	if t.ktls {
		$if linux {
			t.ktls_close_notify()
		}
	} else if t.handshake_done && t.ssl_ready {
		C.vix_tls_ssl_close_notify(&t.ssl)
	}
}

// free releases the mbedTLS context, the read-ahead buffer and the secrets.
fn (mut t TlsConn) free() {
	if t.closed {
		return
	}
	t.closed = true
	if t.ssl_ready {
		C.vix_tls_ssl_free(&t.ssl)
		t.ssl_ready = false
	}
	C.vix_tls_wipe_secrets(&t.secrets)
	if t.inbuf.len > 0 {
		vheap.release(t.inbuf)
		t.inbuf = []u8{}
	}
	config := t.config
	t.config = unsafe { nil }
	if !isnil(config) {
		config.release()
	}
}
