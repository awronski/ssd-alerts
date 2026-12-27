#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
action="${1:-build}"
case "$action" in
    build|test|probe) ;;
    notarize)
        : "${SIGN_IDENTITY:?Set SIGN_IDENTITY to a Developer ID Application certificate name or fingerprint}"
        : "${NOTARY_PROFILE:?Set NOTARY_PROFILE to the name of a notarytool Keychain profile}"
        ;;
    *) echo 'Usage: make build | test | check | probe | notarize' >&2; exit 2 ;;
esac

scratch="${TMPDIR:-/tmp}"
if [[ "$action" == build || "$action" == notarize ]]; then
    mkdir -p build
    scratch=build
fi
work="$(mktemp -d "$scratch/ssd-alerts.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
sdk="$(xcrun --sdk macosx --show-sdk-path)"
compiler=(xcrun swiftc -sdk "$sdk" -swift-version 5 -module-cache-path "${TMPDIR:-/tmp}/ssd-alerts-cache" -file-prefix-map "$PWD=.")
appCompiler=("${compiler[@]}" -import-objc-header Sources/Wear.h)
if [[ "$action" == test ]]; then
    xcrun clang -isysroot "$sdk" Tests/Wear.c -framework IOKit -framework CoreFoundation -o "$work/WearTests"
    "$work/WearTests"
fi
if [[ "$action" == test || "$action" == probe ]]; then
    tests=()
    for file in Sources/*.swift; do
        if [[ "$file" != Sources/App.swift ]]; then tests+=("$file"); fi
    done
    "${appCompiler[@]}" -target "$(uname -m)-apple-macosx14.0" -parse-as-library "${tests[@]}" Tests/*.swift -o "$work/Tests"
    "$work/Tests" "$action"
    exit
fi

app="$work/SSD Alerts.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/AppIcon.iconset"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/WriteAlert.wav LICENSE "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
"${compiler[@]}" scripts/Icon.swift -o "$work/Icon"
"$work/Icon" "$work/AppIcon.iconset"
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
for arch in arm64 x86_64; do
    echo "Building ${arch}..."
    "${appCompiler[@]}" -target "$arch-apple-macosx14.0" -parse-as-library -Osize -whole-module-optimization \
        -module-name SSDAlerts Sources/*.swift -o "$work/$arch"
done
exe="$app/Contents/MacOS/SSDAlerts"
xcrun lipo -create "$work/arm64" "$work/x86_64" -output "$exe"
arches="$(xcrun lipo -archs "$exe")"
for arch in arm64 x86_64; do
    [[ " $arches " == *" $arch "* ]] || { echo "Missing $arch slice" >&2; exit 1; }
done
xcrun strip -x "$exe"
if [[ "$action" == build ]]; then
    codesign --force --sign - --options runtime --timestamp=none "$app"
    codesign --verify --strict --all-architectures "$app"
    # ditto merges into existing directories. Replace only our own generated bundle.
    output="build/SSD Alerts.app"
    if [[ -e "$output" || -L "$output" ]]; then
        [[ ! -L "$output" && "$(plutil -extract CFBundleIdentifier raw "$output/Contents/Info.plist")" == app.ssdalerts.mac ]] ||
            { echo "Not replacing an unrelated output at $output" >&2; exit 1; }
        mv "$output" "$work/previous.app"
    fi
    if ! mv "$app" "$output"; then
        if [[ -d "$work/previous.app" ]]; then mv "$work/previous.app" "$output"; fi
        exit 1
    fi
    codesign --verify --strict --all-architectures "$output"
    echo "Built build/SSD Alerts.app (local ad-hoc signature)"
    exit
fi

# Only the explicit notarize target contacts Apple. Never package the source tree.
codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp "$app"
codesign --verify --strict --all-architectures \
    -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" --keychain-profile "$NOTARY_PROFILE" \
    --wait --output-format plist > "$work/result.plist"
status="$(plutil -extract status raw "$work/result.plist")"
echo "Notarization: $status (submission $(plutil -extract id raw "$work/result.plist"))"
[[ "$status" == Accepted ]] || exit 1
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --all-architectures "$app"
spctl --assess --type execute "$app"
ditto -c -k --keepParent --norsrc --noextattr "$app" "$work/SSD-Alerts.zip"
ditto -x -k "$work/SSD-Alerts.zip" "$work/export"
xcrun stapler validate "$work/export/SSD Alerts.app"
codesign --verify --strict --all-architectures "$work/export/SSD Alerts.app"
cp "$work/SSD-Alerts.zip" build/SSD-Alerts.zip
echo 'Built build/SSD-Alerts.zip (notarized and stapled)'
