module socket_server

// The `_linux` platform suffix selects this file only on Linux; the guard
// skips the kTLS declarations when the optional OpenSSL backend is enabled.
$if !vix_openssl {
	#include "tls_linux.h"

	import hub
	import vix.internal.heap as vheap

	// Records a kTLS session seals under one key before it moves to the next
	// (KeyUpdate): AES-GCM keeps its margin for 2^24.5 full records (RFC 8446 5.5).
	const tls13_rekey_at = u64(1) << 24
	// KeyUpdates a client may send on one connection.
	const tls13_updates_max = 1024

	fn C.vix_ktls_install(fd int, ssl &C.mbedtls_ssl_context, s &C.vix_tls_secrets) int
	fn C.vix_ktls_recv(fd int, buf &u8, n u64) int
	fn C.vix_ktls_send(fd int, buf &u8, n u64) int
	fn C.vix_ktls_control(fd int, buf &u8, n u64, typ &int) int
	fn C.vix_ktls_rekey(fd int, s &C.vix_tls_secrets, dir int) int
	fn C.vix_ktls_key_update(fd int) int
	fn C.vix_ktls_close_notify(fd int)

	// after_handshake_linux installs kTLS for TLS 1.3 when the kernel and the
	// cipher suite allow it. A kernel without kTLS is remembered on this worker's
	// config, so later connections on the same worker do not try again.
	fn (mut t TlsConn) after_handshake_linux() bool {
		if C.vix_tls_config_no_ktls(t.config.raw) == 0 && C.vix_tls_check_pending(&t.ssl) == 0
			&& C.vix_tls_bio_has_buffered(&t.bio) == 0 {
			r := C.vix_ktls_install(t.fd, &t.ssl, &t.secrets)
			if r == 0 {
				t.ktls = true
				C.vix_tls_ssl_free(&t.ssl)
				t.ssl_ready = false
				if t.inbuf.len > 0 {
					vheap.release(t.inbuf)
					t.inbuf = []u8{}
				}
				return true
			}
			if r == -2 {
				// TX installed, RX failed: the kernel owns TX, so the best-effort
				// close_notify must go through kTLS too; the mbedTLS context is no
				// longer usable on this socket.
				t.ktls = true
				if t.ssl_ready {
					C.vix_tls_ssl_free(&t.ssl)
					t.ssl_ready = false
				}
				if t.inbuf.len > 0 {
					vheap.release(t.inbuf)
					t.inbuf = []u8{}
				}
				return false
			}
			if r == -3 {
				C.vix_tls_config_set_no_ktls(t.config.raw)
			}
		}
		t.fallback_after_handshake()
		return true
	}

	fn (mut t TlsConn) read_ktls(buf &u8, cap int) hub.CodecResult {
		for {
			r := C.vix_ktls_recv(t.fd, buf, u64(cap))
			if r != -3 {
				if r > 0 {
					return hub.CodecResult{
						status: .ok
						n:      r
					}
				}
				if r == 0 {
					return hub.CodecResult{ status: .eof }
				}
				if r == -1 {
					t.want_read = true
					return hub.CodecResult{ status: .want_read }
				}
				return hub.CodecResult{ status: .failed }
			}
			k := t.ktls_control()
			if k == 1 {
				continue
			}
			if k == 0 {
				return hub.CodecResult{ status: .eof }
			}
			if k == -1 {
				t.want_read = true
				return hub.CodecResult{ status: .want_read }
			}
			return hub.CodecResult{ status: .failed }
		}
	}

	fn (mut t TlsConn) write_ktls(data &u8, len int) hub.CodecResult {
		if t.tx_update {
			u := t.send_key_update()
			if u == -1 {
				t.want_write = true
				return hub.CodecResult{ status: .want_write }
			}
			if u != 0 {
				return hub.CodecResult{ status: .failed }
			}
		}
		r := C.vix_ktls_send(t.fd, data, u64(len))
		if r > 0 {
			t.spend(r)
			return hub.CodecResult{
				status: .ok
				n:      r
			}
		}
		if r == -1 {
			t.want_write = true
			return hub.CodecResult{ status: .want_write }
		}
		return hub.CodecResult{ status: .failed }
	}

	// spend counts the records a send of n bytes makes, at least one and one per
	// 16 KiB, and arms our KeyUpdate at the rekey threshold.
	fn (mut t TlsConn) spend(n int) {
		k := if n <= 0 { u64(1) } else { u64(n + tls_record_max - 1) / tls_record_max }
		t.tx_records += k
		if t.tx_records >= tls13_rekey_at {
			t.tx_update = true
		}
	}

	// send_key_update sends our KeyUpdate under the keys it retires, then gives the
	// kernel the next keys: 0 done, -1 socket full, -2 error.
	fn (mut t TlsConn) send_key_update() int {
		r := C.vix_ktls_key_update(t.fd)
		if r != 0 {
			return r
		}
		if C.vix_ktls_rekey(t.fd, &t.secrets, C.TLS_TX) != 0 {
			return -2
		}
		t.tx_records = 0
		t.tx_update = false
		return 0
	}

	// ktls_control reads the non-application record a kTLS recv stopped at: 1 a
	// KeyUpdate, taken; 0 the peer's close_notify; -1 nothing yet; -2 anything else.
	fn (mut t TlsConn) ktls_control() int {
		mut b := [64]u8{}
		mut typ := 0
		n := C.vix_ktls_control(t.fd, &b[0], 64, &typ)
		if n <= 0 {
			return n
		}
		if typ == 21 {
			return if n == 2 && b[1] == 0 { 0 } else { -2 }
		}
		if typ != 22 || n != 5 || b[0] != 24 || b[1] != 0 || b[2] != 0 || b[3] != 1 || b[4] > 1 {
			return -2
		}
		t.updates++
		if t.updates > tls13_updates_max {
			return -2
		}
		if C.vix_ktls_rekey(t.fd, &t.secrets, C.TLS_RX) != 0 {
			return -2
		}
		if b[4] == 1 {
			t.tx_update = true
		}
		return 1
	}

	fn (mut t TlsConn) ktls_close_notify() {
		C.vix_ktls_close_notify(t.fd)
	}
}
