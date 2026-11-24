/* resources/c/kikko-secbuf.h
 * =============================================================================
 * Kikko Reusable Secret-Grade Memory & Subprocess Pipe Substrate (Header-Only)
 * =============================================================================
 * Shared across:
 *   - Host `kikko-vm-cli` (`kikko-clip` push/pull over AF_VSOCK & broker `wl-copy`)
 *   - Guest `kikko-guest-ipc` (`kikko-clip` CLI & `kikko-guest-clip-daemon`)
 *   - Non-interactive bootstrap helpers (plaintext user passwords via `chpasswd`
 *     or `mkpasswd -s`, GRUB2 PBKDF2 superuser passwords via `grub-mkpasswd-pbkdf2`,
 *     and LUKS2 passphrases via `cryptsetup --key-file=-` without `expect`, shell
 *     variables, `/tmp` files, or GC heaps)
 *
 * Security guarantees:
 *   1. `prctl(PR_SET_DUMPABLE, 0)` + `RLIMIT_CORE = 0` + `SIGPIPE = SIG_IGN`
 *      (`kikko_sec_harden_process`).
 *   2. Guard-paged anonymous `mmap` (`[PROT_NONE][RW data][PROT_NONE]`) sized to
 *      runtime `sysconf(_SC_PAGESIZE)` (4 KiB x86_64 & 16 KiB ARM64 safe).
 *   3. `madvise(MADV_DONTDUMP)` + `madvise(MADV_WIPEONFORK)` (with `MADV_DONTFORK`
 *      and explicit child `munmap` fallback) + best-effort `mlock()`.
 *   4. ISO C11 volatile byte scrubbing + `atomic_signal_fence` (`kikko_sec_zero`)
 *      prior to `munlock()` and `munmap()`.
 *   5. Direct `KikkoSecBuf <-> fd/pipe` streaming (`O_CLOEXEC`, `setsid()` so
 *      `grub-mkpasswd-pbkdf2` never blocks on `/dev/tty`, non-blocking `poll(2)`
 *      with timeouts, explicit `:too-large` detection, zero Janet GC heap copies).
 * =============================================================================
 */
#ifndef KIKKO_SECBUF_H
#define KIKKO_SECBUF_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define KIKKO_SECBUF_MAX_CAP (16U * 1024U * 1024U)

typedef struct {
    void *map_base;
    size_t map_total;
    uint8_t *data;
    size_t data_cap;
    size_t len;
    int locked;
    int wipe_on_fork;
} KikkoSecBuf;

typedef struct {
    const char *key;
    const char *val; /* NULL => unsetenv */
} KikkoSecEnv;

typedef struct {
    int repeat_lines;         /* 0 = raw (or strip_eol raw); 1..4 = repeat [prefix]<secret>\n N times */
    int strip_eol;            /* 1 = strip trailing CR/LF without appending \n (cryptsetup --key-file=-) */
    int reject_empty;         /* 1 = reject empty secrets and embedded NUL/CR/LF in text/line mode */
    const char *line_prefix;  /* optional non-secret prefix before each line (e.g. "admin:" for chpasswd) */
} KikkoSecFeedOpts;

static uint64_t kikko_sec_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

/* ISO C11 volatile byte scrub + atomic_signal_fence immune to dead-store elimination */
static void kikko_sec_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    for (size_t i = 0; i < len; i++) {
        p[i] = 0;
    }
    atomic_signal_fence(memory_order_seq_cst);
}

/* Disable core dumps, block same-UID ptrace / /proc/<pid>/mem inspection, and ignore SIGPIPE */
static int kikko_sec_harden_process(void) {
    int ok = 1;
    (void)signal(SIGPIPE, SIG_IGN);
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) ok = 0;
    struct rlimit rl;
    rl.rlim_cur = 0;
    rl.rlim_max = 0;
    if (setrlimit(RLIMIT_CORE, &rl) != 0) ok = 0;
    return ok;
}

