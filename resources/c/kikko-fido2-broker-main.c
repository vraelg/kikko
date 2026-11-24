/* resources/c/kikko-fido2-broker-main.c
 * =============================================================================
 * Kikko Static-PIE musl Host CTAPHID / FIDO2 C Substrate + Embedded libjanet.a
 * =============================================================================
 * 1. Fast-path `--match-hidraw-rd <sysfs_path>` in pure C (< 50 us, zero VM
 *    init) for `systemd-udevd` `0xF1D0` FIDO2 HID descriptor matching.
 * 2. Registers kernel `<linux/vm_sockets.h>` peer CID inspection, non-blocking
 *    `/dev/hidraw*` CTAPHID framing, `poll(2)`, and synchronous FD-isolated UI
 *    subprocess execution into `:kikko-sys` on the root fiber environment and
 *    executes the embedded `kikko-fido2-broker.janet` control plane.
 * =============================================================================
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <janet.h>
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
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "kikko-fido2-broker-src.h"

#define CTAPHID_PACKET_LEN 64

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void ensure_fd_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) {
        (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
}

static int has_fido_usage_bytes(const uint8_t *buf, size_t len) {
    static const uint8_t sig[5] = {0x06, 0xD0, 0xF1, 0x09, 0x01};
    if (len < sizeof(sig)) return 0;
    return memmem(buf, len, sig, sizeof(sig)) != NULL;
}

static int match_hidraw_rd_file(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 1;
    uint8_t buf[4096];
    size_t total = 0;
    while (total < sizeof(buf)) {
        ssize_t n = read(fd, buf + total, sizeof(buf) - total);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        total += (size_t)n;
    }
    close(fd);
    return has_fido_usage_bytes(buf, total) ? 0 : 1;
}

/* (:peer-vsock-cid) -> number | nil */
static Janet c_peer_vsock_cid(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    memset(&ss, 0, sizeof(ss));
    if (getpeername(STDIN_FILENO, (struct sockaddr *)&ss, &slen) < 0) {
        return janet_wrap_nil();
    }
    if (slen < (socklen_t)offsetof(struct sockaddr_vm, svm_flags) || ss.ss_family != AF_VSOCK) {
        return janet_wrap_nil();
    }
    struct sockaddr_vm svm;
    memset(&svm, 0, sizeof(svm));
    size_t copy_len = (size_t)slen < sizeof(svm) ? (size_t)slen : sizeof(svm);
    memcpy(&svm, &ss, copy_len);
    return janet_wrap_number((double)svm.svm_cid);
}

/* (:hidraw-open path) -> int | nil */
static Janet c_hidraw_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return janet_wrap_nil();
    return janet_wrap_integer(fd);
}

/* (:fd-close fd) -> nil */
static Janet c_fd_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    if (fd >= 0) close(fd);
    return janet_wrap_nil();
}

