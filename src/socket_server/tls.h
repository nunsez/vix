// vix_socket_server_tls.h: the portable C side of the transport's mbedTLS integration. It owns the
// per-worker server configuration, the non-blocking BIO, the RNG wrapper and the
// TLS 1.3 traffic-secret export used by the Linux kTLS fast path.
#ifndef VIX_SOCKET_SERVER_TLS_H
#define VIX_SOCKET_SERVER_TLS_H

#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/ssl_ciphersuites.h>
#include <mbedtls/x509_crt.h>
#include <psa/crypto.h>

// vix_tls_wipe zeroes key material where the compiler may not drop the stores.
static void vix_tls_wipe(void *p, size_t n) {
	volatile unsigned char *b = (volatile unsigned char *)p;
	for (size_t i = 0; i < n; i++) {
		b[i] = 0;
	}
}

// AEAD only. mbedtls 3.x has no SSLv3, TLS 1.0 or 1.1 at all; the floor is 1.2.
static const int vix_tls_suites[] = {
	MBEDTLS_TLS1_3_AES_128_GCM_SHA256,
	MBEDTLS_TLS1_3_AES_256_GCM_SHA384,
	MBEDTLS_TLS1_3_CHACHA20_POLY1305_SHA256,
	MBEDTLS_TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
	MBEDTLS_TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
	MBEDTLS_TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
	MBEDTLS_TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
	MBEDTLS_TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
	MBEDTLS_TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
	0,
};

static const uint16_t vix_tls_groups[] = {
	MBEDTLS_SSL_IANA_TLS_GROUP_X25519,
	MBEDTLS_SSL_IANA_TLS_GROUP_SECP256R1,
	MBEDTLS_SSL_IANA_TLS_GROUP_SECP384R1,
	MBEDTLS_SSL_IANA_TLS_GROUP_NONE,
};

typedef struct {
	mbedtls_ssl_config conf;
	mbedtls_x509_crt cert;
	mbedtls_pk_context key;
	mbedtls_entropy_context entropy;
	mbedtls_ctr_drbg_context drbg;
	int no_ktls;
	char *alpn_storage;
	char **alpn_protos;
	int alpn_count;
} vix_tls_config;

