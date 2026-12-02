#!/usr/bin/env janet
# resources/bin/kikko-menu.janet
# =============================================================================
# Kikko Hierarchical Wayland Menu System (`kikko-menu`)
# =============================================================================
# Omarchy-inspired hierarchical launcher & control menu rendered via Fuzzel:
#   - Toggle semantics (`kikko-menu [toggle|summon|close] [route]`)
#   - Root hierarchy: Apps, VMs, Learn, Trigger, Style, Setup, System
#   - Direct routes: `apps`, `vms`, `learn`, `trigger`, `capture`, `share`,
#     `toggles`, `style`, `theme`, `background`, `setup`, `system`, `clipboard`
#   - Live `✓` checkmarks on desktop posture toggles & keyboard `󰁍  Back` navigation
# =============================================================================

(defn- getenv-nonempty
  [k &opt fallback]
  (def v (os/getenv k))
  (if (and v (not= v "")) v fallback))

(defn- command-in-path?
  [bin-name]
  (var found false)
  (each dir (string/split ":" (getenv-nonempty "PATH" ""))
    (when (and (not= dir "") (not found))
      (def st (try (os/stat (string dir "/" bin-name)) ([_] nil)))
      (when (and st (= (get st :mode) :file))
        (set found true))))
  found)

(defn- run-capture
  [argv]
  (try
    (do
      (def proc (os/spawn argv :p {:out :pipe :err :pipe}))
      (var out-s "")
      (var err-s "")
      (ev/gather
        (set out-s (or (:read (get proc :out) :all) ""))
        (set err-s (or (:read (get proc :err) :all) "")))
      (:close (get proc :out))
      (:close (get proc :err))
      (def code (os/proc-wait proc))
      {:exit-code code :stdout (string out-s) :stderr (string err-s)})
    ([err]
      {:exit-code 127 :stdout "" :stderr (string err)})))

(defn- spawn-detached
  [argv]
  (try
    (do (os/spawn argv :p) 0)
    ([err]
      (eprint "kikko-menu: failed to launch " (first argv) ": " err)
      1)))

(defn- spawn-term
  [title & cmd-argv]
  (def foot-bin (getenv-nonempty "KIKKO_FOOT_BIN" "foot"))
  (spawn-detached (array/concat @[foot-bin "-a" "TUI.float" "-T" title "-e"] cmd-argv)))

(defn- spawn-term-hold
  [title & cmd-argv]
  (def foot-bin (getenv-nonempty "KIKKO_FOOT_BIN" "foot"))
  (spawn-detached
    (array/concat
      @[foot-bin "-a" "TUI.float" "-T" title "-e" "sh" "-c"
        "\"$@\"; status=$?; echo; printf 'Press Enter to close... '; IFS= read -r _; exit $status" "_"]
      cmd-argv)))

(defn- menu-pid-file
  []
  (def rt (getenv-nonempty "XDG_RUNTIME_DIR" (string "/tmp/kikko-menu-" (getenv-nonempty "USER" "user"))))
  (string rt "/kikko-menu-fuzzel.pid"))

(defn- read-menu-fuzzel-pid
  []
  (def pf (menu-pid-file))
  (when-let [raw (try (string/trim (string (slurp pf))) ([_] nil))]
    (when (and (not= raw "") (= (string/trim (or (try (string (slurp (string "/proc/" raw "/comm"))) ([_] nil)) "")) "fuzzel"))
      raw)))

(defn- fuzzel-running?
  []
  (not (nil? (read-menu-fuzzel-pid))))

(defn- hyprlock-active?
  "Return true when a `hyprlock` screen-locker process owned by the current user
   is active, preventing `XF86PowerOff` or other bindings from spawning an
   invisible input-grabbing Fuzzel layer behind the lock screen."
  []
  (var locked false)
  (when-let [entries (try (os/dir "/proc") ([_] nil))]
    (each e entries
      (when (and (not locked) (> (length e) 0))
        (def b0 (get e 0))
        (when (and (>= b0 (chr "0")) (<= b0 (chr "9")))
          (when-let [comm (try (string/trim (string (slurp (string "/proc/" e "/comm")))) ([_] nil))]
            (when (= comm "hyprlock")
              (set locked true)))))))
  locked)

