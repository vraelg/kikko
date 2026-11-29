/* resources/c/kikko-vm-cli-main.c
 * =============================================================================
 * Kikko Static-PIE musl Embedded-Janet VM Runtime, Tools & AF_VSOCK IPC Binary
 * =============================================================================
 * Compiled twice by `pkgs/ipc-helpers.nix` (`allowedReferences = []`, static-PIE):
 *
 *   1. Host `kikko-vm-cli` (default):
 *        - `start-ai-vm-instance` / `start-kikko-app-vm-instance` /
 *          `kikko-vm-cli --mode={prepare-closure-store|gc-closure-stores|acpi-stop}`
 *          -> `resources/bin/kikko-vm-launch.janet`
 *        - `kikko-app` / `vmgui` / `vmshell` / `vmfind` / `vmf`
 *          -> `resources/bin/kikko-vm-tools.janet`
 *        - `kikko-broker` / `kikko-clip` / `kikko-vm-cli --mode=unix-bridge`
 *          -> `resources/bin/kikko-vsock-cli.janet`
 *
 *   2. Guest `kikko-guest-ipc` (`-DKIKKO_GUEST_IPC_ONLY`):
 *        - `kikko-open` / `kikko-clip` / `kikko-guest-clip-daemon`
 *          -> `resources/bin/kikko-guest-ipc.janet`
 *        Zero Host VM launcher/tooling code linked into Guest VM closures.
 *
 * Exposes `:kikko-vm-sys` on the Janet core environment with direct Linux syscalls:
 *   - `sysinfo(2)`, `sysconf(_SC_NPROCESSORS_ONLN)`, `geteuid(2)`
 *   - `stat(2)`/`lstat(2)` + TOCTOU-free root-owned file reader (`open` + `fstat`)
 *   - `flock(2)` advisory locking, `kill(2)` + `/proc/<pid>/cmdline` verification
 *   - `inotify(7)` + `poll(2)` race-free path/socket/directory waiter (supports dev:ino change)
 *   - `execv(3)`, `spawn-detached` (with `setsid`, `umask`, `cwd`, `env`, optional `wait-dir`),
 *     and signal-forwarding `supervise` (reaping helper daemons on VM exit/SIGTERM)
 *   - Direct `AF_VSOCK` & `AF_UNIX` stream client/server + Cloud Hypervisor `CONNECT <port>\n`
 *     + bounded line/byte I/O (4 MiB clipboard cap, exact post-`\n` cursor preservation)
 *   - Raw-TTY `AF_UNIX` console attach (`ioctl(TIOCGWINSZ)`, `cfmakeraw`, `poll`, `Ctrl+]`)
 *   - Forking `AF_UNIX` -> `AF_UNIX`/`EXEC` bridge daemon for Cloud Hypervisor sidecars
 * =============================================================================
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysinfo.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include <janet.h>
#include "kikko-secbuf.h"

#ifdef KIKKO_GUEST_IPC_ONLY
#include "kikko-guest-ipc-src.h"
#else
#include "kikko-vm-cli-src.h"
#endif

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static const char *path_basename(const char *p) {
    if (!p) return "";
    const char *slash = strrchr(p, '/');
    return slash ? (slash + 1) : p;
}

static int parse_int_arg(Janet v, int64_t *out) {
    if (!janet_checktype(v, JANET_NUMBER)) return 0;
    double d = janet_unwrap_number(v);
    /* (double)INT64_MAX rounds up to 2^63; strict `<` avoids C11 signed overflow UB */
    if (d != d || d < (double)INT64_MIN || d >= (double)INT64_MAX) return 0;
    int64_t i = (int64_t)d;
    if ((double)i != d) return 0;
    *out = i;
    return 1;
}

static int clamp_int(int64_t v, int lo, int hi) {
    if (v < (int64_t)lo) return lo;
    if (v > (int64_t)hi) return hi;
    return (int)v;
}

static int write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == ENOTSOCK) {
                w = write(fd, buf + off, len - off);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    return -1;
                }
            } else {
                return -1;
            }
        }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}

static int wait_fd_event(int fd, short events, int timeout_ms) {
    if (timeout_ms == 0) {
        for (;;) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = events;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, 0);
            if (pr < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            return pr > 0 ? 1 : 0;
        }
    }
    uint64_t deadline = (timeout_ms > 0) ? (monotonic_ms() + (uint64_t)timeout_ms) : 0;
    for (;;) {
        int rem = -1;
        if (timeout_ms > 0) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) return 0;
            uint64_t diff = deadline - now;
            rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
        }
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = events;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) return 0;
        return 1;
    }
}

static int connect_with_timeout(int fd, const struct sockaddr *sa, socklen_t salen, int timeout_ms) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return -1;

    uint64_t deadline = (timeout_ms >= 0) ? (monotonic_ms() + (uint64_t)timeout_ms) : 0;
    int rc;
    for (;;) {
        rc = connect(fd, sa, salen);
        if (rc == 0) break;
        if (errno == EINTR) continue;
        if (errno == EAGAIN && sa->sa_family == AF_UNIX) {
            /* Non-blocking AF_UNIX returns EAGAIN when the listen backlog is momentarily full */
            if (timeout_ms >= 0) {
                uint64_t now = monotonic_ms();
                if (now >= deadline) {
                    errno = ETIMEDOUT;
                    return -1;
                }
            }
            struct timespec ts = {0, 10000000L};
            nanosleep(&ts, NULL);
            continue;
        }
        if (errno != EINPROGRESS) {
            return -1;
        }
        int rem = -1;
        if (timeout_ms >= 0) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) {
                errno = ETIMEDOUT;
                return -1;
            }
            uint64_t diff = deadline - now;
            rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
        }
        int wr = wait_fd_event(fd, POLLOUT, rem);
        if (wr <= 0) {
            if (wr == 0) errno = ETIMEDOUT;
            return -1;
        }
        int so_err = 0;
        socklen_t elen = sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &elen) < 0) return -1;
        if (so_err != 0) {
            errno = so_err;
            return -1;
        }
        break;
    }
    if (fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) < 0) return -1;
    return 0;
}

static int check_stat_matches_want(const char *path, const struct stat *st, const char *want_type,
                                   int has_old, uint64_t old_dev, uint64_t old_ino) {
    if (strcmp(want_type, "socket") == 0) {
        if (!S_ISSOCK(st->st_mode)) return 0;
    } else if (strcmp(want_type, "directory") == 0) {
        if (!S_ISDIR(st->st_mode)) return 0;
    } else if (strcmp(want_type, "writable-dir") == 0) {
        if (!S_ISDIR(st->st_mode)) return 0;
        if (access(path, W_OK | X_OK) != 0) return 0;
    } else if (strcmp(want_type, "file") == 0 || strcmp(want_type, "regular") == 0) {
        if (!S_ISREG(st->st_mode)) return 0;
    }
    if (has_old) {
        if ((uint64_t)st->st_dev == old_dev && (uint64_t)st->st_ino == old_ino) {
            return 0;
        }
    }
    return 1;
}

/* Race-free inotify(7) + poll(2) waiter for a socket/directory/writable-dir/file (optional dev:ino change) */
static int wait_path_inotify(const char *path, const char *want_type, int timeout_ms,
                             int has_old, uint64_t old_dev, uint64_t old_ino) {
    struct stat st;
    if (lstat(path, &st) == 0 && check_stat_matches_want(path, &st, want_type, has_old, old_dev, old_ino)) {
        return 1;
    }
    if (timeout_ms <= 0) return 0;

    char parent[PATH_MAX];
    size_t plen = strlen(path);
    if (plen == 0 || plen >= sizeof(parent)) return 0;
    memcpy(parent, path, plen + 1);
    while (plen > 1 && parent[plen - 1] == '/') {
        parent[--plen] = '\0';
    }
    char *slash = strrchr(parent, '/');
    if (!slash) {
        parent[0] = '.';
        parent[1] = '\0';
    } else if (slash == parent) {
        parent[1] = '\0';
    } else {
        *slash = '\0';
    }

    int want_wdir = (strcmp(want_type, "writable-dir") == 0);
    uint64_t deadline = monotonic_ms() + (uint64_t)timeout_ms;
    int ifd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    int wd = -1;
    int self_wd = -1;
    if (ifd >= 0) {
        wd = inotify_add_watch(ifd, parent,
                               IN_CREATE | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
        if (want_wdir) {
            self_wd = inotify_add_watch(ifd, path, IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
        }
    }

    /* Check again immediately AFTER arming watches to close the setup race window */
    if (lstat(path, &st) == 0 && check_stat_matches_want(path, &st, want_type, has_old, old_dev, old_ino)) {
        if (ifd >= 0) close(ifd);
        return 1;
    }

    uint8_t evbuf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
    for (;;) {
        uint64_t now = monotonic_ms();
        if (now >= deadline) {
            if (ifd >= 0) close(ifd);
            return 0;
        }
        uint64_t rem64 = deadline - now;
        int rem = (rem64 > 250ULL) ? 250 : (int)rem64;

        if (ifd >= 0 && (wd >= 0 || self_wd >= 0)) {
            struct pollfd pfd;
            pfd.fd = ifd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, rem);
            if (pr > 0) {
                for (;;) {
                    ssize_t nr = read(ifd, evbuf, sizeof(evbuf));
                    if (nr <= 0) break;
                    size_t off = 0;
                    while (off + sizeof(struct inotify_event) <= (size_t)nr) {
                        struct inotify_event ev;
                        memcpy(&ev, evbuf + off, sizeof(ev));
                        if (ev.mask & (IN_DELETE_SELF | IN_MOVE_SELF | IN_IGNORED)) {
                            if (ev.wd == wd) wd = -1;
                            if (ev.wd == self_wd) self_wd = -1;
                        }
                        off += sizeof(struct inotify_event) + ev.len;
                    }
                }
            }
            if (wd < 0) {
                wd = inotify_add_watch(ifd, parent,
                                       IN_CREATE | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
            }
            if (want_wdir && self_wd < 0) {
                self_wd = inotify_add_watch(ifd, path, IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
            }
        } else {
            struct timespec ts;
            int slp = (rem > 50) ? 50 : rem;
            ts.tv_sec = slp / 1000;
            ts.tv_nsec = (long)(slp % 1000) * 1000000L;
            nanosleep(&ts, NULL);
            if (ifd >= 0 && wd < 0) {
                wd = inotify_add_watch(ifd, parent,
                                       IN_CREATE | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
            }
            if (ifd >= 0 && want_wdir && self_wd < 0) {
                self_wd = inotify_add_watch(ifd, path, IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
            }
        }

        if (lstat(path, &st) == 0 && check_stat_matches_want(path, &st, want_type, has_old, old_dev, old_ino)) {
            if (ifd >= 0) close(ifd);
            return 1;
        }
    }
}

/* =============================================================================
 * Janet C Functions Exposed Under `:kikko-vm-sys`
 * ============================================================================= */

static Janet c_euid(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return janet_wrap_number((double)geteuid());
}

static Janet c_username(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    uid_t uid = geteuid();
    struct passwd *pw = getpwuid(uid);
    if (pw && pw->pw_name) {
        return janet_cstringv(pw->pw_name);
    }
    char buf[32];
    snprintf(buf, sizeof(buf), "%lu", (unsigned long)uid);
    return janet_cstringv(buf);
}

static Janet c_sysinfo_mem_kib(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    struct sysinfo si;
    if (sysinfo(&si) != 0) return janet_wrap_nil();
    uint64_t unit = (si.mem_unit > 0) ? (uint64_t)si.mem_unit : 1ULL;
    uint64_t kib = ((uint64_t)si.totalram / 1024ULL) * unit +
                   (((uint64_t)si.totalram % 1024ULL) * unit) / 1024ULL;
    return janet_wrap_number((double)kib);
}

static Janet c_nproc(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) n = 1;
    return janet_wrap_number((double)n);
}

static Janet c_file_stat(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path = janet_getcstring(argv, 0);
    int use_lstat = (argc >= 2) ? janet_truthy(argv[1]) : 0;
    struct stat st;
    int rc = use_lstat ? lstat(path, &st) : stat(path, &st);
    if (rc != 0) return janet_wrap_nil();

    const char *kind = "other";
    if (S_ISREG(st.st_mode)) kind = "regular";
    else if (S_ISDIR(st.st_mode)) kind = "directory";
    else if (S_ISSOCK(st.st_mode)) kind = "socket";
    else if (S_ISLNK(st.st_mode)) kind = "symlink";
    else if (S_ISCHR(st.st_mode)) kind = "char";
    else if (S_ISBLK(st.st_mode)) kind = "block";
    else if (S_ISFIFO(st.st_mode)) kind = "fifo";

    JanetKV *out = janet_struct_begin(7);
    janet_struct_put(out, janet_ckeywordv("type"), janet_ckeywordv(kind));
    janet_struct_put(out, janet_ckeywordv("uid"),  janet_wrap_number((double)st.st_uid));
    janet_struct_put(out, janet_ckeywordv("gid"),  janet_wrap_number((double)st.st_gid));
    janet_struct_put(out, janet_ckeywordv("mode"), janet_wrap_number((double)(st.st_mode & 07777)));
    janet_struct_put(out, janet_ckeywordv("size"), janet_wrap_number((double)st.st_size));
    janet_struct_put(out, janet_ckeywordv("dev"),  janet_wrap_number((double)st.st_dev));
    janet_struct_put(out, janet_ckeywordv("ino"),  janet_wrap_number((double)st.st_ino));
    return janet_wrap_struct(janet_struct_end(out));
}

/* TOCTOU-free root-owned file reader: opens first (following NixOS /etc symlinks),
 * then verifies `fstat` `S_ISREG && uid == 0 && gid == 0 && (mode & 0022) == 0`. */
static Janet c_read_root_file(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return janet_wrap_nil();

    struct stat st;
    if (fstat(fd, &st) != 0 ||
        !S_ISREG(st.st_mode) ||
        st.st_uid != 0 ||
        st.st_gid != 0 ||
        (st.st_mode & 0022) != 0 ||
        st.st_size > (off_t)(2 * 1024 * 1024)) {
        close(fd);
        return janet_wrap_nil();
    }

    JanetBuffer *buf = janet_buffer((int32_t)(st.st_size > 0 ? st.st_size : 256));
    uint8_t chunk[8192];
    size_t total = 0;
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return janet_wrap_nil();
        }
        if (n == 0) break;
        total += (size_t)n;
        if (total > 2U * 1024U * 1024U) {
            close(fd);
            return janet_wrap_nil();
        }
        janet_buffer_push_bytes(buf, chunk, (int32_t)n);
    }
    close(fd);
    return janet_wrap_string(janet_string(buf->data, buf->count));
}

/* Bounded, symlink-safe regular-file reader (`O_NOFOLLOW | O_NONBLOCK`) for VM-owned runtime snapshots (`booted.jdn`). */
static Janet c_read_bounded_file(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    const char *path = janet_getcstring(argv, 0);
    int64_t maxb = 262144;
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &maxb) || maxb < 1 || maxb > (4 * 1024 * 1024)) {
            janet_panic("read-bounded-file: max-bytes must be 1..4MiB");
        }
    }
    int nofollow = (argc >= 3) ? janet_truthy(argv[2]) : 1;
    int flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (nofollow ? O_NOFOLLOW : 0);
    int fd = open(path, flags);
    if (fd < 0) return janet_wrap_nil();

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size > (off_t)maxb) {
        close(fd);
        return janet_wrap_nil();
    }

    JanetBuffer *buf = janet_buffer((int32_t)(st.st_size > 0 ? st.st_size : 256));
    uint8_t chunk[8192];
    size_t total = 0;
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return janet_wrap_nil();
        }
        if (n == 0) break;
        total += (size_t)n;
        if (total > (size_t)maxb) {
            close(fd);
            return janet_wrap_nil();
        }
        janet_buffer_push_bytes(buf, chunk, (int32_t)n);
    }
    close(fd);
    return janet_wrap_string(janet_string(buf->data, buf->count));
}