// vix_tls_parse_alpn copies a newline-separated protocol list into an array
// owned by the config. An empty list falls back to http/1.1.
static int vix_tls_parse_alpn(vix_tls_config *c, const char *alpn) {
	const char *src = (alpn != NULL && alpn[0] != 0) ? alpn : "http/1.1";
	size_t len = strlen(src);
	int count = 1;
	int i = 0;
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
	for (i = 0; i < count; i++) {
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

// vix_tls_rng is the config's RNG. A config belongs to one worker loop, so the
// generator needs no lock; the certificate and key are read-only after startup.
static int vix_tls_rng(void *ctx, unsigned char *out, size_t len) {
	vix_tls_config *c = (vix_tls_config *)ctx;
	return mbedtls_ctr_drbg_random(&c->drbg, out, len);
}

// vix_tls_no_ktls_env lets a Linux test force the mbedTLS fallback with
// VIX_NO_KTLS=1, matching the reference engine's switch.
static int vix_tls_no_ktls_env(void) {
	const char *v = getenv("VIX_NO_KTLS");
	return v != NULL && v[0] != '\0' && !(v[0] == '0' && v[1] == '\0');
}

// vix_tls_init runs psa_crypto_init once per config; it is idempotent and
// needed by mbedTLS 3.6 before a TLS 1.3 handshake.
static int vix_tls_init(void) {
	return psa_crypto_init();
}

// vix_tls_config_new loads the certificate chain and key once and applies the
// server policy. It returns NULL on failure and writes an error code to *err:
// 1 init, 2 rng seed, 3 defaults, 4 policy, 5 certificate, 6 key, 7 pair,
// 8 own_cert, 9 alpn.
static vix_tls_config *vix_tls_config_new(const char *cert_path, const char *key_path, const char *alpn, int *err) {
	vix_tls_config *c = (vix_tls_config *)calloc(1, sizeof(vix_tls_config));
	if (c == NULL) {
		*err = 3;
		return NULL;
	}
	mbedtls_entropy_init(&c->entropy);
	mbedtls_ctr_drbg_init(&c->drbg);
	mbedtls_ssl_config_init(&c->conf);
	mbedtls_x509_crt_init(&c->cert);
	mbedtls_pk_init(&c->key);
	c->no_ktls = vix_tls_no_ktls_env();

	if (vix_tls_init() != 0) {
		*err = 1;
		goto fail;
	}
	static const unsigned char pers[] = "vix";
	if (mbedtls_ctr_drbg_seed(&c->drbg, mbedtls_entropy_func, &c->entropy, pers,
				sizeof(pers) - 1) != 0) {
		*err = 2;
		goto fail;
	}
	if (mbedtls_ssl_config_defaults(&c->conf, MBEDTLS_SSL_IS_SERVER,
				MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT) != 0) {
		*err = 3;
		goto fail;
	}
	mbedtls_ssl_conf_rng(&c->conf, vix_tls_rng, c);
	mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE);
	mbedtls_ssl_conf_min_tls_version(&c->conf, MBEDTLS_SSL_VERSION_TLS1_2);
	mbedtls_ssl_conf_max_tls_version(&c->conf, MBEDTLS_SSL_VERSION_TLS1_3);
	mbedtls_ssl_conf_ciphersuites(&c->conf, vix_tls_suites);
	mbedtls_ssl_conf_groups(&c->conf, vix_tls_groups);
	mbedtls_ssl_conf_renegotiation(&c->conf, MBEDTLS_SSL_RENEGOTIATION_DISABLED);
#if defined(MBEDTLS_SSL_SESSION_TICKETS) && defined(MBEDTLS_SSL_SRV_C) && defined(MBEDTLS_SSL_PROTO_TLS1_3)
	mbedtls_ssl_conf_new_session_tickets(&c->conf, 0);
#endif
#if defined(MBEDTLS_SSL_EARLY_DATA)
	mbedtls_ssl_conf_early_data(&c->conf, MBEDTLS_SSL_EARLY_DATA_DISABLED);
#endif
	if (vix_tls_parse_alpn(c, alpn) != 0) {
		*err = 9;
		goto fail;
	}
	if (mbedtls_ssl_conf_alpn_protocols(&c->conf, (const char *const *)c->alpn_protos) != 0) {
		*err = 9;
		goto fail;
	}
	if (mbedtls_x509_crt_parse_file(&c->cert, cert_path) != 0) {
		*err = 5;
		goto fail;
	}
	if (mbedtls_pk_parse_keyfile(&c->key, key_path, NULL, vix_tls_rng, c) != 0) {
		*err = 6;
		goto fail;
	}
	if (mbedtls_pk_check_pair(&c->cert.pk, &c->key, vix_tls_rng, c) != 0) {
		*err = 7;
		goto fail;
	}
	if (mbedtls_ssl_conf_own_cert(&c->conf, &c->cert, &c->key) != 0) {
		*err = 8;
		goto fail;
	}
	return c;

fail:
	mbedtls_ssl_config_free(&c->conf);
	mbedtls_x509_crt_free(&c->cert);
	mbedtls_pk_free(&c->key);
	mbedtls_ctr_drbg_free(&c->drbg);
	mbedtls_entropy_free(&c->entropy);
	free(c->alpn_protos);
	free(c->alpn_storage);
	free(c);
	return NULL;
}

static void vix_tls_config_free(vix_tls_config *c) {
	if (c == NULL) {
		return;
	}
	mbedtls_ssl_config_free(&c->conf);
	mbedtls_x509_crt_free(&c->cert);
	mbedtls_pk_free(&c->key);
	mbedtls_ctr_drbg_free(&c->drbg);
	mbedtls_entropy_free(&c->entropy);
	free(c->alpn_protos);
	free(c->alpn_storage);
	vix_tls_wipe(c, sizeof(*c));
	free(c);
}

static int vix_tls_config_no_ktls(vix_tls_config *c) {
	return __atomic_load_n(&c->no_ktls, __ATOMIC_RELAXED);
}

static void vix_tls_config_set_no_ktls(vix_tls_config *c) {
	__atomic_store_n(&c->no_ktls, 1, __ATOMIC_RELAXED);
}

// vix_bio is the transport under one TLS session. fd is stored by value because
// it does not change during a connection. exact turns read-ahead off so bytes
// behind the handshake stay in the socket for kTLS.
typedef struct {
	int fd;
	unsigned char *buf;
	size_t cap;
	size_t off;
	size_t len;
	int drained;
	int exact;
} vix_bio;

// BIO callbacks. MSG_NOSIGNAL: a peer that has gone must not raise SIGPIPE.
static int vix_tls_bio_send(void *ctx, const unsigned char *buf, size_t len) {
	vix_bio *b = (vix_bio *)ctx;
	ssize_t n = send(b->fd, buf, len, MSG_NOSIGNAL);
	if (n < 0) {
		if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
			return MBEDTLS_ERR_SSL_WANT_WRITE;
		}
		return MBEDTLS_ERR_NET_SEND_FAILED;
	}
	return (int)n;
}