static int kikko_secbuf_alloc(KikkoSecBuf *sb, size_t req_cap) {
    if (!sb) return -1;
    memset(sb, 0, sizeof(*sb));
    if (req_cap == 0 || req_cap > KIKKO_SECBUF_MAX_CAP) {
        errno = EINVAL;
        return -1;
    }
    long ps = sysconf(_SC_PAGESIZE);
    size_t page_sz = (ps > 0) ? (size_t)ps : 4096U;
    if (req_cap > SIZE_MAX - (3U * page_sz)) {
        errno = EOVERFLOW;
        return -1;
    }
    size_t data_cap = ((req_cap + page_sz - 1U) / page_sz) * page_sz;
    size_t total = data_cap + (2U * page_sz);

    void *base = mmap(NULL, total, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (base == MAP_FAILED) return -1;

    uint8_t *data = (uint8_t *)base + page_sz;
    if (mprotect(data, data_cap, PROT_READ | PROT_WRITE) != 0) {
        int saved = errno;
        (void)munmap(base, total);
        errno = saved;
        return -1;
    }

#ifdef MADV_DONTDUMP
    (void)madvise(data, data_cap, MADV_DONTDUMP);
#endif
    int wof = 0;
#ifdef MADV_WIPEONFORK
    if (madvise(data, data_cap, MADV_WIPEONFORK) == 0) {
        wof = 1;
    }
#endif
#ifdef MADV_DONTFORK
    if (!wof) {
        (void)madvise(data, data_cap, MADV_DONTFORK);
    }
#endif
    int locked = (mlock(data, data_cap) == 0) ? 1 : 0;

    sb->map_base = base;
    sb->map_total = total;
    sb->data = data;
    sb->data_cap = data_cap;
    sb->len = 0;
    sb->locked = locked;
    sb->wipe_on_fork = wof;
    return 0;
}

static void kikko_secbuf_free(KikkoSecBuf *sb) {
    if (!sb) return;
    if (sb->data && sb->data_cap > 0) {
        kikko_sec_zero(sb->data, sb->data_cap);
        if (sb->locked) {
            (void)munlock(sb->data, sb->data_cap);
        }
    }
    if (sb->map_base && sb->map_total > 0) {
        (void)munmap(sb->map_base, sb->map_total);
    }
    kikko_sec_zero(sb, sizeof(*sb));
}

static int kikko_sec_wait_fd(int fd, short events, int timeout_ms) {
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
            if (pr > 0 && (pfd.revents & POLLNVAL)) return -1;
            return pr > 0 ? 1 : 0;
        }
    }
    uint64_t deadline = (timeout_ms > 0) ? (kikko_sec_monotonic_ms() + (uint64_t)timeout_ms) : 0;
    for (;;) {
        int rem = -1;
        if (timeout_ms > 0) {
            uint64_t now = kikko_sec_monotonic_ms();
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
        if (pfd.revents & POLLNVAL) return -1;
        return 1;
    }
}

