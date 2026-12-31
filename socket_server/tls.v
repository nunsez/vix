module socket_server

#include "tls_poll.h"

import sync.stdatomic
import time
import vix.internal.heap as vheap

// tls_record_max is the largest plaintext handed to one TLS record write.
const tls_record_max = 16384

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

fn (c &TlsContext) retain() {
	stdatomic.add_u64(&c.refs, 1)
}

// release drops one owner's reference and destroys the C config after the last
// TLS session that points into it is gone.
fn (c &TlsContext) release() {
	if stdatomic.sub_u64(&c.refs, 1) != 0 {
		return
	}
	mut cfg := unsafe { &TlsContext(c) }
	cfg.free()
	vheap.release_ptr(cfg)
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
