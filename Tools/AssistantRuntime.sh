#!/bin/zsh
# Run on the build Mac only. The installed application launches its own runtime.
set -eu
cd "${0:A:h:h}"
root=.local/assistant-runtime
stamp=$(shasum -a 256 Local/assistant-requirements.txt Tools/AssistantRuntime.sh | shasum -a 256 | cut -d' ' -f1)
if [[ -x "$root/bin/python3.12" && -f "$root/.version" && "$(cat "$root/.version")" == "$stamp" ]]; then exit 0; fi
work=$(mktemp -d "$PWD/.local/portable.XXXXXX")
uv python install --install-dir "$work" --no-bin 3.12.14
base="$work/cpython-3.12.14-macos-aarch64-none"
dest="$work/stage"
mkdir -p "$dest/bin" "$dest/lib"
cp "$base/bin/python3.12" "$dest/bin/"
cp "$base/lib/libpython3.12.dylib" "$dest/lib/"
rsync -a --exclude=site-packages --exclude='__pycache__' --exclude='test/' --exclude='_tkinter*' "$base/lib/python3.12" "$dest/lib/"
uv pip install --target "$dest/lib/python3.12/site-packages" --python "$base/bin/python3.12" --only-binary :all: --no-deps --link-mode copy -r Local/assistant-requirements.txt
if [[ -d "$dest/lib/python3.12/site-packages/bin" ]]; then mv "$dest/lib/python3.12/site-packages/bin" "$work/console"; fi
if [[ -e "$base/LICENSE" ]]; then cp "$base/LICENSE" "$dest/"; fi
echo "$stamp" > "$dest/.version"
if [[ -d "$root" ]]; then mv "$root" "$work/old"; fi
mv "$dest" "$root"
