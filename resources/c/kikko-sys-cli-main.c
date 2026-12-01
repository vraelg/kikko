/* resources/c/kikko-sys-cli-main.c
 * =============================================================================
 * Kikko Static-PIE musl System CLI Multicall Substrate + Embedded libjanet.a
 * =============================================================================
 * Single zero-dependency static-PIE `musl` binary (`kikko-sys-cli`) serving:
 *   - `kikko-ctl`           : Workstation Control Center TUI & CLI
 *   - `kikko-ssh`           : Full SSH+SFTP airlock (`sshd.service`)
 *   - `kikko-sftp`          : Strict SFTP-only dropbox (`sshd-sftp.service`)
 *   - `ai-vm-ctl`           : Sandbox Guest VM lifecycle & fuzzy/namespace resolver
 *   - `kikko-doctor`        : 9-point Host security, alignment & provenance audit
 *   - `alignment-validator` : 4-layer Hardware -> GPT -> LUKS1/2 -> bcachefs check
 *   - `zellij-send-keys`    : Native Zellij 0.44+ cross-pane dispatch & `fzf` picker
 *
 * Exposes direct Linux kernel syscalls, block `ioctl`s & raw `AF_NETLINK`
 * (`NETLINK_NETFILTER`) transport in `:kikko-cli-sys` (zero external C libs):
 *   - `:euid`                   -> `geteuid(2)`
 *   - `:file-stat`              -> `stat(2)` / `lstat(2)` (`:type`, `:uid`, `:gid`, `:mode`, `:size`)
 *   - `:read-root-file`         -> TOCTOU-free `open(2)` + `fstat(2)` (`uid == 0`, `(mode & 0022) == 0`)
 *   - `:statvfs-bsize`          -> `statfs(2)` fundamental block size (`f_bsize`)
 *   - `:blk-geometry`           -> `BLKSSZGET`, `BLKPBSZGET`, `BLKALIGNOFF`, `BLKIOOPT`
 *   - `:pread-bytes`            -> `pread(2)` raw byte reader for on-disk LUKSv1/LUKSv2 headers
 *   - `:little-endian?`         -> host byte-order predicate for `nlmsghdr` / `nlattr` packing
 *   - `:errno-string`           -> `strerror(3)` for `NLMSG_ERROR` `-errno` codes
 *   - `:netlink-netfilter-txrx` -> raw `socket(AF_NETLINK, SOCK_RAW, NETLINK_NETFILTER)` exchange
 *   - `:bch-subvol-create`      -> `dirfd`-anchored `BCH_IOCTL_SUBVOLUME_CREATE` (subvol & CoW snapshot)
 *   - `:bch-subvol-destroy`     -> `dirfd`-anchored `BCH_IOCTL_SUBVOLUME_DESTROY`
 *   - `:bch-subvol-rollback`    -> crash-safe `dirfd`-anchored writable snapshot + signal-masked `renameat` swap
 *   - `:qmp-live-bch-snapshot`  -> signal-masked QEMU QMP `stop` + VirtIO drain + `BCH_IOCTL_SUBVOLUME_CREATE` + `cont`
 *   - `:self-test-sys`          -> hermetic syscall, `ioctl`, QMP, permission & Netlink framing check
 * =============================================================================
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <janet.h>
#include <linux/fs.h>
#include <linux/netlink.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "kikko-sys-cli-src.h"

#define KIKKO_MAX_ROOT_FILE_BYTES (1024 * 1024)
#define KIKKO_MAX_PREAD_BYTES     (256 * 1024)
#define KIKKO_NL_MAX_TX_BYTES     16384
#define KIKKO_NL_RX_BUFSZ         32768
#define KIKKO_NL_MAX_RX_FRAMES    256

static const char *path_basename(const char *p) {
    if (p == NULL) return "";
    const char *slash = strrchr(p, '/');
    return (slash != NULL) ? (slash + 1) : p;
}

static Janet mode_to_type_kw(mode_t m) {
    if (S_ISREG(m))  return janet_ckeywordv("file");
    if (S_ISDIR(m))  return janet_ckeywordv("directory");
    if (S_ISLNK(m))  return janet_ckeywordv("symlink");
    if (S_ISCHR(m))  return janet_ckeywordv("char");
    if (S_ISBLK(m))  return janet_ckeywordv("block");
    if (S_ISFIFO(m)) return janet_ckeywordv("fifo");
    if (S_ISSOCK(m)) return janet_ckeywordv("socket");
    return janet_ckeywordv("other");
}

/* (:euid) -> integer */
static Janet c_euid(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return janet_wrap_number((double)geteuid());
}

/* (:file-stat path &opt nofollow) -> {:type kw :uid num :gid num :mode int :size num} | nil */
static Janet c_file_stat(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path = janet_getcstring(argv, 0);
    int nofollow = (argc >= 2 && janet_truthy(argv[1]));
    struct stat st;
    int r = nofollow ? lstat(path, &st) : stat(path, &st);
    if (r < 0) return janet_wrap_nil();

    JanetKV *out = janet_struct_begin(5);
    janet_struct_put(out, janet_ckeywordv("type"), mode_to_type_kw(st.st_mode));
    janet_struct_put(out, janet_ckeywordv("uid"),  janet_wrap_number((double)st.st_uid));
    janet_struct_put(out, janet_ckeywordv("gid"),  janet_wrap_number((double)st.st_gid));
    janet_struct_put(out, janet_ckeywordv("mode"), janet_wrap_integer((int32_t)(st.st_mode & 07777)));
    janet_struct_put(out, janet_ckeywordv("size"), janet_wrap_number((double)st.st_size));
    return janet_wrap_struct(janet_struct_end(out));
}

/* (:read-root-file path) -> string | nil
 * Opens `path` once and inspects the opened FD with `fstat(2)` (eliminating TOCTOU):
 * requires a regular file owned by `uid 0` with neither group- nor world-write bits. */
