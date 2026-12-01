# modules/cli/vm-tools.nix
# =============================================================================
# Kikko Unprivileged Host VM Shells, Wayland GUI, Brokers & Completions
# =============================================================================
/**
  Defines Kikko's unprivileged Host VM interaction CLIs (`vmshell`, `vmfind`/`vmf`,
  `vmgui`, `kikko-broker`, `kikko-clip`, and Bash/Fish vendor completions),
  delegating runtime logic to the static-PIE `musl` `kikko-vm-cli` multicall binary.

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ pkgs
, lib
, vmIds
, normalizedVms
, normalizedAppVms
}:

let
  /**
    Unprivileged Host console attachment CLI (`vmshell`) connecting over `virtio-console`
    Unix sockets (`hvc0` for `devUser`, `hvc1` with `--admin` for `adminUser`),
    backed by static-PIE `musl` `kikko-vm-cli` (`ioctl(TIOCGWINSZ)` + raw-TTY
    `AF_UNIX` bridge with `Ctrl+]` detach, zero `socat` / zero Bash).

    # Type

    ```nix
    Derivation
    ```
  */
  vmshellCli = pkgs.runCommand "vmshell" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/vmshell"
  '';

  /**
    Interactive fuzzy VM finder and action launcher (`vmfind` and `vmf` alias)
    supporting both terminal `fzf` preview mode and Hyprland Fuzzel (`--gui`) mode,
    reading structured `/etc/kikko/vms/*.json` manifests via static-PIE Rust `kikko-vm-cli`.

    # Type

    ```nix
    Derivation
    ```
  */
  vmfindCli = pkgs.runCommand "kikko-vmfind" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/vmfind"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/vmf"
  '';

  /**
    Unprivileged Host Wayland GUI forwarding listener (`vmgui`) running `waypipe --vsock`
    client alongside mediated audio, CTAPHID, and `--no-clipboard` security-context
    Wayland relay sidecars supervised directly by static-PIE `kikko-vm-cli`.

    # Type

    ```nix
    Derivation
    ```
  */
  vmguiCli = pkgs.runCommand "vmgui" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/vmgui"
  '';

  /**
    Systemd `--user` supervised Host sidecar manager (`kikko-vm-sidecar`) managing
    audio, FIDO2, Wayland relay, and CID-verified `waypipe` per VM inside a single
    cgroup (`KillMode=control-group`, `PartOf=kikko-hyprland-session.target`).

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoVmSidecarCli = pkgs.runCommand "kikko-vm-sidecar" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/kikko-vm-sidecar"
  '';

  /**
    Mediated Host cross-realm URL broker (`kikko-broker`) listening directly on
    `AF_VSOCK` port `9900` (and Cloud Hypervisor `vsock.sock_9900` UNIX sockets)
    inside static-PIE `kikko-vm-cli`, authenticating peer VMs strictly via kernel
    `struct sockaddr_vm` `svm_cid`, validating `http(s)://` URLs, prompting via
    monochrome `fuzzel --dmenu`, and dispatching approved URLs to `kikko-app firefox`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoBrokerCli = pkgs.runCommand "kikko-broker" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/kikko-broker"
  '';

  /**
    Explicit Host-to-Guest and Guest-to-Host clipboard bridge (`kikko-clip`) over
    direct `AF_VSOCK` (`socket(2)`/`connect(2)`, strictly bounded 4 MiB in-memory
    streaming with zero `/tmp` tempfiles and zero `socat`), backed by static-PIE
    `kikko-vm-cli`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoClipCli = pkgs.runCommand "kikko-clip" {} ''
    mkdir -p "$out/bin"
    ln -s "${pkgs.kikko-ipc-helpers}/bin/kikko-vm-cli" "$out/bin/kikko-clip"
  '';

  appCompletionWords = lib.concatStringsSep " " (lib.concatMap (v: [ v.shortAlias v.appKey ]) normalizedAppVms);
  vmCompletionWords  = lib.concatStringsSep " " (lib.unique (vmIds ++ map (v: v.groupKey) normalizedVms));
  fishVmCompletionLines = cmd:
    lib.concatMapStringsSep "\n" (vm:
      "complete -c ${cmd} -f -a ${lib.escapeShellArg vm.id} -d ${lib.escapeShellArg "[${vm.name}] ${vm.description}"}"
    ) normalizedVms;

  /**
    Bash and Fish tab-completion scripts for `vmshell`, `vmfind` / `vmf`, `vmgui`,
    `kikko-clip`, `kikko-broker`, `ai-vm-ctl`, `kikko-ctl`, `kikko-ssh`, `kikko-sftp`,
    `kikko-docs`, `kikko-doctor`, `kikko-capture`, `kikko-osd`, `kikko-nightlight`,
    and `kikko-caffeine`.

    # Type

    ```nix
    Derivation
    ```
  */
  kikkoVmCompletions = pkgs.runCommand "kikko-vm-completions" {} ''
    mkdir -p "$out/share/bash-completion/completions" "$out/share/fish/vendor_completions.d"

    cat > "$out/share/bash-completion/completions/vmshell" <<'EOF'