static Janet c_flock_lock(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return janet_wrap_nil();
    while (flock(fd, LOCK_EX) < 0) {
        if (errno == EINTR) continue;
        close(fd);
        return janet_wrap_nil();
    }
    return janet_wrap_number((double)fd);
}

static Janet c_flock_unlock(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int64_t fd64 = -1;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) {
        return janet_wrap_false();
    }
    int fd = (int)fd64;
    (void)flock(fd, LOCK_UN);
    return janet_wrap_boolean(close(fd) == 0);
}

static Janet c_kill_pid(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int64_t pid64 = 0;
    int64_t sig64 = 0;
    if (!parse_int_arg(argv[0], &pid64) || pid64 <= 0 || pid64 > INT_MAX) {
        return janet_wrap_false();
    }
    if (argc >= 2) {
        if (!parse_int_arg(argv[1], &sig64) || sig64 < 0 || sig64 > 64) {
            return janet_wrap_false();
        }
    }
    return janet_wrap_boolean(kill((pid_t)pid64, (int)sig64) == 0);
}

static Janet c_proc_cmdline(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int64_t pid64 = 0;
    if (!parse_int_arg(argv[0], &pid64) || pid64 <= 0 || pid64 > INT_MAX) {
        return janet_wrap_nil();
    }
    char path[64];
    snprintf(path, sizeof(path), "/proc/%ld/cmdline", (long)pid64);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return janet_wrap_nil();

    uint8_t buf[65536];
    size_t total = 0;
    while (total < sizeof(buf)) {
        ssize_t n = read(fd, buf + total, sizeof(buf) - total);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return janet_wrap_nil();
        }
        if (n == 0) break;
        total += (size_t)n;
    }
    close(fd);
    if (total == 0) return janet_wrap_nil();

    JanetArray *arr = janet_array(8);
    size_t start = 0;
    for (size_t i = 0; i < total; i++) {
        if (buf[i] == 0) {
            janet_array_push(arr, janet_wrap_string(janet_string(buf + start, (int32_t)(i - start))));
            start = i + 1;
        }
    }
    if (start < total) {
        janet_array_push(arr, janet_wrap_string(janet_string(buf + start, (int32_t)(total - start))));
    }
    return janet_wrap_tuple(janet_tuple_n(arr->data, arr->count));
}

static Janet c_wait_path(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 5);
    const char *path = janet_getcstring(argv, 0);
    const char *want = (const char *)janet_getkeyword(argv, 1);
    int64_t tms = 0;
    if (!parse_int_arg(argv[2], &tms) || tms < 0 || tms > 300000) {
        janet_panic("wait-path: timeout-ms must be 0..300000");
    }
    int has_old = 0;
    uint64_t old_dev = 0;
    uint64_t old_ino = 0;
    if (argc >= 5 && !janet_checktype(argv[3], JANET_NIL) && !janet_checktype(argv[4], JANET_NIL)) {
        int64_t d64 = 0, i64 = 0;
        if (parse_int_arg(argv[3], &d64) && parse_int_arg(argv[4], &i64)) {
            has_old = 1;
            old_dev = (uint64_t)d64;
            old_ino = (uint64_t)i64;
        }
    }
    int ok = wait_path_inotify(path, want, (int)tms, has_old, old_dev, old_ino);
    return janet_wrap_boolean(ok > 0);
}

static char **janet_argv_to_c(Janet arg_seq, const char *prog, int *out_argc) {
    JanetView view = janet_getindexed(&arg_seq, 0);
    int count = (int)view.len;
    char **out = (char **)calloc((size_t)count + 2, sizeof(char *));
    if (!out) janet_panic("out of memory");
    if (count == 0) {
        out[0] = (char *)prog;
        out[1] = NULL;
        *out_argc = 1;
        return out;
    }
    for (int i = 0; i < count; i++) {
        if (!janet_checktype(view.items[i], JANET_STRING)) {
            free(out);
            janet_panic("argv elements must be strings");
        }
        out[i] = (char *)janet_unwrap_string(view.items[i]);
    }
    out[count] = NULL;
    *out_argc = count;
    return out;
}

typedef struct {
    const char *key;
    const char *val; /* NULL means unsetenv */
} EnvChange;

static EnvChange *extract_env_changes(Janet env_val, size_t *out_count) {
    *out_count = 0;
    if (janet_checktype(env_val, JANET_NIL)) return NULL;
    JanetDictView dict = janet_getdictionary(&env_val, 0);
    if (dict.len <= 0) return NULL;
    EnvChange *arr = (EnvChange *)calloc((size_t)dict.len, sizeof(EnvChange));
    if (!arr) janet_panic("out of memory");
    size_t n = 0;
    for (int32_t i = 0; i < dict.cap && n < (size_t)dict.len; i++) {
        if (janet_checktype(dict.kvs[i].key, JANET_NIL)) continue;
        const char *k = NULL;
        if (janet_checktype(dict.kvs[i].key, JANET_STRING)) {
            k = (const char *)janet_unwrap_string(dict.kvs[i].key);
        } else if (janet_checktype(dict.kvs[i].key, JANET_KEYWORD)) {
            k = (const char *)janet_unwrap_keyword(dict.kvs[i].key);
        } else {
            continue;
        }
        if (janet_checktype(dict.kvs[i].value, JANET_NIL)) {
            arr[n].key = k;
            arr[n].val = NULL;
            n++;
        } else if (janet_checktype(dict.kvs[i].value, JANET_STRING)) {
            arr[n].key = k;
            arr[n].val = (const char *)janet_unwrap_string(dict.kvs[i].value);
            n++;
        }
    }
    *out_count = n;
    return arr;
}

static void apply_env_changes(const EnvChange *changes, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (changes[i].val == NULL) {
            unsetenv(changes[i].key);
        } else {
            setenv(changes[i].key, changes[i].val, 1);
        }
    }
}

static Janet c_execv(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 4);
    const char *prog = janet_getcstring(argv, 0);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[1], prog, &c_argc);
    (void)c_argc;
    size_t nenv = 0;
    EnvChange *env_changes = NULL;
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        env_changes = extract_env_changes(argv[2], &nenv);
    }
    if (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) {
        int64_t um = 0;
        if (parse_int_arg(argv[3], &um) && um >= 0 && um <= 0777) {
            umask((mode_t)um);
        }
    }
    apply_env_changes(env_changes, nenv);
    free(env_changes);
    execv(prog, c_argv);
    int err = errno;
    free(c_argv);
    janet_panicf("execv(%s) failed: %s", prog, strerror(err));
    return janet_wrap_nil();
}

static Janet c_spawn_detached(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *prog = janet_getcstring(argv, 0);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[1], prog, &c_argc);
    (void)c_argc;

    int do_setsid = 1;
    int null_stdio = 1;
    int has_umask = 0;
    mode_t um_val = 0027;
    const char *cwd = NULL;
    Janet env_val = janet_wrap_nil();
    const char *wait_dir = NULL;
    int has_old = 0;
    uint64_t old_dev = 0, old_ino = 0;
    int wait_timeout_ms = 60000;

    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        Janet opts = argv[2];
        Janet v;
        v = janet_get(opts, janet_ckeywordv("setsid"));
        if (!janet_checktype(v, JANET_NIL)) do_setsid = janet_truthy(v);
        v = janet_get(opts, janet_ckeywordv("null-stdio"));
        if (!janet_checktype(v, JANET_NIL)) null_stdio = janet_truthy(v);
        v = janet_get(opts, janet_ckeywordv("umask"));
        if (!janet_checktype(v, JANET_NIL)) {
            int64_t u64 = 0;
            if (parse_int_arg(v, &u64) && u64 >= 0 && u64 <= 0777) {
                has_umask = 1;
                um_val = (mode_t)u64;
            }
        }
        v = janet_get(opts, janet_ckeywordv("cwd"));
        if (janet_checktype(v, JANET_STRING)) cwd = (const char *)janet_unwrap_string(v);
        env_val = janet_get(opts, janet_ckeywordv("env"));
        v = janet_get(opts, janet_ckeywordv("wait-dir"));
        if (janet_checktype(v, JANET_STRING)) wait_dir = (const char *)janet_unwrap_string(v);
        v = janet_get(opts, janet_ckeywordv("wait-timeout-ms"));
        if (!janet_checktype(v, JANET_NIL)) {
            int64_t t64 = 0;
            if (parse_int_arg(v, &t64) && t64 > 0 && t64 <= 300000) wait_timeout_ms = (int)t64;
        }
        Janet vd = janet_get(opts, janet_ckeywordv("wait-old-dev"));
        Janet vi = janet_get(opts, janet_ckeywordv("wait-old-ino"));
        if (!janet_checktype(vd, JANET_NIL) && !janet_checktype(vi, JANET_NIL)) {
            int64_t d64 = 0, i64 = 0;
            if (parse_int_arg(vd, &d64) && parse_int_arg(vi, &i64)) {
                has_old = 1;
                old_dev = (uint64_t)d64;
                old_ino = (uint64_t)i64;
            }
        }
    }

    size_t nenv = 0;
    EnvChange *env_changes = extract_env_changes(env_val, &nenv);

    /* When `do_setsid` is true (detached daemons, URL opens, Guest apps, Guest waypipe),
     * double-fork via an O_CLOEXEC pipe so PID 1 automatically reaps the grandchild and
     * long-running Host/Guest daemons never leak zombies or deadlock on `kill(zombie, 0)`. */
    int pfd[2] = {-1, -1};
    if (do_setsid && pipe2(pfd, O_CLOEXEC) != 0) {
        free(env_changes);
        free(c_argv);
        return janet_wrap_nil();
    }

    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0) {
        if (pfd[0] >= 0) close(pfd[0]);
        if (pfd[1] >= 0) close(pfd[1]);
        free(env_changes);
        free(c_argv);
        return janet_wrap_nil();
    }
    if (pid == 0) {
        if (do_setsid) {
            close(pfd[0]);
            (void)setsid();
            pid_t gpid = fork();
            if (gpid < 0) {
                pid_t neg = -1;
                if (write(pfd[1], &neg, sizeof(neg)) < 0) { /* best-effort */ }
                close(pfd[1]);
                _exit(1);
            }
            if (gpid > 0) {
                if (write(pfd[1], &gpid, sizeof(gpid)) < 0) { /* best-effort */ }
                close(pfd[1]);
                _exit(0);
            }
            close(pfd[1]);
        }
        signal(SIGPIPE, SIG_DFL);
        if (has_umask) umask(um_val);
        if (cwd && chdir(cwd) != 0) { /* best-effort */ }
        if (null_stdio) {
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                (void)dup2(devnull, STDIN_FILENO);
                (void)dup2(devnull, STDOUT_FILENO);
                (void)dup2(devnull, STDERR_FILENO);
                if (devnull > 2) close(devnull);
            }
        }
        apply_env_changes(env_changes, nenv);
        if (wait_dir) {
            if (wait_path_inotify(wait_dir, "writable-dir", wait_timeout_ms,
                                  has_old, old_dev, old_ino) <= 0) {
                _exit(1);
            }
        }
        execv(prog, c_argv);
        _exit(127);
    }

    free(env_changes);
    free(c_argv);

    if (do_setsid) {
        close(pfd[1]);
        pid_t gpid = -1;
        size_t got = 0;
        uint8_t *gp = (uint8_t *)&gpid;
        while (got < sizeof(gpid)) {
            ssize_t nr = read(pfd[0], gp + got, sizeof(gpid) - got);
            if (nr < 0) {
                if (errno == EINTR) continue;
                gpid = -1;
                break;
            }
            if (nr == 0) {
                gpid = -1;
                break;
            }
            got += (size_t)nr;
        }
        close(pfd[0]);
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        if (gpid <= 0) return janet_wrap_nil();
        return janet_wrap_number((double)gpid);
    }
    return janet_wrap_number((double)pid);
}

static volatile sig_atomic_t g_supervise_child = 0;
static volatile sig_atomic_t g_supervise_sig = 0;

static void on_supervise_signal(int sig) {
    g_supervise_sig = sig;
    pid_t c = (pid_t)g_supervise_child;
    if (c > 0) {
        (void)kill(c, sig);
    }
}

