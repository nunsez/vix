// vix_socket_server_tls_poll.h: portable descriptor wait shared by the TLS backends.
#ifndef VIX_SOCKET_SERVER_TLS_POLL_H
#define VIX_SOCKET_SERVER_TLS_POLL_H

#include <errno.h>
#include <poll.h>

// vix_tls_poll waits for a descriptor: 1 ready, 0 timeout, -1 error.
static int vix_tls_poll(int fd, int write, int timeout_ms) {
	struct pollfd p;
	p.fd = fd;
	p.events = write ? POLLOUT : POLLIN;
	p.revents = 0;
	int r = poll(&p, 1, timeout_ms);
	if (r < 0) {
		return errno == EINTR ? 0 : -1;
	}
	if (r == 0) {
		return 0;
	}
	return 1;
}

#endif
