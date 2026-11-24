/* resources/c/kikko-wayland-relay.c
 * =============================================================================
 * Kikko Static-PIE musl AF_UNIX Wayland Security-Context & Clipboard-Stripping Relay
 * =============================================================================
 * Bridges `<listen-sock>` (mounted into `kikko-app-vm@<name>.service` at
 * `/run/kikko-app-<name>/host-wayland.sock` for `crosvm --wayland-sock`, or a
 * Host-private proxy socket fed to `waypipe client` when `gui.clipboard = "explicit"`)
 * to the Host's `$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY` socket while preserving
 * ancillary `SCM_RIGHTS` file descriptors (`dmabuf` / `wl_shm` `memfd`s).
 *
 * Security capabilities (zero external Wayland C libraries):
 *   1. `--secctx <engine>:<app_id>:<instance_id>`:
 *      Performs a pure-C Wayland `wp_security_context_manager_v1` handshake with
 *      the Host compositor (`create_listener` + `set_sandbox_engine` +
 *      `set_app_id` + `set_instance_id` + `commit` + `wl_display.sync`) and
 *      routes all accepted VM connections exclusively through that restricted
 *      security-context listener socket (failing closed if unsupported).
 *   2. `--no-clipboard`:
 *      Parses Wayland wire frames on each pair, tracking `wl_display.get_registry`
 *      object IDs, stripping `wl_registry.global` / `global_remove` announcements
 *      for `wl_data_device_manager`, `zwp_primary_selection_device_manager_v1`,
 *      `gtk_primary_selection_device_manager`, `zwlr_data_control_manager_v1`,
 *      and `ext_data_control_manager_v1`, and failing closed if a client attempts
 *      to bind a stripped clipboard global directly.
 *
 * Uses per-direction non-blocking outbound queues (bytes + `SCM_RIGHTS` FDs)
 * multiplexed in a single `poll(2)` loop with `POLLOUT` backpressure, symmetric
 * `SHUT_WR` half-close draining, and throttled `lstat` liveness checks.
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
#include <time.h>
#include <unistd.h>

#define MAX_PAIRS            64
#define MAX_SCM_FDS          253
#define DATA_BUF_LEN         65536
#define MAX_MSGS_PER_TURN    16
#define MAX_REGISTRY_IDS     32
#define MAX_BLOCKED_GLOBALS  64
#define PARSE_BUF_CAP        (DATA_BUF_LEN * 2)
#define SECCTX_TIMEOUT_MS    3000

struct out_queue {
    uint8_t *data;
    size_t off;
    size_t len;
    int fds[MAX_SCM_FDS];
    size_t fd_count;
};

struct wl_stream_buf {
    uint8_t data[PARSE_BUF_CAP];
    size_t len;
    int fds[MAX_SCM_FDS];
    size_t fd_count;
};

struct relay_pair {
    int a; /* downstream client (crosvm / waypipe) */
    int b; /* upstream Host Wayland compositor (or secctx listener) */
    int a_eof;
    int b_eof;
    int a_wr_closed;
    int b_wr_closed;
    struct out_queue a_to_b;
    struct out_queue b_to_a;
    /* Wayland --no-clipboard parser state (allocated lazily only when --no-clipboard is active) */
    struct wl_stream_buf *a_rx;
    struct wl_stream_buf *b_rx;
    uint32_t registry_ids[MAX_REGISTRY_IDS];
    size_t registry_count;
    uint32_t blocked_globals[MAX_BLOCKED_GLOBALS];
    size_t blocked_count;
};

static volatile sig_atomic_t g_stop = 0;

static void on_stop_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static uint32_t read_u32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static void write_u32(uint8_t *p, uint32_t v) {
    memcpy(p, &v, sizeof(v));
}

static int set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return -1;
    if (fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
    return 0;
}

static int bind_unix_listener_mode(const char *path, mode_t sock_mode) {
    struct sockaddr_un addr;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "kikko-wayland-relay: socket path too long: %s\n", path);
        return -1;
    }
    (void)unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);

    /* Linux AF_UNIX bind() atomically applies 0777 & ~umask to the socket inode;
     * never follow up with chmod(path, ...) which follows symlinks inside
     * VM-owned directories under system.isolateVmUids = true. */
    mode_t mask = (mode_t)(0777 & ~sock_mode);
    mode_t old_mask = umask(mask);
    int rc = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
    umask(old_mask);
    if (rc < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 32) < 0) {
        close(fd);
        (void)unlink(path);
        return -1;
    }
    return fd;
}

