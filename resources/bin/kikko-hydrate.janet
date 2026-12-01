#!/usr/bin/env janet
# resources/bin/kikko-hydrate.janet
# =============================================================================
# Kikko Phase 2 Post-Install Hydration & Decoupled VM Materialization CLI
# =============================================================================
# Runs on a booted encrypted NVMe workstation provisioned via Phase 1
# (`workstation-phase1`) to incrementally, resumably hydrate the full Kikko
# system without ever keeping the user in LiveUSB "virtual homelessness":
#
#   Stage 2a (host-desktop): Switch to `workstation-host` (full Host desktop,
#                            `kikko-ctl`/`kikko-doctor`, GPU/PipeWire/themes,
#                            firmware & `rootfs` on stock 6.18 LTS + out-of-tree
#                            `bcachefs`/`zfs_2_4`; zero Guest/App VMs).
#   Stage 2b (host-kernel) : Switch to `workstation-host-full` (user's custom
#                            hardened Host kernel + Host `packagePatches`, still
#                            decoupled from Guest/App VMs; cache dry-run guard).
#   Stage 2c (vms)         : Independently realize & GC-root each unique Sandbox
#                            & App VM profile (`guestStoreImg`, `guestClosureInfo`,
#                            `guestToplevel`) into `/nix/var/nix/gcroots/kikko-vms/`
#                            with per-profile retry/resume (`--keep-going-vms`).
#   Stage 2d (activate)    : Switch `/run/current-system` to the full
#                            `nixosConfigurations.workstation` 100% offline using
#                            already-realized NVMe `/nix/store` closures.
#
# Subcommands:
#   run [OPTIONS]                Resume/execute all remaining Phase-2 stages
#   status [--json]              Inspect active phase, stage progress & VM GC roots
#   stage <host|kernel|vms|activate> [OPTIONS]
#                                Run a single named Phase-2 stage directly
#   vm <all|id1,id2> [OPTIONS]   Build & GC-root Guest/App VM profiles independently
#                                of Host rebuilds (alias: sync-vms)
#   prune-rescue                 Remove `/nix/var/nix/gcroots/kikko-phase1-rescue`
#   --self-test                  Run deterministic offline test suite
# =============================================================================

# -----------------------------------------------------------------------------
# Minimal Zero-Dependency JSON Encoder & Decoder
# -----------------------------------------------------------------------------
(def- json-ws-peg
  (peg/compile
    ~{:ws     (any (set " \t\r\n"))
      :hex    (range "09" "af" "AF")
      :esc    (+ (* `"` (constant "\""))
                 (* `\` (constant "\\"))
                 (* `/` (constant "/"))
                 (* "b" (constant "\x08"))
                 (* "f" (constant "\x0c"))
                 (* "n" (constant "\n"))
                 (* "r" (constant "\r"))
                 (* "t" (constant "\t"))
                 (* "u" (/ '(* :hex :hex :hex :hex) ,(fn [h] (string/from-bytes (band (scan-number h 16) 0xff))))))
      :str    (* `"` (% (any (+ (* `\` :esc) '(if-not (set "\"\\") 1)))) `"`)
      :num    (/ '(+ (* (? "-") (+ "0" (* (range "19") (any (range "09"))))
                        (? (* "." (some (range "09"))))
                        (? (* (set "eE") (? (set "+-")) (some (range "09"))))))
                 ,scan-number)
      :bool   (+ (* "true" (constant true)) (* "false" (constant false)))
      :null   (* "null" (constant :json-null))
      :arr    (/ (* "[" :ws (? (* :val (any (* :ws "," :ws :val)))) :ws "]") ,(fn [& xs] (array ;xs)))
      :pair   (* :str :ws ":" :ws :val)
      :obj    (/ (* "{" :ws (? (* :pair (any (* :ws "," :ws :pair)))) :ws "}")
                 ,(fn [& kvs]
                    (def t @{})
                    (var i 0)
                    (while (< i (length kvs))
                      (put t (get kvs i) (get kvs (+ i 1)))
                      (+= i 2))
                    t))
      :val    (* :ws (+ :obj :arr :str :num :bool :null) :ws)
      :main   (* :val -1)}))

(defn json-decode
  "Decode a JSON string into Janet tables/arrays/primitives (null -> nil)."
  [s]
  (def m (peg/match json-ws-peg s))
  (when (nil? m)
    (error "Invalid JSON payload"))
  (defn scrub [v]
    (cond
      (= v :json-null) nil
      (indexed? v) (map scrub v)
      (dictionary? v)
      (do
        (def out @{})
        (eachp [k val] v (put out k (scrub val)))
        out)
      v))
  (scrub (first m)))

(defn- json-escape-str
  [s]
  (def buf @"\"")
  (each b s
    (case b
      0x22 (buffer/push-string buf "\\\"")
      0x5c (buffer/push-string buf "\\\\")
      0x08 (buffer/push-string buf "\\b")
      0x0c (buffer/push-string buf "\\f")
      0x0a (buffer/push-string buf "\\n")
      0x0d (buffer/push-string buf "\\r")
      0x09 (buffer/push-string buf "\\t")
      (if (< b 0x20)
        (buffer/push-string buf (string/format "\\u%04x" b))
        (buffer/push-byte buf b))))
  (buffer/push-string buf "\"")
  (string buf))

(defn json-encode
  "Encode a Janet data structure to compact JSON."
  [v]
  (cond
    (or (nil? v) (= v :null)) "null"
    (= v true) "true"
    (= v false) "false"
    (number? v) (string v)
    (or (string? v) (keyword? v) (symbol? v)) (json-escape-str (string v))
    (indexed? v)
    (string "[" (string/join (map json-encode v) ",") "]")
    (dictionary? v)
    (do
      (def ks (sorted (map string (keys v))))
      (def parts @[])
      (each k ks
        (def raw-val (if (has-key? v k) (get v k) (get v (keyword k))))
        (array/push parts (string (json-escape-str k) ":" (json-encode raw-val))))
      (string "{" (string/join parts ",") "}"))
    (error (string "Cannot JSON-encode value of type " (type v)))))

# -----------------------------------------------------------------------------
# Filesystem, Process & Network Helpers
# -----------------------------------------------------------------------------
(defn- file-exists? [p] (not (nil? (os/stat p))))
(defn- dir-exists? [p] (= (get (os/stat p) :mode) :directory))
(defn- symlink-exists? [p] (not (nil? (os/lstat p))))

(defn- abs-path
  [p]
  (def raw
    (cond
      (= p ".") (os/cwd)
      (string/has-prefix? "/" p) p
      (string/has-prefix? "./" p) (string (os/cwd) "/" (string/slice p 2))
      (string (os/cwd) "/" p)))
  (if (and (> (length raw) 1) (string/has-suffix? "/" raw))
    (string/slice raw 0 (- (length raw) 1))
    raw))

(defn- ensure-dir
  [dir]
  (def segs (filter |(not= $ "") (string/split "/" dir)))
  (var cur (if (string/has-prefix? "/" dir) "" "."))
  (each s segs
    (set cur (string cur "/" s))
    (when (not (dir-exists? cur))
      (try (os/mkdir cur) ([_] nil)))))

(defn- read-all-stream
  [stream]
  (def buf @"")
  (while (def chunk (ev/read stream 8192))
    (buffer/push buf chunk))
  (string buf))

(defn- run-capture
  [argv &opt env-overrides]
  (def env (if env-overrides (merge (os/environ) env-overrides) (os/environ)))
  (def proc (os/spawn argv :pe (merge env {:out :pipe :err :pipe})))
  (var out "")
  (var err "")
  (ev/gather
    (set out (read-all-stream (get proc :out)))
    (set err (read-all-stream (get proc :err))))
  (:close (get proc :out))
  (:close (get proc :err))
  (def rc (os/proc-wait proc))
  {:exit-code rc :stdout out :stderr err})

(defn- run-passthrough
  [argv &opt env-overrides]
  (def env (if env-overrides (merge (os/environ) env-overrides) (os/environ)))
  (def proc (os/spawn argv :pe env))
  (os/proc-wait proc))

(defn- utc-now
  []
  (def d (os/date nil false))
  (string/format "%04d-%02d-%02dT%02d:%02d:%02dZ"
                 (get d :year) (+ 1 (get d :month)) (+ 1 (get d :month-day))
                 (get d :hours) (get d :minutes) (get d :seconds)))

