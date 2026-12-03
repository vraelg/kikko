# Show all available recipes by default
default:
  @just --list

# Run the full fast verification suite (< 400 ms: janet, shell, nix-parse, nixdoc, eval, docs)
alias check := verify
alias test := verify
verify *FLAGS:
  janet ./scripts/verify.janet {{FLAGS}}

# Verify RFC 145 (`/** ... */`) docstrings and attachment invariants across all `.nix` files
check-nixdoc *FILES:
  janet ./scripts/check-nixdoc.janet {{FILES}}

# Verify Markdown links, `#heading` anchors, language tables, and Guest blueprint docs
check-docs:
  janet ./scripts/check-docs.janet

# Render & verify all `resources/{etc,dotfiles,docs}/**/*.tmpl` templates via upstream `gomplate`
check-gomplate:
  janet ./scripts/check-gomplate.janet

# Verify Fennel Neovim & Steel Helix dotfiles
check-nvim:
  janet ./scripts/check-nvim.janet

check-helix:
  janet ./scripts/check-helix.janet

# Verify Hyprland Lua 5.5 configuration & 16 theme palettes
check-hypr:
  janet ./scripts/check-hypr.janet

# Generate offline RFC 145 API Markdown docs
gen-api-docs *ARGS:
  janet ./scripts/gen-api-docs.janet {{ARGS}}

# Run the pure-Nix & mock-module evaluation suite directly via `nix-instantiate`
test-eval:
  #!/usr/bin/env bash
  set -euo pipefail
  STORE_ARGS=()
  if [ ! -d /nix/store ]; then
    if [ -d /tmp/kikko-nix-store/nix/store ]; then
      STORE_ARGS=(--store /tmp/kikko-nix-store)
    else
      STORE_ARGS=(--store "/tmp/kikko-nix-store-$(id -u)")
    fi
  fi
  exec nix-instantiate "${STORE_ARGS[@]}" --eval --strict --json -E 'import ./tests/eval.nix {}'

# Install `.git/hooks/pre-commit` delegating commits to `janet ./scripts/verify.janet`
install-git-hook:
  #!/usr/bin/env bash
  set -euo pipefail
  HOOK_PATH="$(git rev-parse --git-dir)/hooks/pre-commit"
  printf '#!/usr/bin/env bash\nset -euo pipefail\nexec janet "$(git rev-parse --show-toplevel)/scripts/verify.janet"\n' > "$HOOK_PATH"
  chmod +x "$HOOK_PATH"
  echo "Installed Git pre-commit hook -> $HOOK_PATH"

# Dump tracked repository tree and contents for offline LLM analysis
understand:
  #!/usr/bin/env bash
  set -euo pipefail

  # Set up state directory
  STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude"
  mkdir -p "$STATE_DIR"
  FILES_LIST="$STATE_DIR/files.txt"
  trap 'rm -f "$FILES_LIST"' EXIT

  echo "I need to understand this codebase. Here's a directory structure followed by file contents:"
  echo

  # Create file list in XDG state directory - ignore Justfile because
  # Claude wants to force variable creation from mustache-style
  # interpolated variables therein
  git ls-files | grep -v -E '(/\.keep$|^Justfile$|^flake\.lock$)' > "$FILES_LIST"

  # Show directory structure
  echo "Directory structure:"
  echo '```'
  if command -v tree >/dev/null 2>&1; then
      tree --fromfile -F < "$FILES_LIST"
  elif command -v eza >/dev/null 2>&1; then
      cat "$FILES_LIST" | tr '\n' '\0' | xargs -0 eza --tree --no-permissions --no-user --no-time --no-filesize
  else
      cat "$FILES_LIST" | sed 's/[^/]*$/├── &/' | sed 's/\/[^/]*\//│   /g'
  fi
  echo '```'
  echo

  # Show file contents with unique delimiters
  while IFS= read -r file; do
      if [ -f "$file" ]; then
          echo "### BEGIN_FILE: $file ###"
          echo "### MIME_TYPE: $(file -b --mime-type "$file") ###"
          echo
          cat "$file"
          echo
          echo "### END_FILE: $file ###"
          echo
      fi
  done < "$FILES_LIST"

  rm "$FILES_LIST"

  echo "Please analyze this codebase, focusing on essential patterns and relationships. Consider file locations and their implications for the architecture."
