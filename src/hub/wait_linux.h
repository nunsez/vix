// wait_linux.h: epoll_wait with a nanosecond timeout.
//
// epoll_wait takes whole milliseconds, so a timer due in 0.2 ms went out up to
// 1 ms late. epoll_pwait2 (Linux 5.11) takes a timespec; when the kernel or a
// seccomp profile refuses it, the wait falls back to epoll_wait for good. The
// support flag lives in the loop's Backend, not in a process-wide static.
#ifndef VIX_WAIT_LINUX_H
#define VIX_WAIT_LINUX_H

#include <errno.h>
#include <stdint.h>
#include <sys/epoll.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef SYS_epoll_pwait2
#define SYS_epoll_pwait2 441 // the same number on every architecture
#endif

// vix_epoll_wait_ns waits for events at most timeout_ns, below 0 without a
// limit. pwait2_ok is the loop's cached support flag: a loop that finds
// epoll_pwait2 missing clears it and uses epoll_wait from then on.
static inline int vix_epoll_wait_ns(int epfd, struct epoll_event *events, int maxevents,
	int64_t timeout_ns, int *pwait2_ok) {
	if (timeout_ns >= 0 && *pwait2_ok) {
		struct timespec ts;
		ts.tv_sec = timeout_ns / 1000000000;
		ts.tv_nsec = timeout_ns % 1000000000;
		long n = syscall(SYS_epoll_pwait2, epfd, events, maxevents, &ts, (void *)0, 0);
		if (n >= 0 || (errno != ENOSYS && errno != EPERM)) {
			return (int)n;
		}
		*pwait2_ok = 0;
	}
	if (timeout_ns < 0) {
		return epoll_wait(epfd, events, maxevents, -1);
	}
	int64_t ms = (timeout_ns + 999999) / 1000000;
	if (ms > 2147483647) {
		ms = 2147483647;
	}
	return epoll_wait(epfd, events, maxevents, (int)ms);
}

#endif
