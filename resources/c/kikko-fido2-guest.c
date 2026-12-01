/* resources/c/kikko-fido2-guest.c
 * =============================================================================
 * Kikko Static-PIE musl Guest CTAPHID / FIDO2 `/dev/uhid` Proxy (`USB = no`)
 * =============================================================================
 * Registers a virtual 64-byte FIDO Alliance (`0xF1D0`, usage `0x01`) CTAPHID
 * device on `/dev/uhid` using `<linux/uhid.h>` and forwards raw 64-byte frames
 * over `AF_VSOCK` (`VMADDR_CID_HOST = 2`) to Host `kikko-fido2-broker`.
 * =============================================================================
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/uhid.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define CTAPHID_PACKET_LEN  64
#define CTAPHID_ERROR_CMD   0x3F
#define CTAPHID_ERR_OTHER   0x7F
#define IDLE_DISCONNECT_MS  120000
#define RECONNECT_BACKOFF_MS 250

/* Standard 34-byte FIDO Alliance 0xF1D0 64-byte CTAPHID Report Descriptor */
static const uint8_t k_fido_report_desc[34] = {
    0x06, 0xD0, 0xF1, /* Usage Page (FIDO Alliance 0xF1D0) */
    0x09, 0x01,       /* Usage (U2F HID Authenticator Device 0x01) */
    0xA1, 0x01,       /* Collection (Application) */
    0x09, 0x20,       /*   Usage (Input Report Data) */
    0x15, 0x00,       /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00, /*   Logical Maximum (255) */
    0x75, 0x08,       /*   Report Size (8) */
    0x95, 0x40,       /*   Report Count (64) */
    0x81, 0x02,       /*   Input (Data, Var, Abs) */
    0x09, 0x21,       /*   Usage (Output Report Data) */
    0x15, 0x00,       /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00, /*   Logical Maximum (255) */
    0x75, 0x08,       /*   Report Size (8) */
    0x95, 0x40,       /*   Report Count (64) */
    0x91, 0x02,       /*   Output (Data, Var, Abs) */
    0xC0              /* End Collection */
};

static volatile sig_atomic_t g_stop = 0;

static void on_stop_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static int write_full(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, p + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
                int pr;
                do {
                    pfd.revents = 0;
                    pr = poll(&pfd, 1, 2000);
                } while (pr < 0 && errno == EINTR);
                if (pr <= 0 || (pfd.revents & (POLLERR | POLLNVAL))) return 0;
                continue;
            }
            return 0;
        }
        if (w == 0) return 0;
        off += (size_t)w;
    }
    return 1;
}

static int read_exact(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t r = read(fd, buf + off, len - off);
        if (r < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (off == 0) return -2; /* nothing read yet */
                struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
                int pr;
                do {
                    pfd.revents = 0;
                    pr = poll(&pfd, 1, 1000);
                } while (pr < 0 && errno == EINTR);
                if (pr <= 0) return 0;
                continue;
            }
            return 0;
        }
        if (r == 0) return 0;
        off += (size_t)r;
    }
    return 1;
}

static void normalize_uhid_output_to_64(const uint8_t *raw, size_t raw_len, uint8_t out64[64]) {
    memset(out64, 0, CTAPHID_PACKET_LEN);
    if (raw_len == 65 && raw[0] == 0x00) {
        memcpy(out64, raw + 1, CTAPHID_PACKET_LEN);
    } else if (raw_len >= CTAPHID_PACKET_LEN) {
        memcpy(out64, raw, CTAPHID_PACKET_LEN);
    } else if (raw_len > 0) {
        memcpy(out64, raw, raw_len);
    }
}

static void build_ctaphid_error_pkt(const uint8_t cid4[4], uint8_t err_code, uint8_t out64[64]) {
    memset(out64, 0, CTAPHID_PACKET_LEN);
    memcpy(out64, cid4, 4);
    out64[4] = (uint8_t)(0x80U | CTAPHID_ERROR_CMD);
    out64[5] = 0x00;
    out64[6] = 0x01;
    out64[7] = err_code;
}

