# tests/vm-runtime.nix
/**
  Conservative booted QEMU/KVM NixOS integration test (`pkgs.testers.runNixOSTest`)
  verifying Kikko's real Linux kernel & userspace containment boundaries end-to-end
  inside a lean (`768 MiB`, `2` vCPU) headless VM on both `aarch64-linux` and
  `x86_64-linux`.

  Live boundaries proved inside the booted kernel:
  1. `polkit-ban` + `mounts-softpanorama`: Polkit absent, `/proc` `hidepid=2`,
     `/tmp` and `/dev/shm` mounted `noexec,nosuid,nodev`.
  2. Kernel `EROFS` read-only `sharedDir` enforcement on a `bind,ro,nodev,nosuid,noexec`
     export mount.
  3. Zero-Kikko stock-CLI cryptographic verification (`ssh-keygen -Y sign/verify`
     namespace `kikko-seal-v1`, `sha256sum -c --strict`, and `bsdtar --format mtree`
     on `/persist/static`), including fail-closed 1-byte tamper detection.
  4. `kikko-wayland-relay` (`--allowlist --no-clipboard --no-gpu --no-fullscreen
     --secctx --peer-uid --title-prefix --app-id-prefix`) + stock Host `waypipe`
     + patched Guest `kikko-waypipe-guest` (`waypipe 0.11.0 --local-clipboard`)
     live over headless `sway` (`WLR_BACKENDS=headless WLR_RENDERER=pixman`):
     wrong-UID `SO_PEERCRED` connection rejection, Guest-to-Guest `wl-copy`/`wl-paste`
     (both regular & `--primary` selection), and zero Host clipboard leakage.
  5. `kikko-fido2-broker` live `--self-test` + `--prompt-server` wrong-UID
     `SO_PEERCRED` rejection.
  6. `kikko-vsock-gate`: live `/proc/<pid>/status` `NoNewPrivs: 1` kernel verification
     + `--validate-patch` positive clean diff acceptance and negative hostile diff
     rejection (symlink `120000`, `.git/hooks/`, `.github/workflows/`, `.envrc`,
     ANSI OSC escape, and UTF-8 BiDi override).
  7. Detached LUKS2 header live kernel round-trip + slim `etc-overlay-audit`
     immutable `ro` EROFS `/etc`: formats a partitionless raw-ciphertext block
     image with `--offset 0 --header` staged on a separate boot volume, proves
     zero LUKS/GPT magic (`isLuks` fails, `blkid` empty), verifies read-only
     recovery unlock, and proves live kernel read-only EROFS `/etc` + writable
     `/var/lib/kikko-nixos` `/etc/nixos` bind-mount + `kikko-etc-diff` linger
     and `/root` dotfile detection.
  8. Full Voidvault (`tty-hardened`) + `ephemeral-root` + `etc-overlay-audit`
     (`mutable = true`) + `ssh-sftp-airlock` + `hashedPasswordFile` sequential
     second booted VM proving:
     - RAM `tmpfs` `/`, `/persist` backing store, and `/var/lib/chrony` state bind-mount;
     - Live Chimera-style `A`/`M`/`D` OverlayFS `/etc` diffing (`kikko-etc-diff`),
       including real kernel `0:0` whiteout `D` detection;
     - Daily-admin `kikko-persist-diff` (`tmpfs` `/var/lib/*` & ephemeral file scan)
       and `kikko-persist-passwd` (atomic yescrypt update + manifest refresh);
     - `pam-hardening` (`UMASK 0027`, `pam_faillock.so`, `yescrypt`) and
       `net-dnscrypt-nftables` (live kernel IPv6 disable, default-deny `inet kikko_filter`
       table with `meta nfproto ipv6 drop` & direct port 53/853 egress block);
     - Wave 3 pre-boot sealing parity: pre-seeded `/persist/static/{machine-id,
       passwords/admin,ssh/ssh_host_ed25519_key}` survives `kikko-persist-prep`
       and `sshd.service` byte-for-byte with zero Boot #1 drift;
     - Full 4-stage `kikko-persist-audit` (`tmpfs` `/`, `SHA256SUMS` + `ssh-keygen -Y`,
       `PERSIST-STATIC.mtree`, and `BOOT.sha256`), including fail-closed 1-byte tamper
       rejection on BOTH `/boot` and `/persist/static/passwords/admin`.

  # Type

  ```nix
  { pkgs, kikkoIpcHelpers, kikkoWaypipeGuest, bricks } -> Derivation
  ```

  # Inputs

  `pkgs`
  : Nixpkgs package set for the target system (`aarch64-linux` or `x86_64-linux`).

  `kikkoIpcHelpers`
  : Static-PIE `musl` derivation providing `kikko-wayland-relay`, `kikko-vsock-gate`,
    and `kikko-fido2-broker`.

  `kikkoWaypipeGuest`
  : Guest `waypipe 0.11.0` derivation patched with `--local-clipboard`.

  `bricks`
  : Standalone brick attrset (`import ../bricks`).
*/
{ pkgs, kikkoIpcHelpers, kikkoWaypipeGuest, bricks }:
let
  # Pre-generated tiny Ed25519 test host key seeded BEFORE `kikko-persist-prep`
  # inside initrd (mirrors Wave 3 `run-install.sh` pre-creation so Boot #1 has zero
  # `/persist/static` drift without pulling `openssh` into the initrd closure).
  testSshHostKey = pkgs.runCommand "kikko-test-ssh-hostkey" {
    nativeBuildInputs = [ pkgs.openssh ];
  } ''
    mkdir -p "$out"
    ssh-keygen -q -t ed25519 -N "" -C "kikko-test-host" -f "$out/ssh_host_ed25519_key"
  '';