static int connect_unix_upstream(const char *path) {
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
    if (set_nonblock_cloexec(fd) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void close_fd_list(int *fds, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (fds[i] >= 0) {
            close(fds[i]);
            fds[i] = -1;
        }
    }
}

static void clear_queue(struct out_queue *q) {
    close_fd_list(q->fds, q->fd_count);
    q->fd_count = 0;
    free(q->data);
    q->data = NULL;
    q->off = 0;
    q->len = 0;
}

static void clear_stream_buf(struct wl_stream_buf *sb) {
    close_fd_list(sb->fds, sb->fd_count);
    sb->fd_count = 0;
    sb->len = 0;
}

static int queue_has_pending(const struct out_queue *q) {
    return (q->off < q->len) || (q->fd_count > 0);
}

/* =============================================================================
 * Wayland Protocol Helpers (`--no-clipboard` & `wp_security_context_manager_v1`)
 * ============================================================================= */

static int is_clipboard_interface(const char *iface) {
    return strcmp(iface, "wl_data_device_manager") == 0 ||
           strcmp(iface, "zwp_primary_selection_device_manager_v1") == 0 ||
           strcmp(iface, "gtk_primary_selection_device_manager") == 0 ||
           strcmp(iface, "zwlr_data_control_manager_v1") == 0 ||
           strcmp(iface, "ext_data_control_manager_v1") == 0;
}

static int pair_has_registry_id(const struct relay_pair *p, uint32_t id) {
    for (size_t i = 0; i < p->registry_count; i++) {
        if (p->registry_ids[i] == id) return 1;
    }
    return 0;
}

static int pair_add_registry_id(struct relay_pair *p, uint32_t id) {
    if (id == 0) return 0;
    if (pair_has_registry_id(p, id)) return 1;
    if (p->registry_count >= MAX_REGISTRY_IDS) return 0;
    p->registry_ids[p->registry_count++] = id;
    return 1;
}

static void pair_del_registry_id(struct relay_pair *p, uint32_t id) {
    for (size_t i = 0; i < p->registry_count; i++) {
        if (p->registry_ids[i] == id) {
            p->registry_ids[i] = p->registry_ids[p->registry_count - 1];
            p->registry_count--;
            return;
        }
    }
}

static int pair_has_blocked_global(const struct relay_pair *p, uint32_t name) {
    for (size_t i = 0; i < p->blocked_count; i++) {
        if (p->blocked_globals[i] == name) return 1;
    }
    return 0;
}

static int pair_add_blocked_global(struct relay_pair *p, uint32_t name) {
    if (pair_has_blocked_global(p, name)) return 1;
    if (p->blocked_count >= MAX_BLOCKED_GLOBALS) return 0;
    p->blocked_globals[p->blocked_count++] = name;
    return 1;
}

static void pair_del_blocked_global(struct relay_pair *p, uint32_t name) {
    for (size_t i = 0; i < p->blocked_count; i++) {
        if (p->blocked_globals[i] == name) {
            p->blocked_globals[i] = p->blocked_globals[p->blocked_count - 1];
            p->blocked_count--;
            return;
        }
    }
}

static const char *wl_decode_string(const uint8_t *msg, size_t msg_len, size_t off, size_t *out_next_off) {
    if (off + 4 > msg_len) return NULL;
    uint32_t slen = read_u32(msg + off);
    off += 4;
    if (slen == 0 || slen > 4096) return NULL;
    size_t padded = ((size_t)slen + 3u) & ~3u;
    if (off + padded > msg_len) return NULL;
    if (msg[off + slen - 1] != '\0') return NULL;
    if (out_next_off) *out_next_off = off + padded;
    return (const char *)(msg + off);
}

static size_t wl_append_string(uint8_t *dst, size_t cap, const char *s) {
    size_t slen = strlen(s) + 1;
    size_t padded = (slen + 3u) & ~3u;
    if (4 + padded > cap) return 0;
    write_u32(dst, (uint32_t)slen);
    memset(dst + 4, 0, padded);
    memcpy(dst + 4, s, slen);
    return 4 + padded;
}

static int wl_send_all(int fd, const uint8_t *buf, size_t len, const int *fds, size_t fd_count, uint64_t deadline_ms) {
    size_t off = 0;
    int sent_fds = 0;
    while (off < len || (!sent_fds && fd_count > 0)) {
        struct iovec iov;
        iov.iov_base = (void *)(buf + off);
        iov.iov_len = len - off;

        union {
            struct cmsghdr align;
            uint8_t cbuf[CMSG_SPACE(sizeof(int) * 4)];
        } u;
        struct msghdr m;
        memset(&m, 0, sizeof(m));
        m.msg_iov = &iov;
        m.msg_iovlen = 1;
        if (!sent_fds && fd_count > 0) {
            if (fd_count > 4) return -1;
            memset(&u, 0, sizeof(u));
            m.msg_control = u.cbuf;
            m.msg_controllen = CMSG_SPACE(sizeof(int) * fd_count);
            struct cmsghdr *cm = CMSG_FIRSTHDR(&m);
            cm->cmsg_level = SOL_SOCKET;
            cm->cmsg_type = SCM_RIGHTS;
            cm->cmsg_len = CMSG_LEN(sizeof(int) * fd_count);
            memcpy(CMSG_DATA(cm), fds, sizeof(int) * fd_count);
        }

        ssize_t w = sendmsg(fd, &m, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                uint64_t now = monotonic_ms();
                if (now >= deadline_ms) return -1;
                struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
                int pr = poll(&pfd, 1, (int)(deadline_ms - now));
                if (pr <= 0) return -1;
                continue;
            }
            return -1;
        }
        if (w == 0 && iov.iov_len > 0) return -1;
        sent_fds = 1;
        off += (size_t)w;
    }
    return 0;
}

static int wl_send_msg_u32(int fd, uint32_t obj_id, uint16_t opcode, uint32_t arg0,
                           const int *fds, size_t fd_count, uint64_t deadline_ms) {
    uint8_t buf[12];
    write_u32(buf + 0, obj_id);
    write_u32(buf + 4, (12u << 16) | opcode);
    write_u32(buf + 8, arg0);
    return wl_send_all(fd, buf, sizeof(buf), fds, fd_count, deadline_ms);
}

static int wl_send_msg_empty(int fd, uint32_t obj_id, uint16_t opcode, uint64_t deadline_ms) {
    uint8_t buf[8];
    write_u32(buf + 0, obj_id);
    write_u32(buf + 4, (8u << 16) | opcode);
    return wl_send_all(fd, buf, sizeof(buf), NULL, 0, deadline_ms);
}

static int wl_send_msg_str(int fd, uint32_t obj_id, uint16_t opcode, const char *s, uint64_t deadline_ms) {
    uint8_t buf[512];
    size_t slen = wl_append_string(buf + 8, sizeof(buf) - 8, s);
    if (slen == 0) return -1;
    uint32_t total = (uint32_t)(8 + slen);
    write_u32(buf + 0, obj_id);
    write_u32(buf + 4, (total << 16) | opcode);
    return wl_send_all(fd, buf, total, NULL, 0, deadline_ms);
}

static int wl_send_registry_bind(int fd, uint32_t reg_id, uint32_t name,
                                 const char *iface, uint32_t version, uint32_t new_id,
                                 uint64_t deadline_ms) {
    uint8_t buf[512];
    write_u32(buf + 8, name);
    size_t slen = wl_append_string(buf + 12, sizeof(buf) - 20, iface);
    if (slen == 0) return -1;
    size_t pos = 12 + slen;
    write_u32(buf + pos, version);
    pos += 4;
    write_u32(buf + pos, new_id);
    pos += 4;
    write_u32(buf + 0, reg_id);
    write_u32(buf + 4, ((uint32_t)pos << 16) | 0u);
    return wl_send_all(fd, buf, pos, NULL, 0, deadline_ms);
}

struct wl_rt_buf {
    uint8_t data[16384];
    size_t len;
};