static Janet c_read_root_file(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return janet_wrap_nil();

    struct stat st;
    if (fstat(fd, &st) < 0 ||
        !S_ISREG(st.st_mode) ||
        st.st_uid != 0 ||
        (st.st_mode & 0022) != 0 ||
        st.st_size <= 0 ||
        st.st_size > KIKKO_MAX_ROOT_FILE_BYTES) {
        close(fd);
        return janet_wrap_nil();
    }

    size_t cap = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (buf == NULL) {
        close(fd);
        return janet_wrap_nil();
    }

    size_t got = 0;
    while (got < cap) {
        ssize_t n = read(fd, buf + got, cap - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(fd);
            return janet_wrap_nil();
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);

    Janet res = janet_stringv(buf, (int32_t)got);
    free(buf);
    return res;
}

/* (:statvfs-bsize path) -> number | nil */
static Janet c_statvfs_bsize(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    struct statfs sfs;
    memset(&sfs, 0, sizeof(sfs));
    int r;
    do {
        r = statfs(path, &sfs);
    } while (r < 0 && errno == EINTR);
    if (r < 0 || sfs.f_bsize <= 0) return janet_wrap_nil();
    return janet_wrap_number((double)sfs.f_bsize);
}

/* (:mount-flags path) -> {:readonly :nosuid :nodev :noexec :noatime :relatime} | nil */
static Janet c_mount_flags(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    struct statvfs svfs;
    memset(&svfs, 0, sizeof(svfs));
    int r;
    do {
        r = statvfs(path, &svfs);
    } while (r < 0 && errno == EINTR);
    if (r < 0) return janet_wrap_nil();

    unsigned long f = svfs.f_flag;
    JanetKV *out = janet_struct_begin(6);
    janet_struct_put(out, janet_ckeywordv("readonly"), janet_wrap_boolean((f & ST_RDONLY) != 0));
    janet_struct_put(out, janet_ckeywordv("nosuid"),   janet_wrap_boolean((f & ST_NOSUID) != 0));
    janet_struct_put(out, janet_ckeywordv("nodev"),    janet_wrap_boolean((f & ST_NODEV) != 0));
    janet_struct_put(out, janet_ckeywordv("noexec"),   janet_wrap_boolean((f & ST_NOEXEC) != 0));
    janet_struct_put(out, janet_ckeywordv("noatime"),  janet_wrap_boolean((f & ST_NOATIME) != 0));
    janet_struct_put(out, janet_ckeywordv("relatime"), janet_wrap_boolean((f & ST_RELATIME) != 0));
    return janet_wrap_struct(janet_struct_end(out));
}

/* (:remount-tmp-exec allow-exec?) -> {:ok bool :exec bool :errno int :error string}
 * Reconfigures `/tmp` per-mount VFS flags via `MS_REMOUNT | MS_BIND` (`do_reconfigure_mnt`)
 * so `tmpfs` superblock parameters (`size=50%,mode=1777`) remain untouched while `MS_NODEV`
 * and `MS_NOSUID` are unconditionally preserved alongside `MS_NOEXEC` / `exec`. */
static Janet c_remount_tmp_exec(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int allow_exec = janet_truthy(argv[0]);

    struct stat st_tmp;
    struct stat st_root;
    if (lstat("/tmp", &st_tmp) < 0 || lstat("/", &st_root) < 0) {
        int e = errno;
        JanetKV *err = janet_struct_begin(3);
        janet_struct_put(err, janet_ckeywordv("ok"),    janet_wrap_boolean(0));
        janet_struct_put(err, janet_ckeywordv("errno"), janet_wrap_integer(e));
        janet_struct_put(err, janet_ckeywordv("error"), janet_cstringv(strerror(e)));
        return janet_wrap_struct(janet_struct_end(err));
    }
    if (!S_ISDIR(st_tmp.st_mode) || st_tmp.st_uid != 0 || st_tmp.st_dev == st_root.st_dev) {
        JanetKV *err = janet_struct_begin(3);
        janet_struct_put(err, janet_ckeywordv("ok"),    janet_wrap_boolean(0));
        janet_struct_put(err, janet_ckeywordv("errno"), janet_wrap_integer(EINVAL));
        janet_struct_put(err, janet_ckeywordv("error"),
                         janet_cstringv("/tmp must be a root-owned dedicated mountpoint (not symlink or rootfs subdir)"));
        return janet_wrap_struct(janet_struct_end(err));
    }

    struct statvfs svfs;
    memset(&svfs, 0, sizeof(svfs));
    unsigned long flags = MS_REMOUNT | MS_BIND | MS_NODEV | MS_NOSUID;
    if (!allow_exec) {
        flags |= MS_NOEXEC;
    }
    if (statvfs("/tmp", &svfs) == 0) {
        if ((svfs.f_flag & ST_RDONLY) != 0) {
            flags |= MS_RDONLY;
        }
        if ((svfs.f_flag & ST_NODIRATIME) != 0) {
            flags |= MS_NODIRATIME;
        }
        if ((svfs.f_flag & ST_NOATIME) != 0) {
            flags |= MS_NOATIME;
        } else if ((svfs.f_flag & ST_RELATIME) != 0) {
            flags |= MS_RELATIME;
        }
    }

    if (mount(NULL, "/tmp", NULL, flags, NULL) < 0) {
        int e = errno;
        JanetKV *err = janet_struct_begin(3);
        janet_struct_put(err, janet_ckeywordv("ok"),    janet_wrap_boolean(0));
        janet_struct_put(err, janet_ckeywordv("errno"), janet_wrap_integer(e));
        janet_struct_put(err, janet_ckeywordv("error"), janet_cstringv(strerror(e)));
        return janet_wrap_struct(janet_struct_end(err));
    }

    JanetKV *ok = janet_struct_begin(2);
    janet_struct_put(ok, janet_ckeywordv("ok"),   janet_wrap_boolean(1));
    janet_struct_put(ok, janet_ckeywordv("exec"), janet_wrap_boolean(allow_exec));
    return janet_wrap_struct(janet_struct_end(ok));
}

/* (:blk-geometry path) -> {:logical-sector :physical-sector :alignment-offset :opt-io} | nil */
static Janet c_blk_geometry(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return janet_wrap_nil();

    int log_sec = 0;
    unsigned int phys_sec = 0;
    int align_off = 0;
    unsigned int opt_io = 0;

    if (ioctl(fd, BLKSSZGET, &log_sec) < 0 || ioctl(fd, BLKPBSZGET, &phys_sec) < 0) {
        close(fd);
        return janet_wrap_nil();
    }
    if (ioctl(fd, BLKALIGNOFF, &align_off) < 0) align_off = 0;
    if (ioctl(fd, BLKIOOPT, &opt_io) < 0) opt_io = 0;
    close(fd);

    JanetKV *out = janet_struct_begin(4);
    janet_struct_put(out, janet_ckeywordv("logical-sector"),   janet_wrap_integer((int32_t)log_sec));
    janet_struct_put(out, janet_ckeywordv("physical-sector"),  janet_wrap_number((double)phys_sec));
    janet_struct_put(out, janet_ckeywordv("alignment-offset"), janet_wrap_integer((int32_t)align_off));
    janet_struct_put(out, janet_ckeywordv("opt-io"),           janet_wrap_number((double)opt_io));
    return janet_wrap_struct(janet_struct_end(out));
}

/* (:pread-bytes path offset length) -> string | nil */
static Janet c_pread_bytes(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    const char *path = janet_getcstring(argv, 0);
    double off_d = janet_getnumber(argv, 1);
    int32_t want = janet_getinteger(argv, 2);
    if (!(off_d >= 0.0 && off_d < 9007199254740992.0) || want < 0 || want > KIKKO_MAX_PREAD_BYTES) {
        return janet_wrap_nil();
    }
    if (want == 0) {
        return janet_cstringv("");
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return janet_wrap_nil();

    uint8_t *buf = (uint8_t *)malloc((size_t)want);
    if (buf == NULL) {
        close(fd);
        return janet_wrap_nil();
    }

    off_t base_off = (off_t)off_d;
    size_t got = 0;
    while (got < (size_t)want) {
        ssize_t n = pread(fd, buf + got, (size_t)want - got, base_off + (off_t)got);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(fd);
            return janet_wrap_nil();
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);

    Janet res = janet_stringv(buf, (int32_t)got);
    free(buf);
    return res;
}

/* ============================================================================
 * Raw `AF_NETLINK` (`NETLINK_NETFILTER`) Transport Substrate (Zero C Libraries)
 * ============================================================================
 * All `nlmsghdr` / `nfgenmsg` / `nlattr` TLV serialization and bounds-checked
 * decoding live in memory-safe Janet (`resources/bin/kikko-ctl.janet`); C owns
 * strictly `socket(2)`, `bind(2)`, `getsockname(2)`, `sendto(2)`, `poll(2)`,
 * and kernel-origin-verified (`nl_pid == 0`) `recvmsg(2)`.
 * ============================================================================ */

/* (:little-endian?) -> boolean */
static Janet c_little_endian(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    const uint16_t one = 1;
    return janet_wrap_boolean(*(const uint8_t *)&one == 1);
}

/* (:errno-string code) -> string */
static Janet c_errno_string(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    double d = janet_getnumber(argv, 0);
    if (d < 0.0) d = -d;
    if (!(d >= 1.0 && d <= 4095.0)) {
        return janet_cstringv("unknown kernel Netlink error");
    }
    return janet_cstringv(strerror((int)d));
}

static Janet wrap_nl_err(const char *ctx, int err_code) {
    char msg[160];
    if (err_code > 0) {
        snprintf(msg, sizeof(msg), "%s: %s", ctx, strerror(err_code));
    } else {
        snprintf(msg, sizeof(msg), "%s", ctx);
    }
    JanetKV *st = janet_struct_begin(2);
    janet_struct_put(st, janet_ckeywordv("ok"),    janet_wrap_boolean(0));
    janet_struct_put(st, janet_ckeywordv("error"), janet_cstringv(msg));
    return janet_wrap_struct(janet_struct_end(st));
}

/* Scan a received datagram for `NLMSG_ERROR`, `NLMSG_DONE`, or malformed framing
 * using `memcpy` so unaligned byte buffers never violate C11 alignment rules. */
static int frame_has_terminal_nlmsg(const uint8_t *buf, size_t len) {
    if (len < sizeof(struct nlmsghdr)) return 1;
    size_t off = 0;
    while (off < len) {
        if (len - off < sizeof(struct nlmsghdr)) {
            return 1;
        }
        struct nlmsghdr hdr;
        memcpy(&hdr, buf + off, sizeof(hdr));
        if (hdr.nlmsg_len < sizeof(struct nlmsghdr) || hdr.nlmsg_len > len - off) {
            return 1;
        }
        if (hdr.nlmsg_type == NLMSG_ERROR || hdr.nlmsg_type == NLMSG_DONE ||
            (hdr.nlmsg_flags & NLM_F_MULTI) == 0) {
            return 1;
        }
        if (hdr.nlmsg_len == len - off) {
            break;
        }
        size_t step = (size_t)NLMSG_ALIGN(hdr.nlmsg_len);
        if (step == 0 || step > len - off) {
            return 1;
        }
        off += step;
    }
    return 0;
}

/* (:netlink-netfilter-txrx tx-bytes)
 * -> {:ok true :portid num :frames tuple<string>} | {:ok false :error string} */
static Janet c_netlink_netfilter_txrx(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView tx = janet_getbytes(argv, 0);
    if (tx.len < (int32_t)sizeof(struct nlmsghdr) || tx.len > KIKKO_NL_MAX_TX_BYTES) {
        return wrap_nl_err("invalid Netlink request length", 0);
    }

    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_NETFILTER);
    if (fd < 0) {
        fd = socket(AF_NETLINK, SOCK_RAW, NETLINK_NETFILTER);
        if (fd < 0) {
            return wrap_nl_err("socket(AF_NETLINK, NETLINK_NETFILTER)", errno);
        }
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    }

    struct sockaddr_nl local_nl;
    memset(&local_nl, 0, sizeof(local_nl));
    local_nl.nl_family = AF_NETLINK;
    if (bind(fd, (const struct sockaddr *)&local_nl, sizeof(local_nl)) < 0) {
        int saved = errno;
        close(fd);
        return wrap_nl_err("bind(AF_NETLINK)", saved);
    }

    socklen_t local_len = sizeof(local_nl);
    if (getsockname(fd, (struct sockaddr *)&local_nl, &local_len) < 0) {
        int saved = errno;
        close(fd);
        return wrap_nl_err("getsockname(AF_NETLINK)", saved);
    }
    uint32_t portid = local_nl.nl_pid;

    struct sockaddr_nl kern_nl;
    memset(&kern_nl, 0, sizeof(kern_nl));
    kern_nl.nl_family = AF_NETLINK;
    ssize_t sent;
    do {
        sent = sendto(fd, tx.bytes, (size_t)tx.len, 0,
                      (const struct sockaddr *)&kern_nl, sizeof(kern_nl));
    } while (sent < 0 && errno == EINTR);

    if (sent != (ssize_t)tx.len) {
        int saved = (sent < 0) ? errno : EIO;
        close(fd);
        return wrap_nl_err("sendto(NETLINK_NETFILTER)", saved);
    }

    JanetArray *frames = janet_array(4);
    janet_gcroot(janet_wrap_array(frames));

    _Alignas(8) uint8_t rx_buf[KIKKO_NL_RX_BUFSZ];
    int draining = 0;

    for (;;) {
        if (!draining) {
            struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
            int pr;
            do {
                pfd.revents = 0;
                pr = poll(&pfd, 1, 3000);
            } while (pr < 0 && errno == EINTR);
            if (pr <= 0) {
                janet_gcunroot(janet_wrap_array(frames));
                close(fd);
                return wrap_nl_err("timed out waiting for NETLINK_NETFILTER reply", 0);
            }
        }

        struct sockaddr_nl peer_nl;
        struct iovec iov = {.iov_base = rx_buf, .iov_len = sizeof(rx_buf)};
        struct msghdr msg;
        memset(&peer_nl, 0, sizeof(peer_nl));
        memset(&msg, 0, sizeof(msg));
        msg.msg_name    = &peer_nl;
        msg.msg_namelen = sizeof(peer_nl);
        msg.msg_iov     = &iov;
        msg.msg_iovlen  = 1;

        ssize_t n;
        do {
            n = recvmsg(fd, &msg, draining ? MSG_DONTWAIT : 0);
        } while (n < 0 && errno == EINTR);

        if (n < 0) {
            if (draining && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                break;
            }
            int saved = errno;
            janet_gcunroot(janet_wrap_array(frames));
            close(fd);
            return wrap_nl_err("recvmsg(NETLINK_NETFILTER)", saved);
        }
        if (n == 0) break;

        if ((msg.msg_flags & MSG_TRUNC) != 0) {
            janet_gcunroot(janet_wrap_array(frames));
            close(fd);
            return wrap_nl_err("NETLINK_NETFILTER reply datagram truncated", 0);
        }
        if (msg.msg_namelen < sizeof(struct sockaddr_nl) ||
            peer_nl.nl_family != AF_NETLINK ||
            peer_nl.nl_pid != 0) {
            janet_gcunroot(janet_wrap_array(frames));
            close(fd);
            return wrap_nl_err("rejected non-kernel Netlink peer", 0);
        }
        if (frames->count >= KIKKO_NL_MAX_RX_FRAMES) {
            janet_gcunroot(janet_wrap_array(frames));
            close(fd);
            return wrap_nl_err("NETLINK_NETFILTER reply exceeded frame limit", 0);
        }

        janet_array_push(frames, janet_stringv(rx_buf, (int32_t)n));
        if (!draining && frame_has_terminal_nlmsg(rx_buf, (size_t)n)) {
            draining = 1;
        }
    }

    close(fd);
    Janet frames_tup = janet_wrap_tuple(janet_tuple_n(frames->data, frames->count));
    janet_gcunroot(janet_wrap_array(frames));

    JanetKV *out = janet_struct_begin(3);
    janet_struct_put(out, janet_ckeywordv("ok"),     janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("portid"), janet_wrap_number((double)portid));
    janet_struct_put(out, janet_ckeywordv("frames"), frames_tup);
    return janet_wrap_struct(janet_struct_end(out));
}

static int nl_transport_self_test(void) {
    struct nlmsghdr done_hdr   = {.nlmsg_len = sizeof(struct nlmsghdr), .nlmsg_type = NLMSG_DONE, .nlmsg_flags = NLM_F_MULTI};
    struct nlmsghdr err_hdr    = {.nlmsg_len = sizeof(struct nlmsghdr), .nlmsg_type = NLMSG_ERROR};
    struct nlmsghdr multi_hdr  = {.nlmsg_len = sizeof(struct nlmsghdr), .nlmsg_type = 0x0a0c, .nlmsg_flags = NLM_F_MULTI};
    struct nlmsghdr single_hdr = {.nlmsg_len = sizeof(struct nlmsghdr), .nlmsg_type = 0x0a0c, .nlmsg_flags = 0};
    struct nlmsghdr zero_hdr   = {.nlmsg_len = 0, .nlmsg_type = 0x0a0c};

    if (!frame_has_terminal_nlmsg((const uint8_t *)&done_hdr,   sizeof(done_hdr)))   return 0;
    if (!frame_has_terminal_nlmsg((const uint8_t *)&err_hdr,    sizeof(err_hdr)))    return 0;
    if (frame_has_terminal_nlmsg((const uint8_t *)&multi_hdr,   sizeof(multi_hdr)))  return 0;
    if (!frame_has_terminal_nlmsg((const uint8_t *)&single_hdr, sizeof(single_hdr))) return 0;
    if (!frame_has_terminal_nlmsg((const uint8_t *)&zero_hdr,   sizeof(zero_hdr)))   return 0;
    if (!frame_has_terminal_nlmsg((const uint8_t *)&multi_hdr,  8))                  return 0;

    Janet le = c_little_endian(0, NULL);
    if (!janet_checktype(le, JANET_BOOLEAN)) return 0;

    Janet earg = janet_wrap_integer(EPERM);
    Janet estr = c_errno_string(1, &earg);
    if (!janet_checktype(estr, JANET_STRING) || janet_string_length(janet_unwrap_string(estr)) == 0) {
        return 0;
    }
    Janet imin = janet_wrap_number(-2147483648.0);
    Janet istr = c_errno_string(1, &imin);
    if (!janet_checktype(istr, JANET_STRING) || janet_string_length(janet_unwrap_string(istr)) == 0) {
        return 0;
    }

    Janet short_tx = janet_cstringv("short");
    Janet r_short = c_netlink_netfilter_txrx(1, &short_tx);
    if (!janet_checktype(r_short, JANET_STRUCT)) return 0;
    Janet ok_v = janet_struct_get(janet_unwrap_struct(r_short), janet_ckeywordv("ok"));
    Janet opt_in = janet_wrap_nil();
    (void)opt_in;
    return !janet_truthy(ok_v);
}

/* ============================================================================
 * `bcachefs` Subvolume `ioctl`s + Signal-Masked QEMU QMP Live Checkpoint Engine
 * ============================================================================
 * Matches Linux 6.12 LTS `fs/bcachefs/bcachefs_ioctl.h` (`struct bch_ioctl_subvolume`,
 * 32 bytes) so Kikko creates subvolumes, read-only root snapshots, and live
 * QMP-quiesced VM checkpoints (`stop` -> VirtIO drain -> `BCH_IOCTL_SUBVOLUME_CREATE`
 * -> `cont` in single-digit milliseconds) with zero `fork`/`exec` overhead.
 * ============================================================================ */

#define KIKKO_BCH_SUBVOL_SNAPSHOT_CREATE (1U << 0)
#define KIKKO_BCH_SUBVOL_SNAPSHOT_RO     (1U << 1)

struct kikko_bch_ioctl_subvolume {
    uint32_t flags;
    uint32_t dirfd;
    uint16_t mode;
    uint16_t pad[3];
    uint64_t dst_ptr;
    uint64_t src_ptr;
};
_Static_assert(sizeof(struct kikko_bch_ioctl_subvolume) == 32,
               "kikko_bch_ioctl_subvolume must match 32-byte kernel ABI");

#define KIKKO_BCH_IOCTL_SUBVOLUME_CREATE  _IOW(0xbc, 16, struct kikko_bch_ioctl_subvolume)
#define KIKKO_BCH_IOCTL_SUBVOLUME_DESTROY _IOW(0xbc, 17, struct kikko_bch_ioctl_subvolume)

static int valid_subvol_leaf(const char *s) {
    if (s == NULL || s[0] == '\0') return 0;
    size_t n = strlen(s);
    if (n == 0 || n >= 255) return 0;
    if (strcmp(s, ".") == 0 || strcmp(s, "..") == 0) return 0;
    if (strchr(s, '/') != NULL) return 0;
    return 1;
}

static Janet opt_lookup_kw(Janet opts, const char *kw) {
    Janet k = janet_ckeywordv(kw);
    if (janet_checktype(opts, JANET_STRUCT)) {
        return janet_struct_get(janet_unwrap_struct(opts), k);
    }
    if (janet_checktype(opts, JANET_TABLE)) {
        return janet_table_get(janet_unwrap_table(opts), k);
    }
    return janet_wrap_nil();
}

static Janet wrap_bch_err(const char *ctx, int err_code, int include_live, int resumed, double pause_ms) {
    char msg[224];
    if (err_code > 0) {
        snprintf(msg, sizeof(msg), "%s: %s", ctx, strerror(err_code));
    } else {
        snprintf(msg, sizeof(msg), "%s", ctx);
    }
    JanetKV *st = janet_struct_begin(include_live ? 6 : 3);
    janet_struct_put(st, janet_ckeywordv("ok"),    janet_wrap_boolean(0));
    janet_struct_put(st, janet_ckeywordv("errno"), janet_wrap_integer(err_code > 0 ? err_code : EINVAL));
    janet_struct_put(st, janet_ckeywordv("error"), janet_cstringv(msg));
    if (include_live) {
        janet_struct_put(st, janet_ckeywordv("live"),     janet_wrap_boolean(1));
        janet_struct_put(st, janet_ckeywordv("resumed"),  janet_wrap_boolean(resumed));
        janet_struct_put(st, janet_ckeywordv("pause-ms"), janet_wrap_number(pause_ms));
    }
    return janet_wrap_struct(janet_struct_end(st));
}

static int open_verified_parent_dir(const char *parent_dir, int require_root_parent,
                                    struct stat *out_st, int *out_errno, const char **out_ctx) {
    int dirfd = open(parent_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dirfd < 0) {
        *out_errno = errno;
        *out_ctx = "open(parent_dir, O_DIRECTORY|O_NOFOLLOW)";
        return -1;
    }
    struct stat st;
    if (fstat(dirfd, &st) < 0) {
        *out_errno = errno;
        *out_ctx = "fstat(parent_dir)";
        close(dirfd);
        return -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        *out_errno = ENOTDIR;
        *out_ctx = "parent_dir is not a directory";
        close(dirfd);
        return -1;
    }
    if (require_root_parent && (st.st_uid != 0 || (st.st_mode & 0022) != 0)) {
        *out_errno = EPERM;
        *out_ctx = "parent directory is not root-owned or is group/world-writable";
        close(dirfd);
        return -1;
    }
    if (require_root_parent) {
        struct stat gp_st;
        if (fstatat(dirfd, "..", &gp_st, AT_SYMLINK_NOFOLLOW) < 0 ||
            !S_ISDIR(gp_st.st_mode) || gp_st.st_uid != 0 || (gp_st.st_mode & 0022) != 0) {
            *out_errno = EPERM;
            *out_ctx = "ancestor directory above parent is not root-owned or is group/world-writable";
            close(dirfd);
            return -1;
        }
    }
    if (out_st != NULL) *out_st = st;
    return dirfd;
}

#ifndef FICLONE
#define FICLONE _IOW(0x94, 9, int)
#endif

typedef enum {
    KIKKO_SNAP_BCH_SUBVOL    = 0,
    KIKKO_SNAP_FICLONE       = 1,
    KIKKO_SNAP_COPY_FALLBACK = 2
} KikkoSnapBackend;

static KikkoSnapBackend parse_snap_backend_opt(Janet opts) {
    Janet bv = opt_lookup_kw(opts, "backend");
    if (janet_checktype(bv, JANET_STRING)) {
        const char *s = (const char *)janet_unwrap_string(bv);
        if (strcmp(s, "ficlone-reflink") == 0) return KIKKO_SNAP_FICLONE;
        if (strcmp(s, "copy-fallback") == 0)   return KIKKO_SNAP_COPY_FALLBACK;
    } else if (janet_checktype(bv, JANET_KEYWORD)) {
        const char *s = (const char *)janet_unwrap_keyword(bv);
        if (strcmp(s, "ficlone-reflink") == 0) return KIKKO_SNAP_FICLONE;
        if (strcmp(s, "copy-fallback") == 0)   return KIKKO_SNAP_COPY_FALLBACK;
    }
    return KIKKO_SNAP_BCH_SUBVOL;
}

static int remove_dir_tree_at(int parent_fd, const char *leaf_name, dev_t root_dev, int depth,
                              int *out_errno, const char **out_ctx) {
    if (depth > 8) {
        *out_errno = ELOOP;
        *out_ctx = "checkpoint directory nesting exceeds bound (8)";
        return -1;
    }
    struct stat st;
    if (fstatat(parent_fd, leaf_name, &st, AT_SYMLINK_NOFOLLOW) < 0) {
        *out_errno = errno;
        *out_ctx = "fstatat(checkpoint entry)";
        return -1;
    }
    if (st.st_dev != root_dev) {
        *out_errno = EXDEV;
        *out_ctx = "refusing to cross filesystem mount boundary during checkpoint removal";
        return -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (unlinkat(parent_fd, leaf_name, 0) < 0) {
            *out_errno = errno;
            *out_ctx = "unlinkat(checkpoint file)";
            return -1;
        }
        return 0;
    }
    int sub_fd = openat(parent_fd, leaf_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (sub_fd < 0) {
        *out_errno = errno;
        *out_ctx = "openat(checkpoint subdir)";
        return -1;
    }
    struct stat sub_st;
    if (fstat(sub_fd, &sub_st) < 0) {
        *out_errno = errno;
        *out_ctx = "fstat(checkpoint subdir)";
        close(sub_fd);
        return -1;
    }
    if (!S_ISDIR(sub_st.st_mode) || sub_st.st_dev != root_dev) {
        *out_errno = EXDEV;
        *out_ctx = "checkpoint subdirectory crossed mount boundary or changed type";
        close(sub_fd);
        return -1;
    }
    if ((sub_st.st_mode & 0200) == 0) {
        if (fchmod(sub_fd, (sub_st.st_mode & 0777) | 0700) < 0) { /* best-effort */ }
    }
    int dup_fd = fcntl(sub_fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) {
        *out_errno = errno;
        *out_ctx = "dup(checkpoint subdir)";
        close(sub_fd);
        return -1;
    }
    DIR *dp = fdopendir(dup_fd);
    if (dp == NULL) {
        *out_errno = errno;
        *out_ctx = "fdopendir(checkpoint subdir)";
        close(dup_fd);
        close(sub_fd);
        return -1;
    }
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        if (remove_dir_tree_at(sub_fd, de->d_name, root_dev, depth + 1, out_errno, out_ctx) < 0) {
            closedir(dp);
            close(sub_fd);
            return -1;
        }
    }
    closedir(dp);
    close(sub_fd);
    if (unlinkat(parent_fd, leaf_name, AT_REMOVEDIR) < 0) {
        *out_errno = errno;
        *out_ctx = "unlinkat(AT_REMOVEDIR)";
        return -1;
    }
    return 0;
}

static int buf_all_zero(const uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (buf[i] != 0) return 0;
    }
    return 1;
}

