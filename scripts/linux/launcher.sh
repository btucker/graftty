#!/usr/bin/env bash
set -euo pipefail
executable=$0
bin_dir=${executable%/*}
bundle=${bin_dir%/*}
if [[ -L $executable || $executable != /* || $executable == *'//'* || $executable == *'/..'* || $executable == *'/./'* || ! -d $bundle/libexec ]]; then
    executable=$(readlink -f -- "$executable")
    bin_dir=${executable%/*}
    bundle=${bin_dir%/*}
fi
export PATH="$bundle/bin${HOME:+:$HOME/.local/bin}${PATH:+:$PATH}"
export TERMINFO_DIRS="$bundle/share/terminfo${TERMINFO_DIRS:+:$TERMINFO_DIRS}"
export GHOSTTY_RESOURCES_DIR="${GHOSTTY_RESOURCES_DIR:-$bundle/share/ghostty}"
case "${executable##*/}" in
    graftty) exec "$bundle/libexec/graftty-cli" "$@" ;;
    graftty-runner|graftty-host) exec "$bundle/libexec/graftty-runner" "$@" ;;
    *) echo 'Unknown Graftty launcher' >&2; exit 1 ;;
esac