static int wl_roundtrip_events(int wl_fd, struct wl_rt_buf *rt,
                               uint32_t reg_id, uint32_t wait_cb_id,
                               uint32_t *out_secctx_name, uint32_t *out_secctx_ver,
                               uint64_t deadline_ms) {
    for (;;) {
        size_t pos = 0;
        while (pos + 8 <= rt->len) {
            uint32_t obj = read_u32(rt->data + pos);
            uint32_t sz_op = read_u32(rt->data + pos + 4);
            uint16_t op = (uint16_t)(sz_op & 0xffffu);
            uint16_t sz = (uint16_t)(sz_op >> 16);
            if (sz < 8 || (sz & 3u) != 0) return -1;
            if (pos + sz > rt->len) break;

            if (obj == 1 && op == 0) {
                const char *errmsg = (sz >= 20) ? wl_decode_string(rt->data + pos, sz, 16, NULL) : NULL;
                fprintf(stderr, "kikko-wayland-relay: compositor wl_display.error: %s\n",
                        errmsg ? errmsg : "(malformed)");
                return -1;
            }
            if (out_secctx_name && obj == reg_id && op == 0 && sz >= 20) {
                uint32_t gname = read_u32(rt->data + pos + 8);
                size_t next_off = 0;
                const char *giface = wl_decode_string(rt->data + pos, sz, 12, &next_off);
                if (giface && next_off + 4 <= sz) {
                    uint32_t gver = read_u32(rt->data + pos + next_off);
                    if (strcmp(giface, "wp_security_context_manager_v1") == 0) {
                        *out_secctx_name = gname;
                        if (out_secctx_ver) *out_secctx_ver = gver;
                    }
                }
            }
            pos += sz;
            if (obj == wait_cb_id && op == 0) {
                if (pos < rt->len) {
                    memmove(rt->data, rt->data + pos, rt->len - pos);
                    rt->len -= pos;
                } else {
                    rt->len = 0;
                }
                return 0;
            }
        }
        if (pos > 0) {
            memmove(rt->data, rt->data + pos, rt->len - pos);
            rt->len -= pos;
        }
        if (rt->len >= sizeof(rt->data)) return -1;

        uint64_t now = monotonic_ms();
        if (now >= deadline_ms) return -1;
        struct pollfd pfd = {.fd = wl_fd, .events = POLLIN, .revents = 0};
        int pr = poll(&pfd, 1, (int)(deadline_ms - now));
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) return -1;

        struct iovec iov = {.iov_base = rt->data + rt->len, .iov_len = sizeof(rt->data) - rt->len};
        union {
            struct cmsghdr align;
            uint8_t cbuf[CMSG_SPACE(sizeof(int) * 16)];
        } u;
        struct msghdr m;
        memset(&m, 0, sizeof(m));
        m.msg_iov = &iov;
        m.msg_iovlen = 1;
        m.msg_control = u.cbuf;
        m.msg_controllen = sizeof(u.cbuf);

        ssize_t n = recvmsg(wl_fd, &m, MSG_CMSG_CLOEXEC);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            return -1;
        }
        for (struct cmsghdr *cm = CMSG_FIRSTHDR(&m); cm != NULL; cm = CMSG_NXTHDR(&m, cm)) {
            if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS &&
                cm->cmsg_len >= CMSG_LEN(0)) {
                size_t nf = (size_t)(cm->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                for (size_t i = 0; i < nf; i++) {
                    int rfd = -1;
                    memcpy(&rfd, CMSG_DATA(cm) + i * sizeof(int), sizeof(int));
                    if (rfd >= 0) close(rfd);
                }
            }
        }
        if (n == 0) return -1;
        rt->len += (size_t)n;
    }
}

static int secctx_handshake_on_fd(int wl_fd, int secctx_listen_fd, int close_rd_fd,
                                  const char *engine, const char *app_id, const char *instance_id) {
    uint64_t deadline = monotonic_ms() + SECCTX_TIMEOUT_MS;
    struct wl_rt_buf rt;
    rt.len = 0;

    if (wl_send_msg_u32(wl_fd, 1, 1, 2, NULL, 0, deadline) < 0) return -1;
    if (wl_send_msg_u32(wl_fd, 1, 0, 3, NULL, 0, deadline) < 0) return -1;

    uint32_t mgr_name = 0;
    uint32_t mgr_ver = 0;
    if (wl_roundtrip_events(wl_fd, &rt, 2, 3, &mgr_name, &mgr_ver, deadline) < 0) return -1;
    if (mgr_name == 0 || mgr_ver < 1) {
        fprintf(stderr, "kikko-wayland-relay: compositor does not advertise wp_security_context_manager_v1\n");
        return -1;
    }

    if (wl_send_registry_bind(wl_fd, 2, mgr_name, "wp_security_context_manager_v1", 1, 4, deadline) < 0) {
        return -1;
    }

    int pass_fds[2] = {secctx_listen_fd, close_rd_fd};
    if (wl_send_msg_u32(wl_fd, 4, 1, 5, pass_fds, 2, deadline) < 0) return -1;

    if (engine && engine[0] != '\0') {
        if (wl_send_msg_str(wl_fd, 5, 1, engine, deadline) < 0) return -1;
    }
    if (app_id && app_id[0] != '\0') {
        if (wl_send_msg_str(wl_fd, 5, 2, app_id, deadline) < 0) return -1;
    }
    if (instance_id && instance_id[0] != '\0') {
        if (wl_send_msg_str(wl_fd, 5, 3, instance_id, deadline) < 0) return -1;
    }
    if (wl_send_msg_empty(wl_fd, 5, 4, deadline) < 0) return -1; /* commit */
    if (wl_send_msg_empty(wl_fd, 5, 0, deadline) < 0) return -1; /* destroy */
    if (wl_send_msg_u32(wl_fd, 1, 0, 6, NULL, 0, deadline) < 0) return -1; /* wl_display.sync(6) */

    if (wl_roundtrip_events(wl_fd, &rt, 2, 6, NULL, NULL, deadline) < 0) return -1;
    return 0;
}

static int setup_security_context(const char *upstream_path,
                                  const char *engine, const char *app_id, const char *instance_id,
                                  char *out_sock_path, size_t out_sock_cap,
                                  int *out_close_wr_fd) {
    const char *xdg = getenv("XDG_RUNTIME_DIR");
    if (xdg && xdg[0] == '/') {
        int n = snprintf(out_sock_path, out_sock_cap, "%s/.kikko-secctx-%ld.sock",
                         xdg, (long)getpid());
        if (n <= 0 || (size_t)n >= out_sock_cap) return -1;
    } else {
        int n = snprintf(out_sock_path, out_sock_cap, "/tmp/.kikko-secctx-%lu-%ld.sock",
                         (unsigned long)getuid(), (long)getpid());
        if (n <= 0 || (size_t)n >= out_sock_cap) return -1;
    }

    int secctx_listen_fd = bind_unix_listener_mode(out_sock_path, 0600);
    if (secctx_listen_fd < 0) {
        perror("kikko-wayland-relay: secctx bind");
        return -1;
    }

    int close_pipe[2] = {-1, -1};
    if (pipe2(close_pipe, O_CLOEXEC) < 0) {
        perror("kikko-wayland-relay: pipe2");
        close(secctx_listen_fd);
        (void)unlink(out_sock_path);
        return -1;
    }

    int wl_fd = connect_unix_upstream(upstream_path);
    if (wl_fd < 0) {
        fprintf(stderr, "kikko-wayland-relay: failed to connect to upstream Wayland socket '%s'\n",
                upstream_path);
        close(secctx_listen_fd);
        close(close_pipe[0]);
        close(close_pipe[1]);
        (void)unlink(out_sock_path);
        return -1;
    }

    int rc = secctx_handshake_on_fd(wl_fd, secctx_listen_fd, close_pipe[0],
                                    engine, app_id, instance_id);
    close(wl_fd);
    close(secctx_listen_fd);
    close(close_pipe[0]);
    if (rc < 0) {
        close(close_pipe[1]);
        (void)unlink(out_sock_path);
        return -1;
    }

    *out_close_wr_fd = close_pipe[1];
    return 0;
}

/* =============================================================================
 * Non-Blocking Queue Flush & Direction Pump (Raw or `--no-clipboard` Filtered)
 * ============================================================================= */

