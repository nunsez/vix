// Measures the plaintext scatter-gather crossover: sendmsg with a head iovec and a
// body iovec against copying head+body into one buffer and calling send. The
// server uses the result to choose `scatter_min_body` in http1/response.v.
//
//	cc -O2 -o /tmp/sendparts_bench benchmarks/sendparts.c && /tmp/sendparts_bench
//
// A non-blocking UNIX socketpair keeps the syscall cost in the measurement; the
// socket is drained with recv when EAGAIN is reported so every iteration sends.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static long long now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

int main(void) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 1;
    }
    int flags = fcntl(sv[0], F_GETFL, 0);
    fcntl(sv[0], F_SETFL, flags | O_NONBLOCK);
    char head[128];
    memset(head, 'H', sizeof head);
    char body[8192];
    memset(body, 'B', sizeof body);
    char buf[sizeof head + sizeof body];
    char drain[16384];
    int sizes[] = { 16, 64, 256, 1024, 2048, 4096, 8192 };
    int iters = 200000;
    for (int s = 0; s < 7; s++) {
        int blen = sizes[s];
        long long t0 = now_ns();
        for (int i = 0; i < iters; i++) {
            struct iovec iov[2] = {{head, sizeof head}, {body, (size_t)blen}};
            struct msghdr msg;
            memset(&msg, 0, sizeof msg);
            msg.msg_iov = iov;
            msg.msg_iovlen = 2;
            ssize_t n = sendmsg(sv[0], &msg, MSG_NOSIGNAL);
            if (n < 0 && errno == EAGAIN) {
                recv(sv[1], drain, sizeof drain, MSG_DONTWAIT);
                i--;
            }
        }
        long long t1 = now_ns();
        while (recv(sv[1], drain, sizeof drain, MSG_DONTWAIT) > 0) {}
        long long t2 = now_ns();
        for (int i = 0; i < iters; i++) {
            memcpy(buf, head, sizeof head);
            memcpy(buf + sizeof head, body, (size_t)blen);
            ssize_t n = send(sv[0], buf, sizeof head + (size_t)blen, MSG_NOSIGNAL);
            if (n < 0 && errno == EAGAIN) {
                recv(sv[1], drain, sizeof drain, MSG_DONTWAIT);
                i--;
            }
        }
        long long t3 = now_ns();
        while (recv(sv[1], drain, sizeof drain, MSG_DONTWAIT) > 0) {}
        printf("body %5d  sendmsg %6.1f ns  copy+send %6.1f ns\n", blen,
               (double)(t1 - t0) / iters, (double)(t3 - t2) / iters);
    }
    close(sv[0]);
    close(sv[1]);
    return 0;
}
