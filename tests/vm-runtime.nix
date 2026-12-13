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
  7. Detached LUKS2 header live kernel round-trip: formats a partitionless
     raw-ciphertext block image with `--offset 0 --header` staged on a separate
     boot volume, proves zero LUKS/GPT magic on the ciphertext disk (`isLuks`
     fails, `blkid` empty), mounts ext4, tears down, and verifies read-only
     LiveUSB recovery unlock.
  8. `ephemeral-root` + `ssh-sftp-airlock` + `hashedPasswordFile`: sequential second
     booted VM proving RAM `tmpfs` `/`, `/persist` backing store, persisted
     `machine-id`, non-locked declarative password hash, `sshd_config_sftp` host-key
     parity, and fail-closed `kikko-persist-audit`.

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
pkgs.testers.runNixOSTest {
  name = "kikko-vm-runtime";

  nodes.machine = { pkgs, ... }: {
    imports = [
      bricks.polkit-ban
      bricks.mounts-softpanorama
    ];

    # Conservative VM footprint so concurrent host workloads remain responsive.
    virtualisation = {
      memorySize = 768;
      cores      = 2;
      graphics   = false;
      # NixOS's qemu-vm.nix overrides `fileSystems` via `mkVMOverride`; mirror
      # mounts-softpanorama's hardened `/tmp` mount into the VM so it runs live.
      fileSystems."/tmp" = {
        device  = "tmpfs";
        fsType  = "tmpfs";
        options = [ "mode=1777" "strictatime" "nosuid" "nodev" "size=25%" "noexec" ];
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
  # proving live `ephemeral-root` + `ssh-sftp-airlock` + `hashedPasswordFile` boot semantics.
  nodes.ephemeral = { pkgs, lib, ... }: {
    imports = [
      bricks.polkit-ban
      bricks.ssh-sftp-airlock
      bricks.ephemeral-root
    ];

    kikko.bricks.ephemeralRoot = {
      layout           = "custom";
      persistMachineId = true;
    };
    kikko.bricks.sshSftpAirlock = {
      enableSftpDropbox = true;
      allowedUsers      = [ "admin" ];
    };

    # Seed declarative hashedPasswordFile before Stage-2 user activation inside initrd.
    boot.initrd.systemd.services.kikko-test-seed-pw = {
      description = "Seed Declarative Password Hash for Live Ephemeral-Root Test";
      wantedBy    = [ "initrd-fs.target" ];
      after       = [ "kikko-persist-prep.service" ];
      before      = [ "initrd-fs.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        printf '%s\n' '$6$rounds=5000$kikkotest$abcdefghijklmnopqrstuvwxyz0123456789' > /sysroot/persist/static/passwords/admin
        chmod 0400 /sysroot/persist/static/passwords/admin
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
        "/etc/machine-id" = {
          device        = "/persist/static/machine-id";
          fsType        = "none";
          options       = [ "bind" ];
          depends       = [ "/persist" ];
          neededForBoot = true;
        };
      };
    };

    environment.systemPackages = [ pkgs.openssh pkgs.util-linux pkgs.coreutils ];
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

    # Shut down machine before starting sequential ephemeral node so peak RAM stays <= 768 MiB.
    machine.shutdown()

    with subtest("8. Live ephemeral-root + ssh-sftp-airlock + hashedPasswordFile boot verification"):
        ephemeral.start()
        ephemeral.wait_for_unit("multi-user.target")
        assert ephemeral.succeed("findmnt -n -o FSTYPE /").strip() == "tmpfs"
        assert ephemeral.succeed("findmnt -n -o FSTYPE /persist").strip() == "ext4"
        mid = ephemeral.succeed("cat /etc/machine-id").strip()
        pmid = ephemeral.succeed("cat /persist/static/machine-id").strip()
        assert len(mid) == 32 and mid == pmid, f"machine-id not persisted cleanly: {mid!r} vs {pmid!r}"
        ephemeral.succeed("journalctl -b 0 -n 5 >/dev/null")

        # Verify declarative hashedPasswordFile populated non-locked hash for admin (zero Boot #1 lockout)
        adm_shadow = ephemeral.succeed("grep '^admin:' /etc/shadow").strip()
        assert "$6$rounds=5000$kikkotest$" in adm_shadow, f"admin password hash missing from /etc/shadow: {adm_shadow}"

        # Verify ephemeral-root won services.openssh.hostKeys over ssh-sftp-airlock & sshd_config_sftp matches
        ephemeral.succeed("systemctl start sshd.service")
        ephemeral.succeed("test -s /persist/static/ssh/ssh_host_ed25519_key")
        sftp_cfg = ephemeral.succeed(
            "cat $(systemctl cat sshd-sftp.service | grep -oE '/nix/store/[^[:space:]]+sshd_config_sftp' | head -n 1)"
        )
        assert "HostKey /persist/static/ssh/ssh_host_ed25519_key" in sftp_cfg, f"sshd_config_sftp missed persisted key:\n{sftp_cfg}"

        # Verify kikko-persist-audit fails closed if SHA256SUMS.sig exists without allowed_signers, and passes with it
        ephemeral.succeed("mkdir -p /run/eph-keys && ssh-keygen -q -t ed25519 -N \"\" -f /run/eph-keys/op")
        ephemeral.succeed("printf 'kikko-operator %s\n' \"$(cat /run/eph-keys/op.pub)\" > /run/eph-keys/allowed")
        ephemeral.succeed("printf '{}\n' > /persist/static/nixos/flake.nix")
        ephemeral.succeed(
            "cd /persist/static && LC_ALL=C bsdtar --format mtree "
            "--options '!all,type,uid,gid,mode,link,sha256digest' --exclude './nixos' -cf - . "
            "| LC_ALL=C sort > /persist/static/nixos/PERSIST-STATIC.mtree"
        )
        ephemeral.succeed("cd /persist/static/nixos && sha256sum flake.nix PERSIST-STATIC.mtree > SHA256SUMS")
        ephemeral.succeed("ssh-keygen -Y sign -f /run/eph-keys/op -n kikko-seal-v1 < /persist/static/nixos/SHA256SUMS > /persist/static/nixos/SHA256SUMS.sig")
        rc_nosig, _ = ephemeral.execute("kikko-persist-audit 2>&1")
        assert rc_nosig != 0, "kikko-persist-audit silently skipped SHA256SUMS.sig verification!"
        ephemeral.succeed("kikko-persist-audit /run/eph-keys/allowed kikko-operator")
        ephemeral.shutdown()
  '';
}
