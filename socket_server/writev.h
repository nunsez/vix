// vix_socket_server_writev.h: send a response head and its borrowed body with one
// scatter-gather call, so an in-memory response is not copied into the output
// buffer when the socket takes it whole.
#ifndef VIX_SOCKET_SERVER_WRITEV_H
#define VIX_SOCKET_SERVER_WRITEV_H

#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>

static inline long vix_socket_server_send_parts(int fd, const void *head, size_t head_len, const void *body, size_t body_len) {
	struct iovec iov[2];
	int n = 0;
	if (head_len > 0) {
		iov[n].iov_base = (void *)head;
		iov[n].iov_len = head_len;
		n++;
	}
	if (body_len > 0) {
		iov[n].iov_base = (void *)body;
		iov[n].iov_len = body_len;
		n++;
	}
	if (n == 0) {
		return 0;
	}
	struct msghdr msg;
	memset(&msg, 0, sizeof(msg));
	msg.msg_iov = iov;
	msg.msg_iovlen = n;
	return sendmsg(fd, &msg, MSG_NOSIGNAL);
}
#endif
