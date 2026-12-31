// vix_socket_server_tls_linux.h: Linux kTLS glue for the transport's TLS 1.3 fast path. It is
// included only from the guarded Linux kTLS source and uses the mbedTLS
// declarations from tls.h.
#ifndef VIX_SOCKET_SERVER_TLS_LINUX_H
#define VIX_SOCKET_SERVER_TLS_LINUX_H

#include "tls.h"
#include <linux/tls.h>
#include <netinet/tcp.h>
#include <mbedtls/hkdf.h>
#include <mbedtls/md.h>

#ifndef SOL_TLS
#define SOL_TLS 282
#endif
#ifndef TCP_ULP
#define TCP_ULP 31
#endif

#define VIX_TLS13_AES128 0x1301
#define VIX_TLS13_AES256 0x1302
#define VIX_TLS13_CHACHA 0x1303

// vix_tls13_expand is HKDF-Expand-Label (RFC 8446 7.1) with an empty context.
static int vix_tls13_expand(int sha384, const unsigned char *secret, size_t secret_len,
		const char *label, unsigned char *out, size_t out_len) {
	unsigned char info[2 + 1 + 6 + 16 + 1];
	size_t ll = strlen(label);
	if (ll > 16) {
		return -1;
	}
	info[0] = (unsigned char)(out_len >> 8);
	info[1] = (unsigned char)out_len;
	info[2] = (unsigned char)(6 + ll);
	memcpy(info + 3, "tls13 ", 6);
	memcpy(info + 9, label, ll);
	info[9 + ll] = 0;
	const mbedtls_md_info_t *md =
		mbedtls_md_info_from_type(sha384 ? MBEDTLS_MD_SHA384 : MBEDTLS_MD_SHA256);
	if (md == NULL) {
		return -1;
	}
	return mbedtls_hkdf_expand(md, secret, secret_len, info, 10 + ll, out, out_len);
}

// vix_ktls_dir installs one direction (TLS_TX or TLS_RX) from its traffic secret.
static int vix_ktls_dir(int fd, int dir, int suite, const unsigned char *secret,
		size_t secret_len, const unsigned char seq[8]) {
	int sha384 = suite == VIX_TLS13_AES256;
	size_t klen = suite == VIX_TLS13_AES128 ? 16 : 32;
	unsigned char key[32], iv[12];
	int rc = -1;
	if (vix_tls13_expand(sha384, secret, secret_len, "key", key, klen) != 0
		|| vix_tls13_expand(sha384, secret, secret_len, "iv", iv, 12) != 0) {
		goto out;
	}
	if (suite == VIX_TLS13_AES128) {
		struct tls12_crypto_info_aes_gcm_128 ci;
		memset(&ci, 0, sizeof ci);
		ci.info.version = TLS_1_3_VERSION;
		ci.info.cipher_type = TLS_CIPHER_AES_GCM_128;
		memcpy(ci.salt, iv, 4);
		memcpy(ci.iv, iv + 4, 8);
		memcpy(ci.key, key, 16);
		memcpy(ci.rec_seq, seq, 8);
		rc = setsockopt(fd, SOL_TLS, dir, &ci, sizeof ci);
		vix_tls_wipe(&ci, sizeof ci);
	} else if (suite == VIX_TLS13_AES256) {
		struct tls12_crypto_info_aes_gcm_256 ci;
		memset(&ci, 0, sizeof ci);
		ci.info.version = TLS_1_3_VERSION;
		ci.info.cipher_type = TLS_CIPHER_AES_GCM_256;
		memcpy(ci.salt, iv, 4);
		memcpy(ci.iv, iv + 4, 8);
		memcpy(ci.key, key, 32);
		memcpy(ci.rec_seq, seq, 8);
		rc = setsockopt(fd, SOL_TLS, dir, &ci, sizeof ci);
		vix_tls_wipe(&ci, sizeof ci);
	}
#ifdef TLS_CIPHER_CHACHA20_POLY1305
	else if (suite == VIX_TLS13_CHACHA) {
		struct tls12_crypto_info_chacha20_poly1305 ci;
		memset(&ci, 0, sizeof ci);
		ci.info.version = TLS_1_3_VERSION;
		ci.info.cipher_type = TLS_CIPHER_CHACHA20_POLY1305;
		memcpy(ci.iv, iv, 12);
		memcpy(ci.key, key, 32);
		memcpy(ci.rec_seq, seq, 8);
		rc = setsockopt(fd, SOL_TLS, dir, &ci, sizeof ci);
		vix_tls_wipe(&ci, sizeof ci);
	}
#endif
out:
	vix_tls_wipe(key, sizeof key);
	vix_tls_wipe(iv, sizeof iv);
	return rc;
}

static int vix_ktls_ulp(int fd) {
	if (setsockopt(fd, IPPROTO_TCP, TCP_ULP, "tls", sizeof("tls")) == 0) {
		return 0;
	}
	return errno == ENOENT ? -3 : -1;
}

static int vix_ktls_keys(int fd, int suite, const vix_tls_secrets *s, const unsigned char tx[8],
		const unsigned char rx[8]) {
	if (vix_ktls_dir(fd, TLS_TX, suite, s->server, s->len, tx) != 0) {
		return -1;
	}
	if (vix_ktls_dir(fd, TLS_RX, suite, s->client, s->len, rx) != 0) {
		return -2;
	}
	return 0;
}