(defn- close-fuzzel!
  []
  (when-let [pid (read-menu-fuzzel-pid)]
    (run-capture ["kill" pid]))
  (try (os/rm (menu-pid-file)) ([_] nil))
  0)

(defn- fuzzel-dmenu
  [prompt-str items &opt width]
  (when (= (length items) 0)
    (break nil))
  (def fuzzel-bin (getenv-nonempty "KIKKO_FUZZEL_BIN" "fuzzel"))
  (def w (string "--width=" (or width 42)))
  (def l (string "--lines=" (min 14 (length items))))
  (def proc
    (try
      (os/spawn [fuzzel-bin "--dmenu" (string "--prompt=" prompt-str) w l]
                :p {:in :pipe :out :pipe})
      ([_] nil)))
  (when (nil? proc) (break nil))
  (when-let [pid (get proc :pid)]
    (try (spit (menu-pid-file) (string pid "\n")) ([_] nil)))
  (var picked "")
  (var code 1)
  (defer
    (try (os/rm (menu-pid-file)) ([_] nil))
    (try (:write (get proc :in) (string (string/join items "\n") "\n")) ([_] nil))
    (try (:close (get proc :in)) ([_] nil))
    (set picked (string/trim (or (try (:read (get proc :out) :all) ([_] "")) "")))
    (try (:close (get proc :out)) ([_] nil))
    (set code (try (os/proc-wait proc) ([_] 1))))
  (if (and (= code 0) (not= picked ""))
    picked
    nil))

(defn- check-mark
  [on?]
  (if on? "  ✓" ""))

(defn- caffeine-active?
  []
  (= (string/trim (get (run-capture ["kikko-caffeine" "status"]) :stdout)) "on"))

(defn- nightlight-active?
  []
  (= (string/trim (get (run-capture ["kikko-nightlight" "status"]) :stdout)) "on"))

(defn- bar-active?
  []
  (= (get (run-capture ["pgrep" "-x" "waybar"]) :exit-code) 0))

(defn- scrolling-layout-active?
  []
  (= (string/trim (get (run-capture ["kikko-hypr" "layout-status"]) :stdout)) "scrolling"))

(defn- no-gaps-active?
  []
  (= (string/trim (get (run-capture ["kikko-hypr" "gaps-status"]) :stdout)) "off"))

(defn- screenrecord-active?
  []
  (def rt (getenv-nonempty "XDG_RUNTIME_DIR" "/tmp"))
  (def pidf (string rt "/kikko-wf-recorder.pid"))
  (def pid (try (string/trim (slurp pidf)) ([_] "")))
  (if (= pid "")
    false
    (let [comm (try (string/trim (slurp (string "/proc/" pid "/comm"))) ([_] ""))]
      (and (= comm "wf-recorder")
           (= (get (run-capture ["kill" "-0" pid]) :exit-code) 0)))))

(defn- configured-vm-rows
  []
  (def raw (getenv-nonempty "KIKKO_VM_MENU_LINES" ""))
  (if (= raw "")
    @[]
    (filter |(not= $ "") (string/split "\n" raw))))

(defn- configured-app-aliases
  []
  (def raw (getenv-nonempty "KIKKO_APP_ALIASES" ""))
  (if (= raw "")
    @[]
    (filter |(not= $ "") (string/split " " raw))))

(defn- pick-vm-id
  [prompt-str]
  (def rows (configured-vm-rows))
  (cond
    (= (length rows) 0)
    (let [r (run-capture ["kikko-ctl" "resolve-vm"])]
      (if (= (get r :exit-code) 0) (string/trim (get r :stdout)) nil))

    (= (length rows) 1)
    (first (string/split " " (first rows)))

    (when-let [sel (fuzzel-dmenu prompt-str rows 58)]
      (first (string/split " " sel)))))

