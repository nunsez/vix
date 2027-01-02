#ifndef VIX_HTTP1_SCAN_H
#define VIX_HTTP1_SCAN_H

// The request-head parser of the http1 transport, in C because the head is scanned
// byte by byte on every request and a scan is where a byte costs a branch. The
// marker scan reads sixteen bytes at a time with SSE2 or NEON and falls back to a
// byte loop, so the same file serves x86-64, arm64 and anything else.
//
// The parser is incremental: `vix_http1_head` carries where the last call stopped, so a
// head that arrives in pieces is read once. Every malformed shape returns a
// negative reason, and the caller turns it into a response.
//
// A line costs a length and a branch: the request line and the three headers the
// transport itself reads are the only ones parsed, and they live in functions of
// their own so the loop stays small enough to keep its state in registers.

#include <stdint.h>
#include <string.h>

#if defined(__SSE2__)
#include <emmintrin.h>
#elif defined(__ARM_NEON)
#include <arm_neon.h>
#endif

typedef struct {
    int scanned;    // bytes scanned so far
    int line;       // offset of the first byte of the line being read
    int colon;      // offset of the colon of that line, -1 when none
    int first;      // the request line has been read
    int headers_at; // offset of the first header line
    int count;      // header lines read
    int method_at, method_len;
    int target_at, target_len;
    int query_at, query_len; // query_len is -1 when the target has no query
    long long length;        // Content-Length, -1 when the head declares none
    int chunked;
    int keep_alive; // the version keeps the connection unless a header closes it
    int flags;      // version, Host, absolute-form and Expect bits
    int close;      // the connection must not serve another request
    int body_at;    // offset of the first body byte
    int done;       // the blank line has been read
    int rc;         // the code of the last call, VIX_HTTP1_COMPLETE and up
} vix_http1_head;

#define VIX_HTTP1_F_HTTP11 1
#define VIX_HTTP1_F_HOST 2
#define VIX_HTTP1_F_ABSOLUTE 4
#define VIX_HTTP1_F_EXPECT_CONTINUE 8

enum {
    VIX_HTTP1_NEED_MORE = 0,
    VIX_HTTP1_COMPLETE = 1,
    // The reason a request was refused. `parse.v` maps each of them to a status, a
    // code and a message, so the values are mirrored there.
    VIX_HTTP1_E_BARE_LF = -1,
    VIX_HTTP1_E_EMPTY_REQUEST_LINE = -2,
    VIX_HTTP1_E_NO_METHOD = -3,
    VIX_HTTP1_E_NO_TARGET = -4,
    VIX_HTTP1_E_VERSION = -5,
    VIX_HTTP1_E_FOLDED_LINE = -6,
    VIX_HTTP1_E_NO_NAME = -7,
    VIX_HTTP1_E_SPACE_BEFORE_COLON = -8,
    VIX_HTTP1_E_HEADER_COUNT = -9,
    VIX_HTTP1_E_HEADER_SIZE = -10,
    VIX_HTTP1_E_BODY_SIZE = -11,
    VIX_HTTP1_E_LENGTH_EMPTY = -12,
    VIX_HTTP1_E_LENGTH_NOT_NUMBER = -13,
    VIX_HTTP1_E_LENGTH_DISAGREE = -14,
    VIX_HTTP1_E_LENGTH_AND_CHUNKED = -15,
    VIX_HTTP1_E_TRANSFER_CODING = -16,
    VIX_HTTP1_E_MISSING_HOST = -17,
    VIX_HTTP1_E_HOST_COUNT = -18,
    VIX_HTTP1_E_HOST_VALUE = -19,
    VIX_HTTP1_E_CONTROL = -20,
    VIX_HTTP1_E_TARGET = -21,
};

// vix_http1_ci_eq compares `n` bytes with a lower-case name, folding ASCII case.
static inline int vix_http1_ci_eq(const unsigned char *p, const char *s, int n) {
    int i;
    for (i = 0; i < n; i++) {
        unsigned char c = p[i];
        if (c >= 'A' && c <= 'Z') c += 32;
        if (c != (unsigned char)s[i]) return 0;
    }
    return 1;
}

