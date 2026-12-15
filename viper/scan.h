#ifndef VIPER_SCAN_H
#define VIPER_SCAN_H

// The request-head parser of the viper transport, in C because the head is scanned
// byte by byte on every request and a scan is where a byte costs a branch. The
// marker scan reads sixteen bytes at a time with SSE2 or NEON and falls back to a
// byte loop, so the same file serves x86-64, arm64 and anything else.
//
// The parser is incremental: `viper_head` carries where the last call stopped, so a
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
    int has_conn;   // a Connection header was read
    int close;      // the connection must not serve another request
    int body_at;    // offset of the first body byte
    int done;       // the blank line has been read
    int rc;         // the code of the last call, VIPER_COMPLETE and up
} viper_head;

enum {
    VIPER_NEED_MORE = 0,
    VIPER_COMPLETE = 1,
    // The reason a request was refused. `parse.v` maps each of them to a status, a
    // code and a message, so the values are mirrored there.
    VIPER_E_BARE_LF = -1,
    VIPER_E_EMPTY_REQUEST_LINE = -2,
    VIPER_E_NO_METHOD = -3,
    VIPER_E_NO_TARGET = -4,
    VIPER_E_VERSION = -5,
    VIPER_E_FOLDED_LINE = -6,
    VIPER_E_NO_NAME = -7,
    VIPER_E_SPACE_BEFORE_COLON = -8,
    VIPER_E_HEADER_COUNT = -9,
    VIPER_E_HEADER_SIZE = -10,
    VIPER_E_BODY_SIZE = -11,
    VIPER_E_LENGTH_EMPTY = -12,
    VIPER_E_LENGTH_NOT_NUMBER = -13,
    VIPER_E_LENGTH_DISAGREE = -14,
    VIPER_E_LENGTH_AND_CHUNKED = -15,
    VIPER_E_TRANSFER_CODING = -16,
};

// viper_ci_eq compares `n` bytes with a lower-case name, folding ASCII case.
static inline int viper_ci_eq(const unsigned char *p, const char *s, int n) {
    int i;
    for (i = 0; i < n; i++) {
        unsigned char c = p[i];
        if (c >= 'A' && c <= 'Z') c += 32;
        if (c != (unsigned char)s[i]) return 0;
    }
    return 1;
}

// viper_has_token reports whether a comma-separated header value names `token`,
// ignoring case and the whitespace around each element.
static inline int viper_has_token(const unsigned char *p, int n, const char *token, int tlen) {
    int at = 0;
    while (at <= n) {
        int end = at;
        while (end < n && p[end] != ',') end++;
        int start = at, stop = end;
        while (start < stop && (p[start] == ' ' || p[start] == '\t')) start++;
        while (stop > start && (p[stop - 1] == ' ' || p[stop - 1] == '\t')) stop--;
        if (stop - start == tlen && viper_ci_eq(p + start, token, tlen)) return 1;
        if (end >= n) return 0;
        at = end + 1;
    }
    return 0;
}

// viper_only_chunked_coding reports whether the value names exactly `chunked`.
// This transport does not decode any other transfer coding, so a value such as
// `gzip, chunked` must be refused instead of handing the gzip bytes to the
// handler as the body.
static inline int viper_only_chunked_coding(const unsigned char *p, int n) {
    int start = 0, stop = n;
    while (start < stop && (p[start] == ' ' || p[start] == '\t')) start++;
    while (stop > start && (p[stop - 1] == ' ' || p[stop - 1] == '\t')) stop--;
    return stop - start == 7 && viper_ci_eq(p + start, "chunked", 7);
}

