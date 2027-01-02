// vix_socket_server_listen.h is the socket setup of the socket transport. On Linux each worker
// binds its own SO_REUSEPORT listener and accepts from its loop, so the kernel
// spreads connections across loops with no accept thread; on a platform whose
// SO_REUSEPORT does not balance (macOS) the server keeps one listener for its
// fallback accept loop. The accepted socket is returned non-blocking,
// close-on-exec and with TCP_NODELAY already set; the peer address is formatted
// by the same accept call, so no getpeername syscall runs per connection.
#ifndef VIX_SOCKET_SERVER_LISTEN_H
#define VIX_SOCKET_SERVER_LISTEN_H

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

static int vix_socket_server_set_cloexec(int fd) {
	int flags = fcntl(fd, F_GETFD, 0);
	if (flags < 0) {
		return -1;
	}
	return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static int vix_socket_server_set_nonblocking(int fd) {
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags < 0) {
		return -1;
	}
	return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int vix_socket_server_set_blocking(int fd) {
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags < 0) {
		return -1;
	}
	return fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
}

static void vix_socket_server_write_error(char *err, int err_cap, const char *what, int code) {
	if (err == NULL || err_cap <= 0) {
		return;
	}
	snprintf(err, (size_t)err_cap, "%s: %s", what, strerror(code));
}

// vix_socket_server_listen binds one listening socket. `host` may be empty for the IPv4
// wildcard, an IPv4/IPv6 literal, or a name; `reuse_port` adds SO_REUSEPORT
// before bind so every worker can bind the same address. On success the
// descriptor is returned and `addr` holds the bound address (`ip:port` or
// `[ip]:port`), matching the shape `net.Addr.str()` renders. On failure -1 is
// returned and `err` explains why.
static int vix_socket_server_listen(const char *host, int port, int backlog, int reuse_port, char *addr, int addr_cap, char *err, int err_cap) {
	struct addrinfo hints;
	struct addrinfo *res = NULL;
	struct addrinfo *rp = NULL;
	char service[16];
	char node[256];
	int family = AF_INET;
	const char *bind_host = host;
	int gai = 0;
	int fd = -1;
	int last_error = 0;

	if (err != NULL && err_cap > 0) {
		err[0] = 0;
	}
	if (addr != NULL && addr_cap > 0) {
		addr[0] = 0;
	}
	if (bind_host == NULL || bind_host[0] == 0) {
		bind_host = "0.0.0.0";
	} else if (strchr(bind_host, ':') != NULL) {
		family = AF_INET6;
	}
	if (strlen(bind_host) >= sizeof(node)) {
		vix_socket_server_write_error(err, err_cap, "listen address is too long", EINVAL);
		return -1;
	}
	strcpy(node, bind_host);
	snprintf(service, sizeof(service), "%d", port);

	memset(&hints, 0, sizeof(hints));
	hints.ai_family = family;
	hints.ai_socktype = SOCK_STREAM;
	hints.ai_protocol = IPPROTO_TCP;
	hints.ai_flags = AI_PASSIVE;
	gai = getaddrinfo(node, service, &hints, &res);
	if (gai != 0) {
		if (err != NULL && err_cap > 0) {
			snprintf(err, (size_t)err_cap, "cannot resolve %s: %s", node, gai_strerror(gai));
		}
		return -1;
	}
	for (rp = res; rp != NULL; rp = rp->ai_next) {
		int one = 1;
		int candidate = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
		if (candidate < 0) {
			last_error = errno;
			continue;
		}
		if (vix_socket_server_set_cloexec(candidate) != 0 || vix_socket_server_set_nonblocking(candidate) != 0) {
			last_error = errno;
			close(candidate);
			continue;
		}
		if (setsockopt(candidate, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) != 0) {
			last_error = errno;
			close(candidate);
			continue;
		}
		if (reuse_port != 0) {
			if (setsockopt(candidate, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one)) != 0) {
				last_error = errno;
				close(candidate);
				continue;
			}
		}
		if (rp->ai_family == AF_INET6) {
			int off = 0;
			// Match net.listen_tcp's dual-stack default; a kernel without the
			// option still binds, and the error is not fatal.
			(void)setsockopt(candidate, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
		}
		if (bind(candidate, rp->ai_addr, rp->ai_addrlen) != 0) {
			last_error = errno;
			close(candidate);
			continue;
		}
		if (listen(candidate, backlog) != 0) {
			last_error = errno;
			close(candidate);
			continue;
		}
		fd = candidate;
		break;
	}
	freeaddrinfo(res);
	if (fd < 0) {
		vix_socket_server_write_error(err, err_cap, "cannot listen on the address", last_error != 0 ? last_error : EINVAL);
		return -1;
	}
	if (addr != NULL && addr_cap > 0) {
		struct sockaddr_storage bound;
		socklen_t bound_len = sizeof(bound);
		char ip[INET6_ADDRSTRLEN];
		memset(&bound, 0, sizeof(bound));
		if (getsockname(fd, (struct sockaddr *)&bound, &bound_len) == 0) {
			if (bound.ss_family == AF_INET) {
				struct sockaddr_in *in = (struct sockaddr_in *)&bound;
				if (inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip)) != NULL) {
					snprintf(addr, (size_t)addr_cap, "%s:%u", ip, (unsigned)ntohs(in->sin_port));
				}
			} else if (bound.ss_family == AF_INET6) {
				struct sockaddr_in6 *in6 = (struct sockaddr_in6 *)&bound;
				if (inet_ntop(AF_INET6, &in6->sin6_addr, ip, sizeof(ip)) != NULL) {
					snprintf(addr, (size_t)addr_cap, "[%s]:%u", ip, (unsigned)ntohs(in6->sin6_port));
				}
			}
		}
	}
	return fd;
}


