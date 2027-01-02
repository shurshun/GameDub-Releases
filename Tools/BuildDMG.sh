#!/bin/zsh
set -euo pipefail
app="${1:A}"
image="${2:A}"
cd "${0:A:h:h}"
[[ "${app:t}" == GameDub.app && ! -e "$image" ]]
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
work="${image:h}/installer"
mkdir -p "$work"
uv venv --allow-existing --python 3.12 "$work/env"
uv pip install --python "$work/env/bin/python" --only-binary :all: --require-hashes -r Tools/dmg-requirements.txt
swift Tools/Installer.swift "$work/background@2x.png"
sips -z 400 640 -s dpiWidth 72 -s dpiHeight 72 "$work/background@2x.png" --out "$work/background.png" >/dev/null
"$work/env/bin/dmgbuild" -s Tools/dmg.py -D "app=$app" -D "background=$work/background.png" "GameDub $version" "$image"
hdiutil verify -quiet "$image"
