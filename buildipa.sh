#!/bin/bash

#shamelessly copied from https://github.com/cranci1/Sora/blob/dev/ipabuild.sh with minor changes

set -e

cd "$(dirname "$0")"

WORKING_LOCATION="$(pwd)"
APPLICATION_NAME=Shirox
SCHEME_NAME="Shirox_iOS"

if [ ! -d "build" ]; then
   mkdir build
fi

cd build

# A fresh ipa every time: zip adds to an existing archive rather than replacing it, so files
# gone from the app would stay in it, and a run that stopped partway leaves these behind.
rm -rf "$APPLICATION_NAME.ipa" Payload "$APPLICATION_NAME.app"

echo "--- Resolving Swift Package Dependencies ---"

# Keep binary targets in the same SwiftPM workspace for resolution and
# compilation. Retry transient transport failures only, never integrity errors.
PACKAGES="$WORKING_LOCATION/build/SourcePackages"
for attempt in 1 2 3; do
   if xcodebuild -resolvePackageDependencies \
      -project "$WORKING_LOCATION/$APPLICATION_NAME.xcodeproj" \
      -scheme "$SCHEME_NAME" \
      -clonedSourcePackagesDirPath "$PACKAGES" >resolve.log 2>&1; then
      tail -25 resolve.log
      break
   else
      status=$?
      tail -40 resolve.log
      if [ "$attempt" -eq 3 ] || grep -Eiq 'checksum.*(does not match|mismatch|invalid)' resolve.log || ! grep -Eiq 'timed out|connection (was )?(reset|lost)|temporarily unavailable|HTTP (502|503|504)' resolve.log; then
         exit "$status"
      fi
      echo "Transient package download failure. Retrying with the same SwiftPM directory."
      sleep $((attempt * 5))
   fi
done

echo "--- Building $APPLICATION_NAME for iOS ---"

xcodebuild -project "$WORKING_LOCATION/$APPLICATION_NAME.xcodeproj" \
   -scheme "$SCHEME_NAME" \
   -clonedSourcePackagesDirPath "$PACKAGES" \
   -configuration Release \
   -derivedDataPath "$WORKING_LOCATION/build/DerivedDataApp" \
   -destination 'generic/platform=iOS' \
   -skipPackagePluginValidation \
   clean build \
   CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS="" CODE_SIGNING_ALLOWED="NO" \
   ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO CLANG_ENABLE_CODE_COVERAGE=NO

DD_APP_PATH="$WORKING_LOCATION/build/DerivedDataApp/Build/Products/Release-iphoneos/$APPLICATION_NAME.app"
TARGET_APP="$WORKING_LOCATION/build/$APPLICATION_NAME.app"

if [ ! -d "$DD_APP_PATH" ]; then
    echo "Error: Build failed, .app not found at $DD_APP_PATH"
    exit 1
fi

cp -r "$DD_APP_PATH" "$TARGET_APP"

echo "--- Removing code signature ---"
codesign --remove "$TARGET_APP"
if [ -e "$TARGET_APP/_CodeSignature" ]; then
   rm -rf "$TARGET_APP/_CodeSignature"
fi
if [ -e "$TARGET_APP/embedded.mobileprovision" ]; then
   rm -rf "$TARGET_APP/embedded.mobileprovision"
fi

echo "--- Keeping dSYMs ---"
# Made by the build before anything is stripped; they're what crash reports are symbolicated with.
rm -rf dSYMs && mkdir dSYMs
find "$WORKING_LOCATION/build/DerivedDataApp/Build/Products/Release-iphoneos" -maxdepth 1 -name "*.dSYM" \
   -exec cp -R {} dSYMs/ \;

echo "--- Packaging IPA ---"
mkdir Payload
cp -r "$APPLICATION_NAME.app" "Payload/$APPLICATION_NAME.app"
# Local, debug and Swift symbols out of the app and its frameworks; exported symbols stay, so
# the frameworks still link. -r keeps anything referenced dynamically.
strip -rSTx "Payload/$APPLICATION_NAME.app/$APPLICATION_NAME"
for framework in "Payload/$APPLICATION_NAME.app/Frameworks/"*.framework; do
   binary="$framework/$(basename "$framework" .framework)"
   [ -f "$binary" ] && strip -rSTx "$binary" 2>/dev/null || true
done
zip -vr "$APPLICATION_NAME.ipa" Payload

rm -rf "$APPLICATION_NAME.app"
rm -rf Payload

echo "--- Success: build/$APPLICATION_NAME.ipa created (dSYMs in build/dSYMs) ---"