static int flush_queue(int dst_fd, struct out_queue *q) {
    while (queue_has_pending(q)) {
        struct iovec out_iov;
        out_iov.iov_base = q->data ? (q->data + q->off) : NULL;
        out_iov.iov_len = (q->len > q->off) ? (q->len - q->off) : 0;

        union {
            struct cmsghdr align;
            uint8_t buf[CMSG_SPACE(sizeof(int) * MAX_SCM_FDS)];
        } out_cmsg;

        struct msghdr out_msg;
        memset(&out_msg, 0, sizeof(out_msg));
        out_msg.msg_iov = &out_iov;
        out_msg.msg_iovlen = 1;

        int send_fds = (q->fd_count > 0) ? 1 : 0;
        if (send_fds) {
            memset(&out_cmsg, 0, sizeof(out_cmsg));
            out_msg.msg_control = out_cmsg.buf;
            out_msg.msg_controllen = CMSG_SPACE(sizeof(int) * q->fd_count);
            struct cmsghdr *cm = CMSG_FIRSTHDR(&out_msg);
            cm->cmsg_level = SOL_SOCKET;
            cm->cmsg_type = SCM_RIGHTS;
            cm->cmsg_len = CMSG_LEN(sizeof(int) * q->fd_count);
            memcpy(CMSG_DATA(cm), q->fds, sizeof(int) * q->fd_count);
        }

        ssize_t w = sendmsg(dst_fd, &out_msg, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return 2;
            clear_queue(q);
            return 0;
        }
        if (w == 0 && out_iov.iov_len > 0) {
            clear_queue(q);
            return 0;
        }
        if (send_fds) {
            close_fd_list(q->fds, q->fd_count);
            q->fd_count = 0;
        }
        q->off += (size_t)w;
        if (q->off >= q->len && q->fd_count == 0) {
            free(q->data);
            q->data = NULL;
            q->off = 0;
            q->len = 0;
        }
    }
    return 1;
}

static int filter_wayland_frames(struct relay_pair *p, int from_client,
                                 struct wl_stream_buf *sb,
                                 uint8_t *out_buf, size_t *out_len) {
    size_t pos = 0;
    size_t keep_len = 0;

    while (pos + 8 <= sb->len) {
        const uint8_t *msg = sb->data + pos;
        uint32_t obj = read_u32(msg + 0);
        uint32_t sz_op = read_u32(msg + 4);
        uint16_t op = (uint16_t)(sz_op & 0xffffu);
        uint16_t sz = (uint16_t)(sz_op >> 16);

        if (sz < 8 || (sz & 3u) != 0) return 0;
        if (pos + sz > sb->len) break;

        int drop = 0;
        if (from_client) {
            if (obj == 1 && op == 1 && sz == 12) {
                uint32_t new_reg = read_u32(msg + 8);
                if (!pair_add_registry_id(p, new_reg)) {
                    fprintf(stderr,
                            "kikko-wayland-relay: rejected wl_display.get_registry overflow (id=%u)\n",
                            new_reg);
                    return 0;
                }
            } else if (pair_has_registry_id(p, obj) && op == 0 && sz >= 24) {
                uint32_t gname = read_u32(msg + 8);
                size_t next_off = 0;
                const char *giface = wl_decode_string(msg, sz, 12, &next_off);
                if (!giface || pair_has_blocked_global(p, gname) || is_clipboard_interface(giface)) {
                    fprintf(stderr,
                            "kikko-wayland-relay: rejected blocked clipboard wl_registry.bind (%s, name=%u)\n",
                            giface ? giface : "invalid", gname);
                    return 0;
                }
            }
        } else {
            if (obj == 1 && op == 1 && sz == 12) {
                uint32_t del_id = read_u32(msg + 8);
                pair_del_registry_id(p, del_id);
            } else if (pair_has_registry_id(p, obj) && op == 0 && sz >= 20) {
                uint32_t gname = read_u32(msg + 8);
                size_t next_off = 0;
                const char *giface = wl_decode_string(msg, sz, 12, &next_off);
                if (giface && next_off + 4 <= sz && is_clipboard_interface(giface)) {
                    if (!pair_add_blocked_global(p, gname)) return 0;
                    drop = 1;
                }
            } else if (pair_has_registry_id(p, obj) && op == 1 && sz == 12) {
                uint32_t gname = read_u32(msg + 8);
                if (pair_has_blocked_global(p, gname)) {
                    pair_del_blocked_global(p, gname);
                    drop = 1;
                }
            }
        }

        if (!drop) {
            memcpy(out_buf + keep_len, msg, sz);
            keep_len += sz;
        }
        pos += sz;
    }

    if (pos > 0) {
        memmove(sb->data, sb->data + pos, sb->len - pos);
        sb->len -= pos;
    }
    *out_len = keep_len;
    return 1;
}

static int pump_direction(struct relay_pair *p, int from_client, int no_clipboard,
                          int src_fd, int dst_fd, struct out_queue *q) {
    uint8_t data_buf[DATA_BUF_LEN];
    union {
        struct cmsghdr align;
        uint8_t buf[CMSG_SPACE(sizeof(int) * MAX_SCM_FDS)];
    } cmsg_un;

    for (int turn = 0; turn < MAX_MSGS_PER_TURN; turn++) {
        if (queue_has_pending(q)) {
            int fr = flush_queue(dst_fd, q);
            if (fr == 0) return 0;
            if (fr == 2) return 1;
        }

        size_t max_read = sizeof(data_buf);
        struct wl_stream_buf *sb = NULL;
        if (no_clipboard) {
            struct wl_stream_buf **slot = from_client ? &p->a_rx : &p->b_rx;
            if (!*slot) {
                *slot = (struct wl_stream_buf *)calloc(1, sizeof(**slot));
                if (!*slot) return 0;
            }
            sb = *slot;
            if (sb->len >= PARSE_BUF_CAP) return 0;
            size_t avail = PARSE_BUF_CAP - sb->len;
            if (avail < max_read) max_read = avail;
        }

        struct iovec iov = {.iov_base = data_buf, .iov_len = max_read};
        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cmsg_un.buf;
        msg.msg_controllen = sizeof(cmsg_un.buf);

        ssize_t n = recvmsg(src_fd, &msg, MSG_CMSG_CLOEXEC);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return 1;
            return 0;
        }

        int rx_fds[MAX_SCM_FDS];
        size_t rx_fd_count = 0;
        for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm != NULL; cm = CMSG_NXTHDR(&msg, cm)) {
            if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS &&
                cm->cmsg_len >= CMSG_LEN(0)) {
                size_t payload_bytes = (size_t)(cm->cmsg_len - CMSG_LEN(0));
                size_t nfds = payload_bytes / sizeof(int);
                for (size_t i = 0; i < nfds; i++) {
                    int rfd = -1;
                    memcpy(&rfd, CMSG_DATA(cm) + i * sizeof(int), sizeof(int));
                    if (rx_fd_count < MAX_SCM_FDS) {
                        rx_fds[rx_fd_count++] = rfd;
                    } else if (rfd >= 0) {
                        close(rfd);
                    }
                }
            }
        }

        if (msg.msg_flags & MSG_CTRUNC) {
            close_fd_list(rx_fds, rx_fd_count);
            return 0;
        }
        if (n == 0 && rx_fd_count == 0) {
            return 2;
        }

        if (!no_clipboard) {
            q->data = NULL;
            if (n > 0) {
                q->data = (uint8_t *)malloc((size_t)n);
                if (!q->data) {
                    close_fd_list(rx_fds, rx_fd_count);
                    return 0;
                }
                memcpy(q->data, data_buf, (size_t)n);
            }
            q->off = 0;
            q->len = (size_t)n;
            if (rx_fd_count > 0) {
                memcpy(q->fds, rx_fds, sizeof(int) * rx_fd_count);
                q->fd_count = rx_fd_count;
            }
        } else {
            if (sb->fd_count + rx_fd_count > MAX_SCM_FDS) {
                close_fd_list(rx_fds, rx_fd_count);
                return 0;
            }
            if (rx_fd_count > 0) {
                memcpy(sb->fds + sb->fd_count, rx_fds, sizeof(int) * rx_fd_count);
                sb->fd_count += rx_fd_count;
            }
            if (n > 0) {
                memcpy(sb->data + sb->len, data_buf, (size_t)n);
                sb->len += (size_t)n;
            }

            uint8_t *filtered = (uint8_t *)malloc(sb->len > 0 ? sb->len : 1);
            if (!filtered) return 0;
            size_t keep_len = 0;
            if (!filter_wayland_frames(p, from_client, sb, filtered, &keep_len)) {
                free(filtered);
                return 0;
            }
            if (keep_len == 0) {
                free(filtered);
                continue;
            }
            q->data = filtered;
            q->off = 0;
            q->len = keep_len;
            if (sb->fd_count > 0) {
                memcpy(q->fds, sb->fds, sizeof(int) * sb->fd_count);
                q->fd_count = sb->fd_count;
                sb->fd_count = 0;
            }
        }

        int fr = flush_queue(dst_fd, q);
        if (fr == 0) return 0;
        if (fr == 2) return 1;
    }
    return 1;
}

