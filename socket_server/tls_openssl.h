// vix_socket_server_tls_openssl.h: the OpenSSL userspace TLS backend of the transport. It is
// compiled only when vix is built with -d vix_openssl.
#ifndef VIX_SOCKET_SERVER_TLS_OPENSSL_H
#define VIX_SOCKET_SERVER_TLS_OPENSSL_H

#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <pthread.h>
#endif
#include <openssl/err.h>
#include <openssl/ssl.h>

#ifndef _WIN32
// The socket BIO writes with write(2), so a peer that has gone must not raise
// SIGPIPE in the worker. The disposition is process-wide, so set it once.
static pthread_once_t vix_ossl_sigpipe_once = PTHREAD_ONCE_INIT;

static void vix_ossl_ignore_sigpipe(void) {
	signal(SIGPIPE, SIG_IGN);
}
#endif

typedef struct {
	SSL_CTX *ctx;
	char *alpn_storage;
	char **alpn_protos;
	int alpn_count;
} vix_ossl_config;

static int vix_ossl_parse_alpn(vix_ossl_config *c, const char *alpn) {
	const char *src = (alpn != NULL && alpn[0] != 0) ? alpn : "http/1.1";
	size_t len = strlen(src);
	int count = 1;
	int index = 0;
	char *p = NULL;
	for (size_t j = 0; j < len; j++) {
		if (src[j] == '\n') {
			count++;
		}
	}
	c->alpn_storage = (char *)malloc(len + 1);
	if (c->alpn_storage == NULL) {
		return -1;
	}
	memcpy(c->alpn_storage, src, len + 1);
	c->alpn_protos = (char **)calloc((size_t)count + 1, sizeof(char *));
	if (c->alpn_protos == NULL) {
		free(c->alpn_storage);
		c->alpn_storage = NULL;
		return -1;
	}
	p = c->alpn_storage;
	for (int i = 0; i < count; i++) {
		if (*p == 0) {
			return -1;
		}
		c->alpn_protos[index++] = p;
		char *nl = strchr(p, '\n');
		if (nl != NULL) {
			*nl = 0;
			p = nl + 1;
		} else {
			break;
		}
	}
	c->alpn_protos[index] = NULL;
	c->alpn_count = index;
	return index > 0 ? 0 : -1;
}

static int vix_ossl_alpn_select(SSL *ssl, const unsigned char **out,
		unsigned char *outlen, const unsigned char *in, unsigned int inlen, void *arg) {
	vix_ossl_config *c = (vix_ossl_config *)arg;
	(void)ssl;
	if (c == NULL) {
		return SSL_TLSEXT_ERR_NOACK;
	}
	for (int s = 0; s < c->alpn_count; s++) {
		const char *proto = c->alpn_protos[s];
		size_t plen = strlen(proto);
		unsigned int i = 0;
		while (i + 1 <= inlen) {
			unsigned int l = in[i++];
			if (l == 0 || i + l > inlen) {
				break;
			}
			if ((size_t)l == plen && memcmp(in + i, proto, plen) == 0) {
				*out = in + i;
				*outlen = (unsigned char)l;
				return SSL_TLSEXT_ERR_OK;
			}
			i += l;
		}
	}
	return SSL_TLSEXT_ERR_NOACK;
}

// vix_ossl_config_new loads the certificate chain and key once per worker and
// applies the server policy. It returns NULL on failure and writes an error
// code to *err: 3 configuration, 4 policy, 5 certificate, 6 key, 7 pair,
// 9 ALPN.
static vix_ossl_config *vix_ossl_config_new(const char *cert_path, const char *key_path, const char *alpn, int *err) {
#ifndef _WIN32
	pthread_once(&vix_ossl_sigpipe_once, vix_ossl_ignore_sigpipe);
#endif
	vix_ossl_config *c = (vix_ossl_config *)calloc(1, sizeof(vix_ossl_config));
	if (c == NULL) {
		*err = 3;
		return NULL;
	}
	c->ctx = SSL_CTX_new(TLS_server_method());
	if (c->ctx == NULL) {
		*err = 3;
		free(c);
		return NULL;
	}
	if (vix_ossl_parse_alpn(c, alpn) != 0) {
		*err = 9;
		goto fail;
	}
	SSL_CTX *ctx = c->ctx;
	ERR_clear_error();
	SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE | SSL_OP_NO_TICKET
#ifdef SSL_OP_NO_RENEGOTIATION
			| SSL_OP_NO_RENEGOTIATION
#endif
	);
	SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
#if OPENSSL_VERSION_NUMBER >= 0x10101000L
	SSL_CTX_set_num_tickets(ctx, 0);
#endif
	SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE
			| SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
	SSL_CTX_clear_mode(ctx, SSL_MODE_AUTO_RETRY);
	if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1
		|| SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1) {
		*err = 4;
		goto fail;
	}
	if (SSL_CTX_set_ciphersuites(ctx,
			"TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256") != 1) {
		*err = 4;
		goto fail;
	}
	if (SSL_CTX_set_cipher_list(ctx,
			"ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:"
			"ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"
			"ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305") != 1) {
		*err = 4;
		goto fail;
	}
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
	if (SSL_CTX_set1_groups_list(ctx, "X25519:P-256:P-384") != 1) {
		*err = 4;
		goto fail;
	}