/* Supervise main VM/GUI process alongside helper daemon PIDs:
 * - If helper-pids is empty, direct execv (zero wrapper process).
 * - Otherwise installs SIGTERM/SIGINT/SIGHUP before fork, forwards signals to main child,
 *   waits for main exit, keeps handlers active while tearing down helpers (SIGTERM -> 1.5s -> SIGKILL),
 *   and returns main exit status. */
static Janet c_supervise(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    const char *prog = janet_getcstring(argv, 0);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[1], prog, &c_argc);
    (void)c_argc;

    JanetView hview = janet_getindexed(argv, 2);
    size_t nhelpers = (size_t)hview.len;
    pid_t *helpers = NULL;
    if (nhelpers > 0) {
        helpers = (pid_t *)calloc(nhelpers, sizeof(pid_t));
        if (!helpers) {
            free(c_argv);
            janet_panic("out of memory");
        }
        for (size_t i = 0; i < nhelpers; i++) {
            int64_t p64 = 0;
            if (parse_int_arg(hview.items[i], &p64) && p64 > 0 && p64 <= INT_MAX) {
                helpers[i] = (pid_t)p64;
            }
        }
    }

    Janet env_val = (argc >= 4) ? argv[3] : janet_wrap_nil();
    size_t nenv = 0;
    EnvChange *env_changes = extract_env_changes(env_val, &nenv);

    if (nhelpers == 0) {
        apply_env_changes(env_changes, nenv);
        free(env_changes);
        execv(prog, c_argv);
        int err = errno;
        free(c_argv);
        janet_panicf("supervise execv(%s) failed: %s", prog, strerror(err));
    }

    g_supervise_child = 0;
    g_supervise_sig = 0;
    struct sigaction sa, old_term, old_int, old_hup;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_supervise_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, &old_term);
    sigaction(SIGINT, &sa, &old_int);
    sigaction(SIGHUP, &sa, &old_hup);

    fflush(NULL);
    pid_t child = fork();
    if (child < 0) {
        for (size_t i = 0; i < nhelpers; i++) {
            if (helpers[i] > 0) (void)kill(helpers[i], SIGTERM);
        }
        sigaction(SIGTERM, &old_term, NULL);
        sigaction(SIGINT, &old_int, NULL);
        sigaction(SIGHUP, &old_hup, NULL);
        free(env_changes);
        free(helpers);
        free(c_argv);
        return janet_wrap_number(1.0);
    }
    if (child == 0) {
        sigaction(SIGTERM, &old_term, NULL);
        sigaction(SIGINT, &old_int, NULL);
        sigaction(SIGHUP, &old_hup, NULL);
        signal(SIGPIPE, SIG_DFL);
        apply_env_changes(env_changes, nenv);
        execv(prog, c_argv);
        _exit(127);
    }
    free(env_changes);
    free(c_argv);

    g_supervise_child = child;
    if (g_supervise_sig != 0) {
        (void)kill(child, (int)g_supervise_sig);
    }

    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno == EINTR) continue;
        status = 1 << 8;
        break;
    }

    /* Keep signal handlers active during helper teardown so a second SIGTERM/SIGINT
     * cannot abort helper SIGKILL cleanup or caller socket unlinking. */
    g_supervise_child = 0;

    for (size_t i = 0; i < nhelpers; i++) {
        if (helpers[i] > 0) (void)kill(helpers[i], SIGTERM);
    }
    uint64_t deadline = monotonic_ms() + 1500ULL;
    for (;;) {
        int alive = 0;
        for (size_t i = 0; i < nhelpers; i++) {
            if (helpers[i] <= 0) continue;
            pid_t w = waitpid(helpers[i], NULL, WNOHANG);
            if (w == helpers[i] || (w < 0 && errno == ECHILD)) {
                helpers[i] = 0;
            } else {
                alive++;
            }
        }
        if (alive == 0 || monotonic_ms() >= deadline) break;
        struct timespec ts = {0, 25000000L};
        nanosleep(&ts, NULL);
    }
    for (size_t i = 0; i < nhelpers; i++) {
        if (helpers[i] > 0) {
            (void)kill(helpers[i], SIGKILL);
            while (waitpid(helpers[i], NULL, 0) < 0 && errno == EINTR) {}
        }
    }
    free(helpers);

    sigaction(SIGTERM, &old_term, NULL);
    sigaction(SIGINT, &old_int, NULL);
    sigaction(SIGHUP, &old_hup, NULL);

    int exit_code = 1;
    if (WIFEXITED(status)) exit_code = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) exit_code = 128 + WTERMSIG(status);
    return janet_wrap_number((double)exit_code);
}

/* =============================================================================
 * Direct AF_VSOCK & AF_UNIX Socket Primitives (Zero `socat`)
 * ============================================================================= */

static Janet c_vsock_connect(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    int64_t cid64 = 0, port64 = 0, tms = 5000;
    if (!parse_int_arg(argv[0], &cid64) || cid64 < 0 || cid64 > (int64_t)UINT32_MAX) return janet_wrap_nil();
    if (!parse_int_arg(argv[1], &port64) || port64 < 0 || port64 > (int64_t)UINT32_MAX) return janet_wrap_nil();
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        if (!parse_int_arg(argv[2], &tms) || tms < 0) tms = 5000;
    }

    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return janet_wrap_nil();

    struct sockaddr_vm svm;
    memset(&svm, 0, sizeof(svm));
    svm.svm_family = AF_VSOCK;
    svm.svm_cid = (unsigned int)cid64;
    svm.svm_port = (unsigned int)port64;

    if (connect_with_timeout(fd, (struct sockaddr *)&svm, sizeof(svm), clamp_int(tms, 0, INT_MAX)) != 0) {
        close(fd);
        return janet_wrap_nil();
    }
    return janet_wrap_number((double)fd);
}

static Janet c_vsock_listen(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int64_t port64 = 0, backlog = 32;
    if (!parse_int_arg(argv[0], &port64) || port64 <= 0 || port64 > (int64_t)UINT32_MAX) return janet_wrap_nil();
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &backlog) || backlog < 1) backlog = 32;
    }

    int fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return janet_wrap_nil();

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_vm svm;
    memset(&svm, 0, sizeof(svm));
    svm.svm_family = AF_VSOCK;
    svm.svm_cid = VMADDR_CID_ANY;
    svm.svm_port = (unsigned int)port64;

    if (bind(fd, (struct sockaddr *)&svm, sizeof(svm)) < 0) {
        close(fd);
        return janet_wrap_nil();
    }
    if (listen(fd, clamp_int(backlog, 1, 4096)) < 0) {
        close(fd);
        return janet_wrap_nil();
    }
    return janet_wrap_number((double)fd);
}

static Janet c_vsock_accept(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int64_t lfd64 = -1, tms = -1;
    if (!parse_int_arg(argv[0], &lfd64) || lfd64 < 0 || lfd64 > INT_MAX) return janet_wrap_nil();
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &tms)) tms = -1;
    }

    if (tms >= 0) {
        int wr = wait_fd_event((int)lfd64, POLLIN, clamp_int(tms, 0, INT_MAX));
        if (wr == 0) return janet_ckeywordv("timeout");
        if (wr < 0) return janet_wrap_nil();
    }

    struct sockaddr_vm peer;
    socklen_t plen = sizeof(peer);
    memset(&peer, 0, sizeof(peer));
    int cfd;
    do {
        cfd = accept4((int)lfd64, (struct sockaddr *)&peer, &plen, SOCK_CLOEXEC);
    } while (cfd < 0 && errno == EINTR);
    if (cfd < 0) return janet_wrap_nil();

    if (plen < (socklen_t)offsetof(struct sockaddr_vm, svm_flags) || peer.svm_family != AF_VSOCK) {
        close(cfd);
        return janet_wrap_nil();
    }

    JanetKV *out = janet_struct_begin(3);
    janet_struct_put(out, janet_ckeywordv("fd"),   janet_wrap_number((double)cfd));
    janet_struct_put(out, janet_ckeywordv("cid"),  janet_wrap_number((double)peer.svm_cid));
    janet_struct_put(out, janet_ckeywordv("port"), janet_wrap_number((double)peer.svm_port));
    return janet_wrap_struct(janet_struct_end(out));
}

static int connect_unix_raw(const char *path, int timeout_ms) {
    if (!path || strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, path, strlen(path) + 1);
    if (connect_with_timeout(fd, (struct sockaddr *)&sun, sizeof(sun), timeout_ms) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static Janet c_unix_connect(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path = janet_getcstring(argv, 0);
    int64_t tms = 5000;
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &tms) || tms < 0) tms = 5000;
    }
    int fd = connect_unix_raw(path, clamp_int(tms, 0, INT_MAX));
    if (fd < 0) return janet_wrap_nil();
    return janet_wrap_number((double)fd);
}

static int listen_unix_raw(const char *path, mode_t mode, int backlog) {
    if (!path || strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    struct sockaddr_un sun;
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    memcpy(sun.sun_path, path, strlen(path) + 1);

    /* Linux AF_UNIX bind() atomically applies 0777 & ~umask to the socket inode;
     * omit post-bind chmod(path, mode) which follows symlinks inside VM-owned dirs. */
    (void)unlink(path);
    mode_t old_um = umask((mode_t)(~mode) & 0777);
    int brc = bind(fd, (struct sockaddr *)&sun, sizeof(sun));
    umask(old_um);
    if (brc < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, backlog) < 0) {
        close(fd);
        (void)unlink(path);
        return -1;
    }
    return fd;
}

static Janet c_unix_listen(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    const char *path = janet_getcstring(argv, 0);
    int64_t mode64 = 0660, backlog = 32;
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &mode64) || mode64 < 0 || mode64 > 0777) mode64 = 0660;
    }
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        if (!parse_int_arg(argv[2], &backlog) || backlog < 1) backlog = 32;
    }
    int fd = listen_unix_raw(path, (mode_t)mode64, clamp_int(backlog, 1, 4096));
    if (fd < 0) return janet_wrap_nil();
    return janet_wrap_number((double)fd);
}

static Janet c_unix_accept(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    int64_t lfd64 = -1, tms = -1;
    if (!parse_int_arg(argv[0], &lfd64) || lfd64 < 0 || lfd64 > INT_MAX) return janet_wrap_nil();
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (!parse_int_arg(argv[1], &tms)) tms = -1;
    }
    if (tms >= 0) {
        int wr = wait_fd_event((int)lfd64, POLLIN, clamp_int(tms, 0, INT_MAX));
        if (wr == 0) return janet_ckeywordv("timeout");
        if (wr < 0) return janet_wrap_nil();
    }
    int cfd;
    do {
        cfd = accept4((int)lfd64, NULL, NULL, SOCK_CLOEXEC);
    } while (cfd < 0 && errno == EINTR);
    if (cfd < 0) return janet_wrap_nil();
    return janet_wrap_number((double)cfd);
}

/* Exact 1-byte-at-a-time line reader leaving post-`\n` payload bytes untouched in kernel buffer.
 * Returns 1 on complete line (newline or EOF), 0 on immediate EOF, -1 on error/timeout/overlong line. */
static int read_line_raw(int fd, char *out, size_t max_bytes, int timeout_ms, size_t *out_len) {
    uint64_t deadline = (timeout_ms >= 0) ? (monotonic_ms() + (uint64_t)timeout_ms) : 0;
    size_t len = 0;
    int got_term = 0;
    for (;;) {
        if (timeout_ms >= 0) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) return -1;
            uint64_t diff = deadline - now;
            int rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
            int wr = wait_fd_event(fd, POLLIN, rem);
            if (wr <= 0) return -1;
        }
        char ch = 0;
        ssize_t n = read(fd, &ch, 1);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) {
            if (len == 0) return 0;
            got_term = 1;
            break;
        }
        if (ch == '\n') {
            got_term = 1;
            break;
        }
        if (len >= max_bytes) {
            /* Reject overlong unterminated lines rather than leaving trailing garbage in stream */
            return -1;
        }
        out[len++] = ch;
    }
    if (!got_term) return -1;
    if (len > 0 && out[len - 1] == '\r') len--;
    out[len] = '\0';
    *out_len = len;
    return 1;
}

/* Cloud Hypervisor hybrid vsock Unix socket handshake: `CONNECT <port>\n` -> `OK <host_port>\n` */
static int ch_vsock_connect_raw(const char *sock_path, uint32_t port, int timeout_ms) {
    int fd = connect_unix_raw(sock_path, timeout_ms);
    if (fd < 0) return -1;
    char req[64];
    int n = snprintf(req, sizeof(req), "CONNECT %u\n", (unsigned)port);
    if (n <= 0 || write_all_fd(fd, (const uint8_t *)req, (size_t)n) != 0) {
        close(fd);
        return -1;
    }
    char resp[128];
    size_t rlen = 0;
    if (read_line_raw(fd, resp, sizeof(resp) - 1, timeout_ms, &rlen) <= 0 ||
        strncmp(resp, "OK", 2) != 0 ||
        (resp[2] != '\0' && resp[2] != ' ')) {
        close(fd);
        return -1;
    }
    return fd;
}

static Janet c_ch_vsock_connect(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *sock_path = janet_getcstring(argv, 0);
    int64_t port64 = 0, tms = 5000;
    if (!parse_int_arg(argv[1], &port64) || port64 <= 0 || port64 > (int64_t)UINT32_MAX) return janet_wrap_nil();
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        if (!parse_int_arg(argv[2], &tms) || tms < 0) tms = 5000;
    }
    int fd = ch_vsock_connect_raw(sock_path, (uint32_t)port64, clamp_int(tms, 0, INT_MAX));
    if (fd < 0) return janet_wrap_nil();
    return janet_wrap_number((double)fd);
}

static Janet c_fd_write_all(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    int64_t fd64 = -1;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) return janet_wrap_false();
    JanetByteView bytes = janet_getbytes(argv, 1);
    int shut_wr = (argc >= 3) ? janet_truthy(argv[2]) : 0;
    if (bytes.len > 0 && write_all_fd((int)fd64, bytes.bytes, (size_t)bytes.len) != 0) {
        return janet_wrap_false();
    }
    if (shut_wr) {
        (void)shutdown((int)fd64, SHUT_WR);
    }
    return janet_wrap_true();
}

