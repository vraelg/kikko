/* resources/c/kikko-mcast-join.c
 * =============================================================================
 * Kikko Zero-Privilege IPv4 Multicast Group Membership Sidecar (`kikko-mcast-join`)
 * =============================================================================
 * Maintains kernel IGMPv2/v3 group membership (`IP_ADD_MEMBERSHIP`, e.g. LocalSend
 * `224.0.0.167`) across active multicast-capable Host IPv4 interfaces on behalf of
 * unprivileged `passt` Guest VMs (`app-localsend`, `guests.remote`).
 *
 * Architectural Mechanism:
 *   - `passt -u 0.0.0.0/53317:53317` binds a standard `AF_INET, SOCK_DGRAM` socket
 *     on `0.0.0.0:53317` with Linux's default `IP_MULTICAST_ALL = 1`, which delivers
 *     incoming multicast datagrams to `:53317` (preserving the real LAN peer source
 *     IP) *provided* at least one socket on the Host has subscribed the interface
 *     to the multicast group via `IP_ADD_MEMBERSHIP`.
 *   - `kikko-mcast-join` holds an unbound ephemeral `SOCK_DGRAM` socket (receiving
 *     zero port-53317 traffic and consuming 0% CPU) and periodically refreshes
 *     `IP_ADD_MEMBERSHIP` across all `IFF_UP | IFF_MULTICAST` non-loopback NICs so
 *     Wi-Fi roams and hot-plugged adapters automatically join the group.
 *   - When the parent VM stops and sends `SIGTERM`, closing the socket triggers an
 *     immediate kernel IGMP Leave (`IP_DROP_MEMBERSHIP`).
 * =============================================================================
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;

static void handle_stop_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

/* Parse a dotted-quad IPv4 multicast address (`224.0.0.0/4`). Returns 0 on success. */
static int parse_ipv4_mcast(const char *str, struct in_addr *out) {
    if (str == NULL || str[0] == '\0' || out == NULL) return -1;
    struct in_addr tmp;
    if (inet_pton(AF_INET, str, &tmp) != 1) return -1;
    uint32_t host_order = ntohl(tmp.s_addr);
    if ((host_order & 0xF0000000U) != 0xE0000000U) return -1;
    *out = tmp;
    return 0;
}

static int join_on_ifindex(int fd, struct in_addr group, int ifindex) {
    struct ip_mreqn mreq;
    memset(&mreq, 0, sizeof(mreq));
    mreq.imr_multiaddr = group;
    mreq.imr_address.s_addr = htonl(INADDR_ANY);
    mreq.imr_ifindex = ifindex;
    if (setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, sizeof(mreq)) == 0) {
        return 1;
    }
    if (errno == EADDRINUSE) {
        return 1; /* Already joined on this interface */
    }
    if (errno == ENOBUFS) {
        static int warned_enobufs = 0;
        if (!warned_enobufs) {
            fprintf(stderr,
                    "kikko-mcast-join: IP_ADD_MEMBERSHIP hit ENOBUFS on ifindex %d (raise net.ipv4.igmp_max_memberships)\n",
                    ifindex);
            warned_enobufs = 1;
        }
    }
    return 0;
}

static int refresh_all_interfaces(int fd, struct in_addr group) {
    int joined = 0;
    struct if_nameindex *ifs = if_nameindex();
    if (ifs != NULL) {
        for (size_t i = 0; ifs[i].if_index != 0 && ifs[i].if_name != NULL; i++) {
            struct ifreq ifr;
            memset(&ifr, 0, sizeof(ifr));
            snprintf(ifr.ifr_name, sizeof(ifr.ifr_name), "%s", ifs[i].if_name);
            if (ioctl(fd, SIOCGIFFLAGS, &ifr) < 0) continue;
            if ((ifr.ifr_flags & IFF_UP) == 0) continue;
            if ((ifr.ifr_flags & IFF_LOOPBACK) != 0) continue;
            if ((ifr.ifr_flags & IFF_MULTICAST) == 0) continue;
            if (join_on_ifindex(fd, group, (int)ifs[i].if_index)) {
                joined++;
            }
        }
        if_freenameindex(ifs);
    }
    /* Also attempt default multicast route interface (`ifindex = 0`) as fallback */
    if (join_on_ifindex(fd, group, 0)) {
        joined++;
    }
    return joined;
}

/* Hermetic `--self-test`: proves an unbound `IP_ADD_MEMBERSHIP` sidecar socket
 * enables a separate `0.0.0.0:<port>` listener (modeling `passt`) to receive
 * multicast UDP datagrams addressed to `224.0.0.167:<port>`. */