(defn- pick-app-alias
  [prompt-str]
  (def apps (configured-app-aliases))
  (cond
    (= (length apps) 0) nil
    (= (length apps) 1) (first apps)
    (when-let [sel (fuzzel-dmenu prompt-str (map |(string "󰀻  " $) apps) 38)]
      (string/trim (last (string/split "  " sel))))))

(defn- cliphist-base-args
  []
  (def rt (os/getenv "XDG_RUNTIME_DIR"))
  (if (and rt (not= rt ""))
    ["cliphist" "-db-path" (string rt "/cliphist/db")]
    ["cliphist"]))

(defn- open-clipboard-menu!
  []
  (def ch (cliphist-base-args))
  (def r (run-capture [;ch "list"]))
  (def lines
    (filter |(not= $ "") (string/split "\n" (string/trimr (get r :stdout)))))
  (if (= (length lines) 0)
    (do
      (run-capture [(getenv-nonempty "KIKKO_NOTIFY_BIN" "notify-send")
                    "-t" "1600" "Clipboard Empty" "No entries recorded in cliphist"])
      0)
    (do
      (def items (array/concat @["󰆴  Wipe Clipboard History"] lines))
      (when-let [sel (fuzzel-dmenu "  Clipboard ❯ " items 64)]
        (if (= sel "󰆴  Wipe Clipboard History")
          (do
            (run-capture [;ch "wipe"])
            (run-capture ["wl-copy" "--clear"])
            (run-capture [(getenv-nonempty "KIKKO_NOTIFY_BIN" "notify-send")
                          "-t" "1600" "Clipboard Cleared" "All cliphist entries wiped"]))
          (try
            (let [dec (os/spawn [;ch "decode"] :p {:in :pipe :out :pipe})]
              (try (:write (get dec :in) (string sel "\n")) ([_] nil))
              (try (:close (get dec :in)) ([_] nil))
              (def bytes (or (try (:read (get dec :out) :all) ([_] "")) ""))
              (try (:close (get dec :out)) ([_] nil))
              (os/proc-wait dec)
              (let [cp (os/spawn ["wl-copy"] :p {:in :pipe})]
                (try (:write (get cp :in) bytes) ([_] nil))
                (try (:close (get cp :in)) ([_] nil))
                (os/proc-wait cp)))
            ([_] nil))))
      0)))

(def canonical-routes
  {"root"       "root"
   "apps"       "apps"
   "app"        "apps"
   "vms"        "vms"
   "vm"         "vms"
   "learn"      "learn"
   "docs"       "learn"
   "trigger"    "trigger"
   "capture"    "capture"
   "screenshot" "capture"
   "share"      "share"
   "airlock"    "share"
   "toggle"     "toggles"
   "toggles"    "toggles"
   "toggle-menu" "toggles"
   "style"      "style"
   "theme"      "theme"
   "themes"     "theme"
   "background" "background"
   "wallpaper"  "background"
   "setup"      "setup"
   "settings"   "setup"
   "system"     "system"
   "power"      "system"
   "power-menu" "system"
   "clipboard"  "clipboard"})

(defn normalize-route
  [raw]
  (get canonical-routes (string/ascii-lower (string/trim (or raw "root"))) nil))

