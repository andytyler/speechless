#!/bin/bash
# Developer ID release. All intermediate files stay in a caller-owned build directory.
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/distribute.sh"
cd "$(dirname "$script")/.."
stage="${SPEECHLESS_STAGE:?Supply a fresh, absolute staging directory outside this project}"
[[ "$stage" == /* && "$stage" != *"/Applications"* && "$stage" != "$PWD" && "$stage" != "$PWD/"* ]] || {
  echo "Use a staging directory outside Applications and this source tree." >&2
  exit 2
}
app="$stage/Speechless.app"
version="${SPEECHLESS_RELEASE_VERSION:-}"
if [[ -e "$app/Contents/Info.plist" ]]; then
  version="$(plutil -extract SpeechlessDisplayVersion raw "$app/Contents/Info.plist")"
fi
if [[ "${1:-}" != assemble && ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-research-preview)?$ ]]; then
  echo "Select a build stage or set SPEECHLESS_RELEASE_VERSION to the version of the signed DMG." >&2
  exit 2
fi
dmg="$stage/Speechless-$version-arm64.dmg"
profile="${SPEECHLESS_NOTARY_PROFILE:-Speechless}"
mkdir -p "$stage"
sign() {
  codesign --force --options runtime --timestamp --sign "${SPEECHLESS_SIGN_IDENTITY:?Developer ID Application fingerprint is required}" "$@"
}
check_image() (
  set -e
  mountpoint="$(mktemp -d /private/tmp/Speechless-check.XXXXXXXX)"
  hdiutil attach -nobrowse -readonly -mountpoint "$mountpoint" "$dmg"
  trap 'hdiutil detach "$mountpoint" && rmdir "$mountpoint"' EXIT
  [[ "$(readlink "$mountpoint/Applications")" == /Applications ]]
  [[ "$(plutil -extract SpeechlessDisplayVersion raw "$mountpoint/Speechless.app/Contents/Info.plist")" == "$version" ]]
  [[ "$(plutil -extract CFBundleShortVersionString raw "$mountpoint/Speechless.app/Contents/Info.plist")" == "${version%-research-preview}" ]]
  codesign --verify --deep --strict "$mountpoint/Speechless.app"
  python3 -B script/verify_camera.py "$mountpoint/Speechless.app"
  if [[ "$1" == notarized ]]; then
    spctl --assess --type execute --verbose=2 "$mountpoint/Speechless.app"
  fi
)
check_runtime_prefix() (
  set -e
  decoy_dir="$stage/lib"
  decoy_zip="$decoy_dir/python312.zip"
  mkdir -p "$decoy_dir"
  trap 'rm -f "$decoy_zip"; rmdir "$decoy_dir" 2>/dev/null || true' EXIT
  python3 -B -c 'import pathlib, sys; pathlib.Path(sys.argv[1]).write_bytes(b"PK\x05\x06" + bytes(18))' "$decoy_zip"
  "$app/Contents/Resources/Runtime/bin/python3" -I -B - "$app/Contents/Resources/Runtime" <<'PY'
import pathlib, sys
expected = pathlib.Path(sys.argv[1]).resolve()
actual = pathlib.Path(sys.prefix).resolve()
if actual != expected:
    raise SystemExit(f"Bundled python prefix escaped Runtime: {actual} != {expected}")
PY
)
case "${1:-}" in
  assemble)
    [[ ! -e "$app" ]] || { echo "Use a fresh stage"; exit 2; }
    runtime="${SPEECHLESS_RUNTIME:?Supply the prepared runtime directory}"
    [[ -x "$runtime/bin/python3" && -f "$runtime/lib/python312.zip" && -e "$runtime/Notices/Dependencies.txt" ]]
    ./script/build_and_run.sh --release-layout "$stage"
    resources="$app/Contents/Resources"
    python3 -B - "$resources/Practice.plist" <<'PY'
import plistlib, pathlib, sys
settings = plistlib.loads(pathlib.Path(sys.argv[1]).read_bytes())
if settings != {"endpoint": "https://intake-production-58547495.up.railway.app/v1/practice"}:
    raise SystemExit("Release configuration must contain only the public training endpoint")
PY
    ditto "$runtime" "$resources/Runtime"
    if [[ "${SPEECHLESS_PRE_SIGNED:-0}" == 1 ]];then
      python3 -B script/sign_runtime.py "$resources/Runtime" "$SPEECHLESS_SIGN_IDENTITY" --verify
    else
      python3 -B script/sign_runtime.py "$resources/Runtime" "$SPEECHLESS_SIGN_IDENTITY"
    fi
    {
      cat LICENSE THIRD_PARTY.md
      for notice in "$resources"/Engine/LICENSE.* "$resources"/Engine/flare/LICENSE.* "$resources"/Runtime/Notices/Dependencies.txt; do
        printf '\n\n%s\n\n' "$(basename "$notice")"
        cat "$notice"
      done
    } > "$resources/Acknowledgements.txt"
    plutil -lint "$app/Contents/Info.plist"
    sign --entitlements Resources/Speechless.entitlements "$app"
    python3 -B script/verify_camera.py "$app"
    codesign --verify --deep --strict --verbose=2 "$app"
    codesign -dvv "$app" 2>&1 |grep -F 'Authority=Developer ID Application:'
    team="$(codesign -dvv "$app" 2>&1 | grep '^TeamIdentifier=')"
    [[ "$team" == "$(codesign -dvv "$resources/Runtime/bin/python3" 2>&1 | grep '^TeamIdentifier=')" ]]
    check_runtime_prefix
    ;;
  image)
    [[ ! -e "$dmg" && -d "$app" ]]
    codesign --verify --deep --strict "$app"
    python3 -B script/verify_camera.py "$app"
    mkdir -p "$stage/art"
    swift -module-cache-path "$stage/swift-modules" script/Icon.swift "$stage/art" --installer
    swift -module-cache-path "$stage/swift-modules" script/InstallerArt.swift "$stage/art" "$app"
    "${DMGBUILD:-dmgbuild}" -s script/dmg_settings.py -D "app=$app" -D "art=$stage/art" 'Speechless' "$dmg"
    sign --identifier dev.ajt.speechless.diskimage "$dmg"
    codesign --verify -v "$dmg"
    hdiutil verify "$dmg"
    check_image signed
    ;;
  submit)
    if [[ -s "$stage/submission.json" ]]; then
      echo "This build was already submitted. Resume with the staple command."
      exit 2
    fi
    codesign --verify --strict "$dmg"
    codesign -dvv "$dmg" 2>&1 | grep -F 'Authority=Developer ID Application:'
    xcrun notarytool submit "$dmg" --keychain-profile "$profile" --output-format json --no-progress > "$stage/submission.tmp"
    plutil -extract id raw "$stage/submission.tmp"
    mv "$stage/submission.tmp" "$stage/submission.json"
    ;;
  staple)
    id=$(plutil -extract id raw "$stage/submission.json")
    xcrun notarytool wait "$id" --keychain-profile "$profile" --output-format json --no-progress > "$stage/result.json"
    xcrun notarytool log "$id" --keychain-profile "$profile" > "$stage/notary-log.json"
    [[ "$(plutil -extract status raw "$stage/result.json")" == Accepted ]] || { echo "See $stage/notary-log.json"; exit 1; }
    xcrun stapler staple -v "$dmg"
    "$script" verify
    ;;
  verify)
    xcrun stapler validate "$dmg"
    codesign --verify --strict "$dmg"
    spctl --assess -v -t open --context context:primary-signature "$dmg"
    check_image notarized
    (cd "$stage" && shasum -a 256 "$(basename "$dmg")" > SHA256SUMS.txt)
    ;;
  *) echo "Choose assemble, image, submit, staple, or verify"; exit 2 ;;
esac