static int vix_tls_bio_recv(void *ctx, unsigned char *buf, size_t len) {
	vix_bio *b = (vix_bio *)ctx;
	if (b->off == b->len) {
		if (b->drained) {
			return MBEDTLS_ERR_SSL_WANT_READ;
		}
		if (b->exact) {
			ssize_t n = recv(b->fd, buf, len, 0);
			if (n < 0) {
				if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
					b->drained = 1;
					return MBEDTLS_ERR_SSL_WANT_READ;
				}
				return MBEDTLS_ERR_NET_RECV_FAILED;
			}
			b->drained = (size_t)n < len;
			return (int)n;
		}
		ssize_t n = recv(b->fd, b->buf, b->cap, 0);
		if (n < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
				b->drained = 1;
				return MBEDTLS_ERR_SSL_WANT_READ;
			}
			return MBEDTLS_ERR_NET_RECV_FAILED;
		}
		if (n == 0) {
			return 0;
		}
		b->off = 0;
		b->len = (size_t)n;
		b->drained = (size_t)n < b->cap;
	}
	size_t k = b->len - b->off;
	if (k > len) {
		k = len;
	}
	memcpy(buf, b->buf + b->off, k);
	b->off += k;
	return (int)k;
}

static void vix_tls_bio_init(vix_bio *b, int fd, unsigned char *buf, size_t cap) {
	b->fd = fd;
	b->buf = buf;
	b->cap = cap;
	b->off = 0;
	b->len = 0;
	b->drained = 0;
	b->exact = 1;
}

static void vix_tls_bind_bio(mbedtls_ssl_context *ssl, vix_bio *b) {
	mbedtls_ssl_set_bio(ssl, b, vix_tls_bio_send, vix_tls_bio_recv, NULL);
}

static void vix_tls_bio_readable(vix_bio *b) {
	b->drained = 0;
}

static int vix_tls_bio_has_buffered(vix_bio *b) {
	return b->off < b->len;
}

// vix_tls_bio_set_buf installs the read-ahead buffer when the handshake finishes
// on mbedTLS. The exact-mode BIO does not touch buf, so a kTLS session never
// allocates one.
static void vix_tls_bio_set_buf(vix_bio *b, unsigned char *buf, size_t cap) {
	b->buf = buf;
	b->cap = cap;
	b->off = 0;
	b->len = 0;
	b->drained = 0;
	b->exact = 0;
}

// vix_tls_secrets receives the TLS 1.3 application traffic secrets as the
// handshake derives them.
typedef struct {
	unsigned char client[48];
	unsigned char server[48];
	size_t len;
	int have;
	int suite;
} vix_tls_secrets;