static Janet c_fd_read_line(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    int64_t fd64 = -1, maxb = 4096, tms = 5000;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) return janet_wrap_nil();
    if (!parse_int_arg(argv[1], &maxb) || maxb < 1 || maxb > 65536) maxb = 4096;
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        if (!parse_int_arg(argv[2], &tms)) tms = 5000;
    }
    char *line = (char *)malloc((size_t)maxb + 1);
    if (!line) janet_panic("out of memory");
    size_t out_len = 0;
    int rc = read_line_raw((int)fd64, line, (size_t)maxb, clamp_int(tms, -1, INT_MAX), &out_len);
    if (rc <= 0) {
        free(line);
        return janet_wrap_nil();
    }
    Janet res = janet_wrap_string(janet_string((const uint8_t *)line, (int32_t)out_len));
    free(line);
    return res;
}

static Janet c_fd_read_bounded(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    int64_t fd64 = -1, maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) return janet_wrap_nil();
    if (!parse_int_arg(argv[1], &maxb) || maxb < 0 || maxb > (16 * 1024 * 1024)) {
        janet_panic("fd-read-bounded: max-bytes must be 0..16MiB");
    }
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        if (!parse_int_arg(argv[2], &tms)) tms = 5000;
    }
    int tms_c = clamp_int(tms, -1, INT_MAX);

    JanetBuffer *buf = janet_buffer(maxb < 4096 ? (int32_t)maxb : 4096);
    uint64_t deadline = (tms_c >= 0) ? (monotonic_ms() + (uint64_t)tms_c) : 0;
    uint8_t chunk[16384];
    while ((int64_t)buf->count < maxb) {
        if (tms_c >= 0) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) return janet_wrap_nil();
            uint64_t diff = deadline - now;
            int rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
            int wr = wait_fd_event((int)fd64, POLLIN, rem);
            if (wr <= 0) return janet_wrap_nil();
        }
        size_t want = sizeof(chunk);
        size_t rem = (size_t)(maxb - (int64_t)buf->count);
        if (want > rem) want = rem;
        ssize_t n = read((int)fd64, chunk, want);
        if (n < 0) {
            if (errno == EINTR) continue;
            return janet_wrap_nil();
        }
        if (n == 0) break;
        janet_buffer_push_bytes(buf, chunk, (int32_t)n);
    }
    return janet_wrap_buffer(buf);
}

static Janet c_fd_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int64_t fd64 = -1;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) return janet_wrap_false();
    return janet_wrap_boolean(close((int)fd64) == 0);
}

static Janet c_poll_fds(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    JanetView fds = janet_getindexed(argv, 0);
    int64_t tms = 1000;
    if (!parse_int_arg(argv[1], &tms)) tms = 1000;
    int tms_c = clamp_int(tms, -1, INT_MAX);

    if (fds.len == 0) {
        if (tms_c > 0) {
            struct timespec ts = {(time_t)(tms_c / 1000), (long)((tms_c % 1000) * 1000000L)};
            nanosleep(&ts, NULL);
        }
        return janet_wrap_tuple(janet_tuple_n(NULL, 0));
    }

    struct pollfd *pfds = (struct pollfd *)calloc((size_t)fds.len, sizeof(struct pollfd));
    if (!pfds) janet_panic("out of memory");
    for (int32_t i = 0; i < fds.len; i++) {
        int64_t f64 = -1;
        if (!parse_int_arg(fds.items[i], &f64) || f64 < 0 || f64 > INT_MAX) {
            pfds[i].fd = -1;
        } else {
            pfds[i].fd = (int)f64;
            pfds[i].events = POLLIN;
        }
    }

    int pr;
    do {
        pr = poll(pfds, (nfds_t)fds.len, tms_c);
    } while (pr < 0 && errno == EINTR);

    JanetArray *ready = janet_array(pr > 0 ? pr : 0);
    if (pr > 0) {
        for (int32_t i = 0; i < fds.len; i++) {
            if (pfds[i].revents & (POLLIN | POLLHUP | POLLERR)) {
                janet_array_push(ready, janet_wrap_number((double)pfds[i].fd));
            }
        }
    }
    free(pfds);
    return janet_wrap_tuple(janet_tuple_n(ready->data, ready->count));
}

/* =============================================================================
 * Raw-TTY AF_UNIX Console Attachment (Replaces `socat -,raw,echo=0,escape=0x1d`)
 * ============================================================================= */

static Janet c_tty_size(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) != 0 || ws.ws_row == 0 || ws.ws_col == 0) {
        return janet_wrap_nil();
    }
    Janet pair[2] = {janet_wrap_number((double)ws.ws_row), janet_wrap_number((double)ws.ws_col)};
    return janet_wrap_tuple(janet_tuple_n(pair, 2));
}

static volatile sig_atomic_t g_tty_stop = 0;
static void on_tty_stop(int sig) {
    (void)sig;
    g_tty_stop = 1;
}

static Janet c_unix_tty_attach(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    const char *sock_path = janet_getcstring(argv, 0);
    JanetByteView init_bytes = {NULL, 0};
    int has_init = 0;
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        init_bytes = janet_getbytes(argv, 1);
        has_init = (init_bytes.len > 0);
    }
    int esc_byte = 0x1d; /* Ctrl+] */
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        int64_t e64 = 0x1d;
        if (parse_int_arg(argv[2], &e64) && e64 >= 0 && e64 <= 255) {
            esc_byte = (int)e64;
        }
    }

    int sfd = connect_unix_raw(sock_path, 5000);
    if (sfd < 0) {
        return janet_wrap_number(1.0);
    }
    if (has_init) {
        (void)write_all_fd(sfd, init_bytes.bytes, (size_t)init_bytes.len);
    }

    g_tty_stop = 0;
    struct sigaction sa, old_term, old_hup, old_int;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_tty_stop;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, &old_term);
    sigaction(SIGHUP, &sa, &old_hup);
    sigaction(SIGINT, &sa, &old_int);

    struct termios orig_tio;
    int is_tty = isatty(STDIN_FILENO) && (tcgetattr(STDIN_FILENO, &orig_tio) == 0);
    if (is_tty) {
        struct termios raw_tio = orig_tio;
        cfmakeraw(&raw_tio);
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &raw_tio);
    }

    int stdin_eof = 0;
    int rc = 0;
    uint8_t buf[4096];

    while (!g_tty_stop) {
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        pfds[nfds].fd = sfd;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;

        if (!stdin_eof) {
            pfds[nfds].fd = STDIN_FILENO;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }

        int pr = poll(pfds, nfds, 1000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            rc = 1;
            break;
        }
        if (pr == 0) continue;

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n;
            do {
                n = read(sfd, buf, sizeof(buf));
            } while (n < 0 && errno == EINTR);
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                /* spurious wakeup */
            } else if (n <= 0) {
                break;
            } else if (write_all_fd(STDOUT_FILENO, buf, (size_t)n) != 0) {
                break;
            }
        }

        if (!stdin_eof && nfds > 1 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n;
            do {
                n = read(STDIN_FILENO, buf, sizeof(buf));
            } while (n < 0 && errno == EINTR);
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                continue;
            }
            if (n <= 0) {
                stdin_eof = 1;
                (void)shutdown(sfd, SHUT_WR);
                continue;
            }
            if (is_tty) {
                ssize_t esc_pos = -1;
                for (ssize_t i = 0; i < n; i++) {
                    if (buf[i] == (uint8_t)esc_byte) {
                        esc_pos = i;
                        break;
                    }
                }
                if (esc_pos >= 0) {
                    if (esc_pos > 0) (void)write_all_fd(sfd, buf, (size_t)esc_pos);
                    break;
                }
            }
            if (write_all_fd(sfd, buf, (size_t)n) != 0) break;
        }
    }

    if (is_tty) {
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &orig_tio);
        static const char nl[] = "\r\n";
        if (write(STDOUT_FILENO, nl, sizeof(nl) - 1) < 0) { /* best-effort */ }
    }
    sigaction(SIGTERM, &old_term, NULL);
    sigaction(SIGHUP, &old_hup, NULL);
    sigaction(SIGINT, &old_int, NULL);
    close(sfd);
    return janet_wrap_number((double)rc);
}

/* =============================================================================
 * Forking AF_UNIX Stream Relay / Exec Bridge (Replaces `socat UNIX-LISTEN:...`)
 * ============================================================================= */

#define MAX_BRIDGE_CHILDREN 64
#define BRIDGE_BUF_CAP      32768

static void set_nonblock_fd(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

/* Full-duplex non-blocking POLLIN/POLLOUT bidirectional byte pump (zero blocking deadlock) */
static void bridge_two_fds(int a, int b) {
    set_nonblock_fd(a);
    set_nonblock_fd(b);

    uint8_t ab[BRIDGE_BUF_CAP];
    size_t ab_off = 0, ab_len = 0;
    uint8_t ba[BRIDGE_BUF_CAP];
    size_t ba_off = 0, ba_len = 0;
    int a_eof = 0, b_eof = 0;
    int a_wr_closed = 0, b_wr_closed = 0;

    for (;;) {
        if (a_eof && ab_len == 0 && !b_wr_closed) {
            (void)shutdown(b, SHUT_WR);
            b_wr_closed = 1;
        }
        if (b_eof && ba_len == 0 && !a_wr_closed) {
            (void)shutdown(a, SHUT_WR);
            a_wr_closed = 1;
        }
        if (a_wr_closed && b_wr_closed) break;

        struct pollfd pfds[2];
        pfds[0].fd = a;
        pfds[0].events = (short)(((!a_eof && ab_len < BRIDGE_BUF_CAP) ? POLLIN : 0) |
                                 ((ba_len > 0 && !a_wr_closed) ? POLLOUT : 0));
        pfds[0].revents = 0;

        pfds[1].fd = b;
        pfds[1].events = (short)(((!b_eof && ba_len < BRIDGE_BUF_CAP) ? POLLIN : 0) |
                                 ((ab_len > 0 && !b_wr_closed) ? POLLOUT : 0));
        pfds[1].revents = 0;

        if (pfds[0].events == 0 && pfds[1].events == 0) break;

        int pr = poll(pfds, 2, 30000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        /* Flush queued writes first to free buffer space */
        if (pfds[1].revents & (POLLOUT | POLLERR | POLLHUP)) {
            while (ab_len > 0) {
                ssize_t w = send(b, ab + ab_off, ab_len, MSG_NOSIGNAL);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    return;
                }
                if (w == 0) return;
                ab_off += (size_t)w;
                ab_len -= (size_t)w;
                if (ab_len == 0) ab_off = 0;
            }
        }
        if (pfds[0].revents & (POLLOUT | POLLERR | POLLHUP)) {
            while (ba_len > 0) {
                ssize_t w = send(a, ba + ba_off, ba_len, MSG_NOSIGNAL);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    return;
                }
                if (w == 0) return;
                ba_off += (size_t)w;
                ba_len -= (size_t)w;
                if (ba_len == 0) ba_off = 0;
            }
        }

        /* Read available bytes */
        if (!a_eof && (pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (ab_off > 0 && ab_len > 0) {
                memmove(ab, ab + ab_off, ab_len);
                ab_off = 0;
            }
            if (ab_len < BRIDGE_BUF_CAP) {
                ssize_t n;
                do {
                    n = read(a, ab + ab_len, BRIDGE_BUF_CAP - ab_len);
                } while (n < 0 && errno == EINTR);
                if (n > 0) {
                    ab_len += (size_t)n;
                } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
                    a_eof = 1;
                }
            }
        }
        if (!b_eof && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (ba_off > 0 && ba_len > 0) {
                memmove(ba, ba + ba_off, ba_len);
                ba_off = 0;
            }
            if (ba_len < BRIDGE_BUF_CAP) {
                ssize_t n;
                do {
                    n = read(b, ba + ba_len, BRIDGE_BUF_CAP - ba_len);
                } while (n < 0 && errno == EINTR);
                if (n > 0) {
                    ba_len += (size_t)n;
                } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
                    b_eof = 1;
                }
            }
        }
    }
}

static volatile sig_atomic_t g_bridge_stop = 0;
static volatile sig_atomic_t g_bridge_chld = 0;
static void on_bridge_stop(int sig) {
    (void)sig;
    g_bridge_stop = 1;
}
static void on_bridge_chld(int sig) {
    (void)sig;
    g_bridge_chld = 1;
}

/* `(unix-bridge-serve listen-path mode target-kind target-val [peer-uid])`
 * target-kind: `:unix` (target-val = socket path) or `:exec` (target-val = [prog args...])
 * optional `peer-uid`: when non-nil (>= 0), enforces `SO_PEERCRED` `cred.uid == peer-uid`. */