static void init_pair(struct relay_pair *p) {
    memset(p, 0, sizeof(*p));
    p->a = -1;
    p->b = -1;
}

static void close_pair(struct relay_pair *p) {
    clear_queue(&p->a_to_b);
    clear_queue(&p->b_to_a);
    if (p->a_rx) {
        clear_stream_buf(p->a_rx);
        free(p->a_rx);
        p->a_rx = NULL;
    }
    if (p->b_rx) {
        clear_stream_buf(p->b_rx);
        free(p->b_rx);
        p->b_rx = NULL;
    }
    if (p->a >= 0) {
        close(p->a);
        p->a = -1;
    }
    if (p->b >= 0) {
        close(p->b);
        p->b = -1;
    }
    p->a_eof = 0;
    p->b_eof = 0;
    p->a_wr_closed = 0;
    p->b_wr_closed = 0;
    p->registry_count = 0;
    p->blocked_count = 0;
}

/* =============================================================================
 * Self-Tests (SCM_RIGHTS Passthrough, --no-clipboard Filter, & --secctx Wire)
 * ============================================================================= */

static int append_wl_global_event(uint8_t *dst, size_t cap, uint32_t reg_id,
                                  uint32_t gname, const char *iface, uint32_t ver) {
    uint8_t tmp[256];
    write_u32(tmp + 8, gname);
    size_t slen = wl_append_string(tmp + 12, sizeof(tmp) - 16, iface);
    if (slen == 0) return -1;
    size_t pos = 12 + slen;
    write_u32(tmp + pos, ver);
    pos += 4;
    if (pos > cap) return -1;
    write_u32(tmp + 0, reg_id);
    write_u32(tmp + 4, ((uint32_t)pos << 16) | 0u);
    memcpy(dst, tmp, pos);
    return (int)pos;
}

static int test_scm_rights_passthrough(void) {
    int down_pair[2] = {-1, -1};
    int up_pair[2] = {-1, -1};
    int secret_pipe[2] = {-1, -1};

    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, down_pair) < 0) return 1;
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, up_pair) < 0) return 1;
    if (set_nonblock_cloexec(down_pair[1]) < 0 || set_nonblock_cloexec(up_pair[0]) < 0) return 1;
    if (pipe2(secret_pipe, O_CLOEXEC) < 0) return 1;

    if (write(secret_pipe[1], "PRETO_DMA_42", 12) != 12) return 1;
    close(secret_pipe[1]);

    char payload[] = "WL_SURFACE_COMMIT";
    struct iovec iov = {.iov_base = payload, .iov_len = sizeof(payload) - 1};
    union {
        struct cmsghdr align;
        uint8_t buf[CMSG_SPACE(sizeof(int))];
    } cbuf;
    memset(&cbuf, 0, sizeof(cbuf));
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf.buf;
    msg.msg_controllen = sizeof(cbuf.buf);
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &secret_pipe[0], sizeof(int));

    if (sendmsg(down_pair[0], &msg, MSG_NOSIGNAL) != (ssize_t)(sizeof(payload) - 1)) return 1;
    close(secret_pipe[0]);

    struct relay_pair pair;
    init_pair(&pair);
    if (pump_direction(&pair, 1, 0, down_pair[1], up_pair[0], &pair.a_to_b) != 1) {
        close_pair(&pair);
        return 1;
    }
    close_pair(&pair);

    char rx_data[64];
    memset(rx_data, 0, sizeof(rx_data));
    struct iovec rx_iov = {.iov_base = rx_data, .iov_len = sizeof(rx_data) - 1};
    memset(&cbuf, 0, sizeof(cbuf));
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &rx_iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf.buf;
    msg.msg_controllen = sizeof(cbuf.buf);

    ssize_t rn = recvmsg(up_pair[1], &msg, MSG_CMSG_CLOEXEC);
    if (rn != (ssize_t)(sizeof(payload) - 1) || strcmp(rx_data, payload) != 0) return 1;

    int passed_fd = -1;
    for (cm = CMSG_FIRSTHDR(&msg); cm != NULL; cm = CMSG_NXTHDR(&msg, cm)) {
        if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS &&
            cm->cmsg_len >= CMSG_LEN(sizeof(int))) {
            memcpy(&passed_fd, CMSG_DATA(cm), sizeof(int));
        }
    }
    if (passed_fd < 0) return 1;

    char token[32];
    memset(token, 0, sizeof(token));
    if (read(passed_fd, token, sizeof(token) - 1) != 12 || strcmp(token, "PRETO_DMA_42") != 0) {
        close(passed_fd);
        return 1;
    }
    close(passed_fd);
    close(down_pair[0]);
    close(down_pair[1]);
    close(up_pair[0]);
    close(up_pair[1]);
    return 0;
}

