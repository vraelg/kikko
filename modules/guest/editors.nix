# modules/guest/editors.nix
# =============================================================================
# Kikko Guest Neovim Plugin Pack, AOT `nfnl` Compiler & Steel Helix Renderer
# =============================================================================
/**
  Constructs Kikko's Guest-only editor artifacts: the curated `vim-pack-dir`
  `linkFarm` (`mkNvimPluginPack`), build-time AOT Fennel-to-Lua `nfnl` compiler
  and headless Neovim runtime smoke verifier (`mkCompiledNvimConfig`), and
  per-VM Helix + Steel Scheme configuration renderer (`mkRenderedHelixConfigForVm`).

  # Type

  ```nix
  AttrSet -> AttrSet
  ```
*/
{ basePkgs
, lib
, mkRenderedDotfilesDir
}:

let
  /**
    Resolve the first available plugin in `pkgsSet.vimPlugins` matching `candidateAttrs`
    and return a singleton `linkFarm` entry (`[{ name = canonicalName; path = ...; }]`)
    or `[]` when unavailable.

    # Type

    ```nix
    AttrSet -> String -> [String] -> [{ name :: String, path :: Derivation }]
    ```
  */
  mkVimPluginEntryFor = pkgsSet: canonicalName: candidateAttrs:
    let
      hasUsablePlugin = attr:
        (pkgsSet.vimPlugins ? ${attr})
        && (builtins.tryEval pkgsSet.vimPlugins.${attr}).success;
      found = lib.findFirst hasUsablePlugin null candidateAttrs;
    in
    lib.optional (found != null) {
      name = canonicalName;
      path = pkgsSet.vimPlugins.${found};
    };

  /**
    Resolve the first available plugin in `basePkgs.vimPlugins` matching `candidateAttrs`.

    # Type

    ```nix
    String -> [String] -> [{ name :: String, path :: Derivation }]
    ```
  */
  mkVimPluginEntry = mkVimPluginEntryFor basePkgs;

  /**
    Map enabled Guest VM `languages.*` keys onto the exact `nvim-treesitter` grammar
    attribute names shipped in Nixpkgs so developer VMs compile and ship strictly the
    Treesitter parsers needed for their enabled languages (instead of `withAllGrammars`).

    # Type

    ```nix
    AttrSet -> [String]
    ```
  */
  selectTreesitterGrammarNames = vmLanguages:
    let
      coreGrammars = [
        "bash" "c" "comment" "diff" "dockerfile" "fennel" "fish"
        "gitcommit" "gitignore" "janet_simple" "json" "lua" "make"
        "markdown" "markdown_inline" "nix" "query" "regex" "sql" "toml"
        "vim" "vimdoc" "xml" "yaml"
      ];
      langMap = {
        ada           = [ "ada" ];
        asm           = [ "asm" "nasm" ];
        c             = [ "c" "cmake" ];
        carp          = [ "clojure" "c" ];
        chicken       = [ "scheme" ];
        clojure       = [ "clojure" ];
        clojuredart   = [ "clojure" "dart" ];
        clojurescript = [ "clojure" "javascript" ];
        cpp           = [ "cpp" "cmake" ];
        csharp        = [ "c_sharp" ];
        d             = [ "d" ];
        dart          = [ "dart" ];
        elixir        = [ "elixir" ];
        elm           = [ "elm" ];
        erlang        = [ "erlang" ];
        fsharp        = [ "fsharp" ];
        gambit        = [ "scheme" ];
        gleam         = [ "gleam" ];
        go            = [ "go" "gomod" "gosum" "gowork" ];
        guile         = [ "scheme" ];
        hare          = [ "hare" ];
        haskell       = [ "haskell" ];
        html          = [ "html" "css" "scss" ];
        hyprland      = [ "cpp" "hyprlang" "qmljs" ];
        java          = [ "java" ];
        javascript    = [ "javascript" "typescript" "tsx" "css" "scss" ];
        julia         = [ "julia" ];
        letgo         = [ "clojure" "go" ];
        mandrel       = [ "java" ];
        nim           = [ "nim" ];
        objc          = [ "objc" "c" ];
        ocaml         = [ "ocaml" "ocaml_interface" ];
        perl          = [ "perl" ];
        php           = [ "php" ];
        python        = [ "python" ];
        reason        = [ "ocaml" "ocaml_interface" ];
        ruby          = [ "ruby" ];
        rust          = [ "rust" ];
        sbcl          = [ "commonlisp" ];
        scala         = [ "scala" ];
        swift         = [ "swift" ];
        v             = [ "v" ];
        zig           = [ "zig" ];
      };
      extra = lib.concatMap (
        k: if (vmLanguages.${k} or false) then (langMap.${k} or []) else []
      ) (builtins.attrNames langMap);
    in
    lib.unique (coreGrammars ++ extra);

  /**
    Build the curated `linkFarm` derivation of Guest Neovim plugins against a given
    `pkgsSet` (allowing `packagePatches."vimPlugins.<name>"` to override plugins per VM,
    `enableTreesitter = false` to omit Treesitter, and `vmLanguages` to gate Treesitter
    grammars strictly to enabled languages via `nvim-treesitter.withPlugins`).

    # Type

    ```nix
    { pkgsSet ? AttrSet, enableTreesitter ? Bool, vmLanguages ? AttrSet | null } -> Derivation
    ```
  */
  mkNvimPluginPack = { pkgsSet ? basePkgs, enableTreesitter ? true, vmLanguages ? null }:
    let
      entry = mkVimPluginEntryFor pkgsSet;
      tsPkg =
        if vmLanguages == null then
          pkgsSet.vimPlugins.nvim-treesitter.withAllGrammars
        else
          let
            wanted = selectTreesitterGrammarNames vmLanguages;
          in
          pkgsSet.vimPlugins.nvim-treesitter.withPlugins (
            p: lib.concatMap (g: lib.optional (p ? ${g}) p.${g}) wanted
          );
      kikkoVimPretoPkg = pkgsSet.runCommand "kikko-vim-preto" {} ''
        mkdir -p "$out/colors"
        cat > "$out/colors/preto.vim" <<'EOF'
        lua require("core.preto")
        EOF
      '';
      entries =
        [
          { name = "vim-preto"; path = kikkoVimPretoPkg; }
        ]
        ++ lib.optional enableTreesitter {
          name = "nvim-treesitter";
          path = tsPkg;
        }
        ++ (entry "lazy.nvim"                   [ "lazy-nvim" ])
        ++ (entry "nfnl"                        [ "nfnl" ])
        ++ (entry "conjure"                     [ "conjure" ])
        ++ (entry "plenary.nvim"                [ "plenary-nvim" ])
        ++ (entry "blink.cmp"                   [ "blink-cmp" ])
        ++ (entry "blink.pairs"                 [ "blink-pairs" ])
        ++ (entry "blink.indent"                [ "blink-indent" ])
        ++ (entry "friendly-snippets"           [ "friendly-snippets" ])
        ++ (entry "colorful-menu.nvim"          [ "colorful-menu-nvim" ])
        ++ lib.optionals enableTreesitter (entry "nvim-treesitter-context" [ "nvim-treesitter-context" ])
        ++ (entry "nvim-lspconfig"              [ "nvim-lspconfig" ])
        ++ (entry "namu.nvim"                   [ "namu-nvim" ])
        ++ (entry "symbol-usage.nvim"           [ "symbol-usage-nvim" ])
        ++ (entry "fidget.nvim"                 [ "fidget-nvim" ])
        ++ (entry "dropbar.nvim"                [ "dropbar-nvim" ])
        ++ (entry "goto-preview"                [ "goto-preview" "goto-preview-nvim" ])
        ++ (entry "nvim-lightbulb"              [ "nvim-lightbulb" ])
        ++ (entry "tiny-inline-diagnostic.nvim" [ "tiny-inline-diagnostic-nvim" ])
        ++ (entry "actions-preview.nvim"        [ "actions-preview-nvim" ])
        ++ (entry "inc-rename.nvim"             [ "inc-rename-nvim" ])
        ++ (entry "trouble.nvim"                [ "trouble-nvim" ])
        ++ (entry "smart-splits.nvim"               [ "smart-splits-nvim" "smart-splits" ])
        ++ (entry "smart-splits-backend-tmux"       [ "smart-splits-backend-tmux" "backend-tmux" ])
        ++ (entry "smart-splits-backend-zellij-lua" [ "smart-splits-backend-zellij-lua" "backend-zellij-lua" ])
        ++ (entry "cutlass.nvim"                [ "cutlass-nvim" ])
        ++ (entry "debugprint.nvim"             [ "debugprint-nvim" ])
        ++ (entry "textobj-diagnostic.nvim"     [ "textobj-diagnostic-nvim" ])
        ++ (entry "marks.nvim"                  [ "marks-nvim" ])
        ++ (entry "fzf-lua"                     [ "fzf-lua" ])
        ++ (entry "oil.nvim"                    [ "oil-nvim" ])
        ++ (entry "refactoring.nvim"            [ "refactoring-nvim" ])
        ++ (entry "nvim-bqf"                    [ "nvim-bqf" ])
        ++ (entry "stickybuf.nvim"              [ "stickybuf-nvim" ])
        ++ (entry "which-key.nvim"              [ "which-key-nvim" ])
        ++ (entry "neogit"                      [ "neogit" ])
        ++ (entry "diffview.nvim"               [ "diffview-nvim" ])
        ++ (entry "gitsigns.nvim"               [ "gitsigns.nvim" "gitsigns-nvim" ]);
    in
    pkgsSet.linkFarm (if enableTreesitter then "kikko-nvim-plugins-guest" else "kikko-nvim-plugins-guest-no-ts") entries;

  /**
    Curated `linkFarm` derivation of Neovim plugins linked at
    `~/.local/share/nvim/nix-plugins` inside Guest VMs (with Treesitter enabled).

    # Type

    ```nix
    Derivation
    ```
  */
  nvimPluginPack = mkNvimPluginPack { pkgsSet = basePkgs; enableTreesitter = true; };

  /**
    Compile rendered Fennel Neovim configuration modules (`fnl/<module>.fnl` -> `lua/<module>.lua`)
    ahead of time via `nfnl` in headless Neovim and run headless Lua bytecode plus
    module/LSP runtime smoke verification for zero-latency Guest VM editor startup.

    # Type

    ```nix
    { renderedDotfiles :: Derivation, profileTag ? String } -> Derivation
    ```
  */
  mkCompiledNvimConfig = { renderedDotfiles, profileTag ? "guest", pkgsSet ? basePkgs }:
    pkgsSet.runCommand "kikko-compiled-nvim-config-${profileTag}" {
      nativeBuildInputs = [ pkgsSet.neovim pkgsSet.findutils ];
    } ''
      cp -r ${renderedDotfiles}/nvim "$out"
      chmod -R u+w "$out"
      export HOME="$(mktemp -d)"
      cd "$out"

      nvim --headless -u NONE -i NONE \
        +'lua vim.secure.trust({action = "allow", bufnr = 0})' \
        +qa .nfnl.fnl

      nvim --headless -u NONE -i NONE \
        --cmd "set rtp^=${pkgsSet.vimPlugins.nfnl}" \
        --cmd "set rtp^=$out" \
        +"lua require('nfnl.api')['compile-all-files']('$out')" \
        +qa

      cat > "$out/init.lua" << 'EOF'
