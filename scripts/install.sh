#!/bin/zsh
# Builds FolderMirror, copies it to ~/Applications and opens it.
set -euo pipefail
cd "${0:A:h}/.."

if [[ ! -x /opt/homebrew/bin/rsync && ! -x /usr/local/bin/rsync ]]; then
  echo "FolderMirror needs Homebrew rsync 3.4.3 or newer: brew install rsync" >&2
  exit 1
fi

./scripts/build.sh
osascript -e 'quit app id "io.github.foldermirror"' 2>/dev/null || true
mkdir -p ~/Applications
rm -rf ~/Applications/FolderMirror.app
cp -R build/FolderMirror.app ~/Applications/
open ~/Applications/FolderMirror.app
echo "Installed to ~/Applications/FolderMirror.app. Look for the sync icon in the menu bar."