// vix_socket_server_listen_unix binds one AF_UNIX stream listener. The path
// must not exist unless unlink_existing is set, and an existing non-socket is
// never removed. On success the descriptor is non-blocking and close-on-exec.
static int vix_socket_server_listen_unix(const char *path, int backlog, int unlink_existing, char *err, int err_cap) {
	struct sockaddr_un addr;
	struct stat st;
	int fd = -1;
	if (err != NULL && err_cap > 0) {
		err[0] = 0;
	}
	if (path == NULL || path[0] == 0) {
		vix_socket_server_write_error(err, err_cap, "unix socket path is required", EINVAL);
		return -1;
	}
	if (strlen(path) >= sizeof(addr.sun_path)) {
		vix_socket_server_write_error(err, err_cap, "unix socket path is too long", ENAMETOOLONG);
		return -1;
	}
	if (lstat(path, &st) == 0) {
		if (!unlink_existing) {
			vix_socket_server_write_error(err, err_cap, "unix socket path already exists", EADDRINUSE);
			return -1;
		}
		if (!S_ISSOCK(st.st_mode)) {
			vix_socket_server_write_error(err, err_cap, "unix socket path exists and is not a socket", EEXIST);
			return -1;
		}
		if (unlink(path) != 0) {
			vix_socket_server_write_error(err, err_cap, "cannot unlink the existing unix socket", errno);
			return -1;
		}
	} else if (errno != ENOENT) {
		vix_socket_server_write_error(err, err_cap, "cannot inspect the unix socket path", errno);
		return -1;
	}
	fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0) {
		vix_socket_server_write_error(err, err_cap, "cannot create the unix socket", errno);
		return -1;
	}
	if (vix_socket_server_set_cloexec(fd) != 0 || vix_socket_server_set_nonblocking(fd) != 0) {
		int saved = errno;
		close(fd);
		vix_socket_server_write_error(err, err_cap, "cannot configure the unix socket", saved);
		return -1;
	}
	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	strcpy(addr.sun_path, path);
	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
		int saved = errno;
		close(fd);
		vix_socket_server_write_error(err, err_cap, "cannot bind the unix socket", saved);
		return -1;
	}
	if (listen(fd, backlog) != 0) {
		int saved = errno;
		close(fd);
		unlink(path);
		vix_socket_server_write_error(err, err_cap, "cannot listen on the unix socket", saved);
		return -1;
	}
	return fd;
}

// vix_socket_server_unlink removes a socket path the server created.
static int vix_socket_server_unlink(const char *path) {
	if (path == NULL || path[0] == 0) {
		return 0;
	}
	return unlink(path);
}