static Janet c_unix_bridge_serve(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    const char *listen_path = janet_getcstring(argv, 0);
    int64_t mode64 = 0660;
    if (!parse_int_arg(argv[1], &mode64) || mode64 < 0 || mode64 > 0777) mode64 = 0660;
    const char *kind = (const char *)janet_getkeyword(argv, 2);
    int is_unix = (strcmp(kind, "unix") == 0);
    int is_exec = (strcmp(kind, "exec") == 0);
    if (!is_unix && !is_exec) {
        janet_panic("unix-bridge-serve: target kind must be :unix or :exec");
    }

    const char *target_sock = NULL;
    char **exec_argv = NULL;
    int exec_argc = 0;
    if (is_unix) {
        target_sock = janet_getcstring(argv, 3);
    } else {
        exec_argv = janet_argv_to_c(argv[3], "", &exec_argc);
        if (exec_argc < 1 || !exec_argv[0] || !exec_argv[0][0]) {
            free(exec_argv);
            janet_panic("unix-bridge-serve: :exec target requires non-empty argv");
        }
    }

    int check_uid = 0;
    uid_t expected_uid = 0;
    if (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) {
        int64_t u64 = -1;
        if (parse_int_arg(argv[4], &u64) && u64 >= 0 && u64 <= (int64_t)UINT32_MAX) {
            check_uid = 1;
            expected_uid = (uid_t)u64;
        }
    }

    int lfd = listen_unix_raw(listen_path, (mode_t)mode64, 32);
    if (lfd < 0) {
        free(exec_argv);
        return janet_wrap_number(1.0);
    }
    struct stat bound_st;
    int have_st = (lstat(listen_path, &bound_st) == 0);

    g_bridge_stop = 0;
    g_bridge_chld = 0;
    struct sigaction sa, sa_chld, old_term, old_int, old_chld;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_bridge_stop;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, &old_term);
    sigaction(SIGINT, &sa, &old_int);

    memset(&sa_chld, 0, sizeof(sa_chld));
    sa_chld.sa_handler = on_bridge_chld;
    sigemptyset(&sa_chld.sa_mask);
    sigaction(SIGCHLD, &sa_chld, &old_chld);

    int active_children = 0;

    while (!g_bridge_stop) {
        for (;;) {
            pid_t w = waitpid(-1, NULL, WNOHANG);
            if (w <= 0) break;
            if (active_children > 0) active_children--;
        }
        g_bridge_chld = 0;

        if (active_children >= MAX_BRIDGE_CHILDREN) {
            struct timespec ts = {0, 25000000L};
            nanosleep(&ts, NULL);
            continue;
        }

        struct pollfd pfd;
        pfd.fd = lfd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, 1000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            if (have_st) {
                struct stat cur_st;
                if (lstat(listen_path, &cur_st) != 0 ||
                    cur_st.st_dev != bound_st.st_dev ||
                    cur_st.st_ino != bound_st.st_ino) {
                    break;
                }
            }
            continue;
        }
        int cfd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                struct timespec ts = {0, 50000000L};
                nanosleep(&ts, NULL);
            }
            continue;
        }

        if (check_uid) {
            struct ucred cred;
            socklen_t clen = sizeof(cred);
            memset(&cred, 0, sizeof(cred));
            if (getsockopt(cfd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0 ||
                cred.uid != expected_uid) {
                close(cfd);
                continue;
            }
        }

        pid_t pid = fork();
        if (pid < 0) {
            close(cfd);
            struct timespec ts = {0, 50000000L};
            nanosleep(&ts, NULL);
            continue;
        }
        if (pid == 0) {
            sigaction(SIGTERM, &old_term, NULL);
            sigaction(SIGINT, &old_int, NULL);
            sigaction(SIGCHLD, &old_chld, NULL);
            close(lfd);
            signal(SIGPIPE, SIG_IGN);
            if (is_unix) {
                int ufd = connect_unix_raw(target_sock, 5000);
                if (ufd >= 0) {
                    bridge_two_fds(cfd, ufd);
                    close(ufd);
                }
                close(cfd);
                _exit(0);
            } else {
                signal(SIGPIPE, SIG_DFL);
                int flags = fcntl(cfd, F_GETFD, 0);
                if (flags >= 0) (void)fcntl(cfd, F_SETFD, flags & ~FD_CLOEXEC);
                (void)dup2(cfd, STDIN_FILENO);
                (void)dup2(cfd, STDOUT_FILENO);
                if (cfd > 2) close(cfd);
                execv(exec_argv[0], exec_argv);
                _exit(127);
            }
        }
        active_children++;
        close(cfd);
    }

    sigaction(SIGTERM, &old_term, NULL);
    sigaction(SIGINT, &old_int, NULL);
    sigaction(SIGCHLD, &old_chld, NULL);
    close(lfd);
    if (have_st) {
        struct stat end_st;
        if (lstat(listen_path, &end_st) == 0 &&
            end_st.st_dev == bound_st.st_dev &&
            end_st.st_ino == bound_st.st_ino) {
            (void)unlink(listen_path);
        }
    }
    free(exec_argv);
    return janet_wrap_number(0.0);
}

/* =============================================================================
 * Secret-Grade Memory-Hardened Clipboard & Bootstrap Secret Pipe Primitives
 * (Backed by `resources/c/kikko-secbuf.h`: guard-paged mmap, MADV_DONTDUMP,
 *  MADV_WIPEONFORK, best-effort mlock, volatile scrubbing; zero Janet GC heap)
 * ============================================================================= */

static KikkoSecEnv *extract_sec_env(Janet env_val, size_t *out_count) {
    *out_count = 0;
    if (janet_checktype(env_val, JANET_NIL)) return NULL;
    JanetDictView dict = janet_getdictionary(&env_val, 0);
    if (dict.len <= 0) return NULL;
    KikkoSecEnv *arr = (KikkoSecEnv *)calloc((size_t)dict.len, sizeof(KikkoSecEnv));
    if (!arr) janet_panic("out of memory");
    size_t n = 0;
    for (int32_t i = 0; i < dict.cap && n < (size_t)dict.len; i++) {
        if (janet_checktype(dict.kvs[i].key, JANET_NIL)) continue;
        const char *k = NULL;
        if (janet_checktype(dict.kvs[i].key, JANET_STRING)) {
            k = (const char *)janet_unwrap_string(dict.kvs[i].key);
        } else if (janet_checktype(dict.kvs[i].key, JANET_KEYWORD)) {
            k = (const char *)janet_unwrap_keyword(dict.kvs[i].key);
        } else {
            continue;
        }
        if (janet_checktype(dict.kvs[i].value, JANET_NIL)) {
            arr[n].key = k;
            arr[n].val = NULL;
            n++;
        } else if (janet_checktype(dict.kvs[i].value, JANET_STRING)) {
            arr[n].key = k;
            arr[n].val = (const char *)janet_unwrap_string(dict.kvs[i].value);
            n++;
        }
    }
    *out_count = n;
    return arr;
}

static Janet make_sec_res(int ok, size_t bytes, const char *reason, int exit_code,
                          const uint8_t *stdout_buf, size_t stdout_len, int locked) {
    JanetKV *kv = janet_struct_begin(6);
    janet_struct_put(kv, janet_ckeywordv("ok"),        janet_wrap_boolean(ok != 0));
    janet_struct_put(kv, janet_ckeywordv("bytes"),     janet_wrap_number((double)bytes));
    janet_struct_put(kv, janet_ckeywordv("reason"),    reason ? janet_ckeywordv(reason) : janet_wrap_nil());
    janet_struct_put(kv, janet_ckeywordv("exit-code"), janet_wrap_number((double)exit_code));
    janet_struct_put(kv, janet_ckeywordv("locked"),    janet_wrap_boolean(locked != 0));
    if (ok && stdout_buf) {
        janet_struct_put(kv, janet_ckeywordv("stdout"),
                         janet_wrap_string(janet_string(stdout_buf, (int32_t)stdout_len)));
    } else {
        janet_struct_put(kv, janet_ckeywordv("stdout"), janet_wrap_nil());
    }
    return janet_wrap_struct(janet_struct_end(kv));
}

static Janet c_harden_process(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return janet_wrap_boolean(kikko_sec_harden_process() != 0);
}

/* Host `kikko-clip push`:
 * `(sec-clip-push target-kind arg1 arg2 paste-argv env max-bytes timeout-ms)`
 * Captures `wl-paste` straight into `KikkoSecBuf` BEFORE opening AF_VSOCK (never stalls
 * single-threaded Guest daemon while Host Wayland responds), sends PUSH + payload with
 * bounded timeout, scrubs & unmaps `KikkoSecBuf` BEFORE awaiting Guest `OK\n` ack. */
static Janet c_sec_clip_push_fd(int32_t argc, Janet *argv) {
    janet_arity(argc, 6, 7);
    const char *tkind = (const char *)janet_getkeyword(argv, 0);
    int is_vsock = (strcmp(tkind, "vsock") == 0);
    int is_ch = (strcmp(tkind, "ch-vsock") == 0);
    int is_fd = (strcmp(tkind, "fd") == 0);
    if (!is_vsock && !is_ch && !is_fd) {
        janet_panic("sec-clip-push: target-kind must be :vsock, :ch-vsock, or :fd");
    }
    int64_t cid_or_fd = -1, port64 = 0, maxb = 4194304, tms = 5000;
    const char *ch_path = NULL;
    if (is_vsock || is_fd) {
        if (!parse_int_arg(argv[1], &cid_or_fd) || cid_or_fd < 0 || cid_or_fd > (int64_t)UINT32_MAX) {
            return make_sec_res(0, 0, "bad-target", 1, NULL, 0, 0);
        }
    } else {
        ch_path = janet_getcstring(argv, 1);
    }
    if (is_vsock || is_ch) {
        if (!parse_int_arg(argv[2], &port64) || port64 <= 0 || port64 > (int64_t)UINT32_MAX) {
            return make_sec_res(0, 0, "bad-port", 1, NULL, 0, 0);
        }
    }
    if (!parse_int_arg(argv[5], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-push: max-bytes must be 1..16MiB");
    }
    if (argc >= 7 && !janet_checktype(argv[6], JANET_NIL)) {
        if (!parse_int_arg(argv[6], &tms) || tms < 0) tms = 5000;
    }

    /* Validate env BEFORE allocating c_argv so janet_panic cannot leak c_argv */
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[4], &nenv);
    int c_argc = 0;
    char **c_argv = NULL;
    if (!janet_checktype(argv[3], JANET_NIL)) {
        c_argv = janet_argv_to_c(argv[3], "", &c_argc);
    }
    if (!c_argv || c_argc < 1 || !c_argv[0] || !c_argv[0][0]) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "bad-argv", 1, NULL, 0, 0);
    }

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int rc = 1, too_large = 0;
    int tms_c = clamp_int(tms, 100, INT_MAX);
    int cap_rc = kikko_sec_spawn_capture(&sb, c_argv[0], c_argv, env, nenv,
                                         (size_t)maxb, tms_c, &rc, &too_large);
    free(env);
    free(c_argv);
    if (cap_rc != 0 || rc != 0 || sb.len == 0) {
        kikko_secbuf_free(&sb);
        const char *why = too_large ? "too-large" : ((cap_rc != 0) ? "paste-timeout" : "empty");
        return make_sec_res(0, 0, why, rc, NULL, 0, was_locked);
    }

    /* Connect lazily AFTER clipboard capture succeeds */
    int fd = -1;
    int close_fd = 0;
    if (is_fd) {
        fd = (int)cid_or_fd;
    } else if (is_ch) {
        fd = ch_vsock_connect_raw(ch_path, (uint32_t)port64, tms_c);
        close_fd = 1;
    } else {
        fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd >= 0) {
            struct sockaddr_vm svm;
            memset(&svm, 0, sizeof(svm));
            svm.svm_family = AF_VSOCK;
            svm.svm_cid = (unsigned int)cid_or_fd;
            svm.svm_port = (unsigned int)port64;
            if (connect_with_timeout(fd, (struct sockaddr *)&svm, sizeof(svm), tms_c) != 0) {
                close(fd);
                fd = -1;
            }
        }
        close_fd = 1;
    }
    if (fd < 0) {
        kikko_secbuf_free(&sb);
        return make_sec_res(0, 0, "connect", 1, NULL, 0, was_locked);
    }

    static const uint8_t hdr[] = "PUSH\n";
    size_t nbytes = sb.len;
    int wrote = (kikko_sec_write_fd(fd, hdr, sizeof(hdr) - 1, tms_c) == 0 &&
                 kikko_sec_write_fd(fd, sb.data, sb.len, tms_c) == 0);
    /* Immediately scrub & unmap secret buffer BEFORE waiting on Guest ack */
    kikko_secbuf_free(&sb);

    int ok = 0;
    const char *reason = "write";
    if (wrote) {
        (void)shutdown(fd, SHUT_WR);
        char ack[128];
        size_t alen = 0;
        if (read_line_raw(fd, ack, sizeof(ack) - 1, tms_c, &alen) > 0 &&
            strncmp(ack, "OK", 2) == 0) {
            ok = 1;
            reason = NULL;
        } else {
            reason = "ack";
        }
    }
    if (close_fd) close(fd);
    return make_sec_res(ok, nbytes, reason, ok ? 0 : 1, NULL, 0, was_locked);
}

/* Host `kikko-clip pull`: `(sec-clip-pull-fd fd copy-argv env max-bytes timeout-ms)` */
static Janet c_sec_clip_pull_fd(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    int64_t fd64 = -1, maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) {
        return make_sec_res(0, 0, "bad-fd", 1, NULL, 0, 0);
    }
    if (!parse_int_arg(argv[3], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-pull-fd: max-bytes must be 1..16MiB");
    }
    if (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) {
        if (!parse_int_arg(argv[4], &tms) || tms < 0) tms = 5000;
    }
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[2], &nenv);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[1], "", &c_argc);
    if (c_argc < 1 || !c_argv[0] || !c_argv[0][0]) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "bad-argv", 1, NULL, 0, 0);
    }

    int tms_c = clamp_int(tms, 100, INT_MAX);
    static const uint8_t req[] = "PULL\n";
    if (kikko_sec_write_fd((int)fd64, req, sizeof(req) - 1, tms_c) != 0) {
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, "write", 1, NULL, 0, 0);
    }
    (void)shutdown((int)fd64, SHUT_WR);

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int too_large = 0;
    if (kikko_sec_read_fd(&sb, (int)fd64, (size_t)maxb, tms_c, &too_large) != 0) {
        kikko_secbuf_free(&sb);
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, too_large ? "too-large" : "timeout", 1, NULL, 0, was_locked);
    }
    if (sb.len == 0) {
        kikko_secbuf_free(&sb);
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, "empty", 1, NULL, 0, was_locked);
    }

    size_t nbytes = sb.len;
    int rc = 1;
    KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
    int frc = kikko_sec_spawn_feed(&sb, c_argv[0], c_argv, env, nenv, &raw_opts,
                                   NULL, 0, NULL, tms_c, &rc);
    kikko_secbuf_free(&sb);
    free(env);
    free(c_argv);
    int ok = (frc == 0 && rc == 0);
    return make_sec_res(ok, nbytes, ok ? NULL : "copy-failed", rc, NULL, 0, was_locked);
}

/* Guest daemon `PUSH`: `(sec-clip-guest-push cfd copy-argv-or-nil env clip-file-or-nil max-bytes timeout-ms)`
 * Feeds `wl-copy` directly from `KikkoSecBuf` when Wayland is active (avoiding any tmpfs clip-file write!),
 * wiping & unlinking any stale `clip-file` on success, falling back to atomic 0600 `clip-file` only when headless. */
