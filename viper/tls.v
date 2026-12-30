module viper

#include "tls.h"

$if vix_openssl ? {
	#flag -lssl -lcrypto
	#include "tls_openssl.h"
}

import hub
import net.mbedtls
import sync.stdatomic
import time
import vix.internal.heap as vheap

// tls_record_max is the largest plaintext handed to one mbedtls write.
const tls_record_max = 16384
// tls_read_ahead is the minimum per-connection BIO read-ahead on the mbedTLS
// fallback; the upper bound keeps a large HTTP read_buffer from multiplying the
// memory of every TLS connection. It is allocated lazily after the handshake,
// never for kTLS.
const tls_read_ahead = 4 * 1024
const tls_read_ahead_max = 16 * 1024

// C types and functions of the portable shim.
@[typedef]
struct C.vix_tls_config {}

@[typedef]
struct C.vix_bio {}

@[typedef]
struct C.vix_tls_secrets {}

fn C.vix_tls_config_new(cert &char, key &char, err &int) &C.vix_tls_config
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
fn C.vix_tls_ssl_alpn_http11(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_bio_init(b &C.vix_bio, fd int, buf &u8, cap u64)
fn C.vix_tls_bind_bio(ssl &C.mbedtls_ssl_context, b &C.vix_bio)
fn C.vix_tls_bio_readable(b &C.vix_bio)
fn C.vix_tls_bio_has_buffered(b &C.vix_bio) int
fn C.vix_tls_bio_set_buf(b &C.vix_bio, buf &u8, cap u64)
fn C.vix_tls_set_export(ssl &C.mbedtls_ssl_context, s &C.vix_tls_secrets)
fn C.vix_tls_wipe_secrets(s &C.vix_tls_secrets)
fn C.vix_tls_check_pending(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_version_is13(ssl &C.mbedtls_ssl_context) int
fn C.vix_tls_poll(fd int, write int, timeout_ms int) int

$if vix_openssl ? {
	fn C.vix_ossl_config_new(cert &char, key &char, err &int) voidptr
	fn C.vix_ossl_config_free(ctx voidptr)
	fn C.vix_ossl_ssl_new(ctx voidptr, fd int) voidptr
	fn C.vix_ossl_ssl_free(ssl voidptr)
	fn C.vix_ossl_handshake(ssl voidptr) int
	fn C.vix_ossl_read(ssl voidptr, buf &u8, len u64) int
	fn C.vix_ossl_write(ssl voidptr, buf &u8, len u64) int
	fn C.vix_ossl_has_pending(ssl voidptr) int
	fn C.vix_ossl_shutdown(ssl voidptr)
}

// Handshake results. A zero count is never overloaded: EOF is its own status,
// and would-block is split into the direction the peer must wake.
enum TlsHs {
	done
	want_read
	want_write
	failed
}

// tls_remaining_ms turns a monotonic deadline into the poll timeout: -1 means no
// deadline, -2 means it has passed, otherwise whole milliseconds at least one.
fn tls_remaining_ms(deadline u64) int {
	if deadline == 0 {
		return -1
	}
	now := time.sys_mono_now()
	if now >= deadline {
		return -2
	}
	left := int((deadline - now) / time.millisecond)
	return if left < 1 { 1 } else { left }
}

// TlsConfig is the TLS server configuration of one worker. A detached or
// hub-attached session can outlive the worker loop, so the wrapper and the C
// config are reference-counted: the worker releases its reference after the loop
// stops, and the last session releases the rest.
@[heap]
struct TlsConfig {
mut:
	raw  &C.vix_tls_config = unsafe { nil }
	ossl voidptr           = unsafe { nil }
	refs u64
}

fn new_tls_config(cert_path string, key_path string) !&TlsConfig {
	// Keep net.mbedtls linked: it supplies the bundled mbedTLS objects and the
	// C types declared there.
	_ = mbedtls.SSLConnectConfig{}
	mut err := 0
	$if vix_openssl ? {
		raw := C.vix_ossl_config_new(&char(cert_path.str), &char(key_path.str), &err)
		if isnil(raw) {
			return error('${err_prefix}${tls_config_error(err, cert_path, key_path)}')
		}
		return &TlsConfig{
			ossl: raw
			refs: 1
		}
	} $else {
		raw := C.vix_tls_config_new(&char(cert_path.str), &char(key_path.str), &err)
		if isnil(raw) {
			return error('${err_prefix}${tls_config_error(err, cert_path, key_path)}')
		}
		return &TlsConfig{
			raw:  raw
			refs: 1
		}
	}
}

fn tls_config_error(err int, cert_path string, key_path string) string {
	return match err {
		1 { 'psa_crypto_init failed' }
		2 { 'the random generator failed to seed' }
		3 { 'the TLS configuration failed' }
		4 { 'the TLS policy failed' }
		5 { 'cannot load certificate ${cert_path}' }
		6 { 'cannot load key ${key_path}' }
		7 { '${key_path} is not the key of ${cert_path}' }
		8 { 'cannot bind the certificate to the TLS configuration' }
		9 { 'cannot configure ALPN' }
		else { 'the TLS configuration failed (${err})' }
	}
}

fn (c &TlsConfig) retain() {
	stdatomic.add_u64(&c.refs, 1)
}

// release drops one owner's reference and destroys the C config after the last
// TLS session that points into it is gone.
fn (c &TlsConfig) release() {
	if stdatomic.sub_u64(&c.refs, 1) != 0 {
		return
	}
	mut cfg := unsafe { &TlsConfig(c) }
	cfg.free()
	vheap.release_ptr(cfg)
}

fn (mut c TlsConfig) free() {
	$if vix_openssl ? {
		if !isnil(c.ossl) {
			C.vix_ossl_config_free(c.ossl)
			c.ossl = unsafe { nil }
		}
	} $else {
		if !isnil(c.raw) {
			C.vix_tls_config_free(c.raw)
			c.raw = unsafe { nil }
		}
	}
}

// TlsConn is the TLS session of one connection. Its address is stable because
// mbedTLS callbacks keep pointers into it; it is never copied after setup.
@[heap]
struct TlsConn {
mut:
	config         &TlsConfig = unsafe { nil }
	fd             int
	ossl           voidptr = unsafe { nil }
	ssl            C.mbedtls_ssl_context
	ssl_ready      bool
	bio            C.vix_bio
	inbuf          []u8
	read_ahead     int
	handshaking    bool
	handshake_done bool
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

fn new_tls_conn(config &TlsConfig, fd int, read_buffer int) !&TlsConn {
	$if vix_openssl ? {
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
	} $else {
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
}

fn (mut t TlsConn) handshake_step() TlsHs {
	t.want_read = false
	t.want_write = false
	$if vix_openssl ? {
		ret := C.vix_ossl_handshake(t.ossl)
		if ret == 0 {
			t.handshaking = false
			t.handshake_done = true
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
	} $else {
		ret := C.vix_tls_ssl_handshake(&t.ssl)
		if ret == 0 {
			t.handshaking = false
			t.handshake_done = true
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
}

// after_handshake either installs the Linux kTLS fast path or prepares the
// mbedTLS fallback. It returns false only when the kernel took one direction
// and refused the other, which leaves the connection unusable.
fn (mut t TlsConn) after_handshake() bool {
	$if vix_openssl ? {
		return true
	} $else {
		$if linux {
			return t.after_handshake_linux()
		} $else {
			t.fallback_after_handshake()
			return true
		}
	}
}

fn (mut t TlsConn) fallback_after_handshake() {
	C.vix_tls_wipe_secrets(&t.secrets)
	if t.inbuf.len == 0 {
		t.inbuf = []u8{len: t.read_ahead}
	}
	C.vix_tls_bio_set_buf(&t.bio, t.inbuf.data, u64(t.inbuf.len))
}

fn (t &TlsConn) has_pending() bool {
	if t.closed {
		return false
	}
	$if vix_openssl ? {
		if !isnil(t.ossl) && C.vix_ossl_has_pending(t.ossl) != 0 {
			return true
		}
		return false
	} $else {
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
}

fn (mut t TlsConn) read_into(buf &u8, cap int) hub.CodecResult {
	if t.closed {
		return hub.CodecResult{ status: .failed }
	}
	t.want_read = false
	t.want_write = false
	$if vix_openssl ? {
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
	} $else {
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
}

fn (mut t TlsConn) write_from(data &u8, len int) hub.CodecResult {
	if t.closed || len <= 0 {
		return hub.CodecResult{ status: if t.closed { .failed } else { .ok } }
	}
	t.want_read = false
	t.want_write = false
	$if vix_openssl ? {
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
	} $else {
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
}

// notify_readable tells the BIO that the socket was reported readable, so the
// read-ahead may call recv again.
fn (mut t TlsConn) readable() {
	$if vix_openssl ? {
		return
	} $else {
		if !t.ktls {
			C.vix_tls_bio_readable(&t.bio)
		}
	}
}

// close_notify sends one best-effort close_notify. It is called before the
// mbedTLS context is freed.
fn (mut t TlsConn) close_notify() {
	$if vix_openssl ? {
		if t.handshake_done && !isnil(t.ossl) {
			C.vix_ossl_shutdown(t.ossl)
		}
	} $else {
		if t.ktls {
			$if linux {
				t.ktls_close_notify()
			}
		} else if t.handshake_done && t.ssl_ready {
			C.vix_tls_ssl_close_notify(&t.ssl)
		}
	}
}

// free releases the mbedTLS context, the read-ahead buffer and the secrets.
fn (mut t TlsConn) free() {
	if t.closed {
		return
	}
	t.closed = true
	$if vix_openssl ? {
		if !isnil(t.ossl) {
			C.vix_ossl_ssl_free(t.ossl)
			t.ossl = unsafe { nil }
		}
	} $else {
		if t.ssl_ready {
			C.vix_tls_ssl_free(&t.ssl)
			t.ssl_ready = false
		}
		C.vix_tls_wipe_secrets(&t.secrets)
		if t.inbuf.len > 0 {
			vheap.release(t.inbuf)
			t.inbuf = []u8{}
		}
	}
	config := t.config
	t.config = unsafe { nil }
	if !isnil(config) {
		config.release()
	}
}

// write_all_blocking writes every byte through the session, polling the
// descriptor between non-blocking steps. It is used by the stream and file
// paths, which own the connection and cannot go back to the loop.
fn (mut t TlsConn) write_all_blocking(data []u8, timeout time.Duration) bool {
	deadline := if timeout > 0 { time.sys_mono_now() + u64(timeout) } else { u64(0) }
	mut sent := 0
	for sent < data.len {
		res := t.write_from(unsafe { &u8(data.data) + sent }, data.len - sent)
		match res.status {
			.ok {
				if res.n <= 0 {
					return false
				}
				sent += res.n
			}
			.want_write, .want_read {
				ms := tls_remaining_ms(deadline)
				if ms == -2 {
					return false
				}
				write := if res.status == .want_write { 1 } else { 0 }
				if C.vix_tls_poll(t.fd, write, ms) < 0 {
					return false
				}
				if deadline != 0 && time.sys_mono_now() >= deadline {
					return false
				}
			}
			else {
				return false
			}
		}
	}
	return true
}