static inline uint32_t vix_http1_load32(const unsigned char *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static inline uint64_t vix_http1_load64(const unsigned char *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

#define VIX_HTTP1_LOW32 UINT32_C(0x20202020)
#define VIX_HTTP1_LOW64 UINT64_C(0x2020202020202020)

// vix_http1_has_token reports whether a comma-separated header value names `token`,
// ignoring case and the whitespace around each element.
static inline int vix_http1_has_token(const unsigned char *p, int n, const char *token, int tlen) {
    int at = 0;
    while (at <= n) {
        int end = at;
        while (end < n && p[end] != ',') end++;
        int start = at, stop = end;
        while (start < stop && (p[start] == ' ' || p[start] == '\t')) start++;
        while (stop > start && (p[stop - 1] == ' ' || p[stop - 1] == '\t')) stop--;
        if (stop - start == tlen && vix_http1_ci_eq(p + start, token, tlen)) return 1;
        if (end >= n) return 0;
        at = end + 1;
    }
    return 0;
}

// vix_http1_only_chunked_coding reports whether the value names exactly `chunked`.
// This transport does not decode any other transfer coding, so a value such as
// `gzip, chunked` must be refused instead of handing the gzip bytes to the
// handler as the body.
static inline int vix_http1_only_chunked_coding(const unsigned char *p, int n) {
    int start = 0, stop = n;
    while (start < stop && (p[start] == ' ' || p[start] == '\t')) start++;
    while (stop > start && (p[stop - 1] == ' ' || p[stop - 1] == '\t')) stop--;
    return stop - start == 7 && vix_http1_ci_eq(p + start, "chunked", 7);
}

// vix_http1_tchar_ok marks the bytes of an RFC 9110 token, so a method cannot carry
// a control byte or a separator that a proxy might split on.
static const unsigned char vix_http1_tchar_ok[256] = {
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 0, 1, 1, 1, 1, 1, 0, 0, 1, 1, 0, 1, 1, 0,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 1, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
};

static const unsigned char vix_http1_host_bad[256] = {
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 1,
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0,
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
};

// vix_http1_host_ok reports whether the Host field value `[vs, ve)` is non-empty and
// contains no whitespace, control, non-ASCII, userinfo, path, query, fragment or
// list comma. A 16-byte vector pass handles ordinary hosts; the scalar table is
// the short-value and non-vector fallback.
static inline
#if defined(__GNUC__) || defined(__clang__)
__attribute__((always_inline))
#endif
int vix_http1_host_ok(const unsigned char *buf, int vs, int ve) {
    if (vs >= ve) return 0;
    int at = vs;
#if defined(__SSE2__) || defined(__ARM_NEON)
    if (ve >= 16) {
#if defined(__SSE2__)
        const __m128i low = _mm_set1_epi8(0x20);
        const __m128i high = _mm_set1_epi8(0x7f);
        const __m128i zero = _mm_setzero_si128();
        const __m128i c_at = _mm_set1_epi8('@');
        const __m128i c_hash = _mm_set1_epi8('#');
        const __m128i c_comma = _mm_set1_epi8(',');
        const __m128i c_slash = _mm_set1_epi8('/');
        const __m128i c_q = _mm_set1_epi8('?');
#elif defined(__ARM_NEON)
        const uint8x16_t low = vdupq_n_u8(0x20);
        const uint8x16_t high = vdupq_n_u8(0x7f);
        const uint8x16_t c_at = vdupq_n_u8('@');
        const uint8x16_t c_hash = vdupq_n_u8('#');
        const uint8x16_t c_comma = vdupq_n_u8(',');
        const uint8x16_t c_slash = vdupq_n_u8('/');
        const uint8x16_t c_q = vdupq_n_u8('?');
        const uint64_t top = UINT64_C(0x8080808080808080);
#endif
        while (at + 16 <= ve) {
#if defined(__SSE2__)
            __m128i v = _mm_loadu_si128((const __m128i *)(buf + at));
            __m128i m = _mm_cmpeq_epi8(_mm_min_epu8(v, low), v);
            m = _mm_or_si128(m, _mm_cmpeq_epi8(_mm_max_epu8(v, high), v));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_at));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_hash));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_comma));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_slash));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_q));
            if (_mm_movemask_epi8(m) != 0) return 0;