static Janet c_sec_clip_guest_push(int32_t argc, Janet *argv) {
    janet_arity(argc, 5, 6);
    int64_t fd64 = -1, maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) {
        return make_sec_res(0, 0, "bad-fd", 1, NULL, 0, 0);
    }
    if (!parse_int_arg(argv[4], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-guest-push: max-bytes must be 1..16MiB");
    }
    if (argc >= 6 && !janet_checktype(argv[5], JANET_NIL)) {
        if (!parse_int_arg(argv[5], &tms) || tms < 0) tms = 5000;
    }

    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[2], &nenv);
    char **copy_argv = NULL;
    int copy_argc = 0;
    if (!janet_checktype(argv[1], JANET_NIL)) {
        copy_argv = janet_argv_to_c(argv[1], "", &copy_argc);
    }
    const char *clip_file = janet_checktype(argv[3], JANET_STRING)
                                ? (const char *)janet_unwrap_string(argv[3])
                                : NULL;

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(copy_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int tms_c = clamp_int(tms, 100, INT_MAX);
    int too_large = 0;
    if (kikko_sec_read_fd(&sb, (int)fd64, (size_t)maxb, tms_c, &too_large) != 0) {
        kikko_secbuf_free(&sb);
        free(env);
        free(copy_argv);
        static const uint8_t err_msg[] = "ERR\n";
        (void)kikko_sec_write_fd((int)fd64, err_msg, sizeof(err_msg) - 1, 1000);
        (void)shutdown((int)fd64, SHUT_WR);
        return make_sec_res(0, 0, too_large ? "too-large" : "timeout", 1, NULL, 0, was_locked);
    }

    int stored = 0;
    KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
    if (copy_argv && copy_argc >= 1 && copy_argv[0] && copy_argv[0][0]) {
        int rc = 1;
        if (kikko_sec_spawn_feed(&sb, copy_argv[0], copy_argv, env, nenv, &raw_opts,
                                 NULL, 0, NULL, tms_c, &rc) == 0 && rc == 0) {
            stored = 1;
            if (clip_file) kikko_sec_wipe_and_unlink(clip_file);
        }
    }
    if (!stored && clip_file) {
        if (kikko_sec_write_file_atomic(clip_file, sb.data, sb.len, 0600) == 0) {
            stored = 1;
        }
    }
    size_t nbytes = sb.len;
    kikko_secbuf_free(&sb);
    free(env);
    free(copy_argv);

    if (stored) {
        static const uint8_t ok_msg[] = "OK\n";
        (void)kikko_sec_write_fd((int)fd64, ok_msg, sizeof(ok_msg) - 1, tms_c);
        (void)shutdown((int)fd64, SHUT_WR);
        return make_sec_res(1, nbytes, NULL, 0, NULL, 0, was_locked);
    }
    static const uint8_t err_msg[] = "ERR\n";
    (void)kikko_sec_write_fd((int)fd64, err_msg, sizeof(err_msg) - 1, tms_c);
    (void)shutdown((int)fd64, SHUT_WR);
    return make_sec_res(0, nbytes, "store-failed", 1, NULL, 0, was_locked);
}

/* Guest daemon `PULL`: `(sec-clip-guest-pull cfd paste-argv-or-nil env clip-file-or-nil max-bytes timeout-ms)` */
static Janet c_sec_clip_guest_pull(int32_t argc, Janet *argv) {
    janet_arity(argc, 5, 6);
    int64_t fd64 = -1, maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[0], &fd64) || fd64 < 0 || fd64 > INT_MAX) {
        return make_sec_res(0, 0, "bad-fd", 1, NULL, 0, 0);
    }
    if (!parse_int_arg(argv[4], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-guest-pull: max-bytes must be 1..16MiB");
    }
    if (argc >= 6 && !janet_checktype(argv[5], JANET_NIL)) {
        if (!parse_int_arg(argv[5], &tms) || tms < 0) tms = 5000;
    }

    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[2], &nenv);
    char **paste_argv = NULL;
    int paste_argc = 0;
    if (!janet_checktype(argv[1], JANET_NIL)) {
        paste_argv = janet_argv_to_c(argv[1], "", &paste_argc);
    }
    const char *clip_file = janet_checktype(argv[3], JANET_STRING)
                                ? (const char *)janet_unwrap_string(argv[3])
                                : NULL;

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(paste_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int tms_c = clamp_int(tms, 100, INT_MAX);
    int too_large = 0;
    if (paste_argv && paste_argc >= 1 && paste_argv[0] && paste_argv[0][0]) {
        int rc = 1;
        if (kikko_sec_spawn_capture(&sb, paste_argv[0], paste_argv, env, nenv,
                                    (size_t)maxb, tms_c, &rc, &too_large) != 0 || rc != 0) {
            kikko_sec_zero(sb.data, sb.len);
            sb.len = 0;
        }
    }
    if (!too_large && sb.len == 0 && clip_file) {
        (void)kikko_sec_read_file(&sb, clip_file, (size_t)maxb, 1, &too_large);
    }

    size_t nbytes = sb.len;
    int ok = !too_large;
    if (ok && sb.len > 0 && kikko_sec_write_fd((int)fd64, sb.data, sb.len, tms_c) != 0) {
        ok = 0;
    }
    (void)shutdown((int)fd64, SHUT_WR);
    kikko_secbuf_free(&sb);
    free(env);
    free(paste_argv);
    return make_sec_res(ok, nbytes, ok ? NULL : (too_large ? "too-large" : "write"), ok ? 0 : 1, NULL, 0, was_locked);
}

/* Guest `kikko-clip copy`: `(sec-clip-stdin-to-dest copy-argv-or-nil env clip-file-or-nil max-bytes timeout-ms)` */
static Janet c_sec_clip_stdin_to_dest(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    int64_t maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[3], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-stdin-to-dest: max-bytes must be 1..16MiB");
    }
    if (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) {
        if (!parse_int_arg(argv[4], &tms) || tms < 0) tms = 5000;
    }
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[1], &nenv);
    char **copy_argv = NULL;
    int copy_argc = 0;
    if (!janet_checktype(argv[0], JANET_NIL)) {
        copy_argv = janet_argv_to_c(argv[0], "", &copy_argc);
    }
    const char *clip_file = janet_checktype(argv[2], JANET_STRING)
                                ? (const char *)janet_unwrap_string(argv[2])
                                : NULL;

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(copy_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int too_large = 0;
    if (kikko_sec_read_fd(&sb, STDIN_FILENO, (size_t)maxb, -1, &too_large) != 0) {
        kikko_secbuf_free(&sb);
        free(env);
        free(copy_argv);
        return make_sec_res(0, 0, too_large ? "too-large" : "stdin", 1, NULL, 0, was_locked);
    }

    int tms_c = clamp_int(tms, 100, INT_MAX);
    int stored = 0;
    KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
    if (copy_argv && copy_argc >= 1 && copy_argv[0] && copy_argv[0][0]) {
        int rc = 1;
        if (kikko_sec_spawn_feed(&sb, copy_argv[0], copy_argv, env, nenv, &raw_opts,
                                 NULL, 0, NULL, tms_c, &rc) == 0 && rc == 0) {
            stored = 1;
            if (clip_file) kikko_sec_wipe_and_unlink(clip_file);
        }
    }
    if (!stored && clip_file) {
        if (kikko_sec_write_file_atomic(clip_file, sb.data, sb.len, 0600) == 0) {
            stored = 1;
        }
    }
    size_t nbytes = sb.len;
    kikko_secbuf_free(&sb);
    free(env);
    free(copy_argv);
    return make_sec_res(stored, nbytes, stored ? NULL : "store-failed", stored ? 0 : 1, NULL, 0, was_locked);
}

/* Guest `kikko-clip paste`: `(sec-clip-src-to-stdout paste-argv-or-nil env clip-file-or-nil max-bytes timeout-ms)`
 * Matches Guest daemon `PULL` precedence: live Wayland (`wl-paste -n`) first, headless `clip-file` fallback. */
static Janet c_sec_clip_src_to_stdout(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    int64_t maxb = 4194304, tms = 5000;
    if (!parse_int_arg(argv[3], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-clip-src-to-stdout: max-bytes must be 1..16MiB");
    }
    if (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) {
        if (!parse_int_arg(argv[4], &tms) || tms < 0) tms = 5000;
    }
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[1], &nenv);
    char **paste_argv = NULL;
    int paste_argc = 0;
    if (!janet_checktype(argv[0], JANET_NIL)) {
        paste_argv = janet_argv_to_c(argv[0], "", &paste_argc);
    }
    const char *clip_file = janet_checktype(argv[2], JANET_STRING)
                                ? (const char *)janet_unwrap_string(argv[2])
                                : NULL;

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)maxb) != 0) {
        free(env);
        free(paste_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int tms_c = clamp_int(tms, 100, INT_MAX);
    int too_large = 0;
    if (paste_argv && paste_argc >= 1 && paste_argv[0] && paste_argv[0][0]) {
        int rc = 1;
        if (kikko_sec_spawn_capture(&sb, paste_argv[0], paste_argv, env, nenv,
                                    (size_t)maxb, tms_c, &rc, &too_large) != 0 || rc != 0) {
            kikko_sec_zero(sb.data, sb.len);
            sb.len = 0;
        }
    }
    if (!too_large && sb.len == 0 && clip_file) {
        (void)kikko_sec_read_file(&sb, clip_file, (size_t)maxb, 1, &too_large);
    }
    size_t nbytes = sb.len;
    int ok = !too_large;
    if (ok && sb.len > 0 && kikko_sec_write_fd(STDOUT_FILENO, sb.data, sb.len, -1) != 0) {
        ok = 0;
    }
    kikko_secbuf_free(&sb);
    free(env);
    free(paste_argv);
    return make_sec_res(ok, nbytes, ok ? NULL : (too_large ? "too-large" : "stdout"), ok ? 0 : 1, NULL, 0, was_locked);
}

/* Reusable non-interactive bootstrap primitive:
 * `(sec-feed-secret-cmd secret-path max-bytes prog-argv env [opts-dict])`
 *   opts-dict keys:
 *     `:repeat-lines`   0..4 (0 = raw/strip-eol; 1 = mkpasswd -s / chpasswd; 2 = grub-mkpasswd-pbkdf2)
 *     `:strip-eol`      boolean (1 = strip trailing CR/LF without adding \n for cryptsetup --key-file=-)
 *     `:line-prefix`    string (non-secret prefix before each line, e.g. `"admin:"` for chpasswd)
 *     `:capture-stdout` boolean (capture non-secret stdout such as PBKDF2/yescrypt hash)
 *     `:timeout-ms`     integer timeout (default 30000 ms) */
static Janet c_sec_feed_secret_cmd(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    (void)kikko_sec_harden_process();
    const char *secret_path = janet_getcstring(argv, 0);
    int64_t maxb = 65536;
    if (!parse_int_arg(argv[1], &maxb) || maxb < 1 || maxb > (int64_t)KIKKO_SECBUF_MAX_CAP) {
        janet_panic("sec-feed-secret-cmd: max-bytes must be 1..16MiB");
    }

    int64_t rep = 0, tms = 30000;
    int strip_eol = 0, cap_out = 0;
    const char *line_prefix = NULL;
    if (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) {
        Janet opts = argv[4];
        if (!janet_checktype(opts, JANET_STRUCT) && !janet_checktype(opts, JANET_TABLE)) {
            janet_panic("sec-feed-secret-cmd: opts must be a struct or table");
        }
        Janet v = janet_get(opts, janet_ckeywordv("repeat-lines"));
        if (!janet_checktype(v, JANET_NIL)) {
            if (!parse_int_arg(v, &rep) || rep < 0 || rep > 4) {
                janet_panic("sec-feed-secret-cmd: :repeat-lines must be integer 0..4");
            }
        }
        v = janet_get(opts, janet_ckeywordv("strip-eol"));
        if (!janet_checktype(v, JANET_NIL)) strip_eol = janet_truthy(v);
        v = janet_get(opts, janet_ckeywordv("capture-stdout"));
        if (!janet_checktype(v, JANET_NIL)) cap_out = janet_truthy(v);
        v = janet_get(opts, janet_ckeywordv("line-prefix"));
        if (!janet_checktype(v, JANET_NIL)) {
            if (!janet_checktype(v, JANET_STRING)) {
                janet_panic("sec-feed-secret-cmd: :line-prefix must be a string");
            }
            line_prefix = (const char *)janet_unwrap_string(v);
        }
        v = janet_get(opts, janet_ckeywordv("timeout-ms"));
        if (!janet_checktype(v, JANET_NIL)) {
            if (!parse_int_arg(v, &tms) || tms < 100) {
                janet_panic("sec-feed-secret-cmd: :timeout-ms must be >= 100");
            }
        }
    }

    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[3], &nenv);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[2], "", &c_argc);
    if (c_argc < 1 || !c_argv[0] || !c_argv[0][0]) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "bad-argv", 1, NULL, 0, 0);
    }

    /* Size KikkoSecBuf tightly from lstat so small secret files fit well within RLIMIT_MEMLOCK */
    struct stat st;
    if (lstat(secret_path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "read-secret", 1, NULL, 0, 0);
    }
    if ((uint64_t)st.st_size > (uint64_t)maxb) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "too-large", 1, NULL, 0, 0);
    }

    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, (size_t)st.st_size) != 0) {
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    int too_large = 0;
    if (kikko_sec_read_file(&sb, secret_path, (size_t)maxb, 1, &too_large) != 0) {
        kikko_secbuf_free(&sb);
        free(env);
        free(c_argv);
        return make_sec_res(0, 0, too_large ? "too-large" : "read-secret", 1, NULL, 0, was_locked);
    }

    uint8_t out_buf[8192];
    size_t out_len = 0;
    int rc = 1;
    KikkoSecFeedOpts fopts = {(int)rep, strip_eol, 1, line_prefix};
    int frc = kikko_sec_spawn_feed(&sb, c_argv[0], c_argv, env, nenv, &fopts,
                                   cap_out ? out_buf : NULL, cap_out ? sizeof(out_buf) : 0,
                                   cap_out ? &out_len : NULL, clamp_int(tms, 100, INT_MAX), &rc);
    size_t nbytes = sb.len;
    kikko_secbuf_free(&sb);
    free(env);
    free(c_argv);

    int ok = (frc == 0 && rc == 0);
    const char *why = ok ? NULL : ((frc != 0 && errno == EINVAL) ? "invalid-secret" : (frc != 0 ? "timeout" : "cmd-failed"));
    Janet res = make_sec_res(ok, nbytes, why, rc, cap_out ? out_buf : NULL, cap_out ? out_len : 0, was_locked);
    kikko_sec_zero(out_buf, sizeof(out_buf));
    return res;
}