static void fill_uhid_create2(struct uhid_event *ev) {
    memset(ev, 0, sizeof(*ev));
    ev->type = UHID_CREATE2;
    snprintf((char *)ev->u.create2.name, sizeof(ev->u.create2.name),
             "Kikko Mediated FIDO2 Security Key");
    snprintf((char *)ev->u.create2.phys, sizeof(ev->u.create2.phys), "kikko-vsock/fido0");
    snprintf((char *)ev->u.create2.uniq, sizeof(ev->u.create2.uniq), "kikko-ctaphid-0");
    ev->u.create2.rd_size = sizeof(k_fido_report_desc);
    ev->u.create2.bus = BUS_USB;
    ev->u.create2.vendor = 0x1209;
    ev->u.create2.product = 0xF1D0;
    ev->u.create2.version = 0x0100;
    ev->u.create2.country = 0;
    memcpy(ev->u.create2.rd_data, k_fido_report_desc, sizeof(k_fido_report_desc));
}

static void fill_uhid_input2(struct uhid_event *ev, const uint8_t pkt64[64]) {
    memset(ev, 0, sizeof(*ev));
    ev->type = UHID_INPUT2;
    ev->u.input2.size = CTAPHID_PACKET_LEN;
    memcpy(ev->u.input2.data, pkt64, CTAPHID_PACKET_LEN);
}

static int connect_host_vsock(uint32_t port) {
    int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;

    struct sockaddr_vm sa;
    memset(&sa, 0, sizeof(sa));
    sa.svm_family = AF_VSOCK;
    sa.svm_port = port;
    sa.svm_cid = VMADDR_CID_HOST;

    int rc;
    do {
        rc = connect(s, (struct sockaddr *)&sa, sizeof(sa));
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
        if (errno != EINPROGRESS) {
            close(s);
            return -1;
        }
        struct pollfd pfd = {.fd = s, .events = POLLOUT, .revents = 0};
        int pr;
        do {
            pfd.revents = 0;
            pr = poll(&pfd, 1, 2000);
        } while (pr < 0 && errno == EINTR);
        int so_err = 0;
        socklen_t so_len = sizeof(so_err);
        if (pr <= 0 || getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &so_len) < 0 || so_err != 0) {
            close(s);
            return -1;
        }
    }
    return s;
}

static uint32_t parse_cmdline_fido2_port(const char *cmdline) {
    if (!cmdline) return 0;
    const char *key = "kikko.fido2_port=";
    size_t key_len = strlen(key);
    uint32_t result = 0;
    const char *cur = cmdline;
    while ((cur = strstr(cur, key)) != NULL) {
        int valid_start = (cur == cmdline) || isspace((unsigned char)cur[-1]);
        const char *val = cur + key_len;
        if (valid_start && isdigit((unsigned char)*val)) {
            char *end = NULL;
            errno = 0;
            unsigned long v = strtoul(val, &end, 10);
            if (errno == 0 && end && end != val &&
                (*end == '\0' || isspace((unsigned char)*end)) &&
                v > 0 && v <= UINT32_MAX) {
                result = (uint32_t)v;
            }
        }
        cur = val;
    }
    return result;
}

static uint32_t read_proc_cmdline_fido2_port(void) {
    int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';
    return parse_cmdline_fido2_port(buf);
}