static void vix_tls_export(void *p, mbedtls_ssl_key_export_type type,
		const unsigned char *secret, size_t secret_len, const unsigned char client_random[32],
		const unsigned char server_random[32], mbedtls_tls_prf_types prf) {
	(void)client_random;
	(void)server_random;
	(void)prf;
	vix_tls_secrets *s = (vix_tls_secrets *)p;
	if (secret_len > sizeof(s->client)) {
		return;
	}
	if (type == MBEDTLS_SSL_KEY_EXPORT_TLS1_3_CLIENT_APPLICATION_TRAFFIC_SECRET) {
		memcpy(s->client, secret, secret_len);
		s->len = secret_len;
		s->have |= 1;
	} else if (type == MBEDTLS_SSL_KEY_EXPORT_TLS1_3_SERVER_APPLICATION_TRAFFIC_SECRET) {
		memcpy(s->server, secret, secret_len);
		s->len = secret_len;
		s->have |= 2;
	}
}

static void vix_tls_set_export(mbedtls_ssl_context *ssl, vix_tls_secrets *s) {
	vix_tls_wipe(s, sizeof(*s));
	mbedtls_ssl_set_export_keys_cb(ssl, vix_tls_export, s);
}

static void vix_tls_wipe_secrets(vix_tls_secrets *s) {
	vix_tls_wipe(s, sizeof(*s));
}

static int vix_tls_check_pending(mbedtls_ssl_context *ssl) {
	return mbedtls_ssl_check_pending(ssl);
}

static int vix_tls_version_is13(mbedtls_ssl_context *ssl) {
	return mbedtls_ssl_get_version_number(ssl) == MBEDTLS_SSL_VERSION_TLS1_3;
}

static void vix_tls_ssl_ctx_init(mbedtls_ssl_context *ssl) {
	mbedtls_ssl_init(ssl);
}

static int vix_tls_ssl_setup(mbedtls_ssl_context *ssl, vix_tls_config *c) {
	return mbedtls_ssl_setup(ssl, &c->conf);
}

static void vix_tls_ssl_free(mbedtls_ssl_context *ssl) {
	mbedtls_ssl_free(ssl);
}

static int vix_tls_ssl_handshake(mbedtls_ssl_context *ssl) {
	return mbedtls_ssl_handshake(ssl);
}

static int vix_tls_ssl_read(mbedtls_ssl_context *ssl, unsigned char *buf, size_t len) {
	return mbedtls_ssl_read(ssl, buf, len);
}

static int vix_tls_ssl_write(mbedtls_ssl_context *ssl, const unsigned char *buf, size_t len) {
	return mbedtls_ssl_write(ssl, buf, len);
}

static int vix_tls_ssl_close_notify(mbedtls_ssl_context *ssl) {
	return mbedtls_ssl_close_notify(ssl);
}

static int vix_tls_ssl_alpn_selected(mbedtls_ssl_context *ssl, char *buf, int cap) {
	const char *p = mbedtls_ssl_get_alpn_protocol(ssl);
	size_t len = 0;
	if (p == NULL || buf == NULL || cap <= 0) {
		return 0;
	}
	len = strlen(p);
	if ((int)len >= cap) {
		len = (size_t)(cap - 1);
	}
	memcpy(buf, p, len);
	buf[len] = 0;
	return (int)len;
}

static int vix_tls_ssl_in_ctr(mbedtls_ssl_context *ssl, unsigned char out[8]) {
	memcpy(out, ssl->MBEDTLS_PRIVATE(in_ctr), 8);
	return 0;
}

static int vix_tls_ssl_out_ctr(mbedtls_ssl_context *ssl, unsigned char out[8]) {
	memcpy(out, ssl->MBEDTLS_PRIVATE(cur_out_ctr), 8);
	return 0;
}

static int vix_tls_ssl_suite(mbedtls_ssl_context *ssl) {
	return mbedtls_ssl_get_ciphersuite_id_from_ssl(ssl);
}

#endif
