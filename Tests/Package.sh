#!/bin/bash
# Exercise a rebuild without touching the user's running or installed copy.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/ssd-package.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
cp -R LICENSE Resources Sources scripts "$scratch/"
cd "$scratch"
app='build/SSD Alerts.app'
mkdir -p "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
touch "$app/Contents/Resources/obsolete"
/bin/bash scripts/build.sh build
test ! -e "$app/Contents/Resources/obsolete"
cmp LICENSE "$app/Contents/Resources/LICENSE"
cmp Resources/WriteAlert.wav "$app/Contents/Resources/WriteAlert.wav"
ditto -c -k --keepParent --norsrc --noextattr "$app" local.zip
ditto -x -k local.zip unpacked
test ! -d unpacked/__MACOSX
codesign --verify --strict --all-architectures 'unpacked/SSD Alerts.app'
echo 'Passed: clean replacement, resources and offline signed ZIP round trip'