/* (:poll-ctaphid hid-fd timeout-ms) -> {:stdin bool :hid bool :stdin-hup bool :hid-err bool} */
static Janet c_poll_ctaphid(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int hid_fd = janet_getinteger(argv, 0);
    int timeout_ms = janet_getinteger(argv, 1);

    struct pollfd pfds[2];
    nfds_t nfds = 1;
    pfds[0] = (struct pollfd){.fd = STDIN_FILENO, .events = POLLIN, .revents = 0};
    if (hid_fd >= 0) {
        pfds[1] = (struct pollfd){.fd = hid_fd, .events = POLLIN, .revents = 0};
        nfds = 2;
    }

    int r;
    do {
        pfds[0].revents = 0;
        if (nfds == 2) pfds[1].revents = 0;
        r = poll(pfds, nfds, timeout_ms);
    } while (r < 0 && errno == EINTR);

    JanetKV *st = janet_struct_begin(4);
    janet_struct_put(st, janet_ckeywordv("stdin"),
                     janet_wrap_boolean(r > 0 && (pfds[0].revents & POLLIN) != 0));
    janet_struct_put(st, janet_ckeywordv("stdin-hup"),
                     janet_wrap_boolean(r > 0 && (pfds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0));
    janet_struct_put(st, janet_ckeywordv("hid"),
                     janet_wrap_boolean(r > 0 && nfds == 2 && (pfds[1].revents & POLLIN) != 0));
    janet_struct_put(st, janet_ckeywordv("hid-err"),
                     janet_wrap_boolean(r > 0 && nfds == 2 && (pfds[1].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0));
    return janet_wrap_struct(janet_struct_end(st));
}

/* (:read-stdin-pkt) -> string(64) | :eof | :short */
static Janet c_read_stdin_pkt(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    ensure_fd_nonblock(STDIN_FILENO);
    uint8_t buf[CTAPHID_PACKET_LEN];
    size_t off = 0;
    uint64_t deadline = monotonic_ms() + 2000ULL;
    while (off < CTAPHID_PACKET_LEN) {
        ssize_t n = read(STDIN_FILENO, buf + off, CTAPHID_PACKET_LEN - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                uint64_t now = monotonic_ms();
                if (now >= deadline) {
                    return (off == 0) ? janet_ckeywordv("eof") : janet_ckeywordv("short");
                }
                struct pollfd pfd = {.fd = STDIN_FILENO, .events = POLLIN, .revents = 0};
                int pr;
                do {
                    pfd.revents = 0;
                    now = monotonic_ms();
                    if (now >= deadline) {
                        pr = 0;
                        break;
                    }
                    pr = poll(&pfd, 1, (int)(deadline - now));
                } while (pr < 0 && errno == EINTR);
                if (pr <= 0 || (pfd.revents & POLLNVAL)) {
                    return (off == 0) ? janet_ckeywordv("eof") : janet_ckeywordv("short");
                }
                continue;
            }
            return (off == 0) ? janet_ckeywordv("eof") : janet_ckeywordv("short");
        }
        if (n == 0) {
            return (off == 0) ? janet_ckeywordv("eof") : janet_ckeywordv("short");
        }
        off += (size_t)n;
    }
    return janet_stringv(buf, CTAPHID_PACKET_LEN);
}

/* (:write-stdout bytes) -> boolean */
static Janet c_write_stdout(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    ensure_fd_nonblock(STDOUT_FILENO);
    JanetByteView bv = janet_getbytes(argv, 0);
    int32_t off = 0;
    uint64_t deadline = monotonic_ms() + 3000ULL;
    while (off < bv.len) {
        ssize_t w = write(STDOUT_FILENO, bv.bytes + off, (size_t)(bv.len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                uint64_t now = monotonic_ms();
                if (now >= deadline) return janet_wrap_boolean(0);
                struct pollfd pfd = {.fd = STDOUT_FILENO, .events = POLLOUT, .revents = 0};
                int pr;
                do {
                    pfd.revents = 0;
                    now = monotonic_ms();
                    if (now >= deadline) {
                        pr = 0;
                        break;
                    }
                    pr = poll(&pfd, 1, (int)(deadline - now));
                } while (pr < 0 && errno == EINTR);
                if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
                    return janet_wrap_boolean(0);
                }
                continue;
            }
            return janet_wrap_boolean(0);
        }
        if (w == 0) return janet_wrap_boolean(0);
        off += (int32_t)w;
    }
    return janet_wrap_boolean(1);
}

/* (:read-hid-pkt hid-fd) -> string(64) | :again | :err */
static Janet c_read_hid_pkt(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    uint8_t raw[65];
    ssize_t n;
    do {
        n = read(fd, raw, sizeof(raw));
    } while (n < 0 && errno == EINTR);

    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return janet_ckeywordv("again");
        return janet_ckeywordv("err");
    }
    if (n == 0) return janet_ckeywordv("err");

    uint8_t out64[CTAPHID_PACKET_LEN];
    memset(out64, 0, sizeof(out64));
    if (n == 65 && raw[0] == 0x00) {
        memcpy(out64, raw + 1, CTAPHID_PACKET_LEN);
    } else if (n >= CTAPHID_PACKET_LEN) {
        memcpy(out64, raw, CTAPHID_PACKET_LEN);
    } else {
        memcpy(out64, raw, (size_t)n);
    }
    return janet_stringv(out64, CTAPHID_PACKET_LEN);
}

