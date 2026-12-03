# guests/default.nix
# =============================================================================
# Kikko Self-Contained Guest VM Definitions Directory (`./guests/<name>/default.nix`)
# =============================================================================
# Corollary to Void Linux's `srcpkgs/<name>/` and Chimera Linux's `cports`:
#   - Every subdirectory `./guests/<name>/default.nix` is automatically
#     discovered via `builtins.readDir ./.` and exposed as `guests.<name>`.
#   - Any Guest definition directory can co-locate its own `./files/` and
#     `./patches/` subdirectories and reference them via native Nix relative
#     path literals (`./files/myapp.conf`, `./patches/fix.patch`).
#   - Multi-VM setups that work together in unison can be defined in a single
#     `./guests/<name>/default.nix` using `vmLib.group { vms = { vm1 = ...; vm2 = ...; }; inherit vm1 vm2; }`.
# =============================================================================
/**
  Auto-discovered catalog of Kikko Guest VM definitions (`./guests/<name>/default.nix`)
  together with ergonomic camelCase aliases and ready-made fleet `presets`.

  Each subdirectory containing a `default.nix` is imported with `{ lib, vmLib, pkgs }`
  and exposed as `guests.<name>`. Guest directories may co-locate `./files/` and
  `./patches/` assets referenced via native Nix relative path literals.

  # Type

  ```nix
  { lib :: AttrSet, vmLib :: AttrSet, pkgs ? AttrSet | null } -> AttrSet
  ```

  # Inputs

  `lib`
  : Nixpkgs standard library (`pkgs.lib`).

  `vmLib`
  : Kikko Guest VM combinator library (`import ../lib { inherit lib; }`).

  `pkgs`
  : Optional Nixpkgs package set passed through to Guest definitions that inspect host packages.
*/
{ lib
, vmLib
, pkgs ? null
}:

