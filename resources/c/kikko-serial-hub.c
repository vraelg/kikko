/* resources/c/kikko-serial-hub.c
 * =============================================================================
 * Kikko Static-PIE musl Dual AF_UNIX Stream Hub (`crosvm` virtio-console)
 * =============================================================================
 * Binds BOTH `<crosvm_serial_sock>` and `<console_sock>` immediately (`0660`)
 * before accepting connections so `crosvm` connects without accept-before-bind
 * races while multiple `kikko-app` launchers / `kikko-app shell` clients attach
 * and detach freely without closing `crosvm`'s serial stream.
 * =============================================================================
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define MAX_CONSOLE_CLIENTS 16
#define OUT_BUF_CAP         65536

struct out_buf {
    uint8_t data[OUT_BUF_CAP];
    size_t off;
    size_t len;
};

static volatile sig_atomic_t g_stop = 0;

static void on_stop_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static int bind_stream_sock(const char *path) {
    struct sockaddr_un addr;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "kikko-serial-hub: path too long: %s\n", path);
        return -1;
    }
    (void)unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);

    mode_t old_mask = umask(0117);
    int rc = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
    umask(old_mask);
    if (rc < 0) {
        close(fd);
        return -1;
    }
    (void)chmod(path, 0660);
    if (listen(fd, 16) < 0) {
        close(fd);
        (void)unlink(path);
        return -1;
    }
    return fd;
}

static void out_buf_compact(struct out_buf *ob) {
    if (ob->off == 0) return;
    if (ob->off >= ob->len) {
        ob->off = 0;
        ob->len = 0;
        return;
    }
    memmove(ob->data, ob->data + ob->off, ob->len - ob->off);
    ob->len -= ob->off;
    ob->off = 0;
}

/* Flush queued bytes to a non-blocking stream socket.
 * Returns: 1 -> ok (all flushed or EAGAIN queued), 0 -> fatal socket error.
 */
static int out_buf_flush(int fd, struct out_buf *ob) {
    while (ob->off < ob->len) {
        ssize_t w = send(fd, ob->data + ob->off, ob->len - ob->off, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                out_buf_compact(ob);
                return 1;
            }
            return 0;
        }
        if (w == 0) return 0;
        ob->off += (size_t)w;
    }
    ob->off = 0;
    ob->len = 0;
    return 1;
}

/* Append bytes into `ob`, flushing immediately when `fd >= 0`.
 * Returns: 1 -> ok, 0 -> fatal error or overflow (`drop_on_full` == 0).
 */
static int out_buf_enqueue(int fd, struct out_buf *ob, const uint8_t *src, size_t n, int drop_on_full) {
    size_t pos = 0;
    if (fd >= 0 && ob->off == ob->len) {
        while (pos < n) {
            ssize_t w = send(fd, src + pos, n - pos, MSG_NOSIGNAL);
            if (w < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                return 0;
            }
            if (w == 0) return 0;
            pos += (size_t)w;
        }
    }
    if (pos == n) return 1;
    out_buf_compact(ob);
    size_t rem = n - pos;
    size_t room = OUT_BUF_CAP - ob->len;
    if (rem > room) {
        if (drop_on_full) {
            rem = room; /* keep crosvm alive; drop overflow instead of killing VMM serial */
        } else {
            return 0;   /* evict stalled console client */
        }
    }
    if (rem > 0) {
        memcpy(ob->data + ob->len, src + pos, rem);
        ob->len += rem;
    }
    return 1;
}