/* (:write-hid-pkt hid-fd pkt64) -> boolean */
static Janet c_write_hid_pkt(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int fd = janet_getinteger(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    if (bv.len != CTAPHID_PACKET_LEN) return janet_wrap_boolean(0);

    uint8_t framed[65];
    framed[0] = 0x00;
    memcpy(framed + 1, bv.bytes, CTAPHID_PACKET_LEN);

    for (int attempt = 0; attempt < 20;) {
        ssize_t w;
        do {
            w = write(fd, framed, sizeof(framed));
        } while (w < 0 && errno == EINTR);
        if (w == (ssize_t)sizeof(framed)) return janet_wrap_boolean(1);
        int saved_errno = (w < 0) ? errno : EIO;
        if (w < 0 && saved_errno == EINVAL) {
            ssize_t w2;
            do {
                w2 = write(fd, bv.bytes, CTAPHID_PACKET_LEN);
            } while (w2 < 0 && errno == EINTR);
            if (w2 == CTAPHID_PACKET_LEN) return janet_wrap_boolean(1);
            saved_errno = (w2 < 0) ? errno : EIO;
        }
        if (saved_errno == EAGAIN || saved_errno == EWOULDBLOCK) {
            struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
            (void)poll(&pfd, 1, 50);
            attempt++;
            continue;
        }
        break;
    }
    return janet_wrap_boolean(0);
}

/* Synchronous, FD-isolated UI subprocess runner (`fuzzel --dmenu`, `notify-send`).
 * Redirects child STDIN/STDOUT/STDERR away from the Guest AF_VSOCK socket on FD 0/1
 * and avoids yielding `JANET_SIGNAL_EVENT` to Janet's async `ev` loop.
 * (:run-ui-cmd argv-view stdin-or-nil) -> string | nil */
static Janet c_run_ui_cmd(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetView cmd_view = janet_getindexed(argv, 0);
    if (cmd_view.len <= 0 || cmd_view.len > 16) return janet_wrap_nil();

    const char *c_argv[17];
    for (int32_t i = 0; i < cmd_view.len; i++) {
        if (!janet_checktype(cmd_view.items[i], JANET_STRING)) return janet_wrap_nil();
        c_argv[i] = (const char *)janet_unwrap_string(cmd_view.items[i]);
    }
    c_argv[cmd_view.len] = NULL;

    int has_stdin = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL));
    JanetByteView in_bv = {NULL, 0};
    if (has_stdin) {
        in_bv = janet_getbytes(argv, 1);
    }

    int in_pipe[2] = {-1, -1};
    int out_pipe[2] = {-1, -1};
    if (pipe2(out_pipe, O_CLOEXEC) < 0) return janet_wrap_nil();
    if (has_stdin && pipe2(in_pipe, O_CLOEXEC) < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        return janet_wrap_nil();
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        if (has_stdin) {
            close(in_pipe[0]);
            close(in_pipe[1]);
        }
        return janet_wrap_nil();
    }

    if (pid == 0) {
        signal(SIGPIPE, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);

        int devnull = open("/dev/null", O_RDWR | O_CLOEXEC);
        if (has_stdin) {
            if (dup2(in_pipe[0], STDIN_FILENO) < 0) _exit(126);
        } else if (devnull >= 0) {
            if (dup2(devnull, STDIN_FILENO) < 0) _exit(126);
        } else {
            close(STDIN_FILENO);
        }

        if (dup2(out_pipe[1], STDOUT_FILENO) < 0) _exit(126);
        if (devnull >= 0) {
            (void)dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }

        execvp(c_argv[0], (char *const *)c_argv);
        _exit(127);
    }

    close(out_pipe[1]);
    int in_fd = -1;
    int32_t in_off = 0;
    if (has_stdin) {
        close(in_pipe[0]);
        in_fd = in_pipe[1];
        int fl = fcntl(in_fd, F_GETFL, 0);
        if (fl >= 0) (void)fcntl(in_fd, F_SETFL, fl | O_NONBLOCK);
    }
    {
        int fl = fcntl(out_pipe[0], F_GETFL, 0);
        if (fl >= 0) (void)fcntl(out_pipe[0], F_SETFL, fl | O_NONBLOCK);
    }

    uint8_t out_buf[4096];
    size_t out_len = 0;
    int out_open = 1;
    int timed_out = 0;
    uint64_t ui_deadline = monotonic_ms() + 60000ULL;
    while (in_fd >= 0 || out_open) {
        uint64_t now = monotonic_ms();
        if (now >= ui_deadline) {
            timed_out = 1;
            break;
        }
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        int in_idx = -1, out_idx = -1;
        if (in_fd >= 0) {
            if (in_off >= in_bv.len) {
                close(in_fd);
                in_fd = -1;
            } else {
                in_idx = (int)nfds;
                pfds[nfds].fd = in_fd;
                pfds[nfds].events = POLLOUT;
                pfds[nfds].revents = 0;
                nfds++;
            }
        }
        if (out_open) {
            out_idx = (int)nfds;
            pfds[nfds].fd = out_pipe[0];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (nfds == 0) break;
        int pr = poll(pfds, nfds, (int)(ui_deadline - now));
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            timed_out = 1;
            break;
        }
        if (in_idx >= 0 && (pfds[in_idx].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            ssize_t w = write(in_fd, in_bv.bytes + in_off, (size_t)(in_bv.len - in_off));
            if (w > 0) {
                in_off += (int32_t)w;
                if (in_off >= in_bv.len) { close(in_fd); in_fd = -1; }
            } else if (w < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                close(in_fd);
                in_fd = -1;
            }
        }
        if (out_idx >= 0 && (pfds[out_idx].revents & (POLLIN | POLLERR | POLLHUP | POLLNVAL))) {
            if (pfds[out_idx].revents & POLLNVAL) {
                out_open = 0;
            } else if (out_len < sizeof(out_buf)) {
                ssize_t n = read(out_pipe[0], out_buf + out_len, sizeof(out_buf) - out_len);
                if (n > 0) {
                    out_len += (size_t)n;
                } else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    out_open = 0;
                }
            } else {
                uint8_t drain[256];
                ssize_t n = read(out_pipe[0], drain, sizeof(drain));
                if (n <= 0 && (n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK))) {
                    out_open = 0;
                }
            }
        }
    }
    if (in_fd >= 0) close(in_fd);
    close(out_pipe[0]);

    int status = 0;
    int reaped = 0;
    if (timed_out) {
        (void)kill(pid, SIGTERM);
        struct timespec grace = {.tv_sec = 0, .tv_nsec = 150000000L};
        nanosleep(&grace, NULL);
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w > 0) {
            reaped = 1;
        } else if (w == 0) {
            (void)kill(pid, SIGKILL);
        }
    }

    pid_t wr = reaped ? pid : -1;
    if (!reaped) {
        do {
            wr = waitpid(pid, &status, 0);
        } while (wr < 0 && errno == EINTR);
    }

    if (timed_out || wr < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return janet_wrap_nil();
    }
    return janet_stringv(out_buf, (int32_t)out_len);
}