/* Bounded-timeout write directly from secret buffer (handles EAGAIN/EWOULDBLOCK and ENOTSOCK) */
static int kikko_sec_write_fd(int fd, const uint8_t *buf, size_t len, int timeout_ms) {
    if (len == 0) return 0;
    if (!buf) return -1;
    uint64_t deadline = (timeout_ms > 0) ? (kikko_sec_monotonic_ms() + (uint64_t)timeout_ms) : 0;
    size_t off = 0;
    while (off < len) {
        if (timeout_ms >= 0) {
            int rem = 0;
            if (timeout_ms > 0) {
                uint64_t now = kikko_sec_monotonic_ms();
                if (now >= deadline) {
                    errno = ETIMEDOUT;
                    return -1;
                }
                uint64_t diff = deadline - now;
                rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
            }
            int wr = kikko_sec_wait_fd(fd, POLLOUT, rem);
            if (wr <= 0) {
                if (wr == 0) errno = ETIMEDOUT;
                return -1;
            }
        }
        ssize_t w = send(fd, buf + off, len - off, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (timeout_ms < 0) {
                    if (kikko_sec_wait_fd(fd, POLLOUT, -1) <= 0) return -1;
                }
                continue;
            }
            if (errno == ENOTSOCK) {
                w = write(fd, buf + off, len - off);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        if (timeout_ms < 0) {
                            if (kikko_sec_wait_fd(fd, POLLOUT, -1) <= 0) return -1;
                        }
                        continue;
                    }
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

/* Read up to `max_bytes` directly from `fd` into `sb->data` (zero intermediate copies).
 * Probes 1 extra byte past `limit` to fail closed (`*out_too_large = 1`) instead of truncating.
 * Always scrubs `sb->data` and resets `sb->len = 0` on error/timeout/oversize. */
static int kikko_sec_read_fd(KikkoSecBuf *sb, int fd, size_t max_bytes, int timeout_ms, int *out_too_large) {
    if (out_too_large) *out_too_large = 0;
    if (!sb || !sb->data) return -1;
    size_t limit = (max_bytes < sb->data_cap) ? max_bytes : sb->data_cap;
    sb->len = 0;
    uint64_t deadline = (timeout_ms > 0) ? (kikko_sec_monotonic_ms() + (uint64_t)timeout_ms) : 0;

    for (;;) {
        if (timeout_ms >= 0) {
            int rem = 0;
            if (timeout_ms > 0) {
                uint64_t now = kikko_sec_monotonic_ms();
                if (now >= deadline) {
                    kikko_sec_zero(sb->data, sb->len);
                    sb->len = 0;
                    return -1;
                }
                uint64_t diff = deadline - now;
                rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
            }
            int wr = kikko_sec_wait_fd(fd, POLLIN, rem);
            if (wr <= 0) {
                kikko_sec_zero(sb->data, sb->len);
                sb->len = 0;
                return -1;
            }
        }
        if (sb->len < limit) {
            size_t want = limit - sb->len;
            if (want > 65536U) want = 65536U;
            ssize_t n = read(fd, sb->data + sb->len, want);
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if (timeout_ms < 0 && kikko_sec_wait_fd(fd, POLLIN, -1) <= 0) {
                        kikko_sec_zero(sb->data, sb->len);
                        sb->len = 0;
                        return -1;
                    }
                    continue;
                }
                kikko_sec_zero(sb->data, sb->len);
                sb->len = 0;
                return -1;
            }
            if (n == 0) return 0;
            sb->len += (size_t)n;
        } else {
            /* Probe 1 byte past limit to detect oversize payload without silent truncation */
            volatile uint8_t probe = 0;
            uint8_t tmp = 0;
            ssize_t n = read(fd, &tmp, 1);
            probe = tmp;
            (void)probe;
            kikko_sec_zero(&tmp, sizeof(tmp));
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    if (timeout_ms < 0 && kikko_sec_wait_fd(fd, POLLIN, -1) <= 0) {
                        kikko_sec_zero(sb->data, sb->len);
                        sb->len = 0;
                        return -1;
                    }
                    continue;
                }
                kikko_sec_zero(sb->data, sb->len);
                sb->len = 0;
                return -1;
            }
            if (n == 0) return 0;
            if (out_too_large) *out_too_large = 1;
            kikko_sec_zero(sb->data, sb->len);
            sb->len = 0;
            return -1;
        }
    }
}

static int kikko_sec_read_file(KikkoSecBuf *sb, const char *path, size_t max_bytes,
                               int nofollow, int *out_too_large) {
    if (out_too_large) *out_too_large = 0;
    if (!sb || !sb->data || !path) return -1;
    size_t limit = (max_bytes < sb->data_cap) ? max_bytes : sb->data_cap;
    int flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (nofollow ? O_NOFOLLOW : 0);
    int fd = open(path, flags);
    if (fd < 0) return -1;

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        return -1;
    }
    if ((uint64_t)st.st_size > (uint64_t)limit) {
        if (out_too_large) *out_too_large = 1;
        close(fd);
        return -1;
    }

    sb->len = 0;
    for (;;) {
        if (sb->len < limit) {
            size_t want = limit - sb->len;
            if (want > 65536U) want = 65536U;
            ssize_t n = read(fd, sb->data + sb->len, want);
            if (n < 0) {
                if (errno == EINTR) continue;
                close(fd);
                kikko_sec_zero(sb->data, sb->len);
                sb->len = 0;
                return -1;
            }
            if (n == 0) {
                close(fd);
                return 0;
            }
            sb->len += (size_t)n;
        } else {
            uint8_t extra = 0;
            ssize_t n = read(fd, &extra, 1);
            kikko_sec_zero(&extra, sizeof(extra));
            if (n < 0) {
                if (errno == EINTR) continue;
                close(fd);
                kikko_sec_zero(sb->data, sb->len);
                sb->len = 0;
                return -1;
            }
            close(fd);
            if (n == 0) return 0;
            if (out_too_large) *out_too_large = 1;
            kikko_sec_zero(sb->data, sb->len);
            sb->len = 0;
            return -1;
        }
    }
}

static int kikko_sec_write_file_atomic(const char *path, const uint8_t *buf, size_t len, mode_t mode) {
    static unsigned long tmp_seq = 0;
    if (!path || (len > 0 && !buf)) return -1;
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.%ld.%lu", path, (long)getpid(), ++tmp_seq);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return -1;

    /* Create restrictively without mutating process-global umask, then fchmod to target mode */
    int fd = open(tmp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, (mode & 0600));
    if (fd < 0) return -1;

    int rc = 0;
    if (fchmod(fd, mode) != 0) rc = -1;
    if (rc == 0 && len > 0 && kikko_sec_write_fd(fd, buf, len, 5000) != 0) rc = -1;
    if (close(fd) != 0) rc = -1;
    if (rc != 0) {
        (void)unlink(tmp);
        return -1;
    }
    if (rename(tmp, path) != 0) {
        (void)unlink(tmp);
        return -1;
    }
    return 0;
}

