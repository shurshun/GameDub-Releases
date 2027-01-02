#!/bin/zsh
set -eu
cd "${0:A:h}/.."
dest=.local/Sparkle-2.11.2
if [[ ! -x "$dest/bin/sign_update" ]]; then
  mkdir -p .local
  file="$dest.tar.xz"
  curl --retry 3 -fsSL https://github.com/sparkle-project/Sparkle/releases/download/2.11.2/Sparkle-2.11.2.tar.xz -o "$file"
  echo "5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528  $file" | shasum -a 256 -c -
  mkdir -p "$dest"
  tar -xf "$file" -C "$dest"
fi
