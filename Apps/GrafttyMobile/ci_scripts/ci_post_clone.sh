#!/bin/sh
# Xcode Cloud runs this after cloning and before resolving packages.
set -eu

# The Apple Tailcat builder uses Go from PATH.
if ! command -v go >/dev/null 2>&1; then
  brew install go
fi

"$CI_PRIMARY_REPOSITORY_PATH/scripts/deps" prepare ssh
"$CI_PRIMARY_REPOSITORY_PATH/scripts/deps" prepare ghostty --platforms ios
"$CI_PRIMARY_REPOSITORY_PATH/scripts/deps" prepare tailcat --platforms ios
