#!/usr/bin/env janet
# scripts/check-hypr.janet
# Fast Hyprland 0.55+ Lua (`hyprland.lua.tmpl`) & Cross-Application Theme Verifier.
# Executes the rendered `hyprland.lua` inside a mock `hl` Lua 5.5 compositor harness
# to verify:
#   1. Zero syntax/runtime errors and zero duplicate keybinding chords
#   2. Vim `Super + H/J/K/L` focus & `Super + Alt + H/J/K/L` repeating resize
#   3. Layout-aware same-desktop swap: `dwindle` (`Super + Alt + Shift + H/J/K/L`
#      with same-workspace edge guard) vs `scrolling` (`Super + Alt + Shift + H/L`
#      `swapcol l`/`r`, while `J`/`K` remain strict no-ops)
#   4. Omarchy universal selection & clipboard (`Super + A/X/C/V`) sending `Ctrl+Ins` /
#      `Shift+Ins` (and skipping `Ctrl+A`) in `+terminal` windows, while sending
#      `Ctrl+A` / `Ctrl+C` / `Ctrl+V` / `Ctrl+X` to non-terminal GUI windows
#   5. All bundled `resources/themes/<slug>/colors.toml` palettes parse cleanly

(import ./lib/common)

(defn- render-hypr-lua-sample
  [raw-tmpl]
  (->> raw-tmpl
       (string/replace-all "<% .xkbLayout %>" "us")
       (string/replace-all "<% .xkbVariant %>" "")
       (string/replace-all "<% .xkbOptions %>" "caps:backspace")))