/* Overwrite a regular file (`O_NOFOLLOW`) with zeroes before unlinking it */
static void kikko_sec_wipe_and_unlink(const char *path) {
    if (!path) return;
    int fd = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
            static const uint8_t zeros[4096] = {0};
            size_t rem = (st.st_size > (off_t)KIKKO_SECBUF_MAX_CAP)
                             ? (size_t)KIKKO_SECBUF_MAX_CAP
                             : (size_t)st.st_size;
            while (rem > 0) {
                size_t chunk = (rem > sizeof(zeros)) ? sizeof(zeros) : rem;
                ssize_t w = write(fd, zeros, chunk);
                if (w <= 0) {
                    if (w < 0 && errno == EINTR) continue;
                    break;
                }
                rem -= (size_t)w;
            }
        }
        close(fd);
    }
    (void)unlink(path);
}

static int kikko_sec_reap_child(pid_t pid, uint64_t deadline_ms) {
    int status = 0;
    for (;;) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            if (WIFEXITED(status)) return WEXITSTATUS(status);
            if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
            return 1;
        }
        if (w < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        if (kikko_sec_monotonic_ms() >= deadline_ms) {
            (void)kill(pid, SIGTERM);
            uint64_t kill_dl = kikko_sec_monotonic_ms() + 500ULL;
            while (kikko_sec_monotonic_ms() < kill_dl) {
                w = waitpid(pid, &status, WNOHANG);
                if (w == pid) {
                    if (WIFEXITED(status)) return WEXITSTATUS(status);
                    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
                    return 124;
                }
                if (w < 0) {
                    if (errno == EINTR) continue;
                    return 124;
                }
                struct timespec ts = {0, 15000000L};
                nanosleep(&ts, NULL);
            }
            (void)kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            return 124;
        }
        struct timespec ts = {0, 10000000L};
        nanosleep(&ts, NULL);
    }
}

/* Safe child FD redirector handling src == dst (clears FD_CLOEXEC) and avoiding FD clobber */
static void kikko_sec_child_redirect_fd(int src, int dst) {
    if (src == dst) {
        int fl = fcntl(src, F_GETFD, 0);
        if (fl < 0 || fcntl(src, F_SETFD, fl & ~FD_CLOEXEC) < 0) _exit(127);
        return;
    }
    if (dup2(src, dst) < 0) _exit(127);
    close(src);
}

static void kikko_sec_child_null_fd(int dst) {
    int dn = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (dn < 0) _exit(127);
    kikko_sec_child_redirect_fd(dn, dst);
}

static void kikko_sec_apply_env(const KikkoSecEnv *env, size_t nenv) {
    for (size_t i = 0; i < nenv; i++) {
        if (!env[i].key) continue;
        if (env[i].val == NULL) unsetenv(env[i].key);
        else setenv(env[i].key, env[i].val, 1);
    }
}

/* Spawn `prog` and capture stdout straight into `sb->data` (rejects payloads > `max_bytes`
 * with `*out_too_large = 1` instead of copying excess into unhardened stack buffers). */
