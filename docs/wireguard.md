# WireGuard on Kikko (Ported from Voidvault)

Kikko ports Voidvault's `/etc/nftables/wireguard` modular firewall architecture (`$INET_INTERFACE` masquerade + `$WIREGUARD_INTERFACE` forwarding/DNS) directly onto NixOS via [`resources/etc/nftables/wireguard/`](../resources/etc/nftables/wireguard), [`modules/host/default.nix`](../modules/host/default.nix), and the built-in `kikko-ctl wg {up|down|status}` subcommand (with [`kikko-wg-server-up` / `kikko-wg-server-down`](../modules/cli/admin.nix) multicall symlinks to static-PIE `kikko-sys-cli`).

---

## 1. Key Architectural Adaptations vs. Voidvault

| Subsystem | Voidvault (Void Linux + runit) | Kikko (NixOS + systemd + Airlocks) |
| :--- | :--- | :--- |
| **`$INET_INTERFACE`** | Static `define INET_INTERFACE = enp0s3` in `/etc/nftables.conf` | Gomplate-rendered from `system.inetInterface` in [`kikko.nix`](../kikko.nix) (`"wlan0"` default, or `"eth0"`) into `/etc/nftables.conf` and scoped via `iifname $WIREGUARD_INTERFACE oifname $INET_INTERFACE` in `/etc/nftables/wireguard/table/wireguard.nft` (with `proxy_arp` omitted so LAN peers cannot ARP-probe `10.192.122.0/24`) |
| **IPv6 Gating** | Always defines `table ip6 nat6` and `sysctl net.ipv6.*` | Keeps `IPV6 = yes` and `NF_TABLES_INET = yes` in Kconfig so `table inet filter` works uniformly across Host & Guest profiles while disabling IPv6 strictly at runtime via `ipv6.disable=1` + sysctls (`meta nfproto ipv6 counter drop` when `system.disableIpv6 = true`, omitting `table ip6 nat6` and guarding `/proc/sys/net/ipv6` in `kikko-wg-server-{up,down}`) |
| **Kernel NAT / Masquerade** | `modprobe` / `rmmod` `nft_masq_ipv4`, `nft_chain_nat_ipv4`, ... | `NF_NAT`, `NFT_NAT`, and `NFT_MASQ` built directly into [`mkHostHardenedKconfig`](../modules/kernel/kconfig.nix) (`WIREGUARD = module`) so NAT works even under `lockdown=confidentiality` |
| **`nftables` Reload** | `nft --file /etc/nftables.conf` (flushes all dynamic sets) | Built-in `kikko-ctl wg {up\|down\|status}` (`kikko-wg-server-{up,down}` symlinks to static-PIE `kikko-sys-cli`) reloads `nftables.service` in-process and **restores** active `@ssh_allowed_ports` / `@app_{tcp,udp}_allowed_ports` elements + remaining TTLs over Netlink |
| **`dnscrypt-proxy` Listener** | `sed -i` on mutable `/etc/dnscrypt-proxy/dnscrypt-proxy.toml` + `sv restart` | Ephemeral `/run/kikko-wireguard/dnscrypt-proxy.toml` (generated in-process via Janet PEG) + `/run/systemd/system/dnscrypt-proxy.service.d/kikko-wireguard.conf` drop-in (never mutates read-only `/nix/store`) |

> **Compartmentalized Alternative**: If only a specific Guest VM needs VPN connectivity rather than the entire Host hypervisor, prefer running WireGuard inside a `domains.netadmin` Guest VM (or userspace Tailscale via `domains.remote.tailscale` / `vmLib.mixins.remote`) so the Host routing table stays untouched.

---

## 2. Configure

### On the Client (Zero Rebuild Required)

`wireguard-tools` (`wg`, `wg-quick`) and `/etc/wireguard` (`0700 root:root`) are pre-installed on every Kikko Host.

Generate keys (`root` shell via `sudo -i`):

```sh
# make sure credentials don't leak in a race condition
umask 077

# generate keypair
wg genkey | tee privatekey | wg pubkey > publickey
```

Configure `/etc/wireguard/wg0.conf` (note: omit `, ::/0` from `AllowedIPs` when `system.disableIpv6 = true` in [`kikko.nix`](../kikko.nix), otherwise `wg-quick` will fail trying to add an IPv6 route on an IPv4-only kernel):