_kikko_vmshell_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  local vms="${vmCompletionWords} --admin --resize --auto-start --nth --help"
  COMPREPLY=($(compgen -W "$vms" -- "$cur"))
}
complete -F _kikko_vmshell_complete vmshell
EOF
    cat > "$out/share/bash-completion/completions/vmgui" <<'EOF'
_kikko_vmgui_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "${vmCompletionWords} --help" -- "$cur"))
}
complete -F _kikko_vmgui_complete vmgui
EOF
    cat > "$out/share/bash-completion/completions/ai-vm-ctl" <<'EOF'
_kikko_ai_vm_ctl_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "list start stop restart restart-updated status logs checkpoint rollback checkpoint-rm checkpoints" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "all ${vmCompletionWords}" -- "$cur"))
  fi
}
complete -F _kikko_ai_vm_ctl_complete ai-vm-ctl
EOF
    cat > "$out/share/bash-completion/completions/kikko-app" <<'EOF'
_kikko_app_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "${appCompletionWords} list status shell stop restart restart-updated checkpoint rollback checkpoint-rm checkpoints --help" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "${appCompletionWords}" -- "$cur"))
  fi
}
complete -F _kikko_app_complete kikko-app
EOF
    cat > "$out/share/bash-completion/completions/kikko-docs" <<'EOF'
_kikko_docs_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "--html --browser --list --help index README AGENTS vm-profiles languages-and-editor nix-and-hjem cross-compilation agentic-workflow lib guests modules" -- "$cur"))
}
complete -F _kikko_docs_complete kikko-docs
EOF
    cat > "$out/share/bash-completion/completions/kikko-doctor" <<'EOF'
_kikko_doctor_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "--quick --json --help" -- "$cur"))
}
complete -F _kikko_doctor_complete kikko-doctor
EOF
    cat > "$out/share/bash-completion/completions/kikko-ctl" <<'EOF'
_kikko_ctl_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "tui status wifi ssh sftp lan tmp vm app snapshot doctor docs --help" -- "$cur"))
  elif [ "$COMP_CWORD" -eq 2 ] && [ "''${COMP_WORDS[1]}" = "wifi" ]; then
    COMPREPLY=($(compgen -W "status scan list connect cli" -- "$cur"))
  elif [ "$COMP_CWORD" -eq 2 ] && { [ "''${COMP_WORDS[1]}" = "ssh" ] || [ "''${COMP_WORDS[1]}" = "sftp" ]; }; then
    COMPREPLY=($(compgen -W "status up down toggle window reload" -- "$cur"))
  elif [ "$COMP_CWORD" -eq 2 ] && [ "''${COMP_WORDS[1]}" = "lan" ]; then
    COMPREPLY=($(compgen -W "status up down toggle window" -- "$cur"))
  elif [ "$COMP_CWORD" -eq 2 ] && [ "''${COMP_WORDS[1]}" = "tmp" ]; then
    COMPREPLY=($(compgen -W "status window up exec down noexec toggle" -- "$cur"))
  elif [ "$COMP_CWORD" -eq 2 ] && [ "''${COMP_WORDS[1]}" = "app" ]; then
    COMPREPLY=($(compgen -W "status list launch shell stop restart restart-updated checkpoint rollback checkpoint-rm checkpoints" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "${vmCompletionWords} ${appCompletionWords} list status start stop restart checkpoint rollback checkpoint-rm checkpoints shell gui launch create localsend syncthing all" -- "$cur"))
  fi
}
complete -F _kikko_ctl_complete kikko-ctl
EOF
    cat > "$out/share/bash-completion/completions/kikko-tmp" <<'EOF'