(def- mock-hl-harness
  ```
  local state = {
    dispatched = {},
    active_win = {
      address = "0x100",
      class = "firefox",
      tags = {},
      floating = false,
      hidden = false,
      mapped = true,
      at = { x = 500, y = 400 },
    },
    ws_windows = {},
    ws_layout = "dwindle",
    config_vals = {
      ["general.layout"] = "dwindle",
      ["cursor.zoom_factor"] = 1,
    },
  }

  local function tag_dsp(kind, payload)
    return { _dsp = kind, payload = payload }
  end

  _G.hl = {
    monitor = function(_) end,
    env = function(_, _) end,
    on = function(_, _) end,
    exec_cmd = function(_) end,
    config = function(tbl)
      if tbl and tbl.cursor and tbl.cursor.zoom_factor then
        state.config_vals["cursor.zoom_factor"] = tbl.cursor.zoom_factor
      end
    end,
    curve = function(_, _) end,
    animation = function(_) end,
    window_rule = function(_) return { set_enabled = function() end } end,
    workspace_rule = function(_) return { set_enabled = function() end } end,
    layer_rule = function(_) return { set_enabled = function() end } end,
    unbind = function(_) end,
    bind = function(keys, disp, opts)
      return { keys = keys, disp = disp, opts = opts, unbind = function() end }
    end,
    get_config = function(k)
      return state.config_vals[k]
    end,
    get_active_window = function()
      return state.active_win
    end,
    get_windows = function(_)
      return state.ws_windows
    end,
    get_active_workspace = function()
      return {
        id = 1,
        tiled_layout = state.ws_layout,
      }
    end,
    timer = function(cb, _)
      cb()
      return { set_enabled = function() end }
    end,
    dispatch = function(d)
      table.insert(state.dispatched, d)
    end,
    dsp = {
      exec_cmd = function(c) return tag_dsp("exec", c) end,
      focus = function(t) return tag_dsp("focus", t) end,
      layout = function(m) return tag_dsp("layout", m) end,
      send_key_state = function(t) return tag_dsp("send_key_state", t) end,
      window = {
        close = function() return tag_dsp("win.close", {}) end,
        pseudo = function() return tag_dsp("win.pseudo", {}) end,
        float = function(t) return tag_dsp("win.float", t) end,
        fullscreen = function(t) return tag_dsp("win.fullscreen", t) end,
        resize = function(t) return tag_dsp("win.resize", t) end,
        move = function(t) return tag_dsp("win.move", t) end,
        swap = function(t) return tag_dsp("win.swap", t) end,
        cycle_next = function(t) return tag_dsp("win.cycle_next", t or {}) end,
        bring_to_top = function() return tag_dsp("win.bring_to_top", {}) end,
        drag = function() return tag_dsp("win.drag", {}) end,
      },
      workspace = {
        move = function(t) return tag_dsp("ws.move", t) end,
        toggle_special = function(s) return tag_dsp("ws.special", s) end,
      },
      group = {
        toggle = function() return tag_dsp("grp.toggle", {}) end,
        next = function() return tag_dsp("grp.next", {}) end,
        prev = function() return tag_dsp("grp.prev", {}) end,
        active = function(t) return tag_dsp("grp.active", t) end,
      },
    },
  }

  -- Load rendered hyprland.lua passed as arg[1]
  dofile(arg[1])

  local by_chord = {}
  local function canon_chord(s)
    local mods = {}
    local key = ""
    for part in tostring(s):gmatch("[^+]+") do
      local p = part:gsub("^%s+", ""):gsub("%s+$", "")
      local up = p:upper()
      if up == "SUPER" or up == "ALT" or up == "SHIFT" or up == "CTRL" or up == "CONTROL" then
        if up == "CONTROL" then up = "CTRL" end
        table.insert(mods, up)
      else
        key = p:lower()
      end
    end
    table.sort(mods)
    return table.concat(mods, "+") .. "::" .. key
  end

  assert(type(_G.KIKKO_BINDS) == "table" and #_G.KIKKO_BINDS > 80, "expected >80 bindings in KIKKO_BINDS")
  for _, b in ipairs(_G.KIKKO_BINDS) do
    local c = canon_chord(b.keys)
    if by_chord[c] then
      error("duplicate Hyprland keybinding chord: '" .. b.keys .. "' collides with '" .. by_chord[c].keys .. "'")
    end
    by_chord[c] = b
  end

  local function get_bind(k)
    local b = by_chord[canon_chord(k)]
    assert(b ~= nil, "missing required keybinding: " .. k)
    return b
  end

  -- 1. Verify Vim focus & repeating resize bindings
  assert(get_bind("SUPER + H").action._dsp == "focus" and get_bind("SUPER + H").action.payload.direction == "l")
  assert(get_bind("SUPER + J").action._dsp == "focus" and get_bind("SUPER + J").action.payload.direction == "d")
  assert(get_bind("SUPER + K").action._dsp == "focus" and get_bind("SUPER + K").action.payload.direction == "u")
  assert(get_bind("SUPER + L").action._dsp == "focus" and get_bind("SUPER + L").action.payload.direction == "r")
  assert(get_bind("SUPER + ALT + H").action._dsp == "win.resize" and get_bind("SUPER + ALT + H").opts.repeating == true)
  assert(get_bind("SUPER + ALT + J").action._dsp == "win.resize" and get_bind("SUPER + ALT + J").opts.repeating == true)
  assert(get_bind("SUPER + ALT + K").action._dsp == "win.resize" and get_bind("SUPER + ALT + K").opts.repeating == true)
  assert(get_bind("SUPER + ALT + L").action._dsp == "win.resize" and get_bind("SUPER + ALT + L").opts.repeating == true)

  -- 2. Verify Dwindle 4-way same-desktop swap + edge cross-monitor guard
  state.ws_layout = "dwindle"
  state.ws_windows = {
    state.active_win,
    { address = "0x101", at = { x = 100, y = 400 }, mapped = true, floating = false, hidden = false },
    { address = "0x102", at = { x = 900, y = 400 }, mapped = true, floating = false, hidden = false },
    { address = "0x103", at = { x = 500, y = 100 }, mapped = true, floating = false, hidden = false },
    { address = "0x104", at = { x = 500, y = 800 }, mapped = true, floating = false, hidden = false },
  }
  state.dispatched = {}
  get_bind("SUPER + ALT + SHIFT + H").action()
  get_bind("SUPER + ALT + SHIFT + J").action()
  get_bind("SUPER + ALT + SHIFT + K").action()
  get_bind("SUPER + ALT + SHIFT + L").action()
  assert(#state.dispatched == 4, "dwindle should dispatch all 4 directional swaps")
  assert(state.dispatched[1].payload.direction == "l")
  assert(state.dispatched[2].payload.direction == "d")
  assert(state.dispatched[3].payload.direction == "u")
  assert(state.dispatched[4].payload.direction == "r")

  -- Edge guard: single window on desktop must NOT swap onto another monitor
  state.ws_windows = { state.active_win }
  state.dispatched = {}
  get_bind("SUPER + ALT + SHIFT + H").action()
  assert(#state.dispatched == 0, "dwindle single-window edge guard must prevent cross-monitor swap")

  -- 3. Verify Scrolling horizontal layout: H/L swap columns left/right, J/K no-op
  state.ws_layout = "scrolling"
  state.dispatched = {}
  get_bind("SUPER + ALT + SHIFT + H").action()
  get_bind("SUPER + ALT + SHIFT + J").action()
  get_bind("SUPER + ALT + SHIFT + K").action()
  get_bind("SUPER + ALT + SHIFT + L").action()
  assert(#state.dispatched == 2, "scrolling layout must only swap on H and L (not J or K)")
  assert(state.dispatched[1]._dsp == "layout" and state.dispatched[1].payload == "swapcol l")
  assert(state.dispatched[2]._dsp == "layout" and state.dispatched[2].payload == "swapcol r")

  -- 4. Verify Omarchy Universal Selection & Clipboard (`Super+A/X/C/V`) in GUI vs `+terminal`
  state.active_win.class = "firefox"
  state.active_win.tags = {}
  state.dispatched = {}
  get_bind("SUPER + A").action()
  get_bind("SUPER + C").action()
  get_bind("SUPER + V").action()
  get_bind("SUPER + X").action()
  assert(#state.dispatched == 8, "expected 8 down/up events for GUI A/C/V/X")
  assert(state.dispatched[1].payload.mods == "CTRL" and state.dispatched[1].payload.key == "A" and state.dispatched[1].payload.state == "down")
  assert(state.dispatched[2].payload.mods == "CTRL" and state.dispatched[2].payload.key == "A" and state.dispatched[2].payload.state == "up")
  assert(state.dispatched[3].payload.mods == "CTRL" and state.dispatched[3].payload.key == "C" and state.dispatched[3].payload.state == "down")
  assert(state.dispatched[4].payload.state == "up")
  assert(state.dispatched[5].payload.mods == "CTRL" and state.dispatched[5].payload.key == "V")
  assert(state.dispatched[7].payload.mods == "CTRL" and state.dispatched[7].payload.key == "X")

  state.active_win.class = "foot"
  state.active_win.tags = { "terminal*" }
  state.dispatched = {}
  get_bind("SUPER + A").action()
  get_bind("SUPER + X").action()
  assert(#state.dispatched == 0, "SUPER + A and SUPER + X must be no-ops in +terminal windows so Ctrl+A/Ctrl+X are not injected into Vim/Tmux/Readline")
  get_bind("SUPER + C").action()
  get_bind("SUPER + V").action()
  assert(#state.dispatched == 4, "expected 4 down/up events for terminal C/V")
  assert(state.dispatched[1].payload.mods == "CTRL" and state.dispatched[1].payload.key == "Insert")
  assert(state.dispatched[3].payload.mods == "SHIFT" and state.dispatched[3].payload.key == "Insert")

  -- 5. Verify XF86PowerOff is NOT locked (prevents spawning Fuzzel invisibly behind hyprlock)
  assert(get_bind("XF86PowerOff").opts.locked ~= true, "XF86PowerOff must not set locked = true")
  ```)

