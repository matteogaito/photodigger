#!/bin/bash
# PHOTODIGGER-12: sandbox fallback for `xcodebuild test` (OS sandbox blocks xcodebuild writes).
# Rebuilds PhotoDigger.debug.dylib + PhotoDiggerTests.xctest and runs the xctest bundle.
set -uo pipefail
ROOT=/Users/Shared/Projects/photodigger
TC=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain
SDK=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.5.sdk
export TMPDIR=$ROOT/.pd-tmp
SW=$ROOT/.pd-tmp/swiftc
[ -e "$SW" ] || ln -s "$TC/usr/bin/swift-driver" "$SW"
APP=$ROOT/.build-verify/Build/Products/Debug/PhotoDigger.app/Contents
XCT=$APP/PlugIns/PhotoDiggerTests.xctest
OUT=$ROOT/.pd-tmp/out
mkdir -p "$OUT"
fail=0

# 1) App module dylib (testable, ad-hoc signed)
"$SW" -sdk "$SDK" -target arm64-apple-macosx14.0 -enable-testing \
  -emit-library -module-name PhotoDigger \
  -emit-module -emit-module-path "$OUT/PhotoDigger.swiftmodule" \
  -module-cache-path "$OUT/mc" \
  -Xfrontend -disable-sandbox \
  -Xlinker -install_name -Xlinker @rpath/PhotoDigger.debug.dylib \
  -Xlinker -rpath -Xlinker /usr/lib/swift \
  -o "$OUT/PhotoDigger.debug.dylib" \
  "$ROOT"/PhotoDigger/*.swift "$ROOT"/PhotoDigger/Core/*.swift 2> "$OUT/app.log"
[ $? -ne 0 ] && { echo "APP BUILD FAILED"; tail -30 "$OUT/app.log"; exit 1; }
codesign --force --sign - "$OUT/PhotoDigger.debug.dylib" >/dev/null 2>&1 || true
cp "$OUT/PhotoDigger.debug.dylib" "$APP/MacOS/PhotoDigger.debug.dylib"
cp "$OUT/PhotoDigger.debug.dylib" "$XCT/Contents/Frameworks/PhotoDigger.debug.dylib"

# 2) Test bundle (ad-hoc signed)
DEV=/Applications/Xcode.app/Contents/Developer
XCTEST_PLAT=$DEV/Platforms/MacOSX.platform/Developer
"$SW" -sdk "$SDK" -target arm64-apple-macosx14.0 \
  -emit-library -module-name PhotoDiggerTests \
  -module-cache-path "$OUT/mc" \
  -I "$OUT" -L "$OUT" \
  -F "$XCTEST_PLAT/Library/Frameworks" \
  -I "$XCTEST_PLAT/usr/lib" \
  -L "$XCTEST_PLAT/usr/lib" \
  -Xfrontend -disable-sandbox \
  -Xlinker -rpath -Xlinker /usr/lib/swift \
  -Xlinker -rpath -Xlinker @loader_path/../Frameworks \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$OUT/PhotoDiggerTests" \
  "$ROOT"/PhotoDiggerTests/*.swift "$OUT/PhotoDigger.debug.dylib" 2> "$OUT/tests.log"
[ $? -ne 0 ] && { echo "TEST BUILD FAILED"; tail -30 "$OUT/tests.log"; exit 1; }
codesign --force --sign - "$OUT/PhotoDiggerTests" >/dev/null 2>&1 || true
cp "$OUT/PhotoDiggerTests" "$XCT/Contents/MacOS/PhotoDiggerTests"
rm -rf "$XCT/Contents/_CodeSignature"
codesign --force --sign - "$XCT" >/dev/null 2>&1 || true

# 3) Run
"/Applications/Xcode.app/Contents/Developer/usr/bin/xctest" "$XCT"
exit $?