(defn- nix-bin [] (or (os/getenv "KIKKO_NIX_BIN") "nix"))

(defn- current-euid
  []
  (def res (run-capture ["id" "-u"]))
  (if (= (get res :exit-code) 0)
    (or (scan-number (string/trim (get res :stdout))) 1000)
    1000))

(defn- atomic-write-json
  [path data]
  (def slash-idx (last (string/find-all "/" path)))
  (when slash-idx
    (ensure-dir (string/slice path 0 slash-idx)))
  (def tmp (string path ".tmp." (math/floor (* (os/clock) 1000000))))
  (spit tmp (string (json-encode data) "\n"))
  # Explicitly enforce 0644 so Kikko's default PAM umask (0027 / 0077) never breaks non-root `status`.
  (try (os/chmod tmp "rw-r--r--") ([_] nil))
  (os/rename tmp path))

(defn normalize-cache-uri
  "Normalize a local path or binary-cache URL for Nix extra-substituters."
  [raw]
  (when (or (nil? raw) (= (string/trim raw) ""))
    (break nil))
  (def s (string/trim raw))
  (var uri s)
  (when (or (string/has-prefix? "/" s)
            (string/has-prefix? "./" s)
            (string/has-prefix? "../" s))
    (set uri (string "file://" (abs-path s))))
  (var sep (if (string/find "?" uri) "&" "?"))
  (when (not (string/find "priority=" uri))
    (set uri (string uri sep "priority=10"))
    (set sep "&"))
  (when (and (string/has-prefix? "file://" uri)
             (not (string/find "trusted=" uri)))
    (set uri (string uri sep "trusted=1")))
  uri)

(defn build-nix-config-env
  "Construct NIX_CONFIG environment value for resilient Phase-2 downloads."
  [opts]
  (def base-cfg (or (os/getenv "NIX_CONFIG") ""))
  (def caches (or (get opts :caches) @[]))
  (def keys (or (get opts :trusted-keys) @[]))
  (def ignore-up? (truthy? (get opts :ignore-upstream?)))
  (def allow-unsigned? (truthy? (get opts :allow-unsigned?)))
  (def flaky? (truthy? (get opts :flaky-net?)))
  (def offline? (truthy? (get opts :offline?)))
  (def buf @"")
  (when (not= base-cfg "")
    (buffer/push-string buf base-cfg "\n"))
  (buffer/push-string buf
    "keep-going = true\n"
    "narinfo-cache-negative-ttl = 0\n"
    "connect-timeout = 5\n"
    "stalled-download-timeout = 20\n"
    "filetransfer-retry-attempts = 6\n")
  (when (> (length caches) 0)
    (def norm (filter truthy? (map normalize-cache-uri caches)))
    (when (> (length norm) 0)
      # Override `substitute = false` on `system.airgap = true` Hosts when explicit `--cache` is provided.
      (buffer/push-string buf
        "substitute = true\n"
        (if ignore-up? "substituters = " "extra-substituters = ")
        (string/join norm " ") "\n")))
  (when (> (length keys) 0)
    (buffer/push-string buf
      (if ignore-up? "trusted-public-keys = " "extra-trusted-public-keys = ")
      (string/join keys " ") "\n"))
  (when allow-unsigned?
    (buffer/push-string buf "require-sigs = false\n"))
  (when flaky?
    (buffer/push-string buf
      "http-connections = 4\n"
      "max-substitution-jobs = 4\n"
      "http2 = false\n"))
  (when offline?
    (buffer/push-string buf "offline = true\n"))
  {"NIX_CONFIG" (string buf)})

(defn resolve-effective-probe-url
  "Determine the HTTP(S) reachability probe URL, returning nil when network probing should be skipped."
  [opts]
  (when (or (get opts :offline?) (get opts :dry-run?) (get opts :airgap?))
    (break nil))
  (def explicit (get opts :probe-url))
  (when (and explicit (not= explicit ""))
    (break explicit))
  (when (get opts :ignore-upstream?)
    (var derived nil)
    (each raw (or (get opts :caches) @[])
      (def u (normalize-cache-uri raw))
      (when (and u (or (string/has-prefix? "http://" u) (string/has-prefix? "https://" u)) (nil? derived))
        (def qidx (string/find "?" u))
        (def base (if qidx (string/slice u 0 qidx) u))
        (def trimmed (if (string/has-suffix? "/" base) (string/slice base 0 (- (length base) 1)) base))
        (set derived (string trimmed "/nix-cache-info"))))
    (break derived))
  "https://cache.nixos.org/nix-cache-info")

# -----------------------------------------------------------------------------
# Pure State & Stage Planner (Directly Tested by --self-test)
# -----------------------------------------------------------------------------
(def default-state-path "/var/lib/kikko/bootstrap-state.json")
(def default-phase-path "/etc/kikko/bootstrap-phase.json")
(def default-rescue-gcroot "/nix/var/nix/gcroots/kikko-phase1-rescue")
(def default-vm-gcroots-dir "/nix/var/nix/gcroots/kikko-vms")

(defn default-bootstrap-state
  []
  @{"schemaVersion" 1
    "mode" "two-phase"
    "currentStage" "phase1"
    "updatedAtUtc" (utc-now)
    "stages" @{"phase1" "done"
               "hostDesktop" "pending"
               "hostKernel" "pending"
               "guestVms" "pending"
               "activate" "pending"}
    "completedVmProfiles" @[]
    "failedVmProfiles" @[]})

(defn load-bootstrap-state
  [path]
  (if (file-exists? path)
    (try
      (let [d (json-decode (slurp path))
            base (default-bootstrap-state)]
        (when (dictionary? d)
          (eachp [k v] d
            (if (= k "stages")
              (when (dictionary? v)
                (eachp [sk sv] v
                  (put (get base "stages") sk sv)))
              (put base k v))))
        base)
      ([err]
        (eprintf "WARNING: Could not read %s (%s); using default state." path err)
        (default-bootstrap-state)))
    (default-bootstrap-state)))

(defn- profile-matches-selector?
  [vp want]
  (def ids (or (get vp "vmIds") @[]))
  (def pkey (or (get vp "profileKey") ""))
  (or (= want pkey)
      (truthy? (some |(= $ want) ids))))

(defn plan-hydration-stages
  "Compute the ordered Phase-2 stage plan given evaluated flake topology metadata,
   existing bootstrap state, and CLI options."
  [meta state opts]
  (def stages-done (or (get state "stages") @{}))
  (def needs-custom-host? (truthy? (get meta "needsCustomHost")))
  (def vm-profiles (or (get meta "vmProfiles") @[]))
  (def skip-vms? (truthy? (get opts :skip-vms?)))
  (def only-vms (or (get opts :only-vms) @[]))
  (def force? (truthy? (get opts :force?)))

  (when (> (length only-vms) 0)
    (each want only-vms
      (when (not (some |(profile-matches-selector? $ want) vm-profiles))
        (error (string "Unknown VM selector '" want "' (not found in configured Sandbox or App VMs).")))))

  (def filtered-vms
    (if (= (length only-vms) 0)
      vm-profiles
      (filter (fn [vp] (truthy? (some |(profile-matches-selector? vp $) only-vms)))
              vm-profiles)))
  (def partial-vm-selection?
    (and (> (length only-vms) 0)
         (< (length filtered-vms) (length vm-profiles))))

  (def plan @[])
  # Stage 2a ALWAYS runs (even when host.minimal = true) because Phase 1 strips
  # kikko-ctl/kikko-doctor/enableAllFirmware/rootfs/extraPackages/host.gpu.
  (if (and (not force?) (= (get stages-done "hostDesktop") "done"))
    (array/push plan {:stage "hostDesktop" :action :already-done :target "workstation-host"})
    (array/push plan {:stage "hostDesktop" :action :run :target "workstation-host"}))

  (if (not needs-custom-host?)
    (array/push plan {:stage "hostKernel" :action :skip :reason "Host uses stock 6.18 LTS kernel with no host.packagePatches"})
    (if (and (not force?) (= (get stages-done "hostKernel") "done"))
      (array/push plan {:stage "hostKernel" :action :already-done :target "workstation-host-full"})
      (array/push plan {:stage "hostKernel" :action :run :target "workstation-host-full"})))

  (cond
    skip-vms?
    (array/push plan {:stage "guestVms" :action :skip :reason "--skip-vms requested" :profiles @[] :partial? false})

    (= (length filtered-vms) 0)
    (array/push plan {:stage "guestVms" :action :skip :reason "no Guest/App VM profiles configured" :profiles @[] :partial? false})

    (and (not force?) (= (get stages-done "guestVms") "done") (= (length only-vms) 0))
    (array/push plan {:stage "guestVms" :action :already-done :profiles filtered-vms :partial? false})

    (array/push plan {:stage "guestVms" :action :run :profiles filtered-vms :partial? partial-vm-selection?}))

  (cond
    skip-vms?
    (array/push plan {:stage "activate" :action :skip :reason "--skip-vms requested (Host already active)"})

    partial-vm-selection?
    (array/push plan {:stage "activate" :action :skip :reason "--only-vms selected a VM subset; deferring full workstation switch"})

    (and (not force?) (= (get stages-done "activate") "done"))
    (array/push plan {:stage "activate" :action :already-done :target "workstation"})

    (array/push plan {:stage "activate" :action :run :target "workstation"}))

  plan)