#elif defined(__ARM_NEON)
            uint8x16_t v = vld1q_u8(buf + at);
            uint8x16_t m = vcltq_u8(v, low);
            m = vorrq_u8(m, vcgeq_u8(v, high));
            m = vorrq_u8(m, vceqq_u8(v, c_at));
            m = vorrq_u8(m, vceqq_u8(v, c_hash));
            m = vorrq_u8(m, vceqq_u8(v, c_comma));
            m = vorrq_u8(m, vceqq_u8(v, c_slash));
            m = vorrq_u8(m, vceqq_u8(v, c_q));
            uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(m), 0) & top;
            uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(m), 1) & top;
            if ((lo | hi) != 0) return 0;
#endif
            at += 16;
        }
        if (at < ve) {
            int start = ve - 16;
            unsigned keep = (unsigned)(0xffffu << (16 - (ve - at))) & 0xffffu;
#if defined(__SSE2__)
            __m128i v = _mm_loadu_si128((const __m128i *)(buf + start));
            __m128i m = _mm_cmpeq_epi8(_mm_min_epu8(v, low), v);
            m = _mm_or_si128(m, _mm_cmpeq_epi8(_mm_max_epu8(v, high), v));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_at));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_hash));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_comma));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_slash));
            m = _mm_or_si128(m, _mm_cmpeq_epi8(v, c_q));
            if (((unsigned)_mm_movemask_epi8(m) & keep) != 0) return 0;
#elif defined(__ARM_NEON)
            uint8x16_t v = vld1q_u8(buf + start);
            uint8x16_t m = vcltq_u8(v, low);
            m = vorrq_u8(m, vcgeq_u8(v, high));
            m = vorrq_u8(m, vceqq_u8(v, c_at));
            m = vorrq_u8(m, vceqq_u8(v, c_hash));
            m = vorrq_u8(m, vceqq_u8(v, c_comma));
            m = vorrq_u8(m, vceqq_u8(v, c_slash));
            m = vorrq_u8(m, vceqq_u8(v, c_q));
            uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(m), 0) & top;
            uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(m), 1) & top;
            if ((lo | hi) != 0) {
                unsigned mask = 0;
                while (lo) {
                    mask |= 1u << (__builtin_ctzll(lo) >> 3);
                    lo &= lo - 1;
                }
                while (hi) {
                    mask |= 1u << (8 + (__builtin_ctzll(hi) >> 3));
                    hi &= hi - 1;
                }
                if ((mask & keep) != 0) return 0;
            }
#endif
            return 1;
        }
        return 1;
    }
#endif
    for (int j = vs; j < ve; j++) {
        if (vix_http1_host_bad[buf[j]]) return 0;
    }
    return 1;
}