```sh
readonly CLIENT_PRIVATE_KEY="$(cat privatekey)"
readonly SERVER_PUBLIC_KEY="..."
readonly SERVER_IP="..."

cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
# virtual ip address, with subnet mask for vpn
Address = 10.192.122.2/32
PrivateKey = $CLIENT_PRIVATE_KEY
# NOTE: On a Kikko Host client (`networking.resolvconf.useLocalResolver = true`),
# omit or comment out `DNS = ...` so `wg-quick` does not fight local `127.0.0.1`
# `dnscrypt-proxy` (and remember Kikko's nftables drops outbound port 53 from
# non-`dnscrypt-proxy` UIDs). Uncomment only for non-Kikko peer clients:
#DNS = 10.192.122.1
# true makes commenting, formatting impossible
SaveConfig = false

[Peer]
PublicKey = $SERVER_PUBLIC_KEY
Endpoint = $SERVER_IP:51820
# gateway rule - send all IPv4 traffic out over the vpn
# (append `, ::/0` ONLY if `system.disableIpv6 = false` in kikko.nix)
AllowedIPs = 0.0.0.0/0
# keep stateful firewall or nat mapping valid every n seconds
#PersistentKeepalive = 25
EOF

chmod 600 /etc/wireguard/wg0.conf
```

---

### On the Server

1. In `/etc/nixos/kikko.nix`, verify `system.inetInterface` matches your upstream WAN interface (e.g. `"eth0"` or `"wlan0"`) and enable modular `/etc/nftables/includes/` loading:

```nix
system = {
  inetInterface     = "eth0"; # Upstream interface masqueraded by /etc/nftables/wireguard/table/wireguard.nft
  enableNftIncludes = true;   # Enables /etc/nftables/includes/* hooks in /etc/nftables.conf
};
```

Apply once:

```sh
sudo nixos-rebuild switch --flake /etc/nixos#workstation
```

2. Generate server keys (`sudo -i`):

```sh
umask 077
wg genkey | tee privatekey | wg pubkey > publickey
```

3. Configure `/etc/wireguard/wg0.conf` using Kikko's pre-installed `kikko-wg-server-up` and `kikko-wg-server-down` hooks (multicall aliases for `kikko-ctl wg up` / `kikko-ctl wg down`, which atomically symlink `/etc/nftables/wireguard/**` into `/etc/nftables/includes/**`, write `/proc/sys/net/*` forwarding sysctls directly, reload `nftables` in-process without dropping active SSH/LAN airlocks, and bind `dnscrypt-proxy` onto `10.192.122.1:53`). Inspect server NAT/DNS posture anytime with `kikko-ctl wg status`:

```sh
readonly CLIENT_PUBLIC_KEY="..."
readonly SERVER_PRIVATE_KEY="$(cat privatekey)"

cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
# virtual ip address, with subnet mask for vpn
Address = 10.192.122.1/24
ListenPort = 51820
PrivateKey = $SERVER_PRIVATE_KEY
# true makes commenting, formatting impossible
SaveConfig = false
PostUp = kikko-wg-server-up 10.192.122.1:53
PostDown = kikko-wg-server-down

[Peer]
PublicKey = $CLIENT_PUBLIC_KEY
# identical to client's interface address, using same subnet mask
AllowedIPs = 10.192.122.2/32
EOF

chmod 600 /etc/wireguard/wg0.conf
```

---

## 3. Execute

**On the server**:

```sh
sudo wg-quick up wg0

# Verify dnscrypt-proxy is listening on both 127.0.0.1:53 and 10.192.122.1:53:
sudo ss -tulpn | grep ':53 '
```

**On the client**:

```sh
sudo wg-quick up wg0
sudo wg show
```

Tear down cleanly on either side with:

```sh
sudo wg-quick down wg0
```

---

## 4. Troubleshooting: Slow Internet Speeds (MTU Discovery)

If throughput stalls over PPPoE, cellular, or double-encapsulated links, tune the client interface `MTU` in `/etc/wireguard/wg0.conf` (`MTU = <value>` under `[Interface]`) or live via:

```sh
sudo ip link set mtu "$MTU" dev wg0
```

To determine the optimal `MTU` on Linux (`iputils` `ping` uses `-M do -s <payload>` for `DF` unfragmented probes):

1. Probe downward from `1472` (`1500 - 28` byte IPv4+ICMP header) with `ping -c 1 -M do -s "$PAYLOAD" 9.9.9.9` until `Message too long` / fragmentation stops.
2. Narrow upward to the largest `PAYLOAD` that succeeds without fragmentation.
3. Add `28` (IPv4 + ICMP headers) to get path MTU, then subtract `60` (IPv4 WireGuard overhead, or `80` for IPv6 endpoints) — typically `1420` on standard `1500` Ethernet or `1412` on PPPoE.