(defn- run-menu-route!
  [route &opt parent-route]
  (case route
    "apps"
    (let [proc (try (os/spawn [(getenv-nonempty "KIKKO_FUZZEL_BIN" "fuzzel")] :p) ([_] nil))]
      (when proc
        (when-let [pid (get proc :pid)]
          (try (spit (menu-pid-file) (string pid "\n")) ([_] nil)))
        (defer (try (os/rm (menu-pid-file)) ([_] nil))
          (try (os/proc-wait proc) ([_] nil)))))

    "theme"
    (spawn-detached ["kikko-theme" "switcher"])

    "background"
    (spawn-detached ["kikko-theme" "bg" "next"])

    "clipboard"
    (open-clipboard-menu!)

    "root"
    (let [entries @["󰀻  Apps"
                    "󰒋  VMs"
                    "󰧑  Learn"
                    "󱓞  Trigger"
                    "  Style"
                    "  Setup"
                    "  System"]
          sel (fuzzel-dmenu "󰍜  Kikko ❯ " entries 34)]
      (when sel
        (cond
          (string/find "Apps" sel)    (run-menu-route! "apps" "root")
          (string/find "VMs" sel)     (run-menu-route! "vms" "root")
          (string/find "Learn" sel)   (run-menu-route! "learn" "root")
          (string/find "Trigger" sel) (run-menu-route! "trigger" "root")
          (string/find "Style" sel)   (run-menu-route! "style" "root")
          (string/find "Setup" sel)   (run-menu-route! "setup" "root")
          (string/find "System" sel)  (run-menu-route! "system" "root"))))

    "vms"
    (let [dev-u (getenv-nonempty "KIKKO_DEV_USER" "dev")
          adm-u (getenv-nonempty "KIKKO_ADMIN_USER" "admin")
          gui?  (= (getenv-nonempty "KIKKO_GUI_FWD" "1") "1")
          entries @["󰍉  Fuzzy Find & Manage Fleet (vmfind)"
                    (string "  Attach Sandbox Shell (" dev-u ")")
                    (string "󰌋  Summon Sandbox as " adm-u)
                    ;(if gui? ["  Listen for Sandbox GUI (vmgui)"] [])
                    "󰀻  Launch Isolated App VM (kikko-app)"
                    "  Start Sandbox VM"
                    "  Stop Sandbox VM"
                    "󰄀  Live Checkpoint Sandbox VM"
                    "󰄀  Live Checkpoint App VM"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "󰒋  VMs ❯ " entries 48)]
      (when sel
        (cond
          (string/find "Back" sel) (run-menu-route! parent-route)
          (string/find "Fuzzy Find" sel) (spawn-detached ["vmfind" "--gui"])
          (string/find "Attach Sandbox" sel)
          (when-let [id (pick-vm-id "  Attach VM ❯ ")]
            (spawn-term (string "vm-" id) "vmshell" id "--auto-start" "-r"))
          (string/find "Summon Sandbox" sel)
          (when-let [id (pick-vm-id "󰌋  Admin VM ❯ ")]
            (spawn-term (string "vm-" id "-admin") "vmshell" id "--admin" "--auto-start" "-r"))
          (string/find "Listen for Sandbox GUI" sel)
          (when-let [id (pick-vm-id "  GUI VM ❯ ")]
            (spawn-term (string "vmgui-" id) "vmgui" id))
          (string/find "Launch Isolated App VM" sel)
          (when-let [app (pick-app-alias "󰀻  App VM ❯ ")]
            (spawn-detached ["kikko-app" app]))
          (string/find "Start Sandbox VM" sel)
          (when-let [id (pick-vm-id "  Start VM ❯ ")]
            (spawn-term "ai-vm-ctl" "ai-vm-ctl" "start" id))
          (string/find "Stop Sandbox VM" sel)
          (when-let [id (pick-vm-id "  Stop VM ❯ ")]
            (spawn-term "ai-vm-ctl" "ai-vm-ctl" "stop" id))
          (string/find "Live Checkpoint Sandbox" sel)
          (when-let [id (pick-vm-id "󰄀  Checkpoint VM ❯ ")]
            (def ts (string/trim (get (run-capture ["date" "+%Y%m%d-%H%M%S"]) :stdout)))
            (spawn-term-hold "vm-checkpoint" "ai-vm-ctl" "checkpoint" id ts))
          (string/find "Live Checkpoint App VM" sel)
          (when-let [app (pick-app-alias "󰄀  Checkpoint App VM ❯ ")]
            (def ts (string/trim (get (run-capture ["date" "+%Y%m%d-%H%M%S"]) :stdout)))
            (spawn-term-hold "app-checkpoint" "kikko-app" "checkpoint" app ts)))))

    "learn"
    (let [entries @["  Hyprland Keybindings"
                    "  Kikko Offline Handbook (TUI)"
                    "󰖟  Kikko Offline Handbook (HTML)"
                    "  Multiplexer Guide (Tmux & Zellij)"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "󰧑  Learn ❯ " entries 44)]
      (when sel
        (cond
          (string/find "Back" sel)         (run-menu-route! parent-route)
          (string/find "Keybindings" sel)  (spawn-detached ["kikko-keybindings"])
          (string/find "(TUI)" sel)        (spawn-term "kikko-docs" "kikko-docs")
          (string/find "(HTML)" sel)       (spawn-term "kikko-docs-html" "kikko-docs" "--html")
          (string/find "Multiplexer" sel)  (spawn-term "kikko-docs" "kikko-docs" "languages-and-editor"))))

    "trigger"
    (let [entries @["  Capture"
                    "  Clipboard History"
                    "󰥦  Share & Airlocks"
                    "  Toggle"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "󱓞  Trigger ❯ " entries 36)]
      (when sel
        (cond
          (string/find "Back" sel)      (run-menu-route! parent-route)
          (string/find "Capture" sel)   (run-menu-route! "capture" "trigger")
          (string/find "Clipboard" sel) (open-clipboard-menu!)
          (string/find "Share" sel)     (run-menu-route! "share" "trigger")
          (string/find "Toggle" sel)    (run-menu-route! "toggles" "trigger"))))

    "capture"
    (let [rec? (screenrecord-active?)
          entries @["  Screenshot Region"
                    "  Screenshot & Annotate (Satty)"
                    "  Screenshot Active Window"
                    "󰍹  Screenshot Fullscreen"
                    (if rec? "  Stop Screen Recording  ✓" "  Start Screen Recording")
                    "  Pick Screen Color (Hyprpicker)"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "  Capture ❯ " entries 44)]
      (when sel
        (cond
          (string/find "Back" sel)       (run-menu-route! parent-route)
          (string/find "Annotate" sel)   (spawn-detached ["kikko-capture" "annotate"])
          (string/find "Region" sel)     (spawn-detached ["kikko-capture" "region"])
          (string/find "Window" sel)     (spawn-detached ["kikko-capture" "window"])
          (string/find "Fullscreen" sel) (spawn-detached ["kikko-capture" "screen"])
          (string/find "Recording" sel)  (spawn-detached ["kikko-capture" "record"])
          (string/find "Color" sel)      (spawn-detached ["kikko-capture" "color"]))))

    "share"
    (let [entries @["󰅇  Push Host Clipboard to VM"
                    "󰅇  Pull VM Clipboard to Host"
                    "󰥦  Open 15m LocalSend LAN Window"
                    "  Open 30m Syncthing LAN Window"
                    "  Close All LAN App Ports"
                    "󰣀  Open 30m Strict SFTP Dropbox"
                    "󰣀  Open 30m Full SSH+SFTP Airlock"
                    "  Close SSH/SFTP Airlock"
                    "  Open 15m /tmp Exec Window (mise/cpanm/zef)"
                    "  Relock /tmp noexec"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "󰥦  Share ❯ " entries 48)]
      (when sel
        (cond
          (string/find "Back" sel)                  (run-menu-route! parent-route)
          (string/find "Push Host Clipboard" sel)   (spawn-detached ["kikko-clip" "push" "--gui"])
          (string/find "Pull VM Clipboard" sel)     (spawn-detached ["kikko-clip" "pull" "--gui"])
          (string/find "LocalSend LAN" sel)         (spawn-term-hold "kikko-lan" "kikko-lan" "window" "localsend" "15m")
          (string/find "Syncthing LAN" sel)         (spawn-term-hold "kikko-lan" "kikko-lan" "window" "syncthing" "30m")
          (string/find "Close All LAN" sel)         (spawn-term-hold "kikko-lan" "kikko-lan" "down" "all")
          (string/find "Strict SFTP" sel)           (spawn-term-hold "kikko-sftp" "kikko-sftp" "window" "30m")
          (string/find "Full SSH+SFTP" sel)         (spawn-term-hold "kikko-ssh" "kikko-ssh" "window" "30m")
          (string/find "Close SSH/SFTP" sel)        (spawn-term-hold "kikko-ssh" "kikko-ssh" "down")
          (string/find "/tmp Exec Window" sel)      (spawn-term-hold "kikko-tmp" "kikko-tmp" "window" "15m")
          (string/find "Relock /tmp" sel)           (spawn-term-hold "kikko-tmp" "kikko-tmp" "down"))))

    "toggles"
    (let [entries @[(string "󰅶  Stay Awake (Caffeine)" (check-mark (caffeine-active?)))
                    (string "󰔎  Nightlight (4300K)" (check-mark (nightlight-active?)))
                    (string "󱂬  Horizontal Scroll Layout" (check-mark (scrolling-layout-active?)))
                    (string "󰍜  Menu Bar (Waybar)" (check-mark (bar-active?)))
                    (string "  Zero Window Gaps" (check-mark (no-gaps-active?)))
                    "  1-Window Square Aspect"
                    "󰂵  Focused Window Transparency"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "  Toggle ❯ " entries 44)]
      (when sel
        (cond
          (string/find "Back" sel)         (run-menu-route! parent-route)
          (string/find "Stay Awake" sel)   (spawn-detached ["kikko-caffeine" "toggle"])
          (string/find "Nightlight" sel)   (spawn-detached ["kikko-nightlight" "toggle"])
          (string/find "Scroll Layout" sel)(spawn-detached ["kikko-hypr" "layout-toggle"])
          (string/find "Menu Bar" sel)     (spawn-detached ["kikko-hypr" "bar-toggle"])
          (string/find "Window Gaps" sel)  (spawn-detached ["kikko-hypr" "gaps-toggle"])
          (string/find "Square Aspect" sel)(spawn-detached ["kikko-hypr" "aspect-toggle"])
          (string/find "Transparency" sel) (spawn-detached ["kikko-hypr" "transparency-toggle"]))))

    "style"
    (let [entries @["󰸌  Theme"
                    "󰒭  Next Theme"
                    "  Cycle Background"
                    (string "󱂬  Workspace Layout (dwindle / scrolling)" (check-mark (scrolling-layout-active?)))
                    (string "󰍜  Menu Bar" (check-mark (bar-active?)))
                    (string "  Zero Window Gaps" (check-mark (no-gaps-active?)))
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "  Style ❯ " entries 48)]
      (when sel
        (cond
          (string/find "Back" sel)             (run-menu-route! parent-route)
          (string/find "Next Theme" sel)       (spawn-detached ["kikko-theme" "next"])
          (string/find "Theme" sel)            (spawn-detached ["kikko-theme" "switcher"])
          (string/find "Background" sel)       (spawn-detached ["kikko-theme" "bg" "next"])
          (string/find "Workspace Layout" sel) (spawn-detached ["kikko-hypr" "layout-toggle"])
          (string/find "Menu Bar" sel)         (spawn-detached ["kikko-hypr" "bar-toggle"])
          (string/find "Window Gaps" sel)      (spawn-detached ["kikko-hypr" "gaps-toggle"]))))

    "setup"
    (let [priv (getenv-nonempty "KIKKO_PRIV_CMD" "sudo")
          has-root-snaps? (not= (getenv-nonempty "KIKKO_SUPPORTS_ROOT_SNAPSHOTS" "1") "0")
          fcitx-cfg-bin (cond
                          (command-in-path? "fcitx5-config-qt") "fcitx5-config-qt"
                          (command-in-path? "fcitx5-configtool") "fcitx5-configtool"
                          nil)
          entries @["󰒓  Kikko Control Center TUI (kikko-ctl)"
                    "󰖩  Configure Wi-Fi (wpa_cli)"
                    ;(if fcitx-cfg-bin ["󰌌  Input Methods & Languages (fcitx5-config-qt)"] [])
                    "󰕾  Toggle Output Audio Mute"
                    "  Toggle Microphone Mute"
                    ;(if has-root-snaps? ["󰋊  Create Root CoW Snapshot"] [])
                    "🛡️  Run Health & 4K Security Audit (kikko-doctor)"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "  Setup ❯ " entries 52)]
      (when sel
        (cond
          (string/find "Back" sel)           (run-menu-route! parent-route)
          (string/find "Control Center" sel) (spawn-term "kikko-ctl" "kikko-ctl")
          (string/find "Wi-Fi" sel)          (spawn-term "wpa_cli" "kikko-ctl" "wifi" "cli")
          (string/find "Input Methods" sel)  (when fcitx-cfg-bin (spawn-detached [fcitx-cfg-bin]))
          (string/find "Audio Mute" sel)     (spawn-detached ["kikko-osd" "volume-mute"])
          (string/find "Microphone" sel)     (spawn-detached ["kikko-osd" "mic-mute"])
          (string/find "Snapshot" sel)       (spawn-term-hold "kikko-snapshot" "kikko-ctl" "snapshot" "create")
          (string/find "kikko-doctor" sel)   (spawn-term-hold "kikko-doctor" priv "kikko-doctor"))))

    "system"
    (let [priv (getenv-nonempty "KIKKO_PRIV_CMD" "sudo")
          entries @["  Lock"
                    "󰒲  Suspend"
                    "󰍃  Logout"
                    "󰜉  Reboot"
                    "󰐥  Shutdown"
                    ;(if parent-route ["󰁍  Back"] [])]
          sel (fuzzel-dmenu "  System ❯ " entries 32)]
      (when sel
        (cond
          (string/find "Back" sel)     (run-menu-route! parent-route)
          (string/find "Lock" sel)     (spawn-detached ["hyprlock"])
          (string/find "Suspend" sel)  (spawn-detached [priv "/run/current-system/sw/bin/systemctl" "suspend"])
          (string/find "Logout" sel)   (spawn-detached ["sh" "-c" "systemctl --user stop kikko-hyprland-session.target 2>/dev/null || true; exec hyprctl dispatch exit"])
          (string/find "Reboot" sel)   (spawn-detached [priv "/run/current-system/sw/bin/reboot"])
          (string/find "Shutdown" sel) (spawn-detached [priv "/run/current-system/sw/bin/poweroff"]))))))