static int sparse_copy_reg_fd(int in_fd, int out_fd, off_t total_size,
                              int *out_errno, const char **out_ctx) {
    if (ftruncate(out_fd, total_size) < 0) {
        *out_errno = errno;
        *out_ctx = "ftruncate(checkpoint file)";
        return -1;
    }
    if (total_size <= 0) return 0;

    uint8_t chunk[65536];
    off_t pos = 0;
    while (pos < total_size) {
        off_t data_off = lseek(in_fd, pos, SEEK_DATA);
        off_t copy_end = total_size;
        if (data_off < 0) {
            if (errno == ENXIO) break; /* Remainder of file is a sparse hole */
            data_off = pos;
        } else {
            off_t hole_off = lseek(in_fd, data_off, SEEK_HOLE);
            if (hole_off > data_off && hole_off < total_size) {
                copy_end = hole_off;
            }
        }
        off_t cur = data_off;
        while (cur < copy_end) {
            size_t want = (size_t)((copy_end - cur) > (off_t)sizeof(chunk)
                                       ? (off_t)sizeof(chunk)
                                       : (copy_end - cur));
            ssize_t nr = pread(in_fd, chunk, want, cur);
            if (nr < 0) {
                if (errno == EINTR) continue;
                *out_errno = errno;
                *out_ctx = "pread(source VM file)";
                return -1;
            }
            if (nr == 0) break;
            if (!buf_all_zero(chunk, (size_t)nr)) {
                size_t wr_off = 0;
                while (wr_off < (size_t)nr) {
                    ssize_t nw = pwrite(out_fd, chunk + wr_off, (size_t)nr - wr_off, cur + (off_t)wr_off);
                    if (nw < 0) {
                        if (errno == EINTR) continue;
                        *out_errno = errno;
                        *out_ctx = "pwrite(checkpoint file)";
                        return -1;
                    }
                    if (nw == 0) {
                        *out_errno = EIO;
                        *out_ctx = "pwrite(checkpoint file) returned 0";
                        return -1;
                    }
                    wr_off += (size_t)nw;
                }
            }
            cur += (off_t)nr;
        }
        pos = copy_end;
    }
    return 0;
}