// vix_http1_request_line reads `method SP request-target SP HTTP-version` at
// `[start, end)`. It runs once per request and validates the method as a token,
// the target as visible ASCII and the version as HTTP/1.0 or HTTP/1.1.
static inline
#if defined(__GNUC__) || defined(__clang__)
__attribute__((always_inline))
#endif
int vix_http1_request_line(const unsigned char *buf, int start, int end, vix_http1_head *h) {
    int i;
    int sp1 = start;
    while (sp1 < end && buf[sp1] != ' ') sp1++;
    if (sp1 == start || sp1 == end) return VIX_HTTP1_E_NO_METHOD;
    int mlen = sp1 - start;
    int known_method = 0;
    if (mlen == 3) {
        uint32_t m = vix_http1_load32(buf + start); // includes the trailing SP
        known_method = m == UINT32_C(0x20544547) || m == UINT32_C(0x20545550);
    } else if (mlen == 4) {
        uint32_t m = vix_http1_load32(buf + start);
        known_method = m == UINT32_C(0x54534f50) || m == UINT32_C(0x44414548);
    }
    if (!known_method) {
        for (i = start; i < sp1; i++) {
            if (!vix_http1_tchar_ok[buf[i]]) return VIX_HTTP1_E_NO_METHOD;
        }
    }
    int sp2 = sp1 + 1;
    int q = -1;
    while (sp2 < end && buf[sp2] != ' ') {
        unsigned char c = buf[sp2];
        if (c < 0x21 || c >= 0x7f) return VIX_HTTP1_E_TARGET;
        if (c == '?' && q < 0) q = sp2;
        sp2++;
    }
    if (sp2 == sp1 + 1 || sp2 == end) return VIX_HTTP1_E_NO_TARGET;
    int vlen = end - sp2 - 1;
    const unsigned char *v = buf + sp2 + 1;
    if (vlen == 8 && vix_http1_load64(v) == UINT64_C(0x312e312f50545448)) {
        h->keep_alive = 1;
        h->flags |= VIX_HTTP1_F_HTTP11;
    } else if (vlen == 8 && vix_http1_load64(v) == UINT64_C(0x302e312f50545448)) {
        h->keep_alive = 0;
    } else {
        return VIX_HTTP1_E_VERSION;
    }
    int ta = sp1 + 1;
    int tl = sp2 - ta;
    h->method_at = start;
    h->method_len = sp1 - start;
    h->target_at = ta;
    h->target_len = tl;
    if (buf[ta] != '/' && tl >= 7) {
        int scheme = 0;
        if (vix_http1_ci_eq(buf + ta, "http://", 7)) {
            scheme = 7;
        } else if (tl >= 8 && vix_http1_ci_eq(buf + ta, "https://", 8)) {
            scheme = 8;
        }
        if (scheme > 0) {
            h->flags |= VIX_HTTP1_F_ABSOLUTE;
            int auth = ta + scheme;
            int p = auth;
            while (p < ta + tl && buf[p] != '/' && buf[p] != '?') p++;
            if (p == auth) return VIX_HTTP1_E_TARGET;
            if (p < ta + tl) {
                h->target_at = p;
                h->target_len = ta + tl - p;
            } else {
                h->target_at = ta + tl;
                h->target_len = 0;
            }
            if (q < h->target_at) q = -1;
        }
    }
    if (q < 0) {
        h->query_at = h->target_at + h->target_len;
        h->query_len = -1;
    } else {
        h->query_at = q + 1;
        h->query_len = h->target_at + h->target_len - q - 1;
        h->target_len = q - h->target_at;
    }
    h->first = 1;
    h->headers_at = end + 2;
    return 0;
}

// vix_http1_known_header classifies the headers the transport itself reads, using
// one length switch and 32/64-bit case-folded loads instead of a per-byte loop.
// 1 Host, 2 Content-Length, 3 Transfer-Encoding, 4 Connection, 5 Expect.
static inline
#if defined(__GNUC__) || defined(__clang__)
__attribute__((always_inline))
#endif
int vix_http1_known_header(const unsigned char *p, int nlen) {
    switch (nlen) {
    case 4:
        if ((vix_http1_load32(p) | VIX_HTTP1_LOW32) == UINT32_C(0x74736f68)) return 1;
        break;
    case 6:
        if ((vix_http1_load32(p) | VIX_HTTP1_LOW32) == UINT32_C(0x65707865)
            && (p[4] | 0x20) == 'c' && (p[5] | 0x20) == 't') return 5;
        break;
    case 10:
        if ((vix_http1_load64(p) | VIX_HTTP1_LOW64) == UINT64_C(0x697463656e6e6f63)
            && (p[8] | 0x20) == 'o' && (p[9] | 0x20) == 'n') return 4;
        break;
    case 14:
        if ((vix_http1_load64(p) | VIX_HTTP1_LOW64) == UINT64_C(0x2d746e65746e6f63)
            && (vix_http1_load64(p + 6) | VIX_HTTP1_LOW64) == UINT64_C(0x6874676e656c2d74)) return 2;
        break;
    case 17:
        if ((vix_http1_load64(p) | VIX_HTTP1_LOW64) == UINT64_C(0x726566736e617274)
            && (vix_http1_load64(p + 8) | VIX_HTTP1_LOW64) == UINT64_C(0x6e69646f636e652d)
            && (p[16] | 0x20) == 'g') return 3;
        break;
    default:
        break;
    }
    return 0;
}

