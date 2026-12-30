module viper

#include "tls.h"

import net.mbedtls as _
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

fn C.vix_tls_poll(fd int, write int, timeout_ms int) int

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