static int test_no_clipboard_filter(void) {
    struct relay_pair pair;
    init_pair(&pair);
    pair.a_rx = (struct wl_stream_buf *)calloc(1, sizeof(*pair.a_rx));
    pair.b_rx = (struct wl_stream_buf *)calloc(1, sizeof(*pair.b_rx));
    if (!pair.a_rx || !pair.b_rx) {
        close_pair(&pair);
        return 1;
    }

    write_u32(pair.a_rx->data + 0, 1);
    write_u32(pair.a_rx->data + 4, (12u << 16) | 1u);
    write_u32(pair.a_rx->data + 8, 2);
    pair.a_rx->len = 12;

    uint8_t out[1024];
    size_t out_len = 0;
    if (!filter_wayland_frames(&pair, 1, pair.a_rx, out, &out_len)) { close_pair(&pair); return 1; }
    if (out_len != 12 || !pair_has_registry_id(&pair, 2)) { close_pair(&pair); return 1; }

    size_t off = 0;
    int n;
    n = append_wl_global_event(pair.b_rx->data + off, sizeof(pair.b_rx->data) - off, 2, 1, "wl_compositor", 6);
    if (n <= 0) { close_pair(&pair); return 1; }
    off += (size_t)n;
    n = append_wl_global_event(pair.b_rx->data + off, sizeof(pair.b_rx->data) - off, 2, 2, "wl_data_device_manager", 3);
    if (n <= 0) { close_pair(&pair); return 1; }
    off += (size_t)n;
    n = append_wl_global_event(pair.b_rx->data + off, sizeof(pair.b_rx->data) - off, 2, 3, "zwp_primary_selection_device_manager_v1", 1);
    if (n <= 0) { close_pair(&pair); return 1; }
    off += (size_t)n;
    n = append_wl_global_event(pair.b_rx->data + off, sizeof(pair.b_rx->data) - off, 2, 4, "ext_data_control_manager_v1", 1);
    if (n <= 0) { close_pair(&pair); return 1; }
    off += (size_t)n;
    n = append_wl_global_event(pair.b_rx->data + off, sizeof(pair.b_rx->data) - off, 2, 5, "wl_shm", 2);
    if (n <= 0) { close_pair(&pair); return 1; }
    off += (size_t)n;
    write_u32(pair.b_rx->data + off + 0, 2);
    write_u32(pair.b_rx->data + off + 4, (12u << 16) | 1u);
    write_u32(pair.b_rx->data + off + 8, 3);
    off += 12;
    write_u32(pair.b_rx->data + off + 0, 2);
    write_u32(pair.b_rx->data + off + 4, (12u << 16) | 1u);
    write_u32(pair.b_rx->data + off + 8, 5);
    off += 12;
    pair.b_rx->len = off;

    out_len = 0;
    if (!filter_wayland_frames(&pair, 0, pair.b_rx, out, &out_len)) { close_pair(&pair); return 1; }
    if (pair.b_rx->len != 0) { close_pair(&pair); return 1; }

    size_t pos = 0;
    int kept_msgs = 0;
    while (pos + 8 <= out_len) {
        uint32_t obj = read_u32(out + pos);
        uint32_t sz_op = read_u32(out + pos + 4);
        uint16_t op = (uint16_t)(sz_op & 0xffffu);
        uint16_t sz = (uint16_t)(sz_op >> 16);
        if (obj != 2 || sz < 8 || pos + sz > out_len) { close_pair(&pair); return 1; }
        if (op == 0) {
            const char *giface = wl_decode_string(out + pos, sz, 12, NULL);
            if (!giface || is_clipboard_interface(giface)) { close_pair(&pair); return 1; }
        } else if (op == 1) {
            uint32_t rm = read_u32(out + pos + 8);
            if (rm != 5) { close_pair(&pair); return 1; }
        } else {
            close_pair(&pair);
            return 1;
        }
        kept_msgs++;
        pos += sz;
    }
    if (kept_msgs != 3) { close_pair(&pair); return 1; }
    if (!pair_has_blocked_global(&pair, 2) || !pair_has_blocked_global(&pair, 4) || pair_has_blocked_global(&pair, 3)) {
        close_pair(&pair);
        return 1;
    }

    write_u32(pair.a_rx->data + 8, 2);
    size_t slen = wl_append_string(pair.a_rx->data + 12, sizeof(pair.a_rx->data) - 24, "wl_data_device_manager");
    size_t bpos = 12 + slen;
    write_u32(pair.a_rx->data + bpos, 3);
    bpos += 4;
    write_u32(pair.a_rx->data + bpos, 99);
    bpos += 4;
    write_u32(pair.a_rx->data + 0, 2);
    write_u32(pair.a_rx->data + 4, ((uint32_t)bpos << 16) | 0u);
    pair.a_rx->len = bpos;

    int rejected = (filter_wayland_frames(&pair, 1, pair.a_rx, out, &out_len) == 0);
    close_pair(&pair);
    if (!rejected) return 1;

    /* Verify MAX_REGISTRY_IDS overflow fails closed (prevents 33rd get_registry filter bypass) */
    struct relay_pair ovf;
    init_pair(&ovf);
    ovf.a_rx = (struct wl_stream_buf *)calloc(1, sizeof(*ovf.a_rx));
    if (!ovf.a_rx) {
        close_pair(&ovf);
        return 1;
    }
    for (uint32_t r = 0; r < MAX_REGISTRY_IDS; r++) {
        write_u32(ovf.a_rx->data + 0, 1);
        write_u32(ovf.a_rx->data + 4, (12u << 16) | 1u);
        write_u32(ovf.a_rx->data + 8, 100u + r);
        ovf.a_rx->len = 12;
        out_len = 0;
        if (!filter_wayland_frames(&ovf, 1, ovf.a_rx, out, &out_len)) {
            close_pair(&ovf);
            return 1;
        }
    }
    write_u32(ovf.a_rx->data + 0, 1);
    write_u32(ovf.a_rx->data + 4, (12u << 16) | 1u);
    write_u32(ovf.a_rx->data + 8, 100u + MAX_REGISTRY_IDS);
    ovf.a_rx->len = 12;
    out_len = 0;
    int ovf_rejected = (filter_wayland_frames(&ovf, 1, ovf.a_rx, out, &out_len) == 0);
    close_pair(&ovf);
    return ovf_rejected ? 0 : 1;
}