static int clone_dir_tree_at(int dst_parent_fd, const char *dst_name, int src_dir_fd,
                             dev_t root_dev, mode_t top_mode, int read_only,
                             int allow_copy_fallback, int depth,
                             int *out_errno, const char **out_ctx) {
    if (depth > 8) {
        *out_errno = ELOOP;
        *out_ctx = "VM state directory nesting exceeds bound (8)";
        return -1;
    }
    struct stat src_dir_st;
    if (fstat(src_dir_fd, &src_dir_st) < 0) {
        *out_errno = errno;
        *out_ctx = "fstat(src_dir)";
        return -1;
    }
    if (!S_ISDIR(src_dir_st.st_mode) || src_dir_st.st_dev != root_dev) {
        *out_errno = EXDEV;
        *out_ctx = "source VM state directory crossed filesystem mount boundary";
        return -1;
    }
    mode_t create_mode = (depth == 0) ? top_mode : (src_dir_st.st_mode & 0777);
    mode_t final_dir_mode = read_only ? (create_mode & (mode_t)~0222) : (create_mode | 0200);
    if (mkdirat(dst_parent_fd, dst_name, create_mode | 0700) < 0) {
        *out_errno = errno;
        *out_ctx = "mkdirat(checkpoint dir)";
        return -1;
    }
    int dst_fd = openat(dst_parent_fd, dst_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dst_fd < 0) {
        *out_errno = errno;
        *out_ctx = "openat(checkpoint dir)";
        (void)unlinkat(dst_parent_fd, dst_name, AT_REMOVEDIR);
        return -1;
    }
    if (geteuid() == 0) {
        if (fchown(dst_fd, src_dir_st.st_uid, src_dir_st.st_gid) < 0) { /* best-effort */ }
    }

    int dup_src = fcntl(src_dir_fd, F_DUPFD_CLOEXEC, 0);
    if (dup_src < 0) {
        *out_errno = errno;
        *out_ctx = "dup(src_dir_fd)";
        close(dst_fd);
        if (depth == 0) {
            int ign_e = 0;
            const char *ign_c = NULL;
            (void)remove_dir_tree_at(dst_parent_fd, dst_name, root_dev, 0, &ign_e, &ign_c);
        }
        return -1;
    }
    DIR *dp = fdopendir(dup_src);
    if (dp == NULL) {
        *out_errno = errno;
        *out_ctx = "fdopendir(src_dir)";
        close(dup_src);
        close(dst_fd);
        if (depth == 0) {
            int ign_e = 0;
            const char *ign_c = NULL;
            (void)remove_dir_tree_at(dst_parent_fd, dst_name, root_dev, 0, &ign_e, &ign_c);
        }
        return -1;
    }

    int rc = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        struct stat est;
        if (fstatat(src_dir_fd, de->d_name, &est, AT_SYMLINK_NOFOLLOW) < 0) {
            *out_errno = errno;
            *out_ctx = "fstatat(VM state entry)";
            rc = -1;
            break;
        }
        if (est.st_dev != root_dev) {
            *out_errno = EXDEV;
            *out_ctx = "VM state entry crossed filesystem mount boundary";
            rc = -1;
            break;
        }
        if (S_ISDIR(est.st_mode)) {
            int child_src = openat(src_dir_fd, de->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (child_src < 0) {
                *out_errno = errno;
                *out_ctx = "openat(VM state subdir)";
                rc = -1;
                break;
            }
            rc = clone_dir_tree_at(dst_fd, de->d_name, child_src, root_dev, est.st_mode & 0777,
                                   read_only, allow_copy_fallback, depth + 1, out_errno, out_ctx);
            close(child_src);
            if (rc < 0) break;
        } else if (S_ISREG(est.st_mode)) {
            /* Open with O_NONBLOCK + fstat(in_fd) so a raced FIFO inside dev-writable
             * /var/lib/ai-vms/<vm> can never block root under masked signals! */
            int in_fd = openat(src_dir_fd, de->d_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
            if (in_fd < 0) {
                *out_errno = errno;
                *out_ctx = "openat(source VM image)";
                rc = -1;
                break;
            }
            struct stat in_st;
            if (fstat(in_fd, &in_st) < 0) {
                *out_errno = errno;
                *out_ctx = "fstat(source VM image)";
                close(in_fd);
                rc = -1;
                break;
            }
            if (in_st.st_dev != root_dev) {
                *out_errno = EXDEV;
                *out_ctx = "source VM image crossed filesystem mount boundary";
                close(in_fd);
                rc = -1;
                break;
            }
            if (!S_ISREG(in_st.st_mode)) {
                close(in_fd);
                continue;
            }
            (void)fcntl(in_fd, F_SETFL, O_RDONLY);
            /* Flush dirty DMU/page-cache blocks so OpenZFS `zfs_clone_range` (`FICLONE`) succeeds */
            (void)fdatasync(in_fd);

            mode_t base_file_mode = in_st.st_mode & 0777;
            mode_t final_file_mode = read_only ? (base_file_mode & (mode_t)~0222) : (base_file_mode | 0200);
            int out_fd = openat(dst_fd, de->d_name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                base_file_mode | 0200);
            if (out_fd < 0) {
                *out_errno = errno;
                *out_ctx = "openat(checkpoint image)";
                close(in_fd);
                rc = -1;
                break;
            }
            if (geteuid() == 0) {
                if (fchown(out_fd, in_st.st_uid, in_st.st_gid) < 0) { /* best-effort */ }
            }
            if (ioctl(out_fd, FICLONE, in_fd) < 0) {
                int clone_err = errno;
                /* Small metadata/NVRAM files (< 64 MiB, e.g. `booted.conf` or `OVMF_VARS.fd` on OpenZFS
                   embedded block pointers) may return EOPNOTSUPP/EINVAL/EXDEV even on reflink-capable pools */
                int small_meta_ok = (in_st.st_size <= (off_t)(64LL * 1024LL * 1024LL)) &&
                                    (clone_err == EOPNOTSUPP || clone_err == EINVAL || clone_err == EXDEV);
                if (!allow_copy_fallback && !small_meta_ok) {
                    *out_errno = clone_err;
                    *out_ctx = "ioctl(FICLONE) zero-copy reflink unsupported on backing filesystem";
                    close(out_fd);
                    close(in_fd);
                    rc = -1;
                    break;
                }
                if (sparse_copy_reg_fd(in_fd, out_fd, in_st.st_size, out_errno, out_ctx) < 0) {
                    close(out_fd);
                    close(in_fd);
                    rc = -1;
                    break;
                }
            }
            if (fchmod(out_fd, final_file_mode) < 0) { /* best-effort */ }
            close(out_fd);
            close(in_fd);
        } else if (S_ISLNK(est.st_mode)) {
            char lnk[4096];
            ssize_t llen = readlinkat(src_dir_fd, de->d_name, lnk, sizeof(lnk) - 1);
            if (llen < 0) {
                *out_errno = errno;
                *out_ctx = "readlinkat(VM state symlink)";
                rc = -1;
                break;
            }
            if ((size_t)llen >= sizeof(lnk) - 1) {
                *out_errno = ENAMETOOLONG;
                *out_ctx = "VM state symlink target exceeds 4094 bytes";
                rc = -1;
                break;
            }
            lnk[llen] = '\0';
            if (symlinkat(lnk, dst_fd, de->d_name) < 0) {
                *out_errno = errno;
                *out_ctx = "symlinkat(checkpoint symlink)";
                rc = -1;
                break;
            }
            if (geteuid() == 0) {
                if (fchownat(dst_fd, de->d_name, est.st_uid, est.st_gid, AT_SYMLINK_NOFOLLOW) < 0) { /* best-effort */ }
            }
        }
    }

    closedir(dp);
    if (rc == 0) {
        if (fchmod(dst_fd, final_dir_mode) < 0) { /* best-effort */ }
    }
    close(dst_fd);
    if (rc < 0 && depth == 0) {
        int ign_e = 0;
        const char *ign_c = NULL;
        (void)remove_dir_tree_at(dst_parent_fd, dst_name, root_dev, 0, &ign_e, &ign_c);
    }
    return rc;
}

static int execute_snapshot_backend_at(int dirfd, const char *dst_name, int src_fd,
                                       uint16_t mode, int read_only, KikkoSnapBackend backend,
                                       int allow_live_copy, int is_live,
                                       int *out_errno, const char **out_ctx) {
    if (backend == KIKKO_SNAP_BCH_SUBVOL) {
        char proc_src[64];
        proc_src[0] = '\0';
        if (src_fd >= 0) {
            snprintf(proc_src, sizeof(proc_src), "/proc/self/fd/%d/.", src_fd);
        }
        struct kikko_bch_ioctl_subvolume arg;
        memset(&arg, 0, sizeof(arg));
        arg.flags   = (src_fd >= 0 ? KIKKO_BCH_SUBVOL_SNAPSHOT_CREATE : 0U) |
                      (read_only ? KIKKO_BCH_SUBVOL_SNAPSHOT_RO : 0U);
        arg.dirfd   = (uint32_t)dirfd;
        arg.mode    = mode;
        arg.dst_ptr = (uint64_t)(uintptr_t)dst_name;
        arg.src_ptr = (src_fd >= 0) ? (uint64_t)(uintptr_t)proc_src : 0ULL;
        if (ioctl(dirfd, KIKKO_BCH_IOCTL_SUBVOLUME_CREATE, &arg) < 0) {
            *out_errno = errno;
            *out_ctx = "ioctl(BCH_IOCTL_SUBVOLUME_CREATE)";
            return -1;
        }
        return 0;
    }
    if (src_fd < 0) {
        if (mkdirat(dirfd, dst_name, mode) < 0) {
            *out_errno = errno;
            *out_ctx = "mkdirat(state dir)";
            return -1;
        }
        return 0;
    }
    if (backend == KIKKO_SNAP_COPY_FALLBACK && is_live && !allow_live_copy) {
        *out_errno = EOPNOTSUPP;
        *out_ctx = "live zero-copy VM checkpoints require bcachefs, XFS (reflink=1), or ZFS (stop VM first for cold Ext4 checkpoint)";
        return -1;
    }
    struct stat p_st;
    if (fstat(dirfd, &p_st) < 0) {
        *out_errno = errno;
        *out_ctx = "fstat(checkpoint parent)";
        return -1;
    }
    int allow_copy = (backend == KIKKO_SNAP_COPY_FALLBACK) ? 1 : 0;
    return clone_dir_tree_at(dirfd, dst_name, src_fd, p_st.st_dev, mode, read_only,
                             allow_copy, 0, out_errno, out_ctx);
}

/* (:bch-subvol-create parent-dir dst-name &opt {:src-path str :mode int :read-only bool :require-root-parent bool :backend str})
 * -> {:ok true} | {:ok false :errno int :error str} */
static Janet c_bch_subvol_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *parent_dir = janet_getcstring(argv, 0);
    const char *dst_name   = janet_getcstring(argv, 1);
    Janet opts = (argc >= 3) ? argv[2] : janet_wrap_nil();

    if (!valid_subvol_leaf(dst_name)) {
        return wrap_bch_err("invalid subvolume leaf name", EINVAL, 0, 0, 0.0);
    }

    const char *src_path = NULL;
    Janet src_v = opt_lookup_kw(opts, "src-path");
    if (janet_checktype(src_v, JANET_STRING)) {
        src_path = (const char *)janet_unwrap_string(src_v);
        if (src_path[0] == '\0') src_path = NULL;
    }

    uint16_t mode = 0755;
    Janet mode_v = opt_lookup_kw(opts, "mode");
    if (janet_checkint(mode_v)) {
        int32_t m = janet_unwrap_integer(mode_v);
        if (m < 0 || m > 07777) {
            return wrap_bch_err("invalid subvolume mode", EINVAL, 0, 0, 0.0);
        }
        mode = (uint16_t)m;
    }

    int read_only = janet_truthy(opt_lookup_kw(opts, "read-only"));
    int req_root  = janet_truthy(opt_lookup_kw(opts, "require-root-parent"));
    KikkoSnapBackend backend = parse_snap_backend_opt(opts);

    struct stat dir_st;
    int err_no = 0;
    const char *err_ctx = "parent check";
    int dirfd = open_verified_parent_dir(parent_dir, req_root, &dir_st, &err_no, &err_ctx);
    if (dirfd < 0) {
        return wrap_bch_err(err_ctx, err_no, 0, 0, 0.0);
    }

    struct stat dst_st;
    if (fstatat(dirfd, dst_name, &dst_st, AT_SYMLINK_NOFOLLOW) == 0) {
        close(dirfd);
        return wrap_bch_err("destination subvolume path already exists", EEXIST, 0, 0, 0.0);
    }

    int src_fd = -1;
    if (src_path != NULL) {
        src_fd = open(src_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (src_fd < 0) {
            int saved = errno;
            close(dirfd);
            return wrap_bch_err("open(src_path, O_DIRECTORY|O_NOFOLLOW)", saved, 0, 0, 0.0);
        }
        struct stat src_st;
        if (fstat(src_fd, &src_st) < 0 || !S_ISDIR(src_st.st_mode) || src_st.st_dev != dir_st.st_dev) {
            close(src_fd);
            close(dirfd);
            return wrap_bch_err("source directory must be a non-symlink directory on the same mount", EXDEV, 0, 0, 0.0);
        }
    }

    int snap_err = 0;
    const char *snap_ctx = "snapshot";
    int rc = execute_snapshot_backend_at(dirfd, dst_name, src_fd, mode, read_only,
                                         backend, 1, 0, &snap_err, &snap_ctx);
    if (src_fd >= 0) close(src_fd);
    close(dirfd);

    if (rc < 0) {
        return wrap_bch_err(snap_ctx, snap_err, 0, 0, 0.0);
    }

    JanetKV *out = janet_struct_begin(1);
    janet_struct_put(out, janet_ckeywordv("ok"), janet_wrap_boolean(1));
    return janet_wrap_struct(janet_struct_end(out));
}

static int destroy_subvol_at(int dirfd, const char *dst_name, dev_t parent_dev,
                             KikkoSnapBackend backend,
                             int *out_errno, const char **out_ctx) {
    if (backend != KIKKO_SNAP_BCH_SUBVOL) {
        return remove_dir_tree_at(dirfd, dst_name, parent_dev, 0, out_errno, out_ctx);
    }

    struct kikko_bch_ioctl_subvolume arg;
    memset(&arg, 0, sizeof(arg));
    arg.dirfd   = (uint32_t)dirfd;
    arg.dst_ptr = (uint64_t)(uintptr_t)dst_name;
    if (ioctl(dirfd, KIKKO_BCH_IOCTL_SUBVOLUME_DESTROY, &arg) < 0) {
        *out_errno = errno;
        *out_ctx = "ioctl(BCH_IOCTL_SUBVOLUME_DESTROY)";
        return -1;
    }
    return 0;
}

/* (:bch-subvol-destroy parent-dir dst-name &opt {:require-root-parent bool :backend str})
 * -> {:ok true} | {:ok false :errno int :error str} */
static Janet c_bch_subvol_destroy(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *parent_dir = janet_getcstring(argv, 0);
    const char *dst_name   = janet_getcstring(argv, 1);
    Janet opts = (argc >= 3) ? argv[2] : janet_wrap_nil();

    if (!valid_subvol_leaf(dst_name)) {
        return wrap_bch_err("invalid subvolume leaf name", EINVAL, 0, 0, 0.0);
    }

    int req_root = janet_truthy(opt_lookup_kw(opts, "require-root-parent"));
    KikkoSnapBackend backend = parse_snap_backend_opt(opts);
    struct stat dir_st;
    int err_no = 0;
    const char *err_ctx = "parent check";
    int dirfd = open_verified_parent_dir(parent_dir, req_root, &dir_st, &err_no, &err_ctx);
    if (dirfd < 0) {
        return wrap_bch_err(err_ctx, err_no, 0, 0, 0.0);
    }

    struct stat dst_st;
    if (fstatat(dirfd, dst_name, &dst_st, AT_SYMLINK_NOFOLLOW) < 0) {
        int saved = errno;
        close(dirfd);
        return wrap_bch_err("target subvolume not found", saved, 0, 0, 0.0);
    }
    if (!S_ISDIR(dst_st.st_mode)) {
        close(dirfd);
        return wrap_bch_err("refusing to destroy non-directory entry", ENOTDIR, 0, 0, 0.0);
    }

    int rm_err = 0;
    const char *rm_ctx = "destroy subvolume";
    int rc = destroy_subvol_at(dirfd, dst_name, dir_st.st_dev, backend, &rm_err, &rm_ctx);
    close(dirfd);
    if (rc < 0) {
        return wrap_bch_err(rm_ctx, rm_err, 0, 0, 0.0);
    }

    JanetKV *out = janet_struct_begin(1);
    janet_struct_put(out, janet_ckeywordv("ok"), janet_wrap_boolean(1));
    return janet_wrap_struct(janet_struct_end(out));
}

/* (:bch-subvol-rollback base-dir ckpt-dir target-leaf ckpt-leaf &opt {:require-root-parent bool :backend str :mode int})
 * Crash-safe rollback preserving the source checkpoint:
 *   1. Clone/snapshot `ckpt-dir/ckpt-leaf` into a writable staging sibling in `base-dir`.
 *   2. Preserve original `target-leaf` UID/GID/mode on the restored staging root.
 *   3. Under masked SIGINT/SIGTERM/SIGHUP, swap `target-leaf` -> backup and staging -> `target-leaf`
 *      (rolling back the rename if step 2 fails) and `fsync(base_fd)`.
 *   4. Destroy the previous state backup using the configured backend.
 * -> {:ok true} | {:ok true :warning str} | {:ok false :errno int :error str} */
static Janet c_bch_subvol_rollback(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    const char *base_dir    = janet_getcstring(argv, 0);
    const char *ckpt_dir    = janet_getcstring(argv, 1);
    const char *target_leaf = janet_getcstring(argv, 2);
    const char *ckpt_leaf   = janet_getcstring(argv, 3);
    Janet opts = (argc >= 5) ? argv[4] : janet_wrap_nil();

    if (!valid_subvol_leaf(target_leaf) || !valid_subvol_leaf(ckpt_leaf)) {
        return wrap_bch_err("invalid VM state or checkpoint leaf name", EINVAL, 0, 0, 0.0);
    }

    char stage_new[256];
    char stage_old[256];
    long pid_val = (long)getpid();
    int sn = snprintf(stage_new, sizeof(stage_new), ".rollback-new.%s.%ld", target_leaf, pid_val);
    int so = snprintf(stage_old, sizeof(stage_old), ".rollback-old.%s.%ld", target_leaf, pid_val);
    if (sn <= 0 || sn >= 255 || so <= 0 || so >= 255) {
        return wrap_bch_err("rollback staging name exceeds 254 bytes", ENAMETOOLONG, 0, 0, 0.0);
    }

    int has_mode_opt = 0;
    mode_t mode_opt = 0750;
    Janet mode_v = opt_lookup_kw(opts, "mode");
    if (janet_checkint(mode_v)) {
        int32_t m = janet_unwrap_integer(mode_v);
        if (m < 0 || m > 07777) {
            return wrap_bch_err("invalid subvolume mode", EINVAL, 0, 0, 0.0);
        }
        has_mode_opt = 1;
        mode_opt = (mode_t)m;
    }

    int req_root = janet_truthy(opt_lookup_kw(opts, "require-root-parent"));
    KikkoSnapBackend backend = parse_snap_backend_opt(opts);

    struct stat base_st;
    int err_no = 0;
    const char *err_ctx = "base parent check";
    int base_fd = open_verified_parent_dir(base_dir, req_root, &base_st, &err_no, &err_ctx);
    if (base_fd < 0) {
        return wrap_bch_err(err_ctx, err_no, 0, 0, 0.0);
    }

    struct stat ckpt_parent_st;
    int ckpt_parent_fd = open_verified_parent_dir(ckpt_dir, req_root, &ckpt_parent_st, &err_no, &err_ctx);
    if (ckpt_parent_fd < 0) {
        close(base_fd);
        return wrap_bch_err(err_ctx, err_no, 0, 0, 0.0);
    }
    if (ckpt_parent_st.st_dev != base_st.st_dev) {
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("checkpoint directory must reside on the same mount as VM state directory", EXDEV, 0, 0, 0.0);
    }

    int ckpt_fd = openat(ckpt_parent_fd, ckpt_leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (ckpt_fd < 0) {
        int saved = errno;
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("checkpoint not found (or is not a directory)", saved, 0, 0, 0.0);
    }
    struct stat ckpt_st;
    if (fstat(ckpt_fd, &ckpt_st) < 0 || !S_ISDIR(ckpt_st.st_mode) || ckpt_st.st_dev != base_st.st_dev) {
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("checkpoint must be a non-symlink directory on the same mount", EXDEV, 0, 0, 0.0);
    }

    struct stat cur_st;
    int had_target = 0;
    uid_t orig_uid = ckpt_st.st_uid;
    gid_t orig_gid = ckpt_st.st_gid;
    mode_t orig_mode = has_mode_opt ? mode_opt : (mode_t)(ckpt_st.st_mode & 0777);
    if (fstatat(base_fd, target_leaf, &cur_st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISDIR(cur_st.st_mode)) {
            close(ckpt_fd);
            close(ckpt_parent_fd);
            close(base_fd);
            return wrap_bch_err("refusing to roll back non-directory VM state path", ENOTDIR, 0, 0, 0.0);
        }
        if (cur_st.st_dev != base_st.st_dev) {
            close(ckpt_fd);
            close(ckpt_parent_fd);
            close(base_fd);
            return wrap_bch_err("VM state directory is on a different mount", EXDEV, 0, 0, 0.0);
        }
        had_target = 1;
        orig_uid = cur_st.st_uid;
        orig_gid = cur_st.st_gid;
        orig_mode = (mode_t)(cur_st.st_mode & 0777);
    } else if (errno != ENOENT) {
        int saved = errno;
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("fstatat(current VM state)", saved, 0, 0, 0.0);
    }

    struct stat probe_st;
    if (fstatat(base_fd, stage_new, &probe_st, AT_SYMLINK_NOFOLLOW) == 0) {
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("rollback staging path already exists", EEXIST, 0, 0, 0.0);
    } else if (errno != ENOENT) {
        int saved = errno;
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("fstatat(rollback staging path)", saved, 0, 0, 0.0);
    }
    if (fstatat(base_fd, stage_old, &probe_st, AT_SYMLINK_NOFOLLOW) == 0) {
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("rollback backup staging path already exists", EEXIST, 0, 0, 0.0);
    } else if (errno != ENOENT) {
        int saved = errno;
        close(ckpt_fd);
        close(ckpt_parent_fd);
        close(base_fd);
        return wrap_bch_err("fstatat(rollback backup staging path)", saved, 0, 0, 0.0);
    }

    int snap_err = 0;
    const char *snap_ctx = "rollback snapshot";
    int rc = execute_snapshot_backend_at(base_fd, stage_new, ckpt_fd, (uint16_t)orig_mode,
                                         0, backend, 1, 0, &snap_err, &snap_ctx);
    close(ckpt_fd);
    close(ckpt_parent_fd);
    if (rc < 0) {
        close(base_fd);
        return wrap_bch_err(snap_ctx, snap_err, 0, 0, 0.0);
    }

    int stage_fd = openat(base_fd, stage_new, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (stage_fd < 0) {
        int saved = errno;
        int ign_e = 0;
        const char *ign_c = NULL;
        (void)destroy_subvol_at(base_fd, stage_new, base_st.st_dev, backend, &ign_e, &ign_c);
        close(base_fd);
        return wrap_bch_err("openat(staged rollback snapshot)", saved, 0, 0, 0.0);
    }
    if (geteuid() == 0) {
        if (fchown(stage_fd, orig_uid, orig_gid) < 0) { /* best-effort */ }
    }
    if (fchmod(stage_fd, orig_mode | 0700) < 0) { /* best-effort */ }
    /* Reconcile `root.ext4.img` ownership/writability (handles `isolateVmUids` toggles & RO snapshots) */
    int img_fd = openat(stage_fd, "root.ext4.img", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (img_fd >= 0) {
        struct stat img_st;
        if (fstat(img_fd, &img_st) == 0 && S_ISREG(img_st.st_mode) && img_st.st_dev == base_st.st_dev) {
            if (geteuid() == 0) {
                if (fchown(img_fd, orig_uid, orig_gid) < 0) { /* best-effort */ }
            }
            mode_t img_mode = ((orig_mode & 0077) == 0) ? 0600 : ((img_st.st_mode & 0777) | 0600);
            if (fchmod(img_fd, img_mode) < 0) { /* best-effort */ }
        }
        close(img_fd);
    }
    if (fchmod(stage_fd, orig_mode) < 0) { /* best-effort */ }
    close(stage_fd);

    sigset_t mask_set, old_set;
    sigemptyset(&mask_set);
    sigaddset(&mask_set, SIGINT);
    sigaddset(&mask_set, SIGTERM);
    sigaddset(&mask_set, SIGHUP);
    int masked = (sigprocmask(SIG_BLOCK, &mask_set, &old_set) == 0);

    int swap_err = 0;
    const char *swap_ctx = NULL;
    if (had_target && renameat(base_fd, target_leaf, base_fd, stage_old) < 0) {
        swap_err = errno;
        swap_ctx = "renameat(current VM state -> backup)";
    } else if (renameat(base_fd, stage_new, base_fd, target_leaf) < 0) {
        swap_err = errno;
        swap_ctx = "renameat(restored checkpoint -> VM state)";
        if (had_target) {
            (void)renameat(base_fd, stage_old, base_fd, target_leaf);
        }
    }
    if (masked) {
        (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
    }

    if (swap_ctx != NULL) {
        int ign_e = 0;
        const char *ign_c = NULL;
        (void)destroy_subvol_at(base_fd, stage_new, base_st.st_dev, backend, &ign_e, &ign_c);
        close(base_fd);
        return wrap_bch_err(swap_ctx, swap_err, 0, 0, 0.0);
    }

    (void)fsync(base_fd);

    char warn_msg[384];
    warn_msg[0] = '\0';
    if (had_target) {
        int rm_err = 0;
        const char *rm_ctx = "destroy previous VM state";
        if (destroy_subvol_at(base_fd, stage_old, base_st.st_dev, backend, &rm_err, &rm_ctx) < 0) {
            snprintf(warn_msg, sizeof(warn_msg),
                     "restored checkpoint, but failed to remove previous state %s/%s (%s: %s)",
                     base_dir, stage_old, rm_ctx, strerror(rm_err));
        }
    }
    close(base_fd);

    JanetKV *out = janet_struct_begin(warn_msg[0] != '\0' ? 2 : 1);
    janet_struct_put(out, janet_ckeywordv("ok"), janet_wrap_boolean(1));
    if (warn_msg[0] != '\0') {
        janet_struct_put(out, janet_ckeywordv("warning"), janet_cstringv(warn_msg));
    }
    return janet_wrap_struct(janet_struct_end(out));
}

struct KikkoQmpReader {
    int fd;
    char buf[8192];
    size_t len;
};

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int send_all_bytes(int fd, const char *s, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = send(fd, s + off, len - off, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}

static int qmp_read_line(struct KikkoQmpReader *r, char *out, size_t out_cap, int timeout_ms) {
    int64_t deadline = monotonic_ms() + (int64_t)timeout_ms;
    for (;;) {
        void *nl = memchr(r->buf, '\n', r->len);
        if (nl != NULL) {
            size_t line_len = (size_t)((char *)nl - r->buf);
            size_t copy_len = (line_len < out_cap - 1) ? line_len : (out_cap - 1);
            memcpy(out, r->buf, copy_len);
            if (copy_len > 0 && out[copy_len - 1] == '\r') {
                copy_len--;
            }
            out[copy_len] = '\0';
            size_t consumed = line_len + 1;
            r->len -= consumed;
            if (r->len > 0) {
                memmove(r->buf, r->buf + consumed, r->len);
            }
            return 0;
        }
        if (r->len >= sizeof(r->buf) - 1) {
            return -1; /* Oversized QMP frame */
        }
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) return -1;
        struct pollfd pfd = {.fd = r->fd, .events = POLLIN, .revents = 0};
        int pr = poll(&pfd, 1, (int)rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) return -1;
        ssize_t n = recv(r->fd, r->buf + r->len, sizeof(r->buf) - 1 - r->len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        r->len += (size_t)n;
    }
}

static int qmp_has_top_key(const char *line, const char *key) {
    size_t klen = strlen(key);
    int depth = 0;
    int in_str = 0;
    for (const char *p = line; *p != '\0'; p++) {
        char c = *p;
        if (in_str) {
            if (c == '\\' && p[1] != '\0') { p++; continue; }
            if (c == '"') in_str = 0;
            continue;
        }
        if (c == '"') {
            if (depth == 1) {
                const char *kstart = p + 1;
                const char *q = kstart;
                while (*q != '\0' && *q != '"') {
                    if (*q == '\\' && q[1] != '\0') q += 2;
                    else q++;
                }
                if (*q == '"' && (size_t)(q - kstart) == klen && memcmp(kstart, key, klen) == 0) {
                    const char *after = q + 1;
                    while (*after == ' ' || *after == '\t') after++;
                    if (*after == ':') return 1;
                }
                p = (*q == '"') ? q : (q - 1);
                continue;
            }
            in_str = 1;
            continue;
        }
        if (c == '{' || c == '[') depth++;
        else if (c == '}' || c == ']') depth--;
    }
    return 0;
}

static int qmp_exec_cmd(struct KikkoQmpReader *r, const char *cmd, char *reply_out, size_t reply_cap, int timeout_ms) {
    if (send_all_bytes(r->fd, cmd, strlen(cmd)) < 0) return -1;
    for (int guard = 0; guard < 64; guard++) {
        if (qmp_read_line(r, reply_out, reply_cap, timeout_ms) < 0) return -1;
        if (reply_out[0] == '\0') continue;
        /* Skip asynchronous QMP event frames (`{"event": "STOP", ...}`) */
        if (qmp_has_top_key(reply_out, "event") &&
            !qmp_has_top_key(reply_out, "return") &&
            !qmp_has_top_key(reply_out, "error")) {
            continue;
        }
        if (qmp_has_top_key(reply_out, "return")) return 0;
        if (qmp_has_top_key(reply_out, "error")) return -1;
    }
    return -1;
}

static int qmp_status_is_running(const char *line) {
    for (const char *p = line; (p = strstr(p, "\"running\"")) != NULL; p += 9) {
        const char *q = p + 9;
        while (*q == ' ' || *q == '\t') q++;
        if (*q != ':') continue; /* Skip string value `"status": "running"` */
        q++;
        while (*q == ' ' || *q == '\t') q++;
        if (strncmp(q, "true", 4) == 0 &&
            (q[4] == ',' || q[4] == '}' || q[4] == ' ' || q[4] == '\t' || q[4] == '\r' || q[4] == '\0')) {
            return 1;
        }
        return 0;
    }
    return 1;
}

static int open_verified_ctrl_sock_dir(const char *sock_path, const char **out_leaf, int *out_errno, const char **out_ctx) {
    if (sock_path == NULL || sock_path[0] != '/') {
        *out_errno = EINVAL;
        *out_ctx = "control socket path must be absolute";
        return -1;
    }
    const char *slash = strrchr(sock_path, '/');
    if (slash == NULL || slash == sock_path || slash[1] == '\0') {
        *out_errno = EINVAL;
        *out_ctx = "invalid control socket path";
        return -1;
    }
    size_t dir_len = (size_t)(slash - sock_path);
    if (dir_len >= 512 || !valid_subvol_leaf(slash + 1)) {
        *out_errno = EINVAL;
        *out_ctx = "invalid control socket directory or filename";
        return -1;
    }
    char sock_dir[512];
    memcpy(sock_dir, sock_path, dir_len);
    sock_dir[dir_len] = '\0';
    *out_leaf = slash + 1;

    int sdir_fd = open(sock_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (sdir_fd < 0) {
        *out_errno = errno;
        *out_ctx = "open(ctrl_run_dir, O_DIRECTORY|O_NOFOLLOW)";
        return -1;
    }
    return sdir_fd;
}

static int connect_ctrl_sock_at(int sdir_fd, const char *sock_leaf, int *out_errno, const char **out_ctx) {
    struct stat sst;
    if (fstatat(sdir_fd, sock_leaf, &sst, AT_SYMLINK_NOFOLLOW) < 0) {
        *out_errno = errno;
        *out_ctx = "hypervisor control socket missing";
        return -1;
    }
    if (!S_ISSOCK(sst.st_mode)) {
        *out_errno = ENOTSOCK;
        *out_ctx = "hypervisor control path is not a Unix socket";
        return -1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    int plen = snprintf(addr.sun_path, sizeof(addr.sun_path), "/proc/self/fd/%d/%s", sdir_fd, sock_leaf);
    if (plen <= 0 || (size_t)plen >= sizeof(addr.sun_path)) {
        *out_errno = ENAMETOOLONG;
        *out_ctx = "control /proc/self/fd socket path overflow";
        return -1;
    }

    int qfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (qfd < 0) {
        *out_errno = errno;
        *out_ctx = "socket(AF_UNIX)";
        return -1;
    }
    if (connect(qfd, (const struct sockaddr *)&addr, sizeof(addr)) < 0) {
        *out_errno = errno;
        *out_ctx = "connect(control_socket)";
        close(qfd);
        return -1;
    }
    return qfd;
}

static int connect_verified_qmp_socket(const char *sock_path, int *out_errno, const char **out_ctx) {
    const char *sock_leaf = NULL;
    int sdir_fd = open_verified_ctrl_sock_dir(sock_path, &sock_leaf, out_errno, out_ctx);
    if (sdir_fd < 0) return -1;
    int qfd = connect_ctrl_sock_at(sdir_fd, sock_leaf, out_errno, out_ctx);
    close(sdir_fd);
    return qfd;
}

static int ascii_tolower_ch(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (int)(c - 'A' + 'a') : (int)c;
}

static int ascii_strncase_eq(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (ascii_tolower_ch((unsigned char)a[i]) != ascii_tolower_ch((unsigned char)b[i])) {
            return 0;
        }
    }
    return 1;
}

static long parse_http_content_length(const char *hdr_start, const char *hdr_end) {
    for (const char *p = hdr_start; p + 17 <= hdr_end; p++) {
        if (p[0] == '\r' && p[1] == '\n' && ascii_strncase_eq(p + 2, "content-length:", 15)) {
            const char *q = p + 17;
            while (q < hdr_end && (*q == ' ' || *q == '\t')) q++;
            if (q >= hdr_end || *q < '0' || *q > '9') return -1;
            long val = 0;
            while (q < hdr_end && *q >= '0' && *q <= '9') {
                val = val * 10L + (long)(*q - '0');
                if (val > 65536L) return 65536L;
                q++;
            }
            return val;
        }
    }
    return -1;
}

static int ch_http_request(int sdir_fd, const char *sock_leaf, const char *req,
                           char *resp_out, size_t resp_cap, int *status_out, int timeout_ms) {
    int dummy_err = 0;
    const char *dummy_ctx = "";
    int fd = connect_ctrl_sock_at(sdir_fd, sock_leaf, &dummy_err, &dummy_ctx);
    if (fd < 0) return -1;

    if (send_all_bytes(fd, req, strlen(req)) < 0) {
        close(fd);
        return -1;
    }

    int64_t deadline = monotonic_ms() + (int64_t)timeout_ms;
    size_t total = 0;
    resp_out[0] = '\0';
    *status_out = 0;

    for (;;) {
        const char *hdr_end = strstr(resp_out, "\r\n\r\n");
        if (hdr_end != NULL) {
            if (*status_out == 0) {
                if (strncmp(resp_out, "HTTP/1.", 7) != 0) {
                    close(fd);
                    return -1;
                }
                const char *sp = strchr(resp_out, ' ');
                if (sp == NULL || sp > hdr_end) {
                    close(fd);
                    return -1;
                }
                while (*sp == ' ') sp++;
                if (sp[0] < '1' || sp[0] > '5' || sp[1] < '0' || sp[1] > '9' || sp[2] < '0' || sp[2] > '9') {
                    close(fd);
                    return -1;
                }
                *status_out = (sp[0] - '0') * 100 + (sp[1] - '0') * 10 + (sp[2] - '0');
            }
            /* RFC 9110: 1xx, 204 No Content, and 304 never carry a message body */
            if (*status_out < 200 || *status_out == 204 || *status_out == 304) {
                close(fd);
                return 0;
            }
            long clen = parse_http_content_length(resp_out, hdr_end + 2);
            if (clen >= 0) {
                size_t want_total = (size_t)((hdr_end + 4) - resp_out) + (size_t)clen;
                if (total >= want_total) {
                    close(fd);
                    return 0;
                }
            }
        }

        if (total >= resp_cap - 1) {
            close(fd);
            return (*status_out >= 200) ? 0 : -1;
        }
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) {
            close(fd);
            return -1;
        }
        struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
        int pr = poll(&pfd, 1, (int)rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (pr == 0) {
            close(fd);
            return -1;
        }
        ssize_t n = recv(fd, resp_out + total, resp_cap - 1 - total, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) {
            close(fd);
            return (*status_out >= 100) ? 0 : -1;
        }
        total += (size_t)n;
        resp_out[total] = '\0';
    }
}

static int ch_info_is_running(const char *resp) {
    const char *body = strstr(resp, "\r\n\r\n");
    body = (body != NULL) ? (body + 4) : resp;
    for (const char *p = body; (p = strstr(p, "\"state\"")) != NULL; p += 7) {
        const char *q = p + 7;
        while (*q == ' ' || *q == '\t') q++;
        if (*q != ':') continue;
        q++;
        while (*q == ' ' || *q == '\t') q++;
        if (strncmp(q, "\"Running\"", 9) == 0) return 1;
        if (strncmp(q, "\"Paused\"", 8) == 0 || strncmp(q, "\"Created\"", 9) == 0) return 0;
    }
    return -1;
}

/* (:qmp-live-bch-snapshot qmp-sock parent-dir dst-name src-path &opt {:mode int :read-only bool :require-root-parent bool :backend str :allow-live-copy bool})
 * -> {:ok true :live true :was-running bool :resumed true :pause-ms num}
 *  | {:ok false :errno int :live true :resumed bool :pause-ms num :error str} */
static Janet c_qmp_live_bch_snapshot(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    const char *qmp_sock   = janet_getcstring(argv, 0);
    const char *parent_dir = janet_getcstring(argv, 1);
    const char *dst_name   = janet_getcstring(argv, 2);
    const char *src_path   = janet_getcstring(argv, 3);
    Janet opts = (argc >= 5) ? argv[4] : janet_wrap_nil();

    if (!valid_subvol_leaf(dst_name) || src_path[0] == '\0') {
        return wrap_bch_err("invalid live snapshot destination or source path", EINVAL, 1, 1, 0.0);
    }

    uint16_t mode = 0750;
    Janet mode_v = opt_lookup_kw(opts, "mode");
    if (janet_checkint(mode_v)) {
        int32_t m = janet_unwrap_integer(mode_v);
        if (m < 0 || m > 07777) {
            return wrap_bch_err("invalid subvolume mode", EINVAL, 1, 1, 0.0);
        }
        mode = (uint16_t)m;
    }
    int read_only = janet_truthy(opt_lookup_kw(opts, "read-only"));
    Janet req_v = opt_lookup_kw(opts, "require-root-parent");
    int req_root = janet_checktype(req_v, JANET_NIL) ? 1 : janet_truthy(req_v);
    KikkoSnapBackend backend = parse_snap_backend_opt(opts);
    int allow_live_copy = janet_truthy(opt_lookup_kw(opts, "allow-live-copy"));

    if (backend == KIKKO_SNAP_COPY_FALLBACK && !allow_live_copy) {
        return wrap_bch_err(
            "live zero-copy VM checkpoints require bcachefs, XFS (reflink=1), or unencrypted/LUKS-backed ZFS (stop VM first for cold Ext4 or native-encrypted ZFS checkpoint)",
            EOPNOTSUPP, 1, 1, 0.0);
    }

    struct stat dir_st;
    int err_no = 0;
    const char *err_ctx = "parent check";
    int dirfd = open_verified_parent_dir(parent_dir, req_root, &dir_st, &err_no, &err_ctx);
    if (dirfd < 0) {
        return wrap_bch_err(err_ctx, err_no, 1, 1, 0.0);
    }

    struct stat dst_st;
    if (fstatat(dirfd, dst_name, &dst_st, AT_SYMLINK_NOFOLLOW) == 0) {
        close(dirfd);
        return wrap_bch_err("checkpoint path already exists", EEXIST, 1, 1, 0.0);
    }

    int src_fd = open(src_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (src_fd < 0) {
        int saved = errno;
        close(dirfd);
        return wrap_bch_err("open(src_path, O_DIRECTORY|O_NOFOLLOW)", saved, 1, 1, 0.0);
    }
    struct stat src_st;
    if (fstat(src_fd, &src_st) < 0 || !S_ISDIR(src_st.st_mode) || src_st.st_dev != dir_st.st_dev) {
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("source state directory must be a non-symlink directory on the same filesystem mount", EXDEV, 1, 1, 0.0);
    }

    int qfd = connect_verified_qmp_socket(qmp_sock, &err_no, &err_ctx);
    if (qfd < 0) {
        close(src_fd);
        close(dirfd);
        return wrap_bch_err(err_ctx, err_no, 1, 1, 0.0);
    }

    struct KikkoQmpReader qr;
    memset(&qr, 0, sizeof(qr));
    qr.fd = qfd;
    char line[2048];

    /* 1. Negotiate QMP capabilities & inspect running state BEFORE pausing vCPUs */
    if (qmp_read_line(&qr, line, sizeof(line), 3000) < 0 || strstr(line, "\"QMP\"") == NULL) {
        close(qfd);
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("invalid or missing QEMU QMP greeting", EPROTO, 1, 1, 0.0);
    }
    if (qmp_exec_cmd(&qr, "{\"execute\":\"qmp_capabilities\"}\r\n", line, sizeof(line), 3000) < 0) {
        close(qfd);
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("QMP qmp_capabilities handshake failed", EPROTO, 1, 1, 0.0);
    }
    if (qmp_exec_cmd(&qr, "{\"execute\":\"query-status\"}\r\n", line, sizeof(line), 3000) < 0) {
        close(qfd);
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("QMP query-status failed", EPROTO, 1, 1, 0.0);
    }
    int was_running = qmp_status_is_running(line);

    /* 2. Signal-masked millisecond critical section: QMP `stop` (drains VirtIO queues)
     *    -> atomic CoW snapshot (`BCH_IOCTL_SUBVOLUME_CREATE` or `FICLONE` reflink) -> guaranteed QMP `cont`. */
    sigset_t block_set, old_set;
    sigemptyset(&block_set);
    sigaddset(&block_set, SIGINT);
    sigaddset(&block_set, SIGTERM);
    sigaddset(&block_set, SIGHUP);
    sigaddset(&block_set, SIGQUIT);
    (void)sigprocmask(SIG_BLOCK, &block_set, &old_set);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    if (was_running) {
        if (qmp_exec_cmd(&qr, "{\"execute\":\"stop\"}\r\n", line, sizeof(line), 10000) < 0) {
            /* Best-effort resume in case QEMU processed `stop` right as our read timed out */
            int recovered = (qmp_exec_cmd(&qr, "{\"execute\":\"cont\"}\r\n", line, sizeof(line), 2000) == 0);
            (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
            close(qfd);
            close(src_fd);
            close(dirfd);
            return wrap_bch_err("QMP stop failed before snapshot", EIO, 1, recovered, 0.0);
        }
    }

    int snap_err = 0;
    const char *snap_ctx = "live snapshot";
    int snap_rc = execute_snapshot_backend_at(dirfd, dst_name, src_fd, mode, read_only,
                                              backend, allow_live_copy, 1, &snap_err, &snap_ctx);

    int resumed_ok = 1;
    if (was_running) {
        resumed_ok = (qmp_exec_cmd(&qr, "{\"execute\":\"cont\"}\r\n", line, sizeof(line), 5000) == 0);
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    (void)sigprocmask(SIG_SETMASK, &old_set, NULL);

    close(qfd);
    close(src_fd);
    close(dirfd);

    double pause_ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 +
                      (double)(t1.tv_nsec - t0.tv_nsec) / 1000000.0;
    if (pause_ms < 0.0) pause_ms = 0.0;

    if (snap_rc < 0) {
        return wrap_bch_err(snap_ctx, snap_err, 1, resumed_ok, pause_ms);
    }
    if (!resumed_ok) {
        return wrap_bch_err("snapshot created, but QMP cont failed to resume VM", EIO, 1, 0, pause_ms);
    }

    JanetKV *out = janet_struct_begin(5);
    janet_struct_put(out, janet_ckeywordv("ok"),          janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("live"),        janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("was-running"), janet_wrap_boolean(was_running));
    janet_struct_put(out, janet_ckeywordv("resumed"),     janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("pause-ms"),    janet_wrap_number(pause_ms));
    return janet_wrap_struct(janet_struct_end(out));
}

/* (:ch-live-bch-snapshot ch-api-sock parent-dir dst-name src-path &opt {:mode int :read-only bool :require-root-parent bool :backend str :allow-live-copy bool})
 * -> {:ok true :live true :was-running bool :resumed true :pause-ms num}
 *  | {:ok false :errno int :live true :resumed bool :pause-ms num :error str} */
static Janet c_ch_live_bch_snapshot(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    const char *ch_sock    = janet_getcstring(argv, 0);
    const char *parent_dir = janet_getcstring(argv, 1);
    const char *dst_name   = janet_getcstring(argv, 2);
    const char *src_path   = janet_getcstring(argv, 3);
    Janet opts = (argc >= 5) ? argv[4] : janet_wrap_nil();

    if (!valid_subvol_leaf(dst_name) || src_path[0] == '\0') {
        return wrap_bch_err("invalid live snapshot destination or source path", EINVAL, 1, 1, 0.0);
    }

    uint16_t mode = 0750;
    Janet mode_v = opt_lookup_kw(opts, "mode");
    if (janet_checkint(mode_v)) {
        int32_t m = janet_unwrap_integer(mode_v);
        if (m < 0 || m > 07777) {
            return wrap_bch_err("invalid subvolume mode", EINVAL, 1, 1, 0.0);
        }
        mode = (uint16_t)m;
    }
    int read_only = janet_truthy(opt_lookup_kw(opts, "read-only"));
    Janet req_v = opt_lookup_kw(opts, "require-root-parent");
    int req_root = janet_checktype(req_v, JANET_NIL) ? 1 : janet_truthy(req_v);
    KikkoSnapBackend backend = parse_snap_backend_opt(opts);
    int allow_live_copy = janet_truthy(opt_lookup_kw(opts, "allow-live-copy"));

    if (backend == KIKKO_SNAP_COPY_FALLBACK && !allow_live_copy) {
        return wrap_bch_err(
            "live zero-copy VM checkpoints require bcachefs, XFS (reflink=1), or unencrypted/LUKS-backed ZFS (stop VM first for cold Ext4 or native-encrypted ZFS checkpoint)",
            EOPNOTSUPP, 1, 1, 0.0);
    }

    struct stat dir_st;
    int err_no = 0;
    const char *err_ctx = "parent check";
    int dirfd = open_verified_parent_dir(parent_dir, req_root, &dir_st, &err_no, &err_ctx);
    if (dirfd < 0) {
        return wrap_bch_err(err_ctx, err_no, 1, 1, 0.0);
    }

    struct stat dst_st;
    if (fstatat(dirfd, dst_name, &dst_st, AT_SYMLINK_NOFOLLOW) == 0) {
        close(dirfd);
        return wrap_bch_err("checkpoint path already exists", EEXIST, 1, 1, 0.0);
    }

    int src_fd = open(src_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (src_fd < 0) {
        int saved = errno;
        close(dirfd);
        return wrap_bch_err("open(src_path, O_DIRECTORY|O_NOFOLLOW)", saved, 1, 1, 0.0);
    }
    struct stat src_st;
    if (fstat(src_fd, &src_st) < 0 || !S_ISDIR(src_st.st_mode) || src_st.st_dev != dir_st.st_dev) {
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("source state directory must be a non-symlink directory on the same filesystem mount", EXDEV, 1, 1, 0.0);
    }

    const char *sock_leaf = NULL;
    int sdir_fd = open_verified_ctrl_sock_dir(ch_sock, &sock_leaf, &err_no, &err_ctx);
    if (sdir_fd < 0) {
        close(src_fd);
        close(dirfd);
        return wrap_bch_err(err_ctx, err_no, 1, 1, 0.0);
    }

    char resp[65536];
    int http_status = 0;
    static const char info_req[] =
        "GET /api/v1/vm.info HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\nConnection: close\r\n\r\n";
    if (ch_http_request(sdir_fd, sock_leaf, info_req, resp, sizeof(resp), &http_status, 3000) < 0 ||
        http_status != 200) {
        close(sdir_fd);
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("Cloud Hypervisor GET /api/v1/vm.info failed", EPROTO, 1, 1, 0.0);
    }
    int was_running = ch_info_is_running(resp);
    if (was_running < 0) {
        close(sdir_fd);
        close(src_fd);
        close(dirfd);
        return wrap_bch_err("Cloud Hypervisor vm.info response missing state field", EPROTO, 1, 1, 0.0);
    }

    /* Signal-masked critical section: HTTP PUT /api/v1/vm.pause -> atomic CoW snapshot -> vm.resume */
    sigset_t block_set, old_set;
    sigemptyset(&block_set);
    sigaddset(&block_set, SIGINT);
    sigaddset(&block_set, SIGTERM);
    sigaddset(&block_set, SIGHUP);
    sigaddset(&block_set, SIGQUIT);
    (void)sigprocmask(SIG_BLOCK, &block_set, &old_set);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    static const char pause_req[] =
        "PUT /api/v1/vm.pause HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    static const char resume_req[] =
        "PUT /api/v1/vm.resume HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

    if (was_running) {
        if (ch_http_request(sdir_fd, sock_leaf, pause_req, resp, sizeof(resp), &http_status, 10000) < 0 ||
            (http_status != 204 && http_status != 200)) {
            int recovered = (ch_http_request(sdir_fd, sock_leaf, resume_req, resp, sizeof(resp), &http_status, 2000) == 0 &&
                             (http_status == 204 || http_status == 200));
            (void)sigprocmask(SIG_SETMASK, &old_set, NULL);
            close(sdir_fd);
            close(src_fd);
            close(dirfd);
            return wrap_bch_err("Cloud Hypervisor vm.pause failed before snapshot", EIO, 1, recovered, 0.0);
        }
    }

    int snap_err = 0;
    const char *snap_ctx = "live snapshot";
    int snap_rc = execute_snapshot_backend_at(dirfd, dst_name, src_fd, mode, read_only,
                                              backend, allow_live_copy, 1, &snap_err, &snap_ctx);

    int resumed_ok = 1;
    if (was_running) {
        resumed_ok = (ch_http_request(sdir_fd, sock_leaf, resume_req, resp, sizeof(resp), &http_status, 5000) == 0 &&
                      (http_status == 204 || http_status == 200));
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    (void)sigprocmask(SIG_SETMASK, &old_set, NULL);

    close(sdir_fd);
    close(src_fd);
    close(dirfd);

    double pause_ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 +
                      (double)(t1.tv_nsec - t0.tv_nsec) / 1000000.0;
    if (pause_ms < 0.0) pause_ms = 0.0;

    if (snap_rc < 0) {
        return wrap_bch_err(snap_ctx, snap_err, 1, resumed_ok, pause_ms);
    }
    if (!resumed_ok) {
        return wrap_bch_err("snapshot created, but Cloud Hypervisor vm.resume failed to resume VM", EIO, 1, 0, pause_ms);
    }

    JanetKV *out = janet_struct_begin(5);
    janet_struct_put(out, janet_ckeywordv("ok"),          janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("live"),        janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("was-running"), janet_wrap_boolean(was_running));
    janet_struct_put(out, janet_ckeywordv("resumed"),     janet_wrap_boolean(1));
    janet_struct_put(out, janet_ckeywordv("pause-ms"),    janet_wrap_number(pause_ms));
    return janet_wrap_struct(janet_struct_end(out));
}

struct MockQmpCtx {
    int listen_fd;
    int saw_caps;
    int saw_status;
    int saw_stop;
    int saw_cont;
};

static void *mock_qmp_server_thread(void *arg) {
    struct MockQmpCtx *ctx = (struct MockQmpCtx *)arg;
    struct pollfd lpfd = {.fd = ctx->listen_fd, .events = POLLIN, .revents = 0};
    if (poll(&lpfd, 1, 2000) <= 0) return NULL;
    int cfd = accept(ctx->listen_fd, NULL, NULL);
    if (cfd < 0) return NULL;

    static const char greeting[] =
        "{\"QMP\":{\"version\":{\"qemu\":{\"micro\":0,\"minor\":2,\"major\":9}},\"capabilities\":[]}}\r\n";
    if (send_all_bytes(cfd, greeting, sizeof(greeting) - 1) < 0) {
        close(cfd);
        return NULL;
    }

    struct KikkoQmpReader r;
    memset(&r, 0, sizeof(r));
    r.fd = cfd;
    char line[512];
    for (int step = 0; step < 4; step++) {
        if (qmp_read_line(&r, line, sizeof(line), 2000) < 0) break;
        if (strstr(line, "\"qmp_capabilities\"") != NULL) {
            ctx->saw_caps = 1;
            (void)send_all_bytes(cfd, "{\"return\": {}}\r\n", 16);
        } else if (strstr(line, "\"query-status\"") != NULL) {
            ctx->saw_status = 1;
            (void)send_all_bytes(cfd, "{\"return\": {\"status\": \"running\", \"running\": true}}\r\n", 52);
        } else if (strstr(line, "\"stop\"") != NULL) {
            ctx->saw_stop = 1;
            /* Emit an asynchronous STOP event before return to exercise QMP event skipping */
            static const char stop_ev_and_ret[] =
                "{\"event\": \"STOP\", \"timestamp\": {\"seconds\": 1, \"microseconds\": 0}}\r\n"
                "{\"return\": {}}\r\n";
            (void)send_all_bytes(cfd, stop_ev_and_ret, sizeof(stop_ev_and_ret) - 1);
        } else if (strstr(line, "\"cont\"") != NULL) {
            ctx->saw_cont = 1;
            static const char cont_ev_and_ret[] =
                "{\"event\": \"RESUME\", \"timestamp\": {\"seconds\": 1, \"microseconds\": 500}}\r\n"
                "{\"return\": {}}\r\n";
            (void)send_all_bytes(cfd, cont_ev_and_ret, sizeof(cont_ev_and_ret) - 1);
            break;
        }
    }
    close(cfd);
    return NULL;
}

struct MockChCtx {
    int listen_fd;
    int saw_info;
    int saw_pause;
    int saw_resume;
};

static void *mock_ch_server_thread(void *arg) {
    struct MockChCtx *ctx = (struct MockChCtx *)arg;
    for (int step = 0; step < 3; step++) {
        struct pollfd lpfd = {.fd = ctx->listen_fd, .events = POLLIN, .revents = 0};
        if (poll(&lpfd, 1, 2000) <= 0) break;
        int cfd = accept(ctx->listen_fd, NULL, NULL);
        if (cfd < 0) break;
        char req[1024];
        memset(req, 0, sizeof(req));
        struct pollfd cpfd = {.fd = cfd, .events = POLLIN, .revents = 0};
        if (poll(&cpfd, 1, 1000) > 0) {
            ssize_t n = recv(cfd, req, sizeof(req) - 1, 0);
            if (n > 0) {
                req[n] = '\0';
                if (strstr(req, "GET /api/v1/vm.info ") != NULL) {
                    ctx->saw_info = 1;
                    static const char info_resp[] =
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n"
                        "{\"state\":\"Running\",\"ok\":1}\n";
                    (void)send_all_bytes(cfd, info_resp, sizeof(info_resp) - 1);
                } else if (strstr(req, "PUT /api/v1/vm.pause ") != NULL) {
                    ctx->saw_pause = 1;
                    static const char pause_resp[] = "HTTP/1.1 204 No Content\r\n\r\n";
                    (void)send_all_bytes(cfd, pause_resp, sizeof(pause_resp) - 1);
                } else if (strstr(req, "PUT /api/v1/vm.resume ") != NULL) {
                    ctx->saw_resume = 1;
                    static const char resume_resp[] = "HTTP/1.1 204 No Content\r\n\r\n";
                    (void)send_all_bytes(cfd, resume_resp, sizeof(resume_resp) - 1);
                }
            }
        }
        close(cfd);
    }
    return NULL;
}

static int qmp_and_bch_self_test(void) {
    if (!qmp_status_is_running("{\"return\": {\"status\": \"running\", \"running\": true}}")) return 0;
    if (qmp_status_is_running("{\"return\": {\"status\": \"paused\", \"running\": false}}")) return 0;
    if (!ch_info_is_running("HTTP/1.1 200 OK\r\n\r\n{\"config\":{},\"state\":\"Running\"}")) return 0;
    if (ch_info_is_running("HTTP/1.1 200 OK\r\n\r\n{\"config\":{},\"state\":\"Paused\"}")) return 0;

    /* 1. Reject path-traversal / slash leaf names before any syscall */
    Janet bad_args[2] = {janet_cstringv("/tmp"), janet_cstringv("../evil")};
    Janet bad_res = c_bch_subvol_create(2, bad_args);
    if (!janet_checktype(bad_res, JANET_STRUCT) ||
        janet_truthy(janet_struct_get(janet_unwrap_struct(bad_res), janet_ckeywordv("ok")))) {
        return 0;
    }
    Janet slash_args[2] = {janet_cstringv("/tmp"), janet_cstringv("a/b")};
    Janet slash_res = c_bch_subvol_destroy(2, slash_args);
    if (!janet_checktype(slash_res, JANET_STRUCT) ||
        janet_truthy(janet_struct_get(janet_unwrap_struct(slash_res), janet_ckeywordv("ok")))) {
        return 0;
    }

    /* 2. Full QMP capabilities -> query-status -> async STOP event -> ioctl -> guaranteed RESUME cont test */
    char dir_tmpl[] = "/tmp/kikko-qmp-test.XXXXXX";
    if (mkdtemp(dir_tmpl) == NULL) return 0;

    char ckpt_dir[96], src_dir[96], sock_path[96];
    snprintf(ckpt_dir, sizeof(ckpt_dir), "%s/ckpts", dir_tmpl);
    snprintf(src_dir, sizeof(src_dir), "%s/vm-ux", dir_tmpl);
    snprintf(sock_path, sizeof(sock_path), "%s/qmp.sock", dir_tmpl);

    if (mkdir(ckpt_dir, 0700) < 0 || mkdir(src_dir, 0700) < 0) {
        rmdir(ckpt_dir);
        rmdir(src_dir);
        rmdir(dir_tmpl);
        return 0;
    }

    int lfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (lfd < 0) {
        rmdir(ckpt_dir);
        rmdir(src_dir);
        rmdir(dir_tmpl);
        return 0;
    }
    struct sockaddr_un saddr;
    memset(&saddr, 0, sizeof(saddr));
    saddr.sun_family = AF_UNIX;
    snprintf(saddr.sun_path, sizeof(saddr.sun_path), "%s", sock_path);
    if (bind(lfd, (const struct sockaddr *)&saddr, sizeof(saddr)) < 0 || listen(lfd, 1) < 0) {
        close(lfd);
        unlink(sock_path);
        rmdir(ckpt_dir);
        rmdir(src_dir);
        rmdir(dir_tmpl);
        return 0;
    }

    struct MockQmpCtx mctx = {.listen_fd = lfd, .saw_caps = 0, .saw_status = 0, .saw_stop = 0, .saw_cont = 0};
    pthread_t tid;
    if (pthread_create(&tid, NULL, mock_qmp_server_thread, &mctx) != 0) {
        close(lfd);
        unlink(sock_path);
        rmdir(ckpt_dir);
        rmdir(src_dir);
        rmdir(dir_tmpl);
        return 0;
    }

    JanetKV *opts_kv = janet_struct_begin(1);
    janet_struct_put(opts_kv, janet_ckeywordv("require-root-parent"), janet_wrap_boolean(0));
    Janet opts_v = janet_wrap_struct(janet_struct_end(opts_kv));

    Janet qargs[5] = {
        janet_cstringv(sock_path),
        janet_cstringv(ckpt_dir),
        janet_cstringv("ux--activated"),
        janet_cstringv(src_dir),
        opts_v
    };
    Janet qres = c_qmp_live_bch_snapshot(5, qargs);
    pthread_join(tid, NULL);
    close(lfd);
    unlink(sock_path);
    /* Clean up if `/tmp` actually happens to be bcachefs and created `ux--activated`! */
    char maybe_dst[160];
    snprintf(maybe_dst, sizeof(maybe_dst), "%s/ux--activated", ckpt_dir);
    if (access(maybe_dst, F_OK) == 0) {
        Janet dargs[3] = {janet_cstringv(ckpt_dir), janet_cstringv("ux--activated"), opts_v};
        (void)c_bch_subvol_destroy(3, dargs);
        (void)rmdir(maybe_dst);
    }
    rmdir(ckpt_dir);
    rmdir(src_dir);
    rmdir(dir_tmpl);

    if (!janet_checktype(qres, JANET_STRUCT)) return 0;
    const JanetKV *qst = janet_unwrap_struct(qres);
    int resumed = janet_truthy(janet_struct_get(qst, janet_ckeywordv("resumed")));
    Janet pms = janet_struct_get(qst, janet_ckeywordv("pause-ms"));
    if (!(mctx.saw_caps && mctx.saw_status && mctx.saw_stop && mctx.saw_cont &&
          resumed && janet_checktype(pms, JANET_NUMBER) && janet_unwrap_number(pms) >= 0.0)) {
        return 0;
    }

    /* 3. Cloud Hypervisor HTTP/1.1 vm.info -> vm.pause (204) -> ioctl -> guaranteed vm.resume (204) test */
    char ch_tmpl[] = "/tmp/kikko-ch-test.XXXXXX";
    if (mkdtemp(ch_tmpl) == NULL) return 0;
    char ch_ckpt[96], ch_src[96], ch_sock[96];
    snprintf(ch_ckpt, sizeof(ch_ckpt), "%s/ckpts", ch_tmpl);
    snprintf(ch_src, sizeof(ch_src), "%s/app-firefox", ch_tmpl);
    snprintf(ch_sock, sizeof(ch_sock), "%s/ch-api.sock", ch_tmpl);
    if (mkdir(ch_ckpt, 0700) < 0 || mkdir(ch_src, 0700) < 0) {
        rmdir(ch_ckpt);
        rmdir(ch_src);
        rmdir(ch_tmpl);
        return 0;
    }
    int clfd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (clfd < 0) {
        rmdir(ch_ckpt);
        rmdir(ch_src);
        rmdir(ch_tmpl);
        return 0;
    }
    struct sockaddr_un caddr;
    memset(&caddr, 0, sizeof(caddr));
    caddr.sun_family = AF_UNIX;
    snprintf(caddr.sun_path, sizeof(caddr.sun_path), "%s", ch_sock);
    if (bind(clfd, (const struct sockaddr *)&caddr, sizeof(caddr)) < 0 || listen(clfd, 4) < 0) {
        close(clfd);
        unlink(ch_sock);
        rmdir(ch_ckpt);
        rmdir(ch_src);
        rmdir(ch_tmpl);
        return 0;
    }
    struct MockChCtx ch_ctx = {.listen_fd = clfd, .saw_info = 0, .saw_pause = 0, .saw_resume = 0};
    pthread_t ch_tid;
    if (pthread_create(&ch_tid, NULL, mock_ch_server_thread, &ch_ctx) != 0) {
        close(clfd);
        unlink(ch_sock);
        rmdir(ch_ckpt);
        rmdir(ch_src);
        rmdir(ch_tmpl);
        return 0;
    }
    Janet cargs[5] = {
        janet_cstringv(ch_sock),
        janet_cstringv(ch_ckpt),
        janet_cstringv("app-firefox--clean"),
        janet_cstringv(ch_src),
        opts_v
    };
    Janet cres = c_ch_live_bch_snapshot(5, cargs);
    pthread_join(ch_tid, NULL);
    close(clfd);
    unlink(ch_sock);
    char maybe_ch_dst[160];
    snprintf(maybe_ch_dst, sizeof(maybe_ch_dst), "%s/app-firefox--clean", ch_ckpt);
    if (access(maybe_ch_dst, F_OK) == 0) {
        Janet dargs[3] = {janet_cstringv(ch_ckpt), janet_cstringv("app-firefox--clean"), opts_v};
        (void)c_bch_subvol_destroy(3, dargs);
        (void)rmdir(maybe_ch_dst);
    }
    rmdir(ch_ckpt);
    rmdir(ch_src);
    rmdir(ch_tmpl);

    if (!janet_checktype(cres, JANET_STRUCT)) return 0;
    const JanetKV *cst = janet_unwrap_struct(cres);
    int ch_resumed = janet_truthy(janet_struct_get(cst, janet_ckeywordv("resumed")));
    Janet ch_pms = janet_struct_get(cst, janet_ckeywordv("pause-ms"));
    if (!(ch_ctx.saw_info && ch_ctx.saw_pause && ch_ctx.saw_resume &&
          ch_resumed && janet_checktype(ch_pms, JANET_NUMBER) && janet_unwrap_number(ch_pms) >= 0.0)) {
        return 0;
    }

    /* 4. Multi-backend FICLONE/sparse-copy snapshot + recursive directory removal self-test */
    char cp_tmpl[] = "/tmp/kikko-cp-test.XXXXXX";
    if (mkdtemp(cp_tmpl) == NULL) return 0;
    char cp_ckpt[128], cp_src[128], cp_img[160], cp_lnk[160], cp_fifo[160], cp_cloned_img[192];
    snprintf(cp_ckpt, sizeof(cp_ckpt), "%s/ckpts", cp_tmpl);
    snprintf(cp_src, sizeof(cp_src), "%s/vm-ext4", cp_tmpl);
    snprintf(cp_img, sizeof(cp_img), "%s/vm-ext4/disk.raw", cp_tmpl);
    snprintf(cp_lnk, sizeof(cp_lnk), "%s/vm-ext4/current", cp_tmpl);
    snprintf(cp_fifo, sizeof(cp_fifo), "%s/vm-ext4/untrusted.fifo", cp_tmpl);
    snprintf(cp_cloned_img, sizeof(cp_cloned_img), "%s/ckpts/ext4--snap/disk.raw", cp_tmpl);

    if (mkdir(cp_ckpt, 0700) < 0 || mkdir(cp_src, 0700) < 0) {
        rmdir(cp_ckpt);
        rmdir(cp_src);
        rmdir(cp_tmpl);
        return 0;
    }
    int img_fd = open(cp_img, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (img_fd < 0 || ftruncate(img_fd, 131072) < 0 ||
        pwrite(img_fd, "KIKKO-SPARSE", 12, 65536) != 12 ||
        symlink("disk.raw", cp_lnk) < 0 ||
        mkfifo(cp_fifo, 0600) < 0) {
        if (img_fd >= 0) close(img_fd);
        unlink(cp_fifo);
        unlink(cp_lnk);
        unlink(cp_img);
        rmdir(cp_ckpt);
        rmdir(cp_src);
        rmdir(cp_tmpl);
        return 0;
    }
    close(img_fd);

    /* 4a. Live `copy-fallback` without `:allow-live-copy` must fail fast with EOPNOTSUPP */
    JanetKV *deny_kv = janet_struct_begin(2);
    janet_struct_put(deny_kv, janet_ckeywordv("require-root-parent"), janet_wrap_boolean(0));
    janet_struct_put(deny_kv, janet_ckeywordv("backend"), janet_cstringv("copy-fallback"));
    Janet deny_opts = janet_wrap_struct(janet_struct_end(deny_kv));
    Janet deny_args[5] = {
        janet_cstringv("/tmp/nonexistent-qmp.sock"),
        janet_cstringv(cp_ckpt),
        janet_cstringv("ext4--snap"),
        janet_cstringv(cp_src),
        deny_opts
    };
    Janet deny_res = c_qmp_live_bch_snapshot(5, deny_args);
    if (!janet_checktype(deny_res, JANET_STRUCT) ||
        janet_truthy(janet_struct_get(janet_unwrap_struct(deny_res), janet_ckeywordv("ok")))) {
        unlink(cp_fifo);
        unlink(cp_lnk);
        unlink(cp_img);
        rmdir(cp_ckpt);
        rmdir(cp_src);
        rmdir(cp_tmpl);
        return 0;
    }

    /* 4b. Cold `copy-fallback` read-only snapshot (`c_bch_subvol_create`) + FIFO skip + sparse verify + `c_bch_subvol_destroy` */
    JanetKV *cp_kv = janet_struct_begin(4);
    janet_struct_put(cp_kv, janet_ckeywordv("require-root-parent"), janet_wrap_boolean(0));
    janet_struct_put(cp_kv, janet_ckeywordv("backend"), janet_cstringv("copy-fallback"));
    janet_struct_put(cp_kv, janet_ckeywordv("src-path"), janet_cstringv(cp_src));
    janet_struct_put(cp_kv, janet_ckeywordv("read-only"), janet_wrap_boolean(1));
    Janet cp_opts = janet_wrap_struct(janet_struct_end(cp_kv));
    Janet cp_create_args[3] = {janet_cstringv(cp_ckpt), janet_cstringv("ext4--snap"), cp_opts};
    Janet cp_cres = c_bch_subvol_create(3, cp_create_args);

    int cp_ok = (janet_checktype(cp_cres, JANET_STRUCT) &&
                 janet_truthy(janet_struct_get(janet_unwrap_struct(cp_cres), janet_ckeywordv("ok"))));
    if (cp_ok) {
        char verify_buf[12];
        memset(verify_buf, 0, sizeof(verify_buf));
        int vfd = open(cp_cloned_img, O_RDONLY | O_CLOEXEC);
        if (vfd < 0 || pread(vfd, verify_buf, 12, 65536) != 12 ||
            memcmp(verify_buf, "KIKKO-SPARSE", 12) != 0) {
            cp_ok = 0;
        }
        if (vfd >= 0) close(vfd);

        Janet cp_destroy_args[3] = {janet_cstringv(cp_ckpt), janet_cstringv("ext4--snap"), deny_opts};
        Janet cp_dres = c_bch_subvol_destroy(3, cp_destroy_args);
        if (!janet_checktype(cp_dres, JANET_STRUCT) ||
            !janet_truthy(janet_struct_get(janet_unwrap_struct(cp_dres), janet_ckeywordv("ok"))) ||
            access(cp_cloned_img, F_OK) == 0) {
            cp_ok = 0;
        }
    }

    /* 4c. Writable checkpoint -> mutate live image -> `c_bch_subvol_rollback` restores original image
     *     while preserving the checkpoint and rejecting invalid/missing checkpoints safely */
    if (cp_ok) {
        JanetKV *rw_kv = janet_struct_begin(4);
        janet_struct_put(rw_kv, janet_ckeywordv("require-root-parent"), janet_wrap_boolean(0));
        janet_struct_put(rw_kv, janet_ckeywordv("backend"), janet_cstringv("copy-fallback"));
        janet_struct_put(rw_kv, janet_ckeywordv("src-path"), janet_cstringv(cp_src));
        janet_struct_put(rw_kv, janet_ckeywordv("read-only"), janet_wrap_boolean(0));
        Janet rw_opts = janet_wrap_struct(janet_struct_end(rw_kv));
        Janet rw_create_args[3] = {janet_cstringv(cp_ckpt), janet_cstringv("ext4--rw"), rw_opts};
        Janet rw_cres = c_bch_subvol_create(3, rw_create_args);
        if (!janet_checktype(rw_cres, JANET_STRUCT) ||
            !janet_truthy(janet_struct_get(janet_unwrap_struct(rw_cres), janet_ckeywordv("ok")))) {
            cp_ok = 0;
        }

        if (cp_ok) {
            int mfd = open(cp_img, O_WRONLY | O_CLOEXEC);
            if (mfd < 0 || pwrite(mfd, "MUTATED-DATA", 12, 65536) != 12) {
                cp_ok = 0;
            }
            if (mfd >= 0) close(mfd);
        }

        if (cp_ok) {
            /* Missing checkpoint must fail closed without touching mutated live image */
            Janet miss_args[5] = {
                janet_cstringv(cp_tmpl), janet_cstringv(cp_ckpt),
                janet_cstringv("vm-ext4"), janet_cstringv("ext4--missing"), deny_opts
            };
            Janet miss_res = c_bch_subvol_rollback(5, miss_args);
            char still_buf[12];
            memset(still_buf, 0, sizeof(still_buf));
            int sfd = open(cp_img, O_RDONLY | O_CLOEXEC);
            if (!janet_checktype(miss_res, JANET_STRUCT) ||
                janet_truthy(janet_struct_get(janet_unwrap_struct(miss_res), janet_ckeywordv("ok"))) ||
                sfd < 0 || pread(sfd, still_buf, 12, 65536) != 12 ||
                memcmp(still_buf, "MUTATED-DATA", 12) != 0) {
                cp_ok = 0;
            }
            if (sfd >= 0) close(sfd);
        }

        if (cp_ok) {
            /* Path traversal in target or checkpoint leaf must fail closed */
            Janet bad_args[5] = {
                janet_cstringv(cp_tmpl), janet_cstringv(cp_ckpt),
                janet_cstringv("../vm-ext4"), janet_cstringv("ext4--rw"), deny_opts
            };
            Janet bad_ckpt_args[5] = {
                janet_cstringv(cp_tmpl), janet_cstringv(cp_ckpt),
                janet_cstringv("vm-ext4"), janet_cstringv("../ext4--rw"), deny_opts
            };
            Janet bad_res = c_bch_subvol_rollback(5, bad_args);
            Janet bad_ckpt_res = c_bch_subvol_rollback(5, bad_ckpt_args);
            if (!janet_checktype(bad_res, JANET_STRUCT) ||
                janet_truthy(janet_struct_get(janet_unwrap_struct(bad_res), janet_ckeywordv("ok"))) ||
                !janet_checktype(bad_ckpt_res, JANET_STRUCT) ||
                janet_truthy(janet_struct_get(janet_unwrap_struct(bad_ckpt_res), janet_ckeywordv("ok")))) {
                cp_ok = 0;
            }
        }

        if (cp_ok) {
            Janet rb_args[5] = {
                janet_cstringv(cp_tmpl), janet_cstringv(cp_ckpt),
                janet_cstringv("vm-ext4"), janet_cstringv("ext4--rw"), deny_opts
            };
            Janet rb_res = c_bch_subvol_rollback(5, rb_args);
            if (!janet_checktype(rb_res, JANET_STRUCT) ||
                !janet_truthy(janet_struct_get(janet_unwrap_struct(rb_res), janet_ckeywordv("ok")))) {
                cp_ok = 0;
            }
        }

        if (cp_ok) {
            char rb_buf[12];
            memset(rb_buf, 0, sizeof(rb_buf));
            int rfd = open(cp_img, O_RDWR | O_CLOEXEC);
            if (rfd < 0 || pread(rfd, rb_buf, 12, 65536) != 12 ||
                memcmp(rb_buf, "KIKKO-SPARSE", 12) != 0) {
                cp_ok = 0;
            }
            if (rfd >= 0) close(rfd);

            char rw_ckpt_img[160];
            snprintf(rw_ckpt_img, sizeof(rw_ckpt_img), "%s/ckpts/ext4--rw/disk.raw", cp_tmpl);
            if (access(rw_ckpt_img, F_OK) != 0) {
                cp_ok = 0;
            }
        }

        Janet rw_destroy_args[3] = {janet_cstringv(cp_ckpt), janet_cstringv("ext4--rw"), deny_opts};
        (void)c_bch_subvol_destroy(3, rw_destroy_args);
    }

    unlink(cp_fifo);
    unlink(cp_lnk);
    unlink(cp_img);
    rmdir(cp_ckpt);
    rmdir(cp_src);
    rmdir(cp_tmpl);
    return cp_ok;
}

static volatile sig_atomic_t g_secret_interrupted = 0;

static void on_secret_sig(int sig) {
    (void)sig;
    g_secret_interrupted = 1;
}

/* (:read-secret-line) -> string | nil (signal-safe TTY echo-off passphrase reader) */
static Janet c_read_secret_line(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    struct termios old_tio;
    int is_tty = (tcgetattr(STDIN_FILENO, &old_tio) == 0);
    struct sigaction old_int, old_term, sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_secret_sig;
    sigemptyset(&sa.sa_mask);
    g_secret_interrupted = 0;
    if (is_tty) {
        struct termios noecho = old_tio;
        noecho.c_lflag &= (tcflag_t)~ECHO;
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &noecho);
        (void)sigaction(SIGINT, &sa, &old_int);
        (void)sigaction(SIGTERM, &sa, &old_term);
    }
    char buf[1024];
    size_t len = 0;
    int ok = 1;
    while (len + 1 < sizeof(buf)) {
        char ch = 0;
        ssize_t n = read(STDIN_FILENO, &ch, 1);
        if (n < 0) {
            if (errno == EINTR && !g_secret_interrupted) continue;
            ok = 0;
            break;
        }
        if (n == 0) break;
        if (ch == '\n') break;
        if (ch != '\r') buf[len++] = ch;
    }
    if (is_tty) {
        (void)tcsetattr(STDIN_FILENO, TCSANOW, &old_tio);
        (void)sigaction(SIGINT, &old_int, NULL);
        (void)sigaction(SIGTERM, &old_term, NULL);
        if (write(STDERR_FILENO, "\n", 1) < 0) { /* best-effort */ }
    }
    if (!ok || g_secret_interrupted) {
        volatile unsigned char *vp = (volatile unsigned char *)buf;
        for (size_t i = 0; i < sizeof(buf); i++) vp[i] = 0;
        return janet_wrap_nil();
    }
    Janet res = janet_stringv((const uint8_t *)buf, (int32_t)len);
    {
        volatile unsigned char *vp = (volatile unsigned char *)buf;
        for (size_t i = 0; i < sizeof(buf); i++) vp[i] = 0;
    }
    return res;
}

/* (:flock-lock path &opt require-root?) -> int fd | nil */
static Janet c_flock_open_lock(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path = janet_getcstring(argv, 0);
    int req_root = (argc >= 2) ? janet_truthy(argv[1]) : 1;
    int fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return janet_wrap_nil();
    struct stat st;
    if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) ||
        (req_root ? (st.st_uid != 0) : (st.st_uid != geteuid())) ||
        (st.st_mode & 0077) != 0) {
        close(fd);
        return janet_wrap_nil();
    }
    while (flock(fd, LOCK_EX) < 0) {
        if (errno == EINTR) continue;
        close(fd);
        return janet_wrap_nil();
    }
    return janet_wrap_integer(fd);
}

/* (:flock-unlock fd) -> boolean */
static Janet c_flock_unlock_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int32_t fd = janet_getinteger(argv, 0);
    if (fd < 0) return janet_wrap_boolean(0);
    (void)flock((int)fd, LOCK_UN);
    int rc = close((int)fd);
    return janet_wrap_boolean(rc == 0);
}

/* (:self-test-sys) -> boolean */
static Janet c_self_test_sys(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);

    Janet root_arg = janet_cstringv("/");
    Janet bs = c_statvfs_bsize(1, &root_arg);
    if (!janet_checktype(bs, JANET_NUMBER) || janet_unwrap_number(bs) <= 0.0) {
        return janet_wrap_boolean(0);
    }

    Janet mf = c_mount_flags(1, &root_arg);
    if (!janet_checktype(mf, JANET_STRUCT) ||
        !janet_checktype(janet_struct_get(janet_unwrap_struct(mf), janet_ckeywordv("noexec")), JANET_BOOLEAN) ||
        !janet_checktype(janet_struct_get(janet_unwrap_struct(mf), janet_ckeywordv("nosuid")), JANET_BOOLEAN) ||
        !janet_checktype(janet_struct_get(janet_unwrap_struct(mf), janet_ckeywordv("nodev")),  JANET_BOOLEAN)) {
        return janet_wrap_boolean(0);
    }

    Janet st = c_file_stat(1, &root_arg);
    if (!janet_checktype(st, JANET_STRUCT)) {
        return janet_wrap_boolean(0);
    }
    Janet dtype = janet_struct_get(janet_unwrap_struct(st), janet_ckeywordv("type"));
    if (!janet_equals(dtype, janet_ckeywordv("directory"))) {
        return janet_wrap_boolean(0);
    }

    /* Test pread(2) at offsets 0 and 4096 AND verify c_read_root_file rejects mode 0666 */
    char tmpl[] = "/tmp/kikko-sys-cli-test.XXXXXX";
    int fd = mkstemp(tmpl);
    if (fd < 0) return janet_wrap_boolean(0);

    /* Exercise flock acquire/release on mode 0600 file before widening perms to 0666 */
    Janet lock_args[2] = {janet_cstringv(tmpl), janet_wrap_boolean(0)};
    Janet lfd_v = c_flock_open_lock(2, lock_args);
    int flock_ok = 0;
    if (janet_checktype(lfd_v, JANET_NUMBER)) {
        Janet unl = c_flock_unlock_close(1, &lfd_v);
        flock_ok = janet_truthy(unl);
    }
    if (!flock_ok) {
        unlink(tmpl);
        close(fd);
        return janet_wrap_boolean(0);
    }

    uint8_t page[4104];
    memset(page, 0xA5, sizeof(page));
    memcpy(page, "LUKS\xba\xbe", 6);
    memcpy(page + 4096, "{\"ok\":1}", 8);

    size_t written = 0;
    while (written < sizeof(page)) {
        ssize_t w = write(fd, page + written, sizeof(page) - written);
        if (w < 0) {
            if (errno == EINTR) continue;
            unlink(tmpl);
            close(fd);
            return janet_wrap_boolean(0);
        }
        written += (size_t)w;
    }

    /* Make group/world-writable (0666) so c_read_root_file MUST reject even if uid == 0 */
    if (fchmod(fd, 0666) < 0) {
        unlink(tmpl);
        close(fd);
        return janet_wrap_boolean(0);
    }

    Janet path_v = janet_cstringv(tmpl);
    Janet pread_args0[3] = {path_v, janet_wrap_number(0.0), janet_wrap_integer(6)};
    Janet pread_args1[3] = {path_v, janet_wrap_number(4096.0), janet_wrap_integer(8)};
    Janet p0 = c_pread_bytes(3, pread_args0);
    Janet p1 = c_pread_bytes(3, pread_args1);
    Janet untrusted = c_read_root_file(1, &path_v);

    unlink(tmpl);
    close(fd);

    if (!janet_checktype(p0, JANET_STRING) || !janet_checktype(p1, JANET_STRING)) {
        return janet_wrap_boolean(0);
    }
    const uint8_t *s0 = janet_unwrap_string(p0);
    const uint8_t *s1 = janet_unwrap_string(p1);
    int ok = (janet_string_length(s0) == 6 &&
              memcmp(s0, "LUKS\xba\xbe", 6) == 0 &&
              janet_string_length(s1) == 8 &&
              memcmp(s1, "{\"ok\":1}", 8) == 0 &&
              janet_checktype(untrusted, JANET_NIL) &&
              nl_transport_self_test() == 1 &&
              qmp_and_bch_self_test() == 1);
    return janet_wrap_boolean(ok);
}

typedef enum {
    TOOL_KIKKO_CTL = 0,
    TOOL_KIKKO_DOCTOR = 1,
    TOOL_ZELLIJ_SEND_KEYS = 2
} KikkoCliTool;

static KikkoCliTool classify_tool(const char *prog_base) {
    if (strcmp(prog_base, "zellij-send-keys") == 0) {
        return TOOL_ZELLIJ_SEND_KEYS;
    }
    if (strcmp(prog_base, "kikko-doctor") == 0 ||
        strcmp(prog_base, "alignment-validator") == 0) {
        return TOOL_KIKKO_DOCTOR;
    }
    return TOOL_KIKKO_CTL;
}

static int load_embedded_json_module(JanetTable *core_env) {
    JanetTable *json_env = janet_table(32);
    json_env->proto = core_env;
    janet_gcroot(janet_wrap_table(json_env));

    Janet eval_out = janet_wrap_nil();
    int err = janet_dostring(json_env, (const char *)kikko_json_janet_src,
                             "scripts/lib/json.janet", &eval_out);
    if (err != 0) {
        janet_gcunroot(janet_wrap_table(json_env));
        return -1;
    }

    Janet decode_fn = janet_wrap_nil();
    Janet encode_fn = janet_wrap_nil();
    janet_resolve(json_env, janet_csymbol("decode"), &decode_fn);
    janet_resolve(json_env, janet_csymbol("encode"), &encode_fn);

    JanetKV *mod_st = janet_struct_begin(2);
    janet_struct_put(mod_st, janet_ckeywordv("decode"), decode_fn);
    janet_struct_put(mod_st, janet_ckeywordv("encode"), encode_fn);
    janet_table_put(core_env, janet_ckeywordv("kikko-json"),
                    janet_wrap_struct(janet_struct_end(mod_st)));

    janet_gcunroot(janet_wrap_table(json_env));
    return 0;
}

static int run_self_test_all(JanetTable *core_env, const char *self_exe) {
    struct {
        const char *name;
        const unsigned char *src;
        Janet fn;
    } suites[3] = {
        {"kikko-ctl.janet",        kikko_ctl_janet_src,              janet_wrap_nil()},
        {"kikko-doctor.janet",     kikko_doctor_janet_src,           janet_wrap_nil()},
        {"zellij-send-keys.janet", kikko_zellij_send_keys_janet_src, janet_wrap_nil()}
    };

    JanetTable *runner_env = janet_table(32);
    runner_env->proto = core_env;
    janet_gcroot(janet_wrap_table(runner_env));

    for (size_t i = 0; i < 3; i++) {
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
            fprintf(stderr, "kikko-sys-cli: missing self-test in %s\n", suites[i].name);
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

    static const char harness_src[] =
        "(defn run-all []\n"
        "  (assert (((dyn :kikko-cli-sys) :self-test-sys)) \"C substrate self-test failed\")\n"
        "  ((dyn :suite-0))\n"
        "  ((dyn :suite-1))\n"
        "  ((dyn :suite-2))\n"
        "  (def proc (os/spawn [(dyn :self-exe) \"--ping\"] :p {:out :pipe}))\n"
        "  (def out (:read (get proc :out) :all))\n"
        "  (:close (get proc :out))\n"
        "  (def rc (os/proc-wait proc))\n"
        "  (assert (and (= rc 0) (= (string out) \"pong\\n\")) \"ev loop os/spawn --ping failed\")\n"
        "  (print \"kikko-sys-cli --self-test-all ok\")\n"
        "  0)\n";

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

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    /* Fast hermetic C probe for `ev` subprocess self-test (< 20 us, zero VM init) */
    if (argc == 2 && strcmp(argv[1], "--ping") == 0) {
        static const char pong[] = "pong\n";
        ssize_t w = write(STDOUT_FILENO, pong, sizeof(pong) - 1);
        return (w == (ssize_t)(sizeof(pong) - 1)) ? 0 : 1;
    }

    const char *orig_argv0 = (argc > 0 && argv[0] != NULL) ? argv[0] : "kikko-ctl";
    const char *orig_base = path_basename(orig_argv0);
    const char *effective_argv0 = orig_argv0;
    int arg_start = 1;

    if (strcmp(orig_base, "kikko-sys-cli") == 0 && argc >= 2 && strncmp(argv[1], "--multicall=", 12) == 0) {
        effective_argv0 = argv[1] + 12;
        arg_start = 2;
    }

    const char *prog_base = path_basename(effective_argv0);

    janet_init();
    JanetTable *core_env = janet_core_env(NULL);
    janet_gcroot(janet_wrap_table(core_env));

    JanetTable *sys_tbl = janet_table(16);
    janet_table_put(sys_tbl, janet_ckeywordv("euid"),                   janet_wrap_cfunction(c_euid));
    janet_table_put(sys_tbl, janet_ckeywordv("file-stat"),              janet_wrap_cfunction(c_file_stat));
    janet_table_put(sys_tbl, janet_ckeywordv("read-root-file"),         janet_wrap_cfunction(c_read_root_file));
    janet_table_put(sys_tbl, janet_ckeywordv("statvfs-bsize"),          janet_wrap_cfunction(c_statvfs_bsize));
    janet_table_put(sys_tbl, janet_ckeywordv("mount-flags"),            janet_wrap_cfunction(c_mount_flags));
    janet_table_put(sys_tbl, janet_ckeywordv("remount-tmp-exec"),       janet_wrap_cfunction(c_remount_tmp_exec));
    janet_table_put(sys_tbl, janet_ckeywordv("blk-geometry"),           janet_wrap_cfunction(c_blk_geometry));
    janet_table_put(sys_tbl, janet_ckeywordv("pread-bytes"),            janet_wrap_cfunction(c_pread_bytes));
    janet_table_put(sys_tbl, janet_ckeywordv("little-endian?"),         janet_wrap_cfunction(c_little_endian));
    janet_table_put(sys_tbl, janet_ckeywordv("errno-string"),           janet_wrap_cfunction(c_errno_string));
    janet_table_put(sys_tbl, janet_ckeywordv("netlink-netfilter-txrx"), janet_wrap_cfunction(c_netlink_netfilter_txrx));
    janet_table_put(sys_tbl, janet_ckeywordv("bch-subvol-create"),      janet_wrap_cfunction(c_bch_subvol_create));
    janet_table_put(sys_tbl, janet_ckeywordv("bch-subvol-destroy"),     janet_wrap_cfunction(c_bch_subvol_destroy));
    janet_table_put(sys_tbl, janet_ckeywordv("bch-subvol-rollback"),    janet_wrap_cfunction(c_bch_subvol_rollback));
    janet_table_put(sys_tbl, janet_ckeywordv("qmp-live-bch-snapshot"),  janet_wrap_cfunction(c_qmp_live_bch_snapshot));
    janet_table_put(sys_tbl, janet_ckeywordv("ch-live-bch-snapshot"),   janet_wrap_cfunction(c_ch_live_bch_snapshot));
    janet_table_put(sys_tbl, janet_ckeywordv("read-secret-line"),       janet_wrap_cfunction(c_read_secret_line));
    janet_table_put(sys_tbl, janet_ckeywordv("flock-lock"),             janet_wrap_cfunction(c_flock_open_lock));
    janet_table_put(sys_tbl, janet_ckeywordv("flock-unlock"),           janet_wrap_cfunction(c_flock_unlock_close));
    janet_table_put(sys_tbl, janet_ckeywordv("self-test-sys"),          janet_wrap_cfunction(c_self_test_sys));
    janet_table_put(core_env, janet_ckeywordv("kikko-cli-sys"), janet_wrap_table(sys_tbl));

    /* Direct `kikko-sys-cli --self-test` or `--self-test-all` runs all 3 Janet suites + C + ev loop */
    if (argc >= 2 &&
        (strcmp(argv[1], "--self-test-all") == 0 ||
         (strcmp(prog_base, "kikko-sys-cli") == 0 && strcmp(argv[1], "--self-test") == 0))) {
        if (load_embedded_json_module(core_env) != 0) {
            janet_gcunroot(janet_wrap_table(core_env));
            janet_deinit();
            return 1;
        }
        int st_rc = run_self_test_all(core_env, orig_argv0);
        janet_gcunroot(janet_wrap_table(core_env));
        janet_deinit();
        return st_rc;
    }

    KikkoCliTool tool = classify_tool(prog_base);
    /* Only `kikko-doctor` (LUKS2 header JSON / `--json`) and `zellij-send-keys`
     * (`zellij action list-panes --json`) need the JSON PEG codec; `kikko-ctl`,
     * `kikko-ssh`, `kikko-sftp`, `ai-vm-ctl`, and `--mode=nft-sync` parse `/etc/kikko/ctl.jdn`
     * directly via `libjanet.a`'s built-in C parser with zero JSON overhead. */
    if (tool != TOOL_KIKKO_CTL) {
        if (load_embedded_json_module(core_env) != 0) {
            janet_gcunroot(janet_wrap_table(core_env));
            janet_deinit();
            return 1;
        }
    }
    const char *src_text = NULL;
    const char *src_name = NULL;
    switch (tool) {
        case TOOL_ZELLIJ_SEND_KEYS:
            src_text = (const char *)kikko_zellij_send_keys_janet_src;
            src_name = "zellij-send-keys.janet";
            break;
        case TOOL_KIKKO_DOCTOR:
            src_text = (const char *)kikko_doctor_janet_src;
            src_name = "kikko-doctor.janet";
            break;
        case TOOL_KIKKO_CTL:
        default:
            src_text = (const char *)kikko_ctl_janet_src;
            src_name = "kikko-ctl.janet";
            break;
    }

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
        fprintf(stderr, "kikko-sys-cli: entrypoint main missing in %s\n", src_name);
        rc = 1;
    }

    janet_gcunroot(janet_wrap_table(app_env));
    janet_gcunroot(janet_wrap_table(core_env));
    janet_deinit();
    return rc;
}