# -----------------------------------------------------------------------------
# Flake Evaluation & Dry-Run Cache Probing
# -----------------------------------------------------------------------------
(defn- eval-hydration-meta
  [flake-dir opts]
  (def abs-dir (abs-path flake-dir))
  (when (not (file-exists? (string abs-dir "/flake.nix")))
    (error (string "No flake.nix found at '" abs-dir "' (pass --flake <dir>).")))
  (def apply-expr
    ```ws:
      let
        kv    = ws.config.kikko.vars;
        p     = ws.pkgs;
        hasOk = set: k: builtins.isAttrs set && (set ? ${k}) && (builtins.tryEval set.${k}).success;
        resolvePath = set: pathStr:
          builtins.foldl' (acc: part:
            if acc != null && hasOk acc part then acc.${part} else null
          ) set (builtins.filter builtins.isString (builtins.split "\\." pathStr));
        optDrv = set: k:
          let v = resolvePath set k; in
          if v != null && builtins.isAttrs v && (v ? drvPath) then [ v.drvPath ] else [];
        dedup = xs: builtins.foldl' (acc: x: if builtins.elem x acc then acc else acc ++ [ x ]) [] xs;
        stockKp = if hasOk p "linuxPackages_6_18" then p.linuxPackages_6_18 else {};
        stockKernelDrv = if hasOk stockKp "kernel" then stockKp.kernel.drvPath else "";
        hp = ws.config.boot.kernelPackages;
        sp = ws.config.kikko.host.storagePlan;
        zfsAttr = if hasOk p "zfs" && builtins.isAttrs p.zfs && (p.zfs ? kernelModuleAttribute) then p.zfs.kernelModuleAttribute else "zfs";
        hostKernelDrv  = hp.kernel.drvPath;
        hostKmodDrvs =
          if sp.filesystem == "bcachefs" && hasOk hp "bcachefs" then [ hp.bcachefs.drvPath ]
          else if sp.filesystem == "zfs" && hasOk hp zfsAttr then [ hp.${zfsAttr}.drvPath ]
          else [];
        hostPatchedDrvs =
          builtins.concatLists (map (k: optDrv p k) (builtins.attrNames ((kv.host or {}).packagePatches or {})));
        hasHostPatches = ((kv.host.packagePatches or {}) != {});
        needsCustomHost = (hostKernelDrv != stockKernelDrv) || hasHostPatches;
        sandboxVms = kv.normalizedVms or [];
        appVms     = kv.normalizedAppVms or [];
        fbBin = ((kv.bootstrap or {}).fallbackBinaryFriendly or false) == true;
        allowPre = kv.allowPrebuiltBinaries or true;
        guestProfSet = ws.config.kikko.guest.uniqueVmProfiles or {};
        appProfSet   = ws.config.kikko.microvm.appVmProfiles or {};
        sandboxKeys = builtins.attrNames guestProfSet;
        appOnlyKeys = builtins.filter (k: !(guestProfSet ? ${k})) (builtins.attrNames appProfSet);
        mkProfileEntry = kind: profSet: k:
          let
            prof = profSet.${k};
            kDrv = prof.guestConfig.boot.kernelPackages.kernel.drvPath;
            sMembers = builtins.filter (v: (v.profileKey or "") == k) sandboxVms;
            aMembers = builtins.filter (v: (v.profileKey or "") == k) appVms;
            sIds = map (v: v.id) sMembers;
            aIds = builtins.concatLists (map (v: dedup [ v.shortAlias v.appKey ]) aMembers);
            anyHelix = builtins.any (v: ((v.helix or {}).enable or true)) sMembers;
            patchedNames = dedup (builtins.concatLists (map (v: builtins.attrNames (v.packagePatches or {})) (sMembers ++ aMembers)));
            sysPkgs = prof.guestConfig.environment.systemPackages or [];
            patchedDrvs =
              if fbBin || patchedNames == [] then []
              else map (pkg: pkg.drvPath) (builtins.filter (pkg: (pkg ? drvPath) && builtins.elem (pkg.pname or "") patchedNames) sysPkgs);
            sourceDrvs = dedup (
              (if !fbBin && sMembers != [] then optDrv p "herdr" else [])
              ++ (if !fbBin && anyHelix then
                    optDrv p "steel-helix" ++ optDrv p "helix-steel"
                    ++ optDrv p "hx-nrepl-dylib" ++ optDrv p "hx-file-watcher-dylib" ++ optDrv p "hx-scooter-dylib"
                  else [])
              ++ (if !fbBin && !allowPre && sMembers != [] then
                    optDrv p "kwt"
                    ++ optDrv p "comview"
                    ++ (if builtins.any (v: (v.languages or {}).zig or false) sMembers then optDrv p "zigdoc" else [])
                    ++ (if builtins.any (v:
                          ((v.lsp or {}).enable or true)
                          && ((((v.lsp or {}).providers or {}).clojure or "clj-pulse") == "clj-pulse")
                          && (((v.languages or {}).clojure or false) || ((v.languages or {}).clojurescript or false) || ((v.languages or {}).letgo or false) || ((v.languages or {}).carp or false) || ((v.languages or {}).clojuredart or false) || ((v.languages or {}).jank or false) || ((v.languages or {}).jolt or false))
                        ) sMembers then optDrv p "clj-pulse" else [])
                    ++ (if builtins.any (v: (v.languages or {}).letgo or false) sMembers then optDrv p "let-go" else [])
                  else [])
              ++ (if !fbBin && builtins.any (v: (v.languages or {}).carp or false) sMembers then optDrv p "carp" else [])
              ++ (if !fbBin && builtins.any (v: (v.languages or {}).jank or false) sMembers then optDrv p "jank" else [])
              ++ (if !fbBin && builtins.any (v: (v.languages or {}).jolt or false) sMembers then optDrv p "jolt" else [])
              ++ patchedDrvs
            );
            baseAttr =
              if kind == "sandbox" then
                "nixosConfigurations.workstation.config.kikko.guest.uniqueVmProfiles." + k
              else
                "nixosConfigurations.workstation.config.kikko.microvm.appVmProfiles." + k;
          in
          {
            profileKey      = k;
            inherit kind sourceDrvs;
            vmIds           = dedup (sIds ++ aIds);
            kernelDrv       = kDrv;
            isCustomKernel  = kDrv != stockKernelDrv;
            storeImgAttr    = baseAttr + ".guestStoreImg";
            closureInfoAttr = baseAttr + ".guestClosureInfo";
            toplevelAttr    = baseAttr + ".guestToplevel";
            storeImgDrv     = prof.guestStoreImg.drvPath;
            closureInfoDrv  = prof.guestClosureInfo.drvPath;
            toplevelDrv     = prof.guestToplevel.drvPath;
          };
      in
      {
        hostName                   = kv.hostName or "kikko";
        privCmd                    = if (kv.useDoas or false) then "doas" else "sudo";
        hostMinimal                = (kv.host or {}).minimal or false;
        hostKernel                 = if builtins.isString ((kv.host or {}).kernel or null) then kv.host.kernel else "custom-fn";
        hostKernelDrv              = hostKernelDrv;
        hostKmodDrvs               = hostKmodDrvs;
        hostPatchedDrvs            = hostPatchedDrvs;
        isCustomHostKernel         = hostKernelDrv != stockKernelDrv;
        inherit hasHostPatches needsCustomHost;
        filesystem                 = sp.filesystem;
        airgap                     = kv.airgap or false;
        ignoreUpstreamSubstituters = (kv.bootstrap or {}).ignoreUpstreamSubstituters or false;
        extraSubstituters          = (kv.bootstrap or {}).extraSubstituters or [];
        extraTrustedPublicKeys     = (kv.bootstrap or {}).extraTrustedPublicKeys or [];
        bootstrapMode              = (kv.bootstrap or {}).mode or "two-phase";
        vmProfiles                 = (map (mkProfileEntry "sandbox" guestProfSet) sandboxKeys)
                                     ++ (map (mkProfileEntry "app" appProfSet) appOnlyKeys);
      }```)
  (def offline-args (if (get opts :offline?) @["--offline"] @[]))
  (def argv (array/concat @[(nix-bin) "--extra-experimental-features" "nix-command flakes"]
                          offline-args
                          @["eval" "--json" (string "path:" abs-dir "#nixosConfigurations.workstation") "--apply" apply-expr]))
  (def res (run-capture argv (build-nix-config-env opts)))
  (when (not= (get res :exit-code) 0)
    (error (string "Failed to evaluate flake hydration plan:\n" (string/trim (get res :stderr)))))
  (json-decode (get res :stdout)))