// viper_request_line reads `method SP request-target SP HTTP-version` at
// `[start, end)`. It runs once per request, so it is not inlined.
static int viper_request_line(const unsigned char *buf, int start, int end, viper_head *h) {
    int i;
    int sp1 = start;
    while (sp1 < end && buf[sp1] != ' ') sp1++;
    if (sp1 == start || sp1 == end) return VIPER_E_NO_METHOD;
    int sp2 = sp1 + 1;
    while (sp2 < end && buf[sp2] != ' ') sp2++;
    if (sp2 == sp1 + 1 || sp2 == end) return VIPER_E_NO_TARGET;
    int vlen = end - sp2 - 1;
    const unsigned char *v = buf + sp2 + 1;
    if (vlen == 8 && memcmp(v, "HTTP/1.1", 8) == 0) {
        h->keep_alive = 1;
    } else if (vlen == 8 && memcmp(v, "HTTP/1.0", 8) == 0) {
        h->keep_alive = 0;
    } else {
        return VIPER_E_VERSION;
    }
    h->method_at = start;
    h->method_len = sp1 - start;
    h->target_at = sp1 + 1;
    h->target_len = sp2 - sp1 - 1;
    int q = -1;
    for (i = h->target_at; i < h->target_at + h->target_len; i++) {
        if (buf[i] == '?') {
            q = i;
            break;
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

// viper_framing_header reads one of the three headers the transport itself reads:
// `Content-Length`, `Transfer-Encoding` and `Connection`. It runs at most a few
// times per request, so it is not inlined.
static int viper_framing_header(const unsigned char *buf, int start, int end, int colon,
                                viper_head *h, long long max_body) {
    int i;
    int nlen = colon - start;
    if (nlen == 14 && viper_ci_eq(buf + start, "content-length", 14)) {
        int vs = colon + 1, ve = end;
        while (vs < ve && (buf[vs] == ' ' || buf[vs] == '\t')) vs++;
        while (ve > vs && (buf[ve - 1] == ' ' || buf[ve - 1] == '\t')) ve--;
        if (vs == ve) return VIPER_E_LENGTH_EMPTY;
        long long n = 0;
        for (i = vs; i < ve; i++) {
            if (buf[i] < '0' || buf[i] > '9') return VIPER_E_LENGTH_NOT_NUMBER;
            long long digit = buf[i] - '0';
            if (n > ((1LL << 62) - digit) / 10) return VIPER_E_BODY_SIZE;
            n = n * 10 + digit;
        }
        if (h->length >= 0 && h->length != n) return VIPER_E_LENGTH_DISAGREE;
        h->length = n;
        if (n > max_body) return VIPER_E_BODY_SIZE;
    } else if (nlen == 17 && viper_ci_eq(buf + start, "transfer-encoding", 17)) {
        if (h->chunked || !viper_only_chunked_coding(buf + colon + 1, end - colon - 1)) {
            return VIPER_E_TRANSFER_CODING;
        }
        h->chunked = 1;
    } else if (nlen == 10 && viper_ci_eq(buf + start, "connection", 10)) {
        h->has_conn = 1;
        // `Connection` is a list-valued field: repeated lines are combined, so
        // a token in any line counts and `close` wins over `keep-alive`.
        if (viper_has_token(buf + colon + 1, end - colon - 1, "close", 5)) {
            h->close = 1;
        }
        if (viper_has_token(buf + colon + 1, end - colon - 1, "keep-alive", 10)) {
            h->keep_alive = 1;
        }
    }
    return 0;
}

// viper_head_scan reads the lines the buffer holds. It returns VIPER_COMPLETE when
// the head ended, VIPER_NEED_MORE when the caller must read more, and a negative
// reason for a request it refuses.
//
// One pass over sixteen bytes at a time collects the markers of a block — the
// newlines that end a line and the colons that split a name — and a second loop
// over the same block reads them, so the line logic exists once and its state stays
// in registers.
static inline int viper_head_scan(const unsigned char *buf, int len, viper_head *h,
                                  int max_header_count, int max_header_size, long long max_body) {
    if (h->done) return VIPER_COMPLETE;
    int i = h->scanned, line = h->line, colon = h->colon, count = h->count;
    int rc = 0, k, npos, pos[16];
#if defined(__SSE2__)
    const __m128i nl = _mm_set1_epi8('\n');
    const __m128i cl = _mm_set1_epi8(':');
#elif defined(__ARM_NEON)
    const uint8x16_t nl = vdupq_n_u8('\n');
    const uint8x16_t cl = vdupq_n_u8(':');
    const uint64_t high = UINT64_C(0x8080808080808080);
#endif
    while (i < len) {
        npos = 0;
        int block = 0;
#if defined(__SSE2__)
        if (i + 16 <= len) {
            block = 1;
            __m128i v = _mm_loadu_si128((const __m128i *)(buf + i));
            unsigned m = (unsigned)_mm_movemask_epi8(
                _mm_or_si128(_mm_cmpeq_epi8(v, nl), _mm_cmpeq_epi8(v, cl)));
            while (m) {
                pos[npos++] = i + __builtin_ctz(m);
                m &= m - 1;
            }
            i += 16;
        }
#elif defined(__ARM_NEON)
        if (i + 16 <= len) {
            block = 1;
            uint8x16_t v = vld1q_u8(buf + i);
            uint8x16_t eq = vorrq_u8(vceqq_u8(v, nl), vceqq_u8(v, cl));
            uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 0) & high;
            uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 1) & high;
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
            if (b == ':' || b == '\n') pos[npos++] = i;
            i++;
        }
        for (k = 0; k < npos; k++) {
            int at = pos[k];
            if (buf[at] == ':') {
                if (colon < 0) colon = at;
                continue;
            }
            if (at == line || buf[at - 1] != '\r') {
                rc = VIPER_E_BARE_LF;
                goto out;
            }
            int end = at - 1;
            if (end == line) {
                // The blank line: the head ends here, and the checks that need the
                // whole head run now, before a byte of the body is read.
                if (!h->first) {
                    rc = VIPER_E_EMPTY_REQUEST_LINE;
                    goto out;
                }
                if (h->chunked && h->length >= 0) {
                    rc = VIPER_E_LENGTH_AND_CHUNKED;
                    goto out;
                }
                if (!h->keep_alive) h->close = 1;
                h->body_at = at + 1;
                h->done = 1;
                rc = VIPER_COMPLETE;
                goto out;
            }
            if (!h->first) {
                rc = viper_request_line(buf, line, end, h);
                if (rc != 0) goto out;
                line = at + 1;
                colon = -1;
                continue;
            }
            // A line that starts with whitespace is a folded line, and a name that
            // ends before a space is a name a proxy may read as another header.
            if (buf[line] == ' ' || buf[line] == '\t') {
                rc = VIPER_E_FOLDED_LINE;
                goto out;
            }
            if (colon <= line || colon >= end) {
                rc = VIPER_E_NO_NAME;
                goto out;
            }
            if (colon - 1 > line && (buf[colon - 1] == ' ' || buf[colon - 1] == '\t')) {
                rc = VIPER_E_SPACE_BEFORE_COLON;
                goto out;
            }
            count++;
            if (count > max_header_count) {
                rc = VIPER_E_HEADER_COUNT;
                goto out;
            }
            int nlen = colon - line;
            if (nlen == 14 || nlen == 17 || nlen == 10) {
                rc = viper_framing_header(buf, line, end, colon, h, max_body);
                if (rc != 0) goto out;
            }
            line = at + 1;
            colon = -1;
        }
    }
    h->scanned = i;
    h->line = line;
    h->colon = colon;
    h->count = count;
    return VIPER_NEED_MORE;
out:
    if (rc == VIPER_COMPLETE && h->body_at - 2 - h->headers_at > max_header_size) {
        rc = VIPER_E_HEADER_SIZE;
    }
    h->scanned = i;
    h->line = line;
    h->colon = colon;
    h->count = count;
    return rc;
}

// viper_head_feed is the same scan with its state passed and returned by value: a
// caller that keeps the state in a struct of its own never hands the scanner a
// pointer to a field, which is what keeps the state on the stack.
static inline viper_head viper_head_feed(viper_head h, const unsigned char *buf, int len,
                                         int max_header_count, int max_header_size, long long max_body) {
    h.rc = viper_head_scan(buf, len, &h, max_header_count, max_header_size, max_body);
    return h;
}

#endif