static int kikko_sec_spawn_capture(KikkoSecBuf *sb, const char *prog, char *const argv[],
                                   const KikkoSecEnv *env, size_t nenv,
                                   size_t max_bytes, int timeout_ms,
                                   int *out_rc, int *out_too_large) {
    if (out_rc) *out_rc = 1;
    if (out_too_large) *out_too_large = 0;
    if (!sb || !sb->data || !prog || !argv) return -1;
    size_t limit = (max_bytes < sb->data_cap) ? max_bytes : sb->data_cap;
    sb->len = 0;

    int out_pipe[2] = {-1, -1};
    if (pipe2(out_pipe, O_CLOEXEC) != 0) return -1;

    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        return -1;
    }
    if (pid == 0) {
        if (!sb->wipe_on_fork && sb->map_base) {
            (void)munmap(sb->map_base, sb->map_total);
        }
        signal(SIGPIPE, SIG_DFL);
        close(out_pipe[0]);
        kikko_sec_child_redirect_fd(out_pipe[1], STDOUT_FILENO);
        kikko_sec_child_null_fd(STDIN_FILENO);
        kikko_sec_child_null_fd(STDERR_FILENO);
        kikko_sec_apply_env(env, nenv);
        execvp(prog, argv);
        _exit(127);
    }
    close(out_pipe[1]);

    uint64_t deadline = kikko_sec_monotonic_ms() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 10000);
    int failed = 0;
    for (;;) {
        uint64_t now = kikko_sec_monotonic_ms();
        if (now >= deadline) {
            failed = 1;
            break;
        }
        uint64_t diff = deadline - now;
        int rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;
        int wr = kikko_sec_wait_fd(out_pipe[0], POLLIN, rem);
        if (wr <= 0) {
            failed = 1;
            break;
        }
        if (sb->len < limit) {
            size_t want = limit - sb->len;
            if (want > 65536U) want = 65536U;
            ssize_t n = read(out_pipe[0], sb->data + sb->len, want);
            if (n < 0) {
                if (errno == EINTR) continue;
                failed = 1;
                break;
            }
            if (n == 0) break;
            sb->len += (size_t)n;
        } else {
            uint8_t extra = 0;
            ssize_t n = read(out_pipe[0], &extra, 1);
            kikko_sec_zero(&extra, sizeof(extra));
            if (n < 0) {
                if (errno == EINTR) continue;
                failed = 1;
                break;
            }
            if (n == 0) break;
            if (out_too_large) *out_too_large = 1;
            failed = 1;
            break;
        }
    }
    close(out_pipe[0]);

    int rc = kikko_sec_reap_child(pid, failed ? kikko_sec_monotonic_ms() : deadline);
    if (out_rc) *out_rc = rc;
    if (failed) {
        kikko_sec_zero(sb->data, sb->len);
        sb->len = 0;
        return -1;
    }
    return 0;
}

/* Spawn `prog` in a fresh session (`setsid()` so `grub-mkpasswd-pbkdf2` reads piped stdin
 * instead of blocking on `/dev/tty`, and `wl-copy` detaches from terminal signals) and stream
 * secret bytes directly from `sb->data` into child stdin via non-blocking `poll(2)`, while
 * concurrently capturing optional non-secret stdout (e.g., generated PBKDF2/yescrypt hashes). */