static int run_self_test(void) {
    struct in_addr grp;
    if (parse_ipv4_mcast("224.0.0.167", &grp) != 0) return 1;
    if (parse_ipv4_mcast("239.255.255.250", &grp) != 0) return 1;
    if (parse_ipv4_mcast("192.168.1.1", &grp) == 0) return 1;
    if (parse_ipv4_mcast("127.0.0.1", &grp) == 0) return 1;
    if (parse_ipv4_mcast("240.0.0.1", &grp) == 0) return 1;
    if (parse_ipv4_mcast("", &grp) == 0) return 1;
    if (parse_ipv4_mcast("224.0.0.167", &grp) != 0) return 1;

    int rx_fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    int join_fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    int tx_fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    if (rx_fd < 0 || join_fd < 0 || tx_fd < 0) {
        if (rx_fd >= 0) close(rx_fd);
        if (join_fd >= 0) close(join_fd);
        if (tx_fd >= 0) close(tx_fd);
        return 1;
    }

    struct sockaddr_in bind_addr;
    memset(&bind_addr, 0, sizeof(bind_addr));
    bind_addr.sin_family = AF_INET;
    bind_addr.sin_addr.s_addr = htonl(INADDR_ANY);
    bind_addr.sin_port = 0;
    socklen_t addr_len = sizeof(bind_addr);

    if (bind(rx_fd, (const struct sockaddr *)&bind_addr, sizeof(bind_addr)) < 0 ||
        getsockname(rx_fd, (struct sockaddr *)&bind_addr, &addr_len) < 0) {
        close(rx_fd);
        close(join_fd);
        close(tx_fd);
        return 1;
    }

    struct ip_mreq mreq;
    memset(&mreq, 0, sizeof(mreq));
    mreq.imr_multiaddr = grp;
    mreq.imr_interface.s_addr = htonl(INADDR_LOOPBACK);
    if (setsockopt(join_fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, sizeof(mreq)) < 0) {
        close(rx_fd);
        close(join_fd);
        close(tx_fd);
        return 1;
    }

    struct in_addr lo_if;
    lo_if.s_addr = htonl(INADDR_LOOPBACK);
    int loop_on = 1;
    if (setsockopt(tx_fd, IPPROTO_IP, IP_MULTICAST_IF, &lo_if, sizeof(lo_if)) < 0 ||
        setsockopt(tx_fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop_on, sizeof(loop_on)) < 0) {
        close(rx_fd);
        close(join_fd);
        close(tx_fd);
        return 1;
    }

    static const char payload[] = "KIKKO_LOCALSEND_MCAST_OK";
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_addr = grp;
    dst.sin_port = bind_addr.sin_port;

    if (sendto(tx_fd, payload, sizeof(payload) - 1, 0,
               (const struct sockaddr *)&dst, sizeof(dst)) != (ssize_t)(sizeof(payload) - 1)) {
        close(rx_fd);
        close(join_fd);
        close(tx_fd);
        return 1;
    }

    struct pollfd pfd = {.fd = rx_fd, .events = POLLIN, .revents = 0};
    int pr = poll(&pfd, 1, 1000);
    char buf[64];
    ssize_t got = (pr > 0) ? recv(rx_fd, buf, sizeof(buf), MSG_DONTWAIT) : -1;

    close(rx_fd);
    close(join_fd);
    close(tx_fd);

    if (got != (ssize_t)(sizeof(payload) - 1) || memcmp(buf, payload, sizeof(payload) - 1) != 0) {
        fprintf(stderr, "kikko-mcast-join: loopback multicast delivery check failed\n");
        return 1;
    }
    printf("kikko-mcast-join self-test ok\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        return run_self_test();
    }
    if (argc < 2 || argc > 3 || strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0) {
        fprintf(stderr, "Usage: kikko-mcast-join <ipv4-multicast-group> [refresh-seconds]\n");
        fprintf(stderr, "       kikko-mcast-join --self-test\n");
        return (argc >= 2 && (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0)) ? 0 : 2;
    }

    struct in_addr group;
    if (parse_ipv4_mcast(argv[1], &group) != 0) {
        fprintf(stderr, "kikko-mcast-join: invalid IPv4 multicast address '%s' (expected 224.0.0.0/4)\n", argv[1]);
        return 2;
    }

    int refresh_ms = 15000;
    if (argc == 3) {
        char *endp = NULL;
        long sec = strtol(argv[2], &endp, 10);
        if (endp == argv[2] || *endp != '\0' || sec < 1 || sec > 3600) {
            fprintf(stderr, "kikko-mcast-join: invalid refresh interval '%s' (expected 1..3600s)\n", argv[2]);
            return 2;
        }
        refresh_ms = (int)(sec * 1000L);
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_stop_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT,  &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP,  &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP);
    if (fd < 0) {
        perror("kikko-mcast-join: socket(AF_INET, SOCK_DGRAM)");
        return 1;
    }
    int min_rcvbuf = 4096;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &min_rcvbuf, sizeof(min_rcvbuf));

    while (!g_stop) {
        (void)refresh_all_interfaces(fd, group);
        (void)poll(NULL, 0, refresh_ms);
    }

    close(fd);
    return 0;
}
