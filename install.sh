#!/usr/bin/env bash
# Installs mobile-sim for Claude Code and Codex: one checkout, linked into each tool's skills folder.
#   curl -fsSL https://raw.githubusercontent.com/timongentzsch/mobile-sim/main/install.sh | bash
# Run again to update. Run from inside a checkout to link that checkout instead of cloning.
set -euo pipefail
repo="https://github.com/timongentzsch/mobile-sim.git"

command -v xcrun >/dev/null || { echo "mobile-sim needs Xcode (xcode-select --install is not enough: install Xcode.app)" >&2; exit 1; }

# Run as a file from a checkout: use it. Piped from curl there is no file, so clone.
here=""; [[ -f "${BASH_SOURCE[0]:-}" ]] && here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -n "$here" && -f "$here/mobile" && -d "$here/.git" ]]; then
  home="$here"
else
  home="${MOBILE_SIM_HOME:-$HOME/.local/share/mobile-sim}"
  if [[ -d "$home/.git" ]]; then git -C "$home" pull --ff-only --quiet; else git clone --quiet --depth 1 "$repo" "$home"; fi
fi

linked=0
for tool in .claude .codex; do
  [[ -d "$HOME/$tool" ]] || continue   # only for tools that are installed
  dir="$HOME/$tool/skills"; target="$dir/mobile-sim"
  mkdir -p "$dir"
  if [[ "$(cd "$target" 2>/dev/null && pwd -P)" == "$(cd "$home" && pwd -P)" ]]; then linked=$((linked + 1)); continue; fi
  [[ -e "$target" && ! -L "$target" ]] && { echo "skipping $target: a folder that is not this checkout is there" >&2; continue; }
  ln -sfn "$home" "$target"; linked=$((linked + 1))
  echo "linked $target -> $home"
done
(( linked )) || echo "neither ~/.claude nor ~/.codex exists; use $home/mobile directly" >&2
echo "mobile-sim ready: $home/mobile help"