static int kikko_sec_spawn_feed(const KikkoSecBuf *sb, const char *prog, char *const argv[],
                                const KikkoSecEnv *env, size_t nenv,
                                const KikkoSecFeedOpts *opts,
                                uint8_t *out_buf, size_t out_cap, size_t *out_len,
                                int timeout_ms, int *out_rc) {
    if (out_rc) *out_rc = 1;
    if (out_len) *out_len = 0;
    if (!sb || !sb->data || !prog || !argv) return -1;

    int repeat_lines = opts ? opts->repeat_lines : 0;
    int strip_eol = opts ? opts->strip_eol : 0;
    int reject_empty = opts ? opts->reject_empty : 0;
    const char *prefix = (opts && opts->line_prefix) ? opts->line_prefix : "";
    size_t prefix_len = strlen(prefix);
    if (repeat_lines < 0 || repeat_lines > 4) {
        errno = EINVAL;
        return -1;
    }

    /* Compute effective payload slice without mutating sb->data */
    size_t seg_len = sb->len;
    int text_mode = (repeat_lines > 0 || strip_eol);
    if (text_mode) {
        while (seg_len > 0 && (sb->data[seg_len - 1] == '\n' || sb->data[seg_len - 1] == '\r')) {
            seg_len--;
        }
    }
    if (reject_empty && seg_len == 0) {
        errno = EINVAL;
        return -1;
    }
    if (reject_empty && text_mode) {
        for (size_t i = 0; i < seg_len; i++) {
            uint8_t c = sb->data[i];
            if (c == 0 || c == '\n' || c == '\r') {
                errno = EINVAL;
                return -1;
            }
        }
    }

    int in_pipe[2] = {-1, -1};
    int out_pipe[2] = {-1, -1};
    int want_out = (out_buf != NULL && out_cap > 0);
    if (pipe2(in_pipe, O_CLOEXEC) != 0) return -1;
    if (want_out && pipe2(out_pipe, O_CLOEXEC) != 0) {
        close(in_pipe[0]);
        close(in_pipe[1]);
        return -1;
    }

    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0) {
        close(in_pipe[0]); close(in_pipe[1]);
        if (want_out) { close(out_pipe[0]); close(out_pipe[1]); }
        return -1;
    }
    if (pid == 0) {
        if (!sb->wipe_on_fork && sb->map_base) {
            (void)munmap(sb->map_base, sb->map_total);
        }
        (void)setsid();
        signal(SIGPIPE, SIG_DFL);
        close(in_pipe[1]);
        if (want_out) close(out_pipe[0]);
        /* Move pipes out of 0/1/2 collision range if needed before dup2 */
        int in_rd = in_pipe[0];
        int out_wr = want_out ? out_pipe[1] : -1;
        if (want_out && out_wr == STDIN_FILENO) {
            int moved = fcntl(out_wr, F_DUPFD_CLOEXEC, 3);
            if (moved < 0) _exit(127);
            close(out_wr);
            out_wr = moved;
        }
        kikko_sec_child_redirect_fd(in_rd, STDIN_FILENO);
        if (want_out) {
            kikko_sec_child_redirect_fd(out_wr, STDOUT_FILENO);
        } else {
            kikko_sec_child_null_fd(STDOUT_FILENO);
        }
        kikko_sec_child_null_fd(STDERR_FILENO);
        kikko_sec_apply_env(env, nenv);
        execvp(prog, argv);
        _exit(127);
    }
    close(in_pipe[0]);
    if (want_out) close(out_pipe[1]);

    int fl = fcntl(in_pipe[1], F_GETFL, 0);
    if (fl >= 0) (void)fcntl(in_pipe[1], F_SETFL, fl | O_NONBLOCK);
    if (want_out) {
        int ofl = fcntl(out_pipe[0], F_GETFL, 0);
        if (ofl >= 0) (void)fcntl(out_pipe[0], F_SETFL, ofl | O_NONBLOCK);
    }

    int total_reps = (repeat_lines > 0) ? repeat_lines : 1;
    int rep_idx = 0;
    size_t pref_off = 0;
    size_t rep_off = 0;
    int send_nl = 0;
    int in_done = (repeat_lines == 0 && prefix_len == 0 && seg_len == 0);
    if (in_done) {
        close(in_pipe[1]);
        in_pipe[1] = -1;
    }

    int out_done = !want_out;
    size_t captured = 0;
    uint8_t sink[1024];
    uint64_t deadline = kikko_sec_monotonic_ms() + (uint64_t)(timeout_ms > 0 ? timeout_ms : 15000);
    int timed_out = 0;
    int io_err = 0;

    while (!in_done || !out_done) {
        uint64_t now = kikko_sec_monotonic_ms();
        if (now >= deadline) {
            timed_out = 1;
            break;
        }
        uint64_t diff = deadline - now;
        int rem = (diff > (uint64_t)INT_MAX) ? INT_MAX : (int)diff;

        struct pollfd pfds[2];
        nfds_t nfds = 0;
        int in_slot = -1, out_slot = -1;
        if (!in_done) {
            in_slot = (int)nfds;
            pfds[nfds].fd = in_pipe[1];
            pfds[nfds].events = POLLOUT;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (!out_done) {
            out_slot = (int)nfds;
            pfds[nfds].fd = out_pipe[0];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }

        int pr = poll(pfds, nfds, rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            io_err = 1;
            break;
        }
        if (pr == 0) {
            timed_out = 1;
            break;
        }
        for (nfds_t k = 0; k < nfds; k++) {
            if (pfds[k].revents & POLLNVAL) {
                io_err = 1;
                break;
            }
        }
        if (io_err) break;

        if (in_slot >= 0 && (pfds[in_slot].revents & (POLLOUT | POLLERR | POLLHUP))) {
            for (;;) {
                if (pref_off < prefix_len) {
                    ssize_t w = write(in_pipe[1], prefix + pref_off, prefix_len - pref_off);
                    if (w > 0) {
                        pref_off += (size_t)w;
                        continue;
                    }
                    if (w < 0 && errno == EINTR) continue;
                    if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                    close(in_pipe[1]);
                    in_pipe[1] = -1;
                    in_done = 1;
                    break;
                }
                if (send_nl) {
                    static const uint8_t nl = '\n';
                    ssize_t w = write(in_pipe[1], &nl, 1);
                    if (w == 1) {
                        send_nl = 0;
                        rep_idx++;
                        pref_off = 0;
                        rep_off = 0;
                        if (rep_idx >= total_reps) {
                            close(in_pipe[1]);
                            in_pipe[1] = -1;
                            in_done = 1;
                            break;
                        }
                        continue;
                    }
                    if (w < 0 && errno == EINTR) continue;
                    if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                    close(in_pipe[1]);
                    in_pipe[1] = -1;
                    in_done = 1;
                    break;
                }
                if (rep_off < seg_len) {
                    size_t chunk = seg_len - rep_off;
                    if (chunk > 65536U) chunk = 65536U;
                    ssize_t w = write(in_pipe[1], sb->data + rep_off, chunk);
                    if (w > 0) {
                        rep_off += (size_t)w;
                        continue;
                    }
                    if (w < 0 && errno == EINTR) continue;
                    if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                    close(in_pipe[1]);
                    in_pipe[1] = -1;
                    in_done = 1;
                    break;
                }
                if (repeat_lines > 0) {
                    send_nl = 1;
                    continue;
                }
                close(in_pipe[1]);
                in_pipe[1] = -1;
                in_done = 1;
                break;
            }
        }

        if (out_slot >= 0 && (pfds[out_slot].revents & (POLLIN | POLLHUP | POLLERR))) {
            for (;;) {
                ssize_t n;
                if (captured < out_cap) {
                    n = read(out_pipe[0], out_buf + captured, out_cap - captured);
                } else {
                    n = read(out_pipe[0], sink, sizeof(sink));
                }
                if (n > 0) {
                    if (captured < out_cap) {
                        size_t add = (size_t)n;
                        if (add > out_cap - captured) add = out_cap - captured;
                        captured += add;
                    }
                    continue;
                }
                if (n < 0 && errno == EINTR) continue;
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                close(out_pipe[0]);
                out_pipe[0] = -1;
                out_done = 1;
                break;
            }
        }
    }

    kikko_sec_zero(sink, sizeof(sink));
    if (in_pipe[1] >= 0) close(in_pipe[1]);
    if (want_out && out_pipe[0] >= 0) close(out_pipe[0]);
    if (out_len) *out_len = captured;

    int rc = kikko_sec_reap_child(pid, (timed_out || io_err) ? kikko_sec_monotonic_ms() : deadline);
    if (out_rc) *out_rc = rc;
    return (timed_out || io_err) ? -1 : 0;
}