/* =============================================================================
 * C Substrate Self-Test (`self-test-vm-sys`)
 * ============================================================================= */

static Janet c_self_test_vm_sys(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);

    /* 0. Secret-grade memory hygiene & bootstrap pipe substrate */
    if (!kikko_sec_self_test()) return janet_wrap_false();

    /* 1. sysinfo + nproc */
    struct sysinfo si;
    if (sysinfo(&si) != 0 || si.totalram == 0) return janet_wrap_false();
    if (sysconf(_SC_NPROCESSORS_ONLN) < 1) return janet_wrap_false();

    /* 2. Temp directory for flock + inotify wait-path + unix/line/bounded-read + CH handshake */
    char tdir[] = "/tmp/kikko-vm-sys-st-XXXXXX";
    if (!mkdtemp(tdir)) return janet_wrap_false();

    int ok = 1;
    char lockp[PATH_MAX], sockp[PATH_MAX], chp[PATH_MAX];
    snprintf(lockp, sizeof(lockp), "%s/t.lock", tdir);
    snprintf(sockp, sizeof(sockp), "%s/t.sock", tdir);
    snprintf(chp, sizeof(chp), "%s/ch.sock", tdir);

    /* 2a. flock lock/unlock + writable-dir wait_path_inotify */
    if (!wait_path_inotify(tdir, "writable-dir", 100, 0, 0, 0)) ok = 0;
    int lfd = open(lockp, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lfd < 0 || flock(lfd, LOCK_EX) != 0) ok = 0;
    if (lfd >= 0) {
        (void)flock(lfd, LOCK_UN);
        close(lfd);
    }

    /* 2b. UNIX listen/connect/accept + exact post-\n cursor preservation & overlong line rejection */
    int srv = listen_unix_raw(sockp, 0600, 8);
    if (srv < 0) ok = 0;
    if (ok) {
        struct stat sst;
        if (lstat(sockp, &sst) != 0) ok = 0;
        if (ok && !wait_path_inotify(sockp, "socket", 100, 0, 0, 0)) ok = 0;
        if (ok && wait_path_inotify(sockp, "socket", 30, 1, (uint64_t)sst.st_dev, (uint64_t)sst.st_ino)) ok = 0;

        int cli = connect_unix_raw(sockp, 1000);
        int acc = accept4(srv, NULL, NULL, SOCK_CLOEXEC);
        if (cli < 0 || acc < 0) {
            ok = 0;
        } else {
            const char msg[] = "PUSH\nHELLO_WORLD_123456";
            if (write_all_fd(cli, (const uint8_t *)msg, sizeof(msg) - 1) != 0) ok = 0;
            (void)shutdown(cli, SHUT_WR);

            char line[64];
            size_t llen = 0;
            if (ok && (read_line_raw(acc, line, sizeof(line) - 1, 1000, &llen) <= 0 ||
                       strcmp(line, "PUSH") != 0)) {
                ok = 0;
            }
            char pay[32];
            ssize_t pn = read(acc, pay, 11);
            if (ok && (pn != 11 || memcmp(pay, "HELLO_WORLD", 11) != 0)) ok = 0;
        }
        if (cli >= 0) close(cli);
        if (acc >= 0) close(acc);

        /* Overlong unterminated line must fail (-1) rather than desynchronizing stream */
        int cli2 = connect_unix_raw(sockp, 1000);
        int acc2 = accept4(srv, NULL, NULL, SOCK_CLOEXEC);
        if (cli2 >= 0 && acc2 >= 0) {
            const char over[] = "0123456789ABCDEF\n";
            (void)write_all_fd(cli2, (const uint8_t *)over, sizeof(over) - 1);
            char small[8];
            size_t slen = 0;
            if (read_line_raw(acc2, small, 4, 1000, &slen) != -1) ok = 0;
        } else {
            ok = 0;
        }
        if (cli2 >= 0) close(cli2);
        if (acc2 >= 0) close(acc2);
    }
    if (srv >= 0) close(srv);

    /* 2c. Cloud Hypervisor CONNECT handshake over UNIX socket */
    int ch_srv = listen_unix_raw(chp, 0600, 8);
    if (ch_srv < 0) ok = 0;
    if (ok) {
        pid_t child = fork();
        if (child == 0) {
            int acc = accept4(ch_srv, NULL, NULL, SOCK_CLOEXEC);
            if (acc >= 0) {
                char req[64];
                size_t rlen = 0;
                if (read_line_raw(acc, req, sizeof(req) - 1, 1000, &rlen) > 0 &&
                    strcmp(req, "CONNECT 8200") == 0) {
                    const char ok_resp[] = "OK 1073741824\nPONG\n";
                    (void)write_all_fd(acc, (const uint8_t *)ok_resp, sizeof(ok_resp) - 1);
                }
                close(acc);
            }
            close(ch_srv);
            _exit(0);
        } else if (child > 0) {
            int cfd = ch_vsock_connect_raw(chp, 8200, 1000);
            if (cfd < 0) {
                ok = 0;
            } else {
                char pong[32];
                size_t plen = 0;
                if (read_line_raw(cfd, pong, sizeof(pong) - 1, 1000, &plen) <= 0 ||
                    strcmp(pong, "PONG") != 0) {
                    ok = 0;
                }
                close(cfd);
            }
            (void)waitpid(child, NULL, 0);
        } else {
            ok = 0;
        }
    }
    if (ch_srv >= 0) close(ch_srv);

    /* 2d. Non-blocking bidirectional socketpair pump */
    int sp[2], sp2[2];
    if (ok && socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sp) == 0 &&
        socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sp2) == 0) {
        pid_t bp = fork();
        if (bp == 0) {
            close(sp[0]);
            close(sp2[1]);
            bridge_two_fds(sp[1], sp2[0]);
            close(sp[1]);
            close(sp2[0]);
            _exit(0);
        } else if (bp > 0) {
            close(sp[1]);
            close(sp2[0]);
            const char ping[] = "DUPLEX_A";
            const char pong[] = "DUPLEX_B";
            (void)write_all_fd(sp[0], (const uint8_t *)ping, sizeof(ping) - 1);
            (void)shutdown(sp[0], SHUT_WR);
            (void)write_all_fd(sp2[1], (const uint8_t *)pong, sizeof(pong) - 1);
            (void)shutdown(sp2[1], SHUT_WR);
            char got_a[16] = {0}, got_b[16] = {0};
            ssize_t na = read(sp2[1], got_a, sizeof(got_a) - 1);
            ssize_t nb = read(sp[0], got_b, sizeof(got_b) - 1);
            if (na != 8 || memcmp(got_a, ping, 8) != 0 ||
                nb != 8 || memcmp(got_b, pong, 8) != 0) {
                ok = 0;
            }
            close(sp[0]);
            close(sp2[1]);
            (void)waitpid(bp, NULL, 0);
        } else {
            close(sp[0]); close(sp[1]); close(sp2[0]); close(sp2[1]);
            ok = 0;
        }
    }

    (void)unlink(lockp);
    (void)unlink(sockp);
    (void)unlink(chp);
    (void)rmdir(tdir);
    return janet_wrap_boolean(ok != 0);
}

/* =============================================================================
 * Embedded Multicall Dispatch & `--self-test-all`
 * ============================================================================= */

#ifndef KIKKO_GUEST_IPC_ONLY
typedef enum {
    VM_TOOL_LAUNCH = 0,
    VM_TOOL_TOOLS  = 1,
    VM_TOOL_VSOCK  = 2
} KikkoVmTool;

static int str_has_suffix(const char *s, const char *suf) {
    if (!s || !suf) return 0;
    size_t slen = strlen(s);
    size_t suflen = strlen(suf);
    if (slen < suflen) return 0;
    return strcmp(s + (slen - suflen), suf) == 0;
}

static KikkoVmTool classify_vm_tool(const char *base, int argc, char **argv, int arg_start) {
    if (str_has_suffix(base, "start-ai-vm-instance") ||
        str_has_suffix(base, "start-kikko-app-vm-instance") ||
        str_has_suffix(base, "kikko-prepare-vm-closure-store") ||
        str_has_suffix(base, "kikko-gc-vm-closure-stores") ||
        str_has_suffix(base, "kikko-acpi-stop")) {
        return VM_TOOL_LAUNCH;
    }
    if (str_has_suffix(base, "kikko-broker") ||
        str_has_suffix(base, "kikko-clip")) {
        return VM_TOOL_VSOCK;
    }
    if (str_has_suffix(base, "kikko-app") ||
        str_has_suffix(base, "vmgui") ||
        str_has_suffix(base, "vmshell") ||
        str_has_suffix(base, "vmfind") ||
        str_has_suffix(base, "vmf")) {
        return VM_TOOL_TOOLS;
    }
    /* Only inspect leading --mode= option when invoked via generic kikko-vm-cli */
    if (arg_start < argc && strncmp(argv[arg_start], "--mode=", 7) == 0) {
        const char *m = argv[arg_start] + 7;
        if (strcmp(m, "prepare-closure-store") == 0 ||
            strcmp(m, "gc-closure-stores") == 0 ||
            strcmp(m, "acpi-stop") == 0 ||
            strcmp(m, "start-ai-vm") == 0 ||
            strcmp(m, "start-app-vm") == 0) {
            return VM_TOOL_LAUNCH;
        }
        if (strcmp(m, "unix-bridge") == 0 ||
            strcmp(m, "broker") == 0 ||
            strcmp(m, "clip") == 0) {
            return VM_TOOL_VSOCK;
        }
    }
    return VM_TOOL_TOOLS;
}
#endif

static int run_self_test_all(JanetTable *core_env, const char *self_exe) {
#ifdef KIKKO_GUEST_IPC_ONLY
    struct {
        const char *name;
        const unsigned char *src;
        Janet fn;
    } suites[1] = {
        {"kikko-guest-ipc.janet", kikko_guest_ipc_janet_src, janet_wrap_nil()}
    };
    const size_t nsuites = 1;
    const char *label = "kikko-guest-ipc";
#else
    struct {
        const char *name;
        const unsigned char *src;
        Janet fn;
    } suites[3] = {
        {"kikko-vm-launch.janet", kikko_vm_launch_janet_src, janet_wrap_nil()},
        {"kikko-vm-tools.janet",  kikko_vm_tools_janet_src,  janet_wrap_nil()},
        {"kikko-vsock-cli.janet", kikko_vsock_cli_janet_src, janet_wrap_nil()}
    };
    const size_t nsuites = 3;
    const char *label = "kikko-vm-cli";
#endif

    JanetTable *runner_env = janet_table(32);
    runner_env->proto = core_env;
    janet_gcroot(janet_wrap_table(runner_env));

    for (size_t i = 0; i < nsuites; i++) {
        JanetTable *mod_env = janet_table(64);
        mod_env->proto = core_env;
        janet_gcroot(janet_wrap_table(mod_env));

        Janet eval_out = janet_wrap_nil();
        if (janet_dostring(mod_env, (const char *)suites[i].src, suites[i].name, &eval_out) != 0) {
            janet_gcunroot(janet_wrap_table(mod_env));
            janet_gcunroot(janet_wrap_table(runner_env));
            return 1;
        }
        janet_resolve(mod_env, janet_csymbol("self-test"), &suites[i].fn);
        if (!janet_checktype(suites[i].fn, JANET_FUNCTION)) {
            fprintf(stderr, "%s: missing self-test in %s\n", label, suites[i].name);
            janet_gcunroot(janet_wrap_table(mod_env));
            janet_gcunroot(janet_wrap_table(runner_env));
            return 1;
        }
        char kw_buf[32];
        snprintf(kw_buf, sizeof(kw_buf), "suite-%zu", i);
        janet_table_put(runner_env, janet_ckeywordv(kw_buf), suites[i].fn);
        janet_gcunroot(janet_wrap_table(mod_env));
    }

    janet_table_put(runner_env, janet_ckeywordv("self-exe"), janet_cstringv(self_exe));
    janet_table_put(runner_env, janet_ckeywordv("label"), janet_cstringv(label));

#ifdef KIKKO_GUEST_IPC_ONLY
    static const char harness_src[] =
        "(defn run-all []\n"
        "  (assert (((dyn :kikko-vm-sys) :self-test-vm-sys)) \"C VM syscall substrate self-test failed\")\n"
        "  ((dyn :suite-0))\n"
        "  (def proc (os/spawn [(dyn :self-exe) \"--ping\"] :p {:out :pipe}))\n"
        "  (def out (:read (get proc :out) :all))\n"
        "  (:close (get proc :out))\n"
        "  (def rc (os/proc-wait proc))\n"
        "  (assert (and (= rc 0) (= (string out) \"pong\\n\")) \"ev loop os/spawn --ping failed\")\n"
        "  (print (dyn :label) \" --self-test-all ok\")\n"
        "  0)\n";
#else
    static const char harness_src[] =
        "(defn run-all []\n"
        "  (assert (((dyn :kikko-vm-sys) :self-test-vm-sys)) \"C VM syscall substrate self-test failed\")\n"
        "  ((dyn :suite-0))\n"
        "  ((dyn :suite-1))\n"
        "  ((dyn :suite-2))\n"
        "  (def proc (os/spawn [(dyn :self-exe) \"--ping\"] :p {:out :pipe}))\n"
        "  (def out (:read (get proc :out) :all))\n"
        "  (:close (get proc :out))\n"
        "  (def rc (os/proc-wait proc))\n"
        "  (assert (and (= rc 0) (= (string out) \"pong\\n\")) \"ev loop os/spawn --ping failed\")\n"
        "  (print (dyn :label) \" --self-test-all ok\")\n"
        "  0)\n";
#endif

    Janet eval_out = janet_wrap_nil();
    if (janet_dostring(runner_env, harness_src, "self-test-all", &eval_out) != 0) {
        janet_gcunroot(janet_wrap_table(runner_env));
        return 1;
    }

    Janet run_fn = janet_wrap_nil();
    janet_resolve(runner_env, janet_csymbol("run-all"), &run_fn);
    if (!janet_checktype(run_fn, JANET_FUNCTION)) {
        janet_gcunroot(janet_wrap_table(runner_env));
        return 1;
    }

    JanetFiber *fiber = janet_fiber(janet_unwrap_function(run_fn), 64, 0, NULL);
    fiber->env = runner_env;
    janet_gcroot(janet_wrap_fiber(fiber));
    int rc = janet_loop_fiber(fiber);
    janet_gcunroot(janet_wrap_fiber(fiber));
    janet_gcunroot(janet_wrap_table(runner_env));
    return rc;
}

