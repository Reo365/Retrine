#!/bin/sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/external-audio.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
xcrun clang -fobjc-arc -I"$ROOT/tweak/Sources" "$HERE/decrypt.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalDecrypt.m" \
    -framework Foundation -o "$OUT/decrypt"
"$OUT/decrypt"
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -target "$(uname -m)-apple-ios17.0-macabi" -isysroot "$SDK" \
    -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" -fobjc-arc -DSG_DRIVER=0 \
    -I"$ROOT/tweak/Sources" "$HERE/pcm.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalPCM.m" \
    -framework Foundation -framework UIKit -framework AudioToolbox -framework AVFoundation -framework CoreMedia -o "$OUT/pcm"
xcrun clang -target "$(uname -m)-apple-ios17.0-macabi" -isysroot "$SDK" \
    -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" -fobjc-arc -DSG_DRIVER=0 \
    -I"$ROOT/tweak/Sources" "$HERE/quality.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalChain.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalGeeked.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalStream.m" \
    -framework Foundation -framework UIKit -o "$OUT/quality"
xcrun clang -target "$(uname -m)-apple-ios17.0-macabi" -isysroot "$SDK" \
    -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" -fobjc-arc -DSG_DRIVER=0 \
    -I"$ROOT/tweak/Sources" "$HERE/zarz.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalChain.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalGeeked.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalStream.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalZarzSession.m" \
    "$ROOT/tweak/Sources/Shared/ExternalAudio/SGExternalZarz.m" \
    -framework Foundation -framework UIKit -framework Security -o "$OUT/zarz"
"$OUT/zarz"
"$OUT/pcm"
"$OUT/quality"
