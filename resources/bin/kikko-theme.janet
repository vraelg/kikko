#!/usr/bin/env janet
# resources/bin/kikko-theme.janet
# =============================================================================
# Kikko Cross-Application Color Theme & Wallpaper Switcher (`kikko-theme`)
# =============================================================================
# Omarchy-compatible (`colors.toml`) live theme engine for Kikko's Host desktop:
#   - Default theme: `preto` (orthodox 24-step grayscale `vim-preto`)
#   - Discovers stock themes (`$KIKKO_THEMES_DIR`) overlaid with user themes in
#     `~/.config/kikko/themes/<slug>/` and `~/.config/omarchy/themes/<slug>/`
#   - Atomically synthesizes `~/.local/state/kikko/current/theme/*` across:
#     Hyprland (`hyprland.lua`), Hyprlock (`hyprlock.conf`), Waybar (`waybar.css`),
#     Foot (`foot.ini` + live PTY OSC 10/11/12/17/19 & 4;0..15), Fuzzel (`fuzzel.ini`),
#     Fnott (`fnott.ini`), Wob (`wob.ini`), Tmux (`tmux.conf` + live client reload),
#     and Host standalone Vim (`vim.vim`)
#   - Cycles or generates theme-matched wallpapers (`swaybg.service`)
# =============================================================================

(defn- getenv-nonempty
  [k &opt fallback]
  (def v (os/getenv k))
  (if (and v (not= v "")) v fallback))

(defn- path-join
  [& parts]
  (string/join parts "/"))

(defn- stat-mode
  [p]
  (when-let [st (os/stat p)]
    (get st :mode)))

(defn- file-exists?
  [p]
  (= (stat-mode p) :file))

(defn- dir-exists?
  [p]
  (= (stat-mode p) :directory))

(defn- executable-file?
  [p]
  (when-let [st (os/stat p)]
    (and (= (get st :mode) :file)
         (string/find "x" (or (get st :permissions) "")))))

(defn- ensure-dir
  [p]
  (def segs (string/split "/" p))
  (var cur (if (string/has-prefix? "/" p) "" "."))
  (each s segs
    (when (not= s "")
      (set cur (if (or (= cur "") (= cur "/")) (string "/" s) (string cur "/" s)))
      (when (not (dir-exists? cur))
        (try (os/mkdir cur) ([_] nil))))))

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

(defn slugify-theme-name
  "Normalize `'Tokyo Night'` or `'tokyo_night'` into `'tokyo-night'`."
  [raw]
  (when (not (bytes? raw)) (break ""))
  (def low (string/ascii-lower (string/trim (string raw))))
  (def buf @"")
  (var prev-dash false)
  (each b low
    (cond
      (or (and (>= b (chr "a")) (<= b (chr "z")))
          (and (>= b (chr "0")) (<= b (chr "9"))))
      (do (buffer/push-byte buf b) (set prev-dash false))

      (or (= b (chr "-")) (= b (chr "_")) (= b (chr " ")))
      (when (and (> (length buf) 0) (not prev-dash))
        (buffer/push-byte buf (chr "-"))
        (set prev-dash true))))
  (var res (string buf))
  (while (string/has-suffix? "-" res)
    (set res (string/slice res 0 (- (length res) 1))))
  res)