/* Guest `kikko-clip clear`: `(sec-clip-clear clear-argv-or-nil env clip-file-or-nil timeout-ms)` */
static Janet c_sec_clip_clear(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    int64_t tms = 5000;
    if (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) {
        if (!parse_int_arg(argv[3], &tms) || tms < 0) tms = 5000;
    }
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[1], &nenv);
    char **clear_argv = NULL;
    int clear_argc = 0;
    if (!janet_checktype(argv[0], JANET_NIL)) {
        clear_argv = janet_argv_to_c(argv[0], "", &clear_argc);
    }
    const char *clip_file = janet_checktype(argv[2], JANET_STRING)
                                ? (const char *)janet_unwrap_string(argv[2])
                                : NULL;

    if (clip_file) kikko_sec_wipe_and_unlink(clip_file);

    int ok = 1, rc = 0;
    if (clear_argv && clear_argc >= 1 && clear_argv[0] && clear_argv[0][0]) {
        KikkoSecBuf dummy;
        if (kikko_secbuf_alloc(&dummy, 64) == 0) {
            KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
            int frc = kikko_sec_spawn_feed(&dummy, clear_argv[0], clear_argv, env, nenv, &raw_opts,
                                           NULL, 0, NULL, clamp_int(tms, 100, INT_MAX), &rc);
            kikko_secbuf_free(&dummy);
            ok = (frc == 0 && rc == 0);
        } else {
            ok = 0;
        }
    }
    free(env);
    free(clear_argv);
    return make_sec_res(ok, 0, ok ? NULL : "clear-failed", rc, NULL, 0, 0);
}

/* Detached, bounded-timeout stdin feeder for short payloads (e.g. broker URL -> `wl-copy`):
 * `(sec-feed-bytes-cmd bytes prog-argv env timeout-ms)` */
static Janet c_sec_feed_bytes_cmd(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    JanetByteView bytes = janet_getbytes(argv, 0);
    int64_t tms = 5000;
    if (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) {
        if (!parse_int_arg(argv[3], &tms) || tms < 0) tms = 5000;
    }
    size_t nenv = 0;
    KikkoSecEnv *env = extract_sec_env(argv[2], &nenv);
    int c_argc = 0;
    char **c_argv = janet_argv_to_c(argv[1], "", &c_argc);
    if (c_argc < 1 || !c_argv[0] || !c_argv[0][0] || bytes.len < 0 || (size_t)bytes.len > KIKKO_SECBUF_MAX_CAP) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "bad-args", 1, NULL, 0, 0);
    }

    KikkoSecBuf sb;
    size_t alloc_sz = (bytes.len > 0) ? (size_t)bytes.len : 64U;
    if (kikko_secbuf_alloc(&sb, alloc_sz) != 0) {
        free(c_argv);
        free(env);
        return make_sec_res(0, 0, "alloc", 1, NULL, 0, 0);
    }
    int was_locked = sb.locked;
    if (bytes.len > 0) {
        memcpy(sb.data, bytes.bytes, (size_t)bytes.len);
        sb.len = (size_t)bytes.len;
    }
    int rc = 1;
    KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
    int frc = kikko_sec_spawn_feed(&sb, c_argv[0], c_argv, env, nenv, &raw_opts,
                                   NULL, 0, NULL, clamp_int(tms, 100, INT_MAX), &rc);
    size_t nbytes = sb.len;
    kikko_secbuf_free(&sb);
    free(c_argv);
    free(env);
    int ok = (frc == 0 && rc == 0);
    return make_sec_res(ok, nbytes, ok ? NULL : (frc != 0 ? "timeout" : "cmd-failed"), rc, NULL, 0, was_locked);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    if (argc == 2 && strcmp(argv[1], "--ping") == 0) {
        static const char pong[] = "pong\n";
        ssize_t w = write(STDOUT_FILENO, pong, sizeof(pong) - 1);
        return (w == (ssize_t)(sizeof(pong) - 1)) ? 0 : 1;
    }

    const char *orig_argv0 = (argc > 0 && argv[0] != NULL) ? argv[0] : "kikko-vm-cli";
    const char *orig_base = path_basename(orig_argv0);
    const char *effective_argv0 = orig_argv0;
    int arg_start = 1;

    int is_generic_bin = (strcmp(orig_base, "kikko-vm-cli") == 0 ||
                          strcmp(orig_base, "kikko-guest-ipc") == 0);
    if (is_generic_bin && argc >= 2 && strncmp(argv[1], "--multicall=", 12) == 0) {
        effective_argv0 = argv[1] + 12;
        arg_start = 2;
    }
    const char *prog_base = path_basename(effective_argv0);

    janet_init();
    JanetTable *core_env = janet_core_env(NULL);
    janet_gcroot(janet_wrap_table(core_env));

    JanetTable *sys_tbl = janet_table(52);
    janet_table_put(sys_tbl, janet_ckeywordv("harden-process"),          janet_wrap_cfunction(c_harden_process));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-push"),           janet_wrap_cfunction(c_sec_clip_push_fd));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-pull-fd"),        janet_wrap_cfunction(c_sec_clip_pull_fd));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-guest-push"),     janet_wrap_cfunction(c_sec_clip_guest_push));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-guest-pull"),     janet_wrap_cfunction(c_sec_clip_guest_pull));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-stdin-to-dest"),  janet_wrap_cfunction(c_sec_clip_stdin_to_dest));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-src-to-stdout"),  janet_wrap_cfunction(c_sec_clip_src_to_stdout));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-clip-clear"),          janet_wrap_cfunction(c_sec_clip_clear));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-feed-bytes-cmd"),      janet_wrap_cfunction(c_sec_feed_bytes_cmd));
    janet_table_put(sys_tbl, janet_ckeywordv("sec-feed-secret-cmd"),     janet_wrap_cfunction(c_sec_feed_secret_cmd));
    janet_table_put(sys_tbl, janet_ckeywordv("euid"),                    janet_wrap_cfunction(c_euid));
    janet_table_put(sys_tbl, janet_ckeywordv("username"),          janet_wrap_cfunction(c_username));
    janet_table_put(sys_tbl, janet_ckeywordv("sysinfo-mem-kib"),   janet_wrap_cfunction(c_sysinfo_mem_kib));
    janet_table_put(sys_tbl, janet_ckeywordv("nproc"),             janet_wrap_cfunction(c_nproc));
    janet_table_put(sys_tbl, janet_ckeywordv("file-stat"),         janet_wrap_cfunction(c_file_stat));
    janet_table_put(sys_tbl, janet_ckeywordv("read-root-file"),    janet_wrap_cfunction(c_read_root_file));
    janet_table_put(sys_tbl, janet_ckeywordv("read-bounded-file"), janet_wrap_cfunction(c_read_bounded_file));
    janet_table_put(sys_tbl, janet_ckeywordv("flock-lock"),        janet_wrap_cfunction(c_flock_lock));
    janet_table_put(sys_tbl, janet_ckeywordv("flock-unlock"),      janet_wrap_cfunction(c_flock_unlock));
    janet_table_put(sys_tbl, janet_ckeywordv("kill-pid"),          janet_wrap_cfunction(c_kill_pid));
    janet_table_put(sys_tbl, janet_ckeywordv("proc-cmdline"),      janet_wrap_cfunction(c_proc_cmdline));
    janet_table_put(sys_tbl, janet_ckeywordv("wait-path"),         janet_wrap_cfunction(c_wait_path));
    janet_table_put(sys_tbl, janet_ckeywordv("execv"),             janet_wrap_cfunction(c_execv));
    janet_table_put(sys_tbl, janet_ckeywordv("spawn-detached"),    janet_wrap_cfunction(c_spawn_detached));
    janet_table_put(sys_tbl, janet_ckeywordv("supervise"),         janet_wrap_cfunction(c_supervise));
    janet_table_put(sys_tbl, janet_ckeywordv("vsock-connect"),     janet_wrap_cfunction(c_vsock_connect));
    janet_table_put(sys_tbl, janet_ckeywordv("vsock-listen"),      janet_wrap_cfunction(c_vsock_listen));
    janet_table_put(sys_tbl, janet_ckeywordv("vsock-accept"),      janet_wrap_cfunction(c_vsock_accept));
    janet_table_put(sys_tbl, janet_ckeywordv("unix-connect"),      janet_wrap_cfunction(c_unix_connect));
    janet_table_put(sys_tbl, janet_ckeywordv("unix-listen"),       janet_wrap_cfunction(c_unix_listen));
    janet_table_put(sys_tbl, janet_ckeywordv("unix-accept"),       janet_wrap_cfunction(c_unix_accept));
    janet_table_put(sys_tbl, janet_ckeywordv("ch-vsock-connect"),  janet_wrap_cfunction(c_ch_vsock_connect));
    janet_table_put(sys_tbl, janet_ckeywordv("fd-write-all"),      janet_wrap_cfunction(c_fd_write_all));
    janet_table_put(sys_tbl, janet_ckeywordv("fd-read-line"),      janet_wrap_cfunction(c_fd_read_line));
    janet_table_put(sys_tbl, janet_ckeywordv("fd-read-bounded"),   janet_wrap_cfunction(c_fd_read_bounded));
    janet_table_put(sys_tbl, janet_ckeywordv("fd-close"),          janet_wrap_cfunction(c_fd_close));
    janet_table_put(sys_tbl, janet_ckeywordv("poll-fds"),          janet_wrap_cfunction(c_poll_fds));
    janet_table_put(sys_tbl, janet_ckeywordv("tty-size"),          janet_wrap_cfunction(c_tty_size));
    janet_table_put(sys_tbl, janet_ckeywordv("unix-tty-attach"),   janet_wrap_cfunction(c_unix_tty_attach));
    janet_table_put(sys_tbl, janet_ckeywordv("unix-bridge-serve"), janet_wrap_cfunction(c_unix_bridge_serve));
    janet_table_put(sys_tbl, janet_ckeywordv("self-test-vm-sys"),  janet_wrap_cfunction(c_self_test_vm_sys));
    janet_table_put(core_env, janet_ckeywordv("kikko-vm-sys"),     janet_wrap_table(sys_tbl));

    if (argc >= 2 &&
        (strcmp(argv[1], "--self-test-all") == 0 ||
         ((strcmp(prog_base, "kikko-vm-cli") == 0 || strcmp(prog_base, "kikko-guest-ipc") == 0) &&
          strcmp(argv[1], "--self-test") == 0))) {
        int st_rc = run_self_test_all(core_env, orig_argv0);
        janet_gcunroot(janet_wrap_table(core_env));
        janet_deinit();
        return st_rc;
    }

    const char *src_text = NULL;
    const char *src_name = NULL;
#ifdef KIKKO_GUEST_IPC_ONLY
    src_text = (const char *)kikko_guest_ipc_janet_src;
    src_name = "kikko-guest-ipc.janet";
#else
    KikkoVmTool tool = classify_vm_tool(prog_base, argc, argv, arg_start);
    switch (tool) {
        case VM_TOOL_LAUNCH:
            src_text = (const char *)kikko_vm_launch_janet_src;
            src_name = "kikko-vm-launch.janet";
            break;
        case VM_TOOL_VSOCK:
            src_text = (const char *)kikko_vsock_cli_janet_src;
            src_name = "kikko-vsock-cli.janet";
            break;
        case VM_TOOL_TOOLS:
        default:
            src_text = (const char *)kikko_vm_tools_janet_src;
            src_name = "kikko-vm-tools.janet";
            break;
    }
#endif

    JanetTable *app_env = janet_table(64);
    app_env->proto = core_env;
    janet_gcroot(janet_wrap_table(app_env));

    JanetArray *args_arr = janet_array((argc - arg_start) + 1);
    janet_array_push(args_arr, janet_cstringv(effective_argv0));
    for (int i = arg_start; i < argc; i++) {
        janet_array_push(args_arr, janet_cstringv(argv[i]));
    }
    janet_table_put(app_env, janet_ckeywordv("args"), janet_wrap_array(args_arr));

    Janet eval_out = janet_wrap_nil();
    if (janet_dostring(app_env, src_text, src_name, &eval_out) != 0) {
        janet_gcunroot(janet_wrap_table(app_env));
        janet_gcunroot(janet_wrap_table(core_env));
        janet_deinit();
        return 1;
    }

    Janet main_fn = janet_wrap_nil();
    janet_resolve(app_env, janet_csymbol("main"), &main_fn);
    int rc = 0;
    if (janet_checktype(main_fn, JANET_FUNCTION)) {
        JanetFiber *fiber = janet_fiber(janet_unwrap_function(main_fn), 64,
                                        args_arr->count, args_arr->data);
        fiber->env = app_env;
        janet_gcroot(janet_wrap_fiber(fiber));
        rc = janet_loop_fiber(fiber);
        janet_gcunroot(janet_wrap_fiber(fiber));
    } else {
        fprintf(stderr, "kikko-vm-cli: entrypoint main missing in %s\n", src_name);
        rc = 1;
    }

    janet_gcunroot(janet_wrap_table(app_env));
    janet_gcunroot(janet_wrap_table(core_env));
    janet_deinit();
    return rc;
}