_kikko_tmp_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "status window up exec down noexec toggle --help" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "--ttl 15m 30m 1h 2h" -- "$cur"))
  fi
}
complete -F _kikko_tmp_complete kikko-tmp
EOF
    cat > "$out/share/bash-completion/completions/kikko-lan" <<'EOF'
_kikko_lan_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "status window up down toggle --help" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "localsend syncthing all --ttl 15m 30m 1h 2h" -- "$cur"))
  fi
}
complete -F _kikko_lan_complete kikko-lan
EOF
    cat > "$out/share/bash-completion/completions/kikko-win-vm" <<'EOF'
_kikko_win_vm_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "init install eject-iso rdp console offline online checkpoint start stop restart status list --help" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "ux --disk --rdp-port --vnc-port --user --no-clipboard" -- "$cur"))
  fi
}
complete -F _kikko_win_vm_complete kikko-win-vm
EOF
    cat > "$out/share/bash-completion/completions/kikko-ssh" <<'EOF'
_kikko_ssh_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "status up down toggle window reload --ttl 15m 30m 1h 2h --help" -- "$cur"))
}
complete -F _kikko_ssh_complete kikko-ssh kikko-sftp
EOF
    ln -sf kikko-ssh "$out/share/bash-completion/completions/kikko-sftp"
    cat > "$out/share/bash-completion/completions/kikko-capture" <<'EOF'
_kikko_capture_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "region annotate window screen record color" -- "$cur"))
}
complete -F _kikko_capture_complete kikko-capture
EOF
    cat > "$out/share/bash-completion/completions/kikko-clip" <<'EOF'
_kikko_clip_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  if [ "$COMP_CWORD" -eq 1 ]; then
    COMPREPLY=($(compgen -W "push pull --help" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "${vmCompletionWords} ${appCompletionWords} --gui --help" -- "$cur"))
  fi
}
complete -F _kikko_clip_complete kikko-clip
EOF
    cat > "$out/share/bash-completion/completions/kikko-broker" <<'EOF'
_kikko_broker_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "daemon --self-test --help" -- "$cur"))
}
complete -F _kikko_broker_complete kikko-broker
EOF

    cat > "$out/share/fish/vendor_completions.d/vmshell.fish" <<'EOF'
complete -c vmshell -f
${fishVmCompletionLines "vmshell"}
complete -c vmshell -s a -l admin      -d "Attach to Guest administrator console (hvc1)"
complete -c vmshell -s r -l resize     -d "Synchronize Guest TTY dimensions with terminal"
complete -c vmshell -l auto-start      -d "Start Sandbox VM automatically when inactive"
complete -c vmshell -l nth -r          -d "Select Sandbox VM by 1-based fleet index"
complete -c vmshell -s h -l help       -d "Show vmshell usage"
EOF
    cat > "$out/share/fish/vendor_completions.d/vmfind.fish" <<'EOF'
complete -c vmfind -f
complete -c vmfind -l gui        -d "Open Fuzzel GUI fleet selector & action launcher"
complete -c vmfind -s h -l help  -d "Show vmfind usage"
EOF
    ln -sf vmfind.fish "$out/share/fish/vendor_completions.d/vmf.fish"

    cat > "$out/share/fish/vendor_completions.d/vmgui.fish" <<'EOF'