// vix_http1_framing_header reads one of the three headers the transport itself reads:
// `Content-Length`, `Transfer-Encoding` and `Connection`. It runs at most a few
// times per request, so it is not inlined.
static int vix_http1_framing_header(const unsigned char *buf, int kind, int end, int colon,
                                vix_http1_head *h, long long max_body) {
    int i;
    if (kind == 2) {
        int vs = colon + 1, ve = end;
        while (vs < ve && (buf[vs] == ' ' || buf[vs] == '\t')) vs++;
        while (ve > vs && (buf[ve - 1] == ' ' || buf[ve - 1] == '\t')) ve--;
        if (vs == ve) return VIX_HTTP1_E_LENGTH_EMPTY;
        long long n = 0;
        for (i = vs; i < ve; i++) {
            if (buf[i] < '0' || buf[i] > '9') return VIX_HTTP1_E_LENGTH_NOT_NUMBER;
            long long digit = buf[i] - '0';
            if (n > ((1LL << 62) - digit) / 10) return VIX_HTTP1_E_BODY_SIZE;
            n = n * 10 + digit;
        }
        if (h->length >= 0 && h->length != n) return VIX_HTTP1_E_LENGTH_DISAGREE;
        h->length = n;
        if (n > max_body) return VIX_HTTP1_E_BODY_SIZE;
    } else if (kind == 3) {
        if (h->chunked || !vix_http1_only_chunked_coding(buf + colon + 1, end - colon - 1)) {
            return VIX_HTTP1_E_TRANSFER_CODING;
        }
        h->chunked = 1;
    } else if (kind == 4) {
        // `Connection` is a list-valued field: repeated lines are combined, so
        // a token in any line counts and `close` wins over `keep-alive`.
        if (vix_http1_has_token(buf + colon + 1, end - colon - 1, "close", 5)) {
            h->close = 1;
        }
        if (vix_http1_has_token(buf + colon + 1, end - colon - 1, "keep-alive", 10)) {
            h->keep_alive = 1;
        }
    }
    return 0;
}

// vix_http1_head_scan reads the lines the buffer holds. It returns VIX_HTTP1_COMPLETE when
// the head ended, VIX_HTTP1_NEED_MORE when the caller must read more, and a negative
// reason for a request it refuses.
//
// One pass over sixteen bytes at a time collects the markers of a block — the
// newlines that end a line and the colons that split a name — and a second loop
// over the same block reads them, so the line logic exists once and its state stays
// in registers.
static inline int vix_http1_head_scan(const unsigned char *buf, int len, vix_http1_head *h,
                                  int max_header_count, int max_header_size, long long max_body) {
    if (h->done) return VIX_HTTP1_COMPLETE;
    int i = h->scanned, line = h->line, colon = h->colon, count = h->count;
    int rc = 0, k, npos, pos[16];
#if defined(__SSE2__)
    const __m128i nl = _mm_set1_epi8('\n');
    const __m128i cl = _mm_set1_epi8(':');
    const __m128i cr = _mm_set1_epi8('\r');
    const __m128i zero = _mm_set1_epi8(0);
#elif defined(__ARM_NEON)
    const uint8x16_t nl = vdupq_n_u8('\n');
    const uint8x16_t cl = vdupq_n_u8(':');
    const uint8x16_t cr = vdupq_n_u8('\r');
    const uint8x16_t zero = vdupq_n_u8(0);
    const uint64_t high = UINT64_C(0x8080808080808080);
#endif
    if (!h->first) {
        // The request line is one line; only the newline marker is needed here.
        // Its target bytes get their own validation in `vix_http1_request_line`, and
        // the control-byte scan below starts at the first header line.
        int start = line;
        int j = i;
        int at = -1;
        while (j < len) {
#if defined(__SSE2__)
            if (j + 16 <= len) {
                __m128i v = _mm_loadu_si128((const __m128i *)(buf + j));
                unsigned m = (unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(v, nl));
                if (m) {
                    at = j + __builtin_ctz(m);
                    break;
                }
                j += 16;
                continue;
            }
#elif defined(__ARM_NEON)
            if (j + 16 <= len) {
                uint8x16_t v = vld1q_u8(buf + j);
                uint8x16_t eq = vceqq_u8(v, nl);
                uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 0) & high;
                uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 1) & high;
                if (lo) {
                    at = j + (__builtin_ctzll(lo) >> 3);
                    break;
                }
                if (hi) {
                    at = j + 8 + (__builtin_ctzll(hi) >> 3);
                    break;
                }
                j += 16;
                continue;
            }
#endif
            if (buf[j] == '\n') {
                at = j;
                break;
            }
            j++;
        }
        if (at < 0) {
            h->scanned = len;
            return VIX_HTTP1_NEED_MORE;
        }
        if (at == start || buf[at - 1] != '\r') {
            rc = VIX_HTTP1_E_BARE_LF;
            goto out;
        }
        int end = at - 1;
        if (end == start) {
            rc = VIX_HTTP1_E_EMPTY_REQUEST_LINE;
            goto out;
        }
        rc = vix_http1_request_line(buf, start, end, h);
        if (rc != 0) goto out;
        i = at + 1;
        line = i;
        colon = -1;
    }
    while (i < len) {
        npos = 0;
        int block = 0;
#if defined(__SSE2__)
        if (i + 17 <= len) {
            block = 1;
            __m128i v = _mm_loadu_si128((const __m128i *)(buf + i));
            __m128i next = _mm_loadu_si128((const __m128i *)(buf + i + 1));
            __m128i m_nl = _mm_cmpeq_epi8(v, nl);
            __m128i m_cl = _mm_cmpeq_epi8(v, cl);
            __m128i m_cr = _mm_cmpeq_epi8(v, cr);
            __m128i m_next_lf = _mm_cmpeq_epi8(next, nl);
            __m128i m_bad_cr = _mm_andnot_si128(m_next_lf, m_cr);
            __m128i m_nul = _mm_cmpeq_epi8(v, zero);
            unsigned m = (unsigned)_mm_movemask_epi8(
                _mm_or_si128(_mm_or_si128(_mm_or_si128(m_nl, m_cl), m_bad_cr), m_nul));
            while (m) {
                pos[npos++] = i + __builtin_ctz(m);
                m &= m - 1;
            }
            i += 16;
        }
#elif defined(__ARM_NEON)
        if (i + 17 <= len) {
            block = 1;
            uint8x16_t v = vld1q_u8(buf + i);
            uint8x16_t next = vld1q_u8(buf + i + 1);
            uint8x16_t m_nl = vceqq_u8(v, nl);
            uint8x16_t m_cl = vceqq_u8(v, cl);
            uint8x16_t m_cr = vceqq_u8(v, cr);
            uint8x16_t m_next_lf = vceqq_u8(next, nl);
            uint8x16_t m_bad_cr = vbicq_u8(m_cr, m_next_lf);
            uint8x16_t m_nul = vceqq_u8(v, zero);
            uint8x16_t m_ev = vorrq_u8(vorrq_u8(vorrq_u8(m_nl, m_cl), m_bad_cr), m_nul);
            uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(m_ev), 0) & high;
            uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(m_ev), 1) & high;
            while (lo) {
                pos[npos++] = i + (__builtin_ctzll(lo) >> 3);
                lo &= lo - 1;
            }
            while (hi) {
                pos[npos++] = i + 8 + (__builtin_ctzll(hi) >> 3);
                hi &= hi - 1;
            }
            i += 16;
        }
