/* resources/c/kikko-vsock-gate.c
 * =============================================================================
 * Kikko Static-PIE musl Kernel-Authenticated AF_VSOCK Gatekeeper & Stream Mux
 * =============================================================================
 * Modes:
 *   1. Direct AF_VSOCK listener -> Unix socket relay:
 *        kikko-vsock-gate --listen <vsock_port> <expected_cid|any> --unix <unix_sock>
 *   2. Direct AF_VSOCK listener -> Exec handler with raw AF_VSOCK FD on STDIN/STDOUT:
 *        kikko-vsock-gate --listen <vsock_port> <expected_cid|any> --exec <prog> [args...]
 *   3. Print kernel-verified AF_VSOCK peer `svm_cid` on STDIN (exits 0 if AF_VSOCK):
 *        kikko-vsock-gate --peer-cid
 *   4. Cloud-Hypervisor hybrid vsock Unix stream connector (`CONNECT <port>\n` -> `OK`):
 *        kikko-vsock-gate --ch-connect <ch_vsock_uds> <port>
 *   5. Stdin/Stdout AF_VSOCK peer filter -> Unix socket relay:
 *        kikko-vsock-gate <expected_cid> <unix_sock>
 * =============================================================================
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static int parse_u32_strict(const char *s, uint32_t *out) {
    if (!s || !*s) return 0;
    char *end = NULL;
    errno = 0;
    unsigned long v = strtoul(s, &end, 10);
    if (errno != 0 || !end || *end != '\0' || v > UINT32_MAX) return 0;
    *out = (uint32_t)v;
    return 1;
}

static int extract_vsock_cid(const struct sockaddr_storage *ss, socklen_t len, uint32_t *cid_out) {
    if (!ss || len < (socklen_t)offsetof(struct sockaddr_vm, svm_flags)) return 0;
    if (ss->ss_family != AF_VSOCK) return 0;
    struct sockaddr_vm svm;
    memset(&svm, 0, sizeof(svm));
    size_t copy_len = (size_t)len < sizeof(svm) ? (size_t)len : sizeof(svm);
    memcpy(&svm, ss, copy_len);
    *cid_out = svm.svm_cid;
    return 1;
}

static int check_vsock_peer(const char *want_cid_str, const struct sockaddr_storage *ss,
                            socklen_t len, uint32_t *peer_cid_out) {
    uint32_t peer_cid = 0;
    if (!extract_vsock_cid(ss, len, &peer_cid)) return 0;
    if (peer_cid_out) *peer_cid_out = peer_cid;
    if (strcmp(want_cid_str, "any") == 0) return 1;
    uint32_t want = 0;
    if (!parse_u32_strict(want_cid_str, &want)) return 0;
    return peer_cid == want;
}

static void set_nonblock_fd(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) {
        (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
}

static void half_close_output(int out_fd, int in_fd, int *out_closed) {
    if (*out_closed) return;
    if (shutdown(out_fd, SHUT_WR) < 0 && errno == ENOTSOCK && out_fd != in_fd) {
        (void)close(out_fd);
    }
    *out_closed = 1;
}

static int write_full_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
                int pr;
                do {
                    pfd.revents = 0;
                    pr = poll(&pfd, 1, 5000);
                } while (pr < 0 && errno == EINTR);
                if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) return 0;
                continue;
            }
            return 0;
        }
        if (w == 0) return 0;
        off += (size_t)w;
    }
    return 1;
}

static int connect_unix_stream(const char *path) {
    struct sockaddr_un addr;
    if (strlen(path) >= sizeof(addr.sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);
    while (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        if (errno == EINTR) continue;
        close(fd);
        return -1;
    }
    return fd;
}

/* Full-duplex non-blocking stream pump between (in_a, out_a) and sock_b with symmetric half-close drain. */
static void pump_bidirectional(int in_a, int out_a, int sock_b) {
    uint8_t a_to_b[32768];
    size_t a2b_off = 0, a2b_len = 0;
    uint8_t b_to_a[32768];
    size_t b2a_off = 0, b2a_len = 0;

    set_nonblock_fd(in_a);
    if (out_a != in_a) set_nonblock_fd(out_a);
    set_nonblock_fd(sock_b);

    int a_eof = 0, b_eof = 0;
    int b_wr_closed = 0, a_wr_closed = 0;
    uint64_t drain_deadline_ms = 0;

    while (!b_wr_closed || !a_wr_closed) {
        if (a_eof && a2b_off == a2b_len && !b_wr_closed) {
            half_close_output(sock_b, sock_b, &b_wr_closed);
        }
        if (b_eof && b2a_off == b2a_len && !a_wr_closed) {
            half_close_output(out_a, in_a, &a_wr_closed);
        }
        if (b_wr_closed && a_wr_closed) break;

        int timeout_ms = 5000;
        if (a_eof || b_eof) {
            uint64_t now = monotonic_ms();
            if (drain_deadline_ms == 0) drain_deadline_ms = now + 3000ULL;
            if (now >= drain_deadline_ms) break;
            timeout_ms = (int)(drain_deadline_ms - now);
        }

        struct pollfd pfds[3];
        nfds_t n = 0;
        int idx_in_a = -1, idx_out_a = -1, idx_b = -1;

        if (in_a == out_a) {
            short ev = 0;
            if (!a_eof && a2b_len < sizeof(a_to_b)) ev |= POLLIN;
            if (!a_wr_closed && b2a_off < b2a_len) ev |= POLLOUT;
            if (ev != 0) {
                idx_in_a = idx_out_a = (int)n;
                pfds[n++] = (struct pollfd){.fd = in_a, .events = ev, .revents = 0};
            }
        } else {
            if (!a_eof && a2b_len < sizeof(a_to_b)) {
                idx_in_a = (int)n;
                pfds[n++] = (struct pollfd){.fd = in_a, .events = POLLIN, .revents = 0};
            }
            if (!a_wr_closed && b2a_off < b2a_len) {
                idx_out_a = (int)n;
                pfds[n++] = (struct pollfd){.fd = out_a, .events = POLLOUT, .revents = 0};
            }
        }
        {
            short ev = 0;
            if (!b_eof && b2a_len < sizeof(b_to_a)) ev |= POLLIN;
            if (!b_wr_closed && a2b_off < a2b_len) ev |= POLLOUT;
            if (ev != 0) {
                idx_b = (int)n;
                pfds[n++] = (struct pollfd){.fd = sock_b, .events = ev, .revents = 0};
            }
        }
        if (n == 0) break;

        int r = poll(pfds, n, timeout_ms);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) continue;

        int made_progress = 0;

        if (idx_in_a >= 0 && (pfds[idx_in_a].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            if (pfds[idx_in_a].revents & POLLNVAL) {
                a_eof = 1;
            } else if (!a_eof && a2b_len < sizeof(a_to_b)) {
                ssize_t nr = read(in_a, a_to_b + a2b_len, sizeof(a_to_b) - a2b_len);
                if (nr > 0) {
                    a2b_len += (size_t)nr;
                    made_progress = 1;
                } else if (nr == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    a_eof = 1;
                }
            }
        }
        if (idx_b >= 0 && (pfds[idx_b].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            if (pfds[idx_b].revents & POLLNVAL) {
                b_eof = 1;
            } else if (!b_eof && b2a_len < sizeof(b_to_a)) {
                ssize_t nr = read(sock_b, b_to_a + b2a_len, sizeof(b_to_a) - b2a_len);
                if (nr > 0) {
                    b2a_len += (size_t)nr;
                    made_progress = 1;
                } else if (nr == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    b_eof = 1;
                }
            }
        }
        if (idx_b >= 0 && !b_wr_closed && a2b_off < a2b_len &&
            (pfds[idx_b].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            ssize_t nw = write(sock_b, a_to_b + a2b_off, a2b_len - a2b_off);
            if (nw > 0) {
                a2b_off += (size_t)nw;
                made_progress = 1;
                if (a2b_off == a2b_len) { a2b_off = 0; a2b_len = 0; }
            } else if (nw == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                a_eof = 1;
                a2b_off = a2b_len = 0;
                b_wr_closed = 1;
            }
        }
        if (idx_out_a >= 0 && !a_wr_closed && b2a_off < b2a_len &&
            (pfds[idx_out_a].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            ssize_t nw = write(out_a, b_to_a + b2a_off, b2a_len - b2a_off);
            if (nw > 0) {
                b2a_off += (size_t)nw;
                made_progress = 1;
                if (b2a_off == b2a_len) { b2a_off = 0; b2a_len = 0; }
            } else if (nw == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                b_eof = 1;
                b2a_off = b2a_len = 0;
                a_wr_closed = 1;
            }
        }
        /* Refresh half-close drain deadline on forward I/O progress so slow/large responses finish cleanly */
        if (made_progress && drain_deadline_ms != 0) {
            drain_deadline_ms = monotonic_ms() + 3000ULL;
        }
    }
}

static int cmd_peer_cid(void) {
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    memset(&ss, 0, sizeof(ss));
    if (getpeername(STDIN_FILENO, (struct sockaddr *)&ss, &slen) < 0) return 1;
    uint32_t cid = 0;
    if (!extract_vsock_cid(&ss, slen, &cid)) return 1;
    printf("%u\n", cid);
    return 0;
}

static int cmd_ch_connect(const char *uds_path, const char *port_str) {
    uint32_t port = 0;
    if (!parse_u32_strict(port_str, &port) || port == 0) return 1;
    int s = connect_unix_stream(uds_path);
    if (s < 0) return 1;

    char req[64];
    int req_len = snprintf(req, sizeof(req), "CONNECT %u\n", port);
    if (req_len <= 0 || !write_full_fd(s, (const uint8_t *)req, (size_t)req_len)) {
        close(s);
        return 1;
    }

    /* Read Cloud-Hypervisor handshake line (`OK <host_port>\n`) byte-by-byte so we
     * never over-consume subsequent application payload bytes. */
    char ack[64];
    size_t pos = 0;
    while (pos + 1 < sizeof(ack)) {
        struct pollfd pfd = {.fd = s, .events = POLLIN, .revents = 0};
        int pr;
        do {
            pfd.revents = 0;
            pr = poll(&pfd, 1, 2000);
        } while (pr < 0 && errno == EINTR);
        if (pr <= 0) {
            close(s);
            return 1;
        }
        char ch = 0;
        ssize_t nr;
        do {
            nr = read(s, &ch, 1);
        } while (nr < 0 && errno == EINTR);
        if (nr != 1) {
            close(s);
            return 1;
        }
        ack[pos++] = ch;
        if (ch == '\n') break;
    }
    ack[pos] = '\0';
    if (pos == 0 || ack[pos - 1] != '\n' || strncmp(ack, "OK", 2) != 0 ||
        (ack[2] != ' ' && ack[2] != '\r' && ack[2] != '\n')) {
        close(s);
        return 1;
    }

    pump_bidirectional(STDIN_FILENO, STDOUT_FILENO, s);
    close(s);
    return 0;
}

#define MAX_CONCURRENT_CHILDREN 64

static void on_sigchld(int sig) {
    (void)sig;
}

static void reap_children(int *active_children) {
    int status = 0;
    while (waitpid(-1, &status, WNOHANG) > 0) {
        if (*active_children > 0) (*active_children)--;
    }
}

static int run_listen_loop(const char *port_str, const char *want_cid_str,
                           const char *mode, char **target) {
    uint32_t port = 0;
    if (!parse_u32_strict(port_str, &port) || port == 0) {
        fprintf(stderr, "kikko-vsock-gate: invalid AF_VSOCK port '%s'\n", port_str);
        return 2;
    }
    uint32_t dummy = 0;
    if (strcmp(want_cid_str, "any") != 0 && !parse_u32_strict(want_cid_str, &dummy)) {
        fprintf(stderr, "kikko-vsock-gate: invalid expected CID '%s'\n", want_cid_str);
        return 2;
    }

    int srv = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (srv < 0) {
        perror("kikko-vsock-gate: socket(AF_VSOCK)");
        return 1;
    }
    int one = 1;
    (void)setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_vm bind_sa;
    memset(&bind_sa, 0, sizeof(bind_sa));
    bind_sa.svm_family = AF_VSOCK;
    bind_sa.svm_port = port;
    bind_sa.svm_cid = VMADDR_CID_ANY;

    if (bind(srv, (struct sockaddr *)&bind_sa, sizeof(bind_sa)) < 0) {
        perror("kikko-vsock-gate: bind(AF_VSOCK)");
        close(srv);
        return 1;
    }
    if (listen(srv, 64) < 0) {
        perror("kikko-vsock-gate: listen(AF_VSOCK)");
        close(srv);
        return 1;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa_chld;
    memset(&sa_chld, 0, sizeof(sa_chld));
    sa_chld.sa_handler = on_sigchld;
    sa_chld.sa_flags = SA_NOCLDSTOP;
    sigaction(SIGCHLD, &sa_chld, NULL);

    int active_children = 0;
    for (;;) {
        reap_children(&active_children);
        struct sockaddr_storage peer_ss;
        socklen_t peer_len = sizeof(peer_ss);
        memset(&peer_ss, 0, sizeof(peer_ss));
        int cli = accept4(srv, (struct sockaddr *)&peer_ss, &peer_len, SOCK_CLOEXEC);
        if (cli < 0) {
            if (errno == EINTR) continue;
            usleep(50000);
            continue;
        }
        reap_children(&active_children);

        uint32_t peer_cid = 0;
        if (!check_vsock_peer(want_cid_str, &peer_ss, peer_len, &peer_cid)) {
            close(cli);
            continue;
        }
        if (active_children >= MAX_CONCURRENT_CHILDREN) {
            close(cli);
            continue;
        }

        pid_t pid = fork();
        if (pid < 0) {
            close(cli);
            continue;
        }
        if (pid == 0) {
            close(srv);
            signal(SIGCHLD, SIG_DFL);
            if (strcmp(mode, "--unix") == 0) {
                int up = connect_unix_stream(target[0]);
                if (up < 0) _exit(1);
                pump_bidirectional(cli, cli, up);
                close(up);
                close(cli);
                _exit(0);
            } else if (strcmp(mode, "--exec") == 0) {
                signal(SIGPIPE, SIG_DFL);
                char cid_buf[32];
                snprintf(cid_buf, sizeof(cid_buf), "%u", peer_cid);
                setenv("KIKKO_VERIFIED_PEER_CID", cid_buf, 1);
                if (cli != STDIN_FILENO) {
                    if (dup2(cli, STDIN_FILENO) < 0) _exit(1);
                } else {
                    int fl = fcntl(STDIN_FILENO, F_GETFD, 0);
                    if (fl >= 0) (void)fcntl(STDIN_FILENO, F_SETFD, fl & ~FD_CLOEXEC);
                }
                if (cli != STDOUT_FILENO) {
                    if (dup2(cli, STDOUT_FILENO) < 0) _exit(1);
                } else {
                    int fl = fcntl(STDOUT_FILENO, F_GETFD, 0);
                    if (fl >= 0) (void)fcntl(STDOUT_FILENO, F_SETFD, fl & ~FD_CLOEXEC);
                }
                if (cli > STDOUT_FILENO) close(cli);
                execvp(target[0], target);
                _exit(127);
            }
            _exit(2);
        }
        active_children++;
        close(cli);
    }
}

static int run_self_test(void) {
    struct sockaddr_storage ok_ss, bad_ss;
    memset(&ok_ss, 0, sizeof(ok_ss));
    memset(&bad_ss, 0, sizeof(bad_ss));

    struct sockaddr_vm *ok_vm = (struct sockaddr_vm *)&ok_ss;
    ok_vm->svm_family = AF_VSOCK;
    ok_vm->svm_port = 6205;
    ok_vm->svm_cid = 205;

    struct sockaddr_vm *bad_vm = (struct sockaddr_vm *)&bad_ss;
    bad_vm->svm_family = AF_VSOCK;
    bad_vm->svm_port = 6205;
    bad_vm->svm_cid = 4;

    uint32_t cid = 0;
    if (!check_vsock_peer("205", &ok_ss, sizeof(struct sockaddr_vm), &cid) || cid != 205) return 1;
    if (!check_vsock_peer("any", &bad_ss, sizeof(struct sockaddr_vm), &cid) || cid != 4) return 1;
    if (check_vsock_peer("205", &bad_ss, sizeof(struct sockaddr_vm), &cid)) return 1;

    /* Test bidirectional pump with half-close drain */
    int a[2], b[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, a) < 0) return 1;
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, b) < 0) return 1;
    if (write(a[0], "ping-vsock", 10) != 10) return 1;
    shutdown(a[0], SHUT_WR);
    if (write(b[0], "pong-unix", 9) != 9) return 1;
    shutdown(b[0], SHUT_WR);

    pump_bidirectional(a[1], a[1], b[1]);
    close(a[1]);
    close(b[1]);

    char rx_b[32] = {0}, rx_a[32] = {0};
    if (read(b[0], rx_b, sizeof(rx_b) - 1) != 10 || strcmp(rx_b, "ping-vsock") != 0) return 1;
    if (read(a[0], rx_a, sizeof(rx_a) - 1) != 9 || strcmp(rx_a, "pong-unix") != 0) return 1;
    close(a[0]);
    close(b[0]);

    /* Test Cloud-Hypervisor `--ch-connect` handshake + payload stream */
    char dir_tmpl[] = "/tmp/kikko-vgate-test-XXXXXX";
    if (!mkdtemp(dir_tmpl)) return 1;
    char uds[100];
    snprintf(uds, sizeof(uds), "%s/vsock.sock", dir_tmpl);

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un uaddr;
    memset(&uaddr, 0, sizeof(uaddr));
    uaddr.sun_family = AF_UNIX;
    memcpy(uaddr.sun_path, uds, strlen(uds) + 1);
    if (srv < 0 || bind(srv, (struct sockaddr *)&uaddr, sizeof(uaddr)) < 0 || listen(srv, 4) < 0) {
        if (srv >= 0) close(srv);
        (void)unlink(uds);
        (void)rmdir(dir_tmpl);
        return 1;
    }

    pid_t pid = fork();
    if (pid == 0) {
        int c = accept4(srv, NULL, NULL, SOCK_CLOEXEC);
        close(srv);
        if (c < 0) _exit(1);
        char line[64] = {0};
        size_t p = 0;
        while (p + 1 < sizeof(line) && read(c, &line[p], 1) == 1) {
            if (line[p++] == '\n') break;
        }
        if (strcmp(line, "CONNECT 8200\n") != 0) _exit(2);
        (void)write_full_fd(c, (const uint8_t *)"OK 8200\n", 8);
        char req[16] = {0};
        if (read(c, req, 5) != 5 || strcmp(req, "PING\n") != 0) _exit(3);
        (void)write_full_fd(c, (const uint8_t *)"PONG\n", 5);
        close(c);
        _exit(0);
    }
    close(srv);

    int in_p[2], out_p[2];
    if (pipe2(in_p, O_CLOEXEC) < 0 || pipe2(out_p, O_CLOEXEC) < 0) return 1;
    if (write(in_p[1], "PING\n", 5) != 5) {
        close(in_p[0]);
        close(in_p[1]);
        close(out_p[0]);
        close(out_p[1]);
        return 1;
    }
    close(in_p[1]);

    pid_t cpid = fork();
    if (cpid == 0) {
        dup2(in_p[0], STDIN_FILENO);
        dup2(out_p[1], STDOUT_FILENO);
        _exit(cmd_ch_connect(uds, "8200"));
    }
    close(in_p[0]);
    close(out_p[1]);

    char reply[16] = {0};
    ssize_t rn = read(out_p[0], reply, sizeof(reply) - 1);
    close(out_p[0]);
    int st1 = 0, st2 = 0;
    waitpid(cpid, &st1, 0);
    waitpid(pid, &st2, 0);
    (void)unlink(uds);
    (void)rmdir(dir_tmpl);

    if (rn != 5 || strcmp(reply, "PONG\n") != 0 || !WIFEXITED(st1) || WEXITSTATUS(st1) != 0) {
        return 1;
    }

    printf("kikko-vsock-gate self-test ok\n");
    return 0;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }
    if (argc == 2 && strcmp(argv[1], "--peer-cid") == 0) {
        return cmd_peer_cid();
    }
    if (argc == 4 && strcmp(argv[1], "--ch-connect") == 0) {
        return cmd_ch_connect(argv[2], argv[3]);
    }
    if (argc >= 6 && strcmp(argv[1], "--listen") == 0) {
        const char *mode = argv[4];
        if (strcmp(mode, "--unix") == 0 || strcmp(mode, "--exec") == 0) {
            return run_listen_loop(argv[2], argv[3], mode, &argv[5]);
        }
        fprintf(stderr, "Usage: kikko-vsock-gate --listen <port> <cid|any> {--unix <sock> | --exec <cmd> [args...]}\n");
        return 2;
    }
    if (argc == 3) {
        struct sockaddr_storage ss;
        socklen_t slen = sizeof(ss);
        memset(&ss, 0, sizeof(ss));
        if (getpeername(STDIN_FILENO, (struct sockaddr *)&ss, &slen) < 0 ||
            !check_vsock_peer(argv[1], &ss, slen, NULL)) {
            fprintf(stderr, "kikko-vsock-gate: denied unauthorized AF_VSOCK peer (expected CID %s)\n", argv[1]);
            return 1;
        }
        int up = connect_unix_stream(argv[2]);
        if (up < 0) return 1;
        pump_bidirectional(STDIN_FILENO, STDOUT_FILENO, up);
        close(up);
        return 0;
    }

    fprintf(stderr,
            "Usage:\n"
            "  kikko-vsock-gate --listen <port> <cid|any> {--unix <sock> | --exec <cmd> [args...]}\n"
            "  kikko-vsock-gate --peer-cid\n"
            "  kikko-vsock-gate --ch-connect <ch_vsock_uds> <port>\n"
            "  kikko-vsock-gate <expected_cid> <target_unix_sock>\n");
    return 2;
}