static int test_secctx_handshake(void) {
    int sp[2] = {-1, -1};
    int dummy_listen[2] = {-1, -1};
    int dummy_close[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sp) < 0) return 1;
    if (pipe2(dummy_listen, O_CLOEXEC) < 0) return 1;
    if (pipe2(dummy_close, O_CLOEXEC) < 0) return 1;

    pid_t pid = fork();
    if (pid < 0) return 1;
    if (pid == 0) {
        close(sp[0]);
        close(dummy_listen[0]);
        close(dummy_listen[1]);
        close(dummy_close[0]);
        close(dummy_close[1]);

        uint8_t rx[4096];
        size_t rx_len = 0;
        int got_fds = 0;
        int saw_engine = 0, saw_app = 0, saw_inst = 0, saw_commit = 0;
        int sent_phase1 = 0;
        uint64_t deadline = monotonic_ms() + 3000;

        while (monotonic_ms() < deadline) {
            struct pollfd pfd = {.fd = sp[1], .events = POLLIN, .revents = 0};
            if (poll(&pfd, 1, 500) <= 0) break;
            struct iovec iov = {.iov_base = rx + rx_len, .iov_len = sizeof(rx) - rx_len};
            union {
                struct cmsghdr align;
                uint8_t cbuf[CMSG_SPACE(sizeof(int) * 8)];
            } u;
            struct msghdr m;
            memset(&m, 0, sizeof(m));
            m.msg_iov = &iov;
            m.msg_iovlen = 1;
            m.msg_control = u.cbuf;
            m.msg_controllen = sizeof(u.cbuf);
            ssize_t n = recvmsg(sp[1], &m, MSG_CMSG_CLOEXEC);
            if (n <= 0) break;
            rx_len += (size_t)n;
            for (struct cmsghdr *cm = CMSG_FIRSTHDR(&m); cm != NULL; cm = CMSG_NXTHDR(&m, cm)) {
                if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
                    size_t nf = (size_t)(cm->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                    for (size_t i = 0; i < nf; i++) {
                        int rfd = -1;
                        memcpy(&rfd, CMSG_DATA(cm) + i * sizeof(int), sizeof(int));
                        if (rfd >= 0) {
                            got_fds++;
                            close(rfd);
                        }
                    }
                }
            }

            size_t pos = 0;
            while (pos + 8 <= rx_len) {
                uint32_t obj = read_u32(rx + pos);
                uint32_t sz_op = read_u32(rx + pos + 4);
                uint16_t op = (uint16_t)(sz_op & 0xffffu);
                uint16_t sz = (uint16_t)(sz_op >> 16);
                if (sz < 8 || pos + sz > rx_len) break;

                if (obj == 1 && op == 0 && sz == 12) {
                    uint32_t cb = read_u32(rx + pos + 8);
                    if (!sent_phase1) {
                        uint8_t ev[256];
                        int gn = append_wl_global_event(ev, sizeof(ev), 2, 7,
                                                        "wp_security_context_manager_v1", 1);
                        if (gn > 0) (void)wl_send_all(sp[1], ev, (size_t)gn, NULL, 0, deadline);
                        sent_phase1 = 1;
                    }
                    (void)wl_send_msg_u32(sp[1], cb, 0, 0, NULL, 0, deadline);
                    if (cb == 6) {
                        int ok = (got_fds == 2 && saw_engine && saw_app && saw_inst && saw_commit);
                        close(sp[1]);
                        _exit(ok ? 0 : 1);
                    }
                } else if (obj == 5 && op == 1) {
                    const char *s = wl_decode_string(rx + pos, sz, 8, NULL);
                    if (s && strcmp(s, "kikko") == 0) saw_engine = 1;
                } else if (obj == 5 && op == 2) {
                    const char *s = wl_decode_string(rx + pos, sz, 8, NULL);
                    if (s && strcmp(s, "kikko.app-firefox") == 0) saw_app = 1;
                } else if (obj == 5 && op == 3) {
                    const char *s = wl_decode_string(rx + pos, sz, 8, NULL);
                    if (s && strcmp(s, "app-firefox") == 0) saw_inst = 1;
                } else if (obj == 5 && op == 4) {
                    saw_commit = 1;
                }
                pos += sz;
            }
            if (pos > 0) {
                memmove(rx, rx + pos, rx_len - pos);
                rx_len -= pos;
            }
        }
        close(sp[1]);
        _exit(1);
    }

    close(sp[1]);
    (void)set_nonblock_cloexec(sp[0]);
    int rc = secctx_handshake_on_fd(sp[0], dummy_listen[0], dummy_close[0],
                                    "kikko", "kikko.app-firefox", "app-firefox");
    close(sp[0]);
    close(dummy_listen[0]);
    close(dummy_listen[1]);
    close(dummy_close[0]);
    close(dummy_close[1]);

    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    if (rc < 0 || !WIFEXITED(st) || WEXITSTATUS(st) != 0) return 1;
    return 0;
}

static int run_self_test(void) {
    if (test_scm_rights_passthrough() != 0) {
        fprintf(stderr, "kikko-wayland-relay self-test FAILED: scm_rights_passthrough\n");
        return 1;
    }
    if (test_no_clipboard_filter() != 0) {
        fprintf(stderr, "kikko-wayland-relay self-test FAILED: no_clipboard_filter\n");
        return 1;
    }
    if (test_secctx_handshake() != 0) {
        fprintf(stderr, "kikko-wayland-relay self-test FAILED: secctx_handshake\n");
        return 1;
    }
    printf("kikko-wayland-relay self-test passed\n");
    return 0;
}