(defn parse-dry-run-will-build
  "Parse `nix build --dry-run` output and return an array of .drv paths that will be built locally."
  [text]
  (def drvs @[])
  (var in-build? false)
  (each raw-line (string/split "\n" text)
    (cond
      (or (string/has-prefix? "this derivation will be built:" raw-line)
          (and (string/has-prefix? "these " raw-line)
               (string/find "derivations will be built:" raw-line)))
      (set in-build? true)

      (and in-build?
           (string/has-prefix? "  /nix/store/" raw-line)
           (string/has-suffix? ".drv" (string/trim raw-line)))
      (array/push drvs (string/trim raw-line))

      (set in-build? false)))
  drvs)

(defn- dedup-strings
  [xs]
  (def seen @{})
  (def out @[])
  (each x xs
    (when (and (string? x) (not= x "") (not (get seen x)))
      (put seen x true)
      (array/push out x)))
  out)

# -----------------------------------------------------------------------------
# Resilient Network Retry Supervisor
# -----------------------------------------------------------------------------
(defn- wait-for-network
  [opts]
  (def probe-url (resolve-effective-probe-url opts))
  (when (nil? probe-url)
    (break true))
  (def timeout-sec (or (get opts :net-wait-timeout) 60))
  (when (<= timeout-sec 0) (break true))
  (var elapsed 0)
  (while (< elapsed timeout-sec)
    (def res (run-capture ["curl" "--silent" "--fail" "--location" "--connect-timeout" "5" "--max-time" "8" probe-url]))
    (when (= (get res :exit-code) 0)
      (break true))
    (when (= elapsed 0)
      (printf "          Waiting up to %ds for network reachability (%s)..." timeout-sec probe-url))
    (ev/sleep 3)
    (+= elapsed 3))
  true)

(defn- probe-uncached-drvs
  [drv-paths opts]
  (def uniq (dedup-strings drv-paths))
  (when (= (length uniq) 0)
    (break {:ok true :uncached @[]}))
  (wait-for-network opts)
  (def targets (map |(string $ "^out") uniq))
  (def offline-args (if (get opts :offline?) @["--offline"] @[]))
  (def argv (array/concat @[(nix-bin) "--extra-experimental-features" "nix-command flakes"]
                          offline-args
                          @["build" "--dry-run"]
                          targets))
  (def res (run-capture argv (build-nix-config-env opts)))
  (when (not= (get res :exit-code) 0)
    (break {:ok false :stderr (string/trim (get res :stderr))}))
  (def combined (string (get res :stdout) "\n" (get res :stderr)))
  (def will-build (parse-dry-run-will-build combined))
  (def lookup @{})
  (each d will-build (put lookup d true))
  {:ok true :uncached (filter |(get lookup $) uniq)})

(defn- deterministic-nix-error?
  "Return true when stderr contains a deterministic Nix evaluation, assertion,
   or option-conflict error that cannot succeed on network retry."
  [stderr-text]
  (def s (or stderr-text ""))
  (truthy?
    (or (string/find "error: syntax error" s)
        (string/find "error: attribute '" s)
        (string/find "error: undefined variable" s)
        (string/find "error: infinite recursion" s)
        (string/find "error: assertion " s)
        (string/find "has conflicting definition values" s)
        (string/find "does not exist." s)
        (string/find "Failed assertions:" s))))

(defn- run-passthrough-capture-err
  "Run argv with inherited stdout and tee'd stderr so the user sees live output
   while the supervisor can detect deterministic Nix evaluation errors."
  [argv &opt env-overrides]
  (def env (if env-overrides (merge (os/environ) env-overrides) (os/environ)))
  (def proc (os/spawn argv :pe (merge env {:err :pipe})))
  (def err-buf @"")
  (def err-stream (get proc :err))
  (while (def chunk (ev/read err-stream 8192))
    (buffer/push err-buf chunk)
    (file/write stderr chunk)
    (file/flush stderr))
  (:close err-stream)
  {:exit-code (os/proc-wait proc) :stderr (string err-buf)})

(defn- run-supervised
  [label argv opts]
  (when (get opts :dry-run?)
    (printf "[DRY-RUN] (%s) %s" label (string/join argv " "))
    (break 0))
  (def max-retries (or (get opts :retries) 6))
  (var delay (or (get opts :retry-delay) 3))
  (def max-delay (or (get opts :retry-max-delay) 60))
  (var attempt 0)
  (var rc 1)
  (while true
    (wait-for-network opts)
    (def cur-opts
      (if (and (>= attempt 2) (not (get opts :flaky-net?)))
        (merge opts {:flaky-net? true})
        opts))
    (def res (run-passthrough-capture-err argv (build-nix-config-env cur-opts)))
    (set rc (get res :exit-code))
    (when (= rc 0)
      (break 0))
    (when (deterministic-nix-error? (get res :stderr))
      (eprintf "==> [%s] failed with deterministic evaluation/configuration error (exit %d); not retrying." label rc)
      (break rc))
    (when (>= attempt max-retries)
      (break rc))
    (++ attempt)
    (eprintf "==> [%s] failed (exit %d); retry %d/%d in %ds..." label rc attempt max-retries delay)
    (ev/sleep delay)
    (set delay (min max-delay (* delay 2))))
  rc)

(defn- confirm-uncached-build
  [label probe-res prebuild-hint priv-cmd opts]
  (def policy (or (get opts :on-uncached-build) "prompt"))
  (when (not (get probe-res :ok))
    (eprintf "WARNING: Binary-cache dry-run probe failed for %s:\n%s" label (or (get probe-res :stderr) "unknown error"))
    (if (or (= policy "abort")
            (and (= policy "prompt") (get opts :non-interactive?)))
      (do
        (eprintf "ERROR: Failing closed after cache probe error (pass --on-uncached-build compile or skip to override).")
        (break :abort))
      (if (= policy "skip")
        (break :skip)
        (break :compile))))
  (def uncached-drvs (or (get probe-res :uncached) @[]))
  (when (= (length uncached-drvs) 0)
    (break :compile))
  (printf "\nWARNING: %d uncached derivation(s) detected for %s:" (length uncached-drvs) label)
  (each d uncached-drvs
    (printf "  - %s" d))
  (printf "  Pre-build cache hint: %s" prebuild-hint)
  (case policy
    "compile" :compile
    "skip"    :skip
    "abort"   :abort
    (if (or (get opts :non-interactive?) (get opts :dry-run?))
      (do
        (eprintf "ERROR: Uncached build in non-interactive mode (pass --on-uncached-build compile or skip).")
        :abort)
      (do
        (print "  Options:")
        (print "    [1] Build locally on NVMe now (safe: Phase-1 rescue generation remains bootable)")
        (printf "    [2] Skip this stage for now (resume later with `%s kikko-hydrate`)" priv-cmd)
        (print "    [3] Abort")
        (prin "  Select [1/2/3] (default 1): ")
        (flush)
        (def raw-line (file/read stdin :line))
        (when (nil? raw-line)
          (eprintf "\nERROR: stdin reached EOF while awaiting confirmation; failing closed (pass --on-uncached-build compile or skip).")
          (break :abort))
        (def ans (string/trim raw-line))
        (case ans
          ""  :compile
          "1" :compile
          "2" :skip
          "3" :abort
          :abort)))))