// vix_socket_server_poll waits for readiness on a small set of listener
// descriptors and writes the ready indexes into `ready`. A negative result is
// an error (EINTR included); zero is a timeout.
static int vix_socket_server_poll(int *fds, int count, int timeout_ms, int *ready, int ready_cap) {
	struct pollfd pfds[64];
	int i = 0;
	int n = 0;
	int r = 0;
	if (count < 0 || count > 64 || ready_cap < 0) {
		errno = EINVAL;
		return -1;
	}
	for (i = 0; i < count; i++) {
		pfds[i].fd = fds[i];
		pfds[i].events = POLLIN;
		pfds[i].revents = 0;
	}
	r = poll(pfds, (nfds_t)count, timeout_ms);
	if (r <= 0) {
		return r;
	}
	for (i = 0; i < count; i++) {
		if ((pfds[i].revents & (POLLIN | POLLERR | POLLHUP | POLLNVAL)) != 0) {
			if (n < ready_cap) {
				ready[n++] = i;
			}
		}
	}
	return n;
}

// vix_socket_server_accept accepts one connection from a listener. The accepted socket is
// non-blocking and close-on-exec, TCP_NODELAY is set (and SO_NOSIGPIPE on macOS,
// where send has no MSG_NOSIGNAL), and the peer IP literal is written to `ip`
// with its length in `ip_len`. It returns the descriptor, or -1 with errno
// preserved; EAGAIN/EWOULDBLOCK means a non-blocking listener was drained.
static int vix_socket_server_accept(int listen_fd, char *ip, int ip_cap, int *ip_len) {
	struct sockaddr_storage peer;
	socklen_t peer_len = sizeof(peer);
	int fd = -1;
	int one = 1;

	if (ip_len != NULL) {
		*ip_len = 0;
	}
	if (ip != NULL && ip_cap > 0) {
		ip[0] = 0;
	}
#if defined(__linux__)
	fd = accept4(listen_fd, (struct sockaddr *)&peer, &peer_len, SOCK_NONBLOCK | SOCK_CLOEXEC);
	if (fd < 0 && (errno == ENOSYS || errno == EINVAL)) {
		peer_len = sizeof(peer);
		fd = accept(listen_fd, (struct sockaddr *)&peer, &peer_len);
		if (fd >= 0) {
			if (vix_socket_server_set_nonblocking(fd) != 0 || vix_socket_server_set_cloexec(fd) != 0) {
				int saved = errno;
				close(fd);
				errno = saved;
				return -1;
			}
		}
	}
#else
	fd = accept(listen_fd, (struct sockaddr *)&peer, &peer_len);
	if (fd >= 0) {
		if (vix_socket_server_set_nonblocking(fd) != 0 || vix_socket_server_set_cloexec(fd) != 0) {
			int saved = errno;
			close(fd);
			errno = saved;
			return -1;
		}
	}
#endif
	if (fd < 0) {
		return -1;
	}
	if (peer.ss_family == AF_INET || peer.ss_family == AF_INET6) {
		if (setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one)) != 0) {
			int saved = errno;
			close(fd);
			errno = saved;
			return -1;
		}
	}
#if defined(__APPLE__)
	if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) != 0) {
		int saved = errno;
		close(fd);
		errno = saved;
		return -1;
	}
#endif
	if (ip != NULL && ip_cap > 0 && ip_len != NULL) {
		const char *formatted = NULL;
		if (peer.ss_family == AF_INET) {
			struct sockaddr_in *in = (struct sockaddr_in *)&peer;
			formatted = inet_ntop(AF_INET, &in->sin_addr, ip, (socklen_t)ip_cap);
		} else if (peer.ss_family == AF_INET6) {
			struct sockaddr_in6 *in6 = (struct sockaddr_in6 *)&peer;
			formatted = inet_ntop(AF_INET6, &in6->sin6_addr, ip, (socklen_t)ip_cap);
		}
		if (formatted != NULL) {
			*ip_len = (int)strlen(ip);
		} else {
			ip[0] = 0;
		}
	}
	return fd;
}

#endif