let
  entries = builtins.readDir ./.;

  /**
    Predicate testing whether a directory entry under `./guests` is a non-hidden
    subdirectory containing a `default.nix` Guest definition.

    # Type

    ```nix
    String -> String -> Bool
    ```
  */
  isGuestDir = name: type:
    type == "directory"
    && !(lib.hasPrefix "." name)
    && builtins.pathExists (./. + "/${name}/default.nix");

  catalogGuests = import ./catalog.nix {
    inherit lib vmLib pkgs;
  };

  /**
    Attribute set merging built-in `guests/catalog.nix` definitions with every
    filesystem-discovered `./guests/<name>/default.nix` directory (`guests/sandbox`
    and any custom user blueprint carrying co-located `./files/` or `./patches/`).

    # Type

    ```nix
    AttrSet
    ```
  */
  discoveredGuests =
    catalogGuests
    // (lib.mapAttrs (
      name: _type:
        import (./. + "/${name}") {
          inherit lib vmLib pkgs;
        }
    ) (lib.filterAttrs isGuestDir entries));

  # CamelCase & ergonomic aliases alongside kebab-case directory names
  /**
    Ergonomic camelCase and shorthand aliases mapping onto `discoveredGuests`
    entries (e.g., `guests.windowsGui` -> `guests.windows-gui`, `guests.default` -> `guests.sandbox`).

    # Type

    ```nix
    AttrSet
    ```
  */
  aliases = {
    /** Alias for `guests.sandbox` (the baseline daily-driver Sandbox Guest VM). */
    default        = discoveredGuests.sandbox;
    /** Shorthand alias for `guests.linux-gui` (Linux Wayland/X11 GUI Guest VM). */
    gui            = discoveredGuests.linux-gui;
    /** CamelCase alias for `guests.linux-gui` (Linux Wayland/X11 GUI Guest VM). */
    linuxGui       = discoveredGuests.linux-gui;
    /** CamelCase alias for `guests.windows-gui` (Wine Wayland + DXVK Windows GUI Guest VM). */
    windowsGui     = discoveredGuests.windows-gui;
    /** Shorthand alias for `guests.windows-gui` (Wine Wayland + DXVK Windows GUI Guest VM). */
    wine           = discoveredGuests.windows-gui;
    /** CamelCase alias for `guests.wine-app` (General-purpose Win32/.NET Wine application bottle Guest VM). */
    wineApp        = discoveredGuests.wine-app;
    /** CamelCase alias for `guests.windows-dev` (MinGW + MSVC `cargo-xwin` + Wine Windows development Guest VM). */
    windowsDev     = discoveredGuests.windows-dev;
    /** Shorthand alias for `guests.hyprland-dev` (Hyprland C++26, QuickShell & Qt6/QML Guest VM). */
    hyprland       = discoveredGuests.hyprland-dev;
    /** CamelCase alias for `guests.hyprland-dev` (Hyprland C++26, QuickShell & Qt6/QML Guest VM). */
    hyprlandDev    = discoveredGuests.hyprland-dev;
    /** Alias for `guests.lisp` (Clojure, Clojure dialects, Common Lisp, Scheme & Janet Guest VM). */
    scheme         = discoveredGuests.lisp;
    /** Alias for `guests.clojure` (Clojure, ClojureScript, Carp, ClojureDart & let-go Guest VM). */
    clojureDialects = discoveredGuests.clojure;
    /** Alias for `guests.pentest` (DefCon security research, reverse engineering & pentesting Guest VM). */
    defcon         = discoveredGuests.pentest;
    /** CamelCase alias for `guests.pentest-hw` (Hardware hacking, USB/serial/VFIO/L2-tap & kernel RE Guest VM). */
    pentestHw      = discoveredGuests.pentest-hw;
    /** CamelCase alias for `guests.ux-wine` (Wine-enabled UX & Win32/.NET prototyping Guest VM). */
    uxWine         = discoveredGuests.ux-wine;
    /** Alias for `guests.video` (Kdenlive, Shotcut, FFmpeg-full & Audacity video editing Guest VM). */
    videoEditing   = discoveredGuests.video;
    /** Alias for `guests.ai` (PyTorch, OpenCV, Gymnasium, ONNX, Ollama & llama.cpp AI/ML Guest VM). */
    ml             = discoveredGuests.ai;
    /** Alias for `guests.remote` (Userspace Tailscale, Syncthing, LocalSend & Filen remote/sync Guest VM). */
    remoteDev      = discoveredGuests.remote;
    /** CamelCase alias for `guests.cross-linux` (Multi-arch Linux & WASI cross-compilation Guest VM). */
    crossLinux     = discoveredGuests.cross-linux;
    /** CamelCase alias for `guests.cross-embedded` (Bare-metal ARM/RISC-V/AVR/MIPS embedded Guest VM). */
    crossEmbedded  = discoveredGuests.cross-embedded;
    /** Alias for `guests.omni` (Maximalist 48-language + 15-domain + Wine + Cross-Compilation Guest VM). */
    maximal        = discoveredGuests.omni;
    /** CamelCase alias for `guests.app-antigravity` (Compartmentalized Google Antigravity Agentic IDE App VM; requires `system.allowUnfree = true;`). */
    appAntigravity = discoveredGuests.app-antigravity;
    /** CamelCase alias for `guests.app-firefox` (Compartmentalized Firefox Wayland App VM). */
    appFirefox     = discoveredGuests.app-firefox;
    /** CamelCase alias for `guests.app-libreoffice` (Compartmentalized offline LibreOffice Wayland App VM). */
    appLibreoffice = discoveredGuests.app-libreoffice;
    /** CamelCase alias for `guests.app-obs` (Compartmentalized OBS Studio Streaming App VM). */
    appObs         = discoveredGuests.app-obs;
    /** CamelCase alias for `guests.app-kdenlive` (Compartmentalized offline Kdenlive Video Editor App VM). */
    appKdenlive    = discoveredGuests.app-kdenlive;
    /** CamelCase alias for `guests.app-localsend` (Compartmentalized LocalSend LAN File Transfer App VM). */
    appLocalsend   = discoveredGuests.app-localsend;
    /** CamelCase alias for `guests.app-syncthing` (Compartmentalized Syncthing P2P Sync App VM). */
    appSyncthing   = discoveredGuests.app-syncthing;
    /** CamelCase alias for `guests.app-filen` (Compartmentalized Filen E2EE Cloud Drive App VM). */
    appFilen       = discoveredGuests.app-filen;
    /** CamelCase alias for `guests.app-obsidian` (Compartmentalized offline Obsidian Notes App VM). */
    appObsidian    = discoveredGuests.app-obsidian;
    /** CamelCase alias for `guests.app-pinta` (Compartmentalized offline Pinta Image Editor App VM). */
    appPinta       = discoveredGuests.app-pinta;
    /** CamelCase alias for `guests.app-signal` (Compartmentalized Signal Messenger App VM). */
    appSignal      = discoveredGuests.app-signal;
  };

  /**
    Combined Guest VM catalog merging `discoveredGuests` with `aliases`.

    # Type

    ```nix
    AttrSet
    ```
  */
  allGuests = discoveredGuests // aliases;

  # Named Ready-Made Fleet Presets (`guests.presets.<name>` & `vmLib.presets.<name>`)
  # Modeled as idiomatic Nix attribute sets (`{ <name> = <spec>; }`) so users can
  # even extend or override presets via standard Nix `//`:
  #   `vms = guests.presets.specialist // { audit = guests.sandbox vmLib.mixins.airgapped; };`
  /**
    Named ready-made Guest VM fleet presets (`{ <vmName> = <vmSpec>; }`) suitable
    for direct assignment to `vms` in `kikko.nix` or composition via `//`.

    # Type

    ```nix
    AttrSet
    ```
  */
  presets = rec {
    # 1. `solo` / `one`: Single daily-driver VM (`main`) with Linux Wayland GUI + pragmatic languages.
    /**
      Single daily-driver VM fleet (`main`) with Linux Wayland GUI forwarding and pragmatic languages.

      # Type

      ```nix
      AttrSet
      ```
    */
    solo = {
      main = allGuests.sandbox {
        description = "Daily-driver Kikko Sandbox VM (Linux Wayland GUI + Pragmatic Languages)";
      };
    };
    /**
      Alias for `presets.solo`.

      # Type

      ```nix
      AttrSet
      ```
    */
    one = solo;

    # 2. `lazy`: 3 identical "batteries-included" VMs (`sandbox.work`, `sandbox.agent`, `sandbox.scratch`)
    #    with both Linux Wayland AND Windows Wine GUI forwarding enabled out of the box (1 shared SquashFS image).
    /**
      Three identical batteries-included VMs (`sandbox.work`, `sandbox.agent`, `sandbox.scratch`)
      with Linux Wayland and Windows Wine GUI forwarding sharing one SquashFS image.

      # Type

      ```nix
      AttrSet
      ```
    */
    lazy = {
      sandbox = allGuests.windowsGui vmLib.mixins.pragmatic [ "work" "agent" "scratch" ];
    };

    # 3. `classic` / `ten`: 10 identical baseline VMs (`sandbox.alpha`..`sandbox.juliet`) sharing 1 SquashFS image.
    /**
      Ten identical baseline Sandbox VMs (`sandbox.alpha` through `sandbox.juliet`)
      sharing a single immutable SquashFS rootfs image.

      # Type

      ```nix
      AttrSet
      ```
    */
    classic = {
      sandbox = allGuests.sandbox [
        "alpha" "bravo" "charlie" "delta" "echo"
        "foxtrot" "golf" "hotel" "india" "juliet"
      ];
    };
    /**
      Alias for `presets.classic`.

      # Type

      ```nix
      AttrSet
      ```
    */
    ten = classic;

    # 4. `guiWorkstation`: 5 GUI-focused VMs (`gui.alpha`..`charlie` Linux Wayland/X11 + `wine.alpha`..`bravo` Windows Wine).
    /**
      Five GUI-focused VMs (`gui.alpha`..`gui.charlie` for Linux Wayland/X11 and
      `wine.alpha`..`wine.bravo` for Windows Wine Wayland).

      # Type

      ```nix
      AttrSet
      ```
    */
    guiWorkstation = {
      gui  = allGuests.gui        [ "alpha" "bravo" "charlie" ];
      wine = allGuests.windowsGui [ "alpha" "bravo" ];
    };

    # 5. `specialist` / `atelier`: 10 role-specialized VMs tailored to distinct workflows.
    /**
      Ten role-specialized VMs partitioned across systems, web, Hyprland, functional/Lisp,
      enterprise, Linux cross-compilation, and Windows development roles.

      # Type

      ```nix
      AttrSet
      ```
    */
    specialist = {
      systems    = allGuests.systems    [ "alpha" "bravo" ]; # systems.alpha, systems.bravo: Systems (C, C++, Rust, Zig, ASM, Ada, D, Hare, Nim, V)
      web        = allGuests.web        [ "alpha" "bravo" ]; # web.alpha, web.bravo:         Web & Scripting (JS/TS, Python, Go, Ruby, CLJS, Elm, Gleam)
      hyprland   = allGuests.hyprland;                       # hyprland:                     Hyprland Core C++26, QuickShell & Qt6/QML
      functional = allGuests.functional;                     # functional:                   FP & Lisps (Haskell, OCaml, SML, Clojure, SBCL, Guile, Gambit, Chicken, Janet)
      enterprise = allGuests.enterprise;                     # enterprise:                   JVM, .NET & Apple (Java 25, Scala, Mandrel, C#, F#, Swift, ObjC)
      cross      = allGuests.crossLinux;                     # cross:                        Multi-arch Linux & WASI cross-compilation + qemu-user
      windows    = allGuests.windowsDev [ "alpha" "bravo" ]; # windows.alpha, windows.bravo: Windows GUI cross-compilation (MinGW + MSVC cargo-xwin) & Wine Wayland
    };
    /**
      Alias for `presets.specialist`.

      # Type

      ```nix
      AttrSet
      ```
    */
    atelier = specialist;

    # 6. `omni` / `maximal`: 10 maximalist VMs (`omni.alpha`..`omni.juliet`) with all 48 languages + 15 domains + Wine + Cross.
    /**
      Ten maximalist polyglot VMs (`omni.alpha` through `omni.juliet`) with all 48
      languages, all 15 domain stacks, Linux/Windows GUI forwarding, and full cross-compilation enabled.

      # Type

      ```nix
      AttrSet
      ```
    */
    omni = {
      omni = allGuests.omni [
        "alpha" "bravo" "charlie" "delta" "echo"
        "foxtrot" "golf" "hotel" "india" "juliet"
      ];
    };
    /**
      Alias for `presets.omni`.

      # Type

      ```nix
      AttrSet
      ```
    */
    maximal = omni;
  };
in
allGuests // {
  inherit presets discoveredGuests;
}