#else
	if (SSL_CTX_set1_curves_list(ctx, "X25519:prime256v1:secp384r1") != 1) {
		*err = 4;
		goto fail;
	}
#endif
	SSL_CTX_set_alpn_select_cb(ctx, vix_ossl_alpn_select, c);
	if (SSL_CTX_use_certificate_chain_file(ctx, cert_path) != 1) {
		*err = 5;
		goto fail;
	}
	if (SSL_CTX_use_PrivateKey_file(ctx, key_path, SSL_FILETYPE_PEM) != 1) {
		*err = 6;
		goto fail;
	}
	if (SSL_CTX_check_private_key(ctx) != 1) {
		*err = 7;
		goto fail;
	}
	ERR_clear_error();
	return c;

fail:
	ERR_clear_error();
	if (c->ctx != NULL) {
		SSL_CTX_free(c->ctx);
		c->ctx = NULL;
	}
	free(c->alpn_protos);
	free(c->alpn_storage);
	free(c);
	return NULL;
}

static void vix_ossl_config_free(vix_ossl_config *c) {
	if (c == NULL) {
		return;
	}
	if (c->ctx != NULL) {
		SSL_CTX_free(c->ctx);
	}
	free(c->alpn_protos);
	free(c->alpn_storage);
	free(c);
}

static SSL *vix_ossl_ssl_new(vix_ossl_config *c, int fd) {
	SSL *ssl = SSL_new(c->ctx);
	if (ssl == NULL) {
		return NULL;
	}
	if (SSL_set_fd(ssl, fd) != 1) {
		SSL_free(ssl);
		return NULL;
	}
	SSL_set_accept_state(ssl);
	return ssl;
}

static void vix_ossl_ssl_free(SSL *ssl) {
	if (ssl != NULL) {
		SSL_free(ssl);
	}
}

// vix_ossl_handshake returns 0 when the handshake is done, 1 when it wants
// readable, 2 when it wants writable, and -1 on failure.
static int vix_ossl_handshake(SSL *ssl) {
	ERR_clear_error();
	int r = SSL_do_handshake(ssl);
	if (r == 1) {
		return 0;
	}
	int e = SSL_get_error(ssl, r);
	if (e == SSL_ERROR_WANT_READ) {
		return 1;
	}
	if (e == SSL_ERROR_WANT_WRITE) {
		return 2;
	}
	return -1;
}

// vix_ossl_read returns the bytes read, 0 at end of stream, -1 when it wants
// readable, -2 when it wants writable, and -3 on failure.
static int vix_ossl_read(SSL *ssl, unsigned char *buf, size_t len) {
	ERR_clear_error();
	int r = SSL_read(ssl, buf, len > 0x7fffffff ? 0x7fffffff : (int)len);
	if (r > 0) {
		return r;
	}
	int e = SSL_get_error(ssl, r);
	if (e == SSL_ERROR_WANT_READ) {
		return -1;
	}
	if (e == SSL_ERROR_WANT_WRITE) {
		return -2;
	}
	if (e == SSL_ERROR_ZERO_RETURN) {
		return 0;
	}
	if (e == SSL_ERROR_SYSCALL && r == 0 && ERR_peek_error() == 0) {
		return 0;
	}
	return -3;
}

// vix_ossl_write returns the bytes written, -1 when it wants readable, -2 when
// it wants writable, and -3 on failure.
static int vix_ossl_write(SSL *ssl, const unsigned char *buf, size_t len) {
	ERR_clear_error();
	int r = SSL_write(ssl, buf, len > 0x7fffffff ? 0x7fffffff : (int)len);
	if (r > 0) {
		return r;
	}
	int e = SSL_get_error(ssl, r);
	if (e == SSL_ERROR_WANT_READ) {
		return -1;
	}
	if (e == SSL_ERROR_WANT_WRITE) {
		return -2;
	}
	return -3;
}

static int vix_ossl_has_pending(SSL *ssl) {
#if OPENSSL_VERSION_NUMBER >= 0x10100000L
	if (SSL_has_pending(ssl) != 0) {
		return 1;
	}
#endif
	return SSL_pending(ssl) > 0 ? 1 : 0;
}

static int vix_ossl_alpn_selected(SSL *ssl, char *buf, int cap) {
	const unsigned char *data = NULL;
	unsigned int len = 0;
	if (ssl == NULL || buf == NULL || cap <= 0) {
		return 0;
	}
	SSL_get0_alpn_selected(ssl, &data, &len);
	if (data == NULL || len == 0) {
		buf[0] = 0;
		return 0;
	}
	if ((int)len >= cap) {
		len = (unsigned int)(cap - 1);
	}
	memcpy(buf, data, len);
	buf[len] = 0;
	return (int)len;
}

static void vix_ossl_shutdown(SSL *ssl) {
	if (ssl != NULL) {
		ERR_clear_error();
		SSL_shutdown(ssl);
		ERR_clear_error();
	}
}

#endif
