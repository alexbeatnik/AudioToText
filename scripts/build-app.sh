#!/usr/bin/env bash
# Builds dist/AudioToText.app — a self-contained, signed macOS app bundle.
#
# Works with just the Xcode Command Line Tools. Environment overrides:
#   VERSION        marketing version (default: the VERSION file, else the latest
#                  git tag without "v", else 0.0.0)
#   BUILD_NUMBER   CFBundleVersion (default: git commit count)
#   ARCHS          architectures to build (default: "arm64 x86_64" → universal)
#   SIGN_IDENTITY  codesign identity (default: "-" = ad-hoc). A "Developer ID
#                  Application: …" identity also enables the hardened runtime,
#                  which notarization requires.
#   MODEL          whisper model bundled into the app (default: large-v3-turbo-q5_0,
#                  see scripts/fetch-model.sh)
#
# The decode-only ffmpeg from scripts/build-ffmpeg.sh is bundled as
# Contents/MacOS/ffmpeg for containers macOS can't open (mkv, avi, webm…).
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)

VERSION=${VERSION:-$(tr -d '[:space:]' <"$ROOT/VERSION" 2>/dev/null || true)}
VERSION=${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}
VERSION=${VERSION:-0.0.0}
BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
ARCHS=${ARCHS:-arm64 x86_64}
SIGN_IDENTITY=${SIGN_IDENTITY:--}

APP="$ROOT/dist/AudioToText.app"
CONTENTS="$APP/Contents"

# Fetched first so a network or checksum failure stops the build early.
MODEL_FILE=$("$ROOT/scripts/fetch-model.sh")
FFMPEG_DIR=$(ARCHS="$ARCHS" "$ROOT/scripts/build-ffmpeg.sh")

echo "==> Building AudioToText $VERSION ($BUILD_NUMBER) for: $ARCHS"
binaries=()
framework=""
for arch in $ARCHS; do
    # One scratch dir per architecture: SwiftPM gets confused when the same
    # build directory alternates between target triples.
    build=(swift build -c release --arch "$arch" --product AudioToText --scratch-path "$ROOT/.build/app-$arch")
    "${build[@]}"
    bin=$("${build[@]}" --show-bin-path)
    binaries+=("$bin/AudioToText")
    framework=${framework:-"$bin/whisper.framework"}
done
first_arch=${ARCHS%% *}

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/Models" "$CONTENTS/Frameworks" "$CONTENTS/Resources/Licenses/FFmpeg"
lipo -create "${binaries[@]}" -output "$CONTENTS/MacOS/AudioToText"

# whisper.framework is already universal; ditto keeps its symlinks intact.
# Headers and module maps are build-time only.
ditto "$framework" "$CONTENTS/Frameworks/whisper.framework"
fw="$CONTENTS/Frameworks/whisper.framework"
rm -rf "$fw/Headers" "$fw/Modules" "$fw/Versions/A/Headers" "$fw/Versions/A/Modules"
# Thin the framework when building for a single architecture.
if [[ "$ARCHS" != *" "* ]]; then
    lipo "$fw/Versions/A/whisper" -thin "$first_arch" -output "$fw/Versions/A/whisper"
fi

# SwiftPM leaves absolute toolchain rpaths in the binary; only the bundle's
# own Frameworks folder should be searched at runtime.
otool -l "$CONTENTS/MacOS/AudioToText" | awk '/LC_RPATH/{getline; getline; print $2}' | sort -u | while read -r rpath; do
    if [[ "$rpath" == /* ]]; then
        install_name_tool -delete_rpath "$rpath" "$CONTENTS/MacOS/AudioToText"
    fi
done

cp "$ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$CONTENTS/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$CONTENTS/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
# The speech model ships inside the app: no download on first launch.
# `cp -c` clones on APFS, so the 0.5+ GB copy is instant and takes no space.
cp -c "$MODEL_FILE" "$CONTENTS/Resources/Models/" 2>/dev/null || cp "$MODEL_FILE" "$CONTENTS/Resources/Models/"
# Next to the main executable, where Bundle.url(forAuxiliaryExecutable:) looks.
cp "$FFMPEG_DIR/ffmpeg" "$CONTENTS/MacOS/ffmpeg"
cp "$FFMPEG_DIR/licenses/"* "$CONTENTS/Resources/Licenses/FFmpeg/"
printf 'APPL????' >"$CONTENTS/PkgInfo"

echo "==> Signing with identity: $SIGN_IDENTITY"
sign_flags=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    sign_flags+=(--options runtime --timestamp)
fi
# Inside-out: nested code first, then the app that seals it.
codesign "${sign_flags[@]}" "$fw"
codesign "${sign_flags[@]}" --identifier com.alexbeatnik.audiototext.ffmpeg "$CONTENTS/MacOS/ffmpeg"
codesign "${sign_flags[@]}" "$APP"
codesign --verify --strict --deep "$APP"

echo "==> Done: $APP"
lipo -info "$CONTENTS/MacOS/AudioToText"