/* (:self-test-io) -> boolean */
static Janet c_self_test_io(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    int sv[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, sv) < 0) {
        return janet_wrap_boolean(0);
    }
    uint8_t tx[CTAPHID_PACKET_LEN];
    for (size_t i = 0; i < sizeof(tx); i++) tx[i] = (uint8_t)(0xA0U + (i & 0x0FU));
    Janet tx_arg = janet_stringv(tx, sizeof(tx));
    Janet w_args[2] = {janet_wrap_integer(sv[0]), tx_arg};
    Janet w_ok = c_write_hid_pkt(2, w_args);

    Janet r_arg = janet_wrap_integer(sv[1]);
    Janet rx_val = c_read_hid_pkt(1, &r_arg);
    close(sv[0]);
    close(sv[1]);

    if (!janet_truthy(w_ok) || !janet_checktype(rx_val, JANET_STRING)) {
        return janet_wrap_boolean(0);
    }
    const uint8_t *rx_ptr = janet_unwrap_string(rx_val);
    return janet_wrap_boolean(janet_string_length(rx_ptr) == CTAPHID_PACKET_LEN &&
                              memcmp(rx_ptr, tx, CTAPHID_PACKET_LEN) == 0);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    /* Ultra-fast pure-C path for systemd-udevd hotplug rule (< 50 us, zero VM init) */
    if (argc == 3 && strcmp(argv[1], "--match-hidraw-rd") == 0) {
        return match_hidraw_rd_file(argv[2]);
    }

    janet_init();
    JanetTable *env = janet_core_env(NULL);
    janet_gcroot(janet_wrap_table(env));

    JanetTable *sys_tbl = janet_table(10);
    janet_table_put(sys_tbl, janet_ckeywordv("peer-vsock-cid"), janet_wrap_cfunction(c_peer_vsock_cid));
    janet_table_put(sys_tbl, janet_ckeywordv("hidraw-open"), janet_wrap_cfunction(c_hidraw_open));
    janet_table_put(sys_tbl, janet_ckeywordv("fd-close"), janet_wrap_cfunction(c_fd_close));
    janet_table_put(sys_tbl, janet_ckeywordv("poll-ctaphid"), janet_wrap_cfunction(c_poll_ctaphid));
    janet_table_put(sys_tbl, janet_ckeywordv("read-stdin-pkt"), janet_wrap_cfunction(c_read_stdin_pkt));
    janet_table_put(sys_tbl, janet_ckeywordv("write-stdout"), janet_wrap_cfunction(c_write_stdout));
    janet_table_put(sys_tbl, janet_ckeywordv("read-hid-pkt"), janet_wrap_cfunction(c_read_hid_pkt));
    janet_table_put(sys_tbl, janet_ckeywordv("write-hid-pkt"), janet_wrap_cfunction(c_write_hid_pkt));
    janet_table_put(sys_tbl, janet_ckeywordv("run-ui-cmd"), janet_wrap_cfunction(c_run_ui_cmd));
    janet_table_put(sys_tbl, janet_ckeywordv("self-test-io"), janet_wrap_cfunction(c_self_test_io));
    janet_table_put(env, janet_ckeywordv("kikko-sys"), janet_wrap_table(sys_tbl));

    JanetArray *args_arr = janet_array(argc);
    for (int i = 0; i < argc; i++) {
        janet_array_push(args_arr, janet_cstringv(argv[i]));
    }
    janet_table_put(env, janet_ckeywordv("args"), janet_wrap_array(args_arr));

    Janet eval_out = janet_wrap_nil();
    int err = janet_dostring(env, (const char *)kikko_fido2_broker_janet_src,
                             "kikko-fido2-broker.janet", &eval_out);
    if (err != 0) {
        janet_gcunroot(janet_wrap_table(env));
        janet_deinit();
        return 1;
    }

    Janet main_fn = janet_wrap_nil();
    janet_resolve(env, janet_csymbol("main"), &main_fn);
    int rc = 0;
    if (janet_checktype(main_fn, JANET_FUNCTION)) {
        JanetFiber *fiber = janet_fiber(janet_unwrap_function(main_fn), 64,
                                        args_arr->count, args_arr->data);
        fiber->env = env;
        janet_gcroot(janet_wrap_fiber(fiber));

        Janet call_out = janet_wrap_nil();
        JanetSignal sig = janet_continue(fiber, janet_wrap_nil(), &call_out);
        if (sig != JANET_SIGNAL_OK) {
            janet_stacktrace(fiber, call_out);
            rc = 1;
        } else if (janet_checkint(call_out)) {
            rc = janet_unwrap_integer(call_out);
        }
        janet_gcunroot(janet_wrap_fiber(fiber));
    }

    janet_gcunroot(janet_wrap_table(env));
    janet_deinit();
    return rc;
}