static int run_hub(const char *serial_path, const char *console_path) {
    int srv_serial = bind_stream_sock(serial_path);
    if (srv_serial < 0) {
        perror("kikko-serial-hub: bind serial");
        return 1;
    }
    int srv_console = bind_stream_sock(console_path);
    if (srv_console < 0) {
        perror("kikko-serial-hub: bind console");
        close(srv_serial);
        (void)unlink(serial_path);
        return 1;
    }

    int crosvm_fd = -1;
    struct out_buf vmm_out;
    memset(&vmm_out, 0, sizeof(vmm_out));

    int clients[MAX_CONSOLE_CLIENTS];
    struct out_buf cli_out[MAX_CONSOLE_CLIENTS];
    for (int i = 0; i < MAX_CONSOLE_CLIENTS; i++) {
        clients[i] = -1;
        memset(&cli_out[i], 0, sizeof(cli_out[i]));
    }

    uint8_t buf[16384];
    struct pollfd pfds[3 + MAX_CONSOLE_CLIENTS];
    int slot_map[3 + MAX_CONSOLE_CLIENTS];

    while (!g_stop) {
        nfds_t nfds = 0;
        pfds[nfds] = (struct pollfd){.fd = srv_serial, .events = POLLIN, .revents = 0};
        nfds++;
        pfds[nfds] = (struct pollfd){.fd = srv_console, .events = POLLIN, .revents = 0};
        nfds++;

        int crosvm_pidx = -1;
        if (crosvm_fd >= 0) {
            crosvm_pidx = (int)nfds;
            short ev = POLLIN;
            if (vmm_out.off < vmm_out.len) ev |= POLLOUT;
            pfds[nfds] = (struct pollfd){.fd = crosvm_fd, .events = ev, .revents = 0};
            nfds++;
        }

        nfds_t client_start = nfds;
        for (int i = 0; i < MAX_CONSOLE_CLIENTS; i++) {
            if (clients[i] >= 0) {
                slot_map[nfds] = i;
                short ev = POLLIN;
                if (cli_out[i].off < cli_out[i].len) ev |= POLLOUT;
                pfds[nfds] = (struct pollfd){.fd = clients[i], .events = ev, .revents = 0};
                nfds++;
            }
        }

        int r = poll(pfds, nfds, 1000);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) continue;

        if (pfds[0].revents & POLLIN) {
            int nfd = accept4(srv_serial, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
            if (nfd >= 0) {
                if (crosvm_fd >= 0) close(crosvm_fd);
                crosvm_fd = nfd;
                crosvm_pidx = -1; /* never inspect stale revents from replaced FD */
                if (vmm_out.off < vmm_out.len && !out_buf_flush(crosvm_fd, &vmm_out)) {
                    close(crosvm_fd);
                    crosvm_fd = -1;
                }
            }
        }

        if (pfds[1].revents & POLLIN) {
            for (;;) {
                int cfd = accept4(srv_console, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
                if (cfd < 0) break;
                int placed = 0;
                for (int i = 0; i < MAX_CONSOLE_CLIENTS; i++) {
                    if (clients[i] < 0) {
                        clients[i] = cfd;
                        cli_out[i].off = 0;
                        cli_out[i].len = 0;
                        placed = 1;
                        break;
                    }
                }
                if (!placed) close(cfd);
            }
        }

        /* Drain console clients BEFORE crosvm output so one-shot `socat` launch
         * commands (`POLLIN | POLLHUP`) are forwarded before EPIPE closes the client. */
        for (nfds_t k = client_start; k < nfds; k++) {
            short rev = pfds[k].revents;
            if (!rev) continue;
            int idx = slot_map[k];
            int cfd = clients[idx];
            if (cfd < 0) continue;

            if ((rev & POLLOUT) && cli_out[idx].off < cli_out[idx].len) {
                if (!out_buf_flush(cfd, &cli_out[idx])) {
                    close(cfd);
                    clients[idx] = -1;
                    cli_out[idx].off = cli_out[idx].len = 0;
                    continue;
                }
            }
            if (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
                for (;;) {
                    ssize_t n = recv(cfd, buf, sizeof(buf), 0);
                    if (n > 0) {
                        if (!out_buf_enqueue(crosvm_fd, &vmm_out, buf, (size_t)n, 1)) {
                            if (crosvm_fd >= 0) {
                                close(crosvm_fd);
                                crosvm_fd = -1;
                                crosvm_pidx = -1;
                            }
                        }
                    } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                        close(cfd);
                        clients[idx] = -1;
                        cli_out[idx].off = cli_out[idx].len = 0;
                        break;
                    } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    }
                }
            }
        }

        if (crosvm_fd >= 0 && crosvm_pidx >= 0 && pfds[crosvm_pidx].revents) {
            short rev = pfds[crosvm_pidx].revents;
            if ((rev & POLLOUT) && vmm_out.off < vmm_out.len) {
                if (!out_buf_flush(crosvm_fd, &vmm_out)) {
                    close(crosvm_fd);
                    crosvm_fd = -1;
                    rev = 0;
                }
            }
            if (crosvm_fd >= 0 && (rev & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
                for (;;) {
                    ssize_t n = recv(crosvm_fd, buf, sizeof(buf), 0);
                    if (n > 0) {
                        for (int i = 0; i < MAX_CONSOLE_CLIENTS; i++) {
                            if (clients[i] >= 0 &&
                                !out_buf_enqueue(clients[i], &cli_out[i], buf, (size_t)n, 0)) {
                                close(clients[i]);
                                clients[i] = -1;
                                cli_out[i].off = cli_out[i].len = 0;
                            }
                        }
                    } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                        close(crosvm_fd);
                        crosvm_fd = -1;
                        break;
                    } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    }
                }
            }
        }
    }

    for (int i = 0; i < MAX_CONSOLE_CLIENTS; i++) {
        if (clients[i] >= 0) close(clients[i]);
    }
    if (crosvm_fd >= 0) close(crosvm_fd);
    close(srv_serial);
    close(srv_console);
    (void)unlink(serial_path);
    (void)unlink(console_path);
    return 0;
}