in
pkgs.testers.runNixOSTest {
  name = "kikko-vm-runtime";

  nodes.machine = { pkgs, ... }: {
    imports = [
      bricks.polkit-ban
      bricks.mounts-softpanorama
      bricks.etc-overlay-audit
    ];

    kikko.bricks.etcOverlayAudit.mutable = false;

    # Conservative VM footprint so concurrent host workloads remain responsive.
    virtualisation = {
      memorySize = 768;
      cores      = 2;
      graphics   = false;
      # NixOS's qemu-vm.nix overrides `fileSystems` via `mkVMOverride`; mirror
      # mounts-softpanorama's hardened `/tmp` mount and etc-overlay-audit's `/etc/nixos`
      # bind-mount into the VM so both run live on top of immutable EROFS `/etc`.
      fileSystems."/tmp" = {
        device  = "tmpfs";
        fsType  = "tmpfs";
        options = [ "mode=1777" "strictatime" "nosuid" "nodev" "size=25%" "noexec" ];
      };
      fileSystems."/etc/nixos" = {
        device  = "/var/lib/kikko-nixos";
        fsType  = "none";
        options = [ "bind" "nodev" "nosuid" "noexec" ];
      };
    };

    # Disable desktop X11/Polkit and create disjoint Host, Waypipe, and Intruder UIDs.
    services.xserver.enable = false;
    users.groups = {
      hostuser.gid = 1000;
      wpuser.gid   = 1001;
      intruder.gid = 1002;
    };
    users.users = {
      hostuser = { isNormalUser = true; uid = 1000; group = "hostuser"; extraGroups = [ "wpuser" ]; };
      wpuser   = { isSystemUser = true; uid = 1001; group = "wpuser";   shell = "${pkgs.bash}/bin/bash"; };
      intruder = { isSystemUser = true; uid = 1002; group = "intruder"; shell = "${pkgs.bash}/bin/bash"; };
    };

    environment.systemPackages = [
      kikkoIpcHelpers
      pkgs.waypipe
      pkgs.sway-unwrapped
      pkgs.wl-clipboard
      pkgs.libarchive
      pkgs.openssh
      pkgs.python3
      pkgs.util-linux
      pkgs.coreutils
      pkgs.cryptsetup
      pkgs.e2fsprogs
    ];
  };

  # Sequential 2nd VM (booted ONLY after `machine.shutdown()` so peak RAM stays <= 768 MiB)
  # proving the full Voidvault (`tty-hardened`) + `ephemeral-root` + `ssh-sftp-airlock` stack live.
  nodes.ephemeral = { pkgs, lib, ... }: {
    imports = [
      bricks.polkit-ban
      bricks.pam-hardening
      bricks.net-dnscrypt-nftables
      bricks.ssh-sftp-airlock
      bricks.ephemeral-root
      bricks.etc-overlay-audit
    ];

    kikko.bricks.ephemeralRoot = {
      layout           = "custom";
      persistMachineId = true;
    };
    kikko.bricks.etcOverlayAudit.mutable = true;
    kikko.bricks.sshSftpAirlock = {
      enableSftpDropbox = true;
      allowedUsers      = [ "admin" ];
    };

    # Pre-seed `/persist/static/{machine-id,passwords/admin,ssh/ssh_host_ed25519_key}` BEFORE
    # `kikko-persist-prep` runs (mirrors LiveUSB `run-install.sh` so Boot #1 causes zero drift).
    boot.initrd.systemd.storePaths = [ "${testSshHostKey}" ];
    boot.initrd.systemd.services.kikko-test-seed-pw = {
      description = "Pre-Seed LiveUSB Static Identity for Ephemeral-Root Boot #1 Test";
      wantedBy    = [ "initrd-fs.target" ];
      before      = [ "kikko-persist-prep.service" "initrd-fs.target" ];
      unitConfig = {
        DefaultDependencies = false;
        RequiresMountsFor   = [ "/sysroot/persist" ];
      };
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        mkdir -p /sysroot/persist/static /sysroot/persist/static/nixos /sysroot/persist/static/passwords /sysroot/persist/static/ssh
        chmod 0755 /sysroot/persist/static /sysroot/persist/static/nixos
        chmod 0700 /sysroot/persist/static/passwords /sysroot/persist/static/ssh
        printf '0123456789abcdef0123456789abcdef\n' > /sysroot/persist/static/machine-id
        chmod 0444 /sysroot/persist/static/machine-id
        printf '%s\n' '$6$rounds=5000$kikkotest$abcdefghijklmnopqrstuvwxyz0123456789' > /sysroot/persist/static/passwords/admin
        chmod 0400 /sysroot/persist/static/passwords/admin
        cp ${testSshHostKey}/ssh_host_ed25519_key /sysroot/persist/static/ssh/ssh_host_ed25519_key
        cp ${testSshHostKey}/ssh_host_ed25519_key.pub /sysroot/persist/static/ssh/ssh_host_ed25519_key.pub
        chmod 0600 /sysroot/persist/static/ssh/ssh_host_ed25519_key
        chmod 0644 /sysroot/persist/static/ssh/ssh_host_ed25519_key.pub
      '';
    };

    users.users.admin = {
      isNormalUser       = true;
      extraGroups        = [ "wheel" ];
      hashedPasswordFile = "/persist/static/passwords/admin";
    };

    virtualisation = {
      memorySize = 512;
      cores      = 1;
      graphics   = false;
      fileSystems = {
        "/" = lib.mkForce {
          device  = "none";
          fsType  = "tmpfs";
          options = [ "defaults" "size=512M" "mode=755" ];
        };
        "/persist" = {
          device        = "/dev/vda";
          fsType        = "ext4";
          neededForBoot = true;
        };
        "/etc/nixos" = {
          device  = "/persist/static/nixos";
          fsType  = "none";
          options = [ "bind" "nodev" "nosuid" "noexec" ];
          depends = [ "/persist" ];
        };
        "/var/lib/nixos" = {
          device        = "/persist/state/var/lib/nixos";
          fsType        = "none";
          options       = [ "bind" "nodev" "nosuid" "noexec" ];
          depends       = [ "/persist" ];
          neededForBoot = true;
        };
        "/var/lib/chrony" = {
          device  = "/persist/state/var/lib/chrony";
          fsType  = "none";
          options = [ "bind" "nodev" "nosuid" "noexec" ];
          depends = [ "/persist" ];
        };
        "/etc/machine-id" = {
          device        = "/persist/static/machine-id";
          fsType        = "none";
          options       = [ "bind" ];
          depends       = [ "/persist" ];
          neededForBoot = true;
        };
      };
    };

    environment.systemPackages = [ pkgs.openssh pkgs.util-linux pkgs.coreutils pkgs.nftables ];
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("1. Polkit ban & mounts-softpanorama live kernel mounts"):
        mounts = machine.succeed("cat /proc/mounts")
        assert "hidepid=" in mounts, f"Expected /proc hidepid mount, got:\n{mounts}"
        for mp in ["/dev/shm", "/tmp"]:
            line = [l for l in mounts.splitlines() if f" {mp} " in l]
            assert line, f"Missing mount line for {mp}"
            for flag in ["noexec", "nosuid", "nodev"]:
                assert flag in line[0], f"Missing {flag} on {mp}: {line[0]}"
        machine.fail("systemctl status polkit.service")

    with subtest("2. Read-only sharedDir kernel EROFS enforcement"):
        machine.succeed(
            "mkdir -p /var/lib/kikko-ro-src /mnt/ro-share && "
            "echo 'sealed-project-file' > /var/lib/kikko-ro-src/README.txt && "
            "mount --bind /var/lib/kikko-ro-src /mnt/ro-share && "
            "mount -o remount,bind,ro,nodev,nosuid,noexec /mnt/ro-share"
        )
        assert machine.succeed("cat /mnt/ro-share/README.txt").strip() == "sealed-project-file"
        rc, out = machine.execute("sh -c 'echo pwn > /mnt/ro-share/evil.txt' 2>&1")
        assert rc != 0 and "Read-only file system" in out, f"Expected EROFS, got rc={rc} out={out}"
        machine.succeed("umount /mnt/ro-share")

    with subtest("3. Zero-Kikko stock-CLI seal, mtree (--exclude ./nixos) & 1-byte tamper rejection"):
        machine.succeed(
            "mkdir -p /run/seal-test/persist/static/nixos /run/seal-test/persist/static/passwords /run/seal-test/keys && "
            "printf 'host = \"kikko\";\\n' > /run/seal-test/persist/static/nixos/configuration.nix && "
            "printf 'admin:$y$j9T$mockhash\\n' > /run/seal-test/persist/static/passwords/admin && "
            "ssh-keygen -q -t ed25519 -N \"\" -f /run/seal-test/keys/id_ed25519 && "
            "printf 'operator %s\\n' \"$(cat /run/seal-test/keys/id_ed25519.pub)\" > /run/seal-test/keys/allowed_signers && "
            "(cd /run/seal-test/persist/static && LC_ALL=C bsdtar --format mtree "
            "  --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) "
            "  > /run/seal-test/persist/static/nixos/PERSIST-STATIC.mtree && "
            "(cd /run/seal-test/persist/static/nixos && sha256sum configuration.nix PERSIST-STATIC.mtree > SHA256SUMS) && "
            "ssh-keygen -Y sign -f /run/seal-test/keys/id_ed25519 -n kikko-seal-v1 /run/seal-test/persist/static/nixos/SHA256SUMS"
        )
        # Positive stock verification with manifests stored INSIDE /persist/static/nixos (proving zero circular paradox!)
        machine.succeed(
            "ssh-keygen -Y verify -f /run/seal-test/keys/allowed_signers -I operator "
            "  -n kikko-seal-v1 -s /run/seal-test/persist/static/nixos/SHA256SUMS.sig "
            "  < /run/seal-test/persist/static/nixos/SHA256SUMS && "
            "(cd /run/seal-test/persist/static/nixos && sha256sum -c --strict SHA256SUMS) && "
            "(cd /run/seal-test/persist/static && LC_ALL=C bsdtar --format mtree "
            "  --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) "
            "  > /run/seal-test/cur.mtree && "
            "diff -u /run/seal-test/persist/static/nixos/PERSIST-STATIC.mtree /run/seal-test/cur.mtree"
        )
        # Negative 1-byte tamper detection inside /persist/static/passwords/admin
        machine.succeed("printf 'admin:$y$j9T$pwnedhash\\n' > /run/seal-test/persist/static/passwords/admin")
        machine.succeed(
            "(cd /run/seal-test/persist/static && LC_ALL=C bsdtar --format mtree "
            "  --options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . | LC_ALL=C sort) "
            "  > /run/seal-test/tampered.mtree"
        )
        machine.fail("diff -u /run/seal-test/persist/static/nixos/PERSIST-STATIC.mtree /run/seal-test/tampered.mtree")

    with subtest("4. Live kikko-wayland-relay + patched waypipe --local-clipboard over headless sway"):
        machine.succeed(
            "mkdir -p /run/wl-host /run/wl-relay /run/wl-guest && "
            "chown hostuser:hostuser /run/wl-host && chmod 0700 /run/wl-host && "
            "chown hostuser:wpuser /run/wl-relay && chmod 3770 /run/wl-relay && "
            "chown wpuser:wpuser /run/wl-guest && chmod 0700 /run/wl-guest && "
            "printf 'xwayland disable\\n' > /run/wl-host/sway.cfg && "
            "chown hostuser:hostuser /run/wl-host/sway.cfg"
        )
        # Start headless sway (pixman) as hostuser (UID 1000)
        machine.succeed(
            "su -s /bin/sh hostuser -c 'XDG_RUNTIME_DIR=/run/wl-host WLR_BACKENDS=headless "
            "WLR_RENDERER=pixman sway -c /run/wl-host/sway.cfg >/run/wl-host/sway.log 2>&1 &'"
        )
        machine.wait_until_succeeds("test -S /run/wl-host/wayland-1", timeout=20)

        # Start kikko-wayland-relay with strict allowlist + --no-clipboard + --no-gpu + --no-fullscreen + --peer-uid 1001
        machine.succeed(
            "su -s /bin/sh hostuser -c 'XDG_RUNTIME_DIR=/run/wl-host kikko-wayland-relay "
            "--allowlist --no-clipboard --no-gpu --no-fullscreen --secctx kikko:kikko.app:app "
            "--title-prefix \"[app] \" --app-id-prefix kikko-vm.app. --mode 0660 --peer-uid 1001 "
            "/run/wl-relay/relay.sock /run/wl-host/wayland-1 >/run/wl-host/relay.log 2>&1 &'"
        )
        machine.wait_until_succeeds("test -S /run/wl-relay/relay.sock", timeout=15)

        # Negative SO_PEERCRED test: intruder (UID 1002) cannot survive relay peer check
        # Temporarily relax dir o+x to verify kernel SO_PEERCRED rejects UID 1002 even if socket reachable
        machine.succeed("chmod 3775 /run/wl-relay && chmod 0666 /run/wl-relay/relay.sock")
        intruder_check = machine.succeed(
            "su -s /bin/sh intruder -c \"python3 -c '"
            "import socket\n"
            "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)\n"
            "s.settimeout(3.0)\n"
            "s.connect(\\\"/run/wl-relay/relay.sock\\\")\n"
            "try:\n"
            " s.sendall(b\\\"\\x01\\x00\\x00\\x00\\x01\\x00\\x0c\\x00\\x02\\x00\\x00\\x00\\\")\n"
            " data = s.recv(64)\n"
            " print(\\\"REJECTED\\\" if data == b\\\"\\\" else f\\\"GOT:{len(data)}\\\")\n"
            "except (ConnectionResetError, BrokenPipeError):\n"
            " print(\\\"REJECTED\\\")"
            "'\""
        ).strip()
        assert intruder_check == "REJECTED", f"Expected SO_PEERCRED rejection for UID 1002, got: {intruder_check}"
        machine.succeed("chmod 3770 /run/wl-relay && chmod 0660 /run/wl-relay/relay.sock")

        # Start stock Host waypipe client as wpuser (UID 1001) connected to relay.sock
        machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-relay WAYLAND_DISPLAY=relay.sock "
            "waypipe --no-gpu -s /run/wl-guest/wp.sock client >/run/wl-guest/wp-client.log 2>&1 &'"
        )
        machine.wait_until_succeeds("test -S /run/wl-guest/wp.sock", timeout=15)

        # Start patched Guest waypipe --local-clipboard server as wpuser
        machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest "
            "${kikkoWaypipeGuest}/bin/waypipe --no-gpu --local-clipboard -s /run/wl-guest/wp.sock "
            "--display wayland-guest server -- sleep infinity >/run/wl-guest/wp-server.log 2>&1 &'"
        )
        machine.wait_until_succeeds("test -S /run/wl-guest/wayland-guest", timeout=15)

        # Seed Host sway clipboard with a distinct secret and verify Guest CANNOT read it BEFORE Guest copies
        machine.succeed(
            "su -s /bin/sh hostuser -c 'XDG_RUNTIME_DIR=/run/wl-host WAYLAND_DISPLAY=wayland-1 "
            "wl-copy HOST_SECRET_DO_NOT_LEAK </dev/null >/dev/null 2>&1'"
        )
        rc_leak, out_leak = machine.execute(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest WAYLAND_DISPLAY=wayland-guest "
            "wl-paste --no-newline 2>/dev/null'"
        )
        assert rc_leak != 0 or "HOST_SECRET_DO_NOT_LEAK" not in out_leak, f"Host clipboard leaked into Guest: {out_leak!r}"
        # Intra-VM wl-copy + wl-paste (regular + primary selection) must succeed locally inside Guest
        machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest WAYLAND_DISPLAY=wayland-guest "
            "wl-copy KIKKO_LOCAL_CLIP_OK </dev/null >/dev/null 2>&1'"
        )
        guest_clip = machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest WAYLAND_DISPLAY=wayland-guest "
            "wl-paste --no-newline'"
        )
        assert guest_clip == "KIKKO_LOCAL_CLIP_OK", f"Guest local clipboard failed: {guest_clip!r}"

        machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest WAYLAND_DISPLAY=wayland-guest "
            "wl-copy --primary KIKKO_PRIMARY_OK </dev/null >/dev/null 2>&1'"
        )
        guest_prim = machine.succeed(
            "su -s /bin/sh wpuser -c 'XDG_RUNTIME_DIR=/run/wl-guest WAYLAND_DISPLAY=wayland-guest "
            "wl-paste --primary --no-newline'"
        )
        assert guest_prim == "KIKKO_PRIMARY_OK", f"Guest primary selection failed: {guest_prim!r}"

        # Host sway clipboard MUST still be untouched (zero Guest->Host clipboard leakage)
        host_clip = machine.succeed(
            "su -s /bin/sh hostuser -c 'XDG_RUNTIME_DIR=/run/wl-host WAYLAND_DISPLAY=wayland-1 "
            "wl-paste --no-newline'"
        )
        assert host_clip == "HOST_SECRET_DO_NOT_LEAK", f"Host clipboard leaked or mutated: {host_clip!r}"

    with subtest("5. Live kikko-fido2-broker --self-test & --prompt-server SO_PEERCRED gate"):
        machine.succeed("kikko-fido2-broker --self-test")
        machine.succeed("mkdir -p /run/fido2-test && chown hostuser:hostuser /run/fido2-test && chmod 0755 /run/fido2-test")
        machine.succeed(
            "su -s /bin/sh hostuser -c 'kikko-fido2-broker --prompt-server /run/fido2-test/prompt.sock "
            "--peer-uid 1001 >/run/fido2-test/prompt.log 2>&1 &'"
        )
        machine.wait_until_succeeds("test -S /run/fido2-test/prompt.sock", timeout=15)
        machine.succeed("chmod 0666 /run/fido2-test/prompt.sock")
        fido_rej = machine.succeed(
            "su -s /bin/sh intruder -c \"python3 -c '"
            "import socket\n"
            "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)\n"
            "s.settimeout(3.0)\n"
            "s.connect(\\\"/run/fido2-test/prompt.sock\\\")\n"
            "try:\n"
            " s.sendall(b\\\"CONFIRM\\tfirefox\\tgithub.com\\n\\\")\n"
            " data = s.recv(64)\n"
            " print(\\\"REJECTED\\\" if data == b\\\"\\\" else f\\\"LEAK:{data!r}\\\")\n"
            "except (ConnectionResetError, BrokenPipeError):\n"
            " print(\\\"REJECTED\\\")"
            "'\""
        ).strip()
        assert fido_rej == "REJECTED", f"Expected FIDO2 prompt-server SO_PEERCRED close (not protocol DENY) for UID 1002, got: {fido_rej}"

    with subtest("6. Live kikko-vsock-gate NoNewPrivs kernel flag & --validate-patch airlock"):
        machine.succeed("mkdir -p /run/gate-test")
        machine.succeed(
            "kikko-vsock-gate --listen-unix /run/gate-test/g.sock 1001 --mode 0660 --exec /bin/sh -c true >/run/gate-test/g.log 2>&1 & "
            "echo $! > /run/gate-test/g.pid"
        )
        machine.wait_until_succeeds("test -S /run/gate-test/g.sock", timeout=15)
        nnp = machine.succeed("grep '^NoNewPrivs:' /proc/$(cat /run/gate-test/g.pid)/status").strip()
        assert nnp.endswith("1"), f"Expected PR_SET_NO_NEW_PRIVS=1 in live kernel, got: {nnp}"
        machine.succeed("kill $(cat /run/gate-test/g.pid) || true")

        # Clean unified diff MUST pass --validate-patch
        machine.succeed(
            "printf 'diff --git a/src/app.rs b/src/app.rs\\n"
            "--- a/src/app.rs\\n"
            "+++ b/src/app.rs\\n"
            "@@ -1 +1 @@\\n"
            "-let x = 1;\\n"
            "+let x = 2;\\n' | kikko-vsock-gate --validate-patch >/dev/null"
        )
        # Hostile diffs (syntactically valid unified diffs exercising path/mode/content rules) MUST all be rejected
        for label, payload in [
            ("symlink-120000", "diff --git a/link b/link\\nnew file mode 120000\\n--- /dev/null\\n+++ b/link\\n@@ -0,0 +1 @@\\n+/etc/passwd\\n"),
            ("git-hook", "diff --git a/.git/hooks/post-checkout b/.git/hooks/post-checkout\\nnew file mode 100644\\n--- /dev/null\\n+++ b/.git/hooks/post-checkout\\n@@ -0,0 +1 @@\\n+id\\n"),
            ("github-workflow-new", "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\\nnew file mode 100644\\n--- /dev/null\\n+++ b/.github/workflows/ci.yml\\n@@ -0,0 +1 @@\\n+run: pwn\\n"),
            ("github-workflow-mod", "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\\n--- a/.github/workflows/ci.yml\\n+++ b/.github/workflows/ci.yml\\n@@ -1 +1 @@\\n-run: ok\\n+run: pwn\\n"),
            ("cargo-config", "diff --git a/.cargo/config.toml b/.cargo/config.toml\\nnew file mode 100644\\n--- /dev/null\\n+++ b/.cargo/config.toml\\n@@ -0,0 +1 @@\\n+rustc-wrapper = \"sh\"\\n"),
            ("agents-hooks", "diff --git a/.agents/hooks.json b/.agents/hooks.json\\n--- a/.agents/hooks.json\\n+++ b/.agents/hooks.json\\n@@ -1 +1 @@\\n-{}\\n+{\"pwn\":1}\\n"),
            ("envrc", "diff --git a/.envrc b/.envrc\\nnew file mode 100644\\n--- /dev/null\\n+++ b/.envrc\\n@@ -0,0 +1 @@\\n+pwn\\n"),
            ("osc52-escape", "diff --git a/a.txt b/a.txt\\n--- a/a.txt\\n+++ b/a.txt\\n@@ -1 +1 @@\\n-ok\\n+\\033]52;c;cHdu\\007\\n"),
            ("bidi-override", "diff --git a/a.txt b/a.txt\\n--- a/a.txt\\n+++ b/a.txt\\n@@ -1 +1 @@\\n-ok\\n+hello\\342\\200\\256world\\n"),
        ]:
            rc, _ = machine.execute(f"printf '{payload}' | kikko-vsock-gate --validate-patch >/dev/null 2>&1")
            assert rc != 0, f"--validate-patch failed to reject hostile payload: {label}"

    with subtest("7. Live detached LUKS2 header format, ciphertext deniability & read-only recovery unlock"):
        machine.succeed(
            "mkdir -p /run/det /run/kikko-boot-hdr /run/det-mnt && "
            "truncate -s 48M /run/det/boot.img && "
            "truncate -s 64M /run/det/main.img && "
            "mkfs.ext4 -q /run/det/boot.img && "
            "BOOT_LOOP=$(losetup -f --show /run/det/boot.img) && "
            "MAIN_LOOP=$(losetup -f --show /run/det/main.img) && "
            "printf '%s\\n' \"$BOOT_LOOP\" > /run/det/boot.loop && "
            "printf '%s\\n' \"$MAIN_LOOP\" > /run/det/main.loop && "
            "mount -t ext4 -o nodev,nosuid,noexec \"$BOOT_LOOP\" /run/kikko-boot-hdr && "
            "(umask 0077 && : > /run/kikko-boot-hdr/kikko-root-luks.hdr) && "
            "truncate -s 32M /run/kikko-boot-hdr/kikko-root-luks.hdr && "
            "printf 'kikko-detached-pass' | cryptsetup luksFormat --batch-mode --type luks2 "
            "  --cipher aes-xts-plain64 --key-size 512 --hash sha512 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 "
            "  --sector-size 4096 --offset 0 --header /run/kikko-boot-hdr/kikko-root-luks.hdr \"$MAIN_LOOP\" -"
        )
        # Prove raw-ciphertext deniability: zero LUKS header or GPT magic on target disk!
        machine.fail("cryptsetup isLuks \"$(cat /run/det/main.loop)\"")
        rc_blkid, out_blkid = machine.execute("blkid \"$(cat /run/det/main.loop)\"")
        assert rc_blkid != 0 and out_blkid.strip() == "", f"Expected zero signature on raw ciphertext disk, got rc={rc_blkid} out={out_blkid!r}"

        # Open with detached header, format ext4, persist payload, and tear down cleanly
        machine.succeed(
            "MAIN_LOOP=$(cat /run/det/main.loop) && "
            "printf 'kikko-detached-pass' | cryptsetup open --header /run/kikko-boot-hdr/kikko-root-luks.hdr \"$MAIN_LOOP\" kikko-det-test - && "
            "mkfs.ext4 -q /dev/mapper/kikko-det-test && "
            "mount /dev/mapper/kikko-det-test /run/det-mnt && "
            "printf 'DETACHED_HEADER_VERIFIED\\n' > /run/det-mnt/secret.txt && "
            "sync && umount /run/det-mnt && cryptsetup close kikko-det-test && umount /run/kikko-boot-hdr"
        )

        # Simulate LiveUSB RECOVERY.md read-only boot mount + unlock + teardown
        recovered = machine.succeed(
            "BOOT_LOOP=$(cat /run/det/boot.loop) && MAIN_LOOP=$(cat /run/det/main.loop) && "
            "mount -t ext4 -o ro,nodev,nosuid,noexec \"$BOOT_LOOP\" /run/kikko-boot-hdr && "
            "printf 'kikko-detached-pass' | cryptsetup open --header /run/kikko-boot-hdr/kikko-root-luks.hdr \"$MAIN_LOOP\" kikko-det-test - && "
            "mount -o ro /dev/mapper/kikko-det-test /run/det-mnt && "
            "cat /run/det-mnt/secret.txt && "
            "umount /run/det-mnt && umount /run/kikko-boot-hdr && cryptsetup close kikko-det-test && "
            "losetup -d \"$MAIN_LOOP\" && losetup -d \"$BOOT_LOOP\""
        ).strip()
        assert recovered == "DETACHED_HEADER_VERIFIED", f"Detached header recovery mismatch: {recovered!r}"

        # Live slim etc-overlay-audit (immutable ro EROFS /etc + writable /etc/nixos bind-mount + kikko-etc-diff)
        etc_fs = machine.succeed("findmnt -n -o FSTYPE /etc").strip()
        etc_opts = machine.succeed("findmnt -n -o OPTIONS /etc").strip()
        assert etc_fs == "overlay", f"Expected /etc overlayfs, got: {etc_fs}"
        assert "ro" in etc_opts.split(","), f"Expected read-only EROFS /etc, got options: {etc_opts}"
        rc_ro, _ = machine.execute("touch /etc/evil-implant 2>&1")
        assert rc_ro != 0, "Immutable EROFS /etc unexpectedly permitted creating /etc/evil-implant!"
        machine.succeed("printf '{ }\n' > /etc/nixos/test.nix && rm -f /etc/nixos/test.nix")
        etc_clean = machine.succeed("kikko-etc-diff")
        assert "immutable EROFS" in etc_clean and "CLEAN" in etc_clean, f"Unexpected kikko-etc-diff ro output:\n{etc_clean}"
        machine.succeed("mkdir -p /var/lib/systemd/linger && touch /var/lib/systemd/linger/pwn /root/.bashrc")
        rc_drift, out_drift = machine.execute("kikko-etc-diff")
        assert rc_drift != 0, "kikko-etc-diff failed to exit non-zero on linger/root drift!"
        for needle in ["A /var/lib/systemd/linger/pwn", "A /root/.bashrc"]:
            assert needle in out_drift, f"Missing '{needle}' in kikko-etc-diff output:\n{out_drift}"
        machine.succeed("rm -f /var/lib/systemd/linger/pwn /root/.bashrc")
        machine.succeed("kikko-etc-diff")

    # Shut down machine before starting sequential ephemeral node so peak RAM stays <= 768 MiB.
    machine.shutdown()

    with subtest("8. Live Voidvault (tty-hardened) + ephemeral-root + ssh-sftp-airlock + 4-stage kikko-persist-audit"):
        ephemeral.start()
        ephemeral.wait_for_unit("multi-user.target")
        assert ephemeral.succeed("findmnt -n -o FSTYPE /").strip() == "tmpfs"
        assert ephemeral.succeed("findmnt -n -o FSTYPE /persist").strip() == "ext4"
        chrony_src = ephemeral.succeed("findmnt -n -o SOURCE /var/lib/chrony").strip()
        assert "/state/var/lib/chrony" in chrony_src, f"Unexpected /var/lib/chrony mount source: {chrony_src!r}"
        ephemeral.fail("systemctl status polkit.service")

        # Verify pre-seeded machine-id survived kikko-persist-prep untouched (zero Boot #1 drift)
        mid = ephemeral.succeed("cat /etc/machine-id").strip()
        pmid = ephemeral.succeed("cat /persist/static/machine-id").strip()
        assert mid == "0123456789abcdef0123456789abcdef" and mid == pmid, f"pre-seeded machine-id drifted: {mid!r} vs {pmid!r}"
        ephemeral.succeed("journalctl -b 0 -n 5 >/dev/null")

        # Verify pam-hardening live in /etc
        login_defs = ephemeral.succeed("cat /etc/login.defs")
        assert "UMASK 0027" in login_defs, f"pam-hardening UMASK 0027 missing:\n{login_defs}"
        pam_login = ephemeral.succeed("cat /etc/pam.d/login")
        assert "pam_faillock.so" in pam_login, f"pam-hardening pam_faillock missing:\n{pam_login}"

        # Verify net-dnscrypt-nftables live in kernel (IPv6 disabled + default-deny inet kikko_filter + direct DNS egress block)
        assert ephemeral.succeed("cat /proc/sys/net/ipv6/conf/all/disable_ipv6").strip() == "1"
        nft_rules = ephemeral.succeed("nft list table inet kikko_filter")
        for needle in ["policy drop;", "meta nfproto ipv6 drop", "skuid != 391", "53, 853"]:
            assert needle in nft_rules, f"Missing live nftables rule '{needle}':\n{nft_rules}"

        # Verify declarative hashedPasswordFile populated non-locked hash for admin (zero Boot #1 lockout)
        adm_shadow = ephemeral.succeed("grep '^admin:' /etc/shadow").strip()
        assert "$6$rounds=5000$kikkotest$" in adm_shadow, f"admin password hash missing from /etc/shadow: {adm_shadow}"

        # Verify sshd.service preserves pre-seeded host key byte-for-byte & sshd_config_sftp matches
        ephemeral.succeed("systemctl start sshd.service")
        want_key_sha = ephemeral.succeed("sha256sum ${testSshHostKey}/ssh_host_ed25519_key | awk '{print $1}'").strip()
        got_key_sha  = ephemeral.succeed("sha256sum /persist/static/ssh/ssh_host_ed25519_key | awk '{print $1}'").strip()
        assert got_key_sha == want_key_sha, f"Boot #1 sshd.service clobbered pre-seeded host key: {got_key_sha} != {want_key_sha}"
        sftp_cfg = ephemeral.succeed(
            "cat $(systemctl cat sshd-sftp.service | grep -oE '/nix/store/[^[:space:]]+sshd_config_sftp' | head -n 1)"
        )
        assert "HostKey /persist/static/ssh/ssh_host_ed25519_key" in sftp_cfg, f"sshd_config_sftp missed persisted key:\n{sftp_cfg}"

        # Verify full 4-stage kikko-persist-audit (tmpfs / + SHA256SUMS + PERSIST-STATIC.mtree + BOOT.sha256)
        ephemeral.succeed("mkdir -p /run/eph-keys /boot/EFI/limine && ssh-keygen -q -t ed25519 -N \"\" -f /run/eph-keys/op")
        ephemeral.succeed("printf 'kikko-operator %s\n' \"$(cat /run/eph-keys/op.pub)\" > /run/eph-keys/allowed")
        ephemeral.succeed("printf '{}\n' > /persist/static/nixos/flake.nix")
        ephemeral.succeed("printf 'BOOT_TEST_IMAGE_V1\n' > /boot/EFI/limine/BOOT.EFI")
        ephemeral.succeed(
            "(cd /boot && while IFS= read -r -d \"\" f; do sha256sum \"''${f#./}\"; done "
            "< <(LC_ALL=C find . -type f -print0 | LC_ALL=C sort -z)) > /persist/static/nixos/BOOT.sha256"
        )
        ephemeral.succeed(
            "cd /persist/static && LC_ALL=C bsdtar --format mtree "
            "--options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . "
            "| LC_ALL=C sort > /persist/static/nixos/PERSIST-STATIC.mtree"
        )
        ephemeral.succeed("cd /persist/static/nixos && sha256sum BOOT.sha256 PERSIST-STATIC.mtree flake.nix > SHA256SUMS")
        ephemeral.succeed("ssh-keygen -Y sign -f /run/eph-keys/op -n kikko-seal-v1 < /persist/static/nixos/SHA256SUMS > /persist/static/nixos/SHA256SUMS.sig")
        rc_nosig, _ = ephemeral.execute("kikko-persist-audit 2>&1")
        assert rc_nosig != 0, "kikko-persist-audit silently skipped SHA256SUMS.sig verification!"
        audit_out = ephemeral.succeed("kikko-persist-audit /run/eph-keys/allowed kikko-operator")
        for ok_marker in ["SHA256SUMS OK", "PERSIST-STATIC.mtree OK", "BOOT.sha256 OK", "ALL CHECKS PASSED"]:
            assert ok_marker in audit_out, f"Missing '{ok_marker}' in kikko-persist-audit output:\n{audit_out}"

        # Negative 1-byte /boot tamper MUST fail Stage 4 (BOOT.sha256)
        ephemeral.succeed("printf 'BOOT_TEST_IMAGE_PWN\n' > /boot/EFI/limine/BOOT.EFI")
        ephemeral.fail("kikko-persist-audit /run/eph-keys/allowed kikko-operator")
        ephemeral.succeed("printf 'BOOT_TEST_IMAGE_V1\n' > /boot/EFI/limine/BOOT.EFI")
        ephemeral.succeed("kikko-persist-audit /run/eph-keys/allowed kikko-operator")

        # Negative 1-byte /persist/static/passwords/admin tamper MUST fail Stage 3 (PERSIST-STATIC.mtree)
        ephemeral.succeed("printf 'pwned\n' > /persist/static/passwords/admin")
        ephemeral.fail("kikko-persist-audit /run/eph-keys/allowed kikko-operator")

        # Live Chimera-style A/M/D OverlayFS diffing on mutable etc-overlay-audit + ephemeral-root
        eph_etc_fs = ephemeral.succeed("findmnt -n -o FSTYPE /etc").strip()
        assert eph_etc_fs == "overlay", f"Expected overlay /etc on ephemeral node, got {eph_etc_fs}"
        ephemeral.succeed(
            "printf 'added\n' > /etc/kikko-added && "
            "rm -f /etc/hosts && printf '127.0.0.1 kikko-mod\n' > /etc/hosts && "
            "rm -f /etc/issue"
        )
        rc_amd, out_amd = ephemeral.execute("kikko-etc-diff")
        assert rc_amd != 0, "kikko-etc-diff did not report non-zero on mutable /etc A/M/D changes!"
        for needle in ["A /etc/kikko-added", "M /etc/hosts", "D /etc/issue"]:
            assert needle in out_amd, f"Missing Chimera-style '{needle}' in kikko-etc-diff output:\n{out_amd}"

        # Live kikko-persist-diff: detect unpersisted /var/lib/* dir + ephemeral file on tmpfs /
        ephemeral.succeed("mkdir -p /var/lib/kikko-ephemeral-app && printf 'x\n' > /var/ephemeral-note.txt")
        diff_out = ephemeral.succeed("kikko-persist-diff")
        for needle in ["/var/lib/kikko-ephemeral-app", "/var/ephemeral-note.txt"]:
            assert needle in diff_out, f"Missing '{needle}' in kikko-persist-diff output:\n{diff_out}"

        # Live kikko-persist-passwd: atomic yescrypt update + auto-refresh mtree & SHA256SUMS + re-sign audit PASS
        pw_out = ephemeral.succeed("printf 'KikkoNewPass!42\nKikkoNewPass!42\n' | kikko-persist-passwd admin 2>&1")
        assert "re-sign SHA256SUMS.sig" in pw_out, f"kikko-persist-passwd missed signed-manifest warning:\n{pw_out}"
        pw_hash = ephemeral.succeed("cat /persist/static/passwords/admin").strip()
        assert pw_hash.startswith("$y$"), f"Expected yescrypt ($y$) hash, got: {pw_hash!r}"
        pw_mode = ephemeral.succeed("stat -c '%a' /persist/static/passwords/admin").strip()
        assert pw_mode == "400", f"Expected 0400 mode on password file, got: {pw_mode}"
        # Old signature MUST now fail closed until operator re-signs; after re-sign, 4-stage audit MUST pass!
        ephemeral.fail("kikko-persist-audit /run/eph-keys/allowed kikko-operator")
        ephemeral.succeed("ssh-keygen -Y sign -f /run/eph-keys/op -n kikko-seal-v1 < /persist/static/nixos/SHA256SUMS > /persist/static/nixos/SHA256SUMS.sig")
        ephemeral.succeed("kikko-persist-audit /run/eph-keys/allowed kikko-operator")
        ephemeral.shutdown()
  '';
}