(defn check-repo-hypr
  [repo-root &named rendered]
  (def errors @[])
  (def hypr-rel "resources/dotfiles/hypr/hyprland.lua.tmpl")
  (def hypr-path (common/path-join repo-root hypr-rel))
  (if (not (common/file-exists? hypr-path))
    (array/push errors (string "missing `" hypr-rel "`"))
    (do
      (def rendered-lua
        (or (and rendered (get rendered "hypr/hyprland.lua"))
            (render-hypr-lua-sample (slurp hypr-path))))
      (when (or (truthy? (string/find "<%" rendered-lua))
                (truthy? (string/find "@@" rendered-lua)))
        (array/push errors (string hypr-rel ": unrendered placeholder in sample")))
      (when (truthy? (string/find "ws:get_windows" rendered-lua))
        (array/push errors (string hypr-rel ": uses nonexistent `ws:get_windows()` instead of `hl.get_windows({ workspace = ws })`")))
      (def lua-bin (or (common/which "lua5.5") (common/which "lua") (common/which "luajit")))
      (if (not lua-bin)
        (array/push errors
          (string hypr-rel ": no Lua interpreter (`lua5.5`, `lua`, or `luajit`) found on PATH; cannot execute mock compositor harness"))
        (do
          (def tmp-tag (string "/tmp/kikko-check-hypr-" (common/current-uid-tag) "-" (common/unique-tmp-tag)))
          (def cfg-tmp (string tmp-tag "-cfg.lua"))
          (def run-tmp (string tmp-tag "-harness.lua"))
          (defer (do
                   (try (os/rm cfg-tmp) ([_] nil))
                   (try (os/rm run-tmp) ([_] nil)))
            (spit cfg-tmp rendered-lua)
            (spit run-tmp mock-hl-harness)
            (def res (common/run-proc [lua-bin run-tmp cfg-tmp] :cwd repo-root))
            (when (not= (get res :exit-code) 0)
              (array/push errors
                (string hypr-rel " Lua harness failed:\n"
                        (string/trim (string (get res :stdout) (get res :stderr)))))))))))

  # Verify `foot.ini` matches Hyprland's terminal clipboard bindings (`Ctrl+Insert` / `Shift+Insert`) and blocks OSC 52
  (def foot-rel "resources/dotfiles/foot/foot.ini")
  (def foot-path (common/path-join repo-root foot-rel))
  (if (not (common/file-exists? foot-path))
    (array/push errors (string "missing `" foot-rel "`"))
    (let [ftxt (slurp foot-path)]
      (each [needle msg]
            [["osc52=disabled" "must disable OSC 52 clipboard injection"]
             ["[key-bindings]" "must define `[key-bindings]` for Super+C/Super+V compatibility"]
             ["clipboard-copy=" "must bind `clipboard-copy`"]
             ["Control+Insert" "must bind `Control+Insert` to `clipboard-copy`"]
             ["clipboard-paste=" "must bind `clipboard-paste`"]
             ["Shift+Insert" "must bind `Shift+Insert` to `clipboard-paste`"]
             ["primary-paste=" "must rebind `primary-paste` off `Shift+Insert` to avoid conflict"]]
        (when (nil? (string/find needle ftxt))
          (array/push errors (string foot-rel ": " msg))))))

  # Verify all stock themes under `resources/themes/*/colors.toml`
  (def themes-root (common/path-join repo-root "resources/themes"))
  (var theme-count 0)
  (if (not (common/dir-exists? themes-root))
    (array/push errors "missing `resources/themes` directory")
    (do
      (each slug (sort (os/dir themes-root))
        (def cfile (common/path-join themes-root slug "colors.toml"))
        (when (common/file-exists? cfile)
          (++ theme-count)
          (def txt (slurp cfile))
          (each req ["background" "foreground" "accent"]
            (when (nil? (string/find req txt))
              (array/push errors (string "resources/themes/" slug "/colors.toml: missing `" req "`"))))))))
  (when (< theme-count 10)
    (array/push errors (string "expected at least 10 curated stock themes in `resources/themes`, found " theme-count)))

  {:ok (= (length errors) 0)
   :theme-count theme-count
   :errors errors})

(defn main
  [& _args]
  (def repo-root (common/find-repo-root))
  (def res (check-repo-hypr repo-root))
  (if (get res :ok)
    (do
      (print (string "[PASS] hypr & themes: verified `hyprland.lua.tmpl` + " (get res :theme-count) " curated themes."))
      (os/exit 0))
    (do
      (each err (get res :errors)
        (eprint "  [FAIL] " err))
      (os/exit 1))))