(defn valid-theme-slug?
  [slug]
  (and (string? slug)
       (> (length slug) 0)
       (nil? (string/find ".." slug))
       (nil? (string/find "/" slug))
       (not (string/has-prefix? "." slug))
       (truthy? (peg/match '(* (range "az" "09") (any (+ (range "az" "09") "-")) -1) slug))))

(defn humanize-theme-slug
  [slug]
  (if (= slug "preto")
    "Preto (Monochrome)"
    (string/join
      (map (fn [w]
             (if (= (length w) 0)
               ""
               (string (string/ascii-upper (string/slice w 0 1)) (string/slice w 1))))
           (string/split "-" slug))
      " ")))

(defn normalize-hex-color
  "Normalize `#RRGGBB`, `RRGGBB`, or `#RGB` into lowercase `#rrggbb` (or `nil` if invalid)."
  [raw]
  (when (not (string? raw)) (break nil))
  (def s0 (string/ascii-lower (string/trim raw)))
  (def s (if (string/has-prefix? "#" s0) (string/slice s0 1) s0))
  (cond
    (and (= (length s) 6) (peg/match '(* (repeat 6 (range "09" "af")) -1) s))
    (string "#" s)

    (and (= (length s) 3) (peg/match '(* (repeat 3 (range "09" "af")) -1) s))
    (let [c0 (string/slice s 0 1)
          c1 (string/slice s 1 2)
          c2 (string/slice s 2 3)]
      (string "#" c0 c0 c1 c1 c2 c2))

    nil))

(defn strip-hex
  [hex-str]
  (if (string/has-prefix? "#" hex-str)
    (string/slice hex-str 1)
    hex-str))

(defn- hex-byte
  [hex-no-hash off]
  (or (scan-number (string "0x" (string/slice hex-no-hash off (+ off 2)))) 0))

(defn- color-luminance
  [hex-color]
  (def h (strip-hex hex-color))
  (def r (hex-byte h 0))
  (def g (hex-byte h 2))
  (def b (hex-byte h 4))
  (+ (* 0.2126 r) (* 0.7152 g) (* 0.0722 b)))

(defn parse-colors-toml
  "Parse flat `key = \"value\"` lines from an Omarchy/Kikko `colors.toml` string or buffer."
  [toml-src]
  (def out @{})
  (when (not (bytes? toml-src)) (break out))
  (each raw-line (string/split "\n" (string toml-src))
    (def trimmed (string/trim raw-line))
    (when (and (not= trimmed "") (not (string/has-prefix? "#" trimmed)))
      (when-let [eq (string/find "=" trimmed)]
        (def k (string/trim (string/slice trimmed 0 eq)))
        (var v (string/trim (string/slice trimmed (+ eq 1))))
        # Strip inline `#` comment ONLY outside quotes
        (when (or (string/has-prefix? "\"" v) (string/has-prefix? "'" v))
          (def qch (get v 0))
          (var close-idx nil)
          (for i 1 (length v)
            (when (= (get v i) qch)
              (set close-idx i)
              (break)))
          (when close-idx
            (set v (string/slice v 1 close-idx))))
        (when (not= k "")
          (put out k v)))))
  out)

(defn resolve-palette
  "Resolve full semantic + 16-color ANSI palette from raw `colors.toml` key-value map."
  [raw]
  (defn col [keys fallback]
    (var found nil)
    (each k keys
      (when (nil? found)
        (when-let [v (normalize-hex-color (get raw k))]
          (set found v))))
    (or found fallback))

  (def bg (col ["background"] "#080808"))
  (def fg (col ["foreground"] "#d0d0d0"))
  (def mode
    (let [m (string/ascii-lower (or (get raw "mode") (get raw "theme_type") ""))]
      (cond
        (or (= m "light") (= m "dark")) m
        (> (color-luminance bg) 140) "light"
        "dark")))

  (def dark-bg    (col ["dark_background"] bg))
  (def darker-bg  (col ["darker_background"] dark-bg))
  (def lighter-bg (col ["lighter_background"] bg))
  (def dark-fg    (col ["dark_foreground"] "#626262"))
  (def light-fg   (col ["light_foreground"] fg))
  (def bright-fg  (col ["bright_foreground"] fg))
  (def accent     (col ["accent" "blue"] fg))
  (def selection  (col ["selection" "selection_background"] lighter-bg))
  (def sel-fg     (col ["selection_foreground"] (if (= mode "light") "#000000" bright-fg)))
  (def muted      (col ["muted"] dark-fg))
  (def cursor     (col ["cursor"] bright-fg))

  (def red     (col ["red" "color1"] "#e4e4e4"))
  (def green   (col ["green" "color2"] "#bcbcbc"))
  (def yellow  (col ["yellow" "color3"] "#d0d0d0"))
  (def blue    (col ["blue" "color4"] accent))
  (def magenta (col ["magenta" "purple" "color5"] "#a8a8a8"))
  (def cyan    (col ["cyan" "color6"] "#c6c6c6"))
  (def orange  (col ["orange"] yellow))
  (def brown   (col ["brown"] muted))

  (def bred     (col ["bright_red" "color9"] red))
  (def bgreen   (col ["bright_green" "color10"] green))
  (def byellow  (col ["bright_yellow" "color11"] yellow))
  (def bblue    (col ["bright_blue" "color12"] blue))
  (def bmagenta (col ["bright_magenta" "color13"] magenta))
  (def bcyan    (col ["bright_cyan" "color14"] cyan))

  {:mode mode
   :accent accent
   :selection selection
   :selection_background selection
   :selection_foreground sel-fg
   :muted muted
   :cursor cursor
   :background bg
   :dark_background dark-bg
   :darker_background darker-bg
   :lighter_background lighter-bg
   :foreground fg
   :dark_foreground dark-fg
   :light_foreground light-fg
   :bright_foreground bright-fg
   :red red
   :green green
   :yellow yellow
   :orange orange
   :blue blue
   :magenta magenta
   :cyan cyan
   :brown brown
   :bright_red bred
   :bright_green bgreen
   :bright_yellow byellow
   :bright_blue bblue
   :bright_magenta bmagenta
   :bright_cyan bcyan
   :color0 bg
   :color1 red
   :color2 green
   :color3 yellow
   :color4 blue
   :color5 magenta
   :color6 cyan
   :color7 fg
   :color8 muted
   :color9 bred
   :color10 bgreen
   :color11 byellow
   :color12 bblue
   :color13 bmagenta
   :color14 bcyan
   :color15 bright-fg})

(defn render-osc-sequences
  "Build terminal OSC 10/11/12/17/19 + OSC 4;0..15 dynamic palette escape sequences."
  [pal]
  (def b @"")
  (defn osc [code hex-val]
    (buffer/push-string b "\x1b]" (string code) ";" hex-val "\x07"))
  (osc 10 (get pal :foreground))
  (osc 11 (get pal :background))
  (osc 12 (get pal :cursor))
  (osc 17 (get pal :selection_background))
  (osc 19 (get pal :selection_foreground))
  (for i 0 16
    (def c (get pal (keyword (string "color" i))))
    (when c
      (buffer/push-string b "\x1b]4;" (string i) ";" c "\x07")))
  (string b))

(defn render-theme-bundle
  "Render all cross-application config files for `slug` and resolved `pal`."
  [slug pal]
  (def bg   (strip-hex (get pal :background)))
  (def dbg  (strip-hex (get pal :dark_background)))
  (def dkbg (strip-hex (get pal :darker_background)))
  (def lbg  (strip-hex (get pal :lighter_background)))
  (def fg   (strip-hex (get pal :foreground)))
  (def dfg  (strip-hex (get pal :dark_foreground)))
  (def bfg  (strip-hex (get pal :bright_foreground)))
  (def acc  (strip-hex (get pal :accent)))
  (def sel  (strip-hex (get pal :selection_background)))
  (def mut  (strip-hex (get pal :muted)))
  (def cur  (strip-hex (get pal :cursor)))
  (def red  (strip-hex (get pal :red)))
  (def light? (= (get pal :mode) "light"))
  (def inv-fg (if light? "ffffff" "000000"))

  (def colors-toml
    (string/format
      ```
      # Generated by kikko-theme for '%s'
      mode = "%s"
      accent = "#%s"
      selection = "#%s"
      muted = "#%s"
      background = "#%s"
      dark_background = "#%s"
      darker_background = "#%s"
      lighter_background = "#%s"
      foreground = "#%s"
      dark_foreground = "#%s"
      light_foreground = "%s"
      bright_foreground = "#%s"
      red = "%s"
      green = "%s"
      yellow = "%s"
      orange = "%s"
      blue = "%s"
      magenta = "%s"
      cyan = "%s"
      brown = "%s"
      bright_red = "%s"
      bright_green = "%s"
      bright_yellow = "%s"
      bright_blue = "%s"
      bright_magenta = "%s"
      bright_cyan = "%s"
      ```
      slug (get pal :mode) acc sel mut bg dbg dkbg lbg fg dfg
      (get pal :light_foreground) bfg
      (get pal :red) (get pal :green) (get pal :yellow) (get pal :orange)
      (get pal :blue) (get pal :magenta) (get pal :cyan) (get pal :brown)
      (get pal :bright_red) (get pal :bright_green) (get pal :bright_yellow)
      (get pal :bright_blue) (get pal :bright_magenta) (get pal :bright_cyan)))

  (def hyprland-lua
    (string/format
      ```
      -- Generated by kikko-theme (%s)
      local active_border = "rgba(%sff)"
      local inactive_border = "rgba(%saa)"
      hl.config({
        general = {
          col = {
            active_border = active_border,
            inactive_border = inactive_border,
          },
        },
        group = {
          col = {
            border_active = active_border,
            border_inactive = inactive_border,
            border_locked_active = active_border,
            border_locked_inactive = inactive_border,
          },
          groupbar = {
            text_color = "rgb(%s)",
            text_color_inactive = "rgba(%s99)",
            col = {
              active = "rgba(%see)",
              inactive = "rgba(%scc)",
            },
          },
        },
        misc = {
          background_color = "rgb(%s)",
        },
      })
      ```
      slug acc mut bfg fg lbg dbg bg))

  (def hyprlock-conf
    (string/format
      ```
      # Generated by kikko-theme (%s)
      $bg_color    = rgba(%sff)
      $outer_color = rgba(%sff)
      $inner_color = rgba(%see)
      $font_color  = rgba(%sff)
      $check_color = rgba(%sff)
      $fail_color  = rgba(%sff)
      ```
      slug bg acc lbg bfg acc red))

  (def waybar-css
    (string/format
      ```
      /* Generated by kikko-theme (%s) */
      * {
        font-family: "Spleen 16x32", "JetBrainsMono Nerd Font", "Sarasa Mono SC", "Noto Sans", monospace;
        font-size: 12px;
        border: none;
        border-radius: 0;
        min-height: 0;
      }

      window#waybar {
        background-color: #%s;
        color: #%s;
        border-bottom: 1px solid #%s;
      }

      #workspaces button {
        padding: 0 8px;
        background-color: #%s;
        color: #%s;
      }

      #workspaces button.active {
        background-color: #%s;
        color: #%s;
        font-weight: bold;
      }

      #custom-vms {
        padding: 0 14px;
        background-color: #%s;
        color: #%s;
        font-weight: bold;
        border-left: 1px solid #%s;
        border-right: 1px solid #%s;
      }

      #custom-desktop {
        padding: 0 10px;
        background-color: #%s;
        color: #%s;
        font-weight: bold;
        border-right: 1px solid #%s;
      }

      #custom-desktop.empty {
        padding: 0;
        border: none;
      }

      #window, #wireplumber, #backlight, #cpu, #memory, #network, #battery, #clock {
        padding: 0 10px;
        color: #%s;
        border-left: 1px solid #%s;
      }

      #wireplumber.muted {
        color: #%s;
      }
      ```
      slug bg fg mut bg dfg acc inv-fg lbg bfg mut mut dbg acc mut fg lbg dfg))

  (def foot-ini
    (string/format
      ```
      # Generated by kikko-theme (%s)
      [cursor]
      style=block

      [colors-dark]
      cursor=%s %s
      background=%s
      foreground=%s
      selection-background=%s
      selection-foreground=%s
      regular0=%s
      regular1=%s
      regular2=%s
      regular3=%s
      regular4=%s
      regular5=%s
      regular6=%s
      regular7=%s
      bright0=%s
      bright1=%s
      bright2=%s
      bright3=%s
      bright4=%s
      bright5=%s
      bright6=%s
      bright7=%s
      ```
      slug bg cur bg fg sel (strip-hex (get pal :selection_foreground))
      (strip-hex (get pal :color0))
      (strip-hex (get pal :color1))
      (strip-hex (get pal :color2))
      (strip-hex (get pal :color3))
      (strip-hex (get pal :color4))
      (strip-hex (get pal :color5))
      (strip-hex (get pal :color6))
      (strip-hex (get pal :color7))
      (strip-hex (get pal :color8))
      (strip-hex (get pal :color9))
      (strip-hex (get pal :color10))
      (strip-hex (get pal :color11))
      (strip-hex (get pal :color12))
      (strip-hex (get pal :color13))
      (strip-hex (get pal :color14))
      (strip-hex (get pal :color15))))

  (def fuzzel-ini
    (string/format
      ```
      # Generated by kikko-theme (%s)
      [colors]
      background=%sf2
      text=%sff
      prompt=%sff
      placeholder=%sff
      input=%sff
      match=%sff
      selection=%sff
      selection-text=%sff
      selection-match=%sff
      counter=%sff
      border=%sff
      ```
      slug bg fg acc dfg bfg acc sel (strip-hex (get pal :selection_foreground)) acc dfg acc))

  (def fnott-ini
    (string/format
      ```
      # Generated by kikko-theme (%s)
      [main]
      anchor=top-right
      stacking-order=bottom-up
      min-width=320
      max-width=440
      edge-margin-vertical=34
      edge-margin-horizontal=12
      notification-margin=8
      padding-vertical=10
      padding-horizontal=14
      dpi-aware=yes
      title-font=JetBrainsMono Nerd Font:weight=bold:size=10
      summary-font=JetBrainsMono Nerd Font:weight=bold:size=10
      body-font=JetBrainsMono Nerd Font:size=10
      background=%sf2
      border-color=%sff
      border-size=2
      border-radius=0
      title-color=%sff
      summary-color=%sff
      body-color=%sff
      progress-color=%sff
      progress-style=bar
      default-timeout=4
      idle-timeout=120

      [low]
      border-color=%sff
      title-color=%sff
      summary-color=%sff
      default-timeout=3

      [normal]
      border-color=%sff
      default-timeout=4

      [critical]
      background=%sff
      border-color=%sff
      border-size=2
      title-color=%sff
      summary-color=%sff
      body-color=%sff
      default-timeout=0
      ```
      slug bg acc bfg fg (strip-hex (get pal :light_foreground)) acc
      mut dfg fg acc lbg red bfg bfg fg))

  (def wob-ini
    (string/format
      ```
      # Generated by kikko-theme (%s)
      timeout = 1100
      max = 100
      width = 320
      height = 28
      border_offset = 0
      border_size = 2
      bar_padding = 4
      anchor = bottom center
      margin = 48
      background_color = %see
      border_color = %sff
      bar_color = %sff
      overflow_mode = wrap
      overflow_bar_color = %sff
      overflow_background_color = %sff
      overflow_border_color = %sff
      ```
      slug bg acc bfg red lbg red))

  (def tmux-conf
    (string/format
      ```
      # Generated by kikko-theme (%s)
      set -g status-style "bg=#%s,fg=#%s"
      set -g status-left "#[bg=#%s,fg=#%s,bold] #S #[bg=#%s,fg=#%s] │ "
      set -g status-right "#[fg=#%s]kikko/%s │ #[fg=#%s,bold]%%H:%%M "
      setw -g window-status-format "#[fg=#%s] #I:#W "
      setw -g window-status-current-format "#[bg=#%s,fg=#%s,bold] #I:#W "
      set -g pane-border-style "fg=#%s"
      set -g pane-active-border-style "fg=#%s"
      set -g popup-border-style "fg=#%s"
      set -g message-style "bg=#%s,fg=#%s,bold"
      set -g cursor-colour "#%s"
      ```
      slug bg fg acc inv-fg bg dfg dfg slug bfg dfg sel bfg mut acc mut lbg bfg cur))

  (def vim-vim
    (if (= slug "preto")
      "set background=dark\nsilent! colorscheme preto\n"
      (string/format
        ```
        " Generated by kikko-theme (%s)
        set background=%s
        highlight clear
        if exists('syntax_on')
          syntax reset
        endif
        let g:colors_name = '%s'
        hi Normal       guifg=#%s guibg=#%s
        hi NormalFloat  guifg=#%s guibg=#%s
        hi FloatBorder  guifg=#%s guibg=#%s
        hi CursorLine   guibg=#%s
        hi CursorLineNr guifg=#%s guibg=#%s gui=bold
        hi LineNr       guifg=#%s guibg=#%s
        hi SignColumn   guifg=#%s guibg=#%s
        hi Visual       guibg=#%s
        hi Search       guifg=#%s guibg=#%s gui=bold
        hi IncSearch    guifg=#%s guibg=#%s gui=bold
        hi StatusLine   guifg=#%s guibg=#%s gui=bold
        hi StatusLineNC guifg=#%s guibg=#%s
        hi VertSplit    guifg=#%s guibg=#%s
        hi Pmenu        guifg=#%s guibg=#%s
        hi PmenuSel     guifg=#%s guibg=#%s gui=bold
        hi Comment      guifg=#%s gui=italic
        hi Constant     guifg=%s
        hi String       guifg=%s
        hi Identifier   guifg=%s
        hi Function     guifg=%s gui=bold
        hi Statement    guifg=%s gui=bold
        hi Keyword      guifg=%s gui=bold
        hi Type         guifg=%s
        hi Special      guifg=%s
        hi ErrorMsg     guifg=%s guibg=#%s gui=bold
        hi WarningMsg   guifg=%s gui=bold
        ```
        slug (get pal :mode) slug
        fg bg fg lbg acc lbg lbg acc lbg dfg bg dfg bg sel
        inv-fg (strip-hex (get pal :yellow)) inv-fg acc
        bfg lbg dfg dbg mut bg fg lbg inv-fg acc
        dfg (get pal :orange) (get pal :green) (get pal :cyan)
        (get pal :blue) (get pal :magenta) (get pal :magenta)
        (get pal :yellow) (get pal :cyan) (get pal :red) bg (get pal :yellow))))

  (def eza-theme-yml
    (string/format
      ```
      # Generated by kikko-theme (%s)
      colourful: %s

      filekinds:
        normal: {foreground: "#%s"}
        directory: {foreground: "#%s", is_bold: true}
        symlink: {foreground: "%s", is_italic: true}
        pipe: {foreground: "#%s"}
        block_device: {foreground: "#%s", is_bold: true}
        char_device: {foreground: "#%s", is_bold: true}
        socket: {foreground: "%s"}
        special: {foreground: "%s"}
        executable: {foreground: "%s", is_bold: true}
        mount_point: {foreground: "#%s", is_bold: true, is_underline: true}

      perms:
        user_read: {foreground: "#%s"}
        user_write: {foreground: "%s"}
        user_execute_file: {foreground: "%s", is_bold: true}
        user_execute_other: {foreground: "%s"}
        group_read: {foreground: "#%s"}
        group_write: {foreground: "#%s"}
        group_execute: {foreground: "#%s"}
        other_read: {foreground: "#%s"}
        other_write: {foreground: "#%s"}
        other_execute: {foreground: "#%s"}

      size:
        number_byte: {foreground: "#%s"}
        number_kilo: {foreground: "#%s"}
        number_mega: {foreground: "#%s"}
        number_giga: {foreground: "%s", is_bold: true}
        number_huge: {foreground: "%s", is_bold: true}

      users:
        user_you: {foreground: "#%s"}
        user_root: {foreground: "%s", is_bold: true}
        user_other: {foreground: "#%s"}

      git:
        new: {foreground: "%s", is_bold: true}
        modified: {foreground: "%s"}
        deleted: {foreground: "%s"}
        renamed: {foreground: "%s"}
        ignored: {foreground: "#%s"}
        conflicted: {foreground: "%s", is_bold: true, is_underline: true}

      punctuation: {foreground: "#%s"}
      date: {foreground: "#%s"}
      header: {foreground: "#%s", is_bold: true, is_underline: true}
      ```
      slug (if (= slug "preto") "false" "true")
      fg acc (get pal :cyan) dfg bfg bfg (get pal :magenta) (get pal :magenta) (get pal :green) acc
      fg (get pal :yellow) (get pal :green) (get pal :green) dfg dfg dfg mut mut mut
      fg fg bfg (get pal :orange) (get pal :red)
      fg (get pal :red) dfg
      (get pal :green) (get pal :yellow) (get pal :red) (get pal :cyan) mut (get pal :red)
      mut dfg bfg))

  (def shell-sh
    (let [delta-feat (if light? "+light" "-light")
          glow-sty (cond light? "light" (= slug "preto") "${XDG_CONFIG_HOME:-$HOME/.config}/glow/preto.json" "dark")
          fzf-colors (string/format
                       "--color=bg:#%s,bg+:#%s,fg:#%s,fg+:#%s,hl:#%s,hl+:#%s,info:#%s,prompt:#%s,pointer:#%s,marker:#%s,spinner:#%s,header:#%s,border:#%s,gutter:#%s"
                       bg sel fg (strip-hex (get pal :selection_foreground))
                       acc acc dfg acc acc (strip-hex (get pal :green)) dfg dfg mut bg)]
      (string/format
        ```
        # Generated by kikko-theme (%s)
        export KIKKO_THEME_NAME="%s"
        export KIKKO_THEME_MODE="%s"
        export DELTA_FEATURES="%s"
        export GLOW_STYLE="%s"
        export EZA_CONFIG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/kikko/current/theme"
        export FZF_DEFAULT_OPTS="%s"
        ```
        slug slug (get pal :mode) delta-feat glow-sty fzf-colors)))

  (def fish-fish
    (let [delta-feat (if light? "+light" "-light")
          glow-sty (cond light? "light" (= slug "preto") "$XDG_CONFIG_HOME/glow/preto.json" "dark")
          fzf-colors (string/format
                       "--color=bg:#%s,bg+:#%s,fg:#%s,fg+:#%s,hl:#%s,hl+:#%s,info:#%s,prompt:#%s,pointer:#%s,marker:#%s,spinner:#%s,header:#%s,border:#%s,gutter:#%s"
                       bg sel fg (strip-hex (get pal :selection_foreground))
                       acc acc dfg acc acc (strip-hex (get pal :green)) dfg dfg mut bg)]
      (string/format
        ```
        # Generated by kikko-theme (%s)
        set -gx KIKKO_THEME_NAME "%s"
        set -gx KIKKO_THEME_MODE "%s"
        set -gx DELTA_FEATURES "%s"
        set -gx GLOW_STYLE "%s"
        set -gx EZA_CONFIG_DIR "$XDG_STATE_HOME/kikko/current/theme"
        set -gx FZF_DEFAULT_OPTS "%s"
        set -g fish_color_normal            %s
        set -g fish_color_command           %s --bold
        set -g fish_color_keyword           %s --bold
        set -g fish_color_quote             %s
        set -g fish_color_redirection       %s --bold
        set -g fish_color_end               %s
        set -g fish_color_error             %s --bold --background=%s
        set -g fish_color_param             %s
        set -g fish_color_valid_path        %s --underline
        set -g fish_color_option            %s
        set -g fish_color_comment           %s --italics
        set -g fish_color_selection         %s --bold --background=%s
        set -g fish_color_operator          %s --bold
        set -g fish_color_escape            %s --bold
        set -g fish_color_autosuggestion    %s
        set -g fish_color_cwd               %s --bold
        set -g fish_color_cwd_root          %s --bold --underline
        set -g fish_color_user              %s
        set -g fish_color_host              %s --bold
        set -g fish_color_host_remote       %s --bold
        set -g fish_color_status            %s --bold
        set -g fish_color_cancel            %s --reverse
        set -g fish_color_search_match      %s --bold --background=%s
        set -g fish_pager_color_progress                %s --background=%s
        set -g fish_pager_color_prefix                  %s --bold --underline
        set -g fish_pager_color_completion              %s
        set -g fish_pager_color_description             %s
        set -g fish_pager_color_selected_background     --background=%s
        set -g fish_pager_color_selected_prefix         %s --bold --underline
        set -g fish_pager_color_selected_completion     %s --bold
        set -g fish_pager_color_selected_description    %s
        ```
        slug slug (get pal :mode) delta-feat glow-sty fzf-colors
        fg acc (strip-hex (get pal :magenta)) (strip-hex (get pal :green))
        (strip-hex (get pal :cyan)) mut (strip-hex (get pal :red)) lbg
        fg bfg (strip-hex (get pal :cyan)) dfg
        (strip-hex (get pal :selection_foreground)) sel acc (strip-hex (get pal :yellow))
        mut bfg (strip-hex (get pal :red))
        fg acc acc (strip-hex (get pal :red))
        dfg bfg sel
        bfg lbg acc fg dfg sel
        (strip-hex (get pal :selection_foreground)) (strip-hex (get pal :selection_foreground)) fg)))

  {"colors.toml"   (string colors-toml "\n")
   "hyprland.lua"  (string hyprland-lua "\n")
   "hyprlock.conf" (string hyprlock-conf "\n")
   "waybar.css"    (string waybar-css "\n")
   "foot.ini"      (string foot-ini "\n")
   "fuzzel.ini"    (string fuzzel-ini "\n")
   "fnott.ini"     (string fnott-ini "\n")
   "wob.ini"       (string wob-ini "\n")
   "tmux.conf"     (string tmux-conf "\n")
   "vim.vim"       (string vim-vim "\n")
   "theme.yml"     (string eza-theme-yml "\n")
   "shell.sh"      (string shell-sh "\n")
   "fish.fish"     (string fish-fish "\n")})

(defn- theme-search-roots
  []
  (def home (getenv-nonempty "HOME" "/tmp"))
  (def xdg-cfg (getenv-nonempty "XDG_CONFIG_HOME" (path-join home ".config")))
  (def stock (getenv-nonempty "KIKKO_THEMES_DIR" "/run/current-system/sw/share/kikko-themes"))
  {:stock stock
   :omarchy-user (path-join xdg-cfg "omarchy/themes")
   :kikko-user   (path-join xdg-cfg "kikko/themes")
   :omarchy-bg   (path-join xdg-cfg "omarchy/backgrounds")
   :kikko-bg     (path-join xdg-cfg "kikko/backgrounds")})

(defn list-available-themes
  []
  (def roots (theme-search-roots))
  (def seen @{})
  (each dir-key [:stock :omarchy-user :kikko-user]
    (def d (get roots dir-key))
    (when (dir-exists? d)
      (each entry (os/dir d)
        (when (and (valid-theme-slug? entry)
                   (file-exists? (path-join d entry "colors.toml")))
          (put seen entry true)))))
  (def others (sort (filter |(not= $ "preto") (keys seen))))
  (if (get seen "preto")
    (array/concat @["preto"] others)
    others))

(defn load-theme-palette
  [slug]
  (when (not (valid-theme-slug? slug))
    (break nil))
  (def roots (theme-search-roots))
  (def merged @{})
  (var found false)
  (each dir-key [:stock :omarchy-user :kikko-user]
    (def cfile (path-join (get roots dir-key) slug "colors.toml"))
    (when (file-exists? cfile)
      (set found true)
      (merge-into merged (parse-colors-toml (slurp cfile)))))
  (when found
    (resolve-palette merged)))

(defn- state-current-dir
  []
  (def home (getenv-nonempty "HOME" "/tmp"))
  (def state-home (getenv-nonempty "XDG_STATE_HOME" (path-join home ".local/state")))
  (path-join state-home "kikko/current"))

(defn- cache-wallpapers-dir
  []
  (def home (getenv-nonempty "HOME" "/tmp"))
  (def cache-home (getenv-nonempty "XDG_CACHE_HOME" (path-join home ".cache")))
  (path-join cache-home "kikko/wallpapers"))

(defn current-theme-slug
  []
  (def name-file (path-join (state-current-dir) "theme.name"))
  (if (file-exists? name-file)
    (let [s (slugify-theme-name (slurp name-file))]
      (if (valid-theme-slug? s) s "preto"))
    (slugify-theme-name (getenv-nonempty "KIKKO_DEFAULT_THEME" "preto"))))

(defn- image-ext?
  [f]
  (def low (string/ascii-lower f))
  (or (string/has-suffix? ".png" low)
      (string/has-suffix? ".jpg" low)
      (string/has-suffix? ".jpeg" low)
      (string/has-suffix? ".webp" low)))

(defn- collect-theme-backgrounds
  [slug]
  (def roots (theme-search-roots))
  (def bgs @[])
  (each candidate-dir [(path-join (get roots :kikko-user) slug "backgrounds")
                       (path-join (get roots :kikko-bg) slug)
                       (path-join (get roots :omarchy-user) slug "backgrounds")
                       (path-join (get roots :omarchy-bg) slug)
                       (path-join (get roots :stock) slug "backgrounds")]
    (when (dir-exists? candidate-dir)
      (each entry (sort (os/dir candidate-dir))
        (def full (path-join candidate-dir entry))
        (when (and (file-exists? full) (image-ext? entry))
          (array/push bgs full)))))
  bgs)

(def- png-crc32-poly -306674912) # signed int32 bit-pattern of 0xEDB88320

(def- png-crc32-table
  (let [tbl (array/new-filled 256 0)]
    (for i 0 256
      (var c i)
      (for _ 0 8
        (def u (if (< c 0) (+ c 4294967296) c))
        (if (= (band c 1) 1)
          (set c (bxor (brushift u 1) png-crc32-poly))
          (set c (brushift u 1))))
      (put tbl i c))
    tbl))

(defn- png-crc32
  [& parts]
  (var c -1) # 0xFFFFFFFF
  (each p parts
    (def n (length p))
    (for i 0 n
      (def idx (band (bxor c (get p i)) 0xFF))
      (def u (if (< c 0) (+ c 4294967296) c))
      (set c (bxor (brushift u 8) (get png-crc32-table idx)))))
  (bxor c -1))

(defn- png-adler32-pair
  [data]
  (var s1 1)
  (var s2 0)
  (def n (length data))
  (var i 0)
  (while (< i n)
    (def chunk-end (min n (+ i 5552)))
    (while (< i chunk-end)
      (set s1 (+ s1 (get data i)))
      (set s2 (+ s2 s1))
      (++ i))
    (set s1 (% s1 65521))
    (set s2 (% s2 65521)))
  [s2 s1])

(defn- push-u32-be
  [buf v]
  (def u (if (< v 0) (+ v 4294967296) v))
  (buffer/push-byte buf
    (band (brushift u 24) 0xFF)
    (band (brushift u 16) 0xFF)
    (band (brushift u 8) 0xFF)
    (band v 0xFF)))

(defn- push-png-chunk
  [out chunk-type payload]
  (push-u32-be out (length payload))
  (buffer/push-string out chunk-type)
  (buffer/push out payload)
  (push-u32-be out (png-crc32 chunk-type payload)))

(defn- clamp-u8
  [v]
  (cond (< v 0) 0 (> v 255) 255 v))

(defn- hex->rgb-tuple
  [hex-str fallback]
  (def norm (or (normalize-hex-color hex-str) fallback))
  (def h (strip-hex norm))
  [(hex-byte h 0) (hex-byte h 2) (hex-byte h 4)])

(defn- render-theme-wallpaper-png
  "Synthesize a standards-compliant 8-bit indexed RFC 2083 PNG geometric grain
   wallpaper (640x400 16:10, scaled cleanly by `swaybg -m fill`) with zero
   external ImageMagick dependency."
  [bg-hex line-hex rect-hex &opt w h]
  (default w 640)
  (default h 400)
  (def [br bg bb] (hex->rgb-tuple bg-hex "#080808"))
  (def [lr lg lb] (hex->rgb-tuple line-hex "#1c1c1c"))
  (def [rr rg rb] (hex->rgb-tuple rect-hex "#262626"))

  # 11-entry palette: 0..8 = subtle +/-4 grain shades around bg, 9 = crosshair, 10 = frame
  (def plte (buffer/new 33))
  (each delta [-4 -3 -2 -1 0 1 2 3 4]
    (buffer/push-byte plte (clamp-u8 (+ br delta)) (clamp-u8 (+ bg delta)) (clamp-u8 (+ bb delta))))
  (buffer/push-byte plte lr lg lb rr rg rb)

  # Raw filtered scanlines: each row is filter byte 0x00 + `w` palette indices
  (def stride (+ w 1))
  (def raw (buffer/new-filled (* h stride) 4))
  (def half-w (div w 2))
  (def half-h (div h 2))
  (def rect-rx (max 12 (div w 16)))
  (def rect-ry (max 12 (div h 10)))
  (def rx0 (- half-w rect-rx))
  (def rx1 (+ half-w rect-rx))
  (def ry0 (- half-h rect-ry))
  (def ry1 (+ half-h rect-ry))

  (var seed 1337)
  (for y 0 h
    (def row-off (* y stride))
    (put raw row-off 0)
    (def is-hcross (= y half-h))
    (def is-rtop-bot (or (= y ry0) (= y ry1)))
    (def in-ry (and (>= y ry0) (<= y ry1)))
    (for x 0 w
      (set seed (% (* seed 48271) 2147483647))
      (def idx
        (cond
          (and is-rtop-bot (>= x rx0) (<= x rx1)) 10
          (and in-ry (or (= x rx0) (= x rx1)))    10
          (or is-hcross (= x half-w))              9
          (% seed 9)))
      (put raw (+ row-off 1 x) idx)))

  # Wrap raw scanlines in RFC 1950 zlib stored (uncompressed DEFLATE) blocks
  (def raw-len (length raw))
  (def zbuf (buffer/new (+ raw-len 64)))
  (buffer/push-byte zbuf 0x78 0x01)
  (var off 0)
  (while (< off raw-len)
    (def blk (min 65535 (- raw-len off)))
    (def final-flag (if (>= (+ off blk) raw-len) 0x01 0x00))
    (def nblk (bxor blk 0xFFFF))
    (buffer/push-byte zbuf
      final-flag
      (band blk 0xFF) (band (brushift blk 8) 0xFF)
      (band nblk 0xFF) (band (brushift nblk 8) 0xFF))
    (buffer/blit zbuf raw (length zbuf) off (+ off blk))
    (+= off blk))
  (def [a-hi a-lo] (png-adler32-pair raw))
  (buffer/push-byte zbuf
    (band (brushift a-hi 8) 0xFF) (band a-hi 0xFF)
    (band (brushift a-lo 8) 0xFF) (band a-lo 0xFF))

  (def ihdr (buffer/new 13))
  (push-u32-be ihdr w)
  (push-u32-be ihdr h)
  (buffer/push-byte ihdr 8 3 0 0 0)

  (def png (buffer/new (+ (length zbuf) 128)))
  (buffer/push-byte png 0x89 0x50 0x4E 0x47 0x0D 0x0A 0x1A 0x0A)
  (push-png-chunk png "IHDR" ihdr)
  (push-png-chunk png "PLTE" plte)
  (push-png-chunk png "IDAT" zbuf)
  (push-png-chunk png "IEND" @"")
  png)

(defn- ensure-generated-wallpaper
  [slug pal]
  (def home (getenv-nonempty "HOME" "/tmp"))
  (def fallback-preto (path-join home ".config/hypr/wallpaper.png"))
  (when (and (= slug "preto") (file-exists? fallback-preto))
    (break fallback-preto))
  (def wp-dir (cache-wallpapers-dir))
  (ensure-dir wp-dir)
  (def out-png (path-join wp-dir (string slug ".png")))
  (when (file-exists? out-png)
    (break out-png))
  (def ok
    (try
      (do
        (def png-bytes
          (render-theme-wallpaper-png
            (get pal :background)
            (get pal :lighter_background)
            (get pal :muted)))
        (spit out-png png-bytes)
        true)
      ([_] false)))
  (if (and ok (file-exists? out-png))
    out-png
    (if (file-exists? fallback-preto) fallback-preto "")))

(defn- unique-tmp-tag
  []
  (def pid (try (os/readlink "/proc/self") ([_] "0")))
  (string pid "-" (math/floor (* 1000000 (os/clock)))))

(defn- write-symlink-atomic
  [target link-path]
  (when (and (string? target) (not= target ""))
    (def tmp-link (string link-path ".tmp-" (unique-tmp-tag)))
    (try (os/rm tmp-link) ([_] nil))
    (try
      (do
        (os/symlink target tmp-link)
        (os/rename tmp-link link-path))
      ([_]
        (try (os/rm tmp-link) ([_] nil))))))

(def- interactive-shells
  {"sh" true "bash" true "zsh" true "fish" true "nu" true "elvish" true
   "dash" true "ksh" true "mksh" true "oksh" true "janet" true})

(defn- idle-shell-on-pid?
  "Return true when `/proc/<pid>/stat` shows an interactive shell owning the foreground `tpgid`."
  [pid]
  (def stat-raw (try (slurp (string "/proc/" pid "/stat")) ([_] nil)))
  (if (nil? stat-raw)
    false
    (do
      (def lparen (string/find "(" stat-raw))
      (def rparen (last (string/find-all ")" stat-raw)))
      (if (or (nil? lparen) (nil? rparen) (<= rparen lparen))
        false
        (do
          (def comm (string/trim (string/slice stat-raw (+ lparen 1) rparen) "-"))
          (def rest-fields
            (filter |(not= $ "")
                    (string/split " " (string/trim (string/slice stat-raw (+ rparen 1))))))
          (def pgrp (get rest-fields 2))
          (def tpgid (get rest-fields 5))
          (and (get interactive-shells comm false)
               (string? pgrp)
               (= pgrp tpgid)))))))

(defn- write-tty-bounded
  "Write OSC bytes to a slave PTY in a short-lived non-controlling child so an XOFF-paused
   terminal never freezes `kikko-theme` and never becomes our controlling terminal."
  [tty osc-bytes]
  (try
    (do
      (def proc (os/spawn ["sh" "-c" "exec dd of=\"$1\" bs=4096 status=none oflag=nonblock" "--" tty]
                          :p {:in :pipe :out :pipe :err :pipe}))
      (defer (do
               (try (:close (get proc :in)) ([_] nil))
               (try (:close (get proc :out)) ([_] nil))
               (try (:close (get proc :err)) ([_] nil)))
        (try
          (ev/with-deadline 0.25
            (ev/gather
              (do
                (:write (get proc :in) osc-bytes)
                (:close (get proc :in)))
              (:read (get proc :out) :all)
              (:read (get proc :err) :all))
            (os/proc-wait proc))
          ([_]
            (try (os/proc-kill proc) ([_] nil))
            (try (os/proc-wait proc) ([_] nil))))))
    ([_] nil)))

(defn- push-osc-to-running-ttys
  [osc-bytes]
  # 1. Running `foot` server/terminal child PTYs — OSC 10/11/12/17/19 & 4;0..15 update
  #    terminal palette registers cleanly even when `vim`, `zellij`, or `vmshell` is active.
  (def f-pids
    (filter |(not= $ "")
            (map string/trim (string/split "\n" (get (run-capture ["pgrep" "-x" "foot"]) :stdout)))))
  (def visited @{})
  (each fpid f-pids
    (def kids
      (filter |(not= $ "")
              (map string/trim (string/split "\n" (get (run-capture ["pgrep" "-P" fpid]) :stdout)))))
    (each cpid kids
      (when-let [tty (try (os/readlink (string "/proc/" cpid "/fd/1")) ([_] nil))]
        (when (and (string/has-prefix? "/dev/pts/" tty) (not (get visited tty)))
          (put visited tty true)
          (write-tty-bounded tty osc-bytes)))))

  # 2. Active `tmux` outer client TTYs + status bar reload & clean repaint
  #    (never raw-write outer-terminal OSC 10/11/4 onto inner `#{pane_tty}` slaves)
  (def tmux-theme (path-join (state-current-dir) "theme/tmux.conf"))
  (when (file-exists? tmux-theme)
    (def src-res (run-capture ["tmux" "source-file" tmux-theme]))
    (when (= (get src-res :exit-code) 0)
      (def clients (run-capture ["tmux" "list-clients" "-F" "#{client_name}\t#{client_tty}"]))
      (each line (map string/trim (string/split "\n" (get clients :stdout)))
        (when (not= line "")
          (def parts (string/split "\t" line))
          (def cl (get parts 0 ""))
          (def ctty (get parts 1 ""))
          (when (and (string/has-prefix? "/dev/pts/" ctty) (not (get visited ctty)))
            (put visited ctty true)
            (write-tty-bounded ctty osc-bytes))
          (when (not= cl "")
            (run-capture ["tmux" "refresh-client" "-t" cl])))))))

(defn- run-user-theme-hooks
  [slug]
  (def home (getenv-nonempty "HOME" "/tmp"))
  (def xdg-cfg (getenv-nonempty "XDG_CONFIG_HOME" (path-join home ".config")))
  (each hook [(path-join xdg-cfg "kikko/hooks/theme-set")
              (path-join xdg-cfg "omarchy/hooks/theme-set")]
    (when (executable-file? hook)
      (run-capture [hook slug]))))

(defn write-rendered-dir!
  [out-dir slug pal]
  (ensure-dir out-dir)
  (def files (render-theme-bundle slug pal))
  (eachp [fname content] files
    (spit (path-join out-dir fname) content)))

(defn apply-theme!
  [raw-name &opt headless?]
  (def slug (slugify-theme-name raw-name))
  (def pal (load-theme-palette slug))
  (when (nil? pal)
    (eprint "kikko-theme: unknown theme '" raw-name "' (run 'kikko-theme list' to inspect available themes)")
    (os/exit 1))

  (def cur-root (state-current-dir))
  (ensure-dir cur-root)
  (def gen-name (string ".theme-" (unique-tmp-tag)))
  (def stage-dir (path-join cur-root gen-name))
  (def live-link (path-join cur-root "theme"))
  (run-capture ["rm" "-rf" stage-dir])
  (write-rendered-dir! stage-dir slug pal)

  # Migrate legacy directory-at-`theme` once, then swap atomically via symlink so readers
  # (`foot`, `waybar`, `fuzzel`, `hyprlock`) never observe a missing `current/theme` window.
  (def live-lst (try (os/lstat live-link) ([_] nil)))
  (if (and live-lst (= (get live-lst :mode) :directory))
    (do
      (def old-backup (path-join cur-root (string ".theme-old-" (unique-tmp-tag))))
      (run-capture ["chmod" "-R" "u+w" live-link])
      (try (os/rename live-link old-backup) ([_] (run-capture ["rm" "-rf" live-link])))
      (write-symlink-atomic stage-dir live-link)
      (run-capture ["rm" "-rf" old-backup]))
    (let [prev-target (try (os/readlink live-link) ([_] nil))]
      (write-symlink-atomic stage-dir live-link)
      (when (and prev-target (not= prev-target stage-dir) (string/find "/.theme-" prev-target))
        (run-capture ["rm" "-rf" prev-target]))))
  (spit (path-join cur-root "theme.name") (string slug "\n"))

  # Keep `~/.local/state/kikko/current` synchronized when a custom `$XDG_STATE_HOME` is active
  # so static `include=~/.local/state/kikko/current/...` consumers (`foot`, `fuzzel`, `hyprlock`, `waybar`) stay in sync.
  (let [home (getenv-nonempty "HOME" "/tmp")
        compat-parent (path-join home ".local/state/kikko")
        compat-cur (path-join compat-parent "current")]
    (when (not= compat-cur cur-root)
      (ensure-dir compat-parent)
      (def clst (try (os/lstat compat-cur) ([_] nil)))
      (when (or (nil? clst) (= (get clst :mode) :link))
        (write-symlink-atomic cur-root compat-cur))))

  # Resolve wallpaper (`backgrounds/` first, generated geometric grain fallback)
  (def bgs (collect-theme-backgrounds slug))
  (def chosen-bg
    (if (> (length bgs) 0)
      (first bgs)
      (ensure-generated-wallpaper slug pal)))
  (when (not= chosen-bg "")
    (write-symlink-atomic chosen-bg (path-join cur-root "background")))

  (when (not headless?)
    (push-osc-to-running-ttys (render-osc-sequences pal))
    (when (os/getenv "HYPRLAND_INSTANCE_SIGNATURE")
      (run-capture ["hyprctl" "reload"]))
    (when (os/getenv "WAYLAND_DISPLAY")
      (run-capture ["systemctl" "--user" "reload-or-restart" "waybar.service"])
      (run-capture ["systemctl" "--user" "restart" "fnott.service"])
      (run-capture ["systemctl" "--user" "stop" "wob.service"])
      (when (not= chosen-bg "")
        (run-capture ["systemctl" "--user" "restart" "swaybg.service"]))
      (run-capture [(getenv-nonempty "KIKKO_NOTIFY_BIN" "notify-send")
                    "-h" "string:x-canonical-private-synchronous:kikko-theme"
                    "-t" "1800"
                    "Theme Applied"
                    (humanize-theme-slug slug)]))
    (run-user-theme-hooks slug))
  slug)

(defn cycle-background!
  []
  (def slug (current-theme-slug))
  (def bgs (collect-theme-backgrounds slug))
  (when (<= (length bgs) 1)
    (when (os/getenv "WAYLAND_DISPLAY")
      (run-capture [(getenv-nonempty "KIKKO_NOTIFY_BIN" "notify-send")
                    "-t" "1800" "Wallpaper"
                    (string "Add images to ~/.config/kikko/backgrounds/" slug "/ to cycle backgrounds.")]))
    (break 0))
  (def bg-link (path-join (state-current-dir) "background"))
  (def cur-target (or (try (os/readlink bg-link) ([_] nil)) ""))
  (var next-idx 0)
  (for i 0 (length bgs)
    (when (= (get bgs i) cur-target)
      (set next-idx (% (+ i 1) (length bgs)))))
  (def picked (get bgs next-idx))
  (write-symlink-atomic picked bg-link)
  (when (os/getenv "WAYLAND_DISPLAY")
    (run-capture ["systemctl" "--user" "restart" "swaybg.service"])
    (run-capture [(getenv-nonempty "KIKKO_NOTIFY_BIN" "notify-send")
                  "-t" "1500" "Background Updated" (last (string/split "/" picked))]))
  0)

(defn cycle-theme!
  [delta]
  (def themes (list-available-themes))
  (when (= (length themes) 0)
    (eprint "kikko-theme: no themes found")
    (os/exit 1))
  (def cur (current-theme-slug))
  (var idx 0)
  (for i 0 (length themes)
    (when (= (get themes i) cur)
      (set idx i)))
  (def next-idx (% (+ idx delta (length themes)) (length themes)))
  (apply-theme! (get themes next-idx) false))

(defn interactive-switcher!
  []
  (def themes (list-available-themes))
  (when (= (length themes) 0)
    (eprint "kikko-theme: no themes found")
    (os/exit 1))
  (def cur (current-theme-slug))
  (def rows @[])
  (def slug-by-row @{})
  (each s themes
    (def row-lbl (string "󰸌  " (humanize-theme-slug s) (if (= s cur) "  ✓" "")))
    (array/push rows row-lbl)
    (put slug-by-row row-lbl s))

  (def fuzzel-bin (getenv-nonempty "KIKKO_FUZZEL_BIN" "fuzzel"))
  (def proc
    (try
      (os/spawn [fuzzel-bin "--dmenu" "--prompt=  Theme ❯ " "--width=38"
                 (string "--lines=" (min 14 (length rows)))]
                :p {:in :pipe :out :pipe})
      ([_] nil)))
  (when (nil? proc)
    (eprint "kikko-theme: failed to launch fuzzel")
    (os/exit 1))
  (:write (get proc :in) (string (string/join rows "\n") "\n"))
  (:close (get proc :in))
  (def out (string/trim (or (:read (get proc :out) :all) "")))
  (:close (get proc :out))
  (def code (os/proc-wait proc))
  (when (and (= code 0) (not= out ""))
    (when-let [chosen (get slug-by-row out)]
      (apply-theme! chosen false)))
  0)

(defn self-test
  []
  (assert (= (slugify-theme-name "Tokyo Night") "tokyo-night") "slugify Tokyo Night failed")
  (assert (= (slugify-theme-name "  Catppuccin_Latte  ") "catppuccin-latte") "slugify Catppuccin_Latte failed")
  (assert (valid-theme-slug? "tokyo-night") "tokyo-night must be valid slug")
  (assert (not (valid-theme-slug? "../evil")) "traversal slug must be rejected")
  (assert (= (normalize-hex-color "#7AA2F7") "#7aa2f7") "hex normalization failed")
  (assert (= (normalize-hex-color "#fff") "#ffffff") "short hex normalization failed")
  (assert (nil? (normalize-hex-color "not-a-color")) "invalid hex must return nil")

  (def parsed (parse-colors-toml @"mode = \"dark\"\naccent = \"#7aa2f7\" # comment\nbackground = \"#1a1b26\"\nforeground = \"#a9b1d6\"\n"))
  (def pal (resolve-palette parsed))
  (assert (= (get pal :mode) "dark") "dark mode parse failed")
  (assert (= (get pal :accent) "#7aa2f7") "accent parse failed")
  (assert (= (get pal :background) "#1a1b26") "buffer background parse failed")
  (when (file-exists? "resources/themes/tokyo-night/colors.toml")
    (def tn-pal (resolve-palette (parse-colors-toml (slurp "resources/themes/tokyo-night/colors.toml"))))
    (assert (= (get tn-pal :background) "#1a1b26") "slurp tokyo-night background failed")
    (assert (= (get tn-pal :accent) "#7aa2f7") "slurp tokyo-night accent failed"))
  (def bundle (render-theme-bundle "tokyo-night" pal))
  (each fname ["colors.toml" "hyprland.lua" "hyprlock.conf" "waybar.css"
               "foot.ini" "fuzzel.ini" "fnott.ini" "wob.ini" "tmux.conf" "vim.vim"
               "theme.yml" "shell.sh" "fish.fish"]
    (assert (not (empty? (or (get bundle fname) ""))) (string "empty bundle output for " fname)))
  (when (file-exists? "resources/themes/white/colors.toml")
    (def w-pal (resolve-palette (parse-colors-toml (slurp "resources/themes/white/colors.toml"))))
    (assert (= (get w-pal :mode) "light") "white theme must resolve mode=light")
    (def w-bundle (render-theme-bundle "white" w-pal))
    (assert (truthy? (string/find "DELTA_FEATURES=\"+light\"" (get w-bundle "shell.sh"))) "light theme must export DELTA_FEATURES=+light")
    (assert (truthy? (string/find "GLOW_STYLE=\"light\"" (get w-bundle "shell.sh"))) "light theme must export GLOW_STYLE=light"))
  (def osc (render-osc-sequences pal))
  (assert (truthy? (string/find "\x1b]11;#1a1b26\x07" osc)) "OSC 11 background missing")
  (assert (truthy? (string/find "\x1b]4;0;#1a1b26\x07" osc)) "OSC 4;0 missing")
  (def test-png (render-theme-wallpaper-png "#080808" "#1c1c1c" "#262626" 32 20))
  (assert (string/has-prefix? "\x89PNG\r\n\x1a\n" test-png) "PNG signature missing")
  (assert (truthy? (string/find "IHDR" test-png)) "PNG IHDR chunk missing")
  (assert (truthy? (string/find "PLTE" test-png)) "PNG PLTE chunk missing")
  (assert (truthy? (string/find "IDAT" test-png)) "PNG IDAT chunk missing")
  (assert (truthy? (string/find "IEND" test-png)) "PNG IEND chunk missing")
  (print "kikko-theme self-test ok")
  0)

(defn main
  [& args]
  (def sub (or (get args 1) "switcher"))
  (case sub
    "--self-test" (os/exit (self-test))

    "--gen-wallpaper"
    (do
      (def out-png (get args 2))
      (def bg-hex  (or (get args 3) "#080808"))
      (def ln-hex  (or (get args 4) "#1c1c1c"))
      (def rc-hex  (or (get args 5) "#262626"))
      (when (or (nil? out-png) (= out-png ""))
        (eprint "Usage: kikko-theme --gen-wallpaper <out.png> <bg-hex> <line-hex> <rect-hex>")
        (os/exit 2))
      (spit out-png (render-theme-wallpaper-png bg-hex ln-hex rc-hex)))

    "--render-dir"
    (do
      (def out-dir (get args 2))
      (def slug (slugify-theme-name (or (get args 3) "preto")))
      (when (or (nil? out-dir) (= out-dir ""))
        (eprint "Usage: kikko-theme --render-dir <out-dir> <theme>")
        (os/exit 2))
      (def pal (load-theme-palette slug))
      (when (nil? pal)
        (eprint "kikko-theme: theme '" slug "' not found")
        (os/exit 1))
      (write-rendered-dir! out-dir slug pal))

    "init"
    (let [cur-dir (path-join (state-current-dir) "theme")
          bg-link (path-join (state-current-dir) "background")
          req-files ["foot.ini" "fuzzel.ini" "fnott.ini" "wob.ini" "waybar.css"
                     "hyprland.lua" "hyprlock.conf" "tmux.conf" "vim.vim"
                     "theme.yml" "shell.sh" "fish.fish"]
          missing? (or (nil? (os/stat bg-link))
                       (truthy? (some |(not (file-exists? (path-join cur-dir $))) req-files)))]
      (when missing?
        (def slug (current-theme-slug))
        (apply-theme! slug true)
        (when (and (not= slug "preto") (os/getenv "HYPRLAND_INSTANCE_SIGNATURE"))
          (run-capture ["hyprctl" "reload"]))))

    "switcher" (interactive-switcher!)
    "select"   (interactive-switcher!)

    "list"
    (let [cur (current-theme-slug)]
      (each s (list-available-themes)
        (print (if (= s cur) (string "* " s) (string "  " s)))))

    "current"
    (print (current-theme-slug))

    "set"
    (let [target (get args 2)]
      (when (or (nil? target) (= target ""))
        (eprint "Usage: kikko-theme set <theme-name>")
        (os/exit 2))
      (apply-theme! target (= (get args 3) "--headless")))

    "next" (cycle-theme! 1)
    "prev" (cycle-theme! -1)

    "bg"
    (case (or (get args 2) "next")
      "next"    (cycle-background!)
      "current" (when-let [t (try (os/readlink (path-join (state-current-dir) "background")) ([_] nil))]
                  (print t))
      (do (eprint "Usage: kikko-theme bg [next|current]") (os/exit 2)))

    "osc"
    (let [slug (slugify-theme-name (or (get args 2) (current-theme-slug)))
          pal  (load-theme-palette slug)]
      (when pal (prin (render-osc-sequences pal))))

    "-h"     (print "Usage: kikko-theme [switcher | list | current | set <name> | next | prev | bg [next|current] | init]")
    "--help" (print "Usage: kikko-theme [switcher | list | current | set <name> | next | prev | bg [next|current] | init]")
    "help"   (print "Usage: kikko-theme [switcher | list | current | set <name> | next | prev | bg [next|current] | init]")

    # Bare theme name convenience (`kikko-theme tokyo-night`)
    (apply-theme! sub false)))