# -----------------------------------------------------------------------------
# Stage Executors
# -----------------------------------------------------------------------------
(defn- switch-nixos-attr
  [flake-dir attr-name label opts]
  (def abs-dir (abs-path flake-dir))
  (def offline-args (if (get opts :offline?) @["--offline"] @[]))
  (def build-argv
    (array/concat @[(nix-bin) "--extra-experimental-features" "nix-command flakes"]
                  offline-args
                  @["build" "--keep-going" "--no-link"
                    (string "path:" abs-dir "#nixosConfigurations." attr-name ".config.system.build.toplevel")]))
  (printf "==> [%s] Realizing nixosConfigurations.%s ..." label attr-name)
  (def brc (run-supervised (string label " build") build-argv opts))
  (when (not= brc 0)
    (error (string label " build failed with exit code " brc)))

  # Toplevel is already realized on NVMe above; activate offline with zero substitution stalls.
  (def switch-argv
    @["nixos-rebuild" "switch" "--offline" "--option" "substitute" "false"
      "--flake" (string "path:" abs-dir "#" attr-name)])
  (printf "==> [%s] Activating nixosConfigurations.%s (offline, local store)..." label attr-name)
  (def src (run-supervised (string label " switch") switch-argv (merge opts {:offline? true})))
  (when (not= src 0)
    (error (string label " switch failed with exit code " src))))

(defn- file-sha256
  [path]
  (when (not (file-exists? path)) (break nil))
  (def res (run-capture ["sha256sum" path]))
  (if (= (get res :exit-code) 0)
    (first (string/split " " (string/trim (get res :stdout))))
    nil))

(defn- profile-stamp
  "Compute a revision-sensitive fingerprint tying a VM profile's GC roots to
   its evaluated derivations and `flake.lock` hash."
  [vp flake-lock-sha]
  (string (or flake-lock-sha "no-lock")
          "|" (or (get vp "storeImgDrv") "")
          "|" (or (get vp "closureInfoDrv") "")
          "|" (or (get vp "toplevelDrv") "")))

(defn- profile-gcroot-complete?
  [gcroot-dir pkey &opt expected-stamp state]
  # nix build --out-link <dir>/<pkey> for 3 real derivations creates <pkey>, <pkey>-1, <pkey>-2.
  (def links-ok?
    (and (symlink-exists? (string gcroot-dir "/" pkey))
         (symlink-exists? (string gcroot-dir "/" pkey "-1"))
         (symlink-exists? (string gcroot-dir "/" pkey "-2"))))
  (when (not links-ok?) (break false))
  (if (and expected-stamp state)
    (= (get-in state ["completedVmProfileStamps" pkey]) expected-stamp)
    true))

(defn- prune-stale-vm-gcroots!
  "Remove orphaned `<pkey>`, `<pkey>-1`, `<pkey>-2` symlinks in `gcroot-dir`
   whose profile keys are no longer present in `active-keys`."
  [gcroot-dir active-keys dry-run?]
  (when (not (dir-exists? gcroot-dir)) (break 0))
  (def keep @{})
  (each k active-keys
    (put keep k true)
    (put keep (string k "-1") true)
    (put keep (string k "-2") true))
  (var pruned 0)
  (each ent (sorted (os/dir gcroot-dir))
    (when (not (get keep ent))
      (def full (string gcroot-dir "/" ent))
      (if dry-run?
        (printf "[DRY-RUN] prune stale VM GC root %s" full)
        (try
          (do (os/rm full) (++ pruned))
          ([err] (eprintf "WARNING: Could not prune stale GC root %s: %s" full err))))))
  pruned)

(defn- warn-if-running-kernel-diverges
  []
  (def running (string/trim (get (run-capture ["uname" "-r"]) :stdout)))
  (def mods-dir "/run/current-system/kernel-modules/lib/modules")
  (when (and (not= running "") (dir-exists? mods-dir))
    (def entries (sorted (os/dir mods-dir)))
    (when (and (> (length entries) 0) (not (some |(= $ running) entries)))
      (printf "\n==> NOTICE: Newly activated Host kernel (%s) differs from running kernel (%s)."
              (string/join entries ", ") running)
      (print "            Reboot when convenient to boot into the newly activated hardened kernel.\n"))))

(defn- materialize-vm-profile
  [flake-dir vp gcroot-dir opts]
  (def abs-dir (abs-path flake-dir))
  (def pkey (get vp "profileKey"))
  (def vm-ids (string/join (or (get vp "vmIds") @[]) ", "))
  (def offline-args (if (get opts :offline?) @["--offline"] @[]))
  (def out-link (string gcroot-dir "/" pkey))
  (when (not (get opts :dry-run?))
    (ensure-dir gcroot-dir))
  # Build the 3 real derivations (guestToplevel already references & includes /kernel and /initrd).
  (def refs
    [(string "path:" abs-dir "#" (get vp "storeImgAttr"))
     (string "path:" abs-dir "#" (get vp "closureInfoAttr"))
     (string "path:" abs-dir "#" (get vp "toplevelAttr"))])
  (printf "==> [Stage 2c] Realizing VM profile %s (%s: %s)..." pkey (get vp "kind") vm-ids)
  (def argv
    (array/concat @[(nix-bin) "--extra-experimental-features" "nix-command flakes"]
                  offline-args
                  @["build" "--keep-going" "--out-link" out-link]
                  refs))
  (run-supervised (string "VM profile " pkey) argv opts))

(defn- persist-stage!
  [state-path state stage-key status &opt current-stage]
  (put (get state "stages") stage-key status)
  (when current-stage (put state "currentStage" current-stage))
  (put state "updatedAtUtc" (utc-now))
  (atomic-write-json state-path state))