#endif
        if (!block) {
            // The tail is fewer than sixteen bytes, or a platform without a vector
            // scan: the bytes are read one at a time.
            unsigned char b = buf[i];
            if (b == ':' || b == '\n') {
                pos[npos++] = i;
            } else if (b == '\r') {
                if (i + 1 >= len) break;
                if (buf[i + 1] != '\n') {
                    rc = VIX_HTTP1_E_CONTROL;
                    goto out;
                }
            } else if (b == 0) {
                rc = VIX_HTTP1_E_CONTROL;
                goto out;
            }
            i++;
        }
        for (k = 0; k < npos; k++) {
            int at = pos[k];
            unsigned char b = buf[at];
            if (b == ':') {
                if (colon < 0) colon = at;
                continue;
            }
            if (b == '\n') {
                if (at == line || buf[at - 1] != '\r') {
                    rc = VIX_HTTP1_E_BARE_LF;
                    goto out;
                }
                int end = at - 1;
                if (end == line) {
                    // The blank line: the head ends here, and the checks that need the
                    // whole head run now, before a byte of the body is read.
                    if ((h->flags & VIX_HTTP1_F_HTTP11) && !(h->flags & VIX_HTTP1_F_HOST)
                        && !(h->flags & VIX_HTTP1_F_ABSOLUTE)) {
                        rc = VIX_HTTP1_E_MISSING_HOST;
                        goto out;
                    }
                    if (h->chunked && h->length >= 0) {
                        rc = VIX_HTTP1_E_LENGTH_AND_CHUNKED;
                        goto out;
                    }
                    if (!h->keep_alive) h->close = 1;
                    h->body_at = at + 1;
                    h->done = 1;
                    rc = VIX_HTTP1_COMPLETE;
                    goto out;
                }
                // A line that starts with whitespace is a folded line, and a name that
                // ends before a space is a name a proxy may read as another header.
                if (buf[line] == ' ' || buf[line] == '\t') {
                    rc = VIX_HTTP1_E_FOLDED_LINE;
                    goto out;
                }
                if (colon <= line || colon >= end) {
                    rc = VIX_HTTP1_E_NO_NAME;
                    goto out;
                }
                if (colon - 1 > line && (buf[colon - 1] == ' ' || buf[colon - 1] == '\t')) {
                    rc = VIX_HTTP1_E_SPACE_BEFORE_COLON;
                    goto out;
                }
                count++;
                if (count > max_header_count) {
                    rc = VIX_HTTP1_E_HEADER_COUNT;
                    goto out;
                }
                int kind = vix_http1_known_header(buf + line, colon - line);
                if (kind >= 2 && kind <= 4) {
                    rc = vix_http1_framing_header(buf, kind, end, colon, h, max_body);
                    if (rc != 0) goto out;
                } else if (kind == 1) {
                    if (h->flags & VIX_HTTP1_F_HOST) {
                        rc = VIX_HTTP1_E_HOST_COUNT;
                        goto out;
                    }
                    h->flags |= VIX_HTTP1_F_HOST;
                    // In absolute-form the authority of the target is the host, so the
                    // received Host field is ignored (RFC 9112 3.2.2).
                    if (!(h->flags & VIX_HTTP1_F_ABSOLUTE)) {
                        int vs = colon + 1, ve = end;
                        while (vs < ve && (buf[vs] == ' ' || buf[vs] == '\t')) vs++;
                        while (ve > vs && (buf[ve - 1] == ' ' || buf[ve - 1] == '\t')) ve--;
                        if (!vix_http1_host_ok(buf, vs, ve)) {
                            rc = VIX_HTTP1_E_HOST_VALUE;
                            goto out;
                        }
                        // The vector quick pass in vix_http1_host_ok only covers long
                        // values; the scalar allowlist is the final authority.
                        if (ve - vs >= 16) {
                            for (int j = vs; j < ve; j++) {
                                if (vix_http1_host_bad[buf[j]]) {
                                    rc = VIX_HTTP1_E_HOST_VALUE;
                                    goto out;
                                }
                            }
                        }
                    }
                } else if (kind == 5) {
                    int vs = colon + 1, ve = end;
                    while (vs < ve && (buf[vs] == ' ' || buf[vs] == '\t')) vs++;
                    while (ve > vs && (buf[ve - 1] == ' ' || buf[ve - 1] == '\t')) ve--;
                    if (ve - vs == 12 && vix_http1_ci_eq(buf + vs, "100-continue", 12)) {
                        h->flags |= VIX_HTTP1_F_EXPECT_CONTINUE;
                    }
                }
                line = at + 1;
                colon = -1;
                continue;
            }
            if (b == '\r') {
                if (at + 1 >= len) {
                    i = at;
                    h->scanned = i;
                    h->line = line;
                    h->colon = colon;
                    h->count = count;
                    return VIX_HTTP1_NEED_MORE;
                }
                if (buf[at + 1] != '\n') {
                    rc = VIX_HTTP1_E_CONTROL;
                    goto out;
                }
                continue;
            }
            rc = VIX_HTTP1_E_CONTROL;
            goto out;
        }
    }
    h->scanned = i;
    h->line = line;
    h->colon = colon;
    h->count = count;
    return VIX_HTTP1_NEED_MORE;
out:
    if (rc == VIX_HTTP1_COMPLETE && h->body_at - 2 - h->headers_at > max_header_size) {
        rc = VIX_HTTP1_E_HEADER_SIZE;
    }
    h->scanned = i;
    h->line = line;
    h->colon = colon;
    h->count = count;
    return rc;
}

// vix_http1_head_feed is the same scan with its state passed and returned by value: a
// caller that keeps the state in a struct of its own never hands the scanner a
// pointer to a field, which is what keeps the state on the stack.
static inline vix_http1_head vix_http1_head_feed(vix_http1_head h, const unsigned char *buf, int len,
                                         int max_header_count, int max_header_size, long long max_body) {
    h.rc = vix_http1_head_scan(buf, len, &h, max_header_count, max_header_size, max_body);
    return h;
}

#endif