static void print_usage(void) {
    fprintf(stderr,
            "Usage: kikko-wayland-relay [--secctx <engine>:<app_id>:<instance_id>] "
            "[--no-clipboard] [--mode <0600|0660>] <listen-sock> <upstream-wayland-sock>\n");
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }

    const char *secctx_spec = NULL;
    int no_clipboard = 0;
    mode_t listen_mode = 0660;
    int argi = 1;

    while (argi < argc && argv[argi][0] == '-') {
        if (strcmp(argv[argi], "--no-clipboard") == 0) {
            no_clipboard = 1;
            argi++;
        } else if (strcmp(argv[argi], "--secctx") == 0 && argi + 1 < argc) {
            secctx_spec = argv[argi + 1];
            argi += 2;
        } else if (strcmp(argv[argi], "--mode") == 0 && argi + 1 < argc) {
            if (strcmp(argv[argi + 1], "0600") == 0) {
                listen_mode = 0600;
            } else if (strcmp(argv[argi + 1], "0660") == 0) {
                listen_mode = 0660;
            } else {
                print_usage();
                return 2;
            }
            argi += 2;
        } else if (strcmp(argv[argi], "--") == 0) {
            argi++;
            break;
        } else {
            print_usage();
            return 2;
        }
    }

    if (argc - argi != 2) {
        print_usage();
        return 2;
    }

    const char *listen_path = argv[argi];
    const char *upstream_path = argv[argi + 1];

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_stop_sig;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    char secctx_sock_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    memset(secctx_sock_path, 0, sizeof(secctx_sock_path));
    int secctx_close_wr_fd = -1;
    const char *effective_upstream = upstream_path;

    if (secctx_spec) {
        char spec_copy[256];
        if (strlen(secctx_spec) >= sizeof(spec_copy)) {
            fprintf(stderr, "kikko-wayland-relay: --secctx spec too long\n");
            return 2;
        }
        memcpy(spec_copy, secctx_spec, strlen(secctx_spec) + 1);
        char *c1 = strchr(spec_copy, ':');
        char *c2 = c1 ? strchr(c1 + 1, ':') : NULL;
        if (!c1 || !c2) {
            fprintf(stderr, "kikko-wayland-relay: --secctx expects <engine>:<app_id>:<instance_id>\n");
            return 2;
        }
        *c1 = '\0';
        *c2 = '\0';
        const char *engine = spec_copy;
        const char *app_id = c1 + 1;
        const char *instance_id = c2 + 1;
        if (setup_security_context(upstream_path, engine, app_id, instance_id,
                                   secctx_sock_path, sizeof(secctx_sock_path),
                                   &secctx_close_wr_fd) < 0) {
            return 1;
        }
        effective_upstream = secctx_sock_path;
    }

    int listen_fd = bind_unix_listener_mode(listen_path, listen_mode);
    if (listen_fd < 0) {
        perror("kikko-wayland-relay: bind");
        if (secctx_close_wr_fd >= 0) close(secctx_close_wr_fd);
        if (secctx_sock_path[0] != '\0') (void)unlink(secctx_sock_path);
        return 1;
    }
    struct stat bound_st;
    if (lstat(listen_path, &bound_st) < 0) {
        perror("kikko-wayland-relay: lstat");
        close(listen_fd);
        (void)unlink(listen_path);
        if (secctx_close_wr_fd >= 0) close(secctx_close_wr_fd);
        if (secctx_sock_path[0] != '\0') (void)unlink(secctx_sock_path);
        return 1;
    }

    struct relay_pair *pairs = (struct relay_pair *)calloc(MAX_PAIRS, sizeof(*pairs));
    if (!pairs) {
        close(listen_fd);
        (void)unlink(listen_path);
        if (secctx_close_wr_fd >= 0) close(secctx_close_wr_fd);
        if (secctx_sock_path[0] != '\0') (void)unlink(secctx_sock_path);
        return 1;
    }
    for (size_t i = 0; i < MAX_PAIRS; i++) {
        init_pair(&pairs[i]);
    }

    struct pollfd pfds[1 + MAX_PAIRS * 2];
    int pair_map[1 + MAX_PAIRS * 2];
    int side_map[1 + MAX_PAIRS * 2];
    uint64_t next_lstat_ms = monotonic_ms() + 1000ULL;

    while (!g_stop) {
        uint64_t now = monotonic_ms();
        if (now >= next_lstat_ms) {
            struct stat cur_st;
            if (lstat(listen_path, &cur_st) != 0 ||
                cur_st.st_dev != bound_st.st_dev ||
                cur_st.st_ino != bound_st.st_ino) {
                break;
            }
            next_lstat_ms = now + 1000ULL;
        }

        nfds_t nfds = 0;
        pfds[nfds].fd = listen_fd;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;

        for (size_t i = 0; i < MAX_PAIRS; i++) {
            struct relay_pair *p = &pairs[i];
            if (p->a < 0 || p->b < 0) continue;

            if (p->a_eof && !queue_has_pending(&p->a_to_b) && !p->b_wr_closed) {
                (void)shutdown(p->b, SHUT_WR);
                p->b_wr_closed = 1;
            }
            if (p->b_eof && !queue_has_pending(&p->b_to_a) && !p->a_wr_closed) {
                (void)shutdown(p->a, SHUT_WR);
                p->a_wr_closed = 1;
            }
            if (p->a_wr_closed && p->b_wr_closed) {
                close_pair(p);
                continue;
            }

            short ev_a = 0;
            if (!p->a_eof && !queue_has_pending(&p->a_to_b)) ev_a |= POLLIN;
            if (!p->a_wr_closed && queue_has_pending(&p->b_to_a)) ev_a |= POLLOUT;
            if (ev_a != 0) {
                pfds[nfds].fd = p->a;
                pfds[nfds].events = ev_a;
                pfds[nfds].revents = 0;
                pair_map[nfds] = (int)i;
                side_map[nfds] = 0;
                nfds++;
            }

            short ev_b = 0;
            if (!p->b_eof && !queue_has_pending(&p->b_to_a)) ev_b |= POLLIN;
            if (!p->b_wr_closed && queue_has_pending(&p->a_to_b)) ev_b |= POLLOUT;
            if (ev_b != 0) {
                pfds[nfds].fd = p->b;
                pfds[nfds].events = ev_b;
                pfds[nfds].revents = 0;
                pair_map[nfds] = (int)i;
                side_map[nfds] = 1;
                nfds++;
            }
        }

        int ready = poll(pfds, nfds, 1000);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (ready == 0) continue;

        if (pfds[0].revents & POLLIN) {
            for (;;) {
                int cfd = accept4(listen_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
                if (cfd < 0) break;
                int ufd = connect_unix_upstream(effective_upstream);
                if (ufd < 0) {
                    close(cfd);
                    continue;
                }
                int placed = 0;
                for (size_t i = 0; i < MAX_PAIRS; i++) {
                    if (pairs[i].a < 0) {
                        init_pair(&pairs[i]);
                        pairs[i].a = cfd;
                        pairs[i].b = ufd;
                        placed = 1;
                        break;
                    }
                }
                if (!placed) {
                    close(cfd);
                    close(ufd);
                }
            }
        }

        for (nfds_t k = 1; k < nfds; k++) {
            short rev = pfds[k].revents;
            if (!rev) continue;
            int idx = pair_map[k];
            struct relay_pair *p = &pairs[idx];
            if (p->a < 0 || p->b < 0) continue;

            int is_a = (side_map[k] == 0);
            int fd_self = is_a ? p->a : p->b;
            int fd_peer = is_a ? p->b : p->a;
            struct out_queue *q_out = is_a ? &p->a_to_b : &p->b_to_a;
            struct out_queue *q_in  = is_a ? &p->b_to_a : &p->a_to_b;
            int *self_eof = is_a ? &p->a_eof : &p->b_eof;

            if (rev & POLLNVAL) {
                close_pair(p);
                continue;
            }
            if ((rev & (POLLOUT | POLLHUP | POLLERR)) && queue_has_pending(q_in)) {
                if (flush_queue(fd_self, q_in) == 0) {
                    close_pair(p);
                    continue;
                }
            }
            if ((rev & (POLLIN | POLLHUP | POLLERR)) && !(*self_eof)) {
                int pr = pump_direction(p, is_a, no_clipboard, fd_self, fd_peer, q_out);
                if (pr == 0) {
                    close_pair(p);
                    continue;
                } else if (pr == 2) {
                    *self_eof = 1;
                }
            }
            if (rev & POLLERR) {
                close_pair(p);
            }
        }
    }

    for (size_t i = 0; i < MAX_PAIRS; i++) {
        close_pair(&pairs[i]);
    }
    free(pairs);
    close(listen_fd);
    struct stat end_st;
    if (lstat(listen_path, &end_st) == 0 &&
        end_st.st_dev == bound_st.st_dev &&
        end_st.st_ino == bound_st.st_ino) {
        (void)unlink(listen_path);
    }
    if (secctx_close_wr_fd >= 0) close(secctx_close_wr_fd);
    if (secctx_sock_path[0] != '\0') (void)unlink(secctx_sock_path);
    return 0;
}