# -----------------------------------------------------------------------------
# Commands
# -----------------------------------------------------------------------------
(defn- cmd-status
  [flake-dir state-path phase-path rescue-gcroot vm-gcroot-dir opts]
  (def state (load-bootstrap-state state-path))
  (def phase-info
    (if (file-exists? phase-path)
      (try (json-decode (slurp phase-path)) ([_] nil))
      nil))
  (def priv-cmd (or (when phase-info (get phase-info "privCmd")) "sudo"))
  (def rescue-pinned? (symlink-exists? rescue-gcroot))
  (def rooted-vms
    (if (dir-exists? vm-gcroot-dir)
      (sorted (filter |(nil? (peg/match '(* (some (if-not "-" 1)) "-" (some (range "09")) -1) $))
                      (os/dir vm-gcroot-dir)))
      @[]))
  (def uname-res (run-capture ["uname" "-r"]))
  (def running-kernel (string/trim (get uname-res :stdout)))
  (def payload
    {"activePhase" (if phase-info (get phase-info "phase") "unknown")
     "needsHydration" (if phase-info (truthy? (get phase-info "needsHydration")) false)
     "runningKernel" running-kernel
     "flakeDir" (abs-path flake-dir)
     "rescueGcRootPinned" rescue-pinned?
     "rootedVmProfiles" rooted-vms
     "state" state})
  (if (get opts :json?)
    (print (json-encode payload))
    (do
      (print "=============================================================================")
      (print " Kikko Multi-Phase Bootstrap & Hydration Status (kikko-hydrate status)")
      (print "=============================================================================")
      (printf "Active System Phase : %s" (get payload "activePhase"))
      (printf "Running Kernel      : %s" running-kernel)
      (printf "Flake Directory     : %s" (abs-path flake-dir))
      (printf "Phase-1 Rescue Pin  : %s (%s)" (if rescue-pinned? "pinned" "pruned/absent") rescue-gcroot)
      (printf "GC-Rooted VM Stores : %d profile(s) in %s" (length rooted-vms) vm-gcroot-dir)
      (print "\nStage Progress (/var/lib/kikko/bootstrap-state.json):")
      (each sk ["phase1" "hostDesktop" "hostKernel" "guestVms" "activate"]
        (printf "  %-14s : %s" sk (or (get-in state ["stages" sk]) "pending")))
      (when (get payload "needsHydration")
        (printf "\nNext Step: run `%s kikko-hydrate` to resume Phase-2 hydration." priv-cmd)))))

(defn- execute-stages
  [flake-dir state-path vm-gcroot-dir target-stage opts]
  (def meta (eval-hydration-meta flake-dir opts))
  (def priv-cmd (or (get meta "privCmd") "sudo"))
  (def flake-lock-sha (file-sha256 (string (abs-path flake-dir) "/flake.lock")))
  (def eff-caches
    (if (> (length (or (get opts :caches) @[])) 0)
      (get opts :caches)
      (or (get meta "extraSubstituters") @[])))
  (def eff-keys
    (if (> (length (or (get opts :trusted-keys) @[])) 0)
      (get opts :trusted-keys)
      (or (get meta "extraTrustedPublicKeys") @[])))
  (def eff-opts
    (merge opts
           {:caches eff-caches :trusted-keys eff-keys}
           (if (truthy? (get meta "airgap")) {:airgap? true} {})
           (if (truthy? (get meta "ignoreUpstreamSubstituters")) {:ignore-upstream? true} {})))
  (def state (load-bootstrap-state state-path))
  (when (not (dictionary? (get state "completedVmProfileStamps")))
    (put state "completedVmProfileStamps" @{}))
  (when (and flake-lock-sha (not= (get state "flakeLockSha256") flake-lock-sha))
    # Flake inputs advanced since last hydration; keep completedVmProfileStamps per-profile
    # so only profiles whose derivations actually changed rebuild.
    (put state "flakeLockSha256" flake-lock-sha))
  (def plan (plan-hydration-stages meta state eff-opts))
  (def all-vm-keys (map |(get $ "profileKey") (or (get meta "vmProfiles") @[])))
  (def stage-alias
    {"host" "hostDesktop"
     "host-desktop" "hostDesktop"
     "kernel" "hostKernel"
     "host-kernel" "hostKernel"
     "vms" "guestVms"
     "guest-vms" "guestVms"
     "activate" "activate"})
  (def wanted-stage
    (when target-stage
      (or (get stage-alias target-stage)
          (error (string "Unknown stage '" target-stage "' (expected host, kernel, vms, or activate).")))))

  (var any-skipped? false)
  (var any-vm-failed? false)
  (each item plan
    (def st (get item :stage))
    (when (or (nil? wanted-stage) (= st wanted-stage))
      (case (get item :action)
        :already-done
        (printf "==> [%s] Already completed (pass --force to re-run)." st)

        :skip
        (do
          (printf "==> [%s] Skipping: %s" st (get item :reason))
          (when (and (not (get eff-opts :dry-run?))
                     (not (get eff-opts :skip-vms?))
                     (= (length (or (get eff-opts :only-vms) @[])) 0))
            (persist-stage! state-path state st "skipped")))

        :run
        (case st
          "hostDesktop"
          (do
            (def label (if (truthy? (get meta "hostMinimal"))
                         "Stage 2a: Full Minimal Host (stock 6.18)"
                         "Stage 2a: Desktop Host (stock 6.18)"))
            (switch-nixos-attr flake-dir "workstation-host" label eff-opts)
            (when (not (get eff-opts :dry-run?))
              (persist-stage! state-path state "hostDesktop" "done" "stage2a-host")))

          "hostKernel"
          (do
            (def host-probe-drvs
              (array/concat @[(get meta "hostKernelDrv")]
                            (or (get meta "hostKmodDrvs") @[])
                            (or (get meta "hostPatchedDrvs") @[])))
            (def probe-res
              (if (get eff-opts :dry-run?)
                {:ok true :uncached @[]}
                (probe-uncached-drvs host-probe-drvs eff-opts)))
            (def decision
              (confirm-uncached-build
                "Stage 2b custom Host kernel / host.packagePatches"
                probe-res
                "nix run .#kikko-kernel -- build --cache /mnt/usb-cache"
                priv-cmd
                eff-opts))
            (case decision
              :abort (error "Aborted Stage 2b before compiling custom Host kernel.")
              :skip  (do
                       (set any-skipped? true)
                       (print "==> [Stage 2b] Deferred custom Host kernel; staying on stock 6.18 LTS for now."))
              :compile
              (do
                (switch-nixos-attr flake-dir "workstation-host-full" "Stage 2b: Hardened Host Kernel" eff-opts)
                (when (not (get eff-opts :dry-run?))
                  (persist-stage! state-path state "hostKernel" "done" "stage2b-host-full")
                  (warn-if-running-kernel-diverges)))))

          "guestVms"
          (do
            (def profiles (or (get item :profiles) @[]))
            (def custom-kdrvs
              (map |(get $ "kernelDrv") (filter |(truthy? (get $ "isCustomKernel")) profiles)))
            (def selected-source-drvs
              (reduce (fn [acc vp] (array/concat acc (or (get vp "sourceDrvs") @[]))) @[] profiles))
            (def heavy-probe-drvs (array/concat @[] custom-kdrvs selected-source-drvs))
            (def probe-res
              (if (or (get eff-opts :dry-run?) (= (length heavy-probe-drvs) 0))
                {:ok true :uncached @[]}
                (probe-uncached-drvs heavy-probe-drvs eff-opts)))
            (def decision
              (confirm-uncached-build
                "Stage 2c Guest VM kernels & source-built software"
                probe-res
                "nix run .#kikko-kernel -- build --include-sources --cache /mnt/usb-cache"
                priv-cmd
                eff-opts))
            (case decision
              :abort (error "Aborted Stage 2c before compiling uncached Guest VM kernels/sources.")
              :skip  (do
                       (set any-skipped? true)
                       (print "==> [Stage 2c] Deferred Guest VM materialization; Host remains fully usable."))
              :compile
              (do
                (def done-set @{})
                (each k (or (get state "completedVmProfiles") @[]) (put done-set k true))
                (def stamps (or (get state "completedVmProfileStamps") @{}))
                (put state "completedVmProfileStamps" stamps)
                (def failed-arr @[])
                (each vp profiles
                  (def pkey (get vp "profileKey"))
                  (def stamp (profile-stamp vp flake-lock-sha))
                  (if (and (not (get eff-opts :force?))
                           (get done-set pkey)
                           (profile-gcroot-complete? vm-gcroot-dir pkey stamp state))
                    (printf "==> [Stage 2c] VM profile %s already GC-rooted for current flake revision; skipping." pkey)
                    (do
                      (def rc (materialize-vm-profile flake-dir vp vm-gcroot-dir eff-opts))
                      (if (= rc 0)
                        (do
                          (put done-set pkey true)
                          (put stamps pkey stamp)
                          (when (not (get eff-opts :dry-run?))
                            (put state "completedVmProfiles" (sorted (keys done-set)))
                            (atomic-write-json state-path state)))
                        (do
                          (set any-vm-failed? true)
                          (array/push failed-arr pkey)
                          (eprintf "WARNING: VM profile %s failed to build (exit %d)." pkey rc)
                          (when (not (get eff-opts :keep-going-vms?))
                            (error (string "Guest VM profile '" pkey "' failed (pass --keep-going-vms to continue past individual VM failures)."))))))))
                (when (not (get item :partial?))
                  (def pruned (prune-stale-vm-gcroots! vm-gcroot-dir all-vm-keys (get eff-opts :dry-run?)))
                  (when (> pruned 0)
                    (printf "==> [Stage 2c] Pruned %d stale VM GC root(s) from %s." pruned vm-gcroot-dir)))
                (when (not (get eff-opts :dry-run?))
                  (def all-done?
                    (and (= (length failed-arr) 0)
                         (all |(truthy? (get done-set $)) all-vm-keys)))
                  (put state "failedVmProfiles" failed-arr)
                  (persist-stage! state-path state "guestVms"
                                  (if all-done? "done" "partial")
                                  "stage2c-vms")))))

          "activate"
          (if (or any-skipped? any-vm-failed?)
            (print "==> [Stage 2d] Deferring final `workstation` switch because an earlier stage was skipped or partially failed.")
            (do
              (switch-nixos-attr flake-dir "workstation" "Stage 2d: Final Full Workstation" eff-opts)
              (when (not (get eff-opts :dry-run?))
                (persist-stage! state-path state "activate" "done" "complete")
                (print "\n==> [OK] Kikko Phase-2 hydration complete! Full workstation is active.")
                (print "         Phase-1 rescue GC root remains pinned at /nix/var/nix/gcroots/kikko-phase1-rescue")
                (printf "         (remove anytime with `%s kikko-hydrate prune-rescue`).\n" priv-cmd)))))))))

(defn- cmd-prune-rescue
  [rescue-gcroot opts]
  (if (not (symlink-exists? rescue-gcroot))
    (printf "Phase-1 rescue GC root is not present (%s)." rescue-gcroot)
    (if (get opts :dry-run?)
      (printf "[DRY-RUN] rm -f %s" rescue-gcroot)
      (do
        (os/rm rescue-gcroot)
        (printf "==> Removed Phase-1 rescue GC root (%s)." rescue-gcroot)))))

# -----------------------------------------------------------------------------
# Deterministic Offline Self-Test Suite (wired into scripts/verify.janet)
# -----------------------------------------------------------------------------
(defn- run-self-test
  []
  # 1. JSON roundtrip
  (def rt (json-decode (json-encode {"stage" "phase1" "ok" true "count" 3 "vms" ["sandbox" "omni"]})))
  (assert (= (get rt "stage") "phase1") "json string")
  (assert (= (get rt "ok") true) "json bool")
  (assert (= (length (get rt "vms")) 2) "json array")

  # 2. Cache URI normalization, airgap substitute override & probe URL resolution
  (assert (= (normalize-cache-uri "/mnt/usb-cache") "file:///mnt/usb-cache?priority=10&trusted=1")
          "local path cache uri")
  (assert (= (normalize-cache-uri "https://cache.corp.internal") "https://cache.corp.internal?priority=10")
          "https cache uri")
  (def nix-env (build-nix-config-env {:caches @["/mnt/usb-cache"] :ignore-upstream? true}))
  (assert (truthy? (string/find "substitute = true" (get nix-env "NIX_CONFIG")))
          "explicit --cache overrides airgap substitute=false")
  (assert (nil? (resolve-effective-probe-url {:ignore-upstream? true :caches @["/mnt/usb-cache"]}))
          "ignore-upstream with local cache skips HTTP probe")
  (assert (= (resolve-effective-probe-url {:ignore-upstream? true :caches @["https://cache.corp.internal/kikko"]})
             "https://cache.corp.internal/kikko/nix-cache-info")
          "ignore-upstream derives HTTP cache probe URL")
  (assert (nil? (resolve-effective-probe-url {:airgap? true})) "airgap skips network probe")

  # 3. Dry-run parser
  (def sample-dry
    "these 2 derivations will be built:\n  /nix/store/aaa-linux-6.18.63.drv\n  /nix/store/bbb-herdr.drv\nthese 10 paths will be fetched:\n  /nix/store/ccc-foo\n")
  (def parsed-drvs (parse-dry-run-will-build sample-dry))
  (assert (= (length parsed-drvs) 2) "expected 2 drvs from dry-run")
  (assert (= (get parsed-drvs 0) "/nix/store/aaa-linux-6.18.63.drv") "first drv")

  # 4. Stage planning across topologies, partial VM selection & minimal host parity
  (def full-meta
    {"hostMinimal" false
     "needsCustomHost" true
     "vmProfiles" [{"profileKey" "pk1" "kind" "sandbox" "vmIds" ["sandbox"]}
                   {"profileKey" "pk2" "kind" "app" "vmIds" ["firefox" "app-firefox"]}]})
  (def st0 (default-bootstrap-state))
  (def plan0 (plan-hydration-stages full-meta st0 {}))
  (assert (= (length plan0) 4) "4 stages planned")
  (assert (= (get (get plan0 0) :action) :run) "hostDesktop runs")
  (assert (= (get (get plan0 1) :action) :run) "hostKernel runs")
  (assert (= (get (get plan0 2) :action) :run) "guestVms runs")
  (assert (= (length (get (get plan0 2) :profiles)) 2) "2 VM profiles")

  # Resume after hostDesktop done + --only-vms app-firefox defers Stage 2d activate
  (put (get st0 "stages") "hostDesktop" "done")
  (def plan1 (plan-hydration-stages full-meta st0 {:only-vms @["app-firefox"]}))
  (assert (= (get (get plan1 0) :action) :already-done) "hostDesktop already done on resume")
  (assert (= (length (get (get plan1 2) :profiles)) 1) "only-vms matches appKey app-firefox")
  (assert (= (get (get plan1 3) :action) :skip) "partial --only-vms defers Stage 2d activate")

  # Unknown VM selector fails explicitly
  (def bad-sel-failed?
    (try
      (do (plan-hydration-stages full-meta st0 {:only-vms @["nonexistent-vm"]}) false)
      ([_] true)))
  (assert bad-sel-failed? "unknown VM selector must raise error")

  # Minimal stock-6.18 zero-VM host STILL runs Stage 2a (restores kikko-ctl/firmware/rootfs)
  (def min-meta {"hostMinimal" true "needsCustomHost" false "vmProfiles" []})
  (def plan-min (plan-hydration-stages min-meta (default-bootstrap-state) {}))
  (assert (= (get (get plan-min 0) :action) :run) "minimal host still promotes from phase1 to workstation-host")
  (assert (= (get (get plan-min 1) :action) :skip) "stock kernel skips custom kernel")
  (assert (= (get (get plan-min 2) :action) :skip) "zero VMs skips guestVms")

  # 5. Atomic JSON state roundtrip & world-readable 0644 permission
  (def tmp-state (string "/tmp/kikko-hydrate-selftest-" (math/floor (* (os/clock) 1000000)) ".json"))
  (atomic-write-json tmp-state st0)
  (def st-mode (get (os/stat tmp-state) :permissions))
  (def reloaded (load-bootstrap-state tmp-state))
  (try (os/rm tmp-state) ([_] nil))
  (assert (= st-mode "rw-r--r--") (string "expected rw-r--r-- on state file, got " st-mode))
  (assert (= (get-in reloaded ["stages" "hostDesktop"]) "done") "atomic state reload")

  # 6. Deterministic error detection, revision-aware VM GC root stamps & stale GC root pruning
  (assert (deterministic-nix-error? "error: attribute 'foo' missing") "missing attr is deterministic")
  (assert (deterministic-nix-error? "The option `x' has conflicting definition values") "option conflict is deterministic")
  (assert (not (deterministic-nix-error? "error: unable to download 'https://cache.nixos.org/x'")) "network error is retryable")
  (def tmp-gc (string "/tmp/kikko-hydrate-gc-" (math/floor (* (os/clock) 1000000))))
  (ensure-dir tmp-gc)
  (os/symlink "/nix/store/dummy-a" (string tmp-gc "/pk1"))
  (os/symlink "/nix/store/dummy-b" (string tmp-gc "/pk1-1"))
  (os/symlink "/nix/store/dummy-c" (string tmp-gc "/pk1-2"))
  (os/symlink "/nix/store/dummy-old" (string tmp-gc "/stale-pk"))
  (def vp-sample {"profileKey" "pk1" "storeImgDrv" "/nix/store/a.drv" "closureInfoDrv" "/nix/store/b.drv" "toplevelDrv" "/nix/store/c.drv"})
  (def stamp-old (profile-stamp vp-sample "lock-v1"))
  (def stamp-new (profile-stamp vp-sample "lock-v2"))
  (def st-gc @{"completedVmProfileStamps" @{"pk1" stamp-old}})
  (assert (profile-gcroot-complete? tmp-gc "pk1" stamp-old st-gc) "matching flake.lock stamp skips rebuild")
  (assert (not (profile-gcroot-complete? tmp-gc "pk1" stamp-new st-gc)) "updated flake.lock invalidates stale GC root")
  (def pruned-n (prune-stale-vm-gcroots! tmp-gc @["pk1"] false))
  (assert (= pruned-n 1) "stale VM GC root pruned")
  (assert (not (symlink-exists? (string tmp-gc "/stale-pk"))) "stale symlink removed")
  (each f (os/dir tmp-gc) (try (os/rm (string tmp-gc "/" f)) ([_] nil)))
  (try (os/rmdir tmp-gc) ([_] nil))

  (print "[PASS] kikko-hydrate --self-test: JSON, cache/airgap URIs, dry-run parser, stage planner, GC pruning, and 0644 state passed."))

# -----------------------------------------------------------------------------
# CLI Usage & Argument Parser
# -----------------------------------------------------------------------------
(defn- print-usage
  []
  (print `Usage: kikko-hydrate [command] [OPTIONS]

Commands:
  run (default)                Resume/execute all remaining Phase-2 stages on NVMe:
                                 2a. host-desktop -> workstation-host (stock 6.18 LTS)
                                 2b. host-kernel  -> workstation-host-full (custom Host kernel)
                                 2c. vms          -> GC-root each unique Guest/App VM profile
                                 2d. activate     -> offline nixos-rebuild switch #workstation
  status [--json]              Display current bootstrap phase, stage status & VM GC roots
  stage <host|kernel|vms|activate>
                               Execute a single Phase-2 stage directly
  vm <all|id1,id2>             Build & GC-root Guest/App VM profile(s) independently of Host
  sync-vms                     Alias for: kikko-hydrate vm all
  prune-rescue                 Remove /nix/var/nix/gcroots/kikko-phase1-rescue

Options:
  --flake, -f <dir>            Path to Kikko flake directory (default: /etc/nixos)
  --state-file <path>          Override bootstrap state JSON path (default: /var/lib/kikko/bootstrap-state.json)
  --cache <uri|path>           Extra Nix binary cache (repeatable; local dirs auto-trusted, overrides airgap substitute=false)
  --trusted-public-key <key>   Trusted public key for signed caches (repeatable)
  --ignore-upstream-caches     Use only configured --cache sources (drop cache.nixos.org)
  --allow-unsigned-cache       Set require-sigs = false for unsigned LAN caches
  --offline                    Run 100% offline against local /nix/store + --cache
  --flaky-net                  Throttle to 4 HTTP/1.1 connections & 4 substitution jobs
  --retries <N>                Max outer retries per stage (default: 6)
  --net-wait-timeout <sec>     Max seconds to wait for reachability before each attempt (default: 60)
  --probe-url <url>            Override HTTPS reachability health-gate URL
  --on-uncached-build <mode>   Policy for uncached custom kernels: prompt | compile | skip | abort
  --only-vms <csv>             Limit Stage 2c / vm build to matching VM IDs, appKeys, or profileKeys
  --skip-vms                   Hydrate Host only (skip Guest/App VMs & final workstation switch)
  --keep-going-vms             Continue materializing remaining VMs if one VM profile fails
  --force                      Re-run stages even if marked done in bootstrap-state.json
  --non-interactive            Never prompt on TTY (fail closed on uncached builds unless overridden)
  --dry-run                    Print planned commands without modifying system or state
  --json                       Emit machine-readable JSON (status)
  --self-test                  Run offline verification self-tests
  -h, --help                   Show this help text`))

(defn main
  [& argv]
  (def cli-args (array/slice argv 1))
  (when (and (> (length cli-args) 0) (= (first cli-args) "--self-test"))
    (run-self-test)
    (os/exit 0))

  (var flake-dir (or (os/getenv "KIKKO_FLAKE_DIR") "/etc/nixos"))
  (var state-path (or (os/getenv "KIKKO_BOOTSTRAP_STATE") default-state-path))
  (var phase-path default-phase-path)
  (var rescue-gcroot default-rescue-gcroot)
  (var vm-gcroot-dir default-vm-gcroots-dir)
  (def opts @{:caches @[] :trusted-keys @[] :only-vms @[]})
  (def positional @[])

  (var idx 0)
  (while (< idx (length cli-args))
    (def a (get cli-args idx))
    (defn need-next [flag]
      (when (>= (+ idx 1) (length cli-args))
        (eprintf "ERROR: %s requires an argument." flag)
        (os/exit 1))
      (++ idx)
      (get cli-args idx))
    (case a
      "--flake"              (set flake-dir (need-next a))
      "-f"                   (set flake-dir (need-next a))
      "--state-file"         (set state-path (need-next a))
      "--cache"              (array/push (get opts :caches) (need-next a))
      "--trusted-public-key" (array/push (get opts :trusted-keys) (need-next a))
      "--ignore-upstream-caches" (put opts :ignore-upstream? true)
      "--allow-unsigned-cache"   (put opts :allow-unsigned? true)
      "--offline"            (put opts :offline? true)
      "--flaky-net"          (put opts :flaky-net? true)
      "--retries"            (put opts :retries (or (scan-number (need-next a)) 6))
      "--net-wait-timeout"   (put opts :net-wait-timeout (or (scan-number (need-next a)) 60))
      "--probe-url"          (put opts :probe-url (need-next a))
      "--on-uncached-build"
      (let [m (need-next a)]
        (when (not (or (= m "prompt") (= m "compile") (= m "skip") (= m "abort")))
          (eprintf "ERROR: --on-uncached-build expects prompt, compile, skip, or abort (got '%s')." m)
          (os/exit 1))
        (put opts :on-uncached-build m))
      "--only-vms"
      (each tok (string/split "," (need-next a))
        (def s (string/trim tok))
        (when (not= s "") (array/push (get opts :only-vms) s)))
      "--skip-vms"           (put opts :skip-vms? true)
      "--keep-going-vms"     (put opts :keep-going-vms? true)
      "--force"              (put opts :force? true)
      "--non-interactive"    (put opts :non-interactive? true)
      "--dry-run"            (put opts :dry-run? true)
      "--json"               (put opts :json? true)
      "-h"                   (do (print-usage) (os/exit 0))
      "--help"               (do (print-usage) (os/exit 0))
      (if (string/has-prefix? "-" a)
        (do (eprintf "ERROR: Unknown option '%s'." a) (os/exit 1))
        (array/push positional a)))
    (++ idx))

  (def known-cmds {"status" true "run" true "stage" true "vm" true "sync-vms" true "prune-rescue" true})
  (var cmd "run")
  (var cmd-args positional)
  (when (> (length positional) 0)
    (if (get known-cmds (first positional))
      (do
        (set cmd (first positional))
        (set cmd-args (array/slice positional 1)))
      (do
        (eprintf "ERROR: Unknown command '%s' (run with --help)." (first positional))
        (os/exit 1))))

  (when (and (not= cmd "status") (not (get opts :dry-run?)) (not= (current-euid) 0))
    (eprintf "ERROR: kikko-hydrate %s requires root privileges (re-run with sudo/doas, or pass --dry-run)." cmd)
    (os/exit 1))

  (try
    (case cmd
      "status"       (cmd-status flake-dir state-path phase-path rescue-gcroot vm-gcroot-dir opts)
      "run"
      (do
        (when (> (length cmd-args) 0)
          (error (string "Unexpected argument(s) to `run`: " (string/join cmd-args " "))))
        (execute-stages flake-dir state-path vm-gcroot-dir nil opts))
      "stage"
      (do
        (when (= (length cmd-args) 0)
          (error "stage requires an argument: host | kernel | vms | activate"))
        (execute-stages flake-dir state-path vm-gcroot-dir (first cmd-args) opts))
      "vm"
      (do
        (when (and (> (length cmd-args) 0) (not= (first cmd-args) "all"))
          (each tok (string/split "," (first cmd-args))
            (def s (string/trim tok))
            (when (not= s "") (array/push (get opts :only-vms) s))))
        (put opts :force? true)
        (execute-stages flake-dir state-path vm-gcroot-dir "vms" opts))
      "sync-vms"
      (do
        (put opts :force? true)
        (execute-stages flake-dir state-path vm-gcroot-dir "vms" opts))
      "prune-rescue" (cmd-prune-rescue rescue-gcroot opts)
      (error (string "Unknown command '" cmd "' (run with --help).")))
    ([err]
      (eprintf "ERROR: %s" err)
      (os/exit 1))))
