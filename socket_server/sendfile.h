// vix_socket_server_sendfile copies a file to a socket with the kernel's copy primitive where
// the platform has one. It returns the number of bytes sent, which may be less than
// `len` when the socket took a part and then stopped, or -1 when the platform has
// no primitive at all: the caller then copies the file itself. A hard error after a
// partial copy returns the bytes already sent, so the caller resumes where the
// kernel stopped instead of sending a prefix twice.
//
// The offset is the file's and not the descriptor's: nothing here positions the
// file, so several responses can read the same file at different offsets.
#ifndef VIX_SOCKET_SERVER_SENDFILE_H
#define VIX_SOCKET_SERVER_SENDFILE_H

#ifdef __APPLE__

#include <errno.h>
#include <sys/socket.h>
#include <sys/types.h>

static inline long long vix_socket_server_sendfile(int out_fd, int in_fd, long long offset, long long len) {
	long long at = offset;
	long long sent = 0;
	while (sent < len) {
		off_t chunk = len - sent;
		if (sendfile(in_fd, out_fd, at, &chunk, NULL, 0) != 0 && chunk <= 0) {
			if (errno == EINTR) {
				continue;
			}
			return sent;
		}
		if (chunk <= 0) {
			return sent;
		}
		at += chunk;
		sent += chunk;
	}
	return sent;
}

#elif defined(__linux__)

#include <errno.h>
#include <sys/sendfile.h>
#include <sys/types.h>

static inline long long vix_socket_server_sendfile(int out_fd, int in_fd, long long offset, long long len) {
	off_t at = (off_t)offset;
	long long sent = 0;
	while (sent < len) {
		ssize_t n = sendfile(out_fd, in_fd, &at, (size_t)(len - sent));
		if (n > 0) {
			sent += n;
			continue;
		}
		if (n < 0 && errno == EINTR) {
			continue;
		}
		return sent;
	}
	return sent;
}

#else

static inline long long vix_socket_server_sendfile(int out_fd, int in_fd, long long offset, long long len) {
	(void)out_fd;
	(void)in_fd;
	(void)offset;
	(void)len;
	return -1;
}

#endif

#endif