-- Auto-generated by Nix AOT nfnl build step; edit fnl/core/init.fnl instead.
require("core.init")
EOF

      while IFS= read -r -d ''' fnl_file; do
        rel="''${fnl_file#./fnl/}"
        lua_file="./lua/''${rel%.fnl}.lua"
        if [ ! -s "$lua_file" ]; then
          echo "[kikko-nvim-check] ERROR: nfnl failed to emit $lua_file from $fnl_file" >&2
          exit 1
        fi
      done < <(find ./fnl -type f -name '*.fnl' -print0)

      cat > "$HOME/verify-nvim.lua" << 'EOF'
local ok, err = xpcall(function()
  local root = vim.env.OUT_DIR or "."
  local lua_files = vim.fn.globpath(root, "**/*.lua", false, true)
  assert(#lua_files > 0, "no compiled Lua files found in " .. root)
  for _, f in ipairs(lua_files) do
    local chunk, load_err = loadfile(f)
    assert(chunk ~= nil, "Lua syntax error in " .. f .. ": " .. tostring(load_err))
  end
  vim.g.kikko_lsp_force_register = true
  require("core.options")
  require("core.preto")
  require("core.keymaps")
  require("plugins.conjure")
  require("plugins.ante")
  require("plugins.zellij")
  require("plugins.lsp")
  assert(vim.g.colors_name == "preto", "expected vim.g.colors_name == 'preto'")
  assert(vim.g.mapleader == " ", "expected space mapleader")
  assert(vim.filetype.match({ filename = "kikko-ctl.janet" }) == "janet", "expected janet filetype match")
  assert(vim.v.errmsg == "", "unexpected vim.v.errmsg: " .. tostring(vim.v.errmsg))
end, debug.traceback)
if ok then
  vim.cmd("qall!")
else
  io.stderr:write(tostring(err) .. "\n")
  vim.cmd("cquit 1")
end
EOF
      NVIM_LOG_FILE=/dev/null OUT_DIR="$out" nvim --headless --listen "" -u NONE -i NONE \
        --cmd "set rtp^=${pkgsSet.vimPlugins.nvim-lspconfig}" \
        --cmd "set rtp^=$out" \
        +"lua dofile(os.getenv('HOME') .. '/verify-nvim.lua')"
    '';

  /**
    Render Guest dotfiles and execute AOT `nfnl` compilation plus headless Neovim
    bytecode and LSP smoke verification for a normalized `vmSpec`.

    # Type

    ```nix
    AttrSet -> Derivation
    ```
  */
  mkCompiledNvimConfigForVm = vmSpec:
    let
      tag = "check-${vmSpec.profileKey or vmSpec.id or "guest"}";
      pack =
        if (vmSpec.lsp.treesitter or true) then
          nvimPluginPack
        else
          mkNvimPluginPack { pkgsSet = basePkgs; enableTreesitter = false; };
      renderedDotfiles = mkRenderedDotfilesDir {
        isHost         = false;
        profileTag     = tag;
        pluginPackPath = "${pack}";
        vmLanguages    = vmSpec.languages;
        vmLsp          = vmSpec.lsp;
        vmHelix        = vmSpec.helix or { enable = false; vimMode = false; };
        vmGui          = vmSpec.gui;
        vmCross        = vmSpec.cross;
        vmGitPager     = vmSpec.gitPager or null;
      };
    in
    mkCompiledNvimConfig {
      inherit renderedDotfiles;
      profileTag = tag;
    };

  /**
    Render Guest Helix configuration files (`config.toml`, `languages.toml`, `helix.scm`,
    `init.scm`, and `themes/preto.toml`) for a normalized `vmSpec`.

    # Type

    ```nix
    AttrSet -> Derivation
    ```
  */
  mkRenderedHelixConfigForVm = vmSpec:
    let
      tag = "helix-check-${vmSpec.profileKey or vmSpec.id or "guest"}";
      renderedDotfiles = mkRenderedDotfilesDir {
        isHost         = false;
        profileTag     = tag;
        pluginPackPath = "";
        vmLanguages    = vmSpec.languages;
        vmLsp          = vmSpec.lsp;
        vmHelix        = vmSpec.helix or { enable = false; vimMode = false; };
        vmGui          = vmSpec.gui;
        vmCross        = vmSpec.cross;
        vmGitPager     = vmSpec.gitPager or null;
      };
    in
    basePkgs.runCommand "kikko-rendered-helix-config-${tag}" {} ''
      cp -r ${renderedDotfiles}/helix "$out"
    '';
in
{
  inherit
    mkVimPluginEntryFor
    mkVimPluginEntry
    mkNvimPluginPack
    nvimPluginPack
    mkCompiledNvimConfig
    mkCompiledNvimConfigForVm
    mkRenderedHelixConfigForVm;
}