complete -c vmgui -f
${fishVmCompletionLines "vmgui"}
complete -c vmgui -s h -l help -d "Show vmgui usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/ai-vm-ctl.fish" <<'EOF'
complete -c ai-vm-ctl -f
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a list            -d "List configured Sandbox VMs and active status"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a start           -d "Start one or all Sandbox VMs"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a stop            -d "Gracefully stop one or all Sandbox VMs"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a restart         -d "Restart one or all Sandbox VMs"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a restart-updated -d "Restart only VMs with staged profile updates"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a status          -d "Inspect systemd status for a Sandbox VM"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a logs            -d "Follow journald logs for a Sandbox VM"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a checkpoint      -d "Create QMP-quiesced CoW checkpoint of a VM"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a rollback        -d "Restore a stopped Sandbox VM state volume to a saved checkpoint"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a checkpoint-rm   -d "Destroy a checkpoint of a VM"
complete -c ai-vm-ctl -n "__fish_use_subcommand" -a checkpoints     -d "List VM checkpoints in /var/lib/ai-vms"
complete -c ai-vm-ctl -n "not __fish_use_subcommand" -a all         -d "Operate across every configured Sandbox VM"
${lib.concatMapStringsSep "\n" (vm:
  "complete -c ai-vm-ctl -n 'not __fish_use_subcommand' -a ${lib.escapeShellArg vm.id} -d ${lib.escapeShellArg "[${vm.name}] ${vm.description}"}"
) normalizedVms}
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-app.fish" <<'EOF'
complete -c kikko-app -f
complete -c kikko-app -n "__fish_use_subcommand" -a list            -d "List compartmentalized App VMs and live systemd state"
complete -c kikko-app -n "__fish_use_subcommand" -a status          -d "Inspect systemd status for an App VM"
complete -c kikko-app -n "__fish_use_subcommand" -a shell           -d "Attach interactive console of a running App VM"
complete -c kikko-app -n "__fish_use_subcommand" -a stop            -d "Stop a running App VM"
complete -c kikko-app -n "__fish_use_subcommand" -a restart         -d "Restart an App VM to apply staged profile updates"
complete -c kikko-app -n "__fish_use_subcommand" -a restart-updated -d "Restart only running App VMs with pending updates"
complete -c kikko-app -n "__fish_use_subcommand" -a checkpoint      -d "Create live or cold App VM checkpoint"
complete -c kikko-app -n "__fish_use_subcommand" -a rollback        -d "Restore a stopped App VM state volume to a saved checkpoint"
complete -c kikko-app -n "__fish_use_subcommand" -a checkpoint-rm   -d "Destroy an App VM checkpoint"
complete -c kikko-app -n "__fish_use_subcommand" -a checkpoints     -d "List App VM checkpoints"
complete -c kikko-app -s h -l help                                  -d "Show kikko-app usage"
${lib.concatMapStringsSep "\n" (vm:
  "complete -c kikko-app -a ${lib.escapeShellArg vm.shortAlias} -d ${lib.escapeShellArg vm.description}"
) normalizedAppVms}
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-ctl.fish" <<'EOF'
complete -c kikko-ctl -f
complete -c kikko-ctl -n "__fish_use_subcommand" -a tui      -d "Launch interactive Kikko Workstation Control Center"
complete -c kikko-ctl -n "__fish_use_subcommand" -a status   -d "Print fleet, App VM, and SSH/SFTP airlock overview"
complete -c kikko-ctl -n "__fish_use_subcommand" -a wifi     -d "Inspect, scan, list, or connect Wi-Fi via wpa_supplicant"
complete -c kikko-ctl -n "__fish_use_subcommand" -a ssh      -d "Manage full SSH+SFTP airlock (/etc/ssh/sshd_config)"
complete -c kikko-ctl -n "__fish_use_subcommand" -a sftp     -d "Manage strict chrooted SFTP-only dropbox (/etc/ssh/sshd_config_sftp)"
complete -c kikko-ctl -n "__fish_use_subcommand" -a lan      -d "Manage LAN app port airlock (localsend, syncthing, tcp/udp ports)"
complete -c kikko-ctl -n "__fish_use_subcommand" -a vm       -d "Manage Sandbox Guest VMs"
complete -c kikko-ctl -n "__fish_use_subcommand" -a app      -d "Launch compartmentalized GUI App VMs"
complete -c kikko-ctl -n "__fish_use_subcommand" -a snapshot -d "Manage root filesystem snapshots"
complete -c kikko-ctl -n "__fish_use_subcommand" -a tmp      -d "Inspect or toggle Host /tmp noexec <-> exec airlock"
complete -c kikko-ctl -n "__fish_use_subcommand" -a doctor   -d "Run read-only security & 4K alignment audit"
complete -c kikko-ctl -n "__fish_use_subcommand" -a docs     -d "Open offline Kikko handbook"
complete -c kikko-ctl -s h -l help                           -d "Show kikko-ctl usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-ssh.fish" <<'EOF'
complete -c kikko-ssh -f
complete -c kikko-ssh -n "__fish_use_subcommand" -a status -d "Show SSH/SFTP airlock posture & firewall port state"
complete -c kikko-ssh -n "__fish_use_subcommand" -a up     -d "Start sshd (admin login/exec + sftp) & open airlock port"
complete -c kikko-ssh -n "__fish_use_subcommand" -a down   -d "Stop sshd and flush nftables airlock port"
complete -c kikko-ssh -n "__fish_use_subcommand" -a toggle -d "Toggle full SSH+SFTP airlock (or upgrade from sftp-only)"
complete -c kikko-ssh -n "__fish_use_subcommand" -a window -d "Open timed full SSH+SFTP window (e.g. 15m, 30m, 1h)"
complete -c kikko-ssh -n "__fish_use_subcommand" -a reload -d "Reload nftables preserving active airlock"
complete -c kikko-ssh -l ttl -r -a "15m 30m 1h 2h"         -d "Timed SSH+SFTP airlock auto-close duration"
complete -c kikko-ssh -s h -l help                         -d "Show kikko-ssh usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-sftp.fish" <<'EOF'
complete -c kikko-sftp -f
complete -c kikko-sftp -n "__fish_use_subcommand" -a status -d "Show SSH/SFTP airlock posture & firewall port state"
complete -c kikko-sftp -n "__fish_use_subcommand" -a up     -d "Start sshd in strict SFTP-only dropbox mode (admin SSH disabled)"
complete -c kikko-sftp -n "__fish_use_subcommand" -a down   -d "Stop sshd and flush nftables airlock port"
complete -c kikko-sftp -n "__fish_use_subcommand" -a toggle -d "Toggle strict SFTP-only dropbox (or downgrade from full SSH)"
complete -c kikko-sftp -n "__fish_use_subcommand" -a window -d "Open timed SFTP-only dropbox window (e.g. 15m, 30m, 1h)"
complete -c kikko-sftp -n "__fish_use_subcommand" -a reload -d "Reload nftables preserving active airlock"
complete -c kikko-sftp -l ttl -r -a "15m 30m 1h 2h"         -d "Timed SFTP-only airlock auto-close duration"
complete -c kikko-sftp -s h -l help                         -d "Show kikko-sftp usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-lan.fish" <<'EOF'
complete -c kikko-lan -f
complete -c kikko-lan -n "__fish_use_subcommand" -a status -d "Inspect live @app_tcp_allowed_ports & @app_udp_allowed_ports"
complete -c kikko-lan -n "__fish_use_subcommand" -a window -d "Open timed LAN app port window (default: localsend 15m)"
complete -c kikko-lan -n "__fish_use_subcommand" -a up     -d "Open LAN app ports (localsend, syncthing, tcp/<port>, udp/<port>)"
complete -c kikko-lan -n "__fish_use_subcommand" -a down   -d "Close specific LAN profile or flush all open LAN app ports"
complete -c kikko-lan -n "__fish_use_subcommand" -a toggle -d "Toggle LAN app profile open/closed"
complete -c kikko-lan -n "not __fish_use_subcommand" -a "localsend syncthing all" -d "LAN app profile"
complete -c kikko-lan -l ttl -r -a "15m 30m 1h 2h"         -d "Kernel-enforced timeout duration"
complete -c kikko-lan -s h -l help                         -d "Show kikko-lan usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-tmp.fish" <<'EOF'
complete -c kikko-tmp -f
complete -c kikko-tmp -n "__fish_use_subcommand" -a status -d "Inspect live /tmp VFS mount flags (noexec vs exec) & expiry timer"
complete -c kikko-tmp -n "__fish_use_subcommand" -a window -d "Open timed /tmp exec window (default: 15m; auto-restores noexec)"
complete -c kikko-tmp -n "__fish_use_subcommand" -a up     -d "Remount /tmp with exec (preserving nodev,nosuid)"
complete -c kikko-tmp -n "__fish_use_subcommand" -a exec   -d "Remount /tmp with exec (preserving nodev,nosuid)"
complete -c kikko-tmp -n "__fish_use_subcommand" -a down   -d "Restore /tmp noexec (nodev,nosuid,noexec)"
complete -c kikko-tmp -n "__fish_use_subcommand" -a noexec -d "Restore /tmp noexec (nodev,nosuid,noexec)"
complete -c kikko-tmp -n "__fish_use_subcommand" -a toggle -d "Toggle /tmp between noexec and exec"
complete -c kikko-tmp -l ttl -r -a "15m 30m 1h 2h"         -d "Auto-relock duration back to noexec"
complete -c kikko-tmp -s h -l help                         -d "Show kikko-tmp usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-win-vm.fish" <<'EOF'
complete -c kikko-win-vm -f
complete -c kikko-win-vm -n "__fish_use_subcommand" -a init       -d "Provision VM state, OVMF SecureBoot vars & TPM 2.0 state"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a install    -d "Stage Windows 10/11 ISO, boot with virtio-win.iso & attach VNC"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a eject-iso  -d "Detach Windows installer ISO & switch to headless loopback RDP"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a rdp        -d "Connect via native Wayland FreeRDP over loopback + workspace share"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a console    -d "Attach Wayland VNC viewer (wlvncc) for OOBE / recovery"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a offline    -d "Sever Windows internet/LAN access (QEMU restrict=on; loopback RDP stays live)"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a online     -d "Re-enable outbound SLIRP internet access for Windows activation/updates"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a checkpoint -d "Create VM checkpoint snapshot of Windows VM"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a start      -d "Start kikko-win-vm@<name>.service"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a stop       -d "Stop kikko-win-vm@<name>.service"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a restart    -d "Restart kikko-win-vm@<name>.service"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a status     -d "Inspect systemd status for kikko-win-vm@<name>.service"
complete -c kikko-win-vm -n "__fish_use_subcommand" -a list       -d "List provisioned licensed Windows KVM instances"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-docs.fish" <<'EOF'
complete -c kikko-docs -f
complete -c kikko-docs -l html       -d "Browse static monochrome HTML handbook in chawan"
complete -c kikko-docs -l browser    -d "Open HTML handbook in compartmentalized Firefox App VM"
complete -c kikko-docs -s l -l list  -d "List installed offline documentation paths"
complete -c kikko-docs -s h -l help  -d "Show kikko-docs usage"
complete -c kikko-docs -a "index README AGENTS vm-profiles languages-and-editor nix-and-hjem cross-compilation agentic-workflow lib guests modules" -d "Offline manual section"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-doctor.fish" <<'EOF'
complete -c kikko-doctor -f
complete -c kikko-doctor -s q -l quick -d "Skip full /etc/nixos Janet verification suite"
complete -c kikko-doctor -s j -l json  -d "Emit machine-readable JSON audit report"
complete -c kikko-doctor -s h -l help  -d "Show kikko-doctor usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-capture.fish" <<'EOF'
complete -c kikko-capture -f
complete -c kikko-capture -a region   -d "Capture region screenshot to clipboard & ~/Pictures/Screenshots"
complete -c kikko-capture -a annotate -d "Capture region and annotate in Satty"
complete -c kikko-capture -a window   -d "Capture active Hyprland window"
complete -c kikko-capture -a screen   -d "Capture full Wayland output"
complete -c kikko-capture -a record   -d "Toggle wf-recorder MP4 screencast recording"
complete -c kikko-capture -a color    -d "Pick screen pixel hex color to clipboard (hyprpicker)"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-osd.fish" <<'EOF'
complete -c kikko-osd -f
complete -c kikko-osd -a "volume-up volume-down volume-mute mic-mute brightness-up brightness-down"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-nightlight.fish" <<'EOF'
complete -c kikko-nightlight -f -a "toggle on off status" -d "Control hyprsunset 4300K blue-light filter"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-caffeine.fish" <<'EOF'
complete -c kikko-caffeine -f -a "toggle on off status" -d "Control hypridle automatic lock & DPMS inhibitor"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-clip.fish" <<'EOF'
complete -c kikko-clip -f
complete -c kikko-clip -n "__fish_use_subcommand" -a push -d "Push Host Wayland clipboard into a VM over AF_VSOCK"
complete -c kikko-clip -n "__fish_use_subcommand" -a pull -d "Pull a VM clipboard into the Host Wayland clipboard over AF_VSOCK"
complete -c kikko-clip -l gui -s g -d "Select active Sandbox or App VM via Fuzzel"
complete -c kikko-clip -s h -l help -d "Show kikko-clip usage"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-broker.fish" <<'EOF'
complete -c kikko-broker -f
complete -c kikko-broker -a "daemon --self-test --help" -d "Host cross-realm URL broker"
EOF

    cat > "$out/share/bash-completion/completions/kikko-theme" <<'EOF'
