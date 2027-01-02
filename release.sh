#!/bin/zsh
# Run locally on the signing Mac. No private signing material goes to GitHub.
set -euo pipefail
cd "${0:A:h}"
repo=shurshun/GameDub
identity=${GAMEDUB_IDENTITY:-"Developer ID Application"}
kc="$HOME/Library/Keychains/login.keychain-db"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
build=$(plutil -extract CFBundleVersion raw Info.plist)
[[ "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' && "$build" == <-> ]]
tag=v$version
notes="Distribution/$version.txt"
test -s "$notes"
d=".local/releases/$tag"
app="$d/image/GameDub.app"
file="GameDub-$version-arm64.dmg"
image="$d/$file"
sparkle=.local/Sparkle-2.11.2/bin
zsh Tools/Sparkle.sh
[[ "$("$sparkle/generate_keys" --account GameDub -p)" == "$(plutil -extract SUPublicEDKey raw Info.plist)" ]]
prepare() {
  mkdir -p .local/releases
  mkdir "$d"
  zsh build.sh "$d/image"
  package
}
package() {
  [[ "$(ls -A "$d/image")" == GameDub.app ]]
  [[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" == "$build" ]]
  codesign --verify --deep --strict "$app"
  if find "$app" \( -name Packs -o -name '*.wav' -o -name '*.log' -o -name '*.key' -o -name '*.known_hosts' -o -name '*.pem' \) | grep .; then return 1; fi
  if LC_ALL=C grep -ralE '/Users/|BEGIN [A-Z ]*PRIVATE KEY|ssh-ed25519 |gh[pousr]_[a-zA-Z0-9]{36}|sk-proj-[a-zA-Z0-9_-]{40}' "$app"; then return 1; fi
  hdiutil create -quiet -fs APFS -format UDZO -volname "GameDub $version" -srcfolder "$d/image" "$image"
  codesign --timestamp --sign "$identity" "$image"
  xcrun notarytool submit "$image" --keychain-profile GameDub --keychain "$kc" --output-format json >"$d/submission.json"
  notarize
}
notarize() {
  local job=$(plutil -extract id raw "$d/submission.json")
  xcrun notarytool wait "$job" --keychain-profile GameDub --keychain "$kc" --output-format json >"$d/result.json"
  [[ "$(plutil -extract status raw "$d/result.json")" == Accepted ]]
  xcrun stapler staple "$image"
  feed
}
feed() {
  xcrun stapler validate "$image"
  codesign --verify --strict "$image"
  spctl -a -t open --context context:primary-signature -vv "$image"
  spctl -a -t execute -vv "$app"
  (cd "$d"; shasum -a 256 "$file" >"$file.sha256")
  local sig=$("$sparkle/sign_update" --account GameDub -p "$image")
  "$sparkle/sign_update" --account GameDub --verify "$image" "$sig"
  local length=$(stat -f %z "$image")
  local dateUTC=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')
  cat >"$d/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>GameDub</title><language>ru</language>
<item><title>GameDub $version</title><pubDate>$dateUTC</pubDate>
<sparkle:version>$build</sparkle:version>
<sparkle:shortVersionString>$version</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>14.2</sparkle:minimumSystemVersion>
<description><![CDATA[$(cat "$notes")]]></description>
<enclosure url="https://github.com/$repo/releases/download/$tag/$file" length="$length" type="application/octet-stream" sparkle:edSignature="$sig"/>
</item></channel></rss>
XML
  xmllint --noout "$d/appcast.xml"
  "$sparkle/sign_update" --account GameDub "$d/appcast.xml"
  "$sparkle/sign_update" --account GameDub --verify "$d/appcast.xml"
}
publish() {
  [[ "$(gh repo view "$repo" --json visibility --jq .visibility)" == PUBLIC ]]
  [[ "$(gh api user --jq .login)" == shurshun ]]
  (cd "$d"; shasum -a 256 -c "$file.sha256")
  "$sparkle/sign_update" --account GameDub --verify "$d/appcast.xml"
  local signature=$(xmllint --xpath 'string(//enclosure/@*[local-name()="edSignature"])' "$d/appcast.xml")
  "$sparkle/sign_update" --account GameDub --verify "$image" "$signature"
  [[ "$(xmllint --xpath 'string(//*[local-name()="version"])' "$d/appcast.xml")" == "$build" ]]
  gh release create "$tag" -R "$repo" --draft --title "GameDub $version" --notes-file "$notes" "$image" "$image.sha256" "$d/appcast.xml"
  gh release edit "$tag" -R "$repo" --draft=false --latest
}
case "${1:-all}" in
  prepare|package|notarize|feed|publish) "$1" ;;
  all) prepare; publish ;;
  *) echo 'Usage: zsh release.sh [prepare|notarize|feed|publish]' >&2; exit 2 ;;
esac