static int run_self_test(void) {
    struct uhid_event create_ev;
    fill_uhid_create2(&create_ev);
    if (create_ev.type != UHID_CREATE2 || create_ev.u.create2.rd_size != 34) return 1;
    if (memcmp(create_ev.u.create2.rd_data, "\x06\xD0\xF1\x09\x01", 5) != 0) return 1;

    if (parse_cmdline_fido2_port("console=ttyS0 kikko.fido2_port=7205 ipv6.disable=1") != 7205) {
        return 1;
    }
    if (parse_cmdline_fido2_port("foo_kikko.fido2_port=9999 kikko.fido2_port=123x") != 0) {
        return 1;
    }
    if (parse_cmdline_fido2_port("kikko.fido2_port=7200 kikko.fido2_port=7209\n") != 7209) {
        return 1;
    }

    uint8_t raw65[65];
    memset(raw65, 0xAB, sizeof(raw65));
    raw65[0] = 0x00;
    raw65[1] = 0x12;
    uint8_t norm64[64];
    normalize_uhid_output_to_64(raw65, sizeof(raw65), norm64);
    if (norm64[0] != 0x12 || norm64[63] != 0xAB) return 1;

    uint8_t err64[64];
    const uint8_t cid[4] = {0xDE, 0xAD, 0xBE, 0xEF};
    build_ctaphid_error_pkt(cid, CTAPHID_ERR_OTHER, err64);
    if (memcmp(err64, cid, 4) != 0 || err64[4] != 0xBF || err64[6] != 0x01 || err64[7] != 0x7F) {
        return 1;
    }

    struct uhid_event in_ev;
    fill_uhid_input2(&in_ev, err64);
    if (in_ev.type != UHID_INPUT2 || in_ev.u.input2.size != 64 || in_ev.u.input2.data[4] != 0xBF) {
        return 1;
    }

    printf("kikko-fido2-guest self-test ok\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }

    const char *port_str = (argc >= 2) ? argv[1] : getenv("KIKKO_FIDO2_PORT");
    uint32_t vsock_port = 0;
    if (port_str && *port_str) {
        char *end = NULL;
        errno = 0;
        unsigned long port_ul = strtoul(port_str, &end, 10);
        if (errno != 0 || !end || *end != '\0' || port_ul == 0 || port_ul > UINT32_MAX) {
            fprintf(stderr, "kikko-fido2-guest: invalid AF_VSOCK port '%s'\n", port_str);
            return 2;
        }
        vsock_port = (uint32_t)port_ul;
    } else {
        vsock_port = read_proc_cmdline_fido2_port();
        if (vsock_port == 0) vsock_port = 7200;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_stop_sig;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    const char *uhid_path = getenv("KIKKO_UHID_PATH");
    if (!uhid_path || !*uhid_path) uhid_path = "/dev/uhid";

    int uhid_fd = open(uhid_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (uhid_fd < 0) {
        perror("kikko-fido2-guest: open(/dev/uhid)");
        return 1;
    }

    struct uhid_event ev;
    fill_uhid_create2(&ev);
    if (!write_full(uhid_fd, &ev, sizeof(ev))) {
        perror("kikko-fido2-guest: write(UHID_CREATE2)");
        close(uhid_fd);
        return 1;
    }

    int vsock_fd = -1;
    uint64_t last_io_ms = monotonic_ms();
    uint64_t next_connect_ms = 0;

    while (!g_stop) {
        struct pollfd pfds[2];
        nfds_t nfds = 1;
        pfds[0] = (struct pollfd){.fd = uhid_fd, .events = POLLIN, .revents = 0};
        if (vsock_fd >= 0) {
            pfds[1] = (struct pollfd){.fd = vsock_fd, .events = POLLIN, .revents = 0};
            nfds = 2;
        }

        int r = poll(pfds, nfds, 1000);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }

        uint64_t now = monotonic_ms();
        if (vsock_fd >= 0 && (now - last_io_ms) >= IDLE_DISCONNECT_MS) {
            close(vsock_fd);
            vsock_fd = -1;
            pfds[1].revents = 0;
        }
        if (r == 0) continue;

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
            for (;;) {
                struct uhid_event uev;
                memset(&uev, 0, sizeof(uev));
                ssize_t nr = read(uhid_fd, &uev, sizeof(uev));
                if (nr < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    g_stop = 1;
                    break;
                }
                if (nr == 0) {
                    g_stop = 1;
                    break;
                }

                if (uev.type == UHID_OUTPUT && uev.u.output.rtype == UHID_OUTPUT_REPORT) {
                    uint8_t pkt64[CTAPHID_PACKET_LEN];
                    normalize_uhid_output_to_64(uev.u.output.data, uev.u.output.size, pkt64);
                    now = monotonic_ms();
                    last_io_ms = now;

                    int had_existing = (vsock_fd >= 0);
                    if (vsock_fd < 0 && now >= next_connect_ms) {
                        vsock_fd = connect_host_vsock(vsock_port);
                        pfds[1].revents = 0;
                        if (vsock_fd < 0) {
                            next_connect_ms = now + RECONNECT_BACKOFF_MS;
                        }
                    }
                    int sent = (vsock_fd >= 0 && write_full(vsock_fd, pkt64, CTAPHID_PACKET_LEN));
                    if (!sent && had_existing) {
                        close(vsock_fd);
                        vsock_fd = connect_host_vsock(vsock_port);
                        pfds[1].revents = 0;
                        if (vsock_fd >= 0) {
                            sent = write_full(vsock_fd, pkt64, CTAPHID_PACKET_LEN);
                        } else {
                            next_connect_ms = monotonic_ms() + RECONNECT_BACKOFF_MS;
                        }
                    }
                    if (!sent) {
                        if (vsock_fd >= 0) {
                            close(vsock_fd);
                            vsock_fd = -1;
                            pfds[1].revents = 0;
                        }
                        if (pkt64[4] & 0x80U) {
                            uint8_t err64[CTAPHID_PACKET_LEN];
                            build_ctaphid_error_pkt(pkt64, CTAPHID_ERR_OTHER, err64);
                            struct uhid_event rep;
                            fill_uhid_input2(&rep, err64);
                            (void)write_full(uhid_fd, &rep, sizeof(rep));
                        }
                    }
                } else if (uev.type == UHID_GET_REPORT) {
                    struct uhid_event rep;
                    memset(&rep, 0, sizeof(rep));
                    rep.type = UHID_GET_REPORT_REPLY;
                    rep.u.get_report_reply.id = uev.u.get_report.id;
                    rep.u.get_report_reply.err = EIO;
                    rep.u.get_report_reply.size = 0;
                    (void)write_full(uhid_fd, &rep, sizeof(rep));
                } else if (uev.type == UHID_SET_REPORT) {
                    struct uhid_event rep;
                    memset(&rep, 0, sizeof(rep));
                    rep.type = UHID_SET_REPORT_REPLY;
                    rep.u.set_report_reply.id = uev.u.set_report.id;
                    rep.u.set_report_reply.err = EIO;
                    (void)write_full(uhid_fd, &rep, sizeof(rep));
                } else if (uev.type == UHID_CLOSE) {
                    if (vsock_fd >= 0) {
                        close(vsock_fd);
                        vsock_fd = -1;
                        pfds[1].revents = 0;
                    }
                }
            }
        }

        if (nfds == 2 && vsock_fd >= 0 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            for (;;) {
                uint8_t rx64[CTAPHID_PACKET_LEN];
                int rr = read_exact(vsock_fd, rx64, CTAPHID_PACKET_LEN);
                if (rr == 1) {
                    last_io_ms = monotonic_ms();
                    struct uhid_event in_ev;
                    fill_uhid_input2(&in_ev, rx64);
                    (void)write_full(uhid_fd, &in_ev, sizeof(in_ev));
                } else if (rr == -2) {
                    break;
                } else {
                    close(vsock_fd);
                    vsock_fd = -1;
                    break;
                }
            }
        }
    }

    if (vsock_fd >= 0) close(vsock_fd);
    memset(&ev, 0, sizeof(ev));
    ev.type = UHID_DESTROY;
    (void)write_full(uhid_fd, &ev, sizeof(ev));
    close(uhid_fd);
    return 0;
}