// vix_ktls_install gives the session's records to the kernel: 0 done; -1 not
// this session; -3 the kernel has no kTLS; -2 one direction failed after the
// other was installed.
static int vix_ktls_install(int fd, mbedtls_ssl_context *ssl, vix_tls_secrets *s) {
	int suite = mbedtls_ssl_get_ciphersuite_id_from_ssl(ssl);
	if (mbedtls_ssl_get_version_number(ssl) != MBEDTLS_SSL_VERSION_TLS1_3 || s->have != 3) {
		return -1;
	}
	if (suite != VIX_TLS13_AES128 && suite != VIX_TLS13_AES256) {
#ifdef TLS_CIPHER_CHACHA20_POLY1305
		if (suite != VIX_TLS13_CHACHA) {
			return -1;
		}
#else
		return -1;
#endif
	}
	int ulp = vix_ktls_ulp(fd);
	if (ulp != 0) {
		return ulp;
	}
	// The record numbers mbedtls would use next, each direction's own counter.
	// These private fields are the bundled mbedTLS 3.6 layout; their use here is
	// the compile-time check that the fields exist.
	unsigned char rx[8], tx[8];
	memcpy(rx, ssl->MBEDTLS_PRIVATE(in_ctr), 8);
	memcpy(tx, ssl->MBEDTLS_PRIVATE(cur_out_ctr), 8);
	int keys = vix_ktls_keys(fd, suite, s, tx, rx);
	if (keys != 0) {
		return keys;
	}
	s->suite = suite;
	// TLS_RX_EXPECT_NO_PAD enables opportunistic zero-copy receive, which
	// corrupts plaintext when one recv spans more than one TLS record on
	// Linux 6.15; keep the default copy path.
	return 0;
}

// vix_ktls_recv reads plaintext: bytes read, 0 at peer close, -1 nothing now,
// -2 error, -3 the next record is not application data.
static int vix_ktls_recv(int fd, unsigned char *buf, size_t n) {
	ssize_t r = recv(fd, buf, n, 0);
	if (r >= 0) {
		return (int)r;
	}
	if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
		return -1;
	}
	return errno == EIO ? -3 : -2;
}

static int vix_ktls_control(int fd, unsigned char *buf, size_t n, int *type) {
	char cbuf[CMSG_SPACE(sizeof(unsigned char))];
	struct iovec iov = {buf, n};
	struct msghdr msg;
	memset(&msg, 0, sizeof msg);
	msg.msg_iov = &iov;
	msg.msg_iovlen = 1;
	msg.msg_control = cbuf;
	msg.msg_controllen = sizeof cbuf;
	ssize_t r = recvmsg(fd, &msg, MSG_DONTWAIT);
	if (r < 0) {
		return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR ? -1 : -2;
	}
	*type = 23;
	struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
	if (cm != NULL && cm->cmsg_level == SOL_TLS && cm->cmsg_type == TLS_GET_RECORD_TYPE) {
		*type = *CMSG_DATA(cm);
	}
	return (int)r;
}

static int vix_ktls_rekey(int fd, vix_tls_secrets *s, int dir) {
	unsigned char *secret = dir == TLS_TX ? s->server : s->client;
	unsigned char next[48];
	static const unsigned char zero[8] = {0};
	int rc = -1;
	if (vix_tls13_expand(s->suite == VIX_TLS13_AES256, secret, s->len, "traffic upd", next,
				s->len) == 0) {
		memcpy(secret, next, s->len);
		rc = vix_ktls_dir(fd, dir, s->suite, secret, s->len, zero) == 0 ? 0 : -1;
	}
	vix_tls_wipe(next, sizeof next);
	return rc;
}

static int vix_ktls_record(int fd, unsigned char type, const unsigned char *body, size_t n) {
	char cbuf[CMSG_SPACE(sizeof(unsigned char))];
	memset(cbuf, 0, sizeof cbuf);
	struct iovec iov = {(void *)body, n};
	struct msghdr msg;
	memset(&msg, 0, sizeof msg);
	msg.msg_iov = &iov;
	msg.msg_iovlen = 1;
	msg.msg_control = cbuf;
	msg.msg_controllen = sizeof cbuf;
	struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
	cm->cmsg_level = SOL_TLS;
	cm->cmsg_type = TLS_SET_RECORD_TYPE;
	cm->cmsg_len = CMSG_LEN(sizeof(unsigned char));
	*CMSG_DATA(cm) = type;
	ssize_t r = sendmsg(fd, &msg, MSG_NOSIGNAL | MSG_DONTWAIT);
	if (r == (ssize_t)n) {
		return 0;
	}
	return r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
}

static int vix_ktls_key_update(int fd) {
	static const unsigned char msg[5] = {24, 0, 0, 1, 0};
	return vix_ktls_record(fd, 22, msg, 5);
}

static void vix_ktls_close_notify(int fd) {
	static const unsigned char alert[2] = {1, 0};
	vix_ktls_record(fd, 21, alert, 2);
}

// vix_ktls_send writes plaintext; the kernel makes the records: bytes taken, -1
// when the socket is full, -2 an error. Full records go with MSG_MORE and the
// last without, so one large write becomes one sealed batch.
static int vix_ktls_send(int fd, const unsigned char *buf, size_t n) {
	size_t head = n > 16384 ? (n - 1) / 16384 * 16384 : 0;
	size_t done = 0;
	if (head > 0) {
		ssize_t r = send(fd, buf, head, MSG_NOSIGNAL | MSG_MORE);
		if (r < 0) {
			return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
		}
		if ((size_t)r < head) {
			return (int)r;
		}
		done = head;
	}
	ssize_t r = send(fd, buf + done, n - done, MSG_NOSIGNAL);
	if (r >= 0) {
		return (int)(done + r);
	}
	if (done > 0) {
		return (int)done;
	}
	return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
}

#endif
