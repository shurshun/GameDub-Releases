#!/bin/zsh
set -eu
cd "${0:A:h}/.."
root="$PWD"
mkdir -p .local/decoder
cd .local/decoder
for spec in vgmstream/vgmstream/r2168 xiph/ogg/v1.3.5 xiph/vorbis/v1.3.7; do
  name=$(basename "$(dirname "$spec")")
  test -f "$name.tgz" || curl --retry 2 -fsSL "https://codeload.github.com/${spec%/*}/tar.gz/refs/tags/${spec##*/}" -o "$name.tgz"
done
shasum -a 256 -c - <<'SUM'
f6f1b04cfa4e98b70ffe775d5e302d9c6b98541f05159af6de2d6617817ed7d6  ogg.tgz
6390ac616c4a248616f1b9bf6352fe949fcf2350a84844ba9416feac94f02225  vgmstream.tgz
270c76933d0934e42c5ee0a54a36280e2d87af1de3cc3e584806357e237afd13  vorbis.tgz
SUM
for name in ogg vorbis vgmstream; do
  mkdir -p "$name"
  tar -xzf "$name.tgz" -C "$name" --strip-components 1
done
export MACOSX_DEPLOYMENT_TARGET=14.2
export PKG_CONFIG_PATH="$PWD/prefix/lib/pkgconfig"
export LDFLAGS="-L$PWD/prefix/lib"
for lib in ogg vorbis vgmstream; do
  flags=()
  if [[ $lib = vgmstream ]]; then
   flags=(-DUSE_MPEG=OFF -DUSE_VORBIS=ON -DUSE_FFMPEG=OFF -DUSE_CELT=OFF -DUSE_SPEEX=OFF -DUSE_ATRAC9=OFF -DUSE_G719=OFF -DUSE_G7221=OFF -DBUILD_V123=OFF -DBUILD_AUDACIOUS=OFF -DBUILD_CLI=ON)
  fi
  cmake -G Ninja -S "$lib" -B "build-$lib" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX="$PWD/prefix" -DCMAKE_PREFIX_PATH="$PWD/prefix" -DBUILD_TESTING=OFF "${flags[@]}"
  cmake --build "build-$lib" -j 6
  if [[ $lib != vgmstream ]];then cmake --install "build-$lib";fi
done
tool=build-vgmstream/cli/vgmstream-cli
if otool -L "$tool" | tail -n +2 | grep -vE '^[[:space:]]+/(usr/lib|System/Library)/'; then
  echo "Unexpected decoder dependency" >&2
  exit 1
fi
cp "$tool" "$root/.local/vgmstream-vorbis"