static int connect_unix_blocking(const char *path) {
    struct sockaddr_un addr;
    if (strlen(path) >= sizeof(addr.sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int run_self_test(void) {
    char dir_tmpl[] = "/tmp/kikko-shub-test-XXXXXX";
    if (!mkdtemp(dir_tmpl)) return 1;

    char s_sock[100], c_sock[100];
    snprintf(s_sock, sizeof(s_sock), "%s/serial.sock", dir_tmpl);
    snprintf(c_sock, sizeof(c_sock), "%s/console.sock", dir_tmpl);

    pid_t pid = fork();
    if (pid < 0) return 1;
    if (pid == 0) {
        signal(SIGPIPE, SIG_IGN);
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_stop_sig;
        sigaction(SIGTERM, &sa, NULL);
        _exit(run_hub(s_sock, c_sock));
    }

    int rc = 1;
    for (int i = 0; i < 100; i++) {
        struct stat st1, st2;
        if (stat(s_sock, &st1) == 0 && stat(c_sock, &st2) == 0) break;
        usleep(10000);
    }

    int vm_fd = connect_unix_blocking(s_sock);
    int cli1 = connect_unix_blocking(c_sock);
    if (vm_fd < 0 || cli1 < 0) goto out;

    if (write(cli1, "firefox &\n", 10) != 10) goto out;
    close(cli1); /* Disconnect first launcher; crosvm_fd must stay alive! */

    char rx[32];
    memset(rx, 0, sizeof(rx));
    if (read(vm_fd, rx, 10) != 10 || strcmp(rx, "firefox &\n") != 0) goto out;

    int cli2 = connect_unix_blocking(c_sock);
    if (cli2 < 0) goto out;
    if (write(vm_fd, "READY\n", 6) != 6) {
        close(cli2);
        goto out;
    }
    memset(rx, 0, sizeof(rx));
    if (read(cli2, rx, 6) != 6 || strcmp(rx, "READY\n") != 0) {
        close(cli2);
        goto out;
    }
    close(cli2);
    rc = 0;

out:
    if (vm_fd >= 0) close(vm_fd);
    kill(pid, SIGTERM);
    (void)waitpid(pid, NULL, 0);
    (void)unlink(s_sock);
    (void)unlink(c_sock);
    (void)rmdir(dir_tmpl);
    if (rc == 0) printf("kikko-serial-hub self-test ok\n");
    return rc;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }
    if (argc != 3) {
        fprintf(stderr, "Usage: kikko-serial-hub <crosvm_serial_sock> <console_sock>\n");
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_stop_sig;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    return run_hub(argv[1], argv[2]);
}
