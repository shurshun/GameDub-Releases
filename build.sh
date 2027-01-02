#!/bin/zsh
set -eu
cd "${0:A:h}"
rtc=.local/WebRTC.xcframework/macos-x86_64_arm64
if [[ ! -f "$rtc/WebRTC.framework/WebRTC" ]]; then
  mkdir -p .local
  curl -fsSL https://github.com/stasel/WebRTC/releases/download/157.0.0/WebRTC-M157.xcframework.zip -o .local/rtc.zip
  echo 'ffb1221be2138ecc6bc92300ae4f0157e18694d652db9921e4251992ea91a328  .local/rtc.zip' | shasum -a 256 -c -
  unzip -qo .local/rtc.zip 'WebRTC.xcframework/macos*' -d .local
fi
zsh Tools/Sparkle.sh
sparkle=.local/Sparkle-2.11.2
identity=${GAMEDUB_IDENTITY:-"Developer ID Application"}
sign=(--sign "$identity" --timestamp --options runtime)
if [[ "${2:-}" == "--adhoc" ]]; then sign=(--sign - --timestamp=none); fi
out="${1:-.}"
app="$out/GameDub.app/Contents"
test -x .local/vgmstream-vorbis || zsh Tools/BuildDecoder.sh
if [[ -e "$app" && -f "$app/Resources/Library/LG.known_hosts" ]]; then
  echo "Choose a fresh output directory" >&2
  exit 1
fi
mkdir -p "$app/MacOS" "$app/Resources/Library" "$app/Frameworks" "$app/Helpers"
cp .local/vgmstream-vorbis "$app/Helpers/vgmstream-cli"
codesign --force "${sign[@]}" "$app/Helpers/vgmstream-cli"
swiftc -swift-version 5 -O -target arm64-apple-macos14.2 -module-cache-path .local/cache \
  -F "$sparkle" -F "$rtc" -import-objc-header Xbox/RTCAudioDevice.h -framework WebRTC \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks Sources/*.swift Xbox/*.swift -o .local/GameDub
cp Info.plist "$app/"
cp .local/GameDub "$app/MacOS/GameDub"
ditto "$rtc/WebRTC.framework" "$app/Frameworks/WebRTC.framework"
codesign --force "${sign[@]}" "$app/Frameworks/WebRTC.framework"
cp -R Licenses "$app/Resources/"
framework="$app/Frameworks/Sparkle.framework"
ditto "$sparkle/Sparkle.framework" "$framework"
nested="$framework/Versions/B"
codesign --force "${sign[@]}" "$nested/XPCServices/Installer.xpc"
codesign --force "${sign[@]}" --preserve-metadata=entitlements "$nested/XPCServices/Downloader.xpc"
codesign --force "${sign[@]}" "$nested/Autoupdate"
codesign --force "${sign[@]}" "$nested/Updater.app"
codesign --force "${sign[@]}" "$framework"
zsh Tools/SignRuntime.sh "${sign[@]}"
zsh Tools/EmbedRuntime.sh "$app/Resources/Runtime" "${sign[@]}"
ditto Assets/Detector "$app/Resources/Detector"
cp Assets/VoxCPM2.json "$app/Resources/"
cp Local/chewie.py Local/game_voice.py Prepare.md "$app/Resources/"
mkdir -p "$app/Resources/LG"
cp LG/{Setup.txt,askpass,start,broker.js,receiver.js,pair.js} "$app/Resources/LG/"
cp Assets/GameDub.icns "$app/Resources/"
swiftc -O -target arm64-apple-macos14.2 -module-cache-path .local/cache \
  Sources/{Match,Tap,Pack}.swift Tools/GameDubCLI.swift -o "$app/Helpers/gamedub"
codesign --force "${sign[@]}" "$app/Helpers/gamedub"
codesign --verify --strict "$app/Helpers/gamedub"
codesign --force "${sign[@]}" --entitlements Assistant.entitlements "$out/GameDub.app"
codesign --verify --strict "$app/Frameworks/WebRTC.framework"
codesign --verify --deep --strict "$out/GameDub.app"