_kikko_theme_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "switcher list current set next prev bg init preto vantablack white matte-black tokyo-night catppuccin catppuccin-latte gruvbox kanagawa nord everforest rose-pine osaka-jade ristretto miasma hackerman --help" -- "$cur"))
}
complete -F _kikko_theme_complete kikko-theme
EOF
    cat > "$out/share/bash-completion/completions/kikko-menu" <<'EOF'
_kikko_menu_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "toggle summon close root apps vms learn trigger capture share toggles style theme background setup system clipboard --help" -- "$cur"))
}
complete -F _kikko_menu_complete kikko-menu
EOF
    cat > "$out/share/bash-completion/completions/kikko-hypr" <<'EOF'
_kikko_hypr_complete() {
  local cur="''${COMP_WORDS[COMP_CWORD]}"
  COMPREPLY=($(compgen -W "layout-toggle layout-status window-pop tiled-fullscreen transparency-toggle gaps-toggle gaps-status aspect-toggle bar-toggle close-all" -- "$cur"))
}
complete -F _kikko_hypr_complete kikko-hypr
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-theme.fish" <<'EOF'
complete -c kikko-theme -f
complete -c kikko-theme -n "__fish_use_subcommand" -a switcher -d "Open interactive Fuzzel theme switcher"
complete -c kikko-theme -n "__fish_use_subcommand" -a list     -d "List stock and user themes"
complete -c kikko-theme -n "__fish_use_subcommand" -a current  -d "Print active theme slug"
complete -c kikko-theme -n "__fish_use_subcommand" -a set      -d "Apply theme across Hyprland, Waybar, Foot, Fuzzel, Fnott, Wob, Tmux & Vim"
complete -c kikko-theme -n "__fish_use_subcommand" -a next     -d "Switch to next theme"
complete -c kikko-theme -n "__fish_use_subcommand" -a prev     -d "Switch to previous theme"
complete -c kikko-theme -n "__fish_use_subcommand" -a bg       -d "Cycle wallpaper in active theme"
complete -c kikko-theme -a "preto vantablack white matte-black tokyo-night catppuccin catppuccin-latte gruvbox kanagawa nord everforest rose-pine osaka-jade ristretto miasma hackerman" -d "Theme palette"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-menu.fish" <<'EOF'
complete -c kikko-menu -f
complete -c kikko-menu -a "toggle summon close root apps vms learn trigger capture share toggles style theme background setup system clipboard" -d "Menu verb or route"
EOF

    cat > "$out/share/fish/vendor_completions.d/kikko-hypr.fish" <<'EOF'
complete -c kikko-hypr -f
complete -c kikko-hypr -a "layout-toggle layout-status window-pop tiled-fullscreen transparency-toggle gaps-toggle gaps-status aspect-toggle bar-toggle close-all" -d "Hyprland workspace/window toggle"
EOF
  '';
in
{
  inherit
    vmshellCli
    vmfindCli
    vmguiCli
    kikkoVmSidecarCli
    kikkoBrokerCli
    kikkoClipCli
    kikkoVmCompletions;
}