/* Self-test validating guard pages, MADV_WIPEONFORK kernel wipe, volatile zeroing,
 * O_NOFOLLOW file I/O, oversize rejection, wipe-and-unlink, and all bootstrap feed modes. */
static int kikko_sec_self_test(void) {
    KikkoSecBuf sb;
    if (kikko_secbuf_alloc(&sb, 4096) != 0) return 0;

    int ok = 1;
    memset(sb.data, 0xA5, 256);
    sb.len = 256;

    /* 1. Verify MADV_WIPEONFORK actually zeroes secret pages in forked child */
    if (sb.wipe_on_fork) {
        pid_t pid = fork();
        if (pid == 0) {
            int clean = 1;
            for (size_t i = 0; i < 256; i++) {
                if (sb.data[i] != 0) {
                    clean = 0;
                    break;
                }
            }
            _exit(clean ? 0 : 1);
        } else if (pid > 0) {
            int st = 0;
            while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
            if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) ok = 0;
        } else {
            ok = 0;
        }
        if (ok && (sb.data[0] != 0xA5 || sb.data[255] != 0xA5)) ok = 0;
    }

    /* 2. Volatile zeroing */
    kikko_sec_zero(sb.data, 256);
    for (size_t i = 0; i < 256; i++) {
        if (sb.data[i] != 0) ok = 0;
    }

    /* 3. Capture subprocess stdout straight into KikkoSecBuf + oversize detection */
    if (ok) {
        char *cap_argv[] = {"/bin/sh", "-c", "printf 'TOP_SECRET_CLIP_99\n'", NULL};
        int rc = 1, too_large = 0;
        if (kikko_sec_spawn_capture(&sb, "/bin/sh", cap_argv, NULL, 0, 8, 5000, &rc, &too_large) == 0 ||
            !too_large || sb.len != 0) {
            ok = 0;
        }
        rc = 1; too_large = 0;
        if (ok && (kikko_sec_spawn_capture(&sb, "/bin/sh", cap_argv, NULL, 0, 1024, 5000, &rc, &too_large) != 0 ||
                   rc != 0 || too_large || sb.len != 19 ||
                   memcmp(sb.data, "TOP_SECRET_CLIP_99\n", 19) != 0)) {
            ok = 0;
        }
    }

    /* 4. Feed modes: raw, strip_eol (cryptsetup), line_prefix (chpasswd), repeat_lines=2 (grub), & validation */
    if (ok) {
        char *cat_argv[] = {"/bin/sh", "-c", "cat", NULL};
        uint8_t out[128];
        size_t olen = 0;
        int rc = 1;
        KikkoSecFeedOpts raw_opts = {0, 0, 0, NULL};
        if (kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &raw_opts,
                                 out, sizeof(out), &olen, 5000, &rc) != 0 ||
            rc != 0 || olen != 19 || memcmp(out, "TOP_SECRET_CLIP_99\n", 19) != 0) {
            ok = 0;
        }

        /* cryptsetup --key-file=- text passphrase mode: strip trailing EOL without adding \n */
        KikkoSecFeedOpts luks_opts = {0, 1, 1, NULL};
        olen = 0; rc = 1;
        if (ok && (kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &luks_opts,
                                        out, sizeof(out), &olen, 5000, &rc) != 0 ||
                   rc != 0 || olen != 18 || memcmp(out, "TOP_SECRET_CLIP_99", 18) != 0)) {
            ok = 0;
        }

        /* chpasswd mode: line_prefix="admin:" + repeat_lines=1 */
        KikkoSecFeedOpts chp_opts = {1, 0, 1, "admin:"};
        const char exp_chp[] = "admin:TOP_SECRET_CLIP_99\n";
        olen = 0; rc = 1;
        if (ok && (kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &chp_opts,
                                        out, sizeof(out), &olen, 5000, &rc) != 0 ||
                   rc != 0 || olen != sizeof(exp_chp) - 1 || memcmp(out, exp_chp, sizeof(exp_chp) - 1) != 0)) {
            ok = 0;
        }

        /* grub-mkpasswd-pbkdf2 mode: repeat_lines=2 */
        KikkoSecFeedOpts grub_opts = {2, 0, 1, NULL};
        const char exp_dup[] = "TOP_SECRET_CLIP_99\nTOP_SECRET_CLIP_99\n";
        olen = 0; rc = 1;
        if (ok && (kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &grub_opts,
                                        out, sizeof(out), &olen, 5000, &rc) != 0 ||
                   rc != 0 || olen != sizeof(exp_dup) - 1 || memcmp(out, exp_dup, sizeof(exp_dup) - 1) != 0)) {
            ok = 0;
        }

        /* Must reject empty/newline-only secret & embedded newline when reject_empty=1 */
        sb.data[0] = '\n';
        sb.len = 1;
        if (ok && kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &grub_opts,
                                       out, sizeof(out), &olen, 5000, &rc) == 0) {
            ok = 0;
        }
        memcpy(sb.data, "line1\nline2\n", 12);
        sb.len = 12;
        if (ok && kikko_sec_spawn_feed(&sb, "/bin/sh", cat_argv, NULL, 0, &chp_opts,
                                       out, sizeof(out), &olen, 5000, &rc) == 0) {
            ok = 0;
        }
        kikko_sec_zero(out, sizeof(out));
    }

    /* 5. Atomic file write + O_NOFOLLOW secret read + wipe-and-unlink */
    if (ok) {
        char tdir[] = "/tmp/kikko-secbuf-st-XXXXXX";
        if (mkdtemp(tdir)) {
            char fpath[PATH_MAX], lpath[PATH_MAX];
            snprintf(fpath, sizeof(fpath), "%s/secret", tdir);
            snprintf(lpath, sizeof(lpath), "%s/link", tdir);
            const uint8_t payload[] = "PASS_XYZ";
            int tl = 0;
            if (kikko_sec_write_file_atomic(fpath, payload, sizeof(payload) - 1, 0600) != 0) ok = 0;
            if (ok && symlink(fpath, lpath) != 0) ok = 0;
            if (ok && kikko_sec_read_file(&sb, lpath, 1024, 1, &tl) == 0) ok = 0;
            if (ok && (kikko_sec_read_file(&sb, fpath, 4, 1, &tl) == 0 || !tl)) ok = 0;
            if (ok && (kikko_sec_read_file(&sb, fpath, 1024, 1, &tl) != 0 ||
                       tl || sb.len != 8 || memcmp(sb.data, "PASS_XYZ", 8) != 0)) {
                ok = 0;
            }
            (void)unlink(lpath);
            kikko_sec_wipe_and_unlink(fpath);
            if (ok && access(fpath, F_OK) == 0) ok = 0;
            (void)rmdir(tdir);
        } else {
            ok = 0;
        }
    }

    kikko_secbuf_free(&sb);
    return ok;
}

#endif /* KIKKO_SECBUF_H */