(defn self-test
  []
  (assert (= (normalize-route "root") "root") "root route failed")
  (assert (= (normalize-route "theme") "theme") "theme route failed")
  (assert (= (normalize-route "toggle") "toggles") "toggle route alias failed")
  (assert (= (normalize-route "power-menu") "system") "power-menu alias failed")
  (assert (nil? (normalize-route "nonexistent")) "unknown route must return nil")
  (print "kikko-menu self-test ok")
  0)

(defn main
  [& args]
  (def a1 (or (get args 1) "toggle"))
  (when (= a1 "--self-test")
    (os/exit (self-test)))
  (when (or (= a1 "-h") (= a1 "--help") (= a1 "help"))
    (print "Usage: kikko-menu [toggle|summon|close] [root|apps|vms|learn|trigger|capture|share|toggle|style|theme|background|setup|system|clipboard]")
    (os/exit 0))
  (when (= a1 "close")
    (os/exit (close-fuzzel!)))

  (var toggle-mode? true)
  (var route-raw "root")
  (cond
    (= a1 "toggle")
    (do (set toggle-mode? true) (set route-raw (or (get args 2) "root")))

    (= a1 "summon")
    (do (set toggle-mode? false) (set route-raw (or (get args 2) "root")))

    (if-let [direct (normalize-route a1)]
      (do (set toggle-mode? true) (set route-raw direct))
      (do
        (eprint "kikko-menu: unknown verb or route '" a1 "'. Try 'kikko-menu --help'.")
        (os/exit 2))))

  (def route (normalize-route route-raw))
  (when (nil? route)
    (eprint "kikko-menu: unknown menu route '" route-raw "'.")
    (os/exit 2))

  (when (hyprlock-active?)
    (os/exit 0))

  (when (and toggle-mode? (fuzzel-running?))
    (os/exit (close-fuzzel!)))

  (run-menu-route! route)
  0)
