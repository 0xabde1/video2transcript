#!/bin/bash
# Compile video2transcript.app (binaire universel Apple Silicon + Intel, macOS 13+).
#   ./app/build.sh            compile dans build/ et crée build/video2transcript.zip
#   ./app/build.sh --install  copie en plus l'app dans /Applications
# Nécessite les Xcode Command Line Tools (xcode-select --install).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
APP="$BUILD/video2transcript.app"
VERSION="$(sed -n 's/^VERSION="\(.*\)"/\1/p' "$ROOT/video2transcript")"

command -v swiftc >/dev/null || { echo "swiftc introuvable : xcode-select --install" >&2; exit 1; }

rm -rf "$APP" "$BUILD/tmp"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUILD/tmp"

echo "==> Compilation"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" \
    -o "$BUILD/tmp/video2transcript-$arch" "$ROOT"/app/*.swift
done
lipo -create -output "$APP/Contents/MacOS/video2transcript" "$BUILD/tmp/video2transcript-arm64" "$BUILD/tmp/video2transcript-x86_64"

echo "==> Ressources"
install -m 755 "$ROOT/video2transcript" "$APP/Contents/Resources/video2transcript"
# ffmpeg, whisper-cli, yt-dlp et qjs embarqués : l'application n'a besoin de rien d'autre.
[ -x "$BUILD/tools/whisper-cli" ] && [ -x "$BUILD/tools/ffmpeg" ] && [ -x "$BUILD/tools/yt-dlp" ] \
  && [ -x "$BUILD/tools/qjs" ] || "$ROOT/app/fetch-tools.sh"
cp -R "$BUILD/tools" "$APP/Contents/Resources/tools"

if [ -f "$ROOT/app/icon.png" ]; then
  SET="$BUILD/tmp/AppIcon.iconset"; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ROOT/app/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$ROOT/app/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>video2transcript</string>
  <key>CFBundleDisplayName</key><string>video2transcript</string>
  <key>CFBundleIdentifier</key><string>local.video2transcript.app</string>
  <key>CFBundleExecutable</key><string>video2transcript</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleDevelopmentRegion</key><string>fr</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.education</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoadsInWebContent</key><true/></dict>
</dict>
</plist>
EOF

echo "==> Signature locale"
codesign --force --deep --sign - "$APP"

echo "==> Archive"
rm -f "$BUILD/video2transcript.zip"
ditto -c -k --keepParent "$APP" "$BUILD/video2transcript.zip"
rm -rf "$BUILD/tmp"

if [ "${1:-}" = "--install" ]; then
  echo "==> Installation dans /Applications"
  rm -rf "/Applications/video2transcript.app"
  ditto "$APP" "/Applications/video2transcript.app"
fi

echo "OK : $APP"
echo "     $BUILD/video2transcript.zip (à copier sur un autre Mac)"